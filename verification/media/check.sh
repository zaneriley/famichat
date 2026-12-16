#!/usr/bin/env bash
# Media checks for photos and movies: removes the metadata of every corpus file with
# the Rust code that the browser runs, then checks rules R2 and R3 and the
# size ratchet with check.py (exiftool and Pillow, readers we did not
# write). See check.py for the controls.
#
# Each JPEG is then packed (infra/packing, Lepton, as the browser does):
# the size that counts is the packed size.
#
# blind.py then checks that the cleaned file is the same when the picked
# file has other metadata.
#
# A PDF is cleaned by the PDF module (infra/pdf) and judged by
# pdf_check.py.
#
# Needs: cargo, exiftool, ffmpeg, python3 with Pillow and pillow-heif;
# for PDFs also qpdf and poppler-utils.
# Usage: verification/media/check.sh [--save]
#        verification/media/check.sh --set DIR --limits FILE [--save]
#   The second form checks another set, for example the real photos that
#   real/fetch.sh makes, with real/sizes.json.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
set_dir="$here/corpus"
limits="$here/sizes.json"
save=()
while [ $# -gt 0 ]; do
  case "$1" in
    --set) set_dir="$2"; shift 2 ;;
    --limits) limits="$2"; shift 2 ;;
    --save) save=(--save); shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
manifest="$here/../../backend/infra/Cargo.toml"
shopt -s nullglob
cargo run --quiet --manifest-path "$manifest" \
  -p famichat_mls_core --example remove_metadata -- "$out" "$set_dir"/*.jpg "$set_dir"/*.png "$set_dir"/*.heic \
  "$set_dir"/*.mp4 "$set_dir"/*.mov "$set_dir"/*.webp "$set_dir"/*.gif "$set_dir"/*.mp3
cargo run --quiet --release --manifest-path "$manifest" \
  -p famichat_packing --example pack -- "$out"/*.jpg
python3 "$here/check.py" "$set_dir" "$out" --limits "$limits" "${save[@]}"
# The cleaned file must not depend on the metadata of the picked file
# (but for the two named exceptions): blind.py makes a second file with
# other metadata (exiftool, ffmpeg) and compares the two cleaned files.
target="${CARGO_TARGET_DIR:-$here/../../backend/infra/target}"
python3 "$here/blind.py" "$set_dir" "$target/debug/examples/remove_metadata"
# The MP3 cleaner on files that ffmpeg makes at every sample rate and bit
# rate (the corpus has one MP3); only with the corpus, not with each set.
if [ "$set_dir" = "$here/corpus" ]; then
  python3 "$here/mp3_matrix.py" "$target/debug/examples/remove_metadata"
fi
# PDF (media round M13): the PDF module, then a check from outside it
# (exiftool, qpdf, poppler, Pillow).
pdfs=("$set_dir"/*.pdf)
if [ "${#pdfs[@]}" -gt 0 ]; then
  mkdir "$out/pdf"
  cargo run --quiet --release --manifest-path "$manifest" \
    -p famichat_pdf --example clean_pdf -- "$out/pdf" "${pdfs[@]}" | tee "$out/pdf.txt"
  python3 "$here/pdf_check.py" "$set_dir" "$out/pdf" "$out/pdf.txt"
fi
