# Check the messaging path

Run these commands from the repository root with the development stack
running and migrations applied. Use an isolated test database. These
tests use a fixture for the encrypted payload. They exercise Phoenix,
its channel and the database. Browser encryption and device approval
require [separate checks](../NOW.md#next-checks).

## Send, receive and read

```bash
cd backend && ./run elixir:test:canonical-flow
```

The command enables the timing test that the ordinary test suite skips.

1. Authenticate the sender and subscribe the receiver.
2. Send an encrypted application message to
   `POST /api/v1/conversations/:id/messages`. Expect HTTP 201.
3. Check that the receiver gets the same payload in `new_msg`.
4. Read the stored message with `GET /api/v1/conversations/:id/messages`.

The suite also checks the per-device burst limit. A missing bearer token
(401), an outsider (404) and an invalid payload (422) must produce no
message broadcast.

## Retries, disconnection and revocation

From the repository root, run all three files together.

```bash
cd backend && ./run elixir:test \
  test/famichat_web/integration/api_chat_write_controller_test.exs \
  test/famichat_web/integration/messaging_gap_contract_test.exs \
  test/famichat_web/integration/revoked_device_security_flow_test.exs
```

- Retry the same client message ID. Only one message should be stored.
  Invalid base64 and malformed client IDs must be rejected.
- Join late or reconnect. Read the missed message from history, then
  confirm that live delivery continues.
- Revoke a subscribed device. Check for the reason `device_revoked` and
  action `reauth_required`. The revoked device must receive no new
  messages. A healthy subscriber must still receive them.

Catching up on missed deliveries assumes the client still has its keys.
These tests do not establish recovery after losing a device.

## Further checks

Use the [live QA runbook](messaging-qa-runbook.md) to exercise the
HTTP and WebSocket endpoints. Use the
[browser harness](../../verification/reliable-send/README.md) for
interruptions, pending sends and restarts.
