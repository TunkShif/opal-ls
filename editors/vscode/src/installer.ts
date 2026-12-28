import * as crypto from "node:crypto";
import * as fs from "node:fs";
import * as fsp from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { execFile } from "node:child_process";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

const REPO_OWNER = "TunkShif";
const REPO_NAME = "opal-ls";
const GITHUB_API_HOST = "api.github.com";

export interface ReleaseAsset {
  name: string;
  browser_download_url: string;
  digest?: string | null;
}

export interface GithubRelease {
  tag_name: string;
  draft: boolean;
  prerelease: boolean;
  assets: ReleaseAsset[];
}

export interface ResolvedBinary {
  command: string;
  source: "configured" | "path" | "downloaded";
  version?: string;
}

export function resolveTargetTriple(
  platform: NodeJS.Platform = process.platform,
  arch: string = process.arch,
): string | null {
  if (platform === "linux" && arch === "x64") {
    return "x86_64-unknown-linux-gnu";
  }
  if (platform === "linux" && arch === "arm64") {
    return "aarch64-unknown-linux-gnu";
  }
  if (platform === "darwin" && arch === "arm64") {
    return "aarch64-apple-darwin";
  }
  return null;
}

export function parseAssetDigest(digest: string | null | undefined): string | null {
  if (!digest) {
    return null;
  }
  const match = digest.trim().match(/^sha256:([0-9a-fA-F]{64})$/);
  return match ? match[1].toLowerCase() : null;
}

export function parseSha256File(content: string): string | null {
  const firstLine = content.trim().split(/\r?\n/)[0]?.trim();
  if (!firstLine) {
    return null;
  }
  const match = firstLine.match(/^([0-9a-fA-F]{64})\b/);
  return match ? match[1].toLowerCase() : null;
}

export function expandHome(filePath: string): string {
  if (filePath === "~") {
    return os.homedir();
  }
  if (filePath.startsWith("~/") || filePath.startsWith("~\\")) {
    return path.join(os.homedir(), filePath.slice(2));
  }
  return filePath;
}

