// The most memory that one process takes to prepare the original of a
// movie for its upload, the two ways (media round M4, verification/media/
// loop.md):
//
//   whole  the way up to round M3: read the file, movieWithoutMetadata,
//          seal.js sealFile; the file, the clean movie and the blob are
//          all held;
//   parts  seal_worker.js from round M4: seal.js cleanedMovie + sealTwice;
//          the file is read 1 MiB at a time and each sealed segment is
//          let go when it is made (here: only its SHA-256 is kept).
//
// Each run is its own process, so "max_rss_mib" (the most memory that the
// process had, Node itself included; an idle Node with the core has about
// 60 MiB) is of that way only. Both print the start of the SHA-256 of the
// clean movie: it must be the same for the two ways. The parts way also
// checks that its segments are the blob that the message names.
//
// Usage: node verification/media/bench/memory.mjs 256 make /tmp/m.mp4
//        node verification/media/bench/sender.mjs whole /tmp/m.mp4
//        node verification/media/bench/sender.mjs parts /tmp/m.mp4
// Prints one JSON line.
import { createHash } from "node:crypto";
import { openAsBlob, readFileSync, statSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const dir =
  process.env.CORE_DIR ?? resolve(here, "../../../backend/assets/wasm/core");
const core = await import(resolve(dir, "famichat_mls_core.js"));
const wasm = core.initSync({
  module: readFileSync(resolve(dir, "famichat_mls_core_bg.wasm")),
});
const { cleanedMovie, sealFile, sealTwice } = await import(
  resolve(here, "../../../backend/assets/js/seal.js"),
);
const [way, path] = process.argv.slice(2);
const MIB = 1 << 20;
const start = wasm.memory.buffer.byteLength;
const clean = createHash("sha256");
const t0 = performance.now();
let first;
let sha256;
let segments = 0;

if (way === "whole") {
  const bytes = core.movieWithoutMetadata(new Uint8Array(readFileSync(path)));
  const sealed = await sealFile(core, bytes);
  first = performance.now() - t0;
  clean.update(bytes);
  sha256 = sealed.sha256;
  segments = Math.ceil(sealed.blob.length / (MIB + 16));
} else {
  const reader = cleanedMovie(core, await openAsBlob(path));
  const sealed = await sealTwice(core, reader, (text) => clean.update(text));
  // The message can go from here: the upload takes the rest of the time.
  first = performance.now() - t0;
  const blob = createHash("sha256");
  for (let part = await sealed.next(); part; part = await sealed.next()) {
    blob.update(part);
    segments++;
  }
  sha256 = sealed.sha256;
  if (Buffer.compare(blob.digest(), Buffer.from(sha256)) !== 0)
    throw new Error("the segments are not the blob of the message");
  sealed.free();
  reader.free();
}

console.log(
  JSON.stringify({
    way,
    file_mib: Math.round(statSync(path).size / MIB),
    ms_until_the_message_can_go: Math.round(first),
    ms_all: Math.round(performance.now() - t0),
    segments,
    core_grew_mib: Math.round((wasm.memory.buffer.byteLength - start) / MIB),
    max_rss_mib: Math.round(process.resourceUsage().maxRSS / 1024),
    clean_sha256: clean.digest("hex").slice(0, 16),
  }),
);
