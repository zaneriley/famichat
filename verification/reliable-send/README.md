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
  unique per conversation).
- Phoenix stores an encrypted `POST /messages` before broadcasting `new_msg`.
  The outbox gets an acknowledgement when the core reads the sender’s row.
- The outbox is Rust code (`backend/infra/outbox`), a pure function that holds
  submission order for text and files. It requests one send at a time.
  File data, captions and queue positions live in IndexedDB and the browser
  merges them with text on reload. The browser runs the outbox as
  WebAssembly (`backend/assets/wasm/famichat_outbox.wasm`). The JavaScript
  (`assets/js/outbox.js`) only carries JSON across the boundary. The LiveView
  is not in the send path.
- The server replies ok when the message is stored, also when the live update
  to other tabs fails. The stored message is the truth; the readers find it in
  the next step.
- HomeLive shows messages in `message_seq` order and reads the log when it
  sees a gap, every 10 seconds, and when the tab becomes visible again. So a
  lost live update of the last message is repaired without a new message.
- If the browser does not keep site data (private mode, blocked storage), the
  page shows a notice and asks before it closes while a message is unsent. The
  page itself does not break: LiveView gets a storage in memory
  (`assets/js/safe_storage.js`).

## The checks

| Layer | What it checks | Where | In CI |
|-------|----------------|-------|-------|
| Design model | S1, S2, S3, S5, S7 for the protocol, with lost, repeated and late requests and reconnects. Five configs each turn one rule off and must fail. The submit model checks S4. The receive model checks S5 across restarts. | `tla/` | yes |
| Delivery and reading | Two devices, three application messages and a photo. TLC checks restart, gaps, presentation, early deletion and progress under fair scheduling. Eight mutations must fail. The loss cases distinguish a restart from clearing storage. | [Progress.tla](tla/Progress.tla) | yes |
| Outbox model check (Rust) | The real outbox against a model server and a bad network, for every order of events in a bound. Seven planted bugs must be found. | `backend/infra/outbox/tests/model.rs` | yes |
| WebAssembly file | The file in the repository is the same, byte for byte, as a new build of the Rust source. | `backend/scripts/build-outbox-wasm.sh --check` | yes (also a lint gate) |
| Outbox model check (WebAssembly) | The same model, run on the WebAssembly file through the browser's JavaScript. It must give the same number of states as the Rust model. | `backend/assets/tests/js/outbox_model.test.js` | yes |
| Server tests | The reply comes after the store; a retry stores one message and is not broadcast again; the form has no server copy. | `backend/test/famichat_web/channels/message_channel_test.exs`, `backend/test/famichat_web/live/home_live_send_test.exs` | yes (ExUnit job) |
| Browser history check | A real browser with real key events, two users, three tabs, and faults (offline, reload, lost request, lost reply, lost live update, closed socket). A checker compares what was typed, what each person saw, and the server log. Four fixed scenarios also run (see below). | `browser/` | yes (`browser-history` job: 4 scenarios and 8 random seeds) |

Only the browser history check can find a bug of the type that started this
work, because the bug needed real key timing and a real browser.

## How to run

```sh
./check.sh          # all layers that need no running app (about 2 minutes)
./check.sh --big    # also the large runs: design model 8.6 million states, outbox model 1.5 million (about 10 minutes)
```

Browser history check (needs a running app with an empty database for each seed):

```sh
RESET="<command that empties the database and restarts the app>" \
PSQL="<psql command for that database>" \
./browser/run-seeds.sh http://localhost:8001 /tmp/out 1 2 3 4 5 6 7 8
```

Exit code 0 means that each seed gave a history with no violation. On the code
before the first fix, the same command reports lost messages for each seed.

`FAULTS=all|none|<list>` picks the faults (`offline`, `reload`, `lose-request`,
`lose-reply`, `lose-update`, `kill-ws`). `SCENARIO=<name>` runs fixed steps
instead of a random walk:

