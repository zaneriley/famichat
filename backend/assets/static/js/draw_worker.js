// Draws a picture smaller and encodes it, apart from the page (photo loop
// rounds 9 and 10): the page stays free to hand the message to the core.
// Messages: { id, bitmap | bytes, width, height, type, quality } and, with
// bytes, the JPEG decoder's { desiredWidth, desiredHeight } => { id, bytes,
// type } or { id, failed: true }. A bitmap is moved here; bytes are a JPEG,
// decoded here at a smaller scale and turned as its orientation says.
async function source({ bitmap, bytes, desiredWidth, desiredHeight }) {
  if (bitmap) return bitmap;
  if (self.ImageDecoder && desiredWidth) {
    const decoder = new ImageDecoder({
      data: bytes,
      type: "image/jpeg",
      desiredWidth,
      desiredHeight,
    });
    try {
      return (await decoder.decode()).image;
    } finally {
      decoder.close();
    }
  }
  return createImageBitmap(new Blob([bytes], { type: "image/jpeg" }), {
    imageOrientation: "from-image",
  });
}

self.onmessage = async ({ data }) => {
  const { id, width, height, type, quality } = data;
  try {
    const picture = await source(data);
    const canvas = new OffscreenCanvas(width, height);
    const context = canvas.getContext("2d");
    context.imageSmoothingQuality = "high";
    context.drawImage(picture, 0, 0, width, height);
    picture.close();
    const blob = await canvas.convertToBlob({ type, quality });
    const bytes = new Uint8Array(await blob.arrayBuffer());
    self.postMessage({ id, bytes, type: blob.type }, [bytes.buffer]);
  } catch {
    self.postMessage({ id, failed: true });
  }
};
