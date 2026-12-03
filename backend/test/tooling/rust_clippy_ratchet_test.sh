#!/usr/bin/env bash

# Proves that `./run rust:clippy:ratchet` holds:
#   - it passes on the workspace with the committed baseline;
#   - it fails on a planted file with new findings, and names each key;
#   - it fails when a baseline line is not found any more (fixed code must
#     leave the baseline).
#   - it ignores test code: the same findings in a test file pass.

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # linted on its own by shell:lint
source "${backend_dir}/test/tooling/rust_control_helpers.sh"
cd "${backend_dir}"

fixture="test/fixtures/rust_lint_violations/production_panics.rs"
planted="infra/mls_validator/src/bin/zz_planted_lint_violations.rs"
planted_key="infra/mls_validator/src/bin/zz_planted_lint_violations.rs"

expect_pass "rust:clippy:ratchet passes with the committed baseline" ./run rust:clippy:ratchet

plant "${fixture}" "${planted}"
expect_fail "rust:clippy:ratchet fails on new findings in production code" ./run rust:clippy:ratchet
expect_output "NEW violations"
expect_output "${planted_key}|clippy::unwrap_used|main"
expect_output "${planted_key}|clippy::indexing_slicing|main"
expect_output "${planted_key}|clippy::print_stdout|main"
unplant "${planted}"

# The same code as an integration test is test code: not linted here.
planted_test="infra/mls_validator/tests/zz_planted_lint_violations.rs"
plant "${fixture}" "${planted_test}"
expect_pass "rust:clippy:ratchet ignores the same code in tests/" ./run rust:clippy:ratchet
unplant "${planted_test}"

baseline_copy="$(mktemp -d)"
planted_paths+=("${baseline_copy}")
cp lint-baseline/rust-clippy.txt "${baseline_copy}/rust-clippy.txt"
printf '%s\n' "infra/mls_validator/src/check.rs|clippy::unwrap_used|gone_function" \
  >>"${baseline_copy}/rust-clippy.txt"
expect_fail "rust:clippy:ratchet fails when a baseline line is fixed" \
  env RATCHET_BASELINE_DIR="${baseline_copy}" ./run rust:clippy:ratchet
expect_output "fixed, delete these lines"

expect_pass "rust:clippy:ratchet passes once the planted files are gone" ./run rust:clippy:ratchet

printf 'rust clippy ratchet tooling test passed\n'