| Scenario | What it does | Old code |
|----------|--------------|----------|
| `lost-last-update` | The live update of the last message to one reader is lost. The reader must still show it. | fails (S5) |
| `lost-reply` | The server stores the message, and the reply to the sender is lost. The retry must not make a copy. | passes |
| `storage-off` | The browser refuses `localStorage`. The page must work, show a notice, and ask before it closes with unsent text. | fails (page breaks, S1) |

The `receive-abort` scenario sends three texts. It aborts the recipient's
IndexedDB write for the middle text and reloads the page. Run the driver and
checker together. The checker reports `view-log-divergence` if the cursor
survives but the text does not. CI runs it alongside the other fixed scenarios.

`browser/restart-app.sh` is the `RESET` command that CI uses (needs `mix`,
`psql`, and the app environment variables).

### Evidence for delivery and reading

The model holds membership fixed. It assumes honest devices, no retention cap
and a durable save of the original. It does not justify turning on deletion.
The [browser tests](browser/progress.js) inspect PostgreSQL while a document
is hidden, a dialog covers the chat and a file download is held. A later
text can be read before that file is recoverable. The delivery position
must wait for the original to reach IndexedDB.

The client checks the same three-row bound for every subset of saved and
presented rows in [chat_progress.test.js](../../backend/assets/tests/js/chat_progress.test.js).
A device needs its own save record. History from before those records
existed can still be viewed, but cannot advance delivery across that gap.
The server validates report order and relies on devices for local evidence.

### Chromium and WebKit delivery

The **Check encrypted delivery in Chromium and WebKit** step in
`.github/workflows/reliable-send.yml` runs on a fresh, isolated test database
per engine. Use the same environment and reset command as the history driver.
Set `BROWSER_TLS_DIR` to a temporary directory containing `local.key` and
`local.crt` for localhost as shown in that step. The reset command deletes
the dedicated test database and starts a test-only HTTPS endpoint.

```sh
node browser/delivery.js
for engine in chromium webkit; do
  "$RESET"
  node ../blobs/browser/photo.js --delivery "$engine" --base "https://localhost:$PORT"
done
```

Both engines send through the real app. The fixture withholds a 201 and repeats
the POST, checks the 200 identifies the same message, interrupts a receiver
write, pauses a file ahead of a text, and checks recovery after a 413. After
reload, each client must show the seven expected texts or captions with the
same ordered IDs and sequences as PostgreSQL. The checker rejects missing,
duplicate and reordered fixtures.

Chromium handles synthetic passkey enrollment for both runs. The WebKit run
starts from those test sessions in two temporary persistent profiles. Private
WebKit contexts rejected File writes to IndexedDB in local testing (FAM-125).
This test covers durable storage, with service workers blocked and a local
test certificate. It does not exercise WebKit passkeys, media streaming,
physical devices or independent identity verification.

## Limits

- The models are bounded (a small number of messages and faults).
- The outbox model covers one sender's queue and assumes permanent refusals
  reach it as `reject`. The media browser check exercises the HTTP adapter,
  file persistence and mixed submission order across a reload.
- `ReceiveSave.tla` compares a reference atomic save with separate writes.
  CI expects the separate writes to violate `NoSkippedText`. A green model
  run does not mean that the browser recovers from an interrupted write.
- Random walks and the original multi-tab history driver run in Chromium only.
- The browser must allow WebAssembly. The security policy has `'wasm-unsafe-eval'` for this (it does not allow `eval()` of JavaScript). If the outbox cannot load, the text stays in the box and the page shows an error.
- After a change to `backend/infra/outbox`, run `backend/scripts/build-outbox-wasm.sh` and commit the new `.wasm` file. CI fails if you do not.
- Unsent text is kept in `localStorage` in plain text until the server shows it.
  Without storage it is kept only in memory: a closed tab loses it, after a warning.
- The browser saves the original file and caption in IndexedDB before upload,
  without application-level encryption. It removes that queue record after
  acceptance or manual removal. A reload may restart the upload. Later sends
  in the queue wait for the transfer to finish or fail. If storage is
  unavailable, a reload can lose the file.
- A device that is revoked during a send gets an error reply, also when the
  message was stored. This is on purpose: the device has no access any more.
