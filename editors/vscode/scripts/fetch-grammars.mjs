#!/usr/bin/env node
// Fetches pinned Crystal/ECR/Markdown TextMate grammars and language configs
// from crystal-lang-tools/vscode-crystal-lang at build time (gitignored, like
// vendor/tree-sitter-crystal in the root Makefile).

import * as fs from "node:fs";
import * as fsp from "node:fs/promises";
import * as path from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

const UPSTREAM_REPO =
  process.env.CRYSTAL_SYNTAX_REPO || "crystal-lang-tools/vscode-crystal-lang";
const UPSTREAM_REV =
  process.env.CRYSTAL_SYNTAX_REV || "2c6a5053950fa0b2418112b40a449e586cc6ecbb";
const RAW_HOST = "raw.githubusercontent.com";

const FILES = [
  { src: "syntaxes/crystal.json", dest: "syntaxes/crystal.json" },
  { src: "syntaxes/ecr.json", dest: "syntaxes/ecr.json" },
  { src: "syntaxes/codeblock.json", dest: "syntaxes/codeblock.json" },
  { src: "crystal-configuration.json", dest: "crystal-configuration.json" },
  { src: "ecr-configuration.json", dest: "ecr-configuration.json" },
];

const MARKER = path.join(ROOT, "syntaxes", ".rev");
const NOTICES = path.join(ROOT, "THIRD_PARTY_NOTICES.md");
const EXPECTED_REV_LINE = `${UPSTREAM_REPO}@${UPSTREAM_REV}`;
const FORCE = process.argv.includes("--force");

function alreadyFetched() {
  if (FORCE || !fs.existsSync(MARKER) || !fs.existsSync(NOTICES)) {
    return false;
  }
  const current = fs.readFileSync(MARKER, "utf8").trim();
  if (current !== EXPECTED_REV_LINE) {
    return false;
  }
  return FILES.every((f) => fs.existsSync(path.join(ROOT, f.dest)));
}

async function fetchText(relPath) {
  const url = `https://${RAW_HOST}/${UPSTREAM_REPO}/${UPSTREAM_REV}/${relPath}`;
  const res = await fetch(url, {
    headers: { "User-Agent": "opal-vscode-build" },
  });
  if (!res.ok) {
    throw new Error(`Failed to fetch ${relPath} (HTTP ${res.status})`);
  }
  return res.text();
}

async function main() {
  if (alreadyFetched()) {
    console.log(`grammars up to date (${EXPECTED_REV_LINE})`);
    return;
  }

  console.log(`Fetching Crystal syntax grammars from ${EXPECTED_REV_LINE}...`);
  await fsp.mkdir(path.join(ROOT, "syntaxes"), { recursive: true });

  for (const file of FILES) {
    const content = await fetchText(file.src);
    const outPath = path.join(ROOT, file.dest);
    await fsp.mkdir(path.dirname(outPath), { recursive: true });
    await fsp.writeFile(outPath, content, "utf8");
  }

  const license = (await fetchText("LICENSE")).trim();
  const notices = [
    "# Third-Party Notices",
    "",
    `This extension bundles Crystal, ECR, and Markdown Crystal code-block TextMate`,
    `grammars and language configurations fetched at build time from \`${UPSTREAM_REPO}\``,
    `(commit \`${UPSTREAM_REV}\`):`,
    "",
    ...FILES.map((f) => `- \`${f.dest}\``),
    "",
    "License: MIT",
    "",
    "```text",
    license,
    "```",
    "",
  ].join("\n");

  await fsp.writeFile(NOTICES, notices, "utf8");
  await fsp.writeFile(MARKER, `${EXPECTED_REV_LINE}\n`, "utf8");
  console.log(`Fetched ${FILES.length} grammar/config files + THIRD_PARTY_NOTICES.md`);
}

main().catch((err) => {
  console.error(`fetch-grammars: ${err instanceof Error ? err.message : String(err)}`);
  process.exit(1);
});
