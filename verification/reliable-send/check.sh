#!/usr/bin/env bash
# Runs every reliable-send check that needs no running app:
#   1. the design model (TLA+, with planted bugs)
#   2. the outbox model check on the Rust code (every order of events)
#   3. the WebAssembly file in the repository matches the Rust source
#   4. the same model check on the WebAssembly file, as the browser runs it
#   5. the self-test of the browser history checker
# Needs Java 11 or later, Rust (rustup reads backend/rust-toolchain.toml),
# Node, and `npm ci` done in backend/assets.
#
#   ./check.sh          the PR set (about 2 minutes)
#   ./check.sh --big    also the large runs (about 10 minutes)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"

echo "== 1. Design model (TLA+) =="
"$here/tla/check.sh" "$@"

echo "== 2. Outbox model check (Rust) =="
big_tests=()
[ "${1:-}" = "--big" ] && big_tests=(--include-ignored)
(cd "$here/../../backend/infra" && cargo test --quiet --locked --release --package famichat_outbox -- --nocapture --test-threads 1 "${big_tests[@]}" | grep -oE "(outbox model:|planted bug:|planted bug NOT FOUND|test result: FAILED|panicked).*" | cut -c1-160)

echo "== 3. The WebAssembly file matches the Rust source =="
"$here/../../backend/scripts/build-outbox-wasm.sh" --check

echo "== 4. Outbox model check (WebAssembly, through the browser's JavaScript) =="
(cd "$here/../../backend/assets" && npx vitest run --project unit tests/js)

echo "== 5. History checker self-test =="
(cd "$here/browser" && node selftest.js)
