import { readFile } from "node:fs/promises";
import * as esbuild from "esbuild";
import copyStaticFiles from "esbuild-copy-static-files";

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

const config = {
  // The movie worker (video loop V5) is its own file: only a person who
  // sends a movie loads it.
  entryPoints: {
    app: "./js/app.js",
    movie_worker: "./js/movie_worker.js",
    seal_worker: "./js/seal_worker.js",
  },
  outdir: `${copyDest}/js`,
  bundle: true,
  // The outbox (Rust, built as WebAssembly) is put inside app.js as bytes.
  loader: { ".wasm": "binary" },
  minify: minify,
  sourcemap: sourcemap,
  plugins: [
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
  esbuild.build(config);
}
