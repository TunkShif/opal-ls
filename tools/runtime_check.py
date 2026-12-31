"""Black-box subprocess contract for the release server."""
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from lsp_client import Client, BIN

DISCOVERY = [["env", "CRYSTAL_PATH", "CRYSTAL_VERSION"], ["--version"]]
FORMAT = ["tool", "format", "-"]
RECORDER = r"""
import json, os, sys
args = sys.argv[1:]
with open(os.environ["RECORD"], "a") as f:
    f.write(json.dumps([os.getcwd(), sys.argv[0], args]) + "\n")
if args == ["env", "CRYSTAL_PATH", "CRYSTAL_VERSION"]:
    print("lib\n1.22.3")
elif args == ["--version"]:
    print("Default target: x86_64-unknown-linux-gnu")
elif args == ["tool", "format", "-"]:
    print(sys.stdin.read().replace("x=1", "x = 1"), end="")
else:
    sys.exit(1)
"""


def audit(log, roots, executable):
    calls = [json.loads(line) for line in log.read_text().splitlines()]
    for cwd, cmd, args in calls:
        assert Path(cmd).resolve() == executable and cwd in roots, calls
        assert args in DISCOVERY + [FORMAT], calls
    for root in roots:
        for args in DISCOVERY:
            assert any(c == root and a == args for c, _, a in calls), calls
    assert sum(a == FORMAT for _, _, a in calls) == int(bool(roots)), calls


def check(tmp):
    log = tmp / "calls"
    env = dict(PATH=str(tmp), RECORD=str(log), OPAL_CACHE_DIR=str(tmp / "cache"))
    for name in ("crystal", "override", "configured"):
        shim = tmp / name
        shim.write_text(f"#!{sys.executable}\n" + RECORDER)
        shim.chmod(0o755)
    roots = [str(tmp / name) for name in ("app", "other")]
    source = "macro value\n  42\nend\nclass Widget; end\nWidget.new\nvalue\n"
    for root in roots:
        Path(root, "src").mkdir(parents=True)
        Path(root, "shard.yml").write_text("name: demo\n")
        Path(root, "src/demo.cr").write_text(source)
    path = str(Path(roots[0], "src/demo.cr"))
    subprocess.run([str(tmp / "crystal"), "build"], cwd=roots[0], env=env)
    assert json.loads(log.read_text())[2] == ["build"]
    for mode in ("cold", "warm", "legacy", "missing"):
        log.write_text("")
        opts = {"diagnostics": {"debounceMs": 0}}
        executable = tmp / "crystal"
        if mode != "cold":
            executable = tmp / "override"
            env["CRYSTAL"] = str(executable)
        if mode == "legacy":
            executable = tmp / "configured"
            opts["compiler"] = {"path": str(executable), "enabled": True, "facts": True}
            legacy = Path(roots[0], ".opal/cache/facts.pack")
            # Written by 4357d19's Cache.write_facts for Widget#legacy_only.
            sample = Path(__file__).parent / "fixtures/cache_compatibility/legacy.pack"
            legacy.write_bytes(sample.read_bytes())
        if mode == "missing":
            env["CRYSTAL"] = str(tmp / "absent")
        c = Client(roots[0], cmd=[BIN, "lsp"], init_options=opts, env=env, folders=roots[1:])
        try:
            c.open(path)
            uri = Path(path).as_uri()
            defs = c.request("textDocument/definition", c.at(path, 4, 1))
            assert defs[0]["range"]["start"]["line"] == 3, defs
            if mode == "legacy":
                c.change(path, source + "Widget.new.legacy_only\n")
                result = c.request("textDocument/definition", c.at(path, 6, 13))
                assert result in (None, []), result
                c.change(path, source)
            c.save(path)
            c.change(path, source + 'x=1\nrequire "./absent"\n')
            preview = c.request("opal/expandMacro", c.at(path, 5, 1))
            assert preview["status"] == "ok", preview
            ds = c.wait_diagnostics(path, lambda d: any(i.get("code") == "workspace.unresolved_require" for i in d))
            assert ds and all(d["source"] == "opal" for d in ds), ds
            c.change(path, source + "x=1\n")
            assert c.wait_diagnostics(path, lambda d: not d) == []
            assert not any(json.loads(row)[2] == FORMAT for row in log.read_text().splitlines())
            edits = c.request("textDocument/formatting", {"textDocument": {"uri": uri},
                              "options": {"tabSize": 2, "insertSpaces": True}})
            assert (edits is None if mode == "missing" else isinstance(edits, list) and edits), edits
        finally:
            c.close()
        assert c.p.returncode == 0, c.p.returncode
        audit(log, [] if mode == "missing" else roots, executable)
        if mode == "cold":
            assert Path(roots[0], ".opal/cache/items.pack").is_file()
        if mode == "legacy":
            assert legacy.read_bytes() == sample.read_bytes()
        print(mode, "OK")


if __name__ == "__main__":
    with TemporaryDirectory() as directory:
        check(Path(directory).resolve())
