// The seal worker (video loop V8, media round M4). It prepares the
// original of a movie apart from the page, and never holds it whole: it
// reads the picked file some bytes at a time, removes its metadata (the
// core's `MovieCleaner`) and seals it with a new key (the core's rules
// with the browser's AES-GCM, seal.js `sealTwice`). Each sealed segment
// leaves the worker when the page asks for it, for the upload.
//
// Message in:  { id, file }
// Message out: { id, made: { key, sha256, size, length } } (`length` is
//              that of the sealed blob), or { id, error }: the page then
//              prepares the movie itself.
// Then, for each segment:
// Message in:  { id, next: true }
// Message out: { id, segment } (transferred), then after the last one
//              { id, segment: null, kept } (`kept` is a Blob of the movie
//              without metadata, for this device's store), or
//              { id, error }.
// Message in:  { id, drop: true } after a failed upload: no answer.

import * as core from "../wasm/core/famichat_mls_core.js";
import { cleanedMovie, sealTwice } from "./seal";

const CORE_WASM = "/js/core/famichat_mls_core_bg.wasm";
let loading = null;
const jobs = new Map();

const close = (id) => {
  const job = jobs.get(id);
  jobs.delete(id);
  job?.sealed.free();
  job?.reader.free();
};

self.onmessage = async ({ data }) => {
  const { id } = data;
  try {
    if (data.file) {
      loading ??= core.default({ module_or_path: CORE_WASM });
      await loading;
      const reader = cleanedMovie(core, data.file);
      try {
        const job = { reader, kept: [] };
        // A Blob of Blobs: the browser keeps large ones on the disk.
        job.sealed = await sealTwice(core, reader, (text) =>
          job.kept.push(new Blob([text])),
        );
        jobs.set(id, job);
        const { key, sha256, size, length } = job.sealed;
        self.postMessage({ id, made: { key, sha256, size, length } });
      } catch (error) {
        reader.free();
        throw error;
      }
      return;
    }
    if (data.drop) return close(id);
    const job = jobs.get(id);
    if (!job) throw new Error("no such movie");
    const segment = await job.sealed.next();
    if (segment) {
      self.postMessage({ id, segment }, [segment.buffer]);
    } else {
      const kept = new Blob(job.kept);
      close(id);
      self.postMessage({ id, segment: null, kept });
    }
  } catch (error) {
    close(id);
    self.postMessage({ id, error: String(error?.message ?? error) });
  }
};
