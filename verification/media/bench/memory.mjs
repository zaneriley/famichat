// Peak memory and time of the core's media steps as the page runs them
// (ratchet rounds, verification/media/loop.md): the WebAssembly core from
// backend/assets/wasm/core in Node, with a movie of SIZE MiB (one sound
// track, 512-byte samples).
//
// The memory of a WebAssembly module only grows, so its size after a step
// is the most that the core held up to then. "held by the page" is the sum
// of the buffers that the page's own code holds at that time (the picked
// file, the clean movie, the blob).
//
//   sender   = the seal worker: movieWithoutMetadata, then seal.js sealFile
//   receiver = fetchFile: seal.js fileOpener, push for each segment, finish
//
// Usage: node verification/media/bench/memory.mjs [SIZE in MiB, default 64]
// Prints one JSON line.
//        node verification/media/bench/memory.mjs SIZE make FILE
// only writes the movie to FILE (for sender.mjs).
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const dir =
  process.env.CORE_DIR ?? resolve(here, "../../../backend/assets/wasm/core");
const core = await import(resolve(dir, "famichat_mls_core.js"));
const wasm = core.initSync({
  module: readFileSync(resolve(dir, "famichat_mls_core_bg.wasm")),
});
const { fileOpener, sealFile } = await import(
  resolve(here, "../../../backend/assets/js/seal.js"),
);
const MIB = 1 << 20;
const held = () => wasm.memory.buffer.byteLength;
const start = held();

const be = (n) => [n >>> 24, (n >>> 16) & 255, (n >>> 8) & 255, n & 255];
function box(kind, ...parts) {
  const size = 8 + parts.reduce((a, p) => a + p.length, 0);
  const out = new Uint8Array(size);
  out.set(be(size));
  out.set(Buffer.from(kind, "latin1"), 4);
  let at = 8;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
}
const full = (...parts) => [new Uint8Array(4), ...parts];

function movie(mib) {
  const size = 512;
  const samples = (mib * MIB) / size;
  const perChunk = 8;
  const chunks = samples / perChunk;
  const ftyp = box("ftyp", Buffer.from("isom\0\0\0\0isom", "latin1"));
  const base = ftyp.length + 8;
  const sizes = new Uint8Array(8 + samples * 4);
  const view = new DataView(sizes.buffer);
  view.setUint32(4, samples);
  for (let i = 0; i < samples; i++) view.setUint32(8 + i * 4, size);
  const offsets = new Uint8Array(4 + chunks * 4);
  const o = new DataView(offsets.buffer);
  o.setUint32(0, chunks);
  for (let c = 0; c < chunks; c++)
    o.setUint32(4 + c * 4, base + c * perChunk * size);
  const stbl = box(
    "stbl",
    box("stsd", ...full(be(0))),
    box("stsz", ...full(sizes)),
    box("stsc", ...full(be(1), be(1), be(perChunk), be(1))),
    box("stco", ...full(offsets)),
  );
  const moov = box(
    "moov",
    box("mvhd", ...full(new Uint8Array(96))),
    box(
      "trak",
      box("tkhd", ...full(new Uint8Array(80))),
      box(
        "mdia",
        box("mdhd", ...full(new Uint8Array(20))),
        box(
          "hdlr",
          ...full(be(0), Buffer.from("soun", "latin1"), new Uint8Array(13)),
        ),
        box("minf", box("smhd", ...full(new Uint8Array(4))), stbl),
      ),
    ),
  );
  const data = new Uint8Array(samples * size);
  for (let i = 0; i < data.length; i += 4096) data[i] = i >>> 12;
  return Buffer.concat([ftyp, box("mdat", data), moov]);
}

const mib = Number(process.argv[2] ?? 64);
const file = new Uint8Array(movie(mib));
if (process.argv[3] === "make") {
  writeFileSync(process.argv[4], file);
  process.exit(0);
}
const time = (step) => {
  const t = performance.now();
  const out = step();
  return [out, Math.round(performance.now() - t)];
};

// Sender (seal_worker.js): clean in the core, seal with seal.js.
const [clean, cleanMs] = time(() => core.movieWithoutMetadata(file));
const afterClean = held();
let t = performance.now();
const sealed = await sealFile(core, clean);
const sealMs = Math.round(performance.now() - t);
const sender = held();
const { blob, key, sha256, size } = sealed;

// Receiver (encrypted_chat.js fetchFile).
const before = held();
const segments = core.blobSegments(size);
t = performance.now();
const opener = fileOpener(core, key, sha256, size);
const opened = new Uint8Array(size);
{
  const step = MIB + 16;
  let at = 0;
  for (let n = 0; n < segments; n++) {
    const plain = await opener.push(blob.subarray(n * step, (n + 1) * step));
    opened.set(plain, at);
    at += plain.length;
  }
  opener.finish();
  opener.free();
}
const openMs = Math.round(performance.now() - t);
const same =
  opened.length === clean.length && Buffer.compare(opened, clean) === 0;

const x = (bytes) => Number((bytes / file.length).toFixed(2));
console.log(
  JSON.stringify({
    file_bytes: file.length,
    blob_bytes: blob.length,
    sender_ms: { clean: cleanMs, seal: sealMs },
    receiver_ms: { open: openMs },
    core_x_file: {
      after_clean: x(afterClean - start),
      sender_peak: x(sender - start),
      receiver_growth: x(held() - before),
    },
    page_x_file: {
      sender: x(file.length + clean.length + blob.length),
      receiver: x(blob.length / segments + opened.length),
    },
    opened_same: same,
  }),
);
if (!same) process.exit(1);
