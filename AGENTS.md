# Famichat — Agent Rules

The tracking and verification rules apply across the repo. Follow the design system when changing the frontend.

## Track work in Linear

Use [FamiChat messaging](https://linear.app/famichat/project/famichat-messaging-6af8e1915eb3) in the [FAM team](https://linear.app/famichat/team/FAM/overview) for priorities, owners, blockers and progress. Keep product decisions, acceptance criteria and test evidence in the repo.

1. Read `docs/NOW.md` and check Linear before starting. Search by the permanent ID in `docs/requirements.yml` (for example, `DEV-07`) or by feature and milestone. Include completed and archived issues. Reuse the matching issue and keep its ID in the title. Check `docs/BACKLOG.md` and `docs/BACKLOG-ARCHIVE.md` for context. The old Svelte plan is superseded by ADR 013.
2. For new work, give the issue an observable outcome, an acceptance check and the relevant milestone. Link dependencies. Separate prototype work from app integration and label the study `Prototype`. A finished demo closes only the study.
3. Use Backlog for unselected work, Todo for selected next steps and In Progress while actively working. The register describes implementation coverage. Mirror `partial`, `missing` and `later` with the Partial, Missing and Deferred labels. Keep deferred work in Backlog. Remove obsolete coverage labels when the register changes.
4. Reference the FAM issue in the commit or PR. Before closing a requirement, update the register and tagged tests, run `cd backend && ./run mix famichat.requirements`, and verify the actual behavior. The register check establishes test coverage links only. Record the commit, observed result, verification limits and any remaining gap on the issue. Mark Done only when its acceptance checks pass. Implementation work also requires hosted CI as described below.
5. Verify the saved Linear issue and link it in the handoff. If access fails, report the pending update and its issue ID. Check for an existing write before retrying. Keep private preview addresses, credentials, device codes and real family data out of Linear and committed files.

---

## Continuous verification

- Keep a draft PR open against `main` for the active branch. Run focused checks as you edit. After each independently verified commit, push that commit to the PR branch and confirm that GitHub started checks for it. Keep unrelated work moving while CI runs.
- A failure blocks dependent issues. Investigate the failing job, reproduce it locally where possible, then push the verified fix. Keep affected implementation issues In Progress until CI passes.
- Before marking implementation work Done, run `node verification/ci/status.mjs` from the repo root with GitHub CLI signed in. Require exit zero. Record the exact passing PR head and checks link in Linear alongside the local acceptance evidence. A newer passing head can cover earlier commits it contains. The nightly deep QA job is intentionally skipped on PRs.

## Private preview handoffs

- Keep the preview separate from normal releases. Work from the actual serving snapshot. Preserve other changes on it and check for a concurrent publish before switching it. A checkout revision alone does not identify the preview.
- After building the assets, run `./run mix run --no-start scripts/preview/publish.exs "Short change label + PR number"` in the preview backend. Use a non-sensitive label. Restart the preview server for backend changes. The publisher snapshots the main JS and CSS, records fingerprints under `.tmp/preview/` and prints the ID. Rebuilding assets alone leaves the previous snapshot active.
- From the backend with Playwright available, run `node scripts/preview/check.cjs "$PREVIEW_ORIGIN" "$ID"` against the published site. Report the verified ID, what changed and the link `$PREVIEW_ORIGIN/#build=$ID`. If a different build won, report the mismatch. Keep preview links out of commits and Linear.

## Design System

### Typography

- **All text must go through `<.typography>`** — defined in `backend/lib/famichat_web/components/typography.ex`
- No raw `<p>`, `<h1>`–`<h6>`, `<span>` with text styling, or Tailwind typography classes (`text-sm`, `font-bold`, `leading-*`, etc.)
- `backend/lib/famichat_web/components/core_components.ex` may be used as a fallback in a pinch

### Spacing

- **No margins.** Use `gap` and space elements only.
- **No hardcoded pixel values** — no `px-[14px]`, no inline `style="margin: 8px"`, nothing
- **No raw Tailwind spacing classes** — no `p-4`, `mt-2`, `mb-6`, etc.
- Maximum **4 spacing units** per layout — if you need more, the layout needs rethinking

### General

- No hardcoded Tailwind classes for color, sizing, or layout beyond what the component system provides
- No inline styles
- **All user-visible strings must use `gettext/1`** — no bare string literals in templates. "Famichat" as a brand name is the only exception.

---

## QA Rules — Never commit without verifying

These rules exist because agents repeatedly committed broken code that was never tested.

### Before committing any backend or routing change

- `curl -sv http://localhost:8002/AFFECTED_ROUTE` — check the HTTP status and response body
- If you deleted a function, `grep -r "function_name" lib/` before committing — check for other callers
- If you modified a Plug or router, curl every route that pipeline touches

### Before committing any JS change

- Read the actual API response shape with `curl -s ENDPOINT | python3 -m json.tool`
- Verify field names match what the JS accesses — don't assume
- Check the equivalent working hook for comparison (e.g. login hook vs register hook)

### Before committing any template change

- `mix compile` must be clean (zero errors, no new warnings)
- If you removed a helper function, search all templates for calls to it: `grep -r "function_name" lib/famichat_web/`

### The rule

**If you have not curled the endpoint or seen the actual output, you have not tested it. Do not commit.**

---

## URL / Routing Rules

- **Never hardcode locale in paths.** Use `locale_path(socket, "/path")` or `locale_path(assigns, "/path")` — defined in `FamichatWeb.LiveHelpers`, available in all LiveViews automatically.
- No `/en/...` or `/ja/...` string literals in LiveView `.ex` or `.heex` files
- The `LocaleRedirection` plug handles locale prefixing at the HTTP layer; `locale_path/2` handles it in LiveView navigations

---

## Architecture Rules

- Read `docs/NOW.md` before starting any task — it states what works in the alpha and which checks remain open
- Read `docs/decisions/013-server-is-an-mls-delivery-service.md` (ADR 013) before any encryption work. The server is an MLS delivery service and all keys live on devices. There is no Svelte client and no server-side MLS NIF; ADR 011 and ADR 012 are superseded
- Read `docs/SPEC.md` for product intent — don't build features marked as deferred or L3+
- Follow [Track work in Linear](#track-work-in-linear) for current issues and check the repo for existing work before starting.
- Throwaway LiveViews (auth, onboarding) must stay tightly coupled — no abstractions, no shared components beyond what already exists

### Bounded Context Discipline

- **Never cross context boundaries with direct `Repo` calls.** If you need to create a `Chat.Family` from `Auth.Onboarding`, call `Chat.create_family/1` — do not call `Repo.insert(Family.changeset(...))` directly.
- The ownership map is in `docs/ia-boundary-guardrails.md`. When in doubt, check it.
- Run `cd backend && ./run docs:boundary-check` after any change that touches schemas or context modules. Zero violations is the gate.
- Naming must match `docs/ia-lexicon.md`. Use `family` not `household`, `passkey` not `credential` (for sign-in; an MLS credential is a different thing and keeps its MLS name), `community` not `server`. The lexicon is the canonical source.

### LiveView Authorization

- **Any LiveView whose path contains `admin` must verify role on `on_mount`, not just authentication.** Passing `:ensure_authenticated` is not sufficient. Add an explicit check: `if current_user.role != :community_admin, do: redirect(to: ~p"/en/")`. Being the developer means you are always the admin — tests with non-admin users are the only way to catch this gap.
- **Conditionally rendered destructive UI (Admin Controls, revoke, reset) must use the same role check.** A `<%= if @current_user.role == :community_admin do %>` guard is required. Never condition on `current_user` presence alone.

### LiveView State Survival

- **Assign-only state is lost on WebSocket reconnect.** Any state that must survive a network interruption (mobile sleep, tab backgrounding, flaky connection) must be stored in one of: session (via `put_session`), URL params (via `push_patch`), or the database.
- This applies to multi-step flows especially — tokens, step progress, form data.

### Copy and Brand Voice

- **Read `docs/brand-positioning.md` before writing any user-facing copy.** Headings, button labels, helper text, error messages — everything.
- Use "Sign in" not "Log in", "Set up" not "Create", "name" not "username".
- No corporate speak. Warm and familial. Avoid E2EE claims in user-facing copy. Phase 3 still needs independent device verification. See [current limits](docs/NOW.md#device-approval). Never show an MLS word (KeyPackage, Welcome, commit, epoch, credential) to a person.

### Config and Branding Consistency

- **Every env var read in `runtime.exs` must be documented in `.env.production.example`.** If you add a new `System.get_env("FOO")` to runtime.exs, add it to the example file with: what it does, whether it's required or optional, its default value, and the `openssl` command to generate it (if it's a secret).
- **Branding values must stay in sync across 4 touchpoints.** If you change the app name or display name, update all of: `config/config.exs` (`:app_name`), `assets/static/site.webmanifest` (`name` + `short_name`), `.env.production.example` (`WEBAUTHN_RP_NAME`), and `lib/famichat_web/app_name.ex` (fallback string). The `app_name()` helper is the runtime source of truth — all templates should use it, never hardcode the brand name.
- **After running `bin/rename-project`**, verify: `mix compile` succeeds, `./run docs:boundary-check` passes, and the batch missing-var check in `runtime.exs` still lists the correct env var prefixes.

---

## Canonical Docs

These docs form the project's constraint system. Agents must read them before making decisions that touch their domains.

| Doc | What it governs | When to read it |
|-----|----------------|-----------------|
| `docs/SPEC.md` | Product intent, scope, layers, entry points | Before building any feature |
| `docs/NOW.md` | Current state, active bugs, what's shipped | Before starting any task |
| `docs/requirements.yml` | Permanent messaging IDs, coverage and expected checks | Before changing a messaging requirement |
| `docs/BACKLOG.md` and `docs/BACKLOG-ARCHIVE.md` | Historical context and completed work | Before opening new issues |
| `docs/ia-lexicon.md` | Canonical naming | Before naming anything |
| `docs/ia-boundary-guardrails.md` | Module ownership, context boundaries | Before writing cross-module code |
| `docs/decisions/013-server-is-an-mls-delivery-service.md` | Encryption architecture, trust model, the four phases | Before touching crypto, MLS, or security |
| `docs/brand-positioning.md` | Copy, tone, user-facing language | Before writing any UI text |

---

## Research and Documentation Workflow

### Ephemeral vs durable artifacts

- **`.tmp/`** is for research, agent outputs, review findings, and working state. These are disposable.
- **`docs/`** is for canonical, evergreen project docs. These are the source of truth.
- Findings move from `.tmp/` to `docs/` via the `/promote` skill or manual triage. They never move the other way.
- `docs/BACKLOG.md` items may **point to** `.tmp/` files for detail. Do not delete `.tmp/` files that are pointed to.

### Skills available

| Skill | When to use |
|-------|------------|
| `/orient` | Ground yourself in the project before starting work |
| `/research <slug>` | Explore a topic from multiple angles with parallel agents |
| `/synthesize <slug>` | Converge research into a single consensus document |
| `/promote` | Move consensus findings into canonical docs |
| `/implement` | Execute a plan with review gates |
| `/harness` | After reviews, identify recurring mistakes and improve tooling |

---

## The `./run` Script (Dockerized Taskfile)

**Location:** `backend/run` — all commands run from `backend/` directory.

The app runs in Docker. **Never run `mix`, `cargo`, `psql`, or `npm` directly on the host.** Everything goes through `./run`, which dispatches to `docker compose exec web <command>`.

### How it works

```text
./run <function_name> [args...]
```

The script is a bash Taskfile. Each top-level `function` is a subcommand. `./run help` lists them all. The core plumbing:

- `./run cmd <anything>` — runs any command inside the `web` container (e.g., `./run cmd mix ecto.migrate`)
- `_dc` (internal) — wraps `docker compose exec` with TTY detection
- `_build_run_down` (internal) — `docker compose build` → `run` → `down` (for one-shot tasks)

### Commands agents use most

| Task | Command |
|------|---------|
| **Run mix command** | `./run cmd mix <task>` or `./run mix <task>` |
| **Reset database** | `./run db:reset` (stops web, drops DBs, runs ecto.setup, restarts) |
| **Run all tests** | `./run elixir:test` |
| **Run one test file** | `./run elixir:test:file <path>` |
| **Credo (strict)** | `./run cmd mix credo --strict` |
| **Format Elixir** | `./run elixir:format` |
| **IEx console** | `./run iex` |
| **Rust fmt** | `./run rust:fmt` |
| **Rust clippy** | `./run rust:clippy` |
| **Rust tests** | `./run rust:test` |
| **JS lint** | `./run js:lint` |
| **JS tests** | `./run js:test` |
| **Shell into container** | `./run shell` |
| **psql** | `./run psql` (connects to Postgres container) |
| **Lint everything** | `./run lint:all` |
| **Test everything** | `./run test:all` |
| **Boundary check** | `./run docs:boundary-check` |

### What NOT to do (real mistakes from agent sessions)

| Wrong command | Why it fails | Correct command |
|---|---|---|
| `cd backend && ../run cmd mix compile` | `../run` doesn't exist — the script is at `backend/run` | `cd backend && ./run cmd mix compile` |
| `cd backend && mix compile` | Bare `mix` runs on the host — wrong Elixir/OTP, no env vars, no DB access | `cd backend && ./run cmd mix compile` |
| `cd backend && ./run cmd mix ecto.reset` | `ecto.reset` runs inside the container but `db:reset` handles the full lifecycle (stop web, drop DBs, setup, restart) | `cd backend && ./run db:reset` |
| `mix test` | Host mix, wrong environment | `cd backend && ./run elixir:test` |
| `cd backend && ./run cmd mix compile --warnings-as-errors` | Don't compile manually — hot reload handles it | Don't. Just save the file. |
| `cargo test` | Host cargo, wrong toolchain | `cd backend && ./run rust:test` |
| `cargo fmt --manifest-path infra/Cargo.toml --all` | Host cargo | `cd backend && ./run rust:fmt` |

### Critical rules for agents

1. **Always run from `backend/`:** `cd backend && ./run <cmd>`, not `cd backend && ../run`
2. **Never run bare `mix` on the host** — it won't have the right Elixir/OTP version or env vars
3. **`db:reset` is destructive** — it drops both `famichat` and `famichat_test` databases, re-runs migrations, and restarts containers. Don't run without user confirmation.
4. **Hot reload is active** — Elixir file changes are picked up automatically. Don't restart the server or recompile manually after editing `.ex`/`.heex` files.
5. **Rust changes require `./run rust:fmt && ./run rust:clippy && ./run rust:test`** — Rust code is not hot-reloaded
