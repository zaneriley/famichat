import { playwright } from "@vitest/browser-playwright";
import { defineConfig } from "vitest/config";

const e2eGlob = "**/e2e/**/*.{test,spec}.{js,mjs,cjs,ts,mts,cts,jsx,tsx}";

export default defineConfig({
  test: {
    globals: true,
    coverage: {
      provider: "v8",
      exclude: [
        "node_modules/**",
        "dist/**",
        "**/index.js",
        "**/*.d.ts",
        "**/e2e/**",
      ],
    },
    projects: [
      {
        extends: true,
        test: {
          name: "unit",
          environment: "jsdom",
          exclude: ["**/node_modules/**", "**/dist/**", e2eGlob],
        },
      },
      {
        extends: true,
        test: {
          name: "e2e",
          include: [e2eGlob],
          passWithNoTests: true,
          browser: {
            enabled: true,
            provider: playwright(),
            headless: true,
            instances: [{ browser: "chromium" }],
          },
        },
      },
    ],
  },
});
