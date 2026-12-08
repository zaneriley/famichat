#!/usr/bin/env bash
# Checks the design model of blobs (ATT-01, ATT-02, ATT-04, RET-03) with
# TLC: no blob outlives its log entry, a live entry keeps its blob, a blob
# is named only by its own device's entry, a follow's blobs go with its
# message (ATT-10), nobody downloads what they may
# not read, and the family limit holds.
#
# Each line of the table is one run: module, config, and the result that MUST
# come out. A "bug_" config turns one design rule off; it must FAIL with the
# named invariant. If a bug config passes, the model is too weak and this
# script fails. fixed runs at MaxSeq 3 since blobs can be tied before they
# are complete (video loop V3): at MaxSeq 4 it took over 45 minutes.
# Needs Java 11 or later. The runner is ../../tla-run.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here"

# module | config | expected result | extra TLC arguments
table='
Blobs|fixed|PASS|
Blobs|fixed_follows|PASS|
Blobs|bug_tie_any_blob|Invariant OwnBlob is violated|
Blobs|bug_no_erase_trigger|Invariant NoBlobOutlivesEntry is violated|
Blobs|bug_sweep_tied|Invariant TiedBlobLivesWithEntry is violated|
Blobs|bug_read_before_tie|Invariant NoBadRead is violated|
Blobs|bug_read_no_join|Invariant NoBadRead is violated|
Blobs|bug_no_limit|Invariant LimitHolds is violated|
Blobs|bug_follow_own_entry|Invariant NoBlobOutlivesMessage is violated|
Blobs|bug_follow_any_target|Invariant NoBlobOutlivesEntry is violated|
'

printf '%s\n' "$table" | "$here/../../tla-run.sh"
