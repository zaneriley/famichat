# Famichat IA Lexicon

**Last Updated**: 2026-12-03
**Scope**: Canonical product and engineering terms used across roadmap, architecture, and sprint docs.

---

## Scope and Role Terms

1. `family`
   - The primary daily-use scope. A family is the unit users live inside: their home, their conversations, their members.
   - Use `family` in all user-facing copy, daily-use surfaces, and product docs.
   - Do not use `household`. The Retired table bans it in code, docs and UI.
   - **Copy guidance**: "Your families" is the canonical switcher panel header label for multi-family users. "Add a family" is the canonical CTA label for community admin creating a new family.
2. `community`
   - The trust/admin scope. A community is the operator-level deployment that may contain one or more families.
   - Use `community` only where the scope genuinely spans families or requires operator-level trust decisions: community admin surfaces, multi-family trust docs, admin recovery.
   - Do not promote `community` as the main product surface or daily-use home.
3. `community admin` (role)
   - A user with operator-level powers: can create families, assign first family admins, perform deployment-wide emergency actions.
4. `family admin` (role)
   - An admin scoped to a single family: invites members, approves pending devices, manages that family's participation.
5. `neighborhood`
   - Approved for documents (decided 2026-11-29). The target scale is neighborhood-scale: several families on one deployment. Use the word in product and engineering documents to describe that scale.
   - Not approved for the interface. Do not show `neighborhood` to a person in any screen, label, or message. The interface says `family`.
   - This replaces the earlier rule that deferred the word in all documents.

---

## Canonical Terms

### Product Language

1. `conversation security state`
   - The durable security state needed to encrypt/decrypt messages for a conversation.
   - This wording is the default in product-facing docs.
   - Under ADR 013 this state lives only on devices, inside the client core. The server holds none of it.

1. `family setup link`
   - The canonical term for the URL generated from a `:family_setup` token. Used when a community admin creates a new family and shares the link privately with the intended first family admin. Do not use "family invite link" (which conflates it with the member invite flow).
   - **Guardrail**: "Set up your family space" is shown on the public front door as a secondary action when `self_service_enabled` is `true` (the default). Self-service auto-generates a `:family_setup` token internally; the token model is the same, but the issuance path differs (`"initiated_by" => "self"` vs `"initiated_by" => <admin_uuid>`). The operator can disable self-service via toggle, reverting the front door to invite-only. See `ia-boundary-guardrails.md` item 5.

### Engineering Language

1. `state conflict`
   - An optimistic-lock write conflict where persisted state changed before the current write completed.
2. `fail-closed recovery`
   - Recovery behavior that returns explicit errors instead of silently falling back to plaintext or stale state.
3. `channel_token`
   - A short-lived Phoenix.Token authorizing WebSocket channel joins. The internal token kind atom is `:channel_bootstrap`. The signing salt `"channel_bootstrap_v1"` is preserved for backward compatibility. Replaces `channel_bootstrap_token`.
4. `stale`
   - The one error the server returns when a client sends a commit or a message for an old epoch. The client reads the conversation log, catches up, and tries again.

---

## MLS Terms (decided 2026-11-29, ADR 013)

Authority: [ADR 013](decisions/013-server-is-an-mls-delivery-service.md).

### Use MLS words as they are

Use the words from RFC 9420 without translation. Do not invent a Famichat word for an MLS thing.

1. `KeyPackage`
   - A signed, single-use object that a client publishes so that others can add it to a group. In code: `key_package`, `key_packages`, `KeyPackage`.
2. `Welcome`
   - The message that lets a newly added client join a group.
3. `commit`
   - The message that changes a group (add, remove, update) and starts a new epoch.
4. `epoch`
   - The version number of a group's state. Each commit moves the group to the next epoch.
5. `credential`
   - The identity that an MLS member presents inside a group. This is the MLS meaning only. For sign-in, the word stays `passkey`; never call a passkey a credential.

### Four words of our own

1. `client`
   - The MLS member on one device. One device is one client. A person with two devices has two clients.
   - This is the MLS meaning of the word. Do not use `client` to mean "the browser" or "the front end" in general.
2. `conversation log`
   - The one ordered list of messages and commits for a conversation. The server keeps it. It uses the existing `message_seq`.
3. `roster`
   - The list of devices that should be in a conversation. The server knows it from memberships and devices.
4. `gap`
   - A difference between the roster and the MLS group. Any member client that sees a gap closes it with a commit. The server does not push a task.

### Related names

