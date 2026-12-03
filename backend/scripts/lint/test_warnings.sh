#!/usr/bin/env bash

# Fails on a new compiler warning in the tests.
#
# 1. Compiles the app with test/support (MIX_ENV=test) with
#    --warnings-as-errors: no baseline, it is clean today.
# 2. Loads every test file without running it (no database needed) and runs
#    the warnings through the baseline ratchet (lint-baseline/test-warnings.txt).
#
# Usage (from backend/, MIX_ENV=test): bash scripts/lint/test_warnings.sh
# RATCHET_UPDATE=1 rewrites the baseline (see scripts/lint/ratchet.sh).

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${backend_dir}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

mix compile --warnings-as-errors

mix run --no-start scripts/lint/test_warnings.exs "${work}/keys"

bash scripts/lint/ratchet.sh test-warnings <"${work}/keys"
