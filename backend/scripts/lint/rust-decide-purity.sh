#!/usr/bin/env bash

# Checks that `decide` (backend/infra/famichat_mls_core/src/decide.rs and decide/)
# and `content` (content.rs and content/) and `blob` (blob.rs) and `metadata`
# (metadata.rs and metadata/) and `movie` (movie.rs) stay pure: no OpenMLS, no other
# crate, no `execute`, no clock, no random source, no input or output.
#
# How: it copies decide into a crate of its own with NO dependencies and a
# lib.rs that holds only `pub mod decide;`, and builds it with clippy. So
#   - `openmls::`, `rand::`, `getrandom::`, `serde::`, ... do not resolve;
#   - `crate::execute` and anything else of famichat_mls_core do not resolve;
#   - decide-purity.clippy.toml bans the parts of std that read the world
#     (clocks, files, stdio, environment, threads, HashMap's random seed);
#   - the panic and overflow lints are forbidden on the command line, so a
#     source #[allow] cannot turn them off (decide.rs also denies them).
# The cfg(test) code of decide is built too (dependencies only), so the
# step rules stay free of other crates as well.
#
# This is the crate split, done as a check: when decide becomes its own crate
# (famichat_mls_core's decide part), this script can go.
#
# Usage: scripts/lint/rust-decide-purity.sh [<dir with decide.rs and decide/>]
# The default dir is infra/famichat_mls_core/src. DECIDE_SRC_DIR sets it too.
# Runs cargo: from backend/run it runs through `cmd`.

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
src_dir="${1:-${DECIDE_SRC_DIR:-${backend_dir}/infra/famichat_mls_core/src}}"
crate_dir="${backend_dir}/infra/target/decide-purity/crate"

if [[ ! -f "${src_dir}/decide.rs" ]]; then
  printf 'decide purity: %s/decide.rs not found\n' "${src_dir}" >&2
  exit 2
fi

rm -rf "${crate_dir}"
mkdir -p "${crate_dir}/src"
cp "${src_dir}/decide.rs" "${crate_dir}/src/decide.rs"
if [[ -d "${src_dir}/decide" ]]; then
  cp -R "${src_dir}/decide" "${crate_dir}/src/decide"
fi
cp "${backend_dir}/scripts/lint/decide-purity.clippy.toml" "${crate_dir}/clippy.toml"

cat >"${crate_dir}/src/lib.rs" <<'RUST'
//! decide alone, with no dependencies (scripts/lint/rust-decide-purity.sh).
pub mod decide;
RUST
if [[ -f "${src_dir}/blob.rs" ]]; then
  cp "${src_dir}/blob.rs" "${crate_dir}/src/blob.rs"
  printf 'pub mod blob;\n' >>"${crate_dir}/src/lib.rs"
fi
if [[ -f "${src_dir}/metadata.rs" ]]; then
  cp "${src_dir}/metadata.rs" "${crate_dir}/src/metadata.rs"
  if [[ -d "${src_dir}/metadata" ]]; then
    cp -R "${src_dir}/metadata" "${crate_dir}/src/metadata"
  fi
  printf 'pub mod metadata;\n' >>"${crate_dir}/src/lib.rs"
fi
if [[ -f "${src_dir}/movie.rs" ]]; then
  cp "${src_dir}/movie.rs" "${crate_dir}/src/movie.rs"
  cp -R "${src_dir}/movie" "${crate_dir}/src/movie"
  printf 'pub mod movie;\n' >>"${crate_dir}/src/lib.rs"
fi
if [[ -f "${src_dir}/content.rs" ]]; then
  cp "${src_dir}/content.rs" "${crate_dir}/src/content.rs"
  cp -R "${src_dir}/content" "${crate_dir}/src/content"
  printf 'pub mod content;\n' >>"${crate_dir}/src/lib.rs"
fi

cat >"${crate_dir}/Cargo.toml" <<'TOML'
# Made by scripts/lint/rust-decide-purity.sh. No dependencies, on purpose.
[package]
name = "famichat_decide_purity"
version = "0.0.0"
edition = "2021"
publish = false

[dependencies]

[workspace]

[lints.rust]
unexpected_cfgs = { level = "warn", check-cfg = ['cfg(kani)'] }
TOML

export CARGO_TARGET_DIR="${backend_dir}/infra/target/decide-purity/target"

forbidden=(
  clippy::disallowed_types
  clippy::disallowed_methods
  clippy::arithmetic_side_effects
  clippy::indexing_slicing
  clippy::unwrap_used
  clippy::expect_used
  clippy::panic
  clippy::print_stdout
  clippy::print_stderr
  clippy::dbg_macro
  clippy::todo
  clippy::unimplemented
  unsafe_code
)
flags=(-D warnings)
for lint in "${forbidden[@]}"; do
  flags+=(-F "${lint}")
done

explain() {
  printf '\ndecide purity: FAILED. decide (%s) may use only core, alloc, the\n' "${src_dir}" >&2
  printf 'pure parts of std, and its own modules: no other crate, no execute, no\n' >&2
  printf 'clock, no random source, no input or output, no panic.\n' >&2
}

if ! cargo clippy --manifest-path "${crate_dir}/Cargo.toml" --lib --quiet -- "${flags[@]}"; then
  explain
  exit 1
fi
if ! cargo check --manifest-path "${crate_dir}/Cargo.toml" --tests --quiet; then
  explain
  exit 1
fi

printf 'decide purity: ok (decide, content, blob, metadata and movie build alone with no dependencies)\n'
