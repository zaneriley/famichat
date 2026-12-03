#!/usr/bin/env bash

# Runs Credo (strict, .credo.exs) through the baseline ratchet.
#
# An issue that old code already had is listed in lint-baseline/credo.txt.
# Any other issue fails, and so does a listed issue that is gone (delete its
# line). Keys come from scripts/lint/credo_keys.exs and hold no line number.
#
# Usage (from backend/): bash scripts/lint/credo.sh [extra credo args]
# RATCHET_UPDATE=1 rewrites the baseline (see scripts/lint/ratchet.sh).

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${backend_dir}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# Credo's exit status is a bitmask of the categories that have issues, so it
# says nothing the ratchet does not. A crash leaves no JSON, and
# credo_keys.exs fails on that.
mix credo --strict --format json --no-color "$@" >"${work}/credo.json" || true

elixir scripts/lint/credo_keys.exs "${work}/credo.json" >"${work}/keys"

bash scripts/lint/ratchet.sh credo <"${work}/keys"
