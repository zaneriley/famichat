# ADR 014: The Server Holds As Little As Possible

**Date**: 2026-12-03
**Status**: Accepted
**Builds on**: [ADR 013](013-server-is-an-mls-delivery-service.md) (the server is an MLS delivery service), the Security & Trust Model in [SPEC.md](../SPEC.md)
**Replaces**: the "log retention is deferred" notes in ADR 013 and DECISIONS.md. It confirms the 2026-03-19 decision "server-side ciphertext retention: short (30 days / all-device ACK); local store is canonical".

---

## Context

SPEC says: "If we don't own or sit on data, we can't lose it or expose it. Data minimization is a security primitive, not a product choice." It also says the device is the home of readable history. No rule made the server follow this. Today the server keeps everything forever:

- message rows, with text in plain form until phase 3 of ADR 013 ends;
- who sent each message, in which conversation, when, and how big;
- the IP address and browser name of each device, the auth audit log, and app logs;
- database backups, which copy all of the above.

Two facts make stored data a liability even after encryption:

1. **Harvest now, decrypt later.** Cipher suite `0x0001` (X25519) is not quantum safe. A thief can copy ciphertext today and decrypt it when that becomes possible.
2. **Metadata is readable now.** Who talks to whom, and when, shows the social graph of a family. Encryption does not hide it.

Attacks get cheaper every year, partly because AI tools help attackers. So the safest data is data the server no longer has.

The product must still be pleasant to use. If the UX is bad, families will not use it.

## Decision

### 1. The server is a mailbox, not an archive

- The server keeps a log entry (message, commit, attachment blob) only until **every current member device has confirmed delivery**. Then it deletes the entry's bytes.
- It deletes the entry at the **cap** even if some device never confirmed it. The cap is 30 days (Z, 2026-12-03).
- The entry's sequence number stays as a small tombstone, so order and gap checks still work. The tombstone holds no content, no size and no sender. It keeps the random client message id that the sending device chose, so that a retry of an erased entry is a repeat and not a new entry (migration 20261212100000).
- Delivered receipts are therefore required, not optional. The mailbox needs them to know when to delete.

### 2. A device that misses the cap rejoins

- A device that does not confirm entries before the cap is removed from its groups.
- When it comes back, it rejoins (MLS external commit, or another member adds it again) and shows: "You missed messages from <date> to <date>."

### 3. History lives on devices

- A device keeps its own readable history. It is the archive.
- A new device gets history from another device of the same person when both are online (for example by scanning a QR code). The server only relays encrypted bytes and keeps nothing.
- An optional encrypted backup, with a key only the person holds, may come later. It needs its own decision.
- If a person loses their only device and has no backup, they lose their history. The app nudges people to add a second device.

### 4. Metadata: keep the least, for the shortest time

| Data | Rule |
|---|---|
| Typing, online status | Never stored. Memory only. |
| Read and delivered positions | Only the latest number per person (read) and per device (delivered). |
| Device IP address and browser name | Not stored, or kept at most 7 days for security alerts. |
| Auth audit log | Deleted after 90 days. |
| App logs | Deleted after 14 days. The existing log allowlist stays. |
| Push messages | No message text. Sender and conversation name only (web push encrypts them to the browser). |
| Message size | Padded to fixed buckets, so length does not show. |

### 5. Backups

Backups hold accounts, families, memberships and public keys. They never hold the mailbox. Deleting from the mailbox must not leave copies in backups.

### 6. Search, previews, edit history

These run on the device only. The server never gets search terms or link previews. An edited message shows an "edited" label and the newest text. People who already received the old text still have it on their devices. The app says so honestly and does not promise a recall it cannot do.

## Consequences

**Good**

- A server breach exposes almost no messages and little metadata.
- Harvest-now-decrypt-later has little to harvest.
- The operator (including a self-hoster) cannot hand over history it does not have.

**Costs in UX**

- Losing your only device loses your history, until device-to-device transfer and backup exist.
- Photos and files must download to the device automatically, or they are lost at the cap.
- A device left off longer than the cap misses that gap.
- Multi-device still works: each device gets its own copy. Search still works on each device.

**Work this adds** (requirement ids in the messaging register)

- RET-01 delete an entry when all member devices confirm delivery.
- RET-02 delete at the cap; remove the device from groups that it did not keep up with.
- RET-03 the same rules for attachment blobs.
- RET-04 metadata limits in the table above.
- RET-05 backup scope.
- HIS-01 device-to-device history transfer.
- DEV-05 rejoin after removal (needs MLS external commit in the client core).
- SIG-02 delivered receipts become required.
- History paging and "jump to a message" (MSG-04, MSG-14) read from the device, not the server. The server only serves catch-up.

**Before other families join:** the plain text path stored readable text. Phase 3 of ADR 013 removed it (2026-12-05, SEC-07): the server takes no text, and the database refuses a new plain row. Rows from before stay until they are erased.

## Verification

Each rule gets a proof, like every other requirement in the register. This work starts after the cryptography review and this posture are settled.

- **TLA+ model** of the mailbox: sends, deliveries, membership changes, device removal, the cap. Properties: an entry is never deleted while a current member device still needs it and the cap has not passed; no entry older than the cap holds bytes; a removed device never gets later entries. Planted-bug configs must fail.
- **Stateful property test** against the real server, with a fake clock, judged by the same model.
- **Postgres audit query** run after every property test: no row holds bytes past its rule.
- **Data inventory check in CI:** every column of every table has a retention class. A new column without one fails the build.
- **Backup test:** restore a backup and check that the mailbox is empty.
- **Rust checks (Kani, proptest)** for device-to-device transfer and rejoin in the client core.

## Cipher suite (decided 2026-12-03)

Z chose the hybrid post-quantum suite `MLS_128_MLKEM768X25519_AES128GCM_SHA256_Ed25519` (OpenMLS feature `draft-ietf-mls-pq-ciphersuites`). The key exchange is post-quantum. Signatures stay Ed25519; ML-DSA comes later. Source: `/mnt/project-files/literature/2026-12-03-post-quantum-messaging/brief.md`.

The mailbox rule and post-quantum encryption work together. Neither is enough alone: the suite protects ciphertext someone already copied, and the mailbox leaves little to copy, including metadata no suite hides.

Work this adds (register ids SEC-01..05):

- SEC-01 one source for the suite (today 7 constants), exported by the Rust core and read by Elixir through the validator.
- SEC-02 a path to move a conversation to a new MLS group (suite change at RFC time, ML-DSA later, a broken algorithm).
- SEC-03 the reverse proxy offers X25519MLKEM768 TLS.
- SEC-04 size limits written per suite, with a test for each suite.
- SEC-05 core tests run for every allowed suite in CI; the server records the suite per conversation and per KeyPackage.

## Personal choices (decided 2026-12-05)

Data falls in three groups:

1. **The server needs it to work**: membership, the log order, and who gets a push, including mute (a web push on iPhone must show a notice, so the server must know not to send one). It stays on the server, as little as possible.
2. **Personal choices that nobody else needs**: hide, pin, archive, drafts and read position. Hide lives on the device and the server never learns it (MSG-08). Pin and archive are on the server in plain form for now (CNV-06). They move to an encrypted personal store that only the person's own devices can open (DEV-06).
3. **Content** is always encrypted.

## Open

- **Encrypted backup.** Needs its own decision (key source: passkey, recovery phrase, or family members).
