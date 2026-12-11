/**
 * A PDF without its metadata and old versions (`infra/pdf`, media round
 * M13; Z's decision of 2026-12-11: a Rust PDF library in a worker).
 *
 * The work runs in a worker (`/js/pdf/worker.js`), apart from the page
 * and the client core. `cleanPdf(bytes)` gives `{ what, bytes }`: `what`
 * is "clean" (the new file is in `bytes`), "locked" or "signed" (the file
 * cannot be written again and is to be sent as it is), or "refused" (not
 * a PDF that the module reads, or the module stopped). A worker that
 * stops is dropped; the next call starts a new one. The worker and its
 * 1.1 MB of WebAssembly load when the first PDF is picked.
 */
const WORKER = "/js/pdf/worker.js";
const REFUSED = { what: "refused", bytes: null };

// { worker, waiting: Map(id => resolve) } or null.
let started = null;
let next = 0;

function stop(stopped) {
  stopped.worker.terminate();
  if (started === stopped) started = null;
  for (const answer of stopped.waiting.values()) answer(REFUSED);
  stopped.waiting.clear();
}

function start() {
  const mine = {
    worker: new Worker(WORKER, { type: "module" }),
    waiting: new Map(),
  };
  mine.worker.onmessage = ({ data: { id, what, bytes, stopped } }) => {
    mine.waiting.get(id)?.({ what, bytes });
    mine.waiting.delete(id);
    if (stopped) stop(mine);
  };
  mine.worker.onerror = () => stop(mine);
  return mine;
}

export function cleanPdf(bytes) {
  if (typeof Worker === "undefined") return Promise.resolve(REFUSED);
  started ??= start();
  const mine = started;
  const id = next++;
  return new Promise((resolve) => {
    mine.waiting.set(id, resolve);
    // A copy goes to the worker; the caller keeps its bytes.
    mine.worker.postMessage({ id, bytes });
  });
}
