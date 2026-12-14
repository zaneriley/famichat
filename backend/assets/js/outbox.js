/**
 * Outbox: the sender's list of messages that the server has not yet shown.
 *
 * The outbox is Rust code (`infra/outbox`), built as WebAssembly
 * (`wasm/famichat_outbox.wasm`, made by `scripts/build-outbox-wasm.sh`).
 * This file only carries JSON across the boundary. It holds no rule.
 *
 * `step(state, event)` returns `{ state, effects, stored }`:
 *   state    the next state: `{ entries, online }`
 *   effects  send text `{ type: "send", cid, body }` or upload `{ type: "upload", cid }`
 *   stored   text entries for local storage. Files stay in IndexedDB by cid.
 *
 * The rules, the events and the entry statuses are in
 * `infra/outbox/src/lib.rs`. See `infra/outbox/tests/model.rs` for text and
 * `infra/outbox/tests/mixed.rs` for mixed queues.
 */
import wasmBytes from "../wasm/famichat_outbox.wasm";

const encoder = new TextEncoder();
const decoder = new TextDecoder();

let wasm = null;

/** Resolves when `step` can be called. */
export const ready = WebAssembly.instantiate(wasmBytes, {}).then(
  ({ instance }) => {
    wasm = instance.exports;
  },
);

export const isReady = () => wasm !== null;

export const initialState = () => ({ entries: [], online: false });

export function step(state, event) {
  if (wasm === null) throw new Error("outbox: not loaded yet");

  const input = encoder.encode(JSON.stringify({ state, event }));
  const inputAt = wasm.outbox_alloc(input.length);
  new Uint8Array(wasm.memory.buffer, inputAt, input.length).set(input);

  // The call takes the input buffer. The result is ours to free.
  const outputAt = wasm.outbox_step(inputAt, input.length);
  const length = new DataView(wasm.memory.buffer).getUint32(outputAt, true);
  const text = decoder.decode(
    new Uint8Array(wasm.memory.buffer, outputAt + 4, length),
  );
  wasm.outbox_free(outputAt, length + 4);

  const result = JSON.parse(text);
  if (result.error) throw new Error(`outbox: ${result.error}`);
  return result;
}
