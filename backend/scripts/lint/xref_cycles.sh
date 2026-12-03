#!/usr/bin/env bash

# Fails when a file joins a compile-time cycle.
#
# A compile-connected cycle is a cycle of module references with at least one
# compile-time edge: a change to any file in it recompiles the others, and
# such cycles grow. Each file in such a cycle is one ratchet key (its path).
# The files of the old cycle (router, plugs and controllers) are listed in
# lint-baseline/xref-cycles.txt. A file that is not listed fails, and a file
# that has left the cycle must be deleted from the list.
#
# `mix xref graph --fail-above N` counts cycles, so a file that joins the old
# cycle would pass it; that is why this keys on files.
#
# Usage (from backend/): bash scripts/lint/xref_cycles.sh
# RATCHET_UPDATE=1 rewrites the baseline (see scripts/lint/ratchet.sh).

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${backend_dir}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

mix xref graph --format cycles --label compile-connected >"${work}/cycles.txt"

# File lines look like "    lib/famichat_web/router.ex (compile)".
sed -nE 's/^[[:space:]]+([^[:space:]]+\.exs?)( .*)?$/\1/p' "${work}/cycles.txt" \
  >"${work}/keys"

bash scripts/lint/ratchet.sh xref-cycles <"${work}/keys"
