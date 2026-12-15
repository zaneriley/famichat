import { encode } from "uqr";
import { capture } from "./camera";

export function draw(canvas, value) {
  const { size, data } = encode(value);
  canvas.width = canvas.height = (size + 8) * 6;
  const ctx = canvas.getContext("2d");
  ctx.fillStyle = "white";
  ctx.fillRect(0, 0, canvas.width, canvas.height);
  ctx.fillStyle = "black";
  data.forEach((row, y) => {
    row.forEach((bit, x) => {
      if (bit) ctx.fillRect((x + 4) * 6, (y + 4) * 6, 6, 6);
    });
  });
}

/**
 * @typedef {{kind: "decoded", text: string} | {kind: "unreadable"} |
 *   {kind: "cancelled"} | {kind: "failed", reason: "permission" | "missing" | "camera" | "reader"}} ReadResult
 */

/** @returns {Promise<ReadResult>} */
export function readPhoto(file, signal) {
  return read({ file, signal });
}

/** @returns {Promise<ReadResult>} */
export function scanCamera(video, signal) {
  return read({ video, signal });
}

// One worker per scan. Keep the wire format compatible with open tabs.
function read({ file, video, signal }) {
  return new Promise((resolve) => {
    let worker, camera;
    let done = false;
    function finish(result) {
      if (done) return;
      done = true;
      signal.removeEventListener("abort", cancel);
      document.removeEventListener("visibilitychange", visibility);
      window.removeEventListener("pagehide", cancel);
      camera?.stop();
      worker?.terminate();
      resolve(result);
    }
    // Only withdrawing the request cancels it. Camera APIs can also
    // report AbortError while a person is still trying to scan.
    const cancel = () => finish({ kind: "cancelled" });
    const fail = (reason) => finish({ kind: "failed", reason });
    const readerFailed = () => fail("reader");
    const visibility = () => {
      if (document.hidden) cancel();
    };
    if (signal.aborted || document.hidden) return cancel();
    signal.addEventListener("abort", cancel);
    document.addEventListener("visibilitychange", visibility);
    window.addEventListener("pagehide", cancel);
    try {
      worker = new Worker("/js/qr_worker.js");
      worker.onerror = worker.onmessageerror = readerFailed;
      worker.onmessage = ({ data }) => {
        if (done) return;
        if (typeof data !== "string") return readerFailed();
        if (data) return finish({ kind: "decoded", text: data });
        if (camera) camera.retry();
        else finish({ kind: "unreadable" });
      };
      if (video) {
        camera = capture(
          video,
          (bitmap) => worker.postMessage(bitmap, [bitmap]),
          fail,
        );
      } else worker.postMessage(file);
    } catch {
      readerFailed();
    }
  });
}
