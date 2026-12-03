#!/usr/bin/env bash

# Runs Dialyzer through the baseline ratchet.
#
# A warning that old code already had is listed in
# lint-baseline/dialyzer.txt. Any other warning fails, and so does a listed
# warning that is gone (delete its line). Keys come from
# scripts/lint/dialyzer_keys.exs and hold no line number.
#
# The PLTs live in priv/plts (mix.exs, `dialyzer:`); CI caches that folder.
#
# Usage (from backend/): bash scripts/lint/dialyzer.sh
# RATCHET_UPDATE=1 rewrites the baseline (see scripts/lint/ratchet.sh).

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${backend_dir}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

mkdir -p priv/plts

# Dialyzer exits 2 when it has warnings; the ratchet decides instead.
# dialyzer_keys.exs fails when the analysis did not finish.
mix dialyzer --format ignore_file_strict --quiet-with-result \
  >"${work}/dialyzer.txt" 2>&1 || true

elixir scripts/lint/dialyzer_keys.exs "${work}/dialyzer.txt" >"${work}/keys"

bash scripts/lint/ratchet.sh dialyzer <"${work}/keys"
