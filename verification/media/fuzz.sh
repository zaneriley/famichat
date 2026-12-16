#!/usr/bin/env bash
# Coverage-guided fuzzing (libFuzzer, cargo-fuzz) of the client core parts
# that read bytes from other people:
#
#   content_decode  any message bytes: decode never panics, and bytes that
#                   decode encode back to themselves (one meaning);
#   metadata        any picked file: JPEG, PNG, WebP, GIF, MP3, HEIF and movie removal never
#                   panic, the JPEG result is clean, and a second pass
#                   changes nothing; a movie cleaned from parts of the file
#                   is the same as from the whole file;
#   pieces          any bytes as a display copy in pieces: never panics;
#   seal            any file opens again to itself, whole and by segment;
#                   any other key, hash, size or blob never opens.
#
# Usage: verification/media/fuzz.sh [SECONDS per target, default 60]
# Needs a nightly toolchain ($FUZZ_TOOLCHAIN) and cargo-fuzz 0.13. A crash
# leaves its input in backend/infra/famichat_mls_core/fuzz/artifacts/ and
# this script fails, after it prints each input as gzip then base64 (so the input is
# in the log of a CI run, not only in a file that needs a download). Seeds:
# the photo and movie corpus in verification/media/corpus, cut to 300 kB,
# and the hostile files of corpus/refused.
#
# Memory: no input may make a target ask for more than 256 MB in one
# request (-malloc_limit_mb) or hold more than 1 GB (-rss_limit_mb). The
# inputs are 300 kB at most, so a larger request is a claimed length that
# nothing checked (the 449-byte movie of 2026-12-08 asked for 4 GiB).
set -euo pipefail
seconds="${1:-60}"
toolchain="${FUZZ_TOOLCHAIN:-nightly-2026-08-21}"
here="$(cd "$(dirname "$0")" && pwd)"
fuzz="$here/../../backend/infra/famichat_mls_core/fuzz"
work="${FUZZ_WORK:-$(mktemp -d)}"
mkdir -p "$work/content_decode" "$work/metadata" "$work/pieces" "$work/seal"
for f in "$here"/corpus/*.jpg "$here"/corpus/*.png "$here"/corpus/*.heic "$here"/corpus/*.mp4 \
  "$here"/corpus/*.webp "$here"/corpus/*.gif "$here"/corpus/*.mp3; do
  head -c 300000 "$f" > "$work/metadata/$(basename "$f")"
done
cp "$here"/corpus/refused/* "$work/metadata/"
# The pieces target reads two bytes of cuts before the movie.
{ printf '\000\377'; cat "$here/corpus/movie-pieces.mp4"; } > "$work/pieces/movie-pieces"

cd "$fuzz"
export RUSTUP_TOOLCHAIN="$toolchain"
memory=(-malloc_limit_mb=256 -rss_limit_mb=1024)
shown() {
  local status=$?
  if [ "$status" -ne 0 ]; then
    for f in "$fuzz"/artifacts/*/* "$here"/../../backend/infra/pdf/fuzz/artifacts/*/*; do
      [ -f "$f" ] || continue
      # The whole input (2026-12-09: 200 lines cut a 36 kB input at
      # 11 kB). To get it back: base64 -d | gunzip.
      echo "fuzz: FAILED. Input $f ($(wc -c < "$f") bytes), gzip then base64:"
      gzip -9c "$f" | base64 -w 76
    done
    echo "fuzz: FAILED (see the inputs above)"
  fi
  exit "$status"
}
trap shown EXIT
cargo fuzz build -O
cargo fuzz run -O content_decode "$work/content_decode" -- \
  -max_total_time="$seconds" -max_len=4096 "${memory[@]}"
cargo fuzz run -O metadata "$work/metadata" -- \
  -max_total_time="$seconds" -max_len=300000 "${memory[@]}"
cargo fuzz run -O pieces "$work/pieces" -- \
  -max_total_time="$seconds" -max_len=300000 "${memory[@]}"
cargo fuzz run -O seal "$work/seal" -- \
  -max_total_time="$seconds" -max_len=300000 "${memory[@]}"
# The PDF module (media round M13) has its own fuzz crate.
mkdir -p "$work/pdf"
for f in "$here"/corpus/*.pdf; do
  head -c 300000 "$f" > "$work/pdf/$(basename "$f")"
done
cd "$here/../../backend/infra/pdf/fuzz"
cargo fuzz build -O
cargo fuzz run -O pdf "$work/pdf" -- \
  -max_total_time="$seconds" -max_len=300000 -timeout=20 "${memory[@]}"
echo "fuzz: no crash in ${seconds} s per target"
