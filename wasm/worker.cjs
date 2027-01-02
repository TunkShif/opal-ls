const { Worker, parentPort, workerData } = require("node:worker_threads");

if (workerData?.opalWorker && require.main === module) {
  require("./opal.cjs")(workerData.files).then(request => {
    parentPort.on("message", message => parentPort.postMessage(request(message)));
  }).catch(error => { throw error; });
} else {
  module.exports = async function createWorker(files = {}) {
    const {default: createClient} = await import("./client.mjs");
    return createClient(files, (snapshot, reply, fail) => {
      const worker = new Worker(__filename, {workerData: {opalWorker: true, files: snapshot}});
      worker.on("message", reply);
      worker.on("messageerror", fail);
      worker.on("error", fail);
      worker.on("exit", () => fail(new Error("Worker exited")));
      return worker;
    });
  };
}
