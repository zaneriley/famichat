// Cleans a PDF in a worker, so that the page does not stop while the
// module works, and bad bytes that stop the module stop only this worker:
// the client core and its keys are in another one.
// Messages: { id, bytes } => { id, what, bytes | null }.
import { load } from "./run.js";

const pdf = fetch(new URL("famichat_pdf.wasm", import.meta.url))
  .then((response) => response.arrayBuffer())
  .then(load);

self.onmessage = async ({ data: { id, bytes } }) => {
  let result;
  try {
    result = (await pdf).clean(bytes);
  } catch {
    // The module stopped (a trap): its memory can be in any state, so this
    // worker ends and the page starts a new one.
    self.postMessage({ id, what: "refused", bytes: null, stopped: true });
    self.close();
    return;
  }
  self.postMessage(
    { id, ...result },
    result.bytes ? [result.bytes.buffer] : [],
  );
};
