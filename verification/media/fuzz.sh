#!/usr/bin/env bash
# Coverage-guided fuzzing (libFuzzer, cargo-fuzz) of the client core parts
# that read bytes from other people:
#
#   content_decode  any message bytes: decode never panics, and bytes that
#                   decode encode back to themselves (one meaning);
#   metadata        any picked file: JPEG, PNG, HEIF and movie removal never
#                   panic, the JPEG result is clean, and a second pass
#                   changes nothing.
#
# Usage: verification/media/fuzz.sh [SECONDS per target, default 60]
# Needs a nightly toolchain ($FUZZ_TOOLCHAIN) and cargo-fuzz 0.13. A crash
# leaves its input in backend/infra/famichat_mls_core/fuzz/artifacts/ and
# this script fails. Seeds: the photo and movie corpus in verification/media/corpus,
# cut to 300 kB.
set -euo pipefail
seconds="${1:-60}"
toolchain="${FUZZ_TOOLCHAIN:-nightly-2026-08-21}"
here="$(cd "$(dirname "$0")" && pwd)"
fuzz="$here/../../backend/infra/famichat_mls_core/fuzz"
work="${FUZZ_WORK:-$(mktemp -d)}"
mkdir -p "$work/content_decode" "$work/metadata"
for f in "$here"/corpus/*.jpg "$here"/corpus/*.png "$here"/corpus/*.heic "$here"/corpus/*.mp4; do
  head -c 300000 "$f" > "$work/metadata/$(basename "$f")"
done

cd "$fuzz"
export RUSTUP_TOOLCHAIN="$toolchain"
cargo fuzz build -O
cargo fuzz run -O content_decode "$work/content_decode" -- \
  -max_total_time="$seconds" -max_len=4096
cargo fuzz run -O metadata "$work/metadata" -- \
  -max_total_time="$seconds" -max_len=300000 -rss_limit_mb=4096
echo "fuzz: no crash in ${seconds} s per target"
