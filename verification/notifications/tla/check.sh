#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
../../tla-run.sh <<'CASES'
Attention|safety|PASS|
Attention|progress|PASS|
Attention|bug_two_owners|Invariant AtMostOne is violated|
Attention|bug_retry|Invariant AtMostOne is violated|
Attention|bug_stale_policy|Invariant NoStaleDispatch is violated|
Attention|bug_no_worker|Temporal property Progress was violated|
CASES
