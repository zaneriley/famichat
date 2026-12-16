#!/usr/bin/env bash
# Checks the design model of device approval (DEV-07) with TLC: under a
# hostile server, a hostile admin and an attacker device, no client trusts a
# device that is not the person's own without a recovery notice it saw, and a
# person who gets the notice can stop it.
#
# A "bug_" config turns one design rule off; it must FAIL with the named
# property. If a bug config passes, the model is too weak and this script
# fails. Needs Java 11 or later. The runner is ../../tla-run.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here"

# module | config | expected result | extra TLC arguments
table='
TrustedStart|fixed_start|PASS|
TrustedStart|bug_start_no_delivery|Temporal property Resumes was violated|
TrustedStart|bug_start_only|Invariant OnlyIntended is violated|
TrustedStart|bug_start_late|Invariant OnlyReviewed is violated|
TrustedStart|bug_start_latest|Invariant OnlyIntended is violated|
TrustedStart|bug_start_retry|Invariant CurrentApproval is violated|
ApprovalReturn|fixed_return|PASS|
ApprovalReturn|bug_return_signature|Invariant Authorized is violated|
ApprovalReturn|bug_return_closed|Invariant StillPending is violated|
ApprovalReturn|bug_return_exposed|Invariant Authorized is violated|
ApprovalReturn|bug_return_retry|Invariant Authorized is violated|
ApprovalReturn|bug_return_scan|Invariant Authorized is violated|
NumberCheck|fixed_number_mutual|PASS|
NumberCheck|fixed_number_pinned|PASS|
NumberCheck|bug_number_one_tap|Invariant OnlyIntendedSigner is violated|
NumberCheck|bug_number_signer|Invariant OnlyIntendedSigner is violated|
NumberCheck|bug_number_retry|Invariant CurrentAttempt is violated|
NumberCheck|bug_number_wrong_match|Invariant OnlyIntendedRequest is violated|
NumberCheck|bug_number_late|Invariant StillOpen is violated|
NumberCheck|bug_number_unsigned|Invariant Authorized is violated|
MC|fixed|PASS|
MC|fixed_longer|PASS|
MC|fixed_no_recovery|PASS|
MC|bug_shared_passkey|Invariant NoHiddenDevice is violated|
MC|bug_roster_only|Invariant NoHiddenDevice is violated|
MC|bug_approver_by_roster|Invariant NoHiddenDevice is violated|
MC|bug_recovery_no_notice|Invariant NoHiddenDevice is violated|
MC|bug_recovery_no_veto|Invariant VictimCanStop is violated|
MC|bug_recovery_no_wait|Invariant VictimCanStop is violated|
MC|bug_own_device_recovers|Invariant OwnViewClean is violated|
'

printf '%s\n' "$table" | "$here/../../tla-run.sh"
