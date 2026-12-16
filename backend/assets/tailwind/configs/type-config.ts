export interface LineHeightConfig {
  baseFontSize: number; // Base font size in rem units
  baseLineHeight: number; // Base line-height in rem units
  scalingFactor: number; // Factor to adjust line-height
  incrementStep: "whole" | "half" | "quarter"; // Line-height snapping increment
  incrementMethod: "latin" | "cjk";
}

// The app uses one size scale. Language changes the space between lines,
// never the size of a person's messages or the width of an icon.
export const typeConfig = {
  minWidth: 320,
  maxWidth: 1440,
  minTypeScale: 1.125,
  maxTypeScale: 1.25,
  minFontSize: 17,
  maxFontSize: 17,
  positiveSteps: 7,
  negativeSteps: 2,
  relativeTo: "viewport" as const,
  typeLabels: [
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
  ],
};

export const leading = {
  en: { title: 1.25, label: 1.35, body: 1.5 },
  ja: { title: 1.4, label: 1.5, body: 1.65 },
};

// Twelfths of the root line. A default English line is 24 CSS pixels.
// Text padding inside a control can use its own lh directly.
export const spacing = {
  "3xs": 2,
  "2xs": 3,
  "1xs": 5,
  md: 8,
  "1xl": 12,
  "2xl": 18,
  "3xl": 27,
  "4xl": 40,
  "5xl": 60,
};