1. `client core`
   - The one Rust crate that holds all keys and all MLS state on a device: `famichat_mls_core` (`backend/infra/famichat_mls_core`). It builds as WASM for the browser and as native code for tests.
2. `message pane`
   - The small TypeScript part of the browser interface that loads the client core and encrypts, decrypts, and shows messages.
3. `MLS delivery service`
   - The role of the server. It stores opaque bytes, orders them, and hands out KeyPackages. It never holds a private key or plain text.

### Rules

1. MLS nouns are allowed in Chat code names. `Famichat.Chat` may have `key_packages`, `KeyPackage`, `welcome`, `commit`, `epoch`, and `security_epoch` in table, module, function, and field names. The earlier rule that banned `key_package` in Chat-facing names is withdrawn.
2. The interface never shows an MLS word to a person. No KeyPackage, Welcome, commit, epoch, credential, client, roster, or gap in any screen, label, error message, or notification. This rule has no exception.
3. `client inventory` is retired. Do not use `conversation security client inventory`, `client inventory entry`, or `client inventory policy` in new documents or code. Say `KeyPackage` and `key_packages`.

---

## Messaging Terms (decided 2026-12-03)

Authority: the messaging requirements register (`docs/requirements.yml`, ids such as `MSG-07`), [ADR 014](decisions/014-server-holds-as-little-as-possible.md), and Z's approval of the domain model on 2026-12-03. One name per concept. Names that new code and documents must not use are in "Retired Terms" below.

### People, families, devices

| Name | Means |
|---|---|
| `person` | A human who uses Famichat. Docs and interface word. The schema stays `User`. |
| `family` | A group of people who live their daily life in Famichat. |
| `family member` | A person in a family, with a role (`family admin`, `member`). One schema name: `FamilyMember`. |
| `device` | One browser profile (or native install) of one person, with a stable id. |

### Conversations

| Name | Means |
|---|---|
| `conversation` | A place where messages are sent. Types: `direct`, `group`, `family`, `self`. The type never changes (ADR 001). |
| `conversation member` | A person in a conversation, with a role (`admin`, `member`) and the seq at which they joined. One table, `conversation_members`, for every type, the family conversation too. A family member joining or leaving changes these rows in the same transaction. |
| `add`, `remove`, `leave`, `promote`, `demote` | The verbs for conversation members. |
| `my settings` | A person's own settings on a conversation: `archive`, `mute`, `pin`. Kept on their member row, so they go when the person leaves. Only the person changes them and sees them. |
| `archive` | Per person: move a conversation out of the main list. A new message unarchives it, unless the person muted it. |
| `mute` | Per person, until an end time (`muted_until`). |
| `pin` | Per person: the conversation comes first in my list. A pinned conversation is not archived. |
| `close` | An admin ends a group, one time. No new entries but a person leaving. The log is erased (ADR 014). Event `closed`. |
| `approve` (a device) | A person's trusted device scans a code on their new device and signs that it is theirs. Only then do other devices add it (DEV-07). |
| `recovery` | Later (DEV-08): a family admin helps a person who lost every device. Every member's device shows a notice; the person's device can stop it. |

### Log and messages

