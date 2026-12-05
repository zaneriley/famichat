# ADR 013: The Server Is an MLS Delivery Service

**Date**: 2026-11-29
**Status**: Accepted
**Supersedes**: [ADR 011](011-frontend-and-client-platform-strategy.md) (Frontend and Client Platform Strategy), [ADR 012](012-spa-wasm-client-architecture.md) (SPA + WASM Client Architecture), and `docs/E2EE_INTEGRATION.md` (removed)
**Builds on**: [ADR 010](010-mls-first-for-neighborhood-scale.md) (MLS-first direction)

---

## Context

Famichat is not end-to-end encrypted today. The server can read every message.

The old plan had two parts. Both are dropped.

1. **A server-side Rust NIF that holds MLS state** (`backend/infra/mls_nif` and its Elixir modules). The server held the private keys of both sender and receiver. That is not end-to-end encryption. Adding and removing members never worked. This path is deleted.
2. **A Svelte single-page application** that would replace the message screens (ADR 011, ADR 012). No Svelte code exists in the repository. The plan added a second front end, a second build, and a long list of plumbing work before one encrypted message could be sent.

The target scale is still neighborhood-scale: several families on one deployment (ADR 010). MLS (RFC 9420) still fits.

## Decision

Famichat gets real end-to-end encryption with MLS. Keys live on devices. The server is an MLS delivery service.

### Protocol

- MLS, RFC 9420, with OpenMLS 0.9.2.
- Cipher suite `0x0001` (`MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519`).
  - **Note (2026-12-03):** Z chose the hybrid post-quantum suite `MLS_128_MLKEM768X25519_AES128GCM_SHA256_Ed25519` (KEM only; Ed25519 signatures kept; ML-DSA later), before any real family data. See ADR 014 and `/mnt/project-files/literature/2026-12-03-post-quantum-messaging/brief.md`.
  - **Done (2026-12-05):** the code uses the hybrid suite. OpenMLS 0.10.0-rc.1 has it behind the feature `draft-ietf-mls-pq-ciphersuites`, with the draft codepoint `0x004F`. The IANA value will differ, so the published RFC means one move of every group. The suite is named once for the client (`famichat_mls_core::execute::CIPHERSUITE`) and once for the server (`famichat_mls_validator::check::CIPHERSUITE`).
- One MLS member per device. A person with two devices is two members.
- A device is one browser profile for one person, and its device id is stable. Sign-out ends the session and keeps the device, so the same person signing in again in the same browser gets the same device id. Only removing a device revokes it. A revoked device id is never used again; the next sign-in in that browser gets a new id.

### The client core

- All keys and all MLS state live on the device, in one Rust crate: the client core, `famichat_mls_core`.
- Today that crate is `backend/infra/mls_wasm`. It will be renamed later.
- The crate builds as WASM for the browser and as native code for tests.
- A small TypeScript message pane in the browser loads the client core. It encrypts, decrypts, and shows messages.
- There is no Svelte and no single-page application. Elixir/Phoenix stays. LiveView keeps sign-in, lists, settings, and admin.

### The server

The server stores opaque bytes, orders them, and hands out KeyPackages. It never holds a private key. It never holds plain text.

Server work lives inside the existing `Famichat.Chat` context. There is no new context.

| Where | Change |
|---|---|
| `key_packages` | New table. One row per KeyPackage that a client uploads. |
| `user_devices` | New columns for the MLS client on that device. |
| `conversations` | New column `security_epoch`. |
| `messages` | Plain rows keep `content` until phase 3. New fields: kind (`plain`, `application` or `commit`), ciphertext, epoch, sender device id. The client message id (a UUID, unique for one sender in one conversation) is the same column that plain rows use for a repeated send; an MLS row must have one. A commit row also carries the Welcome bytes and the ids of the devices it adds or removes. |

### The conversation log

- Commits and messages share one ordered log per conversation. The log uses the existing `message_seq`.
- The server accepts one commit per epoch.
- The server rejects anything sent for an old epoch. There is one error for this: `stale`. The client then reads the log, catches up, and tries again.

### Roster and gap

- The roster is the list of devices that should be in a conversation. The server knows it from memberships and devices.
- A gap is a difference between the roster and the MLS group.
- Any member client that sees a gap closes it with a commit. It adds the missing devices and removes the extra ones.
- The server does not push a task to do this.
- Each roster read and each `stale` answer carries the roster version (`roster_version`, 2026-12-02). It is a number that only goes up. The database raises it in the same transaction as each change to the roster. One version always comes with the same roster, so a client can tell which of two roster reads is newer.

### A group with no device left

