declare function createOpal(files?: Record<string, string>): Promise<createOpal.Request>;
declare namespace createOpal {
  type Envelope = { v: 1; id: number };
  type Document = { path: string; revision: number };
  type Position = { line: number; column: number };
  type Message = Envelope & (
    | { op: "init" }
    | (Document & (
        | { op: "open" | "change"; text: string }
        | { op: "close" }
        | { op: "query"; kind: "diagnostics" }
        | ({ op: "query"; kind: "hover" | "completion" | "definition" | "references" } & Position)
      ))
  );
  type Reply = { v: 1; id: number | null; revision: number } &
    ({ result: unknown } | { error: string });
  type Request = (message: Message) => Reply;
}
export = createOpal;