| Name | Means |
|---|---|
| `conversation log` | The ordered entries of one conversation. Kept only until every member device has them, and at most 30 days (ADR 014). "Mailbox" describes this rule; it is not a second name for the log. |
| `log entry` | One row in the log. Kinds: `message` (the `kind` on the wire is `plain` or `application`), `commit`, `system event` (`system`), `tombstone`. Today MLS entries are sent to `POST /conversations/:id/messages` with a `kind`; the move to `POST /conversations/:id/log` is open (guardrails, departure 2). |
| `message` | What a person sends and sees. |
| `message event` | The one item inside an encrypted message: `text` (with optional `reply_to` and `mentions`), `edit`, `reaction`, and `attachment`. Unsend is not a message event: the server erases the entry. The client core (`content.rs`) folds message events into what each message shows. The server never reads them. |
| `system event` | A log entry the server writes for a member change (`added`, `removed`, `left`), a rename (`renamed`) or a close (`closed`). |
| `seq` | The position of an entry in its log (column `message_seq`). The first entry is 1. A route that names one entry uses its seq (Z, 2026-12-05). |
| `unsend` | A person removes their own message for everyone. |
| `hide` | A person removes a message from their own view only. It lives on the device; the server never learns it (MSG-08). |
| `erase` | The server removes an entry's bytes, for any reason: unsent, delivered to all devices, past the cap, conversation closed. |
| `tombstone` | What remains of an erased entry: its seq, its time, and the random client message id that the device chose, so that a retry stays a repeat. No content, size, sender or device. |
| `attachment` | A file in a message: a message event with the blob id (or none, when its file follows in a `follow`), an optional `inline copy`, the file's own key, the SHA-256 of the blob, size, media type, name, a `preview`, an optional `display copy` and a caption. Only devices read it (ATT-03). |
| `preview` | A ThumbHash of a picture (about 25 bytes, at most 64) inside the attachment. The receiver draws it as a blur before any file arrives (ATT-08). |
| `display copy` | A smaller copy of a picture (at most 1600 pixels long, JPEG, not packed: speed first, round 6b) in a blob of its own, with its own key, shown before the full file arrives. The one named lossy exception of the media spec (ATT-08). |
| `follow` | The message event that brings what an earlier attachment of the same person did not have yet: its display copy, its file, or both. It names the attachment by its client message id and shows no message of its own (ATT-10, ATT-11). |
| `inline copy` | A small JPEG of a picture (800 pixels long, at most 60,000 bytes) inside the attachment's message itself, drawn before any blob arrives (ATT-11). |
| `packing` | How a blob holds its file: as it is, or packed. A packed JPEG (Lepton) is about one fifth smaller and unpacks to the same bytes; the receiver keeps the unpacked file (ATT-09). Pack, unpack. |
| `metadata` | Every part of a file that is not its picture or sound: place, time, camera, serial number, names, comments, camera thumbnails, data after the end. The sender's device removes it before it seals the file (ATT-07, `metadata.rs`). |
| `blob` | The encrypted bytes of one file or display copy on the server. It belongs to one conversation, then to the one log entry that names it (an entry names at most two: a file and its display copy), and is erased with that entry (ADR 014, RET-03). The server never has its key. |
| `segment` | One encrypted piece of a blob: 1 MiB of the padded file and its 16-byte tag (`blob.rs`). Uploads and downloads go by segment. |
| `seal`, `open` | Encrypt a file into a blob with a new random key, and check and decrypt a blob back into the file (`seal.rs`). |
| `step` (of a seal) | One segment that the core tells the page to seal or open with the browser's AES-GCM: its nonce, additional data, file bytes and zeros (`seal.rs` `Sealer`, `Checker`; `seal.js`). The core makes the key and keeps the order and the hash. |
| `second sealing` | A sender that does not hold a movie seals it two times with one key: first for the SHA-256 that the message names, then segment by segment for the upload. The core passes a segment of the second time only when it has the tag of the first (`seal.rs` `Repeat`; `seal.js` `sealTwice`). |
| `cleaner` (of a movie) | The core's rules to make a movie again without metadata from parts of the file: it says which bytes it wants and gives the next bytes of the new file (`movie.rs` `Cleaner`; `seal.js` `cleanedMovie`). |

### Receipts and signals

| Name | Means |
|---|---|
| `read position` | The private position through which a person has caught up or explicitly marked the conversation read (`read_seq`). It syncs across devices. Arrival and sending do not close gaps. |
| `delivered position` | The last continuous position a device can recover in a conversation (`delivered_seq`). If entry 2 is missing, storing 3 leaves delivery at 1. A preview cannot confirm delivery of the original. |
| `unread count` | Visible incoming messages after my read position, counted on the device. A photo and its extra parts count once. My own sends, erased messages, edits and reactions add nothing. |
| `typing`, `online` | Signals kept in memory only. Never stored. |

### Agents

1. An agent that reads or sends messages is a `device`. It runs the client core (native build) like any other device, and members see it like any new device.
2. REST serves only what the server owns: conversations, members, positions, settings, devices, attachments as opaque blobs.

## Policy Terms

Retired on 2026-12-03. `ConversationSecurityPolicy`, "conversation security policy" and "conversation security requirement" belonged to the deleted server-side MLS path. Under ADR 013 every conversation is encrypted by the client core, so the server makes no encryption decision. See "Retired Terms".

---

## Ownership Terms

1. `Famichat.Chat` owns the MLS delivery service: KeyPackages, the conversation log, and the roster. There is no new context for this.
2. The client core on each device owns all private keys and all MLS group state. The server cannot read or overwrite it.
3. The server holds no MLS private state.

---

## Retired Terms

Do not use these names in new code, documents or interface text, as the "Applies to" column says. Old code may still hold some of them until it is touched; the lint baseline counts them down. This table is machine-read by the naming check: keep its three columns, backtick every name, and list "Applies to" as any of `code`, `docs`, `ui`. "client" in the sense of "the whole browser application" is also retired; `client` means the MLS member on one device.

