#!/usr/bin/env bash

# Proves that the rules in backend/infra/deny.toml hold. It copies the
# workspace manifests and sources (not target/) to backend/.tmp, breaks one
# rule at a time in the copy, and checks that `./run rust:deny` fails, then
# passes once the copy is restored.

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # linted on its own by shell:lint
source "${backend_dir}/test/tooling/rust_control_helpers.sh"
cd "${backend_dir}"

copy_rel=".tmp/rust_deny_rules.$$"
mkdir -p "${copy_rel}"
planted_paths+=("${backend_dir}/${copy_rel}")
tar -C infra --exclude=./target -cf - . | tar -C "${copy_rel}" -xf -

deny_copy() {
  env RUST_MANIFEST_PATH="${copy_rel}/Cargo.toml" \
    RUST_DENY_CONFIG_PATH="${copy_rel}/deny.toml" \
    ./run rust:deny "$@"
}

# add_dependency <crate dir> <toml line>: adds a dependency to the copy.
add_dependency() {
  local manifest="${copy_rel}/$1/Cargo.toml"
  cp "${manifest}" "${manifest}.orig"
  awk -v line="$2" '{ print } /^\[dependencies\]$/ { print line }' \
    "${manifest}.orig" >"${manifest}"
}

restore() {
  local manifest
  for manifest in "${copy_rel}"/*/Cargo.toml "${copy_rel}/deny.toml"; do
    if [[ -f "${manifest}.orig" ]]; then
      mv "${manifest}.orig" "${manifest}"
    fi
  done
  cp infra/Cargo.lock "${copy_rel}/Cargo.lock"
}

expect_pass "rust:deny bans passes on the workspace" ./run rust:deny bans
expect_pass "rust:deny bans passes on the copy" deny_copy bans

add_dependency outbox 'famichat_mls_validator = { path = "../mls_validator", version = "0.1.0" }'
expect_fail "rust:deny fails when the outbox depends on the validator" deny_copy bans
expect_output "crate 'famichat_mls_validator = 0.1.0' is explicitly banned"
expect_output "direct parent 'famichat_outbox = 0.1.0'"
restore

add_dependency outbox 'openmls = "=0.10.0-rc.1"'
expect_fail "rust:deny fails when the outbox depends on OpenMLS" deny_copy bans
expect_output "crate 'openmls = 0.10.0-rc.1' is explicitly banned"
expect_output "direct parent 'famichat_outbox = 0.1.0'"
restore

add_dependency mls_validator_nif 'famichat_mls_core = { path = "../famichat_mls_core", version = "0.1.0" }'
expect_fail "rust:deny fails when the NIF wraps the client core" deny_copy bans
expect_output "crate 'famichat_mls_core = 0.1.0' is explicitly banned"
expect_output "direct parent 'famichat_mls_validator_nif = 0.1.0'"
restore

add_dependency famichat_mls_core 'rustler = "0.39.0"'
expect_fail "rust:deny fails when the client core depends on Rustler" deny_copy bans
expect_output "crate 'rustler = 0.39.0' is explicitly banned"
expect_output "direct parent 'famichat_mls_core = 0.1.0'"
restore

cp "${copy_rel}/deny.toml" "${copy_rel}/deny.toml.orig"
grep -v '"syn@2.0.119"' "${copy_rel}/deny.toml.orig" >"${copy_rel}/deny.toml"
expect_fail "rust:deny fails on two versions of syn without a skip" deny_copy bans
expect_output "duplicate entries for crate 'syn'"
restore

# An ignore for an advisory that is not in the graph any more fails. This
# step reads the advisory database (network), as rust:deny does in CI.
cp "${copy_rel}/deny.toml" "${copy_rel}/deny.toml.orig"
sed 's/^ignore = \[\]$/ignore = [{ id = "RUSTSEC-2026-0387", reason = "planted" }]/' \
  "${copy_rel}/deny.toml.orig" >"${copy_rel}/deny.toml"
expect_fail "rust:deny fails on an ignore that matches no crate" deny_copy advisories
expect_output "advisory was not encountered"
restore

expect_pass "rust:deny bans passes on the restored copy" deny_copy bans

printf 'rust deny rules tooling test passed\n'
