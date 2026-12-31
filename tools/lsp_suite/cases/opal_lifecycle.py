"""opal-specific native semantics and persistent-cache lifecycle suites."""
import os
import re
import time

from lsp_client import Client, SUITE_CAPABILITIES
from lsp_suite.assertions import CheckRecord, FAIL, PASS, SuiteSession
from lsp_suite.profiles import ServerProfile
from lsp_suite.runner import SuiteSpec, register_suite


def _wait_log_match(log_path: str, pattern: str, timeout: float = 30.0) -> str | None:
    rx = re.compile(pattern)
    deadline = time.time() + timeout
    while time.time() < deadline:
        if os.path.isfile(log_path):
            with open(log_path, encoding="utf-8", errors="replace") as f:
                for line in f:
                    if rx.search(line):
                        return line.strip()
        time.sleep(0.15)
    return None


def _run_cache_native_two_pass(
    profile: ServerProfile,
    work: str,
    cache_dir: str,
    strict_unsure: bool,
) -> list[CheckRecord]:
    """Two-pass persistent item/expansion cache check with compiler disabled."""
    records: list[CheckRecord] = []
    entry = "src/demo.cr"
    env = profile.build_env(cache_dir=cache_dir)
    init_opts = dict(profile.init_options)
    init_opts["cache"] = {"enabled": True}

    log1 = os.path.join(os.path.dirname(work), "pass1-native.log")
    c1 = Client(work, cmd=profile.build_cmd(log_path=log1), env=env, init_options=init_opts, capabilities=SUITE_CAPABILITIES)
    s1 = SuiteSession(c1, work, server_name=profile.name, log_path=log1, strict_unsure=strict_unsure)
    try:
        s1.open(entry)
        idx1 = _wait_log_match(log1, r"index ready", timeout=30.0)
        records.append(CheckRecord(
            "pass1 cold index ready (native)",
            "lifecycle",
            PASS if idx1 and "local 0/2" in idx1 else FAIL,
            detail=idx1 or "no index ready line",
        ))
        s1.check_hover("pass1 hover w natively", entry, (3, 0), expect_type="Int32")
        records.extend(s1.records)
    finally:
        c1.close()

    log2 = os.path.join(os.path.dirname(work), "pass2-native.log")
    c2 = Client(work, cmd=profile.build_cmd(log_path=log2), env=env, init_options=init_opts, capabilities=SUITE_CAPABILITIES)
    s2 = SuiteSession(c2, work, server_name=profile.name, log_path=log2, strict_unsure=strict_unsure)
    try:
        s2.open(entry)
        idx2 = _wait_log_match(log2, r"index ready", timeout=30.0)
        records.append(CheckRecord(
            "pass2 warm index cache hits (native)",
            "lifecycle",
            PASS if idx2 and "local 2/2" in idx2 else FAIL,
            detail=idx2 or "no index ready line",
        ))
        s2.check_hover("pass2 hover w from native cache", entry, (3, 0), expect_type="Int32")
        records.extend(s2.records)
    finally:
        c2.close()

    return records


def _run_facts_native(s: SuiteSession) -> None:
    """Semantic assertions on tools/fixtures/facts with compiler facts disabled."""
    f = "src/app.cr"
    s.check_hover("hover a (Color::Red.to_i8) native", f, (14, 0), expect_type="Int8")
    s.check_hover("hover to_i8 native", f, (14, 16), expect_type="Int8")
    s.check_hover("hover b (1 + 2) native", f, (15, 0), expect_type="Int32")
    s.check_hover("hover + on 1 + 2 native", f, (15, 6), expect_contains=["Int32#+"])
    s.check_definition("def + on 1 + 2 native", f, (15, 6), expect_file="primitives.cr")
    s.check_hover("hover c (enum pred) native", f, (16, 0), expect_type="Bool")
    s.check_hover("hover red? native", f, (16, 16), expect_contains=["red?"])
    s.check_completion("complete Color::Red. has red? native", f, (16, 15), expect_includes=["red?"])
    s.check_hover("hover d (forward_missing_to) native", f, (17, 0), expect_type="String")
    s.check_definition("def upcase via forward_missing_to native", f, (17, 22), expect_file="string.cr")
    s.check_hover("hover e (HTTP::Client.get) native", f, (18, 0), expect_contains=["Response"])
    s.check_completion("complete HTTP::Client. has get native", f, (18, 17), expect_includes=["get"])


def _run_factbodies_native(s: SuiteSession) -> None:
    """Semantic assertions on tools/fixtures/factbodies with compiler facts disabled."""
    f = "src/app.cr"
    s.check_hover("hover s (delegate body) native", f, (16, 0), expect_type="Int32")
    s.check_hover("hover w ({% for %} body) native", f, (17, 0), expect_type="Int32")
    # Known gap (#75/#76): `delegate each` expands with splat-yield forwarding
    # (`yield *yield_args`), so `i` stays UNSURE natively.
    s.check_hover("hover block arg i native", f, (18, 14), expect_type="Int32")


# Native-only semantic & persistent-cache suites (run with compiler facts disabled).
register_suite(
    SuiteSpec(
        "cache_native",
        "cache",
        fn=lambda _s: None,
        entry_file="src/demo.cr",
        tags=("opal", "native"),
        server_only=("opal",),
        passes=2,
        custom_runner=_run_cache_native_two_pass,
    )
)
register_suite(
    SuiteSpec(
        "facts_native",
        "facts",
        _run_facts_native,
        entry_file="src/app.cr",
        tags=("opal", "native"),
        server_only=("opal",),
    )
)
register_suite(
    SuiteSpec(
        "factbodies_native",
        "factbodies",
        _run_factbodies_native,
        entry_file="src/app.cr",
        tags=("opal", "native"),
        server_only=("opal",),
    )
)
