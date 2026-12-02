import { afterEach, describe, expect, it, vi } from "vitest";
import { memoryStorage, readStorage } from "../../js/safe_storage.js";

describe("readStorage", () => {
  afterEach(() => vi.restoreAllMocks());

  it("gives the browser storage when the browser allows it", () => {
    expect(readStorage("localStorage")).toBe(window.localStorage);
  });

  it("gives a storage in memory when reading it throws", () => {
    vi.spyOn(window, "localStorage", "get").mockImplementation(() => {
      throw new DOMException("blocked", "SecurityError");
    });
    const storage = readStorage("localStorage");
    storage.setItem("a", 1);
    expect(storage.getItem("a")).toBe("1");
    expect(storage.length).toBe(1);
    expect(storage.key(0)).toBe("a");
    storage.removeItem("a");
    expect(storage.getItem("a")).toBeNull();
  });

  it("memory storage starts empty", () => {
    expect(memoryStorage().length).toBe(0);
  });
});
