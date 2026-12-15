import { readFile } from "node:fs/promises";
import * as esbuild from "esbuild";
import copyStaticFiles from "esbuild-copy-static-files";

import { chatBoundaries } from "./chat_boundaries.mjs";

const copyDest = "../priv/static";

let minify = false;
let sourcemap = true;
let watch = true;

if (process.env.NODE_ENV === "production") {
  minify = true;
  sourcemap = false;
  watch = false;
}

// Mediabunny 1.66.5 gives every sound sample the length of a long first
// sample (a phone movie's first sound sample is often longer than the
// rest): after a long step, its muxer keeps that step as the least length
// of each next sample. A copy then shows 108 s for a movie of 20 s, with
// late sound (found on the Mac Studio, 2026-12-07). The least length is
// for video with frames out of order; a sound sample always lasts until
// the next one. The build fails when the text to change is not found, so
// a new Mediabunny cannot go in without a look at this.
const mediabunnySoundLength = {
  name: "mediabunny-sound-length",
  setup(build) {
    build.onLoad(
      {
        filter:
          /mediabunny[\\/]dist[\\/]modules[\\/]src[\\/]isobmff[\\/]isobmff-muxer\.js$/,
      },
      async (args) => {
        const source = await readFile(args.path, "utf8");
        const found = source.match(
          /Math\.max\(nextTimestampInTimescale - Math\.round\(trackData\.lastTimescaleUnits\),[^;]*?lastDecodeStep\);/g,
        );
        if (found?.length !== 1)
          throw new Error("mediabunny: the sample length rule was not found");
        return {
          contents: source.replace(
            found[0],
            "Math.max(nextTimestampInTimescale - Math.round(trackData.lastTimescaleUnits), trackData.type === 'audio' ? 1 : lastDecodeStep);",
          ),
          loader: "js",
        };
      },
    );
  },
};

// Select a single decoder when building the worker. No runtime switch.
const reader = process.env.FAMICHAT_QR_READER ?? "jsqr";
if (reader !== "jsqr" && reader !== "rust")
  throw new Error("FAMICHAT_QR_READER must be jsqr or rust");
const rustQR = reader === "rust";

// Check resolved imports on every build, including the watch loop. A bare
// side-effect import and a require() cross exactly the same boundary.
const qrBoundary = {
  name: "qr-boundary",
  setup(build) {
    build.onEnd(({ metafile, errors }) => {
      if (errors.length) return;
      for (const [from, input] of Object.entries(metafile.inputs)) {
        const inside = from.startsWith("js/qr/");
        for (const { path: to } of input.imports) {
          const internal = to.startsWith("js/qr/") || to.startsWith("wasm/qr/");
          if (
            !inside &&
            from.startsWith("js/") &&
            to !== "js/qr/index.js" &&
            (internal || to.includes("node_modules/uqr/"))
          ) {
            throw new Error(`${from} must use js/qr/index.js instead of ${to}`);
          }
          if (inside && !internal && !to.includes("node_modules/"))
            throw new Error(
              `QR must stay independent of app code: ${from} imports ${to}`,
            );
        }
      }
      // A second decoder once survived minification even though it never ran.
      for (const output of Object.values(metafile.outputs)) {
        const worker = output.entryPoint === "js/qr/worker.js";
        const sources = Object.keys(output.inputs);
        const js = sources.some((file) => file.includes("node_modules/jsqr/"));
        const wasm = sources.some((file) => file.startsWith("wasm/qr/"));
        if (js !== (worker && !rustQR) || wasm !== (worker && rustQR))
          throw new Error(
            `Only the QR worker may contain the selected decoder (${reader})`,
          );
      }
      if (!watch) console.log(`QR worker verified (${reader})`);
    });
  },
};

const config = {
  define: { FAMICHAT_RUST_QR: String(rustQR) },
  // The movie worker (video loop V5) is its own file: only a person who
  // sends a movie loads it.
  entryPoints: {
    app: "./js/app.js",
    qr_worker: "./js/qr/worker.js",
    movie_worker: "./js/movie_worker.js",
    seal_worker: "./js/seal_worker.js",
  },
  outdir: `${copyDest}/js`,
  bundle: true,
  metafile: true,
  // Each WebAssembly import stays in the bundle that uses it.
  loader: { ".wasm": "binary" },
  minify: minify,
  sourcemap: sourcemap,
  plugins: [
    chatBoundaries,
    qrBoundary,
    mediabunnySoundLength,
    copyStaticFiles({ dest: copyDest }),
    // The client core (2.2 MB of WebAssembly) is not put inside app.js: the
    // chat page fetches it from /js/core/ when it needs it.
    copyStaticFiles({ src: "./wasm/core", dest: `${copyDest}/js/core` }),
    // Packing (Lepton) runs in a worker from /js/packing/.
    copyStaticFiles({ src: "./wasm/packing", dest: `${copyDest}/js/packing` }),
    // The PDF module (lopdf) runs in a worker from /js/pdf/.
    copyStaticFiles({ src: "./wasm/pdf", dest: `${copyDest}/js/pdf` }),
  ],
};

if (watch) {
  const context = await esbuild.context({ ...config, logLevel: "info" });
  await context.watch();
} else {
  await esbuild.build(config);
}
