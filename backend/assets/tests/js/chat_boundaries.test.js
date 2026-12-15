// @vitest-environment node
import { dirname, resolve } from "node:path";
import { build } from "esbuild";
import { expect, it } from "vitest";
import { chatBoundaries } from "../../chat_boundaries.mjs";

const entryPoints = [
  "js/chat_draft.js",
  "js/chat_progress.js",
  "js/dictation.js",
  "js/message_motion.js",
  "js/photo_stack.js",
  "js/message_view.js",
];

function bundle(plugins = [], entries = entryPoints) {
  return build({
    entryPoints: entries,
    bundle: true,
    outdir: "out",
    write: false,
    metafile: true,
    logLevel: "silent",
    plugins: [...plugins, chatBoundaries],
  });
}

it("builds the real standalone chat modules", async () => {
  await expect(bundle()).resolves.toMatchObject({ errors: [] });
});

it("requires the check to follow a renamed or removed module", async () => {
  await expect(bundle([], entryPoints.slice(1))).rejects.toThrow(
    "Missing chat boundary for js/chat_draft.js",
  );
});

it.each([
  ["message_view", 'import "./message_motion";', "js/message_motion.js"],
  ["message_motion", 'import "./safe_storage.js";', "js/safe_storage.js"],
  ["photo_stack", 'require("./chat_draft");', "js/chat_draft.js"],
  ["dictation", 'import("./bridge");', "fixture:bridge"],
  ["chat_draft", 'export * from "./dictation";', "js/dictation.js"],
])(
  "rejects an import in %s after module resolution",
  async (name, contents, target) => {
    const plantImport = {
      name: "plant-import",
      setup(builder) {
        builder.onLoad({ filter: new RegExp(`/js/${name}\\.js$`) }, (args) => ({
          contents,
          resolveDir: dirname(args.path),
        }));
        builder.onResolve({ filter: /^\.\/bridge$/ }, () => ({
          path: "bridge",
          namespace: "fixture",
        }));
        builder.onLoad({ filter: /.*/, namespace: "fixture" }, () => ({
          contents: 'import "./message_motion";',
          resolveDir: resolve("js"),
        }));
      },
    };
    await expect(bundle([plantImport])).rejects.toThrow(
      `js/${name}.js must stay independent. Move the import of ${target}`,
    );
  },
);
