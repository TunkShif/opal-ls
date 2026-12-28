export interface ExpandMacroLocation {
  uri: string;
  range: {
    start: { line: number; character: number };
    end: { line: number; character: number };
  };
}

export interface ExpandMacroStep {
  source: string;
  macros?: Array<{
    name: string;
    location?: ExpandMacroLocation;
  }>;
}

export interface ExpandMacroEntry {
  original: string;
  steps: ExpandMacroStep[];
}

export interface ExpandMacroResult {
  status: string;
  message: string;
  expansions: ExpandMacroEntry[];
}

export function formatMacroExpansion(result: ExpandMacroResult): string {
  const lines: string[] = [];
  if (result.message) {
    lines.push(`# ${result.message}`);
  }
  if (result.expansions.length === 0) {
    if (lines.length === 0) {
      lines.push(`# Macro expansion returned status: ${result.status}`);
    }
    return `${lines.join("\n")}\n`;
  }

  for (let i = 0; i < result.expansions.length; i++) {
    const entry = result.expansions[i];
    if (i > 0) {
      lines.push("");
    }
    lines.push(`# Original: ${entry.original.replace(/\r?\n/g, " ")}`);

    for (let s = 0; s < entry.steps.length; s++) {
      const step = entry.steps[s];
      const macroNames = step.macros?.map((m) => m.name).filter(Boolean) ?? [];
      if (entry.steps.length > 1 || macroNames.length > 0) {
        const suffix = macroNames.length > 0 ? ` (${macroNames.join(", ")})` : "";
        lines.push(`# Step ${s + 1}${suffix}`);
      }
      lines.push(step.source);
    }
  }

  return `${lines.join("\n")}\n`;
}
