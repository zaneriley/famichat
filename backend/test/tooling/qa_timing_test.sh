#!/usr/bin/env bash
# Exercise both the per-attempt validator and the final CI handoff without a server.
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
attempt=qa-timing.test
mkdir "$dir/$attempt"
file="$dir/$attempt/canonical_flow_timing_detail.json"
sample='{"run_id":"run1","revision":"abc","scenario":"canonical_messaging_flow","attempt":"qa-timing.test","auth_to_subscribe_ms":0,"subscribe_to_send_ms":10,"send_to_receive_ms":199,"total_ms":210}'
measure() { ./run _qa_timing_result "$dir/$attempt" run1 abc; }
verify() { ./run ci:check-messaging-report "$dir" "$1" run1 "$2"; }
reject() {
  if "$@" >/dev/null 2>&1; then
    echo "Unexpected pass for $case_name" >&2
    exit 1
  fi
}
case_name=missing
reject measure
case_name=malformed
echo '{' >"$file"
reject measure
case_name=duplicate
printf '%s\n%s\n' "$sample" "$sample" >"$file"
reject measure
for case_name in '.run_id="prior"' '.revision="older"' '.scenario="other"' \
    '.attempt="qa-timing.other"' 'del(.auth_to_subscribe_ms)' \
    'del(.total_ms)' '.total_ms=208' '.total_ms="210"' \
    '.auth_to_subscribe_ms=-1' '.subscribe_to_send_ms="10"' \
    '.send_to_receive_ms=null' '.auth_to_subscribe_ms=200' \
    '.subscribe_to_send_ms=200' '.send_to_receive_ms=200'; do
  jq "$case_name" <<<"$sample" >"$file"
  reject measure
done
echo "$sample" >"$file"
measure >/dev/null
cp "$file" "$dir/"
report="$dir/gate_report.json"
write_report() {
  jq -n --arg mode "$1" --arg outcome "$2" --argjson sample "$sample" \
    '{mode:$mode, outcome:$outcome, revision:"abc", run_id:"run1", canonical_flow:"PASS",
      timing_budget_gate:"PASS", timing_detail:$sample}' >"$report"
}
write_report fast PASS
verify fast abc
case_name=wrong_mode
reject verify deep abc
case_name=wrong_build
reject verify fast newer
write_report deep WARN
verify deep abc
case_name=failed_run
write_report deep FAIL
reject verify deep abc
case_name=changed_measurement
write_report fast PASS
jq '.send_to_receive_ms=1' <<<"$sample" >"$dir/canonical_flow_timing_detail.json"
reject verify fast abc
echo "Timing controls passed."
