// Makes a video frame smaller without a canvas (media round M11).
//
// The display copy of a movie is at most 720 pixels on its short side.
// The browser's canvas made each frame smaller before: in Chromium without
// a graphics card that held about 500 MiB more for any 1080p movie, for as
// long as the copy was made (verification/media/loop.md). Here the frame's
// own planes (one byte for each sample: Y, U, V) are made smaller with an
// area filter: each new sample is the mean of the old samples that it
// covers, by how much of each it covers. The result is an I420 frame. No
// colour is converted, so the colours stay as the decoder gave them.
//
// Pure functions on bytes: no browser types here (tests/js/scale.test.js).

/**
 * The area filter from `from` samples to `to` samples (to <= from): for
 * each new sample `i`, `taps` weights that sum to 256, for the old samples
 * from `at[i]` on.
 */
export function weights(from, to) {
  const step = from / to;
  const cover = (i, p) => {
    const start = i * step;
    const end = Math.min(from, start + step);
    return Math.max(0, Math.min(end, p + 1) - Math.max(start, p)) / step;
  };
  // The most old samples that one new sample covers.
  let taps = 1;
  for (let i = 0; i < to; i += 1) {
    const first = Math.floor(i * step + 1e-9);
    let last = first;
    while (last + 1 < from && cover(i, last + 1) > 1e-9) last += 1;
    taps = Math.max(taps, last - first + 1);
  }
  const at = new Int32Array(to);
  const weight = new Uint16Array(to * taps);
  for (let i = 0; i < to; i += 1) {
    at[i] = Math.min(Math.floor(i * step + 1e-9), from - taps);
    let sum = 0;
    let most = 0;
    for (let k = 0; k < taps; k += 1) {
      const w = Math.round(cover(i, at[i] + k) * 256);
      weight[i * taps + k] = w;
      sum += w;
      if (w > weight[i * taps + most]) most = k;
    }
    // Rounding must not make the picture lighter or darker.
    weight[i * taps + most] += 256 - sum;
  }
  return { at, weight, taps };
}

const tables = new Map();
function tableOf(from, to) {
  const key = `${from}:${to}`;
  if (!tables.has(key)) {
    // A movie has one size: a few tables are all there ever are.
    if (tables.size > 16) tables.clear();
    tables.set(key, weights(from, to));
  }
  return tables.get(key);
}

/**
 * Makes one plane smaller. The old plane is in `src` from `start`: `sh`
 * rows of `sw` samples, a row each `stride` bytes, a sample each `pitch`
 * bytes (2 for the U or V of an NV12 frame). The new plane goes to `dst`
 * from `to`: `dh` rows of `dw` bytes. `rows` is room for `sh * dw` bytes.
 */
export function scalePlane(
  src,
  start,
  pitch,
  stride,
  sw,
  sh,
  dst,
  to,
  dw,
  dh,
  rows,
) {
  const xs = tableOf(sw, dw);
  const ys = tableOf(sh, dh);
  const xt = xs.taps;
  const xw = xs.weight;
  const xa = xs.at;
  // Across: each old row becomes a row of the new width.
  for (let y = 0; y < sh; y += 1) {
    const row = start + y * stride;
    const out = y * dw;
    if (xt === 2) {
      for (let x = 0; x < dw; x += 1) {
        const a = row + xa[x] * pitch;
        const w = x * 2;
        rows[out + x] =
          (128 + src[a] * xw[w] + src[a + pitch] * xw[w + 1]) >> 8;
      }
    } else {
      for (let x = 0; x < dw; x += 1) {
        const a = row + xa[x] * pitch;
        const w = x * xt;
        let sum = 128;
        for (let k = 0; k < xt; k += 1) sum += src[a + k * pitch] * xw[w + k];
        rows[out + x] = sum >> 8;
      }
    }
  }
  // Down: the rows that each new row covers.
  const yt = ys.taps;
  const yw = ys.weight;
  const ya = ys.at;
  for (let y = 0; y < dh; y += 1) {
    const from = ya[y] * dw;
    const w = y * yt;
    const out = to + y * dw;
    if (yt === 2) {
      const w0 = yw[w];
      const w1 = yw[w + 1];
      const next = from + dw;
      for (let x = 0; x < dw; x += 1)
        dst[out + x] = (128 + rows[from + x] * w0 + rows[next + x] * w1) >> 8;
    } else {
      for (let x = 0; x < dw; x += 1) {
        let sum = 128;
        for (let k = 0; k < yt; k += 1)
          sum += rows[from + k * dw + x] * yw[w + k];
        dst[out + x] = sum >> 8;
      }
    }
  }
}

/**
 * Turns a plane of `w` x `h` bytes (in `src` from `start`) clockwise by
 * `rotation` degrees (90, 180 or 270) into `dst` from `to`.
 */
