#!/usr/bin/env bash
# Builds the PDF module (infra/pdf, lopdf) as WebAssembly for the browser.
#
#   scripts/build-pdf-wasm.sh           build, then write assets/wasm/pdf/famichat_pdf.wasm
#   scripts/build-pdf-wasm.sh --check   build, then fail if the file in the repository differs
#
# The target is wasm32-wasip1, not wasm32-unknown-unknown: the PDF
# library's dependencies ask the system for random bytes (only its
# encryption code uses them, and this module never writes a locked file).
# assets/wasm/pdf/run.js gives the few WASI functions. The build is the
# same on each machine: pinned toolchain, locked dependencies, and no local
# paths in the output.
set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target_file="${backend_dir}/assets/wasm/pdf/famichat_pdf.wasm"
cargo_home="${CARGO_HOME:-${HOME}/.cargo}"

cd "${backend_dir}/infra"

RUSTFLAGS="--remap-path-prefix=${cargo_home}=/cargo --remap-path-prefix=${backend_dir}=/famichat" \
  cargo build --locked --release --target wasm32-wasip1 --package famichat_pdf

built="${CARGO_TARGET_DIR:-${backend_dir}/infra/target}/wasm32-wasip1/release/famichat_pdf.wasm"

sum() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

if [ "${1:-}" = "--check" ]; then
  if [ ! -f "${target_file}" ] || [ "$(sum "${built}")" != "$(sum "${target_file}")" ]; then
    echo "assets/wasm/pdf/famichat_pdf.wasm does not match infra/pdf." >&2
    echo "  built:      $(sum "${built}")" >&2
    echo "  repository: $([ -f "${target_file}" ] && sum "${target_file}" || echo missing)" >&2
    echo "Run scripts/build-pdf-wasm.sh and commit the file." >&2
    exit 1
  fi
  echo "famichat_pdf.wasm matches the source ($(sum "${built}"), $(wc -c <"${built}" | tr -d ' ') bytes)"
else
  mkdir -p "$(dirname "${target_file}")"
  cp "${built}" "${target_file}"
  echo "wrote assets/wasm/pdf/famichat_pdf.wasm ($(sum "${built}"), $(wc -c <"${built}" | tr -d ' ') bytes)"
fi
