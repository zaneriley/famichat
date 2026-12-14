# Messaging in Phoenix

The browser manages group keys and prepares each encrypted application
message. Phoenix checks the session and conversation membership, orders
events and delivers them to subscribed devices. A successful response
confirms server acceptance. The receiving browser must still process
the event before the person can read it.

## Trace a send

1. Subscribe to the conversation with an authorized device.
2. Send the client envelope to `POST /api/v1/conversations/:id/messages`.
   New plaintext messages are refused. Keep the client message ID stable
   if the reply is lost and the request must be retried.
3. Compare the payload in the HTTP 201 response with the channel's
   `new_msg` event. A retry must leave only one stored message.
4. After reconnecting, fetch missed events from
   `GET /api/v1/conversations/:id/messages`. Confirm live delivery resumes.

In `backend`, run `./run elixir:test:canonical-flow` to exercise the
server path. The integration tests in `test/famichat_web/integration/`
contain executable examples.

| Test file | What it checks |
| --- | --- |
| `canonical_messaging_flow_test.exs` | Send, broadcast, history and timing |
| `api_chat_write_controller_test.exs` | Retries and invalid input |
| `messaging_gap_contract_test.exs` | Late joins and reconnects |
| `revoked_device_security_flow_test.exs` | Revocation during a subscription |

## Diagnose a missing message

First check whether the sender has a local pending message. A new family
may still be waiting for another member to join. If the server accepted
the message, compare the recipient's subscription and history read. A
revoked device must stop receiving events. A device with missing keys
cannot reconstruct them from server history.

Follow the [telemetry guide](telemetry.md) when adding measurements.
Keep message content, tokens, device codes and key material out of logs.
