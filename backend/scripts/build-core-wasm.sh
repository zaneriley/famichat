#!/usr/bin/env bash
# Builds the client core (infra/famichat_mls_core) as WebAssembly for the
# browser, with its JavaScript binding (wasm-bindgen, --target web).
#
#   scripts/build-core-wasm.sh           build, then write assets/wasm/core/
#   scripts/build-core-wasm.sh --check   build, then fail if assets/wasm/core/ differs
#
# The files are in the repository so that the asset build needs only Node.
# CI runs --check, so they always match the Rust source. The build is the
# same on each machine: pinned toolchain, locked dependencies, the
# wasm-bindgen CLI of the version in Cargo.lock, and no local paths.
set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target_dir="${backend_dir}/assets/wasm/core"
cargo_home="${CARGO_HOME:-${HOME}/.cargo}"

cd "${backend_dir}/infra"

want="$(awk '/^name = "wasm-bindgen"$/ { getline; gsub(/"/, "", $3); print $3; exit }' Cargo.lock)"
have="$(wasm-bindgen --version 2>/dev/null | cut -d' ' -f2 || true)"
if [ "${have}" != "${want}" ]; then
  echo "wasm-bindgen ${want} is needed (found: ${have:-none})." >&2
  echo "Install it with: cargo install --locked wasm-bindgen-cli --version ${want}" >&2
  exit 1
fi

RUSTFLAGS="--remap-path-prefix=${cargo_home}=/cargo --remap-path-prefix=${backend_dir}=/famichat" \
  cargo build --locked --release --target wasm32-unknown-unknown --package famichat_mls_core

built="${CARGO_TARGET_DIR:-${backend_dir}/infra/target}/wasm32-unknown-unknown/release/famichat_mls_core.wasm"
out="$(mktemp -d)"
trap 'rm -rf "${out}"' EXIT
wasm-bindgen --target web --no-typescript --out-dir "${out}" "${built}"

if [ "${1:-}" = "--check" ]; then
  if ! diff -r "${out}" "${target_dir}" >/dev/null 2>&1; then
    echo "assets/wasm/core/ does not match infra/famichat_mls_core." >&2
    diff -rq "${out}" "${target_dir}" >&2 || true
    sha256sum "${out}"/* "${target_dir}"/* >&2
    rustc --version >&2
    echo "Run scripts/build-core-wasm.sh and commit the files." >&2
    exit 1
  fi
  echo "assets/wasm/core/ matches the source ($(wc -c <"${out}/famichat_mls_core_bg.wasm" | tr -d ' ') bytes of wasm)"
else
  rm -rf "${target_dir}"
  mkdir -p "${target_dir}"
  cp "${out}"/* "${target_dir}/"
  echo "wrote assets/wasm/core/ ($(wc -c <"${target_dir}/famichat_mls_core_bg.wasm" | tr -d ' ') bytes of wasm)"
fi
