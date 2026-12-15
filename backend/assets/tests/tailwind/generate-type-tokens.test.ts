import path from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

// Mock fs module BEFORE importing the module under test
vi.mock("node:fs", () => ({
  default: {
    promises: {
      mkdir: vi.fn(),
      writeFile: vi.fn(),
    },
  },
  promises: {
    mkdir: vi.fn(),
    writeFile: vi.fn(),
  },
}));

import fs from "node:fs";
import * as generateTypeTokensModule from "../../tailwind/generate-type-tokens";

const { generateCSS, generateAndWriteCSS, writeCSS } = generateTypeTokensModule;

describe("Critical Functional Tests - generateCSS", () => {
  it("shares a single ordered type scale across scripts", () => {
    const css = generateCSS();
    const sizes = [...css.matchAll(/--fs-([\w-]+): (?:clamp\()?([.0-9]+)rem/g)];
    expect(sizes.map(([, name]) => name)).toEqual([
      "7xl",
      "6xl",
      "5xl",
      "4xl",
      "3xl",
      "2xl",
      "1xl",
      "md",
      "1xs",
      "2xs",
    ]);
    const min = sizes.map(([, , value]) => Number(value));
    expect(min.every((value, i) => !i || min[i - 1] > value)).toBe(true);
    expect(min.at(-1)).toBeGreaterThanOrEqual(13 / 16);
    expect(min[7]).toBe(17 / 16);
  });

  it("keeps font metrics available once", () => {
    const css = generateCSS();
    expect(css).toContain("--cheee-small-units-per-em: 1000;");
    expect(css.match(/--cheee-small-distance-top:/g)).toHaveLength(1);
    expect(css).toContain("--cheee-small-distance-bottom: 0.238;");
    expect(css).toContain("--noto-sans-jp-cap-height:");
    expect(css).toContain("--GT-Flexa-Trial-VF-ascent:");
  });

  it("should include semantic variable references", () => {
    const css = generateCSS();

    expect(css).toContain("line-height: var(--leading-body)");
    const [en, ja] = css.split(":root:lang(ja)");
    for (const role of ["body", "title", "label"]) {
      const value = (text) =>
        Number(text.split(`--leading-${role}: `)[1].split(";")[0]);
      expect(value(ja)).toBeGreaterThan(value(en));
    }
    const units = [...en.matchAll(/--space-[\w-]+: calc\((\d+)rlh \/ 12\)/g)];
    expect(units.map(([, steps]) => Number(steps))).toEqual([
      2, 3, 5, 8, 12, 18, 27, 40, 60,
    ]);
    expect(ja).not.toContain("--space-");
  });
});

describe("Critical Functional Tests - writeCSS", () => {
  const mockCSS = "/* Test CSS */";
  const expectedPath = path.resolve("css/_typography.css");

  beforeEach(() => {
    vi.clearAllMocks();
    fs.promises.mkdir.mockResolvedValue(undefined);
    fs.promises.writeFile.mockResolvedValue(undefined);
  });

  it("should write CSS to the correct file", async () => {
    await writeCSS(mockCSS);

    expect(fs.promises.mkdir).toHaveBeenCalledWith(path.dirname(expectedPath), {
      recursive: true,
    });
    expect(fs.promises.writeFile).toHaveBeenCalledWith(expectedPath, mockCSS);
  });

  it("should handle write errors gracefully", async () => {
    const error = new Error("Write failed");
    fs.promises.writeFile.mockRejectedValue(error);

    await expect(writeCSS(mockCSS)).rejects.toThrow(
      `Failed to write CSS file to ${expectedPath}: Write failed`,
    );
  });
});

describe("Integration Tests - generateAndWriteCSS", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    fs.promises.mkdir.mockResolvedValue(undefined);
    fs.promises.writeFile.mockResolvedValue(undefined);
  });

  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("should generate and write CSS successfully", async () => {
    const consoleLogSpy = vi.spyOn(console, "log").mockImplementation(() => {});

    await generateAndWriteCSS();

    expect(fs.promises.writeFile).toHaveBeenCalled();
    expect(consoleLogSpy).toHaveBeenCalledWith("CSS generation complete.");
  });

  it("should handle file system errors gracefully", async () => {
    const error = new Error("File system error");
    fs.promises.mkdir.mockRejectedValue(error);

    const consoleErrorSpy = vi
      .spyOn(console, "error")
      .mockImplementation(() => {});

    await expect(generateAndWriteCSS()).rejects.toThrow(
      "Failed to write CSS file to /app/assets/css/_typography.css: File system error",
    );
    expect(consoleErrorSpy).toHaveBeenCalledWith(
      "Failed to generate or write CSS:",
      "Failed to write CSS file to /app/assets/css/_typography.css: File system error",
    );
  });

  it("should use custom output path when provided", async () => {
    const customPath = "custom/path/styles.css";

    await generateAndWriteCSS({ outputPath: customPath });

    expect(fs.promises.mkdir).toHaveBeenCalledWith(path.dirname(customPath), {
      recursive: true,
    });
    expect(fs.promises.writeFile).toHaveBeenCalledWith(
      customPath,
      expect.any(String),
    );
  });
});
