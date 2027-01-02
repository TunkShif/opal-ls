import type { Client } from "./worker.cjs";
export default function createWorker(files?: Record<string, string>): Promise<Client>;
