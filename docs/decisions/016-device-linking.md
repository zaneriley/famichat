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

| Moment | New app | Where you already chat |
| --- | --- | --- |
| Sign in | **Open FamiChat where you already chat.** Keep this request available when I switch apps. | Show a quiet **Review device** action in the chat. Leave my draft alone. |
| Review | Keep my place. Show comparison details only on the comparison path. | Identify the request. Ask **Did you start this?** Let me approve, reject or close. Never replace the request under my finger. |
| Return | On foreground, check the result automatically. Open the chat when it can receive messages. | Confirm the decision. If the other app still needs to finish, say so. |
| Interrupted | Preserve a valid attempt across a switch. Show **Waiting for connection** offline. Offer **Start again** if it expired or local state was lost. | Closing defers the decision. Rejecting ends this request. A later request needs its own review. |

If this browser already has its trusted keys, go straight to chat. A first
family invitation follows onboarding. With no trusted browser available,
explain the recovery limit and preserve existing data. Never silently reset
trust. Linking brings future messages only. Keep contact checks and pauses
for changed device lists. Device enrollment alone cannot admit a device to a chat.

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
For example, the phone shows *Key · Fish · Boot · Bell* and the laptop
shows *Key · Boot · Fish · Bell*. Choose **Something differs** and stop. If every
position matches, the trusted side can offer **They match — approve**.
The example illustrates the interaction. The protocol review must determine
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
approval would a sealed reply travel via a separate routing ID. Keep this
secret out of downloads, links and clipboard flows. An exposed secret
invalidates the assumption.

## Which visual language should we test?

**Start with four numbered, named objects in a square and six digits in
two groups of three.** Test the same pair in the other formats during
design critique. In a measured trial, use fresh pairs and counterbalance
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
- In the [Chromium experiment](../../verification/device-approval/browser/passkey.js),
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
