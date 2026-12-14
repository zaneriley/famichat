# Walkthrough bench: planted bugs

This bench measures the `browser-walkthrough` skill. It answers: what does the
agent walkthrough find, and what does it report that is not there?

Method (from the literature review, source p210 in
`/mnt/project-files/literature/2026-11-30-agent-browser-testing/`):

1. `bugs/*.patch` are eight planted bugs, one patch each. They are never applied to this repository. Apply them to a copy of the app.
2. `detect.js` is the answer key's own check: a script that looks for each bug. `verify.sh` runs it on a clean build (must show 0 bugs) and on the bugged build (must show 8).
3. Run the walkthrough once on the bugged build and once on the clean build, with fresh databases. The agents work from a copy of the repository without this folder, so they cannot see the bugs.
4. Score each run against the key. On the clean build, any report of a planted bug is a false report.

| Bug | What is wrong | Where a family member sees it |
|---|---|---|
| 01 | Chat messages are cut to 120 characters when stored | chat |
| 02 | Every message is drawn as the viewer's own | chat |
| 03 | A used invite link works again | invite |
| 04 | Any member can open the community admin page | admin |
| 05 | The Japanese sign-in button is in English | locale |
| 06 | Unknown pages under /en or /ja crash (500) instead of 404 | errors |
| 07 | Sign out does not end the session | sign out |
| 08 | Unknown API routes return HTML, not JSON | API |

## How to run

```bash
# answer key, patches only (no app needed)
verification/walkthrough/bench/verify.sh
# answer key with two fresh apps (clean and bugged)
CLEAN_URL=... CLEAN_PSQL=... BUG_URL=... BUG_PSQL=... verification/walkthrough/bench/verify.sh
```

Then run `/browser-walkthrough` against each build (app on port 9000, fresh database), and compare `triage.md` with the table above.

Gotcha: each app needs its own port. A second app started on a busy port fails silently and the check then talks to the old app.

## Result, 2026-11-30 (cloud container, main 9d09196)

Evidence: `/mnt/project-files/agent-walkthrough/` (both runs' agent reports, triage, chat histories, screenshots, detector output). Traces were kept in the container only (245 MB).

| | Bugged build (run r1) | Clean build (run r2) |
|---|---|---|
| Planted bugs reported | 8 of 8 | 0 of 8 (one INCONCLUSIVE note that a used invite once showed the join form; not confirmed) |
| As confirmed FAIL | 6 (01, 02, 03, 04, 05, 06) | none |
| As UNEXPECTED only | 07 (no EXPECTED line covered sign out; one is added now) | none |
| Downgraded to INCONCLUSIVE by triage | 08 (curl evidence had no command; rule fixed) | none |
| Chat history checker | INVALID, 17 violations (found 01 and 02) | valid, 0 violations |
| Distinct findings in triage | 41 | 31 |
| Agent time, sequential | about 52 minutes, about 980k tokens | about 50 minutes, about 850k tokens |

What else it found (not planted; the code is the same as main outside the patches):

- **Real security defects, confirmed by a script on unmodified main** (`/mnt/project-files/agent-walkthrough/setup-security-check.js`): after first-run setup, a visitor with no cookies can open `/en/setup` and make a working invite into the admin's family; and before the admin's passkey exists, any visitor to `/en/setup` gets the admin's passkey step. Both runs found both.
- A family setup link that has a name but no passkey yet can be taken over from another browser: the other browser registers its own passkey and is signed in as that family's admin (run r2; confirmed by `/mnt/project-files/agent-walkthrough/setup-link-takeover-check.js`).
- Several clean-build FAILs come from EXPECTED lines that disagree with the design: the inputs have `maxlength`, so a 210-character name is cut by the browser, not refused by the server. Decide what is wanted and fix the EXPECTED lines or the app.

Problems in the walkthrough itself, found by this bench and fixed in the skill:

- The chat agent was blocked in run r1 because an earlier agent's extra account moved the admin to another conversation. The chat agent now invites its own partner.
- Sign out had no EXPECTED line, so bug 07 was only UNEXPECTED. Agent 2 now has a sign-out step.
- curl results were thrown out for lack of a screenshot. Rule 8 now says the command and response are the evidence, and agent 6 records each command.
