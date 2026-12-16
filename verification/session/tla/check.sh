#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
# Two stale tabs, one rotation. The last two checks document limits of
# the guarantee. A lost reply can strand a client, and a disconnected
# browser cannot observe remote sign-out until the notification arrives.
runner=../../tla-run.sh

cat <<'TABLE' | "$runner"
Resume|normal|PASS|
Resume|skip|Invariant NoUnneededLogin is violated|
Resume|staleWrite|Invariant TerminatedStaysEnded is violated|
Resume|parallel|Invariant NoSpuriousLogout is violated|
Resume|ignoreApproval|Invariant PrivateUntilAuthorized is violated|
Resume|ignoreScope|Invariant PrivateUntilAuthorized is violated|
Resume|ignoreEnd|Invariant PrivateUntilAuthorized is violated|
Resume|copy|Invariant PreserveOriginal is violated|
Resume|lost|Temporal property EvenWithLostReply was violated|
Resume|instant|Invariant InstantRemoteErase is violated|
TABLE
