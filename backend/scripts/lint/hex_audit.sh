#!/usr/bin/env bash

# Runs `mix hex.audit` (retired packages and security advisories of the
# locked Hex dependencies) through the baseline ratchet.
#
# A known advisory is listed in lint-baseline/hex-audit.txt as
# `package|advisory-id`. A new advisory fails. When an upgrade fixes one, its
# key is gone and the ratchet asks you to delete the line. A retired package,
# or any other failure of hex.audit, fails at once: it has no baseline.
#
# Usage (from backend/): bash scripts/lint/hex_audit.sh
# HEX_AUDIT_OUTPUT=<file> reads that output instead of running hex.audit
# (used by test/tooling/elixir_gates_control_test.sh).

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${backend_dir}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

status=0
if [[ -n "${HEX_AUDIT_OUTPUT:-}" ]]; then
  cp "${HEX_AUDIT_OUTPUT}" "${work}/audit.txt"
  status=1
  grep -q "No retired or security advisory packages found" \
    "${work}/audit.txt" && status=0
else
  mix hex.audit >"${work}/audit.txt" 2>&1 || status=$?
fi

# Advisory lines look like:
#   earmark 1.4.50 - EEF-CVE-2026-48591 (MEDIUM)
sed -nE 's/^[[:space:]]+([a-z0-9_]+) [^ ]+ - ([A-Za-z0-9-]+) \(.*$/\1|\2/p' \
  "${work}/audit.txt" >"${work}/keys"

if [[ "${status}" -ne 0 && ! -s "${work}/keys" ]]; then
  printf 'hex.audit failed without a known advisory (retired package?):\n' >&2
  cat "${work}/audit.txt" >&2
  exit 1
fi

if grep -q "^Retired:\|Found retired packages" "${work}/audit.txt"; then
  printf 'hex.audit found a retired package:\n' >&2
  cat "${work}/audit.txt" >&2
  exit 1
fi

bash scripts/lint/ratchet.sh hex-audit <"${work}/keys"
