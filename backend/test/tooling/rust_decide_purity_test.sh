#!/usr/bin/env bash

# Proves that `./run rust:decide:purity` holds: it passes on decide as it is,
# and fails on a copy of decide with one planted breach at a time.

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # linted on its own by shell:lint
source "${backend_dir}/test/tooling/rust_control_helpers.sh"
cd "${backend_dir}"

expect_pass "rust:decide:purity passes on decide" ./run rust:decide:purity

# The copy is under backend/ so that the container sees it too.
copy_rel=".tmp/decide_purity.$$"
mkdir -p "${copy_rel}"
planted_paths+=("${backend_dir}/${copy_rel}")

fresh_copy() {
  rm -rf "${copy_rel:?}"/*
  cp infra/famichat_mls_core/src/decide.rs "${copy_rel}/decide.rs"
  cp -R infra/famichat_mls_core/src/decide "${copy_rel}/decide"
  cp infra/famichat_mls_core/src/content.rs "${copy_rel}/content.rs"
  cp -R infra/famichat_mls_core/src/content "${copy_rel}/content"
}

fresh_copy
expect_pass "rust:decide:purity passes on an unchanged copy" ./run rust:decide:purity "${copy_rel}"

# Each case: a line appended to the copy of decide.rs, and a text that the
# failure must show.
# shellcheck disable=SC2016 # the backticks are literal text
cases=(
  'pub use openmls::prelude::Ciphersuite;|`openmls`'
  'pub use crate::execute::Output;|`crate::execute`'
  'pub fn planted() -> std::time::Instant { std::time::Instant::now() }|disallowed type `std::time::Instant`'
  'pub fn planted() -> Option<String> { std::env::var("X").ok() }|disallowed method `std::env::var`'
  'pub fn planted() -> usize { std::collections::HashMap::<u8, u8>::new().len() }|disallowed type `std::collections::HashMap`'
  '#[allow(clippy::arithmetic_side_effects, reason = "planted")] pub fn planted(a: u64) -> u64 { a + 1 }|incompatible with previous forbid'
)
for entry in "${cases[@]}"; do
  line="${entry%%|*}"
  expected="${entry#*|}"
  fresh_copy
  printf '\n%s\n' "${line}" >>"${copy_rel}/decide.rs"
  expect_fail "rust:decide:purity fails on: ${line}" ./run rust:decide:purity "${copy_rel}"
  expect_output "${expected}"
done

# content is held to the same rules as decide.
fresh_copy
printf '\n%s\n' 'pub use crate::execute::Output;' >>"${copy_rel}/content.rs"
expect_fail "rust:decide:purity fails on execute in content" ./run rust:decide:purity "${copy_rel}"
# shellcheck disable=SC2016 # the backticks are literal text
expect_output '`crate::execute`'

printf 'rust decide purity tooling test passed\n'
