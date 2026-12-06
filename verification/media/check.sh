#!/usr/bin/env bash
# Media checks for photos: removes the metadata of every corpus file with
# the Rust code that the browser runs, then checks rules R2 and R3 and the
# size ratchet with check.py (exiftool and Pillow, readers we did not
# write). See check.py for the controls.
#
# Needs: cargo, exiftool, python3 with Pillow and pillow-heif.
# Usage: verification/media/check.sh [--save]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cargo run --quiet --manifest-path "$here/../../backend/infra/Cargo.toml" \
  -p famichat_mls_core --example remove_metadata -- "$out" "$here"/corpus/*.jpg "$here"/corpus/*.heic
python3 "$here/check.py" "$here/corpus" "$out" "$@"
