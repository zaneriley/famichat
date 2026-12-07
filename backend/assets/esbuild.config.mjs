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
    copyStaticFiles({ dest: copyDest }),
    // The client core (2.2 MB of WebAssembly) is not put inside app.js: the
    // chat page fetches it from /js/core/ when it needs it.
    copyStaticFiles({ src: "./wasm/core", dest: `${copyDest}/js/core` }),
    // Packing (Lepton) runs in a worker from /js/packing/.
    copyStaticFiles({ src: "./wasm/packing", dest: `${copyDest}/js/packing` }),
  ],
};

if (watch) {
  const context = await esbuild.context({ ...config, logLevel: "info" });
  await context.watch();
} else {
  esbuild.build(config);
}
