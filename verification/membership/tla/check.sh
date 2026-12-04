#!/usr/bin/env bash
# Checks the design model of removal (MEM-07) with TLC: a removed person's
# live channel gets no row from after the removal, and it closes.
#
# Each line of the table is one run: module, config, and the result that MUST
# come out. A "bug_" config turns one design rule off; it must FAIL with the
# named property. If a bug config passes, the model is too weak and this
# script fails. Needs Java 11 or later. The runner is ../../tla-run.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here"

# module | config | expected result | extra TLC arguments
table='
Removal|fixed_safety|PASS|
Removal|fixed_liveness|PASS|
Removal|bug_no_member_check|Invariant NoLeak is violated|
Removal|bug_member_now|Invariant NoLeak is violated|
Removal|bug_no_notice|Temporal property RemovedIsClosed was violated|
'

printf '%s\n' "$table" | "$here/../../tla-run.sh"
