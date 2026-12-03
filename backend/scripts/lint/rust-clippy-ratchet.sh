#!/usr/bin/env bash

# Baseline ratchet for clippy lints on production Rust code.
#
# These lints run on the lib and bin targets of every crate in backend/infra,
# without cfg(test) code and without tests/ or examples/: test code may
# unwrap, index and print. Old findings are listed in
# lint-baseline/rust-clippy.txt; a new finding fails (see ratchet.sh).
#
# The lints:
#   - panics: unwrap, expect, panic!, unreachable!, indexing and slicing.
#     A panic in the NIF crates becomes an Erlang exception at best; in the
#     WebAssembly client core it stops the client.
#   - print_stdout, print_stderr: the NIF shares stdout with the BEAM, and the
#     WebAssembly build has no stdout.
#   - casts that can lose or change a value: the validator parses bytes from
#     the network.
#   - missing_docs: every public item of a library says what it is for.
#   - unreachable_pub: `pub` only on items that leave the crate.
#
# Usage (backend/run calls it in two steps, so that cargo can run in the
# container and Python on the host):
#   scripts/lint/rust-clippy-ratchet.sh clippy <manifest>   prints clippy JSON
#   scripts/lint/rust-clippy-ratchet.sh check < json        keys + ratchet
# RATCHET_UPDATE=1 rewrites the baseline (see ratchet.sh).

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

lints=(
  clippy::unwrap_used
  clippy::expect_used
  clippy::panic
  clippy::unreachable
  clippy::indexing_slicing
  clippy::print_stdout
  clippy::print_stderr
  clippy::cast_possible_truncation
  clippy::cast_possible_wrap
  clippy::cast_sign_loss
  missing_docs
  unreachable_pub
)

case "${1:-}" in
  clippy)
    manifest_path="${2:?usage: rust-clippy-ratchet.sh clippy <manifest>}"
    flags=()
    for lint in "${lints[@]}"; do
      flags+=(-W "${lint}")
    done
    # The exit status is not used: rust_clippy_keys.py reads the build
    # result from the JSON, and a finding of a lint above that a source
    # attribute denies is an error but still a finding.
    cargo clippy --manifest-path "${manifest_path}" --workspace --lib --bins \
      --all-features --message-format=json --quiet -- "${flags[@]}" || true
    ;;
  check)
    python3 "${backend_dir}/scripts/lint/rust_clippy_keys.py" infra/ "${lints[@]}" \
      | bash "${backend_dir}/scripts/lint/ratchet.sh" rust-clippy
    ;;
  *)
    printf 'usage: rust-clippy-ratchet.sh clippy <manifest> | check < json\n' >&2
    exit 2
    ;;
esac
