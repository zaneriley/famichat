# Famichat NOW

**Last updated:** 2026-12-12

This document says what is true now and what to work on next. It changes often. For the decision behind the current direction, read [ADR 013](decisions/013-server-is-an-mls-delivery-service.md). For product intent, read [SPEC.md](SPEC.md). For finished work, read [BACKLOG-ARCHIVE.md](BACKLOG-ARCHIVE.md). For settled decisions, read [DECISIONS.md](DECISIONS.md).

---

## Current direction

Famichat is getting real end-to-end encryption with MLS (RFC 9420, OpenMLS 0.10.0-rc.1, the hybrid post-quantum cipher suite `MLS_128_MLKEM768X25519_AES128GCM_SHA256_Ed25519`, one MLS member per device).

- **Keys live on devices.** One Rust crate, the client core `famichat_mls_core`, holds all keys and all MLS state. It is `backend/infra/famichat_mls_core`. It builds as WASM for the browser and as native code for tests.
- **The server is an MLS delivery service.** It stores opaque bytes, orders them, and hands out KeyPackages. New chat posts contain MLS ciphertext. Legacy plaintext rows can remain. The server work lives inside the existing `Famichat.Chat` context.
- **The browser loads the client core** through a JavaScript hook. Elixir/Phoenix stays. LiveView keeps sign-in, lists, settings, and admin.

Two old plans are dropped:

- **No Svelte and no single-page application.** No Svelte code exists. None will be written. ADR 011 and ADR 012 are superseded.
- **No server-side MLS.** The Rust NIF (`backend/infra/mls_nif`) and its Elixir modules held keys on the server. They are being deleted in phase 0.

**Phase 3 is still open.** Keep the alpha within a trusted test group. Do not promise end-to-end encryption to users.

## Device approval

- Sign-in establishes a session. If another active device is enrolled, the first KeyPackage upload also requires its approval. The existing device scans the new browser’s request and signs the person’s id, both device ids and both public signing keys. The new browser reads the signed response directly. Phoenix checks the proof under a lock and publishes it alongside the roster.
- A browser remembers the first public identity it sees for a contact. Additional devices require an approval chain to a locally trusted key. The browser compares those keys with the actual OpenMLS leaves and pending additions before it persists or publishes group changes. A failed check pauses sending.
- First contact still starts with trust on first use. In chat details, choose **Check identity** beside the person. Scan their code in person or compare all 16 groups on an independent call. Each person confirms locally. The comparison covers both people’s current device IDs and signing keys. Other conversation members need their own checks. Sign-in and device approval never mark a contact as checked.
- Reporting a mismatch pauses outgoing messages on that browser in chats with that person. A changed device list also pauses previously checked contacts. Check the current lists again before resuming queued messages. An unsigned key replacement cannot be accepted through this dialog. The browser still depends on locally stored pins and the code served to it. Clearing site data loses the comparison. The approval model assumes a trusted first device.
- Multiple old unsigned devices or a missing approval chain can pause a chat. If no active enrolled device remains, Phoenix permits a fresh first enrollment. Contacts with existing pins refuse an unsigned replacement. There is no automatic trust reset, recovery or history transfer.
- The [three-browser check](../verification/device-approval/browser/link.js) uses virtual passkeys and scans QR images in Chromium. Independent machines and phone cameras remain untested.

---

## The four phases

| Phase | Work | Gate | Status |
|---|---|---|---|
| 0. Clear the ground | Delete the fake server MLS path. Fix known auth defects. Correct the documents. | The repository no longer describes or contains the old plan. | In progress |
| 1. Client core | Build `famichat_mls_core`. | Three native test devices create a group, add, send, remove, and commit at the same time. A device crashes between save and send and recovers. | Done (2026-12-05): exhaustive search with stops; real cores restart from their save after every step (`real_core_test.exs`) |
| 2. Server | Build the delivery service inside `Famichat.Chat`. | Test devices exchange messages through Phoenix. A marker search finds no plain text in the database. | Done (2026-12-05): `Famichat.CoreHost` drives real cores through the HTTP API; each test searches every row for the texts |
| 3. Browser message pane | Build the TypeScript pane. Then delete the plain text path. | Two browsers on two machines exchange messages that the server cannot read. | In progress: the chat page sends and shows text only through the client core (WebAssembly, `assets/js/encrypted_chat.js`); the browser history check finds no message text on the server. The plain text path is deleted (2026-12-05, SEC-07): no route or channel event takes text, and the database refuses a new plain row. Device approval is partial (DEV-07). Two-machine verification remains open. |

Do the phases in order. Each gate must pass before the next phase starts.

---

## Phase 0 work

1. **Delete the fake server MLS path.** Remove `backend/infra/mls_nif` and the Elixir modules that call it. Plain text messaging stays as the only temporary path.
2. **Fix known auth defects.**
3. **Correct the documents.** Write ADR 013. Fix NOW.md, README.md, AGENTS.md, SPEC.md, and the lexicon. Delete the NIF phase plans and the old spike result files.

---

## What the server will get (phase 2)

