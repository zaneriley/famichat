// The memory that the page's own sealing of a whole file takes (seal.js
// `sealFile`: the core names each segment, the browser's AES-GCM seals
// it), as a multiple of the file. A check, not only a bench: it fails
// (exit 1) over LIMIT.
//
// tests/memory.rs measures the core's own cipher. The page has not used
// that cipher since media round M2 (it is the tests' second cipher), so
// those rows say nothing about the page (peer review 2026-12-11). This
// script runs the code the page runs. It runs in Node, not in a browser:
// the JavaScript and the core are the same files, the AES-GCM is Node's.
//
// How: a child process for each of two file sizes; each prints the most
// memory it had (max RSS). The multiple is the growth between the two
// sizes divided by the growth of the file, so what an idle process takes
// (about 50 MiB) does not count. Measured 2026-12-11: 1.99 to 2.03 in 3
// runs (the file and the blob). A third copy of the file gives 3.
//
// Usage: node verification/media/bench/seal_memory.mjs
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const SIZES_MIB = [64, 128];
const LIMIT = 2.2;
const here = dirname(fileURLToPath(import.meta.url));
const assets = resolve(here, "../../../backend/assets");

if (process.argv[2]) {
  const core = await import(resolve(assets, "wasm/core/famichat_mls_core.js"));
  core.initSync({
    module: readFileSync(resolve(assets, "wasm/core/famichat_mls_core_bg.wasm")),
  });
  const { sealFile } = await import(resolve(assets, "js/seal.js"));
  const bytes = new Uint8Array(Number(process.argv[2]) << 20);
  // Every page of the file is written, so that it is really held.
  for (let i = 0; i < bytes.length; i += 4096) bytes[i] = i >> 12;
  const sealed = await sealFile(core, bytes);
  if (sealed.blob.length < bytes.length) throw new Error("no blob");
  console.log(process.resourceUsage().maxRSS / 1024);
} else {
  const [small, large] = SIZES_MIB.map((mib) =>
    Number(
      execFileSync(process.execPath, [fileURLToPath(import.meta.url), mib], {
        stdio: ["ignore", "pipe", "ignore"],
      }),
    ),
  );
  const multiple = (large - small) / (SIZES_MIB[1] - SIZES_MIB[0]);
  const ok = multiple > 1.5 && multiple <= LIMIT;
  console.log(
    JSON.stringify({
      max_rss_mib: [Math.round(small), Math.round(large)],
      files_mib: SIZES_MIB,
      multiple: Number(multiple.toFixed(2)),
      limit: LIMIT,
      result: ok ? "pass" : "FAIL",
    }),
  );
  // Under 1.5 the measurement itself is wrong: the file and the blob are
  // both there at the end.
  process.exit(ok ? 0 : 1);
}
