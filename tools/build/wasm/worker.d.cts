import opal = require("./opal.cjs");
declare function createWorker(files?: Record<string, string>): Promise<createWorker.Client>;
declare namespace createWorker {
  interface Client {
    setText(path: string, text: string): Promise<true>;
    close(path: string): Promise<true>;
    query(path: string, kind: "diagnostics"): Promise<unknown>;
    query(path: string, kind: "hover" | "definition" | "references" | "completion", position: opal.Position): Promise<unknown>;
    restart(): Promise<void>;
    dispose(): Promise<void>;
  }
}
export = createWorker;
