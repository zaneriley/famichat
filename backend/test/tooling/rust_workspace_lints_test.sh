#!/usr/bin/env bash

# Proves that the workspace lint table holds:
#   - `./run rust:lint` fails on a planted file that breaks each lint of
#     [workspace.lints], and passes once the file is gone;
#   - `./run rust:lint` fails when the server crate famichat_mls_validator
#     names a client type that holds keys (infra/mls_validator/clippy.toml);
#   - `./run rust:lint:workspace` fails when a crate does not take the
#     workspace lints.

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # linted on its own by shell:lint
source "${backend_dir}/test/tooling/rust_control_helpers.sh"
cd "${backend_dir}"

fixture="test/fixtures/rust_lint_violations/workspace_lints.rs"
planted="infra/mls_validator/src/bin/zz_planted_lint_violations.rs"

plant "${fixture}" "${planted}"
expect_fail "rust:lint fails on a planted breach of each workspace lint" ./run rust:lint
for lint in clippy::exit clippy::allow_attributes_without_reason clippy::string_slice \
  clippy::dbg_macro unsafe_code clippy::undocumented_unsafe_blocks clippy::todo \
  clippy::unimplemented; do
  expect_output "${lint}"
done
unplant "${planted}"
expect_pass "rust:lint passes once the planted file is gone" ./run rust:lint

# infra/mls_validator/clippy.toml: the server crate holds no private MLS state.
plant "test/fixtures/rust_lint_violations/server_private_state.rs" "${planted}"
expect_fail "rust:lint fails when the server crate names a client type with keys" ./run rust:lint
expect_output "disallowed type \`openmls::group::MlsGroup\`"
expect_output "disallowed type \`openmls_rust_crypto::OpenMlsRustCrypto\`"
unplant "${planted}"

expect_pass "rust:lint:workspace passes on the workspace" ./run rust:lint:workspace

copy="$(mktemp -d)"
planted_paths+=("${copy}")
cp infra/Cargo.toml "${copy}/"
for manifest in infra/*/Cargo.toml; do
  mkdir -p "${copy}/$(basename "$(dirname "${manifest}")")"
  cp "${manifest}" "${copy}/$(basename "$(dirname "${manifest}")")/"
done
expect_pass "rust-workspace-lints.sh passes on a copy of the manifests" \
  bash scripts/lint/rust-workspace-lints.sh "${copy}"
sed -i.bak '/^\[lints\]$/,$d' "${copy}/outbox/Cargo.toml"
expect_fail "rust-workspace-lints.sh fails when outbox drops [lints] workspace = true" \
  bash scripts/lint/rust-workspace-lints.sh "${copy}"
expect_output "outbox/Cargo.toml must have [lints] workspace = true"

printf 'rust workspace lints tooling test passed\n'
