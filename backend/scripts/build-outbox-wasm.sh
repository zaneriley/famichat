#!/usr/bin/env bash
# Builds the outbox (infra/outbox) as WebAssembly for the browser.
#
#   scripts/build-outbox-wasm.sh           build, then write assets/wasm/famichat_outbox.wasm
#   scripts/build-outbox-wasm.sh --check   build, then fail if the file in the repository differs
#
# The .wasm file is in the repository so that the asset build needs only
# Node. CI compares every byte. Even with the same compiler version and
# WebAssembly target, different Rust hosts can emit different code.
set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target_file="${backend_dir}/assets/wasm/famichat_outbox.wasm"
cargo_home="${CARGO_HOME:-${HOME}/.cargo}"

cd "${backend_dir}/infra"

host="$(rustc -vV | sed -n 's/^host: //p')"
if [ "${host}" != "x86_64-unknown-linux-gnu" ]; then
  echo "Local Rust host: ${host}. Use x86_64-unknown-linux-gnu for the committed outbox to match CI." >&2
fi

RUSTFLAGS="--remap-path-prefix=${cargo_home}=/cargo --remap-path-prefix=${backend_dir}=/famichat" \
  cargo build --locked --release --target wasm32-unknown-unknown --package famichat_outbox

built="${CARGO_TARGET_DIR:-${backend_dir}/infra/target}/wasm32-unknown-unknown/release/famichat_outbox.wasm"

sum() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

if [ "${1:-}" = "--check" ]; then
  if [ ! -f "${target_file}" ] || [ "$(sum "${built}")" != "$(sum "${target_file}")" ]; then
    echo "assets/wasm/famichat_outbox.wasm does not match infra/outbox." >&2
    echo "  built:      $(sum "${built}")" >&2
    echo "  repository: $([ -f "${target_file}" ] && sum "${target_file}" || echo missing)" >&2
    echo "Run scripts/build-outbox-wasm.sh and commit the file." >&2
    exit 1
  fi
  echo "famichat_outbox.wasm matches the source ($(sum "${built}"), $(wc -c <"${built}" | tr -d ' ') bytes)"
else
  mkdir -p "$(dirname "${target_file}")"
  cp "${built}" "${target_file}"
  echo "wrote assets/wasm/famichat_outbox.wasm ($(sum "${built}"), $(wc -c <"${built}" | tr -d ' ') bytes)"
fi
