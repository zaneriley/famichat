#!/usr/bin/env bash
# Checks the design model of reliable sending with TLC.
#
#   ./check.sh          the PR set (about 1 minute)
#   ./check.sh --big    also the large safety run (about 6 minutes)
#
# Each line of the table is one run: module, config, and the result that MUST
# come out. A "bug_" config turns one design rule off; it must FAIL with the
# named property. If a bug config passes, the model is too weak and this
# script fails.
#
# Needs Java 11 or later. The runner is ../../tla-run.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here"

# module | config | expected result | extra TLC arguments
table='
ReliableSend|fixed_safety|PASS|
ReliableSend|fixed_liveness|PASS|
ReliableSend|bug_no_idem_key|Invariant NoDupLog is violated|
ReliableSend|bug_ack_first|Invariant NoLoss is violated|
ReliableSend|bug_pipelined|Invariant SenderOrder is violated|
ReliableSend|bug_arrival_view|Invariant ViewPrefix is violated|
ReliableSend|bug_no_retry|Temporal properties EventuallyLogged and OutboxDrains were violated|-deadlock
TodaySubmit|submit_fixed|PASS|
TodaySubmit|submit_today|Invariant SentWhatWasMeant is violated|
ReceiveSave|receive_atomic|PASS|
ReceiveSave|bug_split_receive|Invariant NoSkippedText is violated|
Progress|progress_fixed|PASS|
Progress|bug_progress_ackReads|Invariant ReadHasEvidence is violated|
Progress|bug_progress_jump|Invariant ReadHasEvidence is violated|
Progress|bug_progress_gap|Invariant DeliveryIsRecoverable is violated|
Progress|bug_progress_preview|Invariant DeliveryIsRecoverable is violated|
Progress|bug_progress_shared|Invariant DeliveryIsRecoverable is violated|
Progress|bug_progress_readConfirms|Invariant DeliveryIsRecoverable is violated|
Progress|bug_progress_oneDevice|Invariant EveryCopySafe is violated|
Progress|progress_losePhone|PASS|
Progress|loss_progress_both|Invariant PhotoSurvives is violated|
Progress|progress_fixedLive|PASS|
Progress|bug_progress_stuck|Temporal property Completes was violated|
'
[ "${1:-}" = "--big" ] && table="$table
ReliableSend|fixed_safety_big|PASS|
"

printf '%s\n' "$table" | "$here/../../tla-run.sh"
