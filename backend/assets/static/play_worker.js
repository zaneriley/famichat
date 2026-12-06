// The play worker (video loop V4): plays a movie while it downloads.
//
// The page downloads a movie's blob segment by segment, opens each one in
// the client core (AES-GCM at its place) and posts the file bytes here.
// The <video> asks for `/play/<blob id>` with HTTP ranges; this worker
// answers each range from the segments it has, and waits for a segment
// that is still to come. No key, no token and no ciphertext come here:
// only the file bytes, which live as long as this worker.
//
// When the whole blob's SHA-256 fails (Z decision DV2), the page posts
// `stop` and every request after it fails, so the player stops.

const files = new Map();
// A range that waits longer than this for its segment fails (the <video>
// asks again, or shows an error).
const WAIT_MS = 30000;

self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (event) =>
  event.waitUntil(self.clients.claim()),
);

self.addEventListener("message", (event) => {
  if (event.origin && event.origin !== self.location.origin) return;
  const message = event.data ?? {};
  if (typeof message.id !== "string") return;
  if (message.type === "play") {
    if (!files.has(message.id))
      files.set(message.id, {
        size: message.size,
        step: message.step,
        type: message.mime,
        parts: [],
        stopped: false,
        waiters: new Set(),
      });
    return;
  }
  const file = files.get(message.id);
  if (!file) return;
  if (message.type === "part") {
    file.parts[message.n] = new Uint8Array(message.bytes);
  } else if (message.type === "stop") {
    file.stopped = true;
    file.parts = [];
  } else if (message.type === "drop") {
    files.delete(message.id);
  }
  for (const wake of file.waiters) wake();
});

self.addEventListener("fetch", (event) => {
  const url = new URL(event.request.url);
  if (url.origin !== self.location.origin) return;
  if (!url.pathname.startsWith("/play/")) return;
  event.respondWith(
    serve(url.pathname.slice(6), event.request.headers.get("range")),
  );
});

// The first and last byte asked for, or null for a range this worker does
// not serve.
function rangeOf(header, size) {
  if (!header) return [0, size - 1];
  const m = /^bytes=(\d*)-(\d*)$/.exec(header.trim());
  if (!m || (m[1] === "" && m[2] === "")) return null;
  if (m[1] === "") {
    const tail = Math.min(Number(m[2]), size);
    return [size - tail, size - 1];
  }
  const start = Number(m[1]);
  const end = m[2] === "" ? size - 1 : Math.min(Number(m[2]), size - 1);
  return start <= end ? [start, end] : null;
}

function partOf(file, n) {
  if (file.parts[n] || file.stopped) return Promise.resolve(file.parts[n]);
  return new Promise((done) => {
    const wake = () => {
      if (!file.parts[n] && !file.stopped) return;
      file.waiters.delete(wake);
      clearTimeout(timer);
      done(file.parts[n]);
    };
    const timer = setTimeout(() => {
      file.waiters.delete(wake);
      done(undefined);
    }, WAIT_MS);
    file.waiters.add(wake);
  });
}

async function serve(id, header) {
  const file = files.get(id);
  if (!file || file.stopped) return new Response(null, { status: 404 });
  const range = rangeOf(header, file.size);
  if (!range || range[0] >= file.size)
    return new Response(null, {
      status: 416,
      headers: { "Content-Range": `bytes */${file.size}` },
    });
  const [start, end] = range;
  // One segment at most per answer: the player asks again for the rest.
  const n = Math.floor(start / file.step);
  const part = await partOf(file, n);
  if (!part) return new Response(null, { status: 404 });
  const from = start - n * file.step;
  const to = Math.min(end - n * file.step + 1, part.length);
  const body = part.slice(from, to);
  return new Response(body, {
    status: 206,
    headers: {
      "Content-Type": file.type,
      "Content-Length": String(body.length),
      "Content-Range": `bytes ${start}-${start + body.length - 1}/${file.size}`,
      "Accept-Ranges": "bytes",
      "Cache-Control": "no-store",
    },
  });
}
