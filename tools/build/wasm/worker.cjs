// Node host for one isolated, synchronous Opal session.
const { Worker, parentPort, workerData } = require("node:worker_threads");

if (workerData?.opalWorker && require.main === module) {
  require("./opal.cjs")(workerData.files).then(request => {
    parentPort.on("message", message => parentPort.postMessage(request(message)));
  }).catch(error => { throw error; });
} else {
  module.exports = function createWorker(files = {}) {
    const snapshot = structuredClone(files);
    const overlays = new Map();
    let current;
    let disposed = false;

    function stop(session, reason) {
      if (session.stopped) return session.stopped;
      for (const pending of session.pending.values()) pending.reject(reason);
      session.pending.clear();
      session.stopped = session.worker.terminate();
      return session.stopped;
    }

    function send(session, message) {
      if (session.stopped) return Promise.reject(new Error("Worker stopped"));
      const id = ++session.id;
      return new Promise((resolve, reject) => {
        session.pending.set(id, {resolve, reject});
        try {
          session.worker.postMessage({...message, v: 1, id});
        } catch (error) {
          session.pending.delete(id);
          reject(error);
        }
      });
    }

    function start() {
      const worker = new Worker(__filename, {workerData: {opalWorker: true, files: snapshot}});
      const session = {worker, id: 0, revision: 0, pending: new Map()};
      current = session;
      worker.on("message", reply => {
        const pending = session.pending.get(reply.id);
        if (!pending) return;
        session.pending.delete(reply.id);
        if (reply.error) {
          const error = new Error(reply.error);
          pending.reject(error);
          if (reply.error === "restart_required") stop(session, error);
        } else {
          pending.resolve(reply.result);
        }
      });
      worker.on("error", error => stop(session, error));
      worker.on("exit", () => stop(session, new Error("Worker exited")));
      const ready = send(session, {op: "init"});
      const restored = [ready];
      for (const [path, text] of overlays) {
        restored.push(send(session, {op: "open", path, text, revision: session.revision++}));
      }
      return Promise.all(restored).then(() => undefined);
    }

    function update(path, text) {
      if (disposed || current.stopped) return Promise.reject(new Error("Worker stopped"));
      if (typeof path !== "string" || !path.endsWith(".cr") ||
          path.split("/").some(s => !s || s === "." || s === ".." || /[\\\0]/.test(s))) {
        return Promise.reject(new Error("invalid_path"));
      }
      const closing = text === undefined;
      if (closing && !overlays.has(path)) return Promise.reject(new Error("not_open"));
      if (!closing && typeof text !== "string") return Promise.reject(new Error("invalid_request"));
      const op = closing ? "close" : overlays.has(path) ? "change" : "open";
      if (closing) overlays.delete(path);
      else overlays.set(path, text);
      const session = current;
      return send(session, {op, path, text, revision: session.revision++}).catch(error => {
        // Later requests already carry the next revision. Rebuild from editor text.
        stop(session, error);
        throw error;
      });
    }

    const client = {
      setText(path, text) {
        if (typeof text !== "string") return Promise.reject(new Error("invalid_request"));
        return update(path, text);
      },
      close(path) { return update(path); },
      async query(path, kind, position) {
        const session = current;
        const revision = session.revision;
        const result = await send(session, {op: "query", path, kind, revision,
          line: position?.line, column: position?.column});
        if (session !== current || session.stopped || revision !== session.revision) {
          throw new Error("stale_revision");
        }
        return result;
      },
      restart() {
        if (disposed) return Promise.reject(new Error("Worker stopped"));
        stop(current, new Error("Worker restarted"));
        return start();
      },
      async dispose() {
        disposed = true;
        await stop(current, new Error("Worker stopped"));
      },
    };
    return start().then(() => client, error => {
      stop(current, error);
      throw error;
    });
  };
}
