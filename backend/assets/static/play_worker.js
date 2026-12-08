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
// Movies in pieces (video loop V7): the id of the first blob -> { blobs:
// [blob ids, in order], done: every piece is listed, type, waiters }. Each
// blob is also in `files`.
const chains = new Map();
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
  if (message.type === "chain") {
    const chain = chains.get(message.id) ?? { waiters: new Set() };
    chain.blobs = message.blobs.filter((id) => typeof id === "string");
    chain.done = message.done === true;
    chain.type = message.mime;
    chains.set(message.id, chain);
    for (const wake of chain.waiters) wake();
    return;
  }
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
  const id = url.pathname.slice(6);
  const range = event.request.headers.get("range");
  event.respondWith(chains.has(id) ? serveChain(id, range) : serve(id, range));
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

// A movie in pieces. While pieces are still to come, its length is not
// known: the answer is the whole movie as one stream (no ranges), each
// segment as soon as it is here. Once every piece is listed, the answer is
// a range of the pieces put end to end, like `serve`.
function serveChain(id, header) {
  const chain = chains.get(id);
  const known = chain.blobs.map((blob) => files.get(blob));
  if (known.some((file) => !file || file.stopped))
    return new Response(null, { status: 404 });
  return chain.done ? rangeOfChain(chain, known, header) : stream(chain);
}

// The pieces end to end, each with the empty part that `stream` puts after
// it: the browser reads a movie again (a replay, a jump) at the positions
// it knows from the stream, so both must give the same bytes.
async function rangeOfChain(chain, known, header) {
  const size = known.reduce((n, file) => n + file.size + FREE_BLOCK.length, 0);
  const range = rangeOf(header, size);
  if (!range || range[0] >= size)
    return new Response(null, {
      status: 416,
      headers: { "Content-Range": `bytes */${size}` },
    });
  const [start, end] = range;
  // The piece (or the empty part after it) that holds `start`, and one
  // segment of it at most.
  let before = 0;
  let body = null;
  for (const file of known) {
    if (start < before + file.size) {
      const n = Math.floor((start - before) / file.step);
      const part = await partOf(file, n);
      if (!part) return new Response(null, { status: 404 });
      const from = start - before - n * file.step;
      const to = Math.min(end - before - n * file.step + 1, part.length);
      body = part.slice(from, to);
      break;
    }
    before += file.size;
    if (start < before + FREE_BLOCK.length) {
      body = FREE_BLOCK.slice(start - before, end - before + 1);
      break;
    }
    before += FREE_BLOCK.length;
  }
  return new Response(body, {
    status: 206,
    headers: {
      "Content-Type": chain.type,
      "Content-Length": String(body.length),
      "Content-Range": `bytes ${start}-${start + body.length - 1}/${size}`,
      "Accept-Ranges": "bytes",
      "Cache-Control": "no-store",
    },
  });
}

// The next piece of a chain, when it is listed; null at the end.
function pieceOf(chain, at) {
  if (at < chain.blobs.length)
    return Promise.resolve(files.get(chain.blobs[at]));
  if (chain.done) return Promise.resolve(null);
  return new Promise((done, failed) => {
    const wake = () => {
      if (at >= chain.blobs.length && !chain.done) return;
      chain.waiters.delete(wake);
      clearTimeout(timer);
      done(at < chain.blobs.length ? files.get(chain.blobs[at]) : null);
    };
    const timer = setTimeout(() => {
      chain.waiters.delete(wake);
      failed(new Error("no piece in time"));
    }, WAIT_MS);
    chain.waiters.add(wake);
  });
}

// An empty MP4 part (`free`) of 32 KiB.
const FREE_BLOCK = new Uint8Array(32 * 1024);
FREE_BLOCK.set([0, 0, 0x80, 0, 0x66, 0x72, 0x65, 0x65]);

function stream(chain) {
  let at = 0;
  let n = 0;
  const body = new ReadableStream({
    async pull(controller) {
      try {
        for (;;) {
          const file = await pieceOf(chain, at);
          if (file === null) return controller.close();
          if (!file) throw new Error("piece not known");
          if (n * file.step >= file.size) {
            at += 1;
            n = 0;
            // Chrome uses the bytes of a stream only in whole blocks of
            // 32 KiB: the end of a piece (with most of its sound, when
            // the sound comes after the picture) waited for the next
            // piece, and playback stopped for 0.25 s (Mac Studio,
            // 2026-12-07). An empty part of that size pushes it through.
            return controller.enqueue(FREE_BLOCK.slice());
          }
          const part = await partOf(file, n);
          if (!part) throw new Error("no segment in time");
          n += 1;
          return controller.enqueue(part);
        }
      } catch (error) {
        controller.error(error);
      }
    },
  });
  return new Response(body, {
    status: 200,
    headers: { "Content-Type": chain.type, "Cache-Control": "no-store" },
  });
}
