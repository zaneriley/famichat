// The seal worker (video loop V8). It prepares the original of a movie
// apart from the page: reads the picked file, removes its metadata (the
// core's `movieWithoutMetadata`) and seals it with a new key (the core's
// rules with the browser's AES-GCM, seal.js). On the page these steps hold the thread for seconds with a
// large movie, and the pieces of the display copy wait behind them.
//
// Message in:  { id, file }
// Message out: { id, sealed: { bytes, blob, key, sha256, size } } (`bytes`
//              is the movie without metadata, `blob` what is uploaded; both
//              are transferred), or { id, error }. After an error the page
//              prepares the movie itself.

import * as core from "../wasm/core/famichat_mls_core.js";
import { sealFile } from "./seal";

const CORE_WASM = "/js/core/famichat_mls_core_bg.wasm";
let loading = null;

self.onmessage = async ({ data }) => {
  const { id, file } = data;
  try {
    loading ??= core.default({ module_or_path: CORE_WASM });
    await loading;
    const bytes = core.movieWithoutMetadata(
      new Uint8Array(await file.arrayBuffer()),
    );
    const sealed = await sealFile(core, bytes);
    const out = { bytes, ...sealed };
    self.postMessage({ id, sealed: out }, [out.bytes.buffer, out.blob.buffer]);
  } catch (error) {
    self.postMessage({ id, error: String(error?.message ?? error) });
  }
};
