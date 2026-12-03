#!/usr/bin/env bash

# Fails when a crate of the Rust workspace does not take the shared settings
# of backend/infra/Cargo.toml:
#   - `[lints] workspace = true`, so that `[workspace.lints]` applies to it;
#   - `rust-version.workspace = true` and `edition.workspace = true`, so that
#     the minimum Rust version and the edition are set in one place.
#
# Usage: scripts/lint/rust-workspace-lints.sh [workspace-dir]
# The default workspace dir is backend/infra.

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
workspace_dir="${1:-${backend_dir}/infra}"
workspace_manifest="${workspace_dir}/Cargo.toml"

if ! grep -q '^\[workspace\.lints' "${workspace_manifest}"; then
  printf 'rust workspace lints: %s has no [workspace.lints] table\n' \
    "${workspace_manifest}" >&2
  exit 1
fi

# The members, from `members = [...]` (one line or several).
mapfile -t members < <(
  awk '
    /^members[[:space:]]*=/ { inside = 1 }
    inside { print }
    inside && /\]/ { exit }
  ' "${workspace_manifest}" | grep -o '"[^"]*"' | tr -d '"'
)

if [[ "${#members[@]}" -eq 0 ]]; then
  printf 'rust workspace lints: no members found in %s\n' "${workspace_manifest}" >&2
  exit 1
fi

# Prints the value of `key` in `[table]` of a Cargo.toml (or of the dotted
# key `table.key` at the top level), with spaces removed.
toml_value() {
  local file="$1" table="$2" key="$3"
  awk -v table="${table}" -v key="${key}" '
    /^[[:space:]]*\[/ {
      section = $0
      gsub(/[[:space:]\[\]]/, "", section)
      next
    }
    {
      line = $0
      sub(/#.*/, "", line)
      gsub(/[[:space:]]/, "", line)
      if (section == table && index(line, key "=") == 1) {
        print substr(line, length(key) + 2); exit
      }
      if (section == "" && index(line, table "." key "=") == 1) {
        print substr(line, length(table) + length(key) + 3); exit
      }
    }
  ' "${file}"
}

status=0
for member in "${members[@]}"; do
  manifest="${workspace_dir}/${member}/Cargo.toml"
  if [[ ! -f "${manifest}" ]]; then
    printf 'rust workspace lints: %s is missing\n' "${manifest}" >&2
    status=1
    continue
  fi
  if [[ "$(toml_value "${manifest}" lints workspace)" != "true" ]]; then
    printf 'rust workspace lints: %s/Cargo.toml must have [lints] workspace = true\n' \
      "${member}" >&2
    status=1
  fi
  for key in rust-version.workspace edition.workspace; do
    if [[ "$(toml_value "${manifest}" package "${key}")" != "true" ]]; then
      printf 'rust workspace lints: %s/Cargo.toml must have %s = true in [package]\n' \
        "${member}" "${key}" >&2
      status=1
    fi
  done
done

if [[ "${status}" -eq 0 ]]; then
  printf 'rust workspace lints: ok (%s crates take the workspace lints)\n' "${#members[@]}"
fi
exit "${status}"
