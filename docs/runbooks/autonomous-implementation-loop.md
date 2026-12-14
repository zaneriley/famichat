# Implementation and review

Use [the repository workflow](../../AGENTS.md) for tracking and CI.
Select a task from [the current project](../NOW.md) and check its
acceptance criteria against [the product spec](../SPEC.md) and
[the delivery model](../decisions/013-server-is-an-mls-delivery-service.md).
Keep the same application paths for manual and automated verification.

## Loop Contract

1. Pick one thin slice with clear user outcome and clear boundaries.
2. Spawn IA/DDD reviews first and reconcile naming, ownership, and API shape.
3. Write/expand failing tests that prove intended outcomes and invariants.
4. Implement minimal production code to pass those tests.
5. Spawn peer review on:
   - security/fail-closed posture
   - performance + latency risk
   - readability/maintainability/idiomatic Elixir
6. Apply all high-confidence fixes.
7. Spawn red-team review to actively break the touched behavior.
8. Add/adjust adversarial tests until break attempts are covered.
9. Run verification:
   - focused tests for touched files
   - adversarial suites for boundary behavior
   - broader regression slice
10. Update the issue with the observed result, commit and remaining limits.
    Update the register and tagged tests when coverage changes.
11. Push each verified commit to the draft pull request. Check the
    current revision with `node verification/ci/status.mjs`.
12. Keep the issue In Progress until the change reaches `main`. Follow the
    [merge check](../../AGENTS.md#continuous-verification) before marking Done.

## Evidence

Record the exact command, result, unresolved risks and next check.
Keep raw logs and test data local. A failed check blocks dependent work.
Use the [messaging runbook](canonical-messaging-flow.md) for the server
contract and [alpha checklist](../NOW.md) for independent device tests.
