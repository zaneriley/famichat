#!/usr/bin/env bash
# Builds the MLS core or the QR reader as WebAssembly for the
# browser, with its JavaScript binding (wasm-bindgen, --target web).
#
#   scripts/build-core-wasm.sh           build, then write assets/wasm/core/
#   scripts/build-core-wasm.sh --check   build, then fail if assets/wasm/core/ differs
#
# Pass --qr before --check to select the QR reader instead.
# The files are in the repository so that the asset build needs only Node.
# CI runs --check. Use the same Rust host as CI for checked-in files.
# With the pinned toolchain, ARM and x86 Linux can emit different code
# for the same wasm32 target, even after remapping local paths.
set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
module=core
package=famichat_mls_core
if [[ "${1:-}" == --qr ]]; then
  module=qr
  package=famichat_qr
  shift
fi
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --check ) ]]; then
  echo "Usage: $0 [--qr] [--check]" >&2
  exit 2
fi
target_dir="${backend_dir}/assets/wasm/${module}"
cargo_home="${CARGO_HOME:-${HOME}/.cargo}"

cd "${backend_dir}/infra"

host="$(rustc -vV | awk '/^host:/ { print $2 }')"
if [ "${host}" != x86_64-unknown-linux-gnu ]; then
  echo "Rust host: ${host}. Use x86_64-unknown-linux-gnu for byte-identical builds with CI." >&2
fi

want="$(awk '/^name = "wasm-bindgen"$/ { getline; gsub(/"/, "", $3); print $3; exit }' Cargo.lock)"
have="$(wasm-bindgen --version 2>/dev/null | cut -d' ' -f2 || true)"
if [ "${have}" != "${want}" ]; then
  echo "wasm-bindgen ${want} is needed (found: ${have:-none})." >&2
  echo "Install it with: cargo install --locked wasm-bindgen-cli --version ${want}" >&2
  exit 1
fi

RUSTFLAGS="--remap-path-prefix=${cargo_home}=/cargo --remap-path-prefix=${backend_dir}=/famichat" \
  cargo build --locked --release --target wasm32-unknown-unknown --package "${package}"

built="${CARGO_TARGET_DIR:-${backend_dir}/infra/target}/wasm32-unknown-unknown/release/${package}.wasm"
out="$(mktemp -d)"
trap 'rm -rf "${out}"' EXIT
wasm-bindgen --target web --no-typescript --out-dir "${out}" "${built}"

# The "producers" section names the wasm-bindgen build: a release binary
# says "0.2.130 (<commit>)", one from cargo install says "0.2.130". It has
# no effect on the code, so it is removed and both builds give the same file.
python3 -I - "${out}/${package}_bg.wasm" <<'PY'
import sys

path = sys.argv[1]
data = open(path, "rb").read()
assert data[:8] == b"\0asm\1\0\0\0", "not a wasm module"


def leb(at):
    value = shift = 0
    while True:
        byte = data[at]
        at += 1
        value |= (byte & 0x7F) << shift
        shift += 7
        if byte < 0x80:
            return value, at


kept, at = [data[:8]], 8
while at < len(data):
    start = at
    section_id = data[at]
    size, body = leb(at + 1)
    end = body + size
    if section_id == 0:
        name_len, name_at = leb(body)
        if data[name_at:name_at + name_len] == b"producers":
            at = end
            continue
    kept.append(data[start:end])
    at = end
open(path, "wb").write(b"".join(kept))
PY

if [ "${1:-}" = "--check" ]; then
  if ! diff -r "${out}" "${target_dir}" >/dev/null 2>&1; then
    echo "assets/wasm/${module}/ does not match ${package}." >&2
    diff -rq "${out}" "${target_dir}" >&2 || true
    python3 -I - "${out}" "${target_dir}" "${package}" <<'PY' >&2
from hashlib import sha256
from pathlib import Path
import sys

for label, directory in zip(("built", "repository"), sys.argv[1:]):
    path = Path(directory) / f"{sys.argv[3]}_bg.wasm"
    print(label, sha256(path.read_bytes()).hexdigest() if path.is_file() else "missing")
PY
    echo "Rebuild with ./run ${module}:wasm:build on x86_64-unknown-linux-gnu and commit the files." >&2
    exit 1
  fi
  echo "assets/wasm/${module}/ matches the source ($(wc -c <"${out}/${package}_bg.wasm" | tr -d ' ') bytes of wasm)"
else
  rm -rf "${target_dir}"
  mkdir -p "${target_dir}"
  cp "${out}"/* "${target_dir}/"
  echo "wrote assets/wasm/${module}/ ($(wc -c <"${target_dir}/${package}_bg.wasm" | tr -d ' ') bytes of wasm)"
fi
