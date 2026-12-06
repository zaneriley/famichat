// Packs and unpacks in a worker, so that the page does not stop while
// Lepton works, and bad bytes that stop the module stop only this worker.
// Messages: { id, op: "pack" | "unpack", bytes } => { id, bytes | null }.
import { load } from "./run.js";

const packing = fetch(new URL("famichat_packing.wasm", import.meta.url))
  .then((response) => response.arrayBuffer())
  .then(load);

self.onmessage = async ({ data: { id, op, bytes } }) => {
  let result;
  try {
    const module = await packing;
    result = op === "unpack" ? module.unpack(bytes) : module.pack(bytes);
  } catch {
    // The module stopped (a trap): its memory can be in any state, so this
    // worker ends and the page starts a new one.
    self.postMessage({ id, bytes: null, stopped: true });
    self.close();
    return;
  }
  self.postMessage({ id, bytes: result }, result ? [result.buffer] : []);
};
