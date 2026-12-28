import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import {
  affectsRestartSettings,
  buildServerArgs,
  buildServerSettings,
  ConfigReader,
  SERVER_SETTINGS,
} from "../src/settings";
import { parseAssetDigest, parseSha256File, resolveTargetTriple } from "../src/installer";
import { formatMacroExpansion } from "../src/format";

function makeConfig(values: Record<string, unknown>): ConfigReader {
  return {
    get<T>(section: string): T | undefined {
      return values[section] as T | undefined;
    },
  };
}

test("package.json declares every SERVER_SETTINGS key", () => {
  const pkgPath = path.resolve(process.cwd(), "package.json");
  const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8")) as {
    contributes: { configuration: { properties: Record<string, unknown> } };
  };
  const props = pkg.contributes.configuration.properties;
  for (const spec of SERVER_SETTINGS) {
    assert.ok(`opal.${spec.path}` in props, `Missing package.json setting: opal.${spec.path}`);
  }
});

test("buildServerSettings maps server keys and excludes extension-only and empty optional keys", () => {
  const cfg = makeConfig({
    "server.path": "/usr/local/bin/opal",
    "server.autoDownload": true,
    checkConflicts: true,
    "compiler.enabled": true,
    "compiler.path": "",
    "compiler.entries": [],
    "compiler.debounceMs": 200,
    "cache.dir": "   ",
    "inlayHints.maxTypeLength": 40,
    "completion.blockStyle": "do",
    "warmup.enabled": false,
  });

  const out = buildServerSettings(cfg);
  assert.deepEqual(out, {
    compiler: {
      enabled: true,
      debounceMs: 200,
    },
    inlayHints: {
      maxTypeLength: 40,
    },
    completion: {
      blockStyle: "do",
    },
    warmup: {
      enabled: false,
    },
  });
});

test("buildServerSettings keeps non-empty compiler.path, cache.dir, and compiler.entries", () => {
  const cfg = makeConfig({
    "compiler.path": "/opt/homebrew/bin/crystal",
    "compiler.entries": ["src/app.cr", "src/cli.cr"],
    "cache.dir": "/tmp/opal-cache",
  });

  const out = buildServerSettings(cfg);
  assert.deepEqual(out, {
    compiler: {
      path: "/opt/homebrew/bin/crystal",
      entries: ["src/app.cr", "src/cli.cr"],
    },
    cache: {
      dir: "/tmp/opal-cache",
    },
  });
});

test("affectsRestartSettings distinguishes restart-only settings from live settings", () => {
  assert.equal(affectsRestartSettings((s) => s === "opal.compiler.enabled"), true);
  assert.equal(affectsRestartSettings((s) => s === "opal.cache.dir"), true);
  assert.equal(affectsRestartSettings((s) => s === "opal.server.path"), true);
  assert.equal(affectsRestartSettings((s) => s === "opal.inlayHints.locals"), false);
  assert.equal(affectsRestartSettings((s) => s === "opal.completion.blockStyle"), false);
});

test("buildServerArgs builds opal lsp arguments cleanly", () => {
  assert.deepEqual(buildServerArgs(makeConfig({})), ["lsp"]);
  assert.deepEqual(
    buildServerArgs(
      makeConfig({
        "server.logLevel": "debug",
        "server.logFile": "/tmp/opal.log",
        "server.extraArgs": ["--no-cache"],
      }),
    ),
    ["lsp", "--log-level", "debug", "--log-file", "/tmp/opal.log", "--no-cache"],
  );
});

test("resolveTargetTriple matches release.yml matrix", () => {
  assert.equal(resolveTargetTriple("linux", "x64"), "x86_64-unknown-linux-gnu");
  assert.equal(resolveTargetTriple("linux", "arm64"), "aarch64-unknown-linux-gnu");
  assert.equal(resolveTargetTriple("darwin", "arm64"), "aarch64-apple-darwin");
  assert.equal(resolveTargetTriple("win32", "x64"), null);
});

test("parseAssetDigest parses GitHub Releases sha256 asset digest", () => {
  const hash = "b".repeat(64);
  assert.equal(parseAssetDigest(`sha256:${hash.toUpperCase()}`), hash);
  assert.equal(parseAssetDigest("md5:1234"), null);
  assert.equal(parseAssetDigest(null), null);
});

test("parseSha256File parses sha256sum and shasum output", () => {
  const hash = "a".repeat(64);
  assert.equal(parseSha256File(`${hash}  opal-0.29.9-aarch64-apple-darwin.tar.gz\n`), hash);
  assert.equal(parseSha256File("not-a-hash"), null);
});

test("formatMacroExpansion formats multi-step expansions cleanly", () => {
  const rendered = formatMacroExpansion({
    status: "ok",
    message: "1 expansion found",
    expansions: [
      {
        original: "getter x : Int32",
        steps: [
          {
            source: "def x : Int32\n  @x\nend",
            macros: [{ name: "getter" }],
          },
        ],
      },
    ],
  });

  assert.match(rendered, /^# 1 expansion found\n# Original: getter x : Int32\n# Step 1 \(getter\)\ndef x : Int32/);
});
