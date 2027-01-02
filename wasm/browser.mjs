import createClient from "./client.mjs";

export default async function createWorker(files = {}) {
  return createClient(files, (snapshot, reply, fail) => {
    const worker = new Worker(new URL("./thread.mjs", import.meta.url), {type: "module"});
    worker.onmessage = ({data}) => {
      if (data.fatal) fail(new Error(data.fatal));
      else reply(data);
    };
    worker.onerror = event => fail(new Error(event.message || "Worker failed to load"));
    worker.onmessageerror = () => fail(new Error("Invalid worker message"));
    worker.postMessage(snapshot);
    return worker;
  });
}
