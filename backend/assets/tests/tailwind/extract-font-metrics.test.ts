import fs from "node:fs";
import path from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import {
  CSSParsingError,
  extractFontMetrics,
  type FontMetrics,
  generateFontMetricsJSON,
  getFontPathsFromCSS,
} from "../../tailwind/extract-font-metrics";

// The app uses system fonts. Exercise actual file parsing without requiring
// licensed fonts in the app or installed on the machine running the tests.
const webRoot = path.join(__dirname, "fixtures");
const cssFilePath = path.join(webRoot, "faces.css");
const fontsDirectory = path.join(webRoot, "fonts");

describe("getFontPathsFromCSS", () => {
  it("should extract font paths from a valid CSS file", () => {
    const fontPaths = getFontPathsFromCSS(cssFilePath);

    expect(Array.isArray(fontPaths)).toBe(true);
    expect(fontPaths.length).toBeGreaterThan(0);
    for (const fontPath of fontPaths) {
      expect(typeof fontPath).toBe("string");
      expect(fontPath).toMatch(/\.(woff2?|ttf|otf)$/i);
    }
  });

  it("should throw CSSParsingError for missing CSS file", () => {
    const invalidCssPath = path.resolve(__dirname, "../../css/nonexistent.css");
    expect(() => {
      getFontPathsFromCSS(invalidCssPath);
    }).toThrow(CSSParsingError);
  });

  it("should return an empty array when no @font-face declarations are found", () => {
    const emptyCssPath = path.resolve(__dirname, "../../css/empty.css");

    // Create an empty CSS file for this test
    fs.writeFileSync(emptyCssPath, "");

    try {
      const fontPaths = getFontPathsFromCSS(emptyCssPath);
      expect(Array.isArray(fontPaths)).toBe(true);
      expect(fontPaths.length).toBe(0);
    } finally {
      // Clean up: remove the temporary file
      fs.unlinkSync(emptyCssPath);
    }
  });

  it("should extract paths with different formats and multiple URLs", () => {
    const fontPaths = getFontPathsFromCSS(cssFilePath);
    expect(fontPaths).toContain("/fonts/tall.woff2");
    expect(fontPaths).toContain("/fonts/sample.woff");
  });

  it("should handle malformed @font-face declarations", () => {
    const malformedCssPath = path.resolve(
      __dirname,
      "../../css/malformed-fontface.css",
    );

    // Create a malformed CSS file for this test
    const malformedContent = `
        @font-face {
          font-family: 'Malformed Font';
          src: url('/fonts/malformed.woff2') format('woff2'),
          This line is malformed
          url('/fonts/malformed.woff') format('woff');
        }
        @font-face {
          font-family: 'Valid Font';
          src: url('/fonts/valid.woff2') format('woff2');
        }
      `;
    fs.writeFileSync(malformedCssPath, malformedContent);

    try {
      const fontPaths = getFontPathsFromCSS(malformedCssPath);
      expect(fontPaths.length).toBeGreaterThan(0);
      expect(fontPaths).toContain("/fonts/valid.woff2");
    } finally {
      // Clean up: remove the temporary file
      fs.unlinkSync(malformedCssPath);
    }
  });

  it("should resolve relative and absolute font paths correctly", () => {
    const fontPaths = getFontPathsFromCSS(cssFilePath, webRoot);
    expect(fontPaths).toHaveLength(3);
    for (const file of fontPaths) {
      expect(fs.existsSync(file)).toBe(true);
    }
  });
});

describe("extractFontMetrics", () => {
  it("should successfully extract metrics from a valid font file", () => {
    const fontPath = path.join(fontsDirectory, "tall.woff2");
    const metrics: FontMetrics = extractFontMetrics(fontPath);

    // Corrected property names
    expect(metrics).toHaveProperty("capHeight");
    expect(metrics).toHaveProperty("ascent");
    expect(metrics).toHaveProperty("descent");
    expect(metrics).toHaveProperty("xHeight");

    expect(typeof metrics.capHeight).toBe("number");
    expect(typeof metrics.ascent).toBe("number");
    expect(typeof metrics.descent).toBe("number");
    expect(typeof metrics.xHeight).toBe("number");

    // Ensure values are within expected ranges (0 to 1)
    expect(metrics.capHeight).toBeGreaterThan(0);
    expect(metrics.capHeight).toBeLessThanOrEqual(2);
    expect(metrics.ascent).toBeGreaterThan(0);
    expect(metrics.ascent).toBeLessThanOrEqual(2);
    expect(metrics.descent).toBeLessThanOrEqual(0); // descent usually negative
    expect(metrics.descent).toBeGreaterThanOrEqual(-2);
  });

  it("should handle missing font file gracefully", () => {
    const fontPath = path.join(fontsDirectory, "NonExistentFont.ttf");

    expect(() => {
      extractFontMetrics(fontPath);
    }).toThrowError(/ENOENT|no such file or directory/i);
  });

  it("should correctly extract metrics from different font formats", () => {
    for (const [file, capHeight] of [
      ["sample.ttf", 0.7],
      ["sample.woff", 0.7],
      ["tall.woff2", 0.8],
    ] as const) {
      expect(extractFontMetrics(path.join(fontsDirectory, file))).toEqual({
        unitsPerEm: 1000,
        capHeight,
        ascent: 0.95,
        descent: -0.22,
        xHeight: 0.5,
      });
    }
  });

  it("should produce consistent results across multiple runs", () => {
    const fontPath = path.join(fontsDirectory, "sample.woff");
    const metrics1: FontMetrics = extractFontMetrics(fontPath);
    const metrics2: FontMetrics = extractFontMetrics(fontPath);

    expect(metrics1).toEqual(metrics2);
  });
});

