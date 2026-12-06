/**
 * Packing: a JPEG made about one fifth smaller without loss (Lepton), and
 * made again byte for byte on the receiver (`infra/packing`).
 *
 * The work runs in workers (`/js/packing/worker.js`), apart from the page
 * and the client core. `pack(bytes)` and `unpack(bytes)` give the new
 * bytes, or null when the module refuses them or stops. A worker that
 * stops is dropped; the next call starts a new one.
 *
 * Two workers at most: the display copy packs in one while the photo packs
 * in the other, so the copy is not held up behind the photo (photo loop
 * round 5).
 */
const WORKER = "/js/packing/worker.js";
const WORKERS = 2;

// Each: { worker, waiting: Map(id => resolve) }.
const workers = [];
let next = 0;

function start() {
  const started = {
    worker: new Worker(WORKER, { type: "module" }),
    waiting: new Map(),
  };
  started.worker.onmessage = ({ data: { id, bytes, stopped } }) => {
    started.waiting.get(id)?.(bytes);
    started.waiting.delete(id);
    if (stopped) stop(started);
  };
  started.worker.onerror = () => stop(started);
  workers.push(started);
  return started;
}

function stop(stopped) {
  stopped.worker.terminate();
  workers.splice(workers.indexOf(stopped), 1);
  for (const answer of stopped.waiting.values()) answer(null);
  stopped.waiting.clear();
}

// An idle worker, a new one while there are fewer than WORKERS, or the one
// with the least work.
function pick() {
  const idle = workers.find((w) => w.waiting.size === 0);
  if (idle) return idle;
  if (workers.length < WORKERS) return start();
  return workers.reduce((a, b) => (b.waiting.size < a.waiting.size ? b : a));
}

function ask(op, bytes) {
  const chosen = pick();
  const id = next++;
  return new Promise((resolve) => {
    chosen.waiting.set(id, resolve);
    // A copy goes to the worker; the caller keeps its bytes.
    chosen.worker.postMessage({ id, op, bytes });
  });
}

export const pack = (bytes) => ask("pack", bytes);
export const unpack = (bytes) => ask("unpack", bytes);

/**
 * Starts a worker now, so that its WebAssembly is loaded before the first
 * photo is sent or arrives (photo loop round 5).
 */
export function warm() {
  if (workers.length === 0) start();
}
