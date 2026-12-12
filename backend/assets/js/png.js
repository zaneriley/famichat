/**
 * Writes a PNG from pixels (media loop, 2026-12-11). The browser's canvas
 * cannot do this for a picture with see-through pixels: it keeps each
 * colour times its alpha, so the colours do not come back the same. This
 * writer takes the pixels as they are (RGBA, 8 bits each, alpha apart).
 *
 * The file has only the three parts a PNG needs (IHDR, IDAT, IEND): no
 * text, no time, no other metadata.
 */

const CRC = Uint32Array.from({ length: 256 }, (_, n) => {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  return c >>> 0;
});

function chunk(name, data) {
  const out = new Uint8Array(12 + data.length);
  const view = new DataView(out.buffer);
  view.setUint32(0, data.length);
  for (let i = 0; i < 4; i++) out[4 + i] = name.charCodeAt(i);
  out.set(data, 8);
  let crc = 0xffffffff;
  for (let i = 4; i < 8 + data.length; i++)
    crc = CRC[(crc ^ out[i]) & 0xff] ^ (crc >>> 8);
  view.setUint32(8 + data.length, (crc ^ 0xffffffff) >>> 0);
  return out;
}

// Each row with the filter (none, left, up) that gives the smallest sum
// of its bytes read as signed numbers: the usual choice of PNG writers.
function filtered(width, height, rgba) {
  const stride = width * 4;
  const out = new Uint8Array((stride + 1) * height);
  const tries = [0, 1, 2].map(() => new Uint8Array(stride));
  for (let y = 0; y < height; y++) {
    const row = y * stride;
    let best = 0;
    let least = Infinity;
    for (let filter = 0; filter < 3; filter++) {
      const line = tries[filter];
      let sum = 0;
      for (let x = 0; x < stride; x++) {
        const left = x >= 4 ? rgba[row + x - 4] : 0;
        const up = y > 0 ? rgba[row + x - stride] : 0;
        const from = filter === 0 ? 0 : filter === 1 ? left : up;
        const value = (rgba[row + x] - from) & 0xff;
        line[x] = value;
        sum += value < 128 ? value : 256 - value;
      }
      if (sum < least) {
        least = sum;
        best = filter;
      }
    }
    out[y * (stride + 1)] = best;
    out.set(tries[best], y * (stride + 1) + 1);
  }
  return out;
}

// The bytes as a zlib stream, by the browser's own compressor.
async function deflated(bytes) {
  const stream = new CompressionStream("deflate");
  const writer = stream.writable.getWriter();
  const written = writer.write(bytes).then(() => writer.close());
  const chunks = [];
  const reader = stream.readable.getReader();
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(value);
  }
  await written;
  return join(chunks);
}

function join(parts) {
  const out = new Uint8Array(parts.reduce((n, part) => n + part.length, 0));
  let at = 0;
  for (const part of parts) {
    out.set(part, at);
    at += part.length;
  }
  return out;
}

/** The PNG file (bytes) of `{ width, height, rgba }`. */
export async function pngOf({ width, height, rgba }) {
  if (
    !Number.isInteger(width) ||
    !Number.isInteger(height) ||
    width < 1 ||
    height < 1 ||
    rgba.length !== width * height * 4
  )
    throw new Error("png: wrong size");
  const header = new Uint8Array(13);
  const view = new DataView(header.buffer);
  view.setUint32(0, width);
  view.setUint32(4, height);
  header.set([8, 6, 0, 0, 0], 8);
  const packed = await deflated(filtered(width, height, rgba));
  return join([
    Uint8Array.of(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a),
    chunk("IHDR", header),
    chunk("IDAT", packed),
    chunk("IEND", new Uint8Array(0)),
  ]);
}