export function turnPlane(src, start, w, h, rotation, dst, to) {
  if (rotation === 180) {
    for (let i = 0, n = w * h; i < n; i += 1)
      dst[to + i] = src[start + n - 1 - i];
    return;
  }
  // The new plane is `h` wide and `w` high.
  for (let y = 0; y < w; y += 1) {
    for (let x = 0; x < h; x += 1) {
      const from = rotation === 90 ? (h - 1 - x) * w + y : x * w + (w - 1 - y);
      dst[to + y * h + x] = src[start + from];
    }
  }
}

const half = (n) => (n + 1) >> 1;

/** The bytes of an I420 picture of this size. */
export const i420Bytes = (width, height) =>
  width * height + 2 * half(width) * half(height);

/**
 * The plane places that `VideoFrame.copyTo` is asked for, for a frame of
 * `format` ("I420" or "NV12"): rows with no bytes between them.
 */
export function layoutOf(format, width, height) {
  const cw = half(width);
  const ch = half(height);
  const luma = { offset: 0, stride: width };
  if (format === "NV12")
    return [luma, { offset: width * height, stride: cw * 2 }];
  return [
    luma,
    { offset: width * height, stride: cw },
    { offset: width * height + cw * ch, stride: cw },
  ];
}

/**
 * An I420 picture of `toWidth` x `toHeight` from the frame bytes `src`
 * (laid out as `layoutOf(format, width, height)`), turned clockwise by
 * `rotation` degrees. `toWidth` and `toHeight` are the size after the
 * turn. `room` keeps buffers between frames (give the same object each
 * time).
 */
export function smaller(
  src,
  format,
  width,
  height,
  toWidth,
  toHeight,
  rotation,
  room,
) {
  const sideways = rotation === 90 || rotation === 270;
  // The size before the turn.
  const dw = sideways ? toHeight : toWidth;
  const dh = sideways ? toWidth : toHeight;
  const cw = half(width);
  const ch = half(height);
  const dcw = half(dw);
  const dch = half(dh);
  const need = Math.max(height * dw, 1);
  if (!room.rows || room.rows.length < need) room.rows = new Uint8Array(need);
  const out = new Uint8Array(i420Bytes(dw, dh));
  const u = width * height;
  scalePlane(src, 0, 1, width, width, height, out, 0, dw, dh, room.rows);
  if (format === "NV12") {
    scalePlane(src, u, 2, cw * 2, cw, ch, out, dw * dh, dcw, dch, room.rows);
    scalePlane(
      src,
      u + 1,
      2,
      cw * 2,
      cw,
      ch,
      out,
      dw * dh + dcw * dch,
      dcw,
      dch,
      room.rows,
    );
  } else {
    scalePlane(src, u, 1, cw, cw, ch, out, dw * dh, dcw, dch, room.rows);
    scalePlane(
      src,
      u + cw * ch,
      1,
      cw,
      cw,
      ch,
      out,
      dw * dh + dcw * dch,
      dcw,
      dch,
      room.rows,
    );
  }
  if (rotation === 0) return out;
  const turned = new Uint8Array(out.length);
  turnPlane(out, 0, dw, dh, rotation, turned, 0);
  turnPlane(out, dw * dh, dcw, dch, rotation, turned, dw * dh);
  turnPlane(
    out,
    dw * dh + dcw * dch,
    dcw,
    dch,
    rotation,
    turned,
    dw * dh + dcw * dch,
  );
  return turned;
}

/**
 * True when `smaller` can make this frame for what Mediabunny wants
 * (`wanted`: its transformation description): a frame of 8-bit Y, U, V
 * with square pixels, made smaller or kept, turned by quarter turns, and
 * nothing else (no flip, no crop, no other shape).
 */
export function canMakeSmaller(frame, wanted) {
  const { width, height } = frame.visibleRect ?? {};
  if (frame.format !== "I420" && frame.format !== "NV12") return false;
  if (frame.displayWidth !== width || frame.displayHeight !== height)
    return false;
  if (wanted.flip || ![0, 90, 180, 270].includes(wanted.rotation)) return false;
  const sideways = wanted.rotation === 90 || wanted.rotation === 270;
  const turnedWidth = sideways ? height : width;
  const turnedHeight = sideways ? width : height;
  const crop = wanted.crop;
  if (
    crop.left !== 0 ||
    crop.top !== 0 ||
    crop.width !== turnedWidth ||
    crop.height !== turnedHeight
  )
    return false;
  // Never larger; and the same shape, to the pixel that rounding allows.
  if (wanted.width > turnedWidth || wanted.height > turnedHeight) return false;
  if (wanted.width < 2 || wanted.height < 2) return false;
  const shape = Math.abs(
    wanted.width * turnedHeight - wanted.height * turnedWidth,
  );
  return shape <= Math.max(turnedWidth, turnedHeight);
}
