// Plays a movie while it downloads (video loop V4), through the play
// worker (/play_worker.js): this page opens each segment in the client
// core and posts its file bytes to the worker, and the <video> reads
// `/play/<blob>` with ranges. See play_worker.js.

// Each segment of a file holds this many file bytes (famichat_mls_core
// blob.rs SEGMENT): the worker maps a range to its segment with it.
export const PLAIN_SEGMENT = 1024 * 1024;

import { CopyStream, mediaSourceOf } from "./copy_stream.js";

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
  track(worker, ref, mime);
  return `/play/${ref.blob}`;
}

// Tells the worker of a blob once, and gives it what came before. True
// when the blob is new to the worker.
function track(worker, ref, mime) {
  if (playing.has(ref.blob)) return false;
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
  return true;
}

/**
 * The pieces that play now: those with index 1, 2, ... without a gap, and
 * true when the last of them is the last piece of the copy.
 */
export function chainOf(pieces) {
  const inOrder = [];
  for (const piece of [...pieces].sort((a, b) => a.index - b.index)) {
    if (piece.index !== inOrder.length + 1) break;
    inOrder.push(piece);
  }
  return { inOrder, done: inOrder.at(-1)?.last === true };
}

/**
 * The URL a <video> plays a movie's display copy from while its pieces
 * come (video loop V7): `first` (the display copy) and then each of
 * `pieces` ({ index, last, blob, size }) as one movie. Call it again when
 * a piece came. Gives { url, fresh, done }: `fresh` are the blobs the
 * worker did not know (the caller fetches them, so the worker gets their
 * bytes); `done` is true when the last piece is known.
 * Null when this browser has no play worker.
 */
export async function playChain(first, pieces, mime) {
  const { inOrder: listed, done: all } = chainOf(pieces);
  // One <video> fed through Media Source, where there is one (video loop
  // V11): no second player, jumps at once in what has come.
  const MediaSourceType = mediaSourceOf();
  if (MediaSourceType) {
    let stream = streams.get(first.blob);
    if (!stream) {
      stream = new CopyStream(MediaSourceType);
      streams.set(first.blob, stream);
    }
    const fresh = stream.extend([first, ...listed], all);
    for (const ref of fresh) {
      byBlob.set(ref.blob, stream);
      for (const [n, bytes] of (downloads.get(ref.blob)?.parts ?? []).entries())
        if (bytes) stream.part(ref.blob, n, bytes);
    }
    return { url: stream.url, fresh, done: all, stream };
  }
  const worker = await playWorker();
  if (!worker) return null;
  const { inOrder, done } = chainOf(pieces);
  const refs = [first, ...inOrder];
  const fresh = refs.filter((ref) => track(worker, ref, mime));
  worker.postMessage({
    type: "chain",
    id: first.blob,
    mime,
    blobs: refs.map((ref) => ref.blob),
    done,
  });
  return { url: `/play/${first.blob}`, fresh, done };
}

// The copies played through Media Source: first blob -> stream, and each
// piece's blob -> its stream.
const streams = new Map();
const byBlob = new Map();

function post(blob, n, bytes) {
  byBlob.get(blob)?.part(blob, n, bytes);
  playing.get(blob)?.postMessage({ type: "part", id: blob, n, bytes });
}

/** The whole bytes of `blob` (a piece of a copy), when they are here. */
export function have(blob, bytes) {
  byBlob.get(blob)?.whole(blob, bytes);
}

/** fetchFile tells: segment `n` of `blob` opened to `bytes`. */
export function opened(blob, n, bytes) {
  if (!downloads.has(blob)) downloads.set(blob, { parts: [] });
  downloads.get(blob).parts[n] = bytes;
  post(blob, n, bytes);
}

/**
 * fetchFile tells: this device kept the whole file as a Blob (a movie it
 * sent, media round M4). A player gets it one segment at a time.
 */
export async function kept(blob, file) {
  downloads.delete(blob);
  if (!playing.has(blob)) return;
  for (let n = 0; n * PLAIN_SEGMENT < file.size; n++) {
    const part = file.slice(n * PLAIN_SEGMENT, (n + 1) * PLAIN_SEGMENT);
    post(blob, n, new Uint8Array(await part.arrayBuffer()));
  }
}

/** fetchFile tells: the whole file is here and checked, or it failed. */
export function finished(blob, ok, bytes = null) {
  downloads.delete(blob);
  if (ok && bytes) have(blob, bytes);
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
