import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { readPhoto, scanCamera } from "../../js/qr";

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
  await expect(first).rejects.toMatchObject({ name: "AbortError" });
  const second = scanCamera(video, new AbortController().signal);
  await vi.advanceTimersByTimeAsync(0);
  const current = video.srcObject;
  late.resolve(old);
  await vi.advanceTimersByTimeAsync(0);
  expect(old.getTracks()[0].stop).toHaveBeenCalledOnce();
  expect(video.srcObject).toBe(current);
  expect(workers[0].postMessage).not.toHaveBeenCalled();
  workers[1].onmessage({ data: "  unchanged  " });
  await expect(second).resolves.toBe("  unchanged  ");
  expect(current.getTracks()[0].stop).toHaveBeenCalledOnce();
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
  await expect(result).rejects.toMatchObject({ name: "AbortError" });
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
  await expect(result).rejects.toThrow();
  pending.resolve(bitmap);
  await vi.advanceTimersByTimeAsync(0);
  expect(bitmap.close).toHaveBeenCalledOnce();
  expect(workers[0].postMessage).not.toHaveBeenCalled();
  expect(video.srcObject).toBeNull();
});

it("discards stale photo results and distinguishes a miss from a broken image", async () => {
  const back = new AbortController();
  const file = new Blob();
  const first = readPhoto(file, back.signal);
  back.abort();
  const second = readPhoto(file, new AbortController().signal);
  workers[0].onmessage({ data: "stale" });
  workers[1].onmessage({ data: "" });
  await expect(first).rejects.toMatchObject({ name: "AbortError" });
  await expect(second).resolves.toBeNull();
  const third = readPhoto(file, new AbortController().signal);
  workers[2].onmessage({ data: null });
  await expect(third).rejects.toThrow();
  for (const worker of workers) expect(worker.terminate).toHaveBeenCalledOnce();
});

it("keeps worker creation and internal imports behind the QR entry point", () => {
  const owners = [];
  for (const name of readdirSync("js", { recursive: true })) {
    if (!/\.[jt]s$/.test(name)) continue;
    const source = readFileSync(join("js", name), "utf8");
    for (const _ of source.matchAll(/new Worker\(["']\/js\/qr_worker\.js["']/g))
      owners.push(name);
    if (name.startsWith("qr/")) {
      expect(source).not.toMatch(
        /from ["']\.\.\/.*(contact|device|core_client)/,
      );
    } else {
      expect(source).not.toMatch(/from ["'][^"']*\/qr\//);
    }
  }
  expect(owners).toEqual(["qr/index.js"]);
});
