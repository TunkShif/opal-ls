export interface ConfigReader {
  get<T>(section: string): T | undefined;
}

type SettingValueKind = "bool" | "number" | "string" | "stringArray" | "enum";

interface ServerSettingSpec {
  readonly path: string;
  readonly kind: SettingValueKind;
  readonly restart?: boolean;
}

/**
 * Mirrors `Opal::LSP::Settings::KEYS` in `src/opal/lsp/settings.cr`.
 * Extension-only settings (`server.*`, `checkConflicts`) are intentionally
 * excluded so opal never receives unknown keys.
 */
export const SERVER_SETTINGS: readonly ServerSettingSpec[] = [
  { path: "compiler.enabled", kind: "bool", restart: true },
  { path: "compiler.path", kind: "string", restart: true },
  { path: "compiler.entries", kind: "stringArray", restart: true },
  { path: "compiler.debounceMs", kind: "number", restart: true },
  { path: "compiler.facts", kind: "bool", restart: true },
  { path: "diagnostics.enabled", kind: "bool" },
  { path: "diagnostics.debounceMs", kind: "number" },
  { path: "diagnostics.disabledRules", kind: "stringArray" },
  { path: "references.includePossible", kind: "bool" },
  { path: "budgets.references", kind: "number" },
  { path: "budgets.rename", kind: "number" },
  { path: "budgets.incomingCalls", kind: "number" },
  { path: "budgets.maxCandidates", kind: "number" },
  { path: "budgets.maxExpansions", kind: "number" },
  { path: "budgets.macroExpansion", kind: "number" },
  { path: "cache.enabled", kind: "bool", restart: true },
  { path: "cache.dir", kind: "string", restart: true },
  { path: "inlayHints.enabled", kind: "bool" },
  { path: "inlayHints.locals", kind: "bool" },
  { path: "inlayHints.blockParams", kind: "bool" },
  { path: "inlayHints.aliases", kind: "bool" },
  { path: "inlayHints.returnTypes", kind: "bool" },
  { path: "inlayHints.ivars", kind: "bool" },
  { path: "inlayHints.maxTypeLength", kind: "number" },
  { path: "inlayHints.shortenTypes", kind: "bool" },
  { path: "completion.blockSnippets", kind: "bool" },
  { path: "completion.blockStyle", kind: "enum" },
  { path: "completion.setterSnippets", kind: "bool" },
  { path: "completion.doSnippet", kind: "bool" },
  { path: "completion.caseSnippets", kind: "bool" },
  { path: "completion.definitionSnippets", kind: "bool" },
  { path: "completion.controlFlowSnippets", kind: "bool" },
  { path: "warmup.enabled", kind: "bool" },
];

export const RESTART_REQUIRED_KEYS: readonly string[] = [
  "opal.server.path",
  "opal.server.extraArgs",
  "opal.server.env",
  "opal.server.logLevel",
  "opal.server.logFile",
  ...SERVER_SETTINGS.filter((s) => s.restart).map((s) => `opal.${s.path}`),
];

/**
 * Builds the nested JSON object expected by `opal` in `initializationOptions`
 * and `workspace/didChangeConfiguration` (`{ opal: ... }`).
 *
 * Empty strings for optional path settings (`compiler.path`, `cache.dir`) and
 * empty arrays for `compiler.entries` are omitted so opal keeps its defaults
 * (for example, falling back to `shard.yml` targets).
 */
export function buildServerSettings(config: ConfigReader): Record<string, unknown> {
  const root: Record<string, Record<string, unknown>> = {};

  for (const spec of SERVER_SETTINGS) {
    const raw = config.get<unknown>(spec.path);
    if (raw === undefined || raw === null) {
      continue;
    }

    if (spec.kind === "string" && (typeof raw !== "string" || raw.trim() === "")) {
      continue;
    }
    if (spec.kind === "stringArray" && (!Array.isArray(raw) || raw.length === 0)) {
      continue;
    }

    const [group, key] = spec.path.split(".");
    if (!root[group]) {
      root[group] = {};
    }
    root[group][key] = raw;
  }

  return root;
}

export function affectsRestartSettings(
  affectsConfiguration: (section: string) => boolean,
): boolean {
  return RESTART_REQUIRED_KEYS.some((key) => affectsConfiguration(key));
}

export function buildServerArgs(config: ConfigReader): string[] {
  const args: string[] = ["lsp"];
  const logLevel = config.get<string>("server.logLevel");
  if (logLevel && logLevel !== "info") {
    args.push("--log-level", logLevel);
  }
  const logFile = config.get<string>("server.logFile");
  if (logFile && logFile.trim() !== "") {
    args.push("--log-file", logFile.trim());
  }
  const extra = config.get<string[]>("server.extraArgs");
  if (Array.isArray(extra)) {
    for (const arg of extra) {
      if (typeof arg === "string" && arg.length > 0) {
        args.push(arg);
      }
    }
  }
  return args;
}
