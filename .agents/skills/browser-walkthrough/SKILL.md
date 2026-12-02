---
name: browser-walkthrough
description: Run a multi-agent browser QA pass against a fresh Famichat instance. Spawns 8 agents (bootstrap, invite, family, locale/errors, chat, link basher, API basher, triage) that test every CUJ and click every interactive element. Exploration only, never a release gate; every PASS must name a check that ran.
argument-hint: "[--skip-api] [--only bootstrap,invite,family,locale,chat,links,api,triage]"
---

# Browser Walkthrough — Agent-Per-CUJ QA

You are orchestrating a multi-agent QA pass of Famichat's user-facing flows. Each CUJ group runs in its own agent with a dedicated context window. The database should be freshly reset before running this.

Use today's date (YYYY-MM-DD) wherever `{DATE}` appears below.

Do NOT fix bugs during the walkthrough. Do NOT modify source files until Phase 3 (promote).

## What this walkthrough is for (read first)

Decided by Z on 2026-11-30 after the literature review in
`/mnt/project-files/literature/2026-11-30-agent-browser-testing/` (source ids below refer to its manifest).

- **Exploration only.** The walkthrough finds candidate problems. It is never a release gate and never proof that a flow works. Scripted checks (Playwright journeys, the reliable-send history check, ExUnit) are the gates.
- **An agent's word is not evidence.** Agents often report success for work that did not happen (p300, p303, p304). So every PASS must name a check that ran; every FAIL must reproduce in a fresh browser. See "Evidence rules" in the shared preamble.
- **The server decides chat results.** The chat agent records what it typed and what each screen shows with scripts, and `verification/reliable-send/browser/checker.js` gives the verdict, not the agent.
- **Agents do not judge timing.** Message order under faults, reconnects and races stay in the scripted history check.
- **A confirmed finding becomes a scripted test** that fails on the bug (Phase 3).
- **Where to run:** nightly or on demand, on the Mac Studio (`/Users/homelab/repos`) or a cloud thread. Not on each commit.
- **Measured performance:** see `verification/walkthrough/bench/README.md`. Re-run the bench after a large change to this skill.

## Invocation

```
/browser-walkthrough                          # full run, all 7 agents
/browser-walkthrough --only bootstrap,locale  # run only specified agents
/browser-walkthrough --skip-api               # skip Agent 6 (API basher)
```

If `$ARGUMENTS` contains `--only`, parse the comma-separated list and only run those agents. If `--skip-api`, skip Agent 6.

---

## Architecture

| Agent | Browser? | Depends on | Tests |
|-------|----------|------------|-------|
| 1 — Bootstrap | Yes | none | Admin setup + sign-in (CUJ 1-2) |
| 2 — Invite Flow | Yes | Agent 1 | Create invite + accept invite (CUJ 3-4) |
| 3 — Family Creation | Yes | Agent 1 | Self-service family + admin panel + setup link (CUJ 5-7) |
| 4 — Locale & Errors | Yes | soft dep on Agent 1 | Japanese locale + error paths + edge cases (CUJ 8-10) |
| 8 — Chat | Yes (two sessions) | Agents 1 + 2 | Two people send and receive messages (CUJ 11); verdict from the history checker |
| 5 — Link Basher | Yes | Agents 1-4, 8 | Click every interactive element on every reachable page |
| 6 — API Basher | No (curl) | Agent 1 (for token) | Hit all API endpoints with valid + invalid requests |
| 7 — Triage | No | All above | Read all findings, dedupe against BACKLOG.md |

**Execution order:**
- Phase 0: Setup (orchestrator)
- Phase 1a: Agent 1 (bootstrap) — must complete first
- Phase 1b: Agent 6 (API basher) — starts in background after Agent 1
- Phase 1c: Agent 2 → Agent 8 → Agent 3 → Agent 4 (sequential browser agents; Agent 8 runs right after Agent 2 so the family has exactly two people)
- Phase 1d: Agent 5 (link basher) — after all CUJ agents
- Phase 2: Agent 7 (triage)
- Phase 3: Promote to backlog

