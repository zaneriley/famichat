import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { openStore } from "../../js/encrypted_chat";
import { resume } from "../../js/hooks/session_resume_hook";

vi.mock("../../js/encrypted_chat", () => ({ openStore: vi.fn() }));

const root = {
  dataset: { deviceId: "device", login: "login", resume: "/session/resume" },
};
const run = () => resume(root, new AbortController().signal);
const fetchMock = vi.fn();
const store = { get: vi.fn(), close: vi.fn() };

beforeEach(() => {
  document.head.innerHTML = '<meta name="csrf-token" content="csrf">';
  vi.stubGlobal("navigator", {
    locks: { request: (_name, _options, f) => f() },
  });
  vi.stubGlobal("fetch", fetchMock);
  openStore.mockResolvedValue(store);
  store.get.mockResolvedValue("saved");
});
afterEach(() => {
  vi.unstubAllGlobals();
  vi.resetAllMocks();
  document.head.innerHTML = "";
});

it("leaves a copied session available to its original browser", async () => {
  store.get.mockResolvedValue(null);
  expect(await run()).toBe("missing");
  expect(fetchMock).not.toHaveBeenCalled();
  expect(store.close).toHaveBeenCalledOnce();
});

it.each([
  [204, "resume"],
  [409, "failed"],
  [401, "login"],
])("checks once after a lost response (%i)", async (status, result) => {
  fetchMock
    .mockRejectedValueOnce(new TypeError())
    .mockResolvedValueOnce({ status });
  expect(await run()).toBe(result);
  expect(
    fetchMock.mock.calls.map(([, init]) => JSON.parse(init.body).check),
  ).toEqual(["renew", "only"]);
});

it("does not present an old credential after waiting past cancellation", async () => {
  const controller = new AbortController();
  controller.abort();
  expect(await resume(root, controller.signal)).toBe("failed");
  expect(fetchMock).not.toHaveBeenCalled();
});
