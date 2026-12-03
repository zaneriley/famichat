#!/usr/bin/env bash

# Proves that `./run rust:deps:unused` (cargo-machete) fails on a dependency
# that no code names: it adds one to a copy of the workspace manifests and
# sources under backend/.tmp, and checks the exit codes.

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # linted on its own by shell:lint
source "${backend_dir}/test/tooling/rust_control_helpers.sh"
cd "${backend_dir}"

expect_pass "rust:deps:unused passes on the workspace" ./run rust:deps:unused

copy_rel=".tmp/rust_unused_deps.$$"
mkdir -p "${copy_rel}"
planted_paths+=("${backend_dir}/${copy_rel}")
tar -C infra --exclude=./target -cf - . | tar -C "${copy_rel}" -xf -

expect_pass "rust:deps:unused passes on the copy" ./run rust:deps:unused "${copy_rel}"

manifest="${copy_rel}/outbox/Cargo.toml"
cp "${manifest}" "${manifest}.orig"
awk '{ print } /^\[dependencies\]$/ { print "base64 = \"0.23\"" }' \
  "${manifest}.orig" >"${manifest}"
expect_fail "rust:deps:unused fails on an unused dependency of the outbox" \
  ./run rust:deps:unused "${copy_rel}"
expect_output "base64"
mv "${manifest}.orig" "${manifest}"

expect_pass "rust:deps:unused passes once it is gone" ./run rust:deps:unused "${copy_rel}"

printf 'rust unused dependencies tooling test passed\n'