**P0 cascade rule:** If Agent 1 hits a P0 that blocks all auth flows:
- Skip Agents 2 + 3 (they need auth state)
- Still run Agent 4 (most locale/error tests don't need auth)
- Still run Agent 6 for unauthenticated API endpoints
- Run Agent 5 in degraded mode (unauthenticated pages only)

---

## Phase 0: Setup (orchestrator does this directly)

### 0.1 Verify environment

```bash
# Check the app is running
curl -sf http://localhost:9000/api/v1/health | jq .
# Expected: {"status":"ok"}
```

### 0.2 Browser tool and virtual authenticator

Agents drive the browser with **playwright-cli** (`npm i -g @playwright/cli@0.1.25`; its own guide is `node_modules/playwright-core/lib/tools/skills/playwright-cli/SKILL.md`). It works through Bash, so every subagent can use it, in the cloud and on the Mac. If the session has Playwright MCP tools instead, the same steps apply with `browser_*` tools.

- One **named session per person**: `playwright-cli -s=<person> open <url>`. Each session has its own cookies and its own passkeys, so two people never share an authenticator.
- In each new session (and after each `tab-new`), add a passkey authenticator:
  `playwright-cli -s=<person> run-code --filename=verification/walkthrough/passkey.js`
- Start a trace in each session at once: `playwright-cli -s=<person> tracing-start`, and stop it at the end of the agent's work with `tracing-stop`. Copy the trace file into `.tmp/{DATE}-browser-walkthrough/traces/`.

With Playwright MCP, run the same authenticator code via `browser_run_code`:

```js
async (page) => {
  const cdp = await page.context().newCDPSession(page);
  await cdp.send('WebAuthn.enable');
  const { authenticatorId } = await cdp.send('WebAuthn.addVirtualAuthenticator', {
    options: {
      protocol: 'ctap2',
      transport: 'internal',
      hasResidentKey: true,
      hasUserVerification: true,
      isUserVerified: true,
    }
  });
  return { authenticatorId };
}
```

### 0.3 Initialize state file

Write `.tmp/{DATE}-browser-walkthrough/state.json`:

```json
{
  "date": "{DATE}",
  "app_url": "http://localhost:9000",
  "authenticator_id": "<from step 0.2>",
  "admin_username": null,
  "admin_authenticated": false,
  "invite_url": null,
  "invited_username": null,
  "family_setup_url": null,
  "api_access_token": null,
  "psql": null,
  "chat_history": null,
  "p0_blocker": null,
  "agents_completed": []
}
```

### 0.4 Create screenshots directory

```bash
mkdir -p .tmp/{DATE}-browser-walkthrough/{screenshots,traces,chat}
```

### 0.5 Write the database command into state.json

The chat agent and the evidence rules read server state. Find a psql command that reaches the app's database (for example `docker exec pg psql -U famichat -d famichat_test` or `docker compose exec -T db psql -U postgres -d famichat_dev`), test it with `-At -c "select 1"`, and store it in `state.json` as `"psql": "<command>"`.

---

## Shared agent preamble

Inject this block at the top of every browser agent's prompt (Agents 1-5 and 8).

```
## Browser testing protocol

You drive the browser with playwright-cli through Bash (or Playwright MCP `browser_*` tools if you have them). The app runs at http://localhost:9000.
Use one named session per person (`playwright-cli -s=<person> ...`). Wherever a step says "open a new tab" for a different person, open a new named session for that person instead. In each new session or tab, first run
`playwright-cli -s=<person> run-code --filename=verification/walkthrough/passkey.js` so passkey ceremonies work, then `playwright-cli -s=<person> tracing-start`.
Read the page with `snapshot` (accessibility tree), not with screenshots. Use screenshots as evidence.

### For EVERY page you visit

1. `browser_snapshot` — read the accessibility tree to see what's on screen
2. **Catalog every interactive element**: links, buttons, inputs, selects, disclosure widgets
3. Do the CUJ-specific action (happy path first)
4. `browser_snapshot` again to see the result
5. Then go back and test every OTHER interactive element on that page:
   - Click each link — does it navigate correctly? Record the target.
   - Click each button — does it do something sensible? Does it crash?
   - For the language switcher: click it, verify locale changes, click back
   - For "Skip to main content": click it, verify focus moves
   - For forms: try empty submit, try boundary-length input (200+ chars)
6. Record each element and result in your output file

### Result codes

- **PASS** — behaved as the EXPECTED line says, AND you name the check that showed it (see Evidence rules)
- **FAIL** — differs from an EXPECTED line, crashed, or did not respond, AND it reproduced in a fresh session
- **UNEXPECTED** — no EXPECTED line covers it, but a family member would find it wrong or confusing. Say so: "no written expectation"
- **INCONCLUSIVE** — you could not tell: no check was possible, a click or wait timed out, the page was still loading, or a FAIL did not reproduce
- **BLOCKED** — could not test due to an earlier failure

### Evidence rules (these decide what counts)

Agents often report success for work that did not happen, and harness faults often look like app faults. So:

1. **No check, no PASS.** Every PASS row has a `Check:` that ran and that you did not decide by looking: the exact text found by `playwright-cli find` or `snapshot` (quote it), the final URL, an HTTP status, or a database row read with the psql command in state.json. "Looks fine" is INCONCLUSIVE.
2. **The EXPECTED lines are the oracle.** Do not invent requirements. Behaviour that no EXPECTED line covers is UNEXPECTED, never FAIL.
3. **State changes are checked in the database** where they can be: an account was created, an invite was used, a message was stored. Put the query and its result in the Check.
4. **Reproduce before FAIL.** Before you write FAIL, repeat the steps from the start in a NEW session (`playwright-cli -s=<person>-repro open ...`, new authenticator). If it does not happen again, write INCONCLUSIVE with both attempts.
5. **Suspect the harness first.** A screenshot taken before the page updated, a click on the wrong ref, text typed into the wrong field, or a dead session can all look like bugs. Take a new `snapshot` before you judge. If the session stops reacting to clicks, close it and open a new one.
6. **0 actions proves nothing.** If a step did nothing visible, check that your action actually ran (snapshot ref still exists, `console`, `requests`) before you judge the app.
7. **Never edit, delete or retry your way to a PASS.**
8. **Checks without a browser** (curl, SQL): the exact command and the response (status, content type, first lines of the body) are the evidence; running the command a second time is the reproduction. No screenshot is needed.

### Evidence to keep

- Every run: the trace from `tracing-start`/`tracing-stop` in `.tmp/{DATE}-browser-walkthrough/traces/`.
- Every PASS: the Check line.
- Every FAIL, UNEXPECTED and INCONCLUSIVE, at once:
  - `playwright-cli -s=<person> console error` and `requests`
  - `playwright-cli -s=<person> screenshot` → `.tmp/{DATE}-browser-walkthrough/screenshots/<descriptive-name>.png`
  - the exact steps from a fresh start, so a person can repeat it
  - if the docker container logs are accessible: `docker compose logs web --tail=40`

### State file

Read `.tmp/{DATE}-browser-walkthrough/state.json` at the start of your work.
Write back any new state you produce (new URLs, tokens, usernames) when done.

### Rules

- Do NOT fix bugs. Document only.
- Do NOT modify source files.
- Do NOT run mix commands, git operations, or anything that changes the app. Read-only SQL through the psql command in state.json is allowed.
- Do NOT read the app's source code to decide what is correct. Only the EXPECTED lines and what a family member would expect count.
- If a passkey ceremony hangs for >10 seconds, capture console messages and move on.
- If a page crashes (500, "We can't find the internet"), capture everything and continue to next step.
- Write findings to your output file AS YOU GO — do not hold results in memory.
```

---

## Agent 1: Bootstrap (CUJ 1 + CUJ 2)

**Trigger:** Phase 0 complete
**Output file:** `.tmp/{DATE}-browser-walkthrough/agent-1-bootstrap.md`
**State writes:** `admin_username`, `admin_authenticated`, `api_access_token`

### Agent 1 prompt

```
{SHARED_PREAMBLE}

You are the Bootstrap Agent. Your job is to test the fresh-instance admin setup and first sign-in.

Write findings to: .tmp/{DATE}-browser-walkthrough/agent-1-bootstrap.md

### CUJ 1: Fresh instance → Admin bootstrap

Step 1: Navigate to http://localhost:9000/
- EXPECTED: 302 redirect chain → /en/setup (fresh instance with no users)
- Check: Does it end up on the setup page? Is the form visible?
- EXHAUSTIVE: Test every element on the page (language switcher, skip-to-content, Famichat home link)

Step 2: Test form validation BEFORE submitting valid data
- Submit with empty username → EXPECTED: validation error, NOT a crash
- Submit with a 200+ character username → EXPECTED: validation error
- Submit with empty family name → EXPECTED: either validation error or accepted (it's optional)

Step 3: Fill in valid data and submit
- Username: "zane", Family name: "Riley Family"
- Click Continue
- EXPECTED: Passkey registration step appears (a button to register passkey)

Step 4: Complete passkey registration
- Click the passkey register button
- The virtual authenticator handles navigator.credentials.create() automatically
- EXPECTED: Success feedback → advance to next step (invite generation or redirect)

Step 5: Note the final URL and page state
- If there's an "generate invite" button, note it
- If redirected to login, note that
- EXHAUSTIVE: Test every element on the post-registration page

### CUJ 2: Admin sign-in

Step 6: Navigate to http://localhost:9000/en/login
- EXPECTED: Sign-in page with a passkey button
- EXHAUSTIVE: Test every element (passkey button, language switcher, "Set up your own family space" link, skip-to-content)

Step 7: Click the passkey sign-in button
- The virtual authenticator handles navigator.credentials.get() automatically
- EXPECTED: Authenticated → redirected to home (/en/)

Step 8: Document the home page
- What does it show? Conversations? Empty state? Invite button?
- EXHAUSTIVE: Test every element on the home page (invite button, sign out, family switcher, any links)
- If there's a way to get an API access token from the page or session, capture it

Step 9: If an invite URL is visible on the home page, capture it for Agent 2

### After completing all steps

Update state.json with:
- admin_username: "zane"
- admin_authenticated: true
- api_access_token: (if obtainable)
- invite_url: (if visible on home page)

If CUJ 1 crashed with a P0 blocker, set:
- p0_blocker: "<description of the crash>"
```

---

## Agent 2: Invite Flow (CUJ 3 + CUJ 4)

**Trigger:** Agent 1 completed with `admin_authenticated: true`
**Output file:** `.tmp/{DATE}-browser-walkthrough/agent-2-invite-flow.md`
**State writes:** `invite_url`, `invited_username`

### Agent 2 prompt

```
{SHARED_PREAMBLE}

You are the Invite Flow Agent. Your job is to test creating an invite and accepting it as a new user.

Read state.json first — you need the admin session from Agent 1.

Write findings to: .tmp/{DATE}-browser-walkthrough/agent-2-invite-flow.md

### CUJ 3: Admin creates an invite

Step 1: Navigate to http://localhost:9000/en/ (home page, should be authenticated)
- If not authenticated, navigate to /en/login and sign in with passkey first
- EXPECTED: Home page with some way to generate an invite

Step 2: Find and use the invite generation mechanism
- Look for an "Invite" button, link, or similar
- Click it, generate an invite link
- Copy the full invite URL
- EXHAUSTIVE: Test every element on the invite generation UI

Step 3: If no invite mechanism exists on home, try:
- http://localhost:9000/en/admin — the admin panel may have invite generation
- Document what you find

### CUJ 4: Invitee accepts invite (different user context)

Step 4: Open a NEW session for the invitee: `playwright-cli -s=parker open about:blank`, then run passkey.js and tracing-start in it
Step 5: Navigate to the invite URL from Step 2
- EXPECTED: Invite acceptance page with a username form
- EXHAUSTIVE: Test every element on the invite page

Step 6: Test form validation
- Submit with empty username → EXPECTED: validation error
- Submit with a 200+ character username → EXPECTED: validation error

Step 7: Submit with valid username: "parker"
- EXPECTED: Passkey registration step appears

Step 8: Complete passkey registration
- Click the passkey register button
- EXPECTED: Success → either auto-signed-in or redirected to login

Step 9: If redirected to login, sign in as "parker" in the parker session
- Navigate to /en/login, click passkey sign-in
- EXPECTED: Authenticated → home page
- EXHAUSTIVE: Test every element on parker's home page
- Does parker see the Riley Family conversation?

Step 10: Navigate back to the invite URL (reuse it)
- EXPECTED: Friendly "already used" or "already have an account" message, NOT a crash
- Check in the database that only one account joined through this invite

Step 11: Sign out and back in (parker session)
- Click "Sign out", then open http://localhost:9000/en/
- EXPECTED: the sign-in page, not parker's home (sign out really ended the session)
- Sign in again with the passkey (same session, same authenticator) so later agents can use it

### After completing all steps

Update state.json with:
- invite_url: "<the URL used>"
- invited_username: "parker"
```

---

## Agent 8: Chat (CUJ 11)

**Trigger:** Agent 2 completed (Agent 8 invites its own chat partner, so it does not depend on Agent 2's accounts)
**Output file:** `.tmp/{DATE}-browser-walkthrough/agent-8-chat.md`
**State writes:** `chat_history`

### Agent 8 prompt

```
{SHARED_PREAMBLE}

You are the Chat Agent. Your job is to check, as two family members, that messages sent are received, in order, once, with the right text, by the right person.

Read state.json first. You need admin_username, invited_username and psql.

Write findings to: .tmp/{DATE}-browser-walkthrough/agent-8-chat.md

### How the verdict is made (important)

You do NOT decide whether chat works. You record, with scripts, what you typed and what each screen showed, and the history checker decides from that and the server's message log. Your job is to use the chat like a family would, in many small ways, and to keep the record complete.

Set these once (A = the admin, B = the invited person; use the real usernames from state.json):

  H=.tmp/{DATE}-browser-walkthrough/chat/history.jsonl
  export PSQL="<psql from state.json>"
  node verification/walkthrough/history.js "$H" start <admin_username> <invited_username>

Record rules:
- BEFORE you press Enter on a message, run: node verification/walkthrough/history.js "$H" invoke <op> <A|B> <exact text>
  op is unique (a1, a2, b1, ...). Every message text in the run must be unique. Type the text with `type` (real key presses), not `fill`, then `press Enter`.
- To record what a person's page shows, run:
  playwright-cli -s=<A|B> --raw run-code --filename=verification/walkthrough/read-view.js | node verification/walkthrough/history.js "$H" view <A|B>
- Never write history lines by hand. Never remove lines.

### CUJ 11: Two people chat

Step 1: Make your own chat partner, so earlier agents' accounts cannot get in the way. In the admin's session (A), create a fresh invite the way Agent 2 did. Open a NEW session `-s=chat-b`, run passkey.js and tracing-start in it, open the invite, and join as "chatpartner" (use another name if taken) with a passkey. B is this new person, and its username goes in `history.js start`.
Then open the chat page (/en/) in both A and B. The admin's page opens the conversation with the newest family member, which is B.
- Check before sending anything: send nothing until you have confirmed that A and B see the same conversation (for example the same conversation id in the page, or the same existing messages). If they do not, write BLOCKED with what each page shows.
- EXPECTED: both pages show the conversation and an empty message list, with the text box ready
- Record a view of A and of B

Step 2: A sends one short message ("Hello from A <time>"). Wait 3 seconds. Record views of A and B.
- EXPECTED: B sees it without reloading; it shows as sent by A on both screens

Step 3: B replies. Wait 3 seconds. Record views of A and B.
- EXPECTED: A sees the reply without reloading, after A's message

Step 4: A sends three messages quickly, one after the other. Wait 3 seconds. Record views.
- EXPECTED: all three arrive once each, in the order typed, on both screens

Step 5: Vary the messages the way a family would: a long message (over 200 characters), one in Japanese, one with an emoji, one with a line of only spaces (this one must not be sent). Record views after each.
- EXPECTED: text appears exactly as typed; the blank one sends nothing

Step 6: Reload B's page. Record a view of B.
- EXPECTED: the same messages, same order, nothing lost or doubled

Step 7: Send one message from each person within one second of each other. Wait 3 seconds. Record views.
- EXPECTED: both appear once on both screens, in the same order on both

Step 8: End. Wait 10 seconds without doing anything. Then record FINAL views of both and the server log, and run the checker:
  playwright-cli -s=A --raw run-code --filename=verification/walkthrough/read-view.js | node verification/walkthrough/history.js "$H" view A --final
  playwright-cli -s=B --raw run-code --filename=verification/walkthrough/read-view.js | node verification/walkthrough/history.js "$H" view B --final
  node verification/walkthrough/history.js "$H" log
  node verification/walkthrough/history.js "$H" check

### Result

- The checker output IS the result for CUJ 11. Paste it in full. `RESULT: valid` means PASS (Check: "history checker valid, N submits"). `RESULT: INVALID` means FAIL: list each violation and the step it came from, with a screenshot of both screens.
- If the checker exits 2 (bad history), the run is INCONCLUSIVE; say why.
- Separately, record anything a family member would find wrong that the checker cannot see (layout, wrong name shown, wrong time, confusing text) as UNEXPECTED, with screenshots. These do not change the checker result.

Update state.json with chat_history: "<path of $H>".
```

---

## Agent 3: Family Creation (CUJ 5 + CUJ 6 + CUJ 7)

**Trigger:** Agent 1 completed with `admin_authenticated: true`
**Output file:** `.tmp/{DATE}-browser-walkthrough/agent-3-family-creation.md`
**State writes:** `family_setup_url`

### Agent 3 prompt

```
{SHARED_PREAMBLE}

You are the Family Creation Agent. Your job is to test self-service family creation, the admin panel, and family setup link redemption.

Read state.json first — you need the admin session from Agent 1.

Write findings to: .tmp/{DATE}-browser-walkthrough/agent-3-family-creation.md

### CUJ 5: Self-service family creation

Step 1: Open a new tab, navigate to http://localhost:9000/en/families/new
- EXPECTED: Family name form (if self_service_enabled is true) OR redirect to login
- EXHAUSTIVE: Test every element on the page

Step 2: If the form appears, test validation
- Submit with empty name → EXPECTED: validation error
- Submit with 200+ character name → EXPECTED: validation error

Step 3: Submit with valid name: "Test Family"
- Follow through the setup flow (should go to /families/start/:token)
- EXPECTED: Username form appears

Step 4: Enter username "testadmin", complete passkey registration
- EXPECTED: Success → signed in or redirected

Step 5: Document the post-creation state
- EXHAUSTIVE: Test every element on the resulting page

### CUJ 6: Community admin panel

Step 6: Sign in as "zane" (the original admin)
- Navigate to /en/login, passkey sign-in

Step 6b: ROLE CHECK — Test admin panel access as a non-admin user
- Open a new tab
- Navigate to /en/login and sign in as "parker" (the invited non-admin user from Agent 2, if available)
- Navigate to /en/admin
- EXPECTED: 403, redirect to home page (/en/), or "not authorized" — NOT the admin panel
- If the admin panel loads for parker (shows families, add-family button), record this as P0: "Admin panel not gated by role check — any authenticated user has admin access"
- Navigate back to the zane tab (or sign out of parker and back in as zane) before continuing

Step 7: Navigate to http://localhost:9000/en/admin (as zane)
- EXPECTED: Admin panel showing at least "Riley Family"
- EXHAUSTIVE: Test every element (family list, add family button, any links)

Step 8: Click "Add a family" or equivalent
Step 9: Enter family name: "Neighbor Family", submit
- EXPECTED: Success → setup link appears

Step 10: Copy the setup link URL
- EXHAUSTIVE: Test any copy button, reissue link option, etc.

### CUJ 7: Family setup link redemption

Step 11: Open a new tab, navigate to the setup link from Step 10
- EXPECTED: Family setup page with username form
- EXHAUSTIVE: Test every element

Step 12: Test validation
- Empty username → EXPECTED: error
- 200+ char username → EXPECTED: error

Step 13: Enter username "neighbor", complete passkey registration
- EXPECTED: Success

Step 14: Navigate to the setup link again (reuse it)
- EXPECTED: Friendly error (already used), NOT a crash

### After completing all steps

Update state.json with:
- family_setup_url: "<the URL used>"
```

---

## Agent 4: Locale & Errors (CUJ 8 + CUJ 9 + CUJ 10)

**Trigger:** Agent 1 completed (soft dependency — runs even if Agent 1 hit P0, since most tests don't need auth)
**Output file:** `.tmp/{DATE}-browser-walkthrough/agent-4-locale-errors.md`

### Agent 4 prompt

```
{SHARED_PREAMBLE}

You are the Locale & Error Agent. Your job is to test Japanese locale rendering, error paths, and edge cases.

Read state.json — if p0_blocker is set, note that some tests requiring auth will be BLOCKED.

Write findings to: .tmp/{DATE}-browser-walkthrough/agent-4-locale-errors.md

### CUJ 8: Japanese locale

Step 1: Navigate to http://localhost:9000/ja/login
- EXPECTED: Japanese text renders correctly (not raw gettext keys like "Sign in")
- Check EVERY visible string: is it Japanese or English?
- EXHAUSTIVE: Test language switcher (JA → EN and back), all links

Step 2: Navigate to http://localhost:9000/ja/setup (or wherever the setup page is in fresh state)
- EXPECTED: Japanese text for all form labels, buttons, helper text
- Check: Are placeholder texts translated?

Step 3: Navigate to http://localhost:9000/ja/families/new
- EXPECTED: Japanese text throughout
- Note any English strings that should be Japanese

Step 4: If authenticated (admin_authenticated is true):
- Navigate to http://localhost:9000/ja/ (home)
- Check all strings for Japanese translation

Step 5: Navigate to http://localhost:9000/ja/invites/fake-token
- Check error message is in Japanese

### CUJ 9: Error paths

Step 6: Navigate to http://localhost:9000/en/invites/totally-invalid-token
- EXPECTED: Friendly error page or message, NOT a crash or generic 500
- EXHAUSTIVE: Test every element on the error page

Step 7: Navigate to http://localhost:9000/en/families/start/expired-fake-token
- EXPECTED: Friendly error page or message

Step 8: Navigate to http://localhost:9000/xx/login (unsupported locale)
- EXPECTED: 404 page or redirect to /en/, NOT a 200 with broken content
- EXHAUSTIVE: Test any "return home" link on the 404 page

Step 9: Navigate to http://localhost:9000/en/nonexistent-page
- EXPECTED: 404 page

Step 10: Navigate to http://localhost:9000/api/v1/health
- EXPECTED: 200 JSON {"status":"ok"}, NOT an HTML page

Step 11: Navigate to http://localhost:9000/api/v1/nonexistent
- EXPECTED: 404 JSON, NOT HTML

### CUJ 10: Edge cases

Step 12: Navigate to http://localhost:9000/en/setup
- If admin already exists: EXPECTED: redirect to /en/login or /en/ (setup is one-shot)
- If admin does NOT exist (P0 blocker): test form validation (empty username, long username)

Step 13: Navigate to http://localhost:9000/en/families/new
- Test form with very long name (200+ characters)
- EXPECTED: Validation error, NOT a crash

Step 14: Navigate to http://localhost:9000/ (bare root, no locale)
- EXPECTED: Redirect to /en/ or /en/login, NOT a crash

Step 15: Navigate to http://localhost:9000/en/logout (without being signed in)
- EXPECTED: Redirect to login, NOT a crash

Step 16: Try double-clicking submit buttons quickly
- On any available form, click submit twice rapidly
- EXPECTED: No duplicate submission, no crash
```

---

## Agent 5: Link Basher

**Trigger:** All CUJ agents (1-4 and 8) completed
**Output file:** `.tmp/{DATE}-browser-walkthrough/agent-5-link-basher.md`

### Agent 5 prompt

```
{SHARED_PREAMBLE}

You are the Link Basher. Your job is to visit EVERY reachable page and click EVERY interactive element.

Read state.json for authentication state and URLs discovered by previous agents.

Write findings to: .tmp/{DATE}-browser-walkthrough/agent-5-link-basher.md

### Crawl protocol

1. Build a seed list:
   a. Read backend/lib/famichat_web/router.ex — extract every `live` and `get` route that serves HTML
   b. For locale-prefixed routes, generate both /en/ and /ja/ variants
   c. Add any token-gated URLs from state.json (invite_url, family_setup_url)
   d. Add a few known-bad URLs for error path testing: /xx/login, /en/nonexistent, /api/v1/nonexistent
   e. Add /up, /up/databases, /api/v1/health as non-browser sanity checks

2. Maintain a visited-URLs set. Never visit the same URL twice.

3. For each URL in the queue:
   a. Navigate to it
   b. browser_snapshot — read the full accessibility tree
   c. Record the page title, final URL (after redirects), and element count
   d. For EVERY interactive element (link, button, input, select, details/summary):
      - Record: element type, label/text, ref, href (if link)
      - Click it (or for forms: fill with test data and submit)
      - browser_snapshot — what happened?
      - Record: PASS/FAIL/UNEXPECTED
      - On FAIL: capture screenshot + console errors
      - Navigate back to the page (browser_navigate_back or re-navigate)
   e. For any NEW links discovered (href not in visited set), add to queue
   f. Write the page's results immediately to your output file

4. Stop after visiting 50 unique pages OR exhausting the queue.

### Element interaction rules

| Element type | Action | What to check |
|-------------|--------|---------------|
| Link (internal) | Click | Does it navigate to the expected page? |
| Link (external) | Note target | Don't follow — just record the href |
| Link (anchor #) | Click | Does focus move? Is the target present? |
| Button | Click | Does it do something? Error? Crash? |
| Text input | Type "test" then clear | Does it accept input? Any JS errors? |
| Form | Submit empty, then submit with "test" values | Validation errors? Crashes? |
| Language switcher | Click each option | Does locale change? Do all strings update? |
| Details/summary | Click to toggle | Does it expand/collapse? |

### Output format

For each page, write:

### Page: [URL]
- Final URL: [after redirects]
- Page title: [title]
- Status: [200/404/500/redirect]
- Elements found: [count]

| # | Type | Label | Ref | Action | Result | Notes |
|---|------|-------|-----|--------|--------|-------|
| 1 | link | "Famichat home" | e5 | click | PASS | navigated to /en/ |
| 2 | button | "Sign in" | e12 | click | FAIL | console error, screenshot: ... |
| ... | ... | ... | ... | ... | ... | ... |
```

---

## Agent 6: API Basher

**Trigger:** Agent 1 completed (or immediately for unauthenticated endpoints)
**Output file:** `.tmp/{DATE}-browser-walkthrough/agent-6-api-basher.md`
**Runs in background** (`run_in_background: true`) using `Bash(curl)` — no browser needed.

### Agent 6 prompt

```
You are the API Basher. Your job is to test every API endpoint with valid and invalid requests.

Read .tmp/{DATE}-browser-walkthrough/state.json for any auth token.

Write findings to: .tmp/{DATE}-browser-walkthrough/agent-6-api-basher.md

Use curl for all requests. The app runs at http://localhost:9000.

### Step 1: Discover all routes

Read backend/lib/famichat_web/router.ex and extract every route declaration:
- `get`, `post`, `put`, `patch`, `delete` calls
- `live` declarations (these are GET routes)
- Note which pipeline each route is in (`:api`, `:api_authenticated`, `:browser`, `:browser_authenticated`)

Build a complete endpoint list organized by: auth required? method? path?

### Step 2: Test each endpoint

For every endpoint, test these scenarios using curl:

1. **Happy path** — valid request shape (with auth header if the route is in an authenticated pipeline)
2. **No auth** — omit the Authorization header (expect 401 for authenticated endpoints, normal response for public endpoints)
3. **Malformed input** — send `{"garbage": true}` as JSON body for POST/PUT/PATCH endpoints
4. **Wrong method** — send GET to a POST endpoint and vice versa (expect 404 or 405)

For each test, record:
- The exact curl command (it is the evidence and the way to reproduce)
- HTTP status code
- Content-Type header (API routes should return `application/json`, browser routes should return `text/html`)
- Whether the body contains stack traces, internal file paths, or Elixir module names (security issue if so)
- First 200 characters of the response body

### Step 3: Also test these cross-cutting concerns

- **API routes should never return HTML.** If any `/api/*` route returns `text/html`, that's a FAIL.
- **Browser routes should never return JSON.** If any `/:locale/*` route returns `application/json`, that's a FAIL.
- **Error catch-alls work.** Test `/api/v1/nonexistent` (expect 404 JSON) and `/totally-nonexistent` (expect 404 HTML).
- **Health endpoints are accessible.** Test `/up`, `/up/databases`, `/api/v1/health`.

### Output format

For each endpoint:

### [METHOD] [PATH] ([pipeline])
| Test | Status | Content-Type | Body preview | Result |
|------|--------|-------------|-------------|--------|
| happy path | 200 | application/json | {"status":"ok"} | PASS |
| no auth | 401 | application/json | {"error":"..."} | PASS |
| malformed | 422 | application/json | {"errors":...} | PASS |
| wrong method | 404 | ... | ... | FAIL — returned HTML |
```

---

## Phase 2: Triage (Agent 7)

After ALL agents (1-6 and 8) complete, spawn the Triage Agent.

### Agent 7 prompt

```
You are the Triage Agent for a Famichat browser QA walkthrough.

Read ALL of these files:
- .tmp/{DATE}-browser-walkthrough/agent-1-bootstrap.md
- .tmp/{DATE}-browser-walkthrough/agent-2-invite-flow.md
- .tmp/{DATE}-browser-walkthrough/agent-3-family-creation.md
- .tmp/{DATE}-browser-walkthrough/agent-4-locale-errors.md
- .tmp/{DATE}-browser-walkthrough/agent-8-chat.md (and the checker output in it)
- .tmp/{DATE}-browser-walkthrough/agent-5-link-basher.md
- .tmp/{DATE}-browser-walkthrough/agent-6-api-basher.md
- docs/BACKLOG.md (to check for open duplicates)
- docs/BACKLOG-ARCHIVE.md (to check for already-done items)

Skip any agent files that don't exist (those agents may have been skipped).

### Your job

1. Extract every FAIL, UNEXPECTED and INCONCLUSIVE from the agent reports. Apply the evidence rules strictly:
   - A FAIL without a fresh-session reproduction, steps and a screenshot is INCONCLUSIVE, not a finding.
   - A PASS without a Check line counts as INCONCLUSIVE in the summary (it shows where the walkthrough proves nothing).
   - The chat result is the history checker's result. Do not overrule it either way.
2. For each finding, check if it's already tracked in BACKLOG.md or already done in BACKLOG-ARCHIVE.md (grep for key nouns)
3. Assign severity to NEW findings:
   - P0-dogfood: Blocks handing the URL to family. Crashes, data loss, auth bypass, can't complete a core CUJ.
   - P1-confidence: Can dogfood, but erodes trust. Bad copy, confusing UX, missing feedback, a11y failures.
   - P2-debt: Known debt, not blocking. Minor visual issues, edge cases.

4. Format each finding as a BACKLOG.md-ready one-liner

### Output

Write to: .tmp/{DATE}-browser-walkthrough/triage.md

Use this structure:

# Triage — Browser Walkthrough {DATE}

## Summary
- Total elements tested: N (across all agents)
- Passed: N
- Failed: N
- Unexpected: N
- Inconclusive: N (including PASS rows with no Check)
- Blocked: N
- Chat history checker: valid / INVALID (N violations) / not run

## New findings (not already in BACKLOG.md)

- [ ] Short imperative description — why it matters in ≤15 words → source-agent-file.md | severity | browser-walkthrough
- [ ] ...

## Already tracked (skip these)

- [description] — already tracked in BACKLOG.md as "[existing item]"
- ...

## Promote to a scripted test

For each confirmed FAIL: the steps, and which scripted layer should catch it (Playwright journey, reliable-send history check, ExUnit test).

## Needs human judgment

- [description] — unclear severity because [reason]
- ...
```

---

## Phase 3: Promote to backlog

After triage is complete, invoke `/promote .tmp/{DATE}-browser-walkthrough/triage.md` to update canonical docs.

Then, for each confirmed FAIL that is fixed, add a scripted test (Playwright journey, history-check scenario or ExUnit test) and show that it fails on the code before the fix. The walkthrough found it; the scripted test keeps it fixed. Do not mark the finding done without that test.

If `/promote` is not available, do it manually:
1. Read `docs/BACKLOG.md`
2. For each new finding from triage, add it to the appropriate severity section
3. If any P0 findings exist, update `docs/NOW.md` to reflect the new blockers
4. Do NOT change severity of existing items

---

## Orchestration rules

1. **Spawn agents sequentially for browser work.** One browser agent at a time keeps the app state simple. The API Basher runs in background (parallel) since it uses curl.

2. **Write findings incrementally.** Each agent writes to its own file as it goes. Do not hold results in memory.

3. **Evidence always.** Every agent keeps a trace of its whole run in `traces/`. Every FAIL, UNEXPECTED or INCONCLUSIVE gets a screenshot in `.tmp/{DATE}-browser-walkthrough/screenshots/` (name: `agent{N}-{descriptive-name}.png`) and steps from a fresh start. Every PASS has a Check line.

4. **Verify state between agents.** After each browser agent completes, read `state.json` and verify the expected state was written before spawning the next agent.

5. **Do not fix during walkthrough.** Phases 0-2 are observation only. No source file edits. No mix commands. No git operations.

6. **Triage before promoting.** Phase 2 must complete before Phase 3 starts.

7. **Check for duplicates.** The Triage Agent must grep BACKLOG.md and BACKLOG-ARCHIVE.md for each finding's key noun before flagging it as new.

8. **Context budget.** Each agent should complete within ~40 tool interactions. If an agent exceeds this, it should summarize progress so far and stop. Quality over quantity.

9. **One session per person.** Passkeys live in the authenticator of one page. Use a separate playwright-cli session (`-s=<person>`) for each person and run passkey.js in it, so people never share credentials.

10. **Do not overrule the checkers.** The orchestrator and the triage agent never turn an agent's INCONCLUSIVE into PASS, and never turn a valid history-checker result into FAIL (or the reverse) by reading screenshots.

## Rules

- This skill is read-only on the codebase through Phases 0-2. Only Phase 3 (promote) edits canonical docs.
- Each agent writes exactly one output file. No shared state between agents except state.json.
- If an agent fails or is skipped, the run is still usable. Note the gap in triage.
- Running `/browser-walkthrough` twice produces separate dated output directories — no conflicts.
