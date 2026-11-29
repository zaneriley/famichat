# IA/DDD Boundary Guardrails

**Last Updated**: 2026-11-29
**Authority Inputs**: [ia-lexicon.md](ia-lexicon.md), [ADR 013](decisions/013-server-is-an-mls-delivery-service.md)

## Goal

Keep naming and ownership boundaries stable so implementation work does not drift across domains.

## Locked Core Domain Terms

1. `conversation`, `message`, `family` remain locked core entities.
2. Durable messaging crypto state term: `conversation security state`. Under ADR 013 it lives only on devices.
3. Chat-domain policy term: `conversation security policy`.
4. MLS words are used as they are: `KeyPackage`, `Welcome`, `commit`, `epoch`, `credential`.
5. Four words of our own: `client` (the MLS member on one device), `conversation log`, `roster`, `gap`.
6. `client inventory` is retired.

## Ownership Boundary

1. `Famichat.Chat` owns conversations, messages, policy decisions, and the MLS delivery service: KeyPackages, the conversation log, and the roster. There is no new context for MLS work.
2. The server holds no MLS private state. The client core on each device (`famichat_mls_core`, today `backend/infra/mls_wasm`) owns all private keys and all MLS group state. The server cannot read or overwrite it.
3. MLS nouns are allowed in Chat-owned module, table, and field names (for example `key_packages`, `security_epoch`).

4. `Famichat.Accounts.FamilyContext` owns active-family resolution. It depends on Accounts schemas and Repo only; it does NOT depend on `Famichat.Auth` (to avoid circular dependencies). It is not part of `Famichat.Chat` or `Famichat.Auth`.
5. "Set up your family space" is shown on the public front door as a secondary action (below the sign-in button) when the instance is bootstrapped and `self_service_enabled` is `true`. Self-service family creation is rate-limited (3 per IP per hour) and creates isolated family spaces; it does not grant access to existing families. The URL itself is the admission gate -- the operator chose to share the server address, and that is a trust decision. An operator toggle (`self_service_enabled`, default `true`) controls whether this CTA appears; when `false`, the front door reverts to invite-only. This toggle is planned as a boolean at MLP, evolving to a tri-state (`:open`, `:approval_required`, `:closed`) at L3.
6. The interface never shows an MLS word to a person.

## Naming Guardrails

Use:
1. `Famichat.Chat.ConversationSecurityPolicy`
2. `KeyPackage` / `key_packages`, `Welcome`, `commit`, `epoch`, `credential` (MLS meaning) in Chat code names
3. `client`, `conversation log`, `roster`, `gap`
4. `channel_token` as the canonical term for WebSocket auth tokens

Avoid in active docs/code:
1. `ConversationEncryptionPolicy`
2. `ConversationTypePolicy` for security-only behavior
3. `message security state` for durable conversation state naming
4. `client inventory` in any form
5. `channel_bootstrap_token` — canonical term is `channel_token`
6. Any MLS word in text that a person sees
7. Names from the dropped plans. See "Retired Terms" in `ia-lexicon.md`

## Automated Drift Check

### Naming drift (grep-based)

Run:

```bash
cd backend && ./run docs:boundary-check
```

This check is also wired into `./run ci:lint` and `./run lint:all`.

### Compile-time boundary enforcement

Run:

```bash
cd backend && ./run cmd mix compile
```

The `boundary` hex package (`:boundary` compiler, `mix.exs` line 83) validates all `use Boundary` annotations at compile time. It checks that every cross-module call respects declared `deps` and `exports`. Violations appear as compiler warnings. The `:boundary` compiler is active for all non-test builds (`compilers/1` in `mix.exs` line 38).

Current check scope (active docs):
1. `docs/SPEC.md`
2. `docs/ia-lexicon.md`
3. `docs/ia-boundary-guardrails.md`
4. `docs/NOW.md`
5. `docs/BACKLOG.md`
6. `docs/brand-positioning.md`
7. `docs/DECISIONS.md`

Note (2026-11-29): the `docs:boundary-check` script in `backend/run` is out of date. It must be updated to match this document and the lexicon:

1. It still lists `docs/E2EE_INTEGRATION.md` (removed) and ADR 012 (superseded by [ADR 013](decisions/013-server-is-an-mls-delivery-service.md)).
2. It does not scan `docs/ia-lexicon.md`, `docs/ia-boundary-guardrails.md`, or `docs/BACKLOG.md`, although this list says so.
3. Its rule for `key package inventory policy` tells the writer to use "client inventory policy wording". That term is retired.
4. Its rules for `CookieOrBearerAuth`, `CryptoService`, `WorkerSupervisor`, and `boot token` point to names from the dropped Svelte plan.
5. Its rule for `MLSStateStore` points to `ConversationSecurityStateStore`, which belongs to the deleted server-side MLS path.

## Terms With a Limited Scope

1. `neighborhood` — Approved for documents (decided 2026-11-29). The target scale is
   neighborhood-scale: several families on one deployment. Not approved for the
   interface: do not show the word to a person. Its governance questions are still
   open. See `ia-lexicon.md`.

## Review Rule

Any new naming proposal that affects security/state/policy boundaries must:
1. update `docs/ia-lexicon.md` first,
2. pass `docs:boundary-check`,
3. then update implementation docs/code.
