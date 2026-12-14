# IA/DDD Boundary Guardrails

**Last Updated**: 2026-12-03
**Authority Inputs**: [ia-lexicon.md](ia-lexicon.md), [ADR 013](decisions/013-server-is-an-mls-delivery-service.md)

## Goal

Keep naming and ownership boundaries stable so implementation work does not drift across domains.

## Locked Core Domain Terms

1. `conversation`, `message`, `family` remain locked core entities.
2. Durable messaging crypto state term: `conversation security state`. Under ADR 013 it lives only on devices.
3. `conversation security policy` is retired (2026-12-03): the server makes no encryption decision.
4. MLS words are used as they are: `KeyPackage`, `Welcome`, `commit`, `epoch`, `credential`.
5. Four words of our own: `client` (the MLS member on one device), `conversation log`, `roster`, `gap`.
6. `client inventory` is retired.

## Ownership Boundary

1. `Famichat.Chat` owns conversations, messages, and the MLS delivery service: KeyPackages, the conversation log, and the roster. There is no new context for MLS work.
2. The server holds no MLS private state. The client core on each device (`famichat_mls_core`) owns all private keys and all MLS group state. The server cannot read or overwrite it.
3. MLS nouns are allowed in Chat-owned module, table, and field names (for example `key_packages`, `security_epoch`).

4. `Famichat.Accounts.FamilyContext` owns active-family resolution. It depends on Accounts schemas and Repo only; it does NOT depend on `Famichat.Auth` (to avoid circular dependencies). It is not part of `Famichat.Chat` or `Famichat.Auth`.
5. "Set up your family space" is shown on the public front door as a secondary action (below the sign-in button) when the instance is bootstrapped and `self_service_enabled` is `true`. Self-service family creation is rate-limited (3 per IP per hour) and creates isolated family spaces; it does not grant access to existing families. The URL itself is the admission gate -- the operator chose to share the server address, and that is a trust decision. An operator toggle (`self_service_enabled`, default `true`) controls whether this CTA appears; when `false`, the front door reverts to invite-only. This toggle is planned as a boolean at MLP, evolving to a tri-state (`:open`, `:approval_required`, `:closed`) at L3.
6. The interface never shows an MLS word to a person.

## Messaging Contexts and Aggregates (decided 2026-12-03)

### Contexts

| Context | Owns | Code |
|---|---|---|
| Identity | persons, devices, sessions, passkeys, invites | `Famichat.Auth.*`, `Famichat.Accounts` |
| Family | families, family members, family roles | `Famichat.Auth.FamilyMembers` (writes, schema `Famichat.Accounts.FamilyMember`) and `Famichat.Chat.Family`. All family member writes go through one module. |
| Conversations | conversations, conversation members, the conversation log, read and delivered positions, per-person settings, roster, KeyPackages, attachments | `Famichat.Chat` |
| Notifications | push subscriptions, push delivery | `Famichat.Notifications` (new). Depends on Chat; Chat does not depend on it. |
| Client core | message events and their fold, local history, search, history transfer | `backend/infra/famichat_mls_core`. The server never reads message events. |

Crossings: a family member change changes conversation members in the same transaction. A removed device leaves every roster. A new log entry triggers push. The client core sends and reads opaque bytes only.

### Aggregates and their rules