- A group is orphaned when none of its devices is in the roster: the last active device was revoked, or its person left. No device can then sign a commit, so no device can ever join again.
- Each roster read and each `stale` answer says `group_orphaned`, and `latest_message_seq`: the last row of the log at that time (2026-12-05). A device that starts the group again moves past every row up to it.
- While a group is orphaned, and only then, a roster device may start it again (2026-12-02). It sends a new first commit, for epoch 0, with the GroupInfo of the new group. The server checks this under the conversation's row lock, so when two devices try at once, one wins and the other gets `stale`.
- In the log, a commit for epoch 0 is the start of a group. A client that reads one after other commits starts over with the Welcome that the new group gives it.
- The messages of the old group stay in the log. The new group cannot read them.
- The client core follows these rules (2026-12-05, rules R1, R2, R3 in `famichat_mls_core/src/decide.rs`, each with a Kani proof and the exhaustive search):
  - A roster device outside the group that reads `group_orphaned` makes a new group. It moves past every row that is in the log at that time, so it never reads the old group's first commit as a new start.
  - A device whose group has not started in the log moves past every row until a first commit.
  - A device that is not in the roster and reads another device's first commit leaves its group and waits for the Welcome.
  - A device in the roster that reads another device's first commit stops. The server does not take a new first commit while a device of the group is in the roster, so that commit is an old one given again.

### Plain text path

- The fake server MLS path (the NIF crate and its Elixir modules) is deleted now.
- Plain text messaging stays as the only temporary path until the browser client works. Then it is deleted too.
- Until then, Famichat must not claim end-to-end encryption anywhere.

### Vocabulary

- Use MLS words as they are: KeyPackage, Welcome, commit, epoch, credential.
- Add four words of our own: **client** (the MLS member on one device), **conversation log**, **roster**, **gap**.
- MLS nouns are allowed in Chat code names.
- The interface never shows an MLS word to a person.
- Definitions live in [ia-lexicon.md](../ia-lexicon.md).

## Phases

| Phase | Work | Gate |
|---|---|---|
| 0. Clear the ground | Delete the fake server MLS path. Fix known auth defects. Correct the documents. | The repository no longer describes or contains the old plan. |
| 1. Client core | Build `famichat_mls_core`. | Three native test devices create a group, add, send, remove, and commit at the same time. A device crashes between save and send and recovers. |
| 2. Server | Build the delivery service inside `Famichat.Chat`. | Test devices exchange messages through Phoenix. A marker search finds no plain text in the database. |
| 3. Browser message pane | Build the TypeScript pane. Then delete the plain text path. | Two browsers on two machines exchange messages that the server cannot read. |

## Consequences

**Good**

- A person who controls the server or the database cannot read messages.
- One Rust crate holds all cryptography. Native tests can prove it before any browser work starts.
- The server change is small: one table and some columns in a context that already exists.
- One front end. No second build system.

**Costs**

- The server cannot make previews, search message text, or count anything that needs message content.
- A device that loses its store loses its keys and its history. Version 1 does not fix this.
- A new device sees no earlier messages in version 1.
- Commits are sent as public MLS handshake messages, so the server can read which devices a commit adds and removes. Messages stay encrypted. This was decided on 2026-11-29 so that the server can check commits later without a change of wire format.
- The server checks each commit with OpenMLS before it orders it (step S3, 2026-11-30). It keeps the public state of each group (`conversations.mls_public_group`). The first commit of a conversation brings the GroupInfo of epoch 0. A commit must be a valid next step of the group and must be signed by the device that sends it. The server reads the added and removed devices from the commit itself, and an added device must be in the roster. Each KeyPackage is checked too, and one signature key names one device.
- The server cannot check the two MACs of a commit (confirmation tag and membership tag) or what a commit encrypts for the members: they need the group's secrets. So a member client that misbehaves in those parts can still break a group for the other members. It cannot read anything it should not read. Recovery from a broken group is later work.
- Version 1 does not encrypt the browser store. Someone who can read the browser profile on a device can read that device's keys and messages.
- Until phase 3 ends, messages are plain text on the server.

## Deferred

These are not in version 1. Do not build them yet.

- History for a new device.
- A recovery phrase and a per-person key.
- Log retention and removal of stale devices.
- Key renewal.
- Browser store encryption with a key derived from a passkey.
- More than one tab.
- A device that joins by itself with an external commit.
- A post-quantum cipher suite.
- Interoperability tests and fuzzing.
- A native client.

## References

1. RFC 9420, The Messaging Layer Security (MLS) Protocol: https://www.rfc-editor.org/info/rfc9420
2. RFC 9750, The Messaging Layer Security (MLS) Architecture: https://www.rfc-editor.org/info/rfc9750
3. Full design document (revision 2): https://claude.ai/artifact/6YTXJ6nRUx8GLzVmnfSje5
