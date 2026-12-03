#!/usr/bin/env bash

# Baseline ratchet for lint rules that old code still breaks.
#
# Usage: scripts/lint/ratchet.sh <rule-name> < findings
#
# Each line on stdin is one finding key. A key must not hold a line number,
# so that moving code does not change it. Good keys look like
#   lib/famichat/chat/message_service.ex|retired-name|encryption_flag
#
# The baseline is lint-baseline/<rule-name>.txt (one key per line, sorted).
#   - A key that is not in the baseline is a NEW violation: the check fails.
#   - A key in the baseline that is not found any more is FIXED: the check
#     fails too, and asks you to delete that line. So the baseline only gets
#     shorter, and its line count is the debt left.
#
# RATCHET_UPDATE=1 writes the current findings as the new baseline. Use it
# only to remove fixed lines; a review of the diff shows any added line.

set -euo pipefail

rule="${1:?usage: ratchet.sh <rule-name> < findings}"
backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
baseline="${RATCHET_BASELINE_DIR:-${backend_dir}/lint-baseline}/${rule}.txt"

current="$(LC_ALL=C sort -u | sed '/^[[:space:]]*$/d')"

if [[ "${RATCHET_UPDATE:-}" == "1" ]]; then
  mkdir -p "$(dirname "${baseline}")"
  if [[ -n "${current}" ]]; then
    printf '%s\n' "${current}" >"${baseline}"
  else
    : >"${baseline}"
  fi
  printf 'ratchet %s: baseline written (%s entries)\n' "${rule}" \
    "$(grep -c . "${baseline}" || true)"
  exit 0
fi

known=""
if [[ -f "${baseline}" ]]; then
  known="$(LC_ALL=C sort -u "${baseline}" | sed '/^[[:space:]]*$/d')"
fi

new="$(LC_ALL=C comm -23 <(printf '%s\n' "${current}" | sed '/^$/d') \
  <(printf '%s\n' "${known}" | sed '/^$/d'))"
fixed="$(LC_ALL=C comm -13 <(printf '%s\n' "${current}" | sed '/^$/d') \
  <(printf '%s\n' "${known}" | sed '/^$/d'))"

status=0
if [[ -n "${new}" ]]; then
  printf 'ratchet %s: NEW violations (not in %s):\n' "${rule}" \
    "${baseline#"${backend_dir}"/}" >&2
  printf '  %s\n' "${new//$'\n'/$'\n  '}" >&2
  status=1
fi
if [[ -n "${fixed}" ]]; then
  printf 'ratchet %s: fixed, delete these lines from %s:\n' "${rule}" \
    "${baseline#"${backend_dir}"/}" >&2
  printf '  %s\n' "${fixed//$'\n'/$'\n  '}" >&2
  status=1
fi

count="$(printf '%s\n' "${known}" | grep -c . || true)"
if [[ "${status}" -eq 0 ]]; then
  printf 'ratchet %s: ok (%s old violations left in baseline)\n' "${rule}" "${count}"
fi
exit "${status}"