| Aggregate | Rules (requirement ids) |
|---|---|
| Family | At least one family admin. A family member leaving removes their conversation members in the same transaction (CNV-03, MEM-08). |
| Conversation (conversation + members + roles + roster_version) | Type never changes. Direct: 2 members, one per pair. Self: 1. Family: members equal family members. A group with members has an admin. Members share the family. Closed: no new entries. Every member change raises `roster_version`. Every member change to a group writes one system event (CNV-01..04, 07, 11; MEM-01..07). |
| Conversation log | Seq unique, no gaps. Same client id gives the same entry. Only members append. Epoch rule (`stale`). A member reads only entries from their join seq. Erased entries keep seq and lose bytes. Bytes erased when all devices delivered, or at 30 days (MSG-01..05, 09; MEM-06; RET-01..03). |
| Positions | Positions only advance through the latest seq. A device confirms recoverable delivery without gaps. A person catches up by reading or marking read. Arrival and sending leave earlier unread messages alone. The device counts visible incoming messages ([ADR 016](decisions/016-recipient-controls-attention.md), SIG-02, 03, 05). |
| Person settings | Per person. Mute ends at its time. A new message unarchives unless muted. Privacy settings filter what others see (CNV-08..10, 12; SIG-08). |
| Device | Removed is final: tokens stop, sockets close, rosters drop it, its push subscription goes (DEV-01..05, NTF-01). |
| Blob (the bytes of an attachment) | Tied once, to an application message of the device that made it, when complete. Read only by a person whose read of the log holds that entry; nobody reads it before the tie. Erased in the same transaction as its entry; untied blobs go after 24 hours. Family limit holds. Rules in the database (migration 20261214100000), model `verification/blobs/tla` (ATT-01..04, RET-03). |

Typing and online status are not aggregates: nothing is stored. The fold rules (edit by the sender only, highest seq wins, nothing after unsend) are checked in Rust in the client core.

### Folder tree (organizing axis: domain object)

Code moves into this tree when a PR touches it. There is no big-bang rename.

```text
backend/lib/famichat/chat/
  conversations/   conversation, close, family conversation
  membership/      conversation member (row + role), add, remove, leave
  log/             log entry, append, catch up, erase, retention
  positions/       read and delivered positions
  settings/        archive, mute, pin, unread flag, privacy settings
  mls/             key packages, roster, validator, header
  attachments/     blob, upload, download
backend/lib/famichat/notifications/
backend/lib/famichat_web/controllers/api/   one controller per resource:
  conversation, member, log, position, setting, attachment
backend/infra/famichat_mls_core/src/        message_event, fold, store
docs/requirements.yml    docs/ia-lexicon.md    docs/api/openapi.json
```

### Known departures (fix before the feature that builds on them)

Departure "two membership paths" was fixed in PRs #47 to #51 (one `conversation_members` table, `Famichat.Chat.Membership`).

1. Blocking: `POST /conversations/:id/messages` accepts commits, and `DELETE /conversations/:id/messages/:seq` erases any log entry. Fix: `POST /conversations/:id/log` for MLS entries. (A route names an entry by its seq: done.)
2. Blocking: the browser acks on arrival and the server stores it as `last_acked_seq`, which unread counts read as "read". The join trigger of #64 writes the same column. Fix: separate `read_seq` and `delivered_seq` (SIG-02, SIG-03).

## Naming Guardrails

Use:

1. `KeyPackage` / `key_packages`, `Welcome`, `commit`, `epoch`, `credential` (MLS meaning) in Chat code names
2. `client`, `conversation log`, `roster`, `gap`
3. `channel_token` as the canonical term for WebSocket auth tokens

Avoid in active docs/code (the full machine-read list is "Retired Terms" in `ia-lexicon.md`):

1. `ConversationEncryptionPolicy`
2. `ConversationTypePolicy` for security-only behavior
3. `message security state` for durable conversation state naming
4. `client inventory` in any form
5. `channel_bootstrap_token` — canonical term is `channel_token`
6. Any MLS word in text that a person sees
7. Names from the dropped plans. See "Retired Terms" in `ia-lexicon.md`

## Automated Drift Check

### Naming drift (retired names)

Run:

```bash
cd backend && ./run lint:lexicon
```

`./run docs:boundary-check` is an alias. The check is a blocking step of `./run ci:lint` and part of `./run lint:all`.

It reads the "Retired Terms" table in `ia-lexicon.md` each time it runs, so a new row there is checked at once. It scans three scopes:

