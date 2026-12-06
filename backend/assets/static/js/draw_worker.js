// Draws a picture smaller and encodes it, apart from the page (photo loop
// round 9): the page stays free to hand the message to the core.
// Messages: { id, bitmap, width, height, type, quality } (the bitmap is
// moved here) => { id, bytes, type } or { id, failed: true }.
self.onmessage = async ({
  data: { id, bitmap, width, height, type, quality },
}) => {
  try {
    const canvas = new OffscreenCanvas(width, height);
    canvas.getContext("2d").drawImage(bitmap, 0, 0, width, height);
    bitmap.close();
    const blob = await canvas.convertToBlob({ type, quality });
    const bytes = new Uint8Array(await blob.arrayBuffer());
    self.postMessage({ id, bytes, type: blob.type }, [bytes.buffer]);
  } catch {
    self.postMessage({ id, failed: true });
  }
};
