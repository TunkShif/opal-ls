import * as path from "node:path";
import * as vscode from "vscode";
import {
  LanguageClient,
  LanguageClientOptions,
  ServerOptions,
  State,
} from "vscode-languageclient/node";
import {
  downloadLatestServer,
  resolveServerBinary,
} from "./installer";
import {
  ExpandMacroResult,
  MACRO_SCHEME,
  OpalPreviewProvider,
  SYNTAX_SCHEME,
  formatMacroExpansion,
} from "./preview";
import {
  affectsRestartSettings,
  buildServerArgs,
  buildServerSettings,
} from "./settings";

const CONFLICTING_EXTENSION_ID = "crystal-lang-tools.crystal-lang";
const CONFLICT_DISMISSED_KEY = "opal.conflictWarningDismissed";

const CRYSTAL_LANGUAGE_CONFIG: vscode.LanguageConfiguration = {
  comments: { lineComment: "#" },
  indentationRules: {
    increaseIndentPattern:
      /^\s*((?:(?:private|protected|abstract)\s+)*(?:class|struct|module|enum|lib|def|fun|macro)|begin|if|unless|case|while|until|for|else|elsif|rescue|ensure|when|in)\b(?!.*\bend\b).*$|.*\bdo\b(\s*\|[^|]*\|)?\s*(#.*)?$/,
    decreaseIndentPattern: /^\s*(end|else|elsif|rescue|ensure|when|in)\b/,
  },
  wordPattern:
    /(?:-?(?:0(?:b|o|x))?\d+(?:\.\d+)?(?:_?[iuf]\d+)?)|@{0,2}(?:(?<!:):)?[A-Za-z_][A-Za-z0-9_]*[!?]?/,
};

let client: LanguageClient | undefined;
let outputChannel: vscode.OutputChannel | undefined;
let statusBar: vscode.StatusBarItem | undefined;
let previewProvider: OpalPreviewProvider | undefined;
let starting = false;

function setStatus(
  kind: "starting" | "ready" | "error" | "stopped",
  detail?: string,
): void {
  if (!statusBar) {
    return;
  }
  switch (kind) {
    case "starting":
      statusBar.text = "$(sync~spin) Opal";
      statusBar.tooltip = detail ?? "Opal language server is starting...";
      statusBar.backgroundColor = undefined;
      break;
    case "ready":
      statusBar.text = "$(check) Opal";
      statusBar.tooltip = detail ?? "Opal language server is running";
      statusBar.backgroundColor = undefined;
      break;
    case "error":
      statusBar.text = "$(error) Opal";
      statusBar.tooltip = detail ?? "Opal language server failed to start";
      statusBar.backgroundColor = new vscode.ThemeColor("statusBarItem.errorBackground");
      break;
    case "stopped":
      statusBar.text = "$(circle-slash) Opal";
      statusBar.tooltip = detail ?? "Opal language server is stopped";
      statusBar.backgroundColor = undefined;
      break;
  }
  statusBar.show();
}

function log(message: string): void {
  outputChannel?.appendLine(`[opal-vscode] ${message}`);
}

async function checkExtensionConflicts(context: vscode.ExtensionContext): Promise<void> {
  const opalConfig = vscode.workspace.getConfiguration("opal");
  if (!opalConfig.get<boolean>("checkConflicts", true)) {
    return;
  }
  if (context.globalState.get<boolean>(CONFLICT_DISMISSED_KEY)) {
    return;
  }

  const other = vscode.extensions.getExtension(CONFLICTING_EXTENSION_ID);
  if (!other) {
    return;
  }

  const choice = await vscode.window.showWarningMessage(
    "The 'Crystal Language' extension (crystal-lang-tools.crystal-lang) is also installed. Opal bundles Crystal syntax highlighting; disable 'Crystal Language' so its compiler-based hover/definition providers don't override Opal.",
    "Open Extensions",
    "Don't Show Again",
  );
  if (choice === "Open Extensions") {
    await vscode.commands.executeCommand(
      "workbench.extensions.search",
      `@id:${CONFLICTING_EXTENSION_ID}`,
    );
  } else if (choice === "Don't Show Again") {
    await context.globalState.update(CONFLICT_DISMISSED_KEY, true);
  }
}

async function stopClient(): Promise<void> {
  const current = client;
  client = undefined;
  if (!current) {
    return;
  }
  try {
    await current.stop();
  } catch (err) {
    log(`Error stopping language client: ${String(err)}`);
  }
}

async function startClient(context: vscode.ExtensionContext): Promise<void> {
  if (starting) {
    return;
  }
  starting = true;
  setStatus("starting");

  try {
    await stopClient();

    const config = vscode.workspace.getConfiguration("opal");
    const configuredPath = config.get<string>("server.path", "");
    const autoDownload = config.get<boolean>("server.autoDownload", true);
    const workspaceRoot = vscode.workspace.workspaceFolders?.[0]?.uri.fsPath;

    const resolved = await vscode.window.withProgress(
      {
        location: vscode.ProgressLocation.Window,
        title: "Opal: Preparing language server",
      },
      () =>
        resolveServerBinary({
          configuredPath,
          workspaceRoot,
          storageDir: context.globalStorageUri.fsPath,
          autoDownload,
          log,
        }),
    );

    const args = buildServerArgs(config);
    const extraEnv = config.get<Record<string, string>>("server.env", {});
    const env: NodeJS.ProcessEnv = { ...process.env, ...extraEnv };

    log(`Starting ${resolved.command} ${args.join(" ")} (source=${resolved.source})`);

    const serverOptions: ServerOptions = {
      command: resolved.command,
      args,
      options: { env },
    };

    const watchers = [
      vscode.workspace.createFileSystemWatcher("**/*.cr"),
      vscode.workspace.createFileSystemWatcher("**/shard.yml"),
      vscode.workspace.createFileSystemWatcher("**/shard.lock"),
    ];

    const clientOptions: LanguageClientOptions = {
      documentSelector: [
        { language: "crystal", scheme: "file" },
        { language: "crystal", scheme: "untitled" },
      ],
      initializationOptions: buildServerSettings(config),
      synchronize: {
        fileEvents: watchers,
      },
      outputChannel,
      traceOutputChannel: outputChannel,
    };

    const nextClient = new LanguageClient(
      "opal",
      "Opal Language Server",
      serverOptions,
      clientOptions,
    );

    nextClient.onDidChangeState((e) => {
      if (e.newState === State.Running) {
        const versionTag = resolved.version ? ` v${resolved.version}` : "";
        setStatus("ready", `Opal${versionTag} (${resolved.command})`);
      } else if (e.newState === State.Starting) {
        setStatus("starting");
      } else {
        setStatus("stopped");
      }
    });

    client = nextClient;
    await nextClient.start();
    const versionTag = resolved.version ? ` v${resolved.version}` : "";
    setStatus("ready", `Opal${versionTag} (${resolved.command})`);
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    log(`Failed to start opal: ${message}`);
    setStatus("error", message);
    const action = await vscode.window.showErrorMessage(
      `Opal failed to start: ${message}`,
      "Show Logs",
      "Open Settings",
    );
    if (action === "Show Logs") {
      outputChannel?.show(true);
    } else if (action === "Open Settings") {
      await vscode.commands.executeCommand("workbench.action.openSettings", "opal.server");
    }
  } finally {
    starting = false;
  }
}

async function runExpandMacro(): Promise<void> {
  if (!client || client.state !== State.Running) {
    vscode.window.showWarningMessage("Opal language server is not running.");
    return;
  }
  const editor = vscode.window.activeTextEditor;
  if (!editor || editor.document.languageId !== "crystal") {
    vscode.window.showInformationMessage("Open a Crystal (.cr) file to expand a macro.");
    return;
  }
  if (editor.document.isDirty) {
    const saveChoice = await vscode.window.showInformationMessage(
      "Save the file before expanding? `opal/expandMacro` expands the saved file on disk.",
      "Save & Expand",
      "Cancel",
    );
    if (saveChoice !== "Save & Expand") {
      return;
    }
    const saved = await editor.document.save();
    if (!saved) {
      return;
    }
  }

  const pos = editor.selection.active;
  try {
    const result = await client.sendRequest<ExpandMacroResult>("opal/expandMacro", {
      textDocument: { uri: editor.document.uri.toString() },
      position: { line: pos.line, character: pos.character },
    });

    const formatted = formatMacroExpansion(result);
    const baseName = path.basename(editor.document.fileName || "macro.cr");
    const previewUri = vscode.Uri.parse(
      `${MACRO_SCHEME}://expand/${encodeURIComponent(baseName)}.cr`,
    );
    previewProvider?.setContent(previewUri, formatted);

    const doc = await vscode.workspace.openTextDocument(previewUri);
    await vscode.languages.setTextDocumentLanguage(doc, "crystal");
    await vscode.window.showTextDocument(doc, {
      viewColumn: vscode.ViewColumn.Beside,
      preview: true,
      preserveFocus: true,
    });
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    vscode.window.showWarningMessage(`Opal: Expand Macro failed — ${msg}`);
  }
}

async function runClearCache(): Promise<void> {
  if (!client || client.state !== State.Running) {
    vscode.window.showWarningMessage("Opal language server is not running.");
    return;
  }
  try {
    const result = await vscode.window.withProgress(
      {
        location: vscode.ProgressLocation.Notification,
        title: "Opal: Clearing cache and re-indexing...",
      },
      () => client!.sendRequest<{ cleared?: boolean; files?: number }>("opal/clearCache", {}),
    );
    const filesMsg = typeof result?.files === "number" ? ` (${result.files} files re-indexed)` : "";
    vscode.window.showInformationMessage(`Opal cache cleared${filesMsg}.`);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    vscode.window.showErrorMessage(`Opal: Clear Cache failed — ${msg}`);
  }
}

async function runShowSyntaxTree(): Promise<void> {
  if (!client || client.state !== State.Running) {
    vscode.window.showWarningMessage("Opal language server is not running.");
    return;
  }
  const editor = vscode.window.activeTextEditor;
  if (!editor || editor.document.languageId !== "crystal") {
    vscode.window.showInformationMessage("Open a Crystal (.cr) file to inspect its syntax tree.");
    return;
  }

  try {
    const sexp = await client.sendRequest<string>("opal/syntaxTree", {
      textDocument: { uri: editor.document.uri.toString() },
    });
    const baseName = path.basename(editor.document.fileName || "file.cr");
    const previewUri = vscode.Uri.parse(
      `${SYNTAX_SCHEME}://tree/${encodeURIComponent(baseName)}.sexp`,
    );
    previewProvider?.setContent(previewUri, `${sexp}\n`);

    const doc = await vscode.workspace.openTextDocument(previewUri);
    await vscode.window.showTextDocument(doc, {
      viewColumn: vscode.ViewColumn.Beside,
      preview: true,
      preserveFocus: true,
    });
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    vscode.window.showWarningMessage(`Opal: Show Syntax Tree failed — ${msg}`);
  }
}

async function runUpdateServer(context: vscode.ExtensionContext): Promise<void> {
  try {
    const installed = await vscode.window.withProgress(
      {
        location: vscode.ProgressLocation.Notification,
        title: "Opal: Downloading latest release...",
      },
      () => downloadLatestServer(context.globalStorageUri.fsPath, log),
    );
    const choice = await vscode.window.showInformationMessage(
      `Downloaded opal ${installed.version ?? ""} to ${installed.command}.`,
      "Restart Server",
    );
    if (choice === "Restart Server") {
      await startClient(context);
    }
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    vscode.window.showErrorMessage(`Opal: Download failed — ${msg}`);
  }
}

async function showStatusMenu(context: vscode.ExtensionContext): Promise<void> {
  const picked = await vscode.window.showQuickPick(
    [
      { label: "$(refresh) Restart Language Server", command: "opal.restartServer" },
      { label: "$(trash) Clear Cache & Re-index", command: "opal.clearCache" },
      { label: "$(code) Expand Macro at Cursor", command: "opal.expandMacro" },
      { label: "$(output) Show Server Logs", command: "opal.showOutput" },
      { label: "$(cloud-download) Download / Update Server Binary", command: "opal.updateServer" },
    ],
    { placeHolder: "Opal Actions" },
  );
  if (picked) {
    if (picked.command === "opal.restartServer") {
      await startClient(context);
    } else {
      await vscode.commands.executeCommand(picked.command);
    }
  }
}

export async function activate(context: vscode.ExtensionContext): Promise<void> {
  outputChannel = vscode.window.createOutputChannel("Opal Language Server");
  previewProvider = new OpalPreviewProvider();
  statusBar = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 50);
  statusBar.command = "opal._statusMenu";

  context.subscriptions.push(
    outputChannel,
    previewProvider,
    statusBar,
    vscode.languages.setLanguageConfiguration("crystal", CRYSTAL_LANGUAGE_CONFIG),
    vscode.workspace.registerTextDocumentContentProvider(MACRO_SCHEME, previewProvider),
    vscode.workspace.registerTextDocumentContentProvider(SYNTAX_SCHEME, previewProvider),
    vscode.commands.registerCommand("opal._statusMenu", () => showStatusMenu(context)),
    vscode.commands.registerCommand("opal.restartServer", () => startClient(context)),
    vscode.commands.registerCommand("opal.expandMacro", () => runExpandMacro()),
    vscode.commands.registerCommand("opal.clearCache", () => runClearCache()),
    vscode.commands.registerCommand("opal.showSyntaxTree", () => runShowSyntaxTree()),
    vscode.commands.registerCommand("opal.showOutput", () => outputChannel?.show(true)),
    vscode.commands.registerCommand("opal.updateServer", () => runUpdateServer(context)),
    vscode.workspace.onDidChangeConfiguration(async (event) => {
      if (!event.affectsConfiguration("opal")) {
        return;
      }
      if (affectsRestartSettings((s) => event.affectsConfiguration(s))) {
        const choice = await vscode.window.showInformationMessage(
          "An Opal setting changed that requires restarting the language server.",
          "Restart Server",
          "Later",
        );
        if (choice === "Restart Server") {
          await startClient(context);
        }
        return;
      }
      if (client && client.state === State.Running) {
        const config = vscode.workspace.getConfiguration("opal");
        await client.sendNotification("workspace/didChangeConfiguration", {
          settings: { opal: buildServerSettings(config) },
        });
      }
    }),
  );

  void checkExtensionConflicts(context);
  await startClient(context);
}

export async function deactivate(): Promise<void> {
  await stopClient();
}