1. `code`: `backend/lib`, `backend/test`, `backend/config`, `backend/priv/repo` (not migrations, which are history), `backend/assets/js` and `assets/tests`, the Rust crates under `backend/infra`, and `.github/workflows`.
2. `docs`: `docs/**/*.md`, except this file, `ia-lexicon.md`, `BACKLOG-ARCHIVE.md`, and ADRs 001 to 014 (dated records). New ADRs are checked.
3. `ui`: gettext strings, in `priv/gettext/**/*.po` and in `gettext()` calls.

Old uses are listed in `backend/lint-baseline/lexicon-<scope>.txt` and counted down (`backend/scripts/lint/ratchet.sh`): a new use fails, and a fixed use fails until its line is deleted from the baseline. For a real exception, put `lexicon:allow <term> <reason>` on the same line. The matching rules are in `backend/scripts/lint/lexicon_check.py`.

### Compile-time boundary enforcement

Run:

```bash
cd backend && ./run cmd mix compile
```

The `boundary` hex package (`:boundary` compiler, `mix.exs` line 83) validates all `use Boundary` annotations at compile time. It checks that every cross-module call respects declared `deps` and `exports`. Violations appear as compiler warnings. The `:boundary` compiler is active for all non-test builds (`compilers/1` in `mix.exs` line 38).

`./run elixir:compile:check` compiles with `--warnings-as-errors`, so a boundary violation fails `./run ci:lint`. The rules it holds:

1. A context uses another context only if it lists it in `deps`, and only the modules that context `exports`. That covers schemas: a context reaches another context's schema only through an export.
2. `Famichat.Notifications` depends on `Famichat.Chat`. Chat does not list Notifications, and if it did, the two would form a dependency cycle, which the compiler rejects.
3. The web layer (`FamichatWeb`) checks the `:ecto` and `:ecto_sql` apps and allows only `Ecto.Changeset`, `Ecto.UUID` and two exceptions it rescues. It cannot build an `Ecto.Query` or run SQL. `Repo` calls in the web layer are caught by the Credo check `NoRepoInWeb`.
4. Test files are not checked. Tests read and write through `Repo` and call internal modules on purpose.

`test/tooling/elixir_boundary_control_test.sh` plants one violation of each rule and checks that the compile fails.

### Other Elixir gates in `./run ci:lint`

Old code that breaks a rule is listed, one finding per line and without line numbers, in `backend/lint-baseline/<rule>.txt` (see `backend/scripts/lint/ratchet.sh`). A new finding fails; a fixed finding must be deleted from the list.

| Gate | Forbids | Baseline |
|---|---|---|
| `elixir:lint` | Credo issues, strict. Custom checks: `NoRepoInWeb`; `NoCrossContextRepo` (a context passes another context's schema to `Repo`, queries it with `in`, or calls its `changeset`); `SchemaInContextFolder` (a schema with a table outside `lib/famichat/<context>/`). Also `@spec` on public context functions, `UnsafeToAtom`, `ABCSize`, `SkipTestWithoutComment` and others | `credo.txt` |
| `elixir:xref:cycles` | a file joining a compile-time cycle | `xref-cycles.txt` |
| `elixir:deps:unused` | a package in `mix.lock` that nothing uses | none |
| `elixir:deps:audit` | a retired Hex package or a new security advisory | `hex-audit.txt` |
| `elixir:dialyzer:check` | a new Dialyzer warning | `dialyzer.txt` |
| `elixir:test:warnings` (in `ci:test`) | a new compiler warning in a test file | `test-warnings.txt` |

Each gate has a control in `backend/test/tooling/` that plants a violation and checks that the gate fails.

## Terms With a Limited Scope

1. `neighborhood` — Approved for documents (decided 2026-11-29). The target scale is
   neighborhood-scale: several families on one deployment. Not approved for the
   interface: do not show the word to a person. Its governance questions are still
   open. See `ia-lexicon.md`.

## Review Rule

Any new naming proposal that affects security/state/policy boundaries must:

1. update `docs/ia-lexicon.md` first,
2. pass `./run lint:lexicon`,
3. then update implementation docs/code.