| Retired | Use instead | Applies to |
|---|---|---|
| `account` | `person` (docs, ui); schema stays `User` | docs, ui |
| `household` | `family` | code, docs, ui |
| `HouseholdMembership`, `FamilyMembership` | `FamilyMember` | code |
| `letter` (as a conversation type) | `conversation` with a type | code, docs |
| `participant`, `explicit_users`, `explicit_participants`, `ConversationParticipant`, `conversation_participants`, `conversation_users` (the table today) | `conversation member`, `conversation_members` | code, docs |
| `privilege`, `GroupConversationPrivileges`, `group_conversation_privileges`, `remove_privilege` | role column on `conversation_members`; verbs `promote`, `demote`, `remove` | code, docs |
| `assign_member`, `assign_admin` | `add`, `promote` | code |
| `hide_conversation`, `unhide_conversation`, `hidden_by_users`, `ConversationVisibilityService`, `soft delete` | `archive`, `unarchive` | code, docs, ui |
| `content event` | `message event` | code, docs |
| `message_type` | `message event` kind (client core) | code |
| `delete for everyone` | `unsend` | code, docs, ui |
| `redact` (as a message action; log and telemetry scrubbing keeps the word) | `unsend` | docs, ui |
| `delete for me` | `hide` | code, docs, ui |
| `purge` | `erase` | code, docs |
| `read cursor`, `last_acked_seq`, `user_read_cursors` | `read position`, `read_seq` | code, docs |
| `message_ack` | acknowledgment of arrival only. Use separate evidence for a `delivered position` or a `read position` | code |
| `last seen` | `online` (memory only) | code, docs, ui |
| `ConversationSecurityPolicy`, `encryption_flag`, `encryption_status`, `key_id`, `version_tag`, `security_state` | nothing: deleted server MLS path and the fake server-side encryption flags | code, docs |
| `ConversationSecurityRevocation`, `stage_client_revocation` | nothing: deleted server revocation journal; revocation is the client core's roster, gap and commit path (ADR 013) | code, docs |
| `media_url`, `thumbnail` | `attachment`, `blob`, `preview` | code, docs |
| `MessagingDispatch`, `ChatReadController`, `ChatWriteController` | a name for the concept (one controller per resource) | code |
| `Service`, `Dispatch`, `Helper`, `Helpers`, `Utils` (module name suffix) | a name for the concept | code |
| `client inventory`, `conversation security client inventory`, `client inventory entry`, `conversation security client inventory policy` | `KeyPackage`, `key_packages` | code, docs |
| `ConversationSecurityKeyPackagePolicy`, `ConversationSecurityClientInventoryPolicy` | `KeyPackage`, `key_packages` | code, docs |
| `conversation security state record`, `MLS protocol state`, `ConversationSecurityState`, `ConversationSecurityStateStore`, `conversation_security_states` | nothing: the server keeps no conversation security state | code, docs |
| `Famichat.Crypto.MLS`, `mls_nif` | nothing: deleted | code, docs |
| `Famichat.Auth.Runtime.Instrumentation`, `Instrumentation.span` | `:telemetry.span/3` (a span that emits an event); the old macro emitted nothing | code |
| `session snapshot` | nothing | code, docs |
| `channel_bootstrap_token` | `channel_token` | code, docs |
| `ConversationEncryptionPolicy`, `ConversationTypePolicy`, `conversation security policy`, `message security state`, `encryption policy` | nothing: the server makes no encryption decision; the client core encrypts every message | code, docs |
| `CookieOrBearerAuth`, `CryptoService`, `WorkerSupervisor`, `boot token` | nothing: dropped Svelte plan | code, docs |
| `boot context`, `FamichatWeb.BootContext`, `SPA shell page`, `SpaController`, `SpaCSPHeader`, `ApiAuth` | nothing: dropped Svelte plan | code, docs |
| `FamichatWeb.SystemChannel`, `session_terminated` | nothing: dropped Svelte plan | code, docs |
| `ConversationCrypto`, `CryptoWorkerManager`, `MlsWorkerApi` | the client core (`famichat_mls_core`) | code, docs |
| `famichat_mls_keystore`, `famichat_messages` | the client core store | code, docs |
| `mls_wasm` | `famichat_mls_core` (the client core crate) | code, docs |
| `KeyPackage`, `epoch`, `MLS` | plain words for people; MLS words never reach the interface (the rule also covers Welcome, commit, credential, roster and gap in their MLS sense; they are common English words, so the check does not scan for them) | ui |

