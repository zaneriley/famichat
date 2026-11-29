# Reliable send: what is promised and how it is checked

This directory holds the checks for one promise: **a message that a person
sends is stored one time, in order, and the person always sees its state.**

## The properties

These sentences are the specification. Each check below tests them.

| Id | Property |
|----|----------|
| S1 | **No drop.** Text that a person submits stays in the outbox until the server shows it or the person removes a failed message. |
| S2 | **No duplicate.** The server stores each submitted message one time, also when the browser sends it again. |
| S3 | **Order.** The server stores the messages of one sender in the order that the sender submitted them. |
| S4 | **Sent what was meant.** The stored text is the text that was in the box at submit. |
| S5 | **Same view.** Each person sees the messages in the order of the server log, with no gap. |
| S6 | **Visible state.** A message is shown as sent only after the server stored it. A refused message stays visible with Retry and Remove. |
| S7 | **It ends.** When the connection is good again, each message is stored and the outbox becomes empty. |

## The design

- The browser gives each message a client message id. A retry uses the same id.
  The server stores one message for each id (`messages.client_message_id`,
  unique for each conversation and sender).
- The server replies to `new_msg` only after the message is stored.
- `backend/assets/js/outbox.js` is a pure function that holds the unsent
  messages. Only one message is in flight. The LiveView is not in the send path.
- HomeLive shows messages in `message_seq` order and reads the log when it
  sees a gap.

## The checks

| Layer | What it checks | Where | In CI |
|-------|----------------|-------|-------|
| Design model | S1, S2, S3, S5, S7 for the protocol, with lost, repeated and late requests and reconnects. Five configs each turn one rule off and must fail. A second model shows the old submit bug (S4). | `tla/` | yes |
| Outbox model check | The real `outbox.js` against a model server and a bad network, for every order of events in a bound. Seven planted bugs must be found. | `backend/assets/tests/js/outbox_model.test.js` | yes |
| Server tests | The reply comes after the store; a retry stores one message and is not broadcast again; the form has no server copy. | `backend/test/famichat_web/channels/message_channel_test.exs`, `backend/test/famichat_web/live/home_live_send_test.exs` | yes (ExUnit job) |
| Browser history check | A real browser with real key events, two users, three tabs, and faults (offline, reload, lost request, closed socket). A checker compares what was typed, what each person saw, and the server log. | `browser/` | no, run by hand (see below) |

Only the browser history check can find a bug of the type that started this
work, because the bug needed real key timing and a real browser.

A Rust outbox with exhaustive search replaces the JavaScript outbox when the
client core moves to Rust (phase 1 of the verification strategy).

## How to run

```sh
./check.sh          # layers 1 and 2, and the checker self-test (about 1 minute)
./check.sh --big    # also the large design-model run (about 6 minutes)
```

Browser history check (needs a running app with an empty database for each seed):

```sh
RESET="<command that empties the database and restarts the app>" \
PSQL="<psql command for that database>" \
./browser/run-seeds.sh http://localhost:8001 /tmp/out 1 2 3 4 5 6 7 8
```

Exit code 0 means that each seed gave a history with no violation. On the code
before this fix, the same command reports lost messages for each seed.

## Limits

- The models are bounded (a small number of messages and faults).
- The outbox model has one sender. The design model has two.
- The browser check runs Chromium only.
- Unsent text is kept in `localStorage` in plain text until the server shows it.
