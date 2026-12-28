import * as vscode from "vscode";
export {
  ExpandMacroEntry,
  ExpandMacroLocation,
  ExpandMacroResult,
  ExpandMacroStep,
  formatMacroExpansion,
} from "./format";

export const MACRO_SCHEME = "opal-macro";
export const SYNTAX_SCHEME = "opal-syntax";

export class OpalPreviewProvider implements vscode.TextDocumentContentProvider {
  private readonly contents = new Map<string, string>();
  private readonly emitter = new vscode.EventEmitter<vscode.Uri>();

  readonly onDidChange = this.emitter.event;

  setContent(uri: vscode.Uri, content: string): void {
    this.contents.set(uri.toString(), content);
    this.emitter.fire(uri);
  }

  provideTextDocumentContent(uri: vscode.Uri): string {
    return this.contents.get(uri.toString()) ?? "";
  }

  dispose(): void {
    this.emitter.dispose();
    this.contents.clear();
  }
}