All of this lives in `Famichat.Chat`. There is no new context.

- A new table, `key_packages`.
- New columns on `user_devices` for the MLS client on that device.
- A new column, `conversations.security_epoch`.
- Changes to `messages`: plain rows keep `content` until phase 3; kind is `plain`, `application` or `commit`; MLS rows have ciphertext, an epoch, a sender device id, and a client message id. A commit row also carries the Welcome bytes and the ids of the devices it adds or removes.
- Commits and messages share one ordered conversation log per conversation. The log uses the existing `message_seq`.
- The server accepts one commit per epoch. It rejects anything for an old epoch with one error, `stale`.
- The server checks each commit and KeyPackage with OpenMLS (step S3). The first commit of a conversation carries the GroupInfo of epoch 0.
- Any member client that sees a gap between the roster and the MLS group closes it with a commit. The server does not push a task.
- Each roster read and each `stale` answer carries `roster_version` (only goes up), `group_orphaned` and `latest_message_seq`. An orphaned group (no device of it in the roster) can start again with a new first commit.

The words client, conversation log, roster, and gap are defined in [ia-lexicon.md](ia-lexicon.md).

---

## What NOT to build now

These are deferred until after phase 3. See the "Deferred" list in ADR 013.

- History for a new device
- A recovery phrase and a per-person key
- Log retention and removal of stale devices
- Key renewal
- Browser store encryption with a key derived from a passkey
- More than one tab
- A device that joins by itself with an external commit
- A post-quantum cipher suite
- Interoperability tests and fuzzing
- A native client

Also not now:

- Anything from the Svelte plan: SPA routes, a `frontend/` directory, SvelteKit, Capacitor, Tauri, Dexie.js, Comlink
- Server-side message previews or server-side search of message text
- **Sign-in by email (magic link, OTP).** Removed on 2026-12-04. The server stores no email address.
- **Photo sharing, message threads, letters, and reactions on a screen.** Validate daily text use first. Reply, edit, reaction and mention exist in the client core only (#78).
- **Design system work and LiveView abstractions.** Keep the LiveViews simple and tightly coupled.
- **QR pairing interface.** The invite link is enough for two people.
- **Multi-family context switching.** The code exists (`FamilyContext`). It does not matter for one family.
- **Unread counts on a screen.** `GET /me/conversations` returns `unread_count`; the page does not show it.

---

## What works today

This list was true on 2026-03-21. It has not been checked again since then.

| Item | Status | Notes |
|---|---|---|
| Operator sets up an instance | PASS | Setup, passkey, automatic sign-in, invite creation |
| Operator invites a second person | PASS | |
| Second person completes onboarding | PASS | The session waits for the passkey step to finish |
| Two people exchange messages | PASS | Plain text on the server. Channel join, send, receive, browser notifications |
| Japanese locale works end to end | PASS | |
| Instance deploys with environment variables only | PASS | `.env.production.example`, `runtime.exs` guards |
| Deployment target chosen | PASS | Homelab, Docker Compose, Cloudflare Tunnel |

---

## Decisions in force

| Decision | Details |
|---|---|
| Encryption | MLS on devices; the server is a delivery service. ADR 013. |
| Client core | One Rust crate, `famichat_mls_core` (`backend/infra/famichat_mls_core`) |
| Browser | A small TypeScript message pane. No Svelte. No single-page application. |
| LiveView scope | Sign-in, lists, settings, admin |
| Server-side MLS | Deleted. The server never holds a private key. |
| Device id | One stable device id per browser profile and person. The server keeps it in a signed cookie; a client cannot choose it. Sign-out ends the session and keeps the device. Only removing a device revokes it, and a revoked id is never used again. |
| Plain text path | Removed for new messages (SEC-07). |
| Browser store | Not encrypted in version 1. This returns later with a key derived from a passkey. |
| Recovery | Deferred. No recovery phrase in version 1. |
| No server-side previews | The server cannot read messages, so it cannot make previews. |
| Invite lifetime | 72 hours, per SPEC |
| Deployment | Homelab, Docker Compose, Cloudflare Tunnel |

---

## Known gaps

Carried over from 2026-03-21. Not checked again since then.

- `mix compile --warnings-as-errors` does not gate CI yet.
- Sobelow is not part of `ci:lint` yet.
- Passkey challenge options use `Base.encode64` and not `Base.url_encode64`. This may fail on strict browsers.
- `GET /api/v1/devices` is not built.
- Device pending-state enforcement is not built.
- `HomeLive.load_family_data/1` picks the first membership. This is fine for one family and wrong for more than one.
- Revoking a device ends its session. It does not remove the device from any MLS group. Under ADR 013 a member client closes this gap with a commit once phase 2 and phase 3 are done.

Known gaps in the documents:

- [BACKLOG.md](BACKLOG.md) still lists many items from the Svelte plan. They are not work to do. The backlog needs a new triage against ADR 013.
- [SPEC.md](SPEC.md) describes validation layers L0 to L6. The four phases above are the order of work for encryption. The layers still describe product scope.
