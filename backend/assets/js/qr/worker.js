// esbuild drops the unselected branch, including its imports. Initialize
// once per worker and reuse the decoder for each frame and center retry.
let decode;
if (FAMICHAT_RUST_QR) {
  const qr = require("../../wasm/qr/famichat_qr.js");
  const bytes = require("../../wasm/qr/famichat_qr_bg.wasm");
  qr.initSync({ module: bytes });
  decode = qr.decode_rgba;
} else {
  const jsQR = require("jsqr");
  decode = (pixels, width, height) => jsQR(pixels, width, height)?.data;
}

function read(image, width, height, limit) {
  const scale = Math.min(1, limit / Math.max(width, height));
  const w = Math.max(1, Math.round(width * scale));
  const h = Math.max(1, Math.round(height * scale));
  const ctx = new OffscreenCanvas(w, h).getContext("2d");
  ctx.drawImage(
    image,
    (image.width - width) / 2,
    (image.height - height) / 2,
    width,
    height,
    0,
    0,
    w,
    h,
  );
  return decode(ctx.getImageData(0, 0, w, h).data, w, h) ?? "";
}

self.onmessage = async ({ data }) => {
  let image;
  try {
    image = data instanceof Blob ? await createImageBitmap(data) : data;
    const { width, height } = image;
    let code = read(image, width, height, 1280);
    // Shrinking an entire photo can merge adjacent squares in a dense
    // approval code. Read the center again at higher resolution.
    const side = Math.min(width, height, 1400);
    if (!code && Math.max(width, height) > 1280) {
      code = read(image, side, side, 1024);
    }
    self.postMessage(code);
  } catch {
    self.postMessage(null);
  } finally {
    image?.close();
  }
};
