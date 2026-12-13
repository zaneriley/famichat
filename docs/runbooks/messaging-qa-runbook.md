# Live messaging checks

Use a running development or test stack with synthetic data. The probes
create test identities and sessions. Keep access tokens, raw logs and
session data local. Run one check at a time.

## Run the checks

From the repository root, check that `curl`, `jq` and Node are available,
the stack responds and migrations are current.

```bash
cd backend
./run qa:messaging:preflight
./run qa:messaging:fast
```

For the scheduled coverage check, run `./run qa:messaging:deep` from
`backend` after the fast run finishes. The runner seeds its own actors.
To inspect fixtures separately, run `./run runbook:seed:matrix` locally.
Its output contains live session data.

## Interpret the results

The [server integration tests](canonical-messaging-flow.md) exercise
successful delivery with an encrypted fixture. The live probes below
send plaintext deliberately. Every request must be rejected without
inserting a message or delivering a WebSocket event.

| Conversation | Member (422) | Other person (403, 404 or 422) |
| --- | --- | --- |
| Self | S1 | S2 |
| Direct | D1 | D2 |
| Group | G1 | G2 |
| Family | F1 | F2 |

For self messages, the second tab of the same person checks for an
unexpected broadcast. Other conversations use another member's socket.
An unexpected insert or broadcast is a failure even if the HTTP status
looks correct. Check actual browser delivery and approval separately
using the [device checklist](../NOW.md#next-checks).

## Check the evidence

Look under `.tmp/_qa_messaging/<RUN_ID>/` at the repository root.
Let the runner generate a fresh ID or set a unique `QA_RUN_ID`.
Reusing a directory invalidates the attempt.

- `gate_report.json` records the verdict and the component checks.
- `matrix_results.csv` identifies the failing conversation and actor.
- `canonical_flow_timing_detail.json` contains the three server intervals.
- `continuity_contract.txt` records late join and reconnect tests.
- `canonical_flow_coverage.txt` records coverage in deep mode.

Pull requests and main branch pushes run fast QA. The scheduled job runs
deep QA. CI accepts PASS or WARN only with a passing canonical flow and
a fresh timing sample matching the run, mode and revision. Each server
interval must be below 200 ms. These measurements exclude network
latency and browser rendering. Check any coverage warning separately.
Upload only the report, timing JSON and matrix CSV.

## Troubleshoot a blocked run

For `qa_run_already_active`, wait for the active run to finish.
For a timeout or empty HTTP response, check the containers and rerun
preflight before retrying. A blocked run gives no evidence of delivery.
Record any changed timeout in the test results.

| Variable | Default |
| --- | --- |
| `QA_CURL_CONNECT_TIMEOUT_SECONDS` | 3 |
| `QA_CURL_MAX_TIME_SECONDS` | 12 |
| `QA_WS_WAIT_SECONDS` | 8 |
| `QA_WS_READY_TIMEOUT_SECONDS` | 10 |
| `QA_WS_READY_ATTEMPTS` | 5 |
| `QA_WS_READY_RETRY_SLEEP_SECONDS` | 1 |
| `QA_WS_POST_READY_DELAY_SECONDS` | 0.5 |