function isExecutableFile(filePath: string): boolean {
  try {
    const stat = fs.statSync(filePath);
    if (!stat.isFile()) {
      return false;
    }
    fs.accessSync(filePath, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

export function findOnPath(
  binaryName: string,
  envPath: string | undefined = process.env.PATH,
): string | null {
  if (!envPath) {
    return null;
  }
  for (const dir of envPath.split(path.delimiter)) {
    if (!dir) {
      continue;
    }
    const candidate = path.join(dir, binaryName);
    if (isExecutableFile(candidate)) {
      return candidate;
    }
  }
  return null;
}

export function managedBinaryPath(storageDir: string): string {
  return path.join(storageDir, "bin", "opal");
}

function managedMetadataPath(storageDir: string): string {
  return path.join(storageDir, "bin", "version.json");
}

export function readManagedVersion(storageDir: string): string | undefined {
  try {
    const raw = fs.readFileSync(managedMetadataPath(storageDir), "utf8");
    const parsed = JSON.parse(raw) as { version?: unknown };
    return typeof parsed.version === "string" ? parsed.version : undefined;
  } catch {
    return undefined;
  }
}

async function fetchJson<T>(apiPath: string): Promise<T> {
  const url = `https://${GITHUB_API_HOST}${apiPath}`;
  const res = await fetch(url, {
    headers: {
      Accept: "application/vnd.github+json",
      "User-Agent": "opal-vscode",
    },
  });
  if (!res.ok) {
    throw new Error(`GitHub API ${apiPath} returned HTTP ${res.status}`);
  }
  return (await res.json()) as T;
}

async function fetchBuffer(url: string): Promise<Buffer> {
  const res = await fetch(url, {
    headers: { "User-Agent": "opal-vscode" },
    redirect: "follow",
  });
  if (!res.ok) {
    throw new Error(`Download failed (HTTP ${res.status}): ${url}`);
  }
  return Buffer.from(await res.arrayBuffer());
}

async function findReleaseWithAsset(
  triple: string,
): Promise<{ version: string; archive: ReleaseAsset; checksum?: ReleaseAsset }> {
  const suffix = `-${triple}.tar.gz`;
  const candidates: GithubRelease[] = [];

  try {
    const latest = await fetchJson<GithubRelease>(
      `/repos/${REPO_OWNER}/${REPO_NAME}/releases/latest`,
    );
    if (!latest.draft) {
      candidates.push(latest);
    }
  } catch {
    // Fall back to listing releases (e.g. if only prereleases exist).
  }

  if (candidates.length === 0) {
    const list = await fetchJson<GithubRelease[]>(
      `/repos/${REPO_OWNER}/${REPO_NAME}/releases?per_page=10`,
    );
    for (const rel of list) {
      if (!rel.draft) {
        candidates.push(rel);
      }
    }
  }

  for (const rel of candidates) {
    const archive = rel.assets.find(
      (a) => a.name.startsWith("opal-") && a.name.endsWith(suffix),
    );
    if (archive) {
      const checksum = rel.assets.find((a) => a.name === `${archive.name}.sha256`);
      const version = rel.tag_name.replace(/^v/, "");
      return { version, archive, checksum };
    }
  }

  throw new Error(
    `No published opal release contains an archive for ${triple}. Build opal from source and set opal.server.path.`,
  );
}

export async function downloadLatestServer(
  storageDir: string,
  log: (msg: string) => void,
): Promise<ResolvedBinary> {
  const triple = resolveTargetTriple();
  if (!triple) {
    throw new Error(
      `No prebuilt opal binaries are available for ${process.platform}/${process.arch}. Build opal from source and set opal.server.path.`,
    );
  }

  log(`Checking GitHub Releases for ${triple}...`);
  const { version, archive, checksum } = await findReleaseWithAsset(triple);

  log(`Downloading ${archive.name} (opal ${version})...`);
  const archiveBuf = await fetchBuffer(archive.browser_download_url);

  let expected = parseAssetDigest(archive.digest);
  if (expected) {
    log(`Verifying SHA-256 digest from GitHub Releases...`);
  } else if (checksum) {
    log(`Verifying SHA-256 checksum (${checksum.name})...`);
    const checksumText = (await fetchBuffer(checksum.browser_download_url)).toString("utf8");
    expected = parseSha256File(checksumText);
    if (!expected) {
      throw new Error(`Could not parse SHA-256 checksum file ${checksum.name}`);
    }
  }
  if (expected) {
    const actual = crypto.createHash("sha256").update(archiveBuf).digest("hex");
    if (actual !== expected) {
      throw new Error(
        `SHA-256 mismatch for ${archive.name}: expected ${expected}, got ${actual}`,
      );
    }
  }

  const binDir = path.join(storageDir, "bin");
  await fsp.mkdir(binDir, { recursive: true });
  const tmpDir = await fsp.mkdtemp(path.join(binDir, "extract-"));

  try {
    const archivePath = path.join(tmpDir, archive.name);
    await fsp.writeFile(archivePath, archiveBuf);
    await execFileAsync("tar", ["-xzf", archivePath, "-C", tmpDir]);

    const extractedBin = path.join(tmpDir, "opal");
    if (!fs.existsSync(extractedBin)) {
      throw new Error(`Archive ${archive.name} did not contain an 'opal' binary`);
    }
    await fsp.chmod(extractedBin, 0o755);

    const finalBin = managedBinaryPath(storageDir);
    const stagedBin = `${finalBin}.tmp-${process.pid}`;
    await fsp.copyFile(extractedBin, stagedBin);
    await fsp.chmod(stagedBin, 0o755);
    await fsp.rename(stagedBin, finalBin);

    await fsp.writeFile(
      managedMetadataPath(storageDir),
      JSON.stringify({ version, triple, downloadedAt: new Date().toISOString() }, null, 2),
      "utf8",
    );

    log(`Installed opal ${version} to ${finalBin}`);
    return { command: finalBin, source: "downloaded", version };
  } finally {
    await fsp.rm(tmpDir, { recursive: true, force: true });
  }
}

export async function resolveServerBinary(options: {
  configuredPath: string;
  workspaceRoot?: string;
  storageDir: string;
  autoDownload: boolean;
  log: (msg: string) => void;
}): Promise<ResolvedBinary> {
  const configured = options.configuredPath.trim();
  if (configured.length > 0) {
    const expanded = expandHome(configured);
    if (path.isAbsolute(expanded)) {
      if (isExecutableFile(expanded)) {
        return { command: expanded, source: "configured" };
      }
      throw new Error(`Configured opal.server.path is not executable: ${expanded}`);
    }

    if (expanded.includes("/") || expanded.includes("\\")) {
      const base = options.workspaceRoot ?? process.cwd();
      const resolved = path.resolve(base, expanded);
      if (isExecutableFile(resolved)) {
        return { command: resolved, source: "configured" };
      }
      throw new Error(`Configured opal.server.path is not executable: ${resolved}`);
    }

    const onPath = findOnPath(expanded);
    if (onPath) {
      return { command: onPath, source: "configured" };
    }
    throw new Error(`Configured opal.server.path '${configured}' was not found on PATH`);
  }

  const onPath = findOnPath("opal");
  if (onPath) {
    return { command: onPath, source: "path" };
  }

  const managed = managedBinaryPath(options.storageDir);
  if (isExecutableFile(managed)) {
    return {
      command: managed,
      source: "downloaded",
      version: readManagedVersion(options.storageDir),
    };
  }

  if (!options.autoDownload) {
    throw new Error(
      "Could not find `opal` on PATH and `opal.server.autoDownload` is disabled. Install `opal` or set `opal.server.path`.",
    );
  }

  return downloadLatestServer(options.storageDir, options.log);
}
