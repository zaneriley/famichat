# ADR 016 — Link a new browser with one approval

**Proposed for review · 14 December 2026**

**Recommendation.** Test two paths without granting access. First, look for
a way for Safari and the Home Screen app to recognize each other on one
iPhone. In parallel, test whether people can reliably compare a short
sequence on two screens. Keep the [current direct exchange](../NOW.md#device-approval)
until a path passes independent review, verification and hardware tests.

The goal is one deliberate approval where you already chat. The new app
opens the intended conversation and delivers your first reply. No camera,
code transfer, other messenger, notification permission or refresh.

## What happens on my phone?

**Proposed number comparison.** The new app is the place you want to
use. The trusted app is where you already chat. Either could be Safari,
an installed app or a desktop browser. Two windows with the same working
local identity are one device for this decision.

**Today** the [direct exchange](../NOW.md#device-approval) transfers a
request and a signed approval by QR or paste. The [browser](../../backend/assets/js/core_client.js)
asks for approval when enrollment returns `approval_required`. After it
accepts the approval, the [linking dialog](../../backend/assets/js/device_link.js)
closes and the page waits for admission to the conversation. The study
simulates switching apps. It cannot approve a browser.

### Private comparison experiment

Development and test builds can opt into `FAMICHAT_NUMBER_LINK=1`.
This path can **actually enroll a browser**. Use test users only.
Production keeps the direct exchange. The experiment differs from the
one-tap study below. Number comparison requires a decision on both screens, in either order.

- The [relay](../../backend/lib/famichat/chat/device_link.ex) holds one
  attempt per user in memory for up to three minutes. A failed attempt
  can block the next until expiry. A restart discards pending requests.
- The [browser](../../backend/assets/js/link_comparison.js) commits to the
  joining identity and fresh P-256 key, then fixes the answer before
  revealing its key. Both browsers derive the display, a joining key proof
  and a reply encryption key from ECDH and the ordered transcript. Compare
  all six digits directly. The number never goes into the relay.
- The trusted tap calls the existing Rust signer. The new browser requires
  its own confirmation, checks the encrypted reply against the compared
  signer, then passes it through the usual signature and enrollment checks.
  This second tap protects an honest browser. A modified client could skip
  its own UI. The signed approval itself retains its existing lifetime.
- [Browser checks](../../verification/device-approval/browser/link.js)
  run with `--numbers` against an empty test database. They exercise
  refusal, cancellation, competing attempts, admission and first delivery.
  Independent review of this protocol, human comparison accuracy and
  physical phone testing remain open. The models below do not prove these.

### One live scan in the same private experiment

After sign-in the joining browser can switch an unclaimed attempt to a
live scan. The relay records the method and rejects number answers for
that attempt. The browser displays a version, routing ID, commitment and
fresh 32-byte secret. The secret stays off the relay. Both browsers feed
the 32-byte ECDH result followed by the secret into HKDF, with the scan
version in the transcript. The trusted browser checks the commitment
and key proof before it enables **Approve device**. A scan alone cannot
sign. The joining browser checks the sealed reply and uses the existing
Rust approval path. No second scan or number confirmation is required.

This assumes an authentic, private view of the intended display. A camera
can also scan a forwarded image. It cannot prove proximity. See the
[threat guidance](https://datatracker.ietf.org/doc/html/rfc10027#section-6.1).
The [return model](../../verification/device-approval/tla/ApprovalReturn.tla)
checks delivery and cancellation under that assumption and finds a
counterexample if the secret leaks. It abstracts the cryptography and
the user’s choice. Run the browser check with `--numbers --scan` and
an empty test database. Independent protocol and hardware review remain open.

### Linking state machine in the app

The device that needs access starts the request. The device where chat
works reviews it. Tap your initial, then **Sign in on another device**.
**New sign-in ·
Review device** is a shortcut that appears only for an unclaimed experiment
request. Both controls open the same review. Opening it grants no access.

| State and event | New browser | Original browser |
| --- | --- | --- |
| Already enrolled with working local keys | Open chat. No request or QR code. | Chat stays available. |
| Session copied without keys | **Link with passkey** starts a separate sign-in. | Stay signed in. |
| Original opens the profile first | Sign in with the same person's passkey. | Choose **Sign in on another device**. An incoming number request updates this screen in place. |
| Passkey on a nearby phone | **Use a nearby phone** requests the browser’s phone option. | Use the system camera if prompted. Return to FamiChat after sign-in. |
| Already signed in with a linking code | Show the request or copy it. | Choose **I have a FamiChat linking code**. |
| Approval required | **Link this device** offers **Show QR code** and **Copy request**. In the experiment it also starts a number request. | For numbers, answer **Did you just sign in?** with **Compare numbers** or **Not me**. |
| Compare numbers | Check all six digits. Tap **All six digits match** only if they agree. | Check the same six digits. Tap **Match and approve** only if they agree. Either screen can go first. |
| Show QR code on a pending experiment request | Keep the live code private. After the scan, wait for approval. | **Scan QR code** opens the camera. Check the request, then **Approve device** or **Stop linking**. |
| Switch away from live scan | **Compare numbers instead** starts over. **Use a saved image instead** replaces the code with a direct request. | Stop the camera when the request ends. |
| Direct QR exchange | Display the request. After approval choose **Continue after approval** and scan the original screen. | **Scan QR code** or **Choose a QR image**, review, then **Approve device**. Display the approval QR code. |
| Copy request | Switch back after approval. **Paste approval** completes the exchange. | **Paste request**, review, then **Approve and copy**. |
| Valid approval received | Wait for admission, then open chat. Only future messages arrive. | Stay online for admission. |

The [WebAuthn hybrid hint](https://www.w3.org/TR/webauthn-3/#enum-hints)
is advisory. The browser controls discovery, proximity checks and any
sign-in QR. The app never receives that QR. It submits a normal passkey
assertion. Only after sign-in can a separate FamiChat request appear.
The [test phone](../../verification/device-approval/browser/passkey.js)
simulates transport between test profiles and omits physical proximity.

Switching to direct QR or paste cancels the experiment request. Back on the new
browser starts a fresh comparison. A second tab sharing the same local
keys points to the first tab. It cannot act as the other device.

Choose **Stop linking** on a mismatch. Cancellation or expiry clears the
comparison. A later request needs a new review. A competing request waits
for the current attempt to close or expire. A rate limit delays retry.
Both cases still allow QR or paste. Without a working original browser,
**Can’t use your other device?** explains the limit. Keep existing data.

[Navigation](../../backend/assets/js/device_link.js) and
[number comparison](../../backend/assets/js/number_link.js) implement these
transitions. The [browser test](../../verification/device-approval/browser/link.js)
runs the three paths with separate browser profiles.

## Earlier one-approval study

### Walk through the proposed screens

Run these commands from the repository root. Open the resulting HTML file
and use **Study options** to try another scenario. Closing the page clears
the study. It uses synthetic values and has no access to chat.

```sh
mkdir -p .tmp
node verification/device-approval/study/preview.mjs > .tmp/device-linking.html
node --test verification/device-approval/study/flow.test.mjs
NODE_PATH="$PWD/backend/assets/node_modules" node --test verification/device-approval/study/browser.test.cjs
```

The browser checks use the Playwright installation and browsers used by
the existing device checks. The [finite state model](../../verification/device-approval/study/flow.mjs)
drives all three themes. The study simulates both apps in one page, with
one number visible at a time. It knows the expected answer. When a
person approves a mismatch, the study reports the mistake and
stops. Real clients cannot rely on this feedback.

The [transition tests](../../verification/device-approval/study/flow.test.mjs)
walk every reachable screen in each scenario and test stale events.
The [browser checks](../../verification/device-approval/study/browser.test.cjs)
cover number visibility, interruption, consent targets and storage.
The two-minute timeout and delays are study settings. These checks
cannot establish cryptographic trust, reliable human comparison,
independent app scheduling or actual message delivery.

### Does this person need linking?

| Situation | New app | Trusted app |
| --- | --- | --- |
| Already trusted here | Resume the intended chat after local checks. | No request. |
| First family invitation | Continue onboarding. | No device approval from the inviter. |
| Same person, new local identity | Start one request after sign-in. Offer cancel or another method. | Keep chat available while a request waits. |
| Trusted app opened first | When opened, start or resume the request. | Explain where to start. With no request, show no number or approval action. |
| Trusted browser exists but is inaccessible | Help find the previous browser. Preserve its data. | No substitute approval by a family member. |
| No active devices remain | Handle first enrollment or recovery separately. Existing contact checks still apply. | No trusted device to ask. |

### One request across two apps

Read each row as a possible pair of local views. The apps may reach the
next row at different times. Show only what each app has verified locally.

| Moment | New app | Trusted app |
| --- | --- | --- |
| 1. Request starts | Keep the intended chat and pending request. Tell me where to open FamiChat. | Show **Review device** when a request arrives. Preserve my draft and scroll position. |
| 2. Review starts | Keep this request open while I switch. Show no placeholder digits. | Ask whether I started it. Allow **Not me** before comparison. Keep the exact request fixed. |
| 3. Numbers are ready | Show this app’s number. No entry field or approval button. | Show this app’s number. Compare every digit. Explain that approval allows future messages only. |
| 4. Optional recheck | Return to the same number while the request remains valid. | **I’m not sure** leaves the decision open. Restore the same review when I return. |
| 5. I confirm a match | Keep waiting until the signed reply arrives. | **Match and approve** acts once. Disable repeat taps. Show **Approved** only after signing succeeds. |
| 6. Approval arrives | Verify the signer, target and attempt. Save the accepted result. Reconcile any uncertain enrollment. | Return to chat. Do not claim the new app has joined. |
| 7. Joining the chat | Show **Joining chat** only if there is a visible wait. Keep sending unavailable until the intended conversation is ready. | Stay available if the new app needs help joining. No second approval. |
| 8. Chat opens | Open the intended conversation automatically. Respect any separate contact check before sending. | Dismiss the pending request. Report completion only with evidence of it. |

**The one-phone constraint.** One app can be suspended while the other
is open. If the new app already has its number, the shortest comparison
is new → trusted → new. If review must happen before the number exists,
the path may be new → trusted → new → trusted → new. Never ask someone
to approve a number they have not seen on the other side. Count these
switches on hardware. Check whether both apps can make progress without
being awake together, including after approval. If progress needs the
other app, name it. A spinner or a silent wait leaves the person stranded.

On two screens, show one number per screen. Keep the same grouping,
position and reading order across themes. During an app switch, recheck
validity before enabling a decision. Never rotate the digits on resume.
The study’s **Show trusted app** control simulates a switch. It does not
establish that one installed app can open another.

### Decisions, interruptions and competing requests

| Case | New app | Trusted app |
| --- | --- | --- |
| No request appears | Confirm the request is still live. If needed, offer another method or a fresh start. Silence alone cannot tell me who declined. | Check for pending requests when chat opens or reconnects. Never require push permission. |
| No camera or clipboard | The proposed number path needs neither. For the current flow, offer manual transfer if practical or let me stop. | Keep the same review safeguards regardless of how the request arrived. |
| Close or background | Preserve the pending attempt if possible. | Closing the review defers it. Return focus to chat. |
| Digits differ or the request is unexpected | Stop when rejection is known. No access. A retry starts fresh. | **Different** or **Not me** ends this review without signing. Do not direct someone to approve by another method. |
| Cancel or expire before signing | Retire this attempt. Remove the number. Offer a fresh start. | Disable a stale review as soon as closure is known. Reject a late tap. |
| Offline or signed out | Reconnect or sign in again. Resume only the same valid person, keys and attempt. | Keep the draft. Recheck authorization and freshness before signing. |
| Lost keys, wrong person, unsupported version or changed trust | Stop. Never reuse old digits or silently reset trust. | Withhold approval. Explain the next available action without exposing another person’s details. |
| Two new requests or a second tab | Each distinct attempt can accept only its own reply. | Never replace the reviewed request with the newest one. If intent is unclear, stop and start fresh. |
| Multiple trusted apps respond | Accept at most one valid result for this attempt. Reconcile conflicting results before continuing. | Retire other reviews once resolved. Test simultaneous decisions, including approval racing rejection. |
| Connection lost during approval | Check whether approval or enrollment already succeeded before retrying. | If the outcome is unknown, check it. Never present cancellation as revoking an issued signature. |
| Approval arrives late, twice or after restart | Ignore duplicates and reject replies for a closed or replaced attempt. Preserve an existing enrollment. | No duplicate confirmation. Removing an enrolled device is a separate action. |
| Approval accepted but chat is unavailable | Retry a temporary failure. If access to this chat ended, return to available chats. Keep a contact recheck separate. | Help finish admission if possible. Do not ask for approval again. |
| First reply fails | Keep the draft or pending message. Retry delivery without restarting linking. | Keep normal chat available. Do not reopen device review. |

**End-to-end check.** Send a reply from the new app. Confirm it arrives
once for the recipient, including after reconnect and reload. A failure
here belongs to message delivery unless there is evidence of lost trust.

**Open decision.** One explicit approval is conditional on independently
authenticating the trusted app to the new app. If mutual confirmation is
required, insert a confirmation on the new app before acceptance and
count it. Until that review passes, retain the direct exchange.

## How do we know which browser it is?

**Automatic pairing.** Enable this per supported platform only when both
apps can authenticate the exact peer for this attempt independently of the
delivery service. A platform handoff must establish that relationship even
if the service hides the correct reply and presents a different valid one.
No tested path meets that standard yet. Start on hardware with a
disposable installation. Identify what the OS attests about each endpoint
and whether a second browser can claim the same handoff. If it only
opens an app or shares sign-in state, stop that path.

**Compare and approve.** Each app derives an ordered sequence locally.
A single changed digit or a swap means **Different**. Only a full
match permits **Match and approve** on the trusted side.
The protocol review must determine
the sequence length, retry budget and probability of a false match.

This adds a human check. Test a reviewed short authentication string
exchange with commitments before revealing the sequence. Evaluate the
[Matrix procedure](https://spec.matrix.org/latest/client-server-api/#short-authentication-string-sas-verification)
and its [two-sided confirmation test](https://github.com/matrix-org/matrix-rust-sdk/blob/2eebe29c5765827b1d02c15ec23d16c3aba10d4a/crates/matrix-sdk-crypto/src/verification/sas/mod.rs#L933-L1004).
A match on the trusted side alone leaves a question for the joining
browser. How does it authenticate the approver? Require a separate trusted
basis or mutual confirmation. Count a second confirmation as a second action.
Without either, keep direct exchange.

Use fixed positions, distinct shapes and localized names across all three
themes. Keep the same numbered order in both languages and reading
directions. Support keyboard, screen reader, large type, reduced motion
and 320 px width. No color-only differences, rotating symbols or ticking
countdown. On one phone, switching forces a memory test. Measure it
separately. Offer **Use another method** before comparison. A mismatch
ends the attempt. Never reuse it with weaker checks.

**Direct exchange.** Keep QR and paste available today. A separate
[one-scan candidate](../../verification/device-approval/tla/ApprovalReturn.tla)
assumes a private, authentic scan of a fresh request secret. Only after
approval does a sealed reply travel via a separate routing ID. Keep this
secret out of downloads, links and clipboard flows. An exposed secret
invalidates the assumption.

## Which visual language should we test?

**Start with six digits in two groups of three.** The initial reviewer
found numbers easiest. Compare them with four named objects in a square.
Test the same pair in the other formats during design critique. In a measured trial, use fresh pairs and counterbalance
the formats so an earlier answer cannot give away a later one.

| Study format | What varies | What to watch for |
| --- | --- | --- |
| Four objects | Four positions, 32 silhouettes | Does someone recognize the set and miss a swap? |
| Six objects | Six positions, ten silhouettes | Does a smaller vocabulary offset a longer sequence? |
| Words | Same four names without the drawings | Can people read the names aloud across languages? |
| Digits | Six digits including leading zeros | Does anyone check only the first or last group? |
| Illustrated print | Hang the same four objects in a landscape | Does the familiar scene hide a changed object? |
| Generated quilt | Draw one patch per object from its five bits | Can people find a single changed detail or describe it aloud? |

Four independent draws from 32 with repeats allow 1,048,576 sequences.
Six from ten and six digits each allow 1,000,000. About 18% of uniform
four-object draws contain a repeat. Never redraw one to improve the
composition. These counts describe display capacity. A person checking only
two of the four objects distinguishes at most 1,024 ordered pairs.

[Matrix's Rust implementation](https://github.com/matrix-org/matrix-rust-sdk/blob/2eebe29c5765827b1d02c15ec23d16c3aba10d4a/crates/matrix-sdk-crypto/src/verification/sas/helpers.rs#L366-L408)
uses seven symbols from 64. Keep the full length of whichever protocol
passes review. If people cannot compare that many reliably, revisit the
method. Never shorten a protocol to fit a mockup.

### What may a theme change?

Meadow can use woven cloth around the comparison, Cutout a torn edge
and Homelab a chrome rim. Inside, reserve one quiet surface for the
evidence. A new theme inherits it automatically. Keep header motifs,
conversation art, generated decoration and animation out of this area.
The evidence remains visible even when a short viewport hides the linking
illustration. Honor contrast preferences.

Use one versioned table of object IDs, authored silhouettes and localized
names across clients. Index by position so duplicates survive. Preserve
numbered order through right-to-left layout, zoom, theme changes and
resume. Allow a vertical list and a shared reading language. Announce
each position and name once. Read zeros individually. A version mismatch
or missing evidence blocks approval. Never substitute a local emoji or
show a second, shorter code.

### What would rule an option out?

People missed fine details in a [study of visual fingerprints](https://joshktan.com/papers/chi17.pdf).
[Longer numeric comparisons](https://arxiv.org/abs/2306.04574) and
[switching between apps](https://arxiv.org/abs/1707.05285) also warrant
separate tests. These studies cannot predict FamiChat's error rate.

Treat the two art formats as stress tests. Reserve celebratory art for
after verified completion. Before testing, check for ambiguous pairs such
as boot and sock in each language. Exercise every position, adjacent and
cross-row swaps, and repeated items. Give equal weight to stopping and
confirming. Allow uncertainty without a guess. Never preselect approval.
If the new app cannot authenticate the approving device, even a perfectly
read sequence cannot finish linking.

## What the experiments establish

- The [current model](../../verification/device-approval/tla/DeviceApproval.tla)
  starts with a trusted device. A fresh browser has no trusted signer.
  The [negative control](../../verification/device-approval/tla/MC.tla)
  shows why approving the only visible request can select the wrong browser.
- In the [Chromium experiment](../../verification/device-approval/browser/passkey_study.js),
  two requests passed the same [passkey PRF](https://www.w3.org/TR/webauthn-3/#prf-extension)
  check across isolated test contexts. Changing a proven target failed.
  A test-only fingerprint identified the original signer given authentic,
  unchanged registration. Today's passkeys carry the person's ID. Provider
  sync, rotation, revocation and later signers remain open.
- [Starting on the trusted side](../../verification/device-approval/tla/TrustedStart.tla)
  fixes the reviewed key and rejects approval after closure. Both browsers
  can answer the same challenge. The test supplies the intended target
  from local state. The product lacks that channel. Completion assumes
  sustained connectivity and eventual delivery.
- In the iOS 26.5 simulator, Safari and the installed app each received
  local broadcast messages. None crossed between apps. Repeat on hardware
  in both directions with fresh and returning installations.

## What must pass before release?

1. **Trust review and usability study in parallel.** The MLS owner reviews
   both directions of trust, client integrity assumptions and protocol choice.
   Separately, run an uncoached study with 12 people and synthetic requests.
   Counterbalance one phone and two screens. Mix matches, one changed
   symbol, reordered symbols and a lone unintended request. Record correct
   approvals and rejections, uncertainty, switches, time and help. Stop that
   design on any mistaken approval. Count abandoned or uncertain trials
   separately. Require at least 11 of 12 people to complete a valid match
   unaided on each layout before a larger study. These proposed pilot
   thresholds cannot establish safety. Never log symbols, keys or messages.
2. **Model the chosen mechanism.** Extend the [TLA+ checks](../../verification/device-approval/tla/check.sh)
   with concurrent attempts, wrong person, substitution in either direction,
   mistaken comparison, denial, expiry, replay and resume. Require the
   intended pair only, at most once per attempt. Remove each safeguard in
   turn and require a counterexample. Document any reliance on human
   accuracy. If human error admits the wrong device, return to review.
   Test delayed delivery separately from permanent loss.
3. **Verify the implementation.** The [Rust signature](../../backend/infra/famichat_mls_core/src/host/approval.rs)
   covers the person, both device IDs and both signing keys. It lacks
   attempt freshness. Bind these fields, roles, version, fresh attempt and
   expiry in a reviewed exchange. Rust verifies before saving trust.
   Phoenix relays short-lived opaque data. LiveView and browser code own
   presentation, focus and resume. Closing locally cannot revoke an issued
   signature. Reconcile a lost response before retrying. Repeat delivery
   must have one effect. A new attempt requires fresh evidence.
4. **Test through a delivered reply.** Extend the [Phoenix browser run](../../verification/device-approval/browser/link.js).
   Interrupt each side before and after approval. Try two requests, stale
   replies, lost state and no trusted device. Require zero unintended
   enrollments and no history exposure. Check contact re-verification.
   Repeat both directions on a physical iPhone and from phone to Linux.
   Measure sign-in to one delivered reply, including switches and help.
   A comparison, extra confirmation or scan gets its own result.

Only enable the exact path and platform that pass all four checks.
Otherwise retain direct exchange and record the failed assumption.
