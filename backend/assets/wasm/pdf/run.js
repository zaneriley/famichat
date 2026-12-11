/**
 * The PDF module (`infra/pdf`) over its WebAssembly ABI. This file is
 * served as it is, not bundled: `worker.js` imports it in a worker, and the
 * tests import it in Node.
 *
 * `load(wasmBytes)` gives `{ clean(bytes) }`, which returns
 * `{ what, bytes }`: `what` is "clean" (with the new file in `bytes`),
 * "locked" or "signed" (the file is to be sent as it is), or "refused".
 *
 * The module is built for wasm32-wasip1, so it imports WASI functions.
 * These are the only ones that the standard library asks for here: a
 * clock, the empty environment, random bytes, and output that goes nowhere.
 */
const WHAT = ["refused", "clean", "locked", "signed"];

export async function load(wasmBytes) {
  let memory = null;
  const view = () => new DataView(memory.buffer);
  const wasi = {
    clock_time_get: (_id, _precision, at) => {
      view().setBigUint64(
        at,
        BigInt(Math.round(performance.now() * 1e6)),
        true,
      );
      return 0;
    },
    environ_get: () => 0,
    environ_sizes_get: (count, size) => {
      view().setUint32(count, 0, true);
      view().setUint32(size, 0, true);
      return 0;
    },
    fd_write: (_fd, _iovs, _count, written) => {
      view().setUint32(written, 0, true);
      return 0;
    },
    proc_exit: (code) => {
      throw new Error(`pdf stopped (${code})`);
    },
    random_get: (at, length) => {
      crypto.getRandomValues(new Uint8Array(memory.buffer, at, length));
      return 0;
    },
  };
  const { instance } = await WebAssembly.instantiate(wasmBytes, {
    wasi_snapshot_preview1: wasi,
  });
  const wasm = instance.exports;
  memory = wasm.memory;
  wasm._initialize?.();

  return {
    clean: (bytes) => {
      const at = wasm.pdf_alloc(bytes.length);
      new Uint8Array(memory.buffer, at, bytes.length).set(bytes);
      // The call takes the input buffer. The result is ours to free.
      const out = wasm.pdf_run(at, bytes.length);
      const what = WHAT[view().getUint8(out)] ?? "refused";
      const length = view().getUint32(out + 1, true);
      const result = new Uint8Array(memory.buffer, out + 5, length).slice();
      wasm.pdf_free(out, length + 5);
      return { what, bytes: what === "clean" ? result : null };
    },
  };
}
