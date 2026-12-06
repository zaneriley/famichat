/**
 * Packing: a JPEG made about one fifth smaller without loss (Lepton), and
 * made again byte for byte on the receiver (`infra/packing`).
 *
 * The work runs in a worker (`/js/packing/worker.js`), apart from the page
 * and the client core. `pack(bytes)` and `unpack(bytes)` give the new
 * bytes, or null when the module refuses them or stops. A worker that
 * stops is replaced at the next call.
 */
const WORKER = "/js/packing/worker.js";

let worker = null;
let next = 0;
const waiting = new Map();

function start() {
  const started = new Worker(WORKER, { type: "module" });
  started.onmessage = ({ data: { id, bytes, stopped } }) => {
    waiting.get(id)?.(bytes);
    waiting.delete(id);
    if (stopped) stop(started);
  };
  started.onerror = () => stop(started);
  return started;
}

function stop(stopped) {
  stopped.terminate();
  if (worker === stopped) worker = null;
  for (const answer of waiting.values()) answer(null);
  waiting.clear();
}

function ask(op, bytes) {
  worker ??= start();
  const id = next++;
  return new Promise((resolve) => {
    waiting.set(id, resolve);
    // A copy goes to the worker; the caller keeps its bytes.
    worker.postMessage({ id, op, bytes });
  });
}

export const pack = (bytes) => ask("pack", bytes);
export const unpack = (bytes) => ask("unpack", bytes);
