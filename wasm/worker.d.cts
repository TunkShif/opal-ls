import opal = require("./opal.cjs");
declare function createWorker(files?: Record<string, string>): Promise<createWorker.Client>;
declare namespace createWorker {
  type Range = {start: opal.Position; end: opal.Position};
  type Location = {path: string; range: Range};
  type Diagnostic = {code: string; message: string; range: Range};
  interface Results {
    hover: {markdown: string; range: Range} | null;
    definition: Location[];
    references: Location[];
    completion: string[];
  }
  interface Client {
    setText(path: string, text: string): Promise<true>;
    close(path: string): Promise<true>;
    query(path: string, kind: "diagnostics"): Promise<Diagnostic[]>;
    query<K extends keyof Results>(path: string, kind: K, position: opal.Position): Promise<Results[K]>;
    restart(): Promise<void>;
    dispose(): Promise<void>;
  }
}
export = createWorker;
