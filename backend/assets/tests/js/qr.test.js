import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { encode } from "uqr";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { readPhoto, scanCamera } from "../../js/qr";
import { decode_rgba, initSync } from "../../wasm/qr/famichat_qr.js";
import bytes from "../../wasm/qr/famichat_qr_bg.wasm";

const workers = [];
const video = { videoWidth: 960, videoHeight: 720, play: vi.fn() };
function stream() {
  const track = { stop: vi.fn(), addEventListener: vi.fn() };
  return { getTracks: () => [track], getVideoTracks: () => [track] };
}

beforeEach(() => {
  vi.useFakeTimers();
  workers.length = 0;
  vi.stubGlobal(
    "Worker",
    class {
      constructor() {
        workers.push(this);
      }
      postMessage = vi.fn();
      terminate = vi.fn();
    },
  );
  vi.stubGlobal("navigator", {
    mediaDevices: { getUserMedia: vi.fn().mockResolvedValue(stream()) },
  });
  vi.stubGlobal(
    "createImageBitmap",
    vi.fn().mockResolvedValue({ close: vi.fn() }),
  );
});

afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

it("releases a late camera grant without stopping the next preview", async () => {
  const late = Promise.withResolvers();
  const old = stream();
  navigator.mediaDevices.getUserMedia.mockReturnValueOnce(late.promise);
  const back = new AbortController();
  const first = scanCamera(video, back.signal);
  back.abort();
  await expect(first).resolves.toEqual({ kind: "cancelled" });
  const second = scanCamera(video, new AbortController().signal);
  await vi.advanceTimersByTimeAsync(0);
  const current = video.srcObject;
  late.resolve(old);
  await vi.advanceTimersByTimeAsync(0);
  expect(old.getTracks()[0].stop).toHaveBeenCalledOnce();
  expect(video.srcObject).toBe(current);
  expect(workers[0].postMessage).not.toHaveBeenCalled();
  workers[1].onmessage({ data: "  unchanged  " });
  await expect(second).resolves.toEqual({
    kind: "decoded",
    text: "  unchanged  ",
  });
  expect(current.getTracks()[0].stop).toHaveBeenCalledOnce();
});

it.each([
  ["AbortError", "camera"],
  ["NotAllowedError", "permission"],
  ["NotFoundError", "missing"],
  ["NotReadableError", "camera"],
])("reports a live camera %s while a scan is active", async (name, reason) => {
  navigator.mediaDevices.getUserMedia.mockRejectedValueOnce(
    new DOMException("", name),
  );
  const result = await scanCamera(video, new AbortController().signal);
  expect(result).toEqual({ kind: "failed", reason });
  expect(workers[0].terminate).toHaveBeenCalledOnce();
});

it("waits for a miss and cancels the pending retry on page hide", async () => {
  const result = scanCamera(video, new AbortController().signal);
  await vi.advanceTimersByTimeAsync(1000);
  const [worker] = workers;
  expect(worker.postMessage).toHaveBeenCalledOnce();
  expect(createImageBitmap).toHaveBeenCalledWith(video, 120, 0, 720, 720);
  worker.onmessage({ data: "" });
  await vi.advanceTimersByTimeAsync(150);
  expect(worker.postMessage).toHaveBeenCalledTimes(2);
  worker.onmessage({ data: "" });
  window.dispatchEvent(new Event("pagehide"));
  await expect(result).resolves.toEqual({ kind: "cancelled" });
  await vi.advanceTimersByTimeAsync(1000);
  expect(worker.postMessage).toHaveBeenCalledTimes(2);
  expect(video.srcObject).toBeNull();
  expect(worker.terminate).toHaveBeenCalledOnce();
});

it("closes an unfinished capture when the reader fails", async () => {
  const pending = Promise.withResolvers();
  const bitmap = { close: vi.fn() };
  createImageBitmap.mockReturnValueOnce(pending.promise);
  const result = scanCamera(video, new AbortController().signal);
  await vi.advanceTimersByTimeAsync(0);
  workers[0].onerror();
  await expect(result).resolves.toEqual({ kind: "failed", reason: "reader" });
  pending.resolve(bitmap);
  await vi.advanceTimersByTimeAsync(0);
  expect(bitmap.close).toHaveBeenCalledOnce();
  expect(workers[0].postMessage).not.toHaveBeenCalled();
  expect(video.srcObject).toBeNull();
});

it("discards stale photo results and distinguishes a miss from a reader failure", async () => {
  const back = new AbortController();
  const file = new Blob();
  const first = readPhoto(file, back.signal);
  back.abort();
  const second = readPhoto(file, new AbortController().signal);
  workers[0].onmessage({ data: "stale" });
  workers[1].onmessage({ data: "" });
  await expect(first).resolves.toEqual({ kind: "cancelled" });
  await expect(second).resolves.toEqual({ kind: "unreadable" });
  const third = readPhoto(file, new AbortController().signal);
  workers[2].onmessage({ data: null });
  await expect(third).resolves.toEqual({ kind: "failed", reason: "reader" });
  for (const worker of workers) expect(worker.terminate).toHaveBeenCalledOnce();
});

it("creates the QR worker in one place", () => {
  const owners = [];
  for (const name of readdirSync("js", { recursive: true })) {
    if (!/\.[jt]s$/.test(name)) continue;
    const source = readFileSync(join("js", name), "utf8");
    for (const _ of source.matchAll(/new Worker\(["']\/js\/qr_worker\.js["']/g))
      owners.push(name);
  }
  expect(owners).toEqual(["qr/index.js"]);
});

// The single-detector implementation missed this frame. Generate it from
// text so the test never needs a saved photo or a real device request.
it("reads a tilted 117-pixel code in a 640-pixel frame with the Rust reader", () => {
  initSync({ module: bytes });
  const text = `  ${"test frame ".repeat(26)}`;
  const { size, data } = encode(text);
  const frame = new Uint8Array(640 * 640 * 4).fill(50);
  expect(decode_rgba(frame, 640, 640)).toBeUndefined();
  expect(() => decode_rgba(frame, 640, 639)).toThrow();
  // Inverse rotation and the same four-module quiet zone used by draw().
  const scale = (size + 8) / 117;
  const c = Math.cos(0.18) * scale;
  const s = Math.sin(0.18) * scale;
  for (let y = -70; y <= 70; y++) {
    for (let x = -70; x <= 70; x++) {
      const row = Math.floor(y * c - x * s + size / 2);
      const col = Math.floor(x * c + y * s + size / 2);
      const start = 4 * ((320 + y) * 640 + 320 + x);
      frame.fill(data[row]?.[col] ? 0 : 255, start, start + 3);
      frame[start + 3] = 255;
    }
  }
  expect(decode_rgba(frame, 640, 640)).toBe(text);
});
