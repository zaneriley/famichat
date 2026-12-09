// The seal worker (video loop V8). It prepares the original of a movie
// apart from the page: reads the picked file, removes its metadata (the
// core's `movieWithoutMetadata`) and seals it with a new key (the core's
// `sealFile`). On the page these steps hold the thread for seconds with a
// large movie, and the pieces of the display copy wait behind them.
//
// Message in:  { id, file }
// Message out: { id, sealed: { bytes, blob, key, sha256, size } } (`bytes`
//              is the movie without metadata, `blob` what is uploaded; both
//              are transferred), or { id, error }. After an error the page
//              prepares the movie itself.

import init, {
  movieWithoutMetadata,
  sealFile,
} from "../wasm/core/famichat_mls_core.js";

const CORE_WASM = "/js/core/famichat_mls_core_bg.wasm";
let loading = null;

self.onmessage = async ({ data }) => {
  const { id, file } = data;
  try {
    loading ??= init({ module_or_path: CORE_WASM });
    await loading;
    const bytes = movieWithoutMetadata(
      new Uint8Array(await file.arrayBuffer()),
    );
    const sealed = sealFile(bytes);
    try {
      const out = {
        bytes,
        blob: sealed.takeBlob(),
        key: sealed.key,
        sha256: sealed.sha256,
        size: sealed.size,
      };
      self.postMessage({ id, sealed: out }, [
        out.bytes.buffer,
        out.blob.buffer,
      ]);
    } finally {
      sealed.free?.();
    }
  } catch (error) {
    self.postMessage({ id, error: String(error?.message ?? error) });
  }
};
