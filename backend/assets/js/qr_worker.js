// Only loaded while linking. No camera frames leave this browser.
import jsQR from "jsqr";

self.onmessage = ({ data }) => {
  const { width, height } = data;
  const canvas = new OffscreenCanvas(width, height);
  const ctx = canvas.getContext("2d");
  ctx.drawImage(data, 0, 0);
  data.close();
  const pixels = ctx.getImageData(0, 0, width, height);
  self.postMessage(jsQR(pixels.data, width, height)?.data ?? "");
};
