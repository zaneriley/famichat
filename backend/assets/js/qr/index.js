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

export function readPhoto(file, signal) {
  return read({ file, signal });
}

export function scanCamera(video, signal) {
  return read({ video, signal });
}

// One worker per scan. Keep the wire format compatible with open tabs.
function read({ file, video, signal }) {
  return new Promise((resolve, reject) => {
    let worker, camera;
    let done = false;
    function finish(value, error) {
      if (done) return;
      done = true;
      signal.removeEventListener("abort", cancel);
      document.removeEventListener("visibilitychange", visibility);
      window.removeEventListener("pagehide", cancel);
      camera?.stop();
      worker?.terminate();
      if (error) reject(error);
      else resolve(value);
    }
    const cancel = () =>
      finish(null, new DOMException("Cancelled", "AbortError"));
    const visibility = () => {
      if (document.hidden) cancel();
    };
    if (signal.aborted || document.hidden) return cancel();
    signal.addEventListener("abort", cancel);
    document.addEventListener("visibilitychange", visibility);
    window.addEventListener("pagehide", cancel);
    try {
      worker = new Worker("/js/qr_worker.js");
      worker.onerror = worker.onmessageerror = () =>
        finish(null, new Error("QR reader failed"));
      worker.onmessage = ({ data }) => {
        if (done) return;
        if (typeof data !== "string")
          return finish(null, new Error("Invalid image"));
        if (!data && camera) return camera.retry();
        finish(data || null);
      };
      if (video) {
        camera = capture(
          video,
          (bitmap) => worker.postMessage(bitmap, [bitmap]),
          (error) => finish(null, error),
        );
      } else worker.postMessage(file);
    } catch (error) {
      finish(null, error);
    }
  });
}
