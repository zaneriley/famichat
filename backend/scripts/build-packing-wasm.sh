#!/usr/bin/env bash
# Builds packing (infra/packing, Lepton) as WebAssembly for the browser.
#
#   scripts/build-packing-wasm.sh           build, then write assets/wasm/packing/famichat_packing.wasm
#   scripts/build-packing-wasm.sh --check   build, then fail if the file in the repository differs
#
# The target is wasm32-wasip1, not wasm32-unknown-unknown: Lepton's encoder
# reads the clock. assets/js/packing.js gives the few WASI functions. The
# build is the same on each machine: pinned toolchain, locked dependencies,
# and no local paths in the output.
set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target_file="${backend_dir}/assets/wasm/packing/famichat_packing.wasm"
cargo_home="${CARGO_HOME:-${HOME}/.cargo}"

cd "${backend_dir}/infra"

# simd128: Lepton's model uses SIMD; packing is 10 to 20% faster with it
# (photo loop round 5). Every browser that the app supports has wasm SIMD
# (Chrome 91, Firefox 89, Safari 16.4).
RUSTFLAGS="-C target-feature=+simd128 --remap-path-prefix=${cargo_home}=/cargo --remap-path-prefix=${backend_dir}=/famichat" \
  cargo build --locked --release --target wasm32-wasip1 --package famichat_packing

built="${CARGO_TARGET_DIR:-${backend_dir}/infra/target}/wasm32-wasip1/release/famichat_packing.wasm"

sum() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

if [ "${1:-}" = "--check" ]; then
  if [ ! -f "${target_file}" ] || [ "$(sum "${built}")" != "$(sum "${target_file}")" ]; then
    echo "assets/wasm/packing/famichat_packing.wasm does not match infra/packing." >&2
    echo "  built:      $(sum "${built}")" >&2
    echo "  repository: $([ -f "${target_file}" ] && sum "${target_file}" || echo missing)" >&2
    echo "Run scripts/build-packing-wasm.sh and commit the file." >&2
    exit 1
  fi
  echo "famichat_packing.wasm matches the source ($(sum "${built}"), $(wc -c <"${built}" | tr -d ' ') bytes)"
else
  mkdir -p "$(dirname "${target_file}")"
  cp "${built}" "${target_file}"
  echo "wrote assets/wasm/packing/famichat_packing.wasm ($(sum "${built}"), $(wc -c <"${built}" | tr -d ' ') bytes)"
fi