// Adding tests for generateFontMetricsJSON

describe("generateFontMetricsJSON", () => {
  const outputJsonPath = path.resolve(
    __dirname,
    "../../tailwind/font-metrics.test.json",
  );

  afterEach(() => {
    // Clean up after each test
    if (fs.existsSync(outputJsonPath)) {
      fs.unlinkSync(outputJsonPath);
    }
  });

  it("should successfully generate font-metrics.json with correct content", () => {
    generateFontMetricsJSON(cssFilePath, outputJsonPath, webRoot);

    expect(fs.existsSync(outputJsonPath)).toBe(true);

    const data = fs.readFileSync(outputJsonPath, "utf8");
    const metrics = JSON.parse(data);

    expect(metrics).toBeDefined();
    expect(Object.keys(metrics).length).toBeGreaterThan(0);

    // Check that metrics for known fonts are present
    expect(metrics).toHaveProperty("sample");
    expect(metrics).toHaveProperty("tall");
  });

  it("should handle missing CSS file gracefully", () => {
    const invalidCssPath = path.resolve(__dirname, "../../css/nonexistent.css");

    expect(() => {
      generateFontMetricsJSON(invalidCssPath, outputJsonPath, webRoot);
    }).toThrow(CSSParsingError);

    expect(fs.existsSync(outputJsonPath)).toBe(false);
  });

  it("should create an empty JSON file when no @font-face declarations are found", () => {
    const emptyCssPath = path.resolve(__dirname, "../../css/empty.css");
    // Create an empty CSS file
    fs.writeFileSync(emptyCssPath, "");

    try {
      generateFontMetricsJSON(emptyCssPath, outputJsonPath, webRoot);

      expect(fs.existsSync(outputJsonPath)).toBe(true);

      const data = fs.readFileSync(outputJsonPath, "utf8");
      const metrics = JSON.parse(data);

      expect(metrics).toEqual({});
    } finally {
      // Clean up
      fs.unlinkSync(emptyCssPath);
    }
  });

  it("should continue processing fonts even if one font causes an error", () => {
    const malformedCssPath = path.resolve(
      __dirname,
      "../../css/malformed-fontface.css",
    );
    // Create a CSS file with one valid and one invalid font path
    const cssContent = `
      @font-face {
        font-family: 'Valid Font';
        src: url('/fonts/sample.woff') format('woff');
      }
      @font-face {
        font-family: 'Invalid Font';
        src: url('/fonts/nonexistent-font.woff2') format('woff2');
      }
    `;
    fs.writeFileSync(malformedCssPath, cssContent);

    try {
      generateFontMetricsJSON(malformedCssPath, outputJsonPath, webRoot);

      expect(fs.existsSync(outputJsonPath)).toBe(true);

      const data = fs.readFileSync(outputJsonPath, "utf8");
      const metrics = JSON.parse(data);

      // Should only contain the valid font
      expect(metrics).toHaveProperty("sample");
      expect(metrics).not.toHaveProperty("nonexistent-font");
    } finally {
      // Clean up
      fs.unlinkSync(malformedCssPath);
    }
  });

  it("should generate correct metrics for fonts", () => {
    generateFontMetricsJSON(cssFilePath, outputJsonPath, webRoot);

    const data = fs.readFileSync(outputJsonPath, "utf8");
    const metrics = JSON.parse(data);

    for (const fontName in metrics) {
      if (Object.hasOwn(metrics, fontName)) {
        const fontMetrics = metrics[fontName];
        expect(fontMetrics.capHeight).toBeGreaterThan(0);
        expect(fontMetrics.capHeight).toBeLessThanOrEqual(1);
        expect(fontMetrics.ascent).toBeGreaterThan(0);
        expect(fontMetrics.ascent).toBeLessThanOrEqual(2);
        expect(fontMetrics.descent).toBeLessThanOrEqual(0);
        expect(fontMetrics.descent).toBeGreaterThanOrEqual(-1);
        expect(fontMetrics.xHeight).toBeGreaterThan(0);
        expect(fontMetrics.xHeight).toBeLessThanOrEqual(1);
      }
    }
  });

  it("should correctly serialize fontMetrics into JSON", () => {
    const fontMetrics = {
      sample: {
        unitsPerEm: 1000,
        capHeight: 0.64,
        ascent: 1.164,
        descent: -0.238,
        xHeight: 0.6,
      },
    };

    fs.writeFileSync(
      outputJsonPath,
      JSON.stringify(fontMetrics, null, 2),
      "utf8",
    );

    const writtenContent = fs.readFileSync(outputJsonPath, "utf8");
    const parsedContent = JSON.parse(writtenContent);

    expect(parsedContent).toEqual(fontMetrics);

    // Clean up
    fs.unlinkSync(outputJsonPath);
  });
});