---

## Anti-Drift Naming Guardrails

1. Avoid `ConversationEncryptionPolicy` as the primary boundary name (too crypto-implementation-centric for Chat-domain policy).
2. Avoid `ConversationTypePolicy` for security-only decisions (too broad and likely to absorb unrelated type rules).
3. Avoid `message security state` when referring to durable group/session state; use `conversation security state`.
4. Avoid `client inventory` in any form; use `KeyPackage` and `key_packages`.
5. Avoid `channel_bootstrap_token` — canonical term is `channel_token`.
6. Avoid any MLS word in text that a person sees.
7. Enforcement command: `cd backend && ./run docs:boundary-check` (see `docs/ia-boundary-guardrails.md`). Note: on 2026-11-29 the script still carries rules from the dropped plans. See the note in `docs/ia-boundary-guardrails.md`.

---

## Research Concepts Under Consideration

> **These are NOT canonical product or engineering terms.** Do not use them in code,
> module names, UI copy, or boundary naming. They are here so that future design work
> on governance, federation, and multi-family admission has a shared vocabulary to
> reference, and so that research context is not lost between sessions.
>
> **Origin:** Phase 1 peer review (Review 4: Governance Model Fit) identified missing
> governance primitives as a friction point for L5 readiness. A subsequent research
> pass drew on Ford & Strauss (accountable pseudonyms), Ford (digital personhood),
> Borge et al. (proof-of-personhood tokens and federation), Adler et al. (personhood
> credentials), and Merino et al. (in-person credentialing under coercion). The
> concepts below distill what is relevant to Famichat's trust hierarchy. None have
> been validated through dogfooding or accepted into the product roadmap.

1. **sponsor endorsement**
   - An existing member (or household) vouching for a newcomer's admission. Distinguished from an admin-issued invite: sponsorship is a social signal of trust, not an administrative action. The peer review recommends recording `sponsored_by_user_id` on membership records and in setup token payloads so the provenance chain is traceable.
   - Related open question: should full membership require two distinct sponsor households, or is one sufficient at L1–L3 scale?

2. **provisional membership**
   - A graduated admission state where a newcomer has limited participation rights until a secondary condition is met (e.g., second sponsor, elapsed objection window, or attendance at a credentialing event). Distinct from the existing device `trust_state: :pending`, which is about device approval — provisional membership is about the person's standing in the community.

3. **ceremony epoch**
   - A renewable credentialing cycle. In the research literature, periodic physical-world events ("pseudonym parties") produce time-bounded, one-person-one-token credentials. The peer review suggests nullable `communities.ceremony_epoch` and `communities.signing_public_key` columns as zero-cost L5 readiness scaffolding. The concept matters because it separates "is this one real human, counted once, recently?" from "is this person legally resident here?" or "is this a good neighbor?" — those are distinct claims that should not collapse into a single credential.

4. **service-scoped pseudonym**
   - A privacy-preserving identity model where the same person holds one pseudonym per participating space (e.g., per family), unlinkable across spaces by the public, while the system still enforces one-person-per-space. Relevant to multi-family contexts where abuse resistance matters but a global real-name layer is undesirable. No current Famichat design addresses whether identity is global across families or scoped per family.

5. **governance procedure**
   - A formalized decision-making process for community-level actions: membership disputes, content moderation appeals, rule changes. The research suggests bicameral models (one-household-one-vote for participation issues, one-adult-one-vote or random jury for moderation/appeals, double majority for constitutional changes). Famichat currently has no governance procedures beyond admin unilateral action.

6. **coercion resistance (household boundary)**
   - The principle that neighborhood-level or community-level rights should not flow exclusively through a single household admin. The research warns that the home environment should not be assumed trustworthy for credentialing — household administration and adult community agency are structurally different concerns. Relevant to SPEC.md's L4 teen autonomy work but also applies to adult members in coercive domestic situations.

7. **federation ladder**
   - A graduated trust topology: household → block → neighborhood → broader community, where each layer can start independently and later federate with peers. In the research, local groups run independent credentialing events and then cross-recognize credentials under an anytrust assumption (at least one organizer per event is honest). Famichat's current trust hierarchy (`deployment → community → family → user → device`) is single-deployment only; this concept describes how multiple deployments might interoperate. Deferred past L5 per SPEC.md anti-patterns ("Federation before L3 validation").
