// Plays a movie while it downloads (video loop V4), through the play
// worker (/play_worker.js): this page opens each segment in the client
// core and posts its file bytes to the worker, and the <video> reads
// `/play/<blob>` with ranges. See play_worker.js.

// Each segment of a file holds this many file bytes (famichat_mls_core
// blob.rs SEGMENT): the worker maps a range to its segment with it.
export const PLAIN_SEGMENT = 1024 * 1024;

const WORKER = "/play_worker.js";
let ready = null;

/** Registers the play worker once; gives it when it controls this page. */
export function playWorker(nav = globalThis.navigator) {
  if (!nav?.serviceWorker) return Promise.resolve(null);
  if (!ready) {
    ready = nav.serviceWorker
      .register(WORKER, { scope: "/" })
      .then(() => nav.serviceWorker.ready)
      .then(() => controller(nav))
      .catch((error) => {
        console.error("[player] no play worker", error);
        return null;
      });
  }
  return ready;
}

// The worker that controls this page: right after the first register it
// takes the page over (clients.claim), so wait for that, at most 3 s.
function controller(nav) {
  if (nav.serviceWorker.controller) return nav.serviceWorker.controller;
  return new Promise((done) => {
    const timer = setTimeout(() => done(nav.serviceWorker.controller), 3000);
    nav.serviceWorker.addEventListener(
      "controllerchange",
      () => {
        clearTimeout(timer);
        done(nav.serviceWorker.controller);
      },
      { once: true },
    );
  });
}

// The movies being played here: blob id -> the worker, and the parts sent.
const playing = new Map();
// The downloads under way here: blob id -> { parts: [file bytes per
// segment] }, so a movie that starts to play late gets what came before.
const downloads = new Map();

/**
 * The URL a <video> plays `ref` (a file reference) from while it
 * downloads, or null when this browser has no play worker.
 */
export async function playUrl(ref, mime) {
  const worker = await playWorker();
  if (!worker) return null;
  if (!playing.has(ref.blob)) {
    worker.postMessage({
      type: "play",
      id: ref.blob,
      size: ref.size,
      step: PLAIN_SEGMENT,
      mime,
    });
    playing.set(ref.blob, worker);
    const parts = downloads.get(ref.blob)?.parts ?? [];
    parts.forEach((bytes, n) => {
      post(ref.blob, n, bytes);
    });
  }
  return `/play/${ref.blob}`;
}

function post(blob, n, bytes) {
  playing.get(blob)?.postMessage({ type: "part", id: blob, n, bytes });
}

/** fetchFile tells: segment `n` of `blob` opened to `bytes`. */
export function opened(blob, n, bytes) {
  if (!downloads.has(blob)) downloads.set(blob, { parts: [] });
  downloads.get(blob).parts[n] = bytes;
  post(blob, n, bytes);
}

/** fetchFile tells: the whole file is here and checked, or it failed. */
export function finished(blob, ok, bytes = null) {
  downloads.delete(blob);
  if (!playing.has(blob)) return;
  if (!ok) {
    playing.get(blob).postMessage({ type: "stop", id: blob });
    playing.delete(blob);
    return;
  }
  // A file this device already kept: give the worker all of it.
  if (bytes)
    for (let n = 0; n * PLAIN_SEGMENT < bytes.length; n++)
      post(blob, n, bytes.slice(n * PLAIN_SEGMENT, (n + 1) * PLAIN_SEGMENT));
}
