import { describe, expect, it } from "vitest";
import {
  canMakeSmaller,
  i420Bytes,
  layoutOf,
  scalePlane,
  smaller,
  turnPlane,
  weights,
} from "../../js/scale.js";

// A plane of bytes that are not the same anywhere (a small generator).
const noise = (length, seed = 7) => {
  const out = new Uint8Array(length);
  let state = seed;
  for (let i = 0; i < length; i += 1) {
    state = (state * 1103515245 + 12345) & 0x7fffffff;
    out[i] = state >> 16;
  }
  return out;
};

const scaled = (src, sw, sh, dw, dh) => {
  const out = new Uint8Array(dw * dh);
  scalePlane(src, 0, 1, sw, sw, sh, out, 0, dw, dh, new Uint8Array(sh * dw));
  return out;
};

describe("a frame is made smaller from its own planes (media round M11)", () => {
  it("the weights of each new sample sum to 256 and cover only samples inside the plane", () => {
    for (const [from, to, taps] of [
      [1920, 1280, 2],
      [1080, 720, 2],
      [3840, 1280, 3],
      [2160, 720, 3],
      [1280, 1280, 1],
      [848, 720, 3],
      [1001, 333, 5],
      [7, 3, 3],
      [2, 2, 1],
    ]) {
      const table = weights(from, to);
      expect(table.taps, `${from} to ${to}`).toBe(taps);
      for (let i = 0; i < to; i += 1) {
        let sum = 0;
        for (let k = 0; k < table.taps; k += 1)
          sum += table.weight[i * table.taps + k];
        expect(sum).toBe(256);
        expect(table.at[i]).toBeGreaterThanOrEqual(0);
        expect(table.at[i] + table.taps).toBeLessThanOrEqual(from);
      }
    }
  });

  it("a plane of one value keeps that value, at every size", () => {
    for (const value of [0, 1, 16, 128, 235, 255])
      for (const [sw, sh, dw, dh] of [
        [12, 8, 8, 6],
        [30, 20, 10, 7],
        [9, 9, 9, 9],
        [64, 36, 43, 24],
      ]) {
        const out = scaled(new Uint8Array(sw * sh).fill(value), sw, sh, dw, dh);
        expect([...new Set(out)]).toEqual([value]);
      }
  });

  it("half the size is the mean of each 4 samples; the same size is the same bytes", () => {
    const src = noise(16 * 10);
    const out = scaled(src, 16, 10, 8, 5);
    for (let y = 0; y < 5; y += 1)
      for (let x = 0; x < 8; x += 1) {
        const at = y * 2 * 16 + x * 2;
        const mean = (src[at] + src[at + 1] + src[at + 16] + src[at + 17]) / 4;
        // Two rounded steps: at most 1 from the exact mean.
        expect(Math.abs(out[y * 8 + x] - mean)).toBeLessThanOrEqual(1);
      }
    expect(scaled(src, 16, 10, 16, 10)).toEqual(src);
  });

  it("no new sample is outside the samples it covers", () => {
    const [sw, sh, dw, dh] = [48, 27, 32, 18];
    const src = noise(sw * sh, 3);
    const out = scaled(src, sw, sh, dw, dh);
    for (let y = 0; y < dh; y += 1)
      for (let x = 0; x < dw; x += 1) {
        const around = [];
        for (
          let j = Math.floor(y * 1.5);
          j < Math.min(sh, y * 1.5 + 1.5);
          j += 1
        )
          for (
            let i = Math.floor(x * 1.5);
            i < Math.min(sw, x * 1.5 + 1.5);
            i += 1
          )
            around.push(src[j * sw + i]);
        expect(out[y * dw + x]).toBeGreaterThanOrEqual(Math.min(...around));
        expect(out[y * dw + x]).toBeLessThanOrEqual(Math.max(...around));
      }
  });

  it("turns a plane clockwise by quarter turns", () => {
    // 3 wide, 2 high:  1 2 3
    //                  4 5 6
    const src = Uint8Array.from([1, 2, 3, 4, 5, 6]);
    const turned = (rotation) => {
      const out = new Uint8Array(6);
      turnPlane(src, 0, 3, 2, rotation, out, 0);
      return [...out];
    };
    // 2 wide, 3 high:  4 1 / 5 2 / 6 3
    expect(turned(90)).toEqual([4, 1, 5, 2, 6, 3]);
    expect(turned(180)).toEqual([6, 5, 4, 3, 2, 1]);
    // 3 6 / 2 5 / 1 4
    expect(turned(270)).toEqual([3, 6, 2, 5, 1, 4]);
    // Four quarter turns give the plane back.
    let plane = noise(5 * 4);
    const first = plane;
    for (const [w, h] of [
      [5, 4],
      [4, 5],
      [5, 4],
      [4, 5],
    ]) {
      const next = new Uint8Array(20);
      turnPlane(plane, 0, w, h, 90, next, 0);
      plane = next;
    }
    expect(plane).toEqual(first);
  });

  // An I420 picture and the same picture as NV12 (U and V in turns).
  const picture = (width, height) => {
    const cw = (width + 1) >> 1;
    const ch = (height + 1) >> 1;
    const i420 = noise(i420Bytes(width, height), 11);
    const nv12 = new Uint8Array(i420.length);
    nv12.set(i420.subarray(0, width * height));
    for (let i = 0; i < cw * ch; i += 1) {
      nv12[width * height + 2 * i] = i420[width * height + i];
      nv12[width * height + 2 * i + 1] = i420[width * height + cw * ch + i];
    }
    return { i420, nv12 };
  };

  it("an NV12 frame gives the same picture as the I420 frame", () => {
    for (const [width, height, toWidth, toHeight] of [
      [48, 26, 32, 18],
      [30, 18, 30, 18],
      [47, 27, 31, 17],
    ]) {
      const { i420, nv12 } = picture(width, height);
      for (const rotation of [0, 90, 180, 270]) {
        const [w, h] =
          rotation % 180 === 0 ? [toWidth, toHeight] : [toHeight, toWidth];
        const a = smaller(i420, "I420", width, height, w, h, rotation, {});
        const b = smaller(nv12, "NV12", width, height, w, h, rotation, {});
        expect(a.length).toBe(i420Bytes(w, h));
        expect(b).toEqual(a);
      }
    }
  });

  it("a frame of the same size, not turned, keeps its bytes; the rows buffer is used again", () => {
    const { i420 } = picture(32, 18);
    const room = {};
    expect(smaller(i420, "I420", 32, 18, 32, 18, 0, room)).toEqual(i420);
    const rows = room.rows;
    smaller(i420, "I420", 32, 18, 16, 10, 0, room);
    expect(room.rows).toBe(rows);
  });

  it("asks the browser for planes with no bytes between the rows", () => {
    expect(layoutOf("I420", 6, 4)).toEqual([
      { offset: 0, stride: 6 },
      { offset: 24, stride: 3 },
      { offset: 30, stride: 3 },
    ]);
    expect(layoutOf("NV12", 5, 3)).toEqual([
      { offset: 0, stride: 5 },
      { offset: 15, stride: 6 },
    ]);
    expect(i420Bytes(5, 3)).toBe(15 + 2 * 3 * 2);
  });

  it("takes only frames it can make: 8-bit Y, U, V, square pixels, no flip, no crop, never larger", () => {
    const frame = (more = {}) => ({
      format: "I420",
      visibleRect: { width: 1920, height: 1080 },
      displayWidth: 1920,
      displayHeight: 1080,
      ...more,
    });
    const wanted = (more = {}) => ({
      width: 1280,
      height: 720,
      rotation: 0,
      flip: false,
      crop: { left: 0, top: 0, width: 1920, height: 1080 },
      ...more,
    });
    const sideways = wanted({
      width: 720,
      height: 1280,
      rotation: 90,
      crop: { left: 0, top: 0, width: 1080, height: 1920 },
    });
    expect(canMakeSmaller(frame(), wanted())).toBe(true);
    expect(canMakeSmaller(frame({ format: "NV12" }), wanted())).toBe(true);
    expect(canMakeSmaller(frame(), sideways)).toBe(true);
    expect(canMakeSmaller(frame(), { ...sideways, rotation: 270 })).toBe(true);
    for (const [why, f, w] of [
      ["10 bits", frame({ format: "I420P10" }), wanted()],
      ["with transparency", frame({ format: "I420A" }), wanted()],
      ["RGB", frame({ format: "RGBA" }), wanted()],
      ["no format", frame({ format: null }), wanted()],
      ["pixels not square", frame({ displayWidth: 2560 }), wanted()],
      ["flipped", frame(), wanted({ flip: true })],
      [
        "cropped",
        frame(),
        wanted({ crop: { left: 8, top: 0, width: 1912, height: 1080 } }),
      ],
      ["crop of the other way up", frame(), wanted({ rotation: 90 })],
      ["larger", frame(), wanted({ width: 3840, height: 2160 })],
      ["another shape", frame(), wanted({ width: 1280, height: 1280 })],
      ["too small", frame(), wanted({ width: 1, height: 1 })],
      ["a turn that is no quarter turn", frame(), wanted({ rotation: 45 })],
    ])
      expect(canMakeSmaller(f, w), why).toBe(false);
  });
});
