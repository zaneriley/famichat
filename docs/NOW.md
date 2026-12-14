# FamiChat alpha status

Updated 14 December 2026. Use the
[Linear project](https://linear.app/famichat/project/famichat-messaging-6af8e1915eb3)
for the work queue and the [requirements register](requirements.yml) for
implementation coverage. The [product spec](SPEC.md) includes future goals.

**Keep the alpha within a trusted group.** The browser and server work
together in automated tests. Phase 3 remains open until people verify
delivery and device approval on independent machines. Do not promise
end-to-end encryption to users.

## What a family can try

- Set up a family, sign in with a passkey and invite a second person.
  A message sent before anyone joins waits on the device. The invitation
  must remain available after a reload.
- Exchange text, photos and files. Check that retrying after a lost reply
  leaves one copy in each browser. Open a stack of photos and inspect a
  file before sending it.
- Choose Meadow, Cutout, Homelab or Plain. The conversation can inherit a
  family or community style. A personal choice can override the shared one.
- Use the English or Japanese interface. Try a narrow window, a long name,
  a multiline draft and keyboard navigation.

The mixed media viewer, branded audio player and dictation are design
studies. Sending a file does not establish that the browser can play or
preview it. See the [integration tasks](https://linear.app/famichat/issue/FAM-113).

## Next checks

| Test | Evidence still needed |
| --- | --- |
| [Two independent devices](https://linear.app/famichat/issue/FAM-102) | Use real cameras. Check access before approval, exchange the two codes, send both ways and reload. Check the server for a synthetic message marker. |
| [Older devices](https://linear.app/famichat/issue/FAM-100) | Test one and several older devices. A missing approval chain must leave existing identity checks intact. |
| [Phone accessibility](https://linear.app/famichat/issue/FAM-117) | Check keyboard resizing, focus, reading order, announcements, enlarged text, contrast and reduced motion on hardware. |
| [Frame timing](https://linear.app/famichat/issue/FAM-118) | Measure send, receive, zoom, appearance changes and keyboard resize at 60 and 120 Hz. Record missed frames and forced layout. |

## Device approval

A new family member opens an invitation, chooses a name and sets up a
passkey. The invitation opens the shared conversation.
Use **Link another device** only to add a browser for yourself.

Sign-in establishes a session. When an active device is already enrolled,
it must approve the new browser before that browser can publish its first
KeyPackage. Keep the request and approval private.

**On one phone** you can switch between the Home Screen app and the
browser where you already chat. Use the phone clipboard directly.

1. In the new browser choose **Copy request**.
2. In the browser you already use, tap the chat name, choose **Link another
   device** and paste the request. Review it before approving.
3. Return to the new browser and choose **Paste approval**. Keep the
   original device online until the chat opens.

If clipboard access fails, use the browser’s copy or paste menu.

**On two screens** keep both browsers open.

1. In the new browser choose **Show QR code**.
2. Where you already chat, tap the chat name, **Link another device**,
   then **Scan QR code**. Point the camera at the new screen. Review the
   request and choose **Approve device**.
3. The original browser now displays the approval. In the new browser
   choose **Continue after approval**, then **Scan QR code**. Aim at the
   original screen.

**Choose a QR image** also accepts a photo or saved image. Keep the code
centered and close. If you have no browser that can approve the request,
keep any existing app data intact. The recovery flow is still open.

The existing device signs the
person's ID, both device IDs and both signing keys. Linking provides access
to future messages only.

The first contact uses trust on first use. Choose **Check identity** and
scan in person or compare all 16 groups over an independent call. Both
people confirm locally. Each additional contact needs a separate check.
Signing in or approving a device does not confirm someone's identity.

A reported mismatch or a change to a previously checked device list pauses
outgoing messages on that browser. Compare the current lists again before
resuming. This dialog cannot approve an unsigned key replacement.

An incomplete approval chain can also pause a chat. If no active device
remains, Phoenix permits a new first enrollment. Contacts with existing
pins still reject an unsigned replacement. Clearing site data loses local
comparisons. There is no automatic trust reset or history transfer.

The [Phoenix browser test](../verification/device-approval/browser/link.js)
uses virtual passkeys in Chromium. It checks a saved image, rotated JPEGs,
a simulated camera stream and clipboard transfer after reload. The trusted
browser opens linking first. In the QR run a second request arrives between
review and approval. Only the reviewed browser can send. The later browser
still needs approval after reload. Hardware checks remain open.

See the [proposed QR reader design](decisions/015-qr-scanning-on-devices.md) for the browser and native apps.

### Can the approval come back automatically?

**Design under review.** The app still uses both transfers. The existing
[approval model](../verification/device-approval/tla/DeviceApproval.tla)
starts with a trusted device. A fresh browser first needs to learn which
signer it can trust. Today it learns that from the other screen. A valid
signature shows that the signer controls the corresponding key. If the
relay supplies both, the browser still has to authenticate the key.

The [return model](../verification/device-approval/tla/ApprovalReturn.tla)
tests a candidate with one private scan. The new browser shows a fresh
secret alongside its request. The existing browser scans it, waits for
**Approve device**, then returns the signed approval inside an authenticated,
encrypted reply. The delivery service only needs a separate routing ID
and the sealed reply. The new browser verifies the reply for its still-open
attempt, then runs the existing signature and enrollment checks. A retry
needs a fresh secret even when the device keys stay the same.

Run `verification/device-approval/tla/check.sh` to check all approval models.
The return model assumes trusted clients and a private, authentic first
transfer. Exposing the secret breaks that assumption. Keep this request
out of downloads, shared links and ordinary clipboard flows. A camera-free
return needs its own reviewed way to authenticate the other browser.

The model treats cancellation and expiry as local closure before acceptance.
It cannot revoke an approval already issued. It checks whether a valid
reply can be accepted after resuming. Delivery, browser storage, real
timeouts and the cryptography remain outside the model.

### Can a shared passkey replace the first transfer?

**A shared passkey alone is insufficient.** Two browsers can each prove
they have the same passkey. If both request access, the service can hide
one. Even a genuine tap on **Approve** can sign the wrong request. The
[negative control](../verification/device-approval/tla/MC.tla) requires
TLC to find this failure. It assumes both browsers can use the same
passkey and the person approves the only request shown.

The [browser experiment](../verification/device-approval/browser/passkey.js)
uses three isolated origins with one virtual authenticator and the Rust
client. When the [passkey extension](https://www.w3.org/TR/webauthn-3/#prf-extension)
works, both requests pass the same shared-key check. Changing the target
under a valid proof fails. The test also checks an unavailable extension.

A test credential that records the first device's public fingerprint lets
the joining browser recognize that signer. This assumes an authentic,
unchanged credential and a trusted first registration. Existing credentials
carry only the person's ID. The experiment covers neither provider sync
nor rotation, revocation or approval from later devices. It cannot tell
the first browser which request the person intended.

### What changes if the trusted browser starts?

A fresh challenge identifies an attempt. Both browsers can answer it.
The [trusted start model](../verification/device-approval/tla/TrustedStart.tla)
sets the person's intended destination before the service presents either
reply. It requires independent evidence of the exact destination for this
attempt. The browser test supplies that evidence directly from the intended
browser's local state. **The app has no such channel yet.**

The model fixes the key at review and rejects approval after closure. It
allows delayed or missing replies. Completion requires the device to stay
online and the reply eventually to arrive. The current Rust signature
covers both device identities but carries no attempt identifier. Adding a
tag made with a shared passkey cannot make it specific to one holder.

In an iOS 26.5 simulator, Safari and an installed web app each received
their own local broadcast test messages. No message crossed between them.
Repeat on hardware in both directions. Check a fresh install and a return
visit, including a session with no local keys.

Keep the direct exchange. Before enabling automatic linking, demonstrate
how the trusted browser rejects a valid but unintended request when it is
the only one shown. Then repeat the test through the first delivered reply
after an interruption, with no camera, clipboard, push permission or reload.

## Scope of the alpha

[ADR 013](decisions/013-server-is-an-mls-delivery-service.md) puts removal
of server-held keys first, then the client core, the delivery service and
finally the browser integration. The current work tests that last phase.

Sign-out ends the session. It does not transfer history to a new device.
There is no recovery phrase, email sign-in or server search of message
contents. Losing the only copy of a device store can lose keys and
history. Test with disposable messages.

## What the system protects

Phoenix LiveView renders the app. JavaScript hooks load the
[Rust client core](../backend/infra/famichat_mls_core) as WebAssembly.
Each device has its own MLS state. The client checks the actual group
members and pending additions before saving or publishing group changes.

The server orders encrypted messages and membership changes in one
conversation log. It rejects new plaintext messages. It still sees
membership and delivery metadata, and the operator supplies the browser
code. Older rows and backups can contain readable messages. Local keys,
history and queued files have no application-level encryption at rest.

[ADR 013](decisions/013-server-is-an-mls-delivery-service.md) defines the
delivery model. [ADR 014](decisions/014-server-holds-as-little-as-possible.md)
defines the retention target. Expiry after delivery, the retention cap and
exclusion of the mailbox from backups remain open under RET-01, RET-02
and RET-05. Deleting a message and its associated files is a separate check.

## How to verify a build

- Run the [messaging checks](runbooks/canonical-messaging-flow.md).
  The [delivery harness](../verification/reliable-send/README.md) covers
  retries, restarts and interrupted delivery. Server timings do not measure
  the display frame rate.
- From the repository root run `node verification/ci/status.mjs` for the
  current pull request. An earlier passing commit cannot clear a newer one.
- Read [the decision history](DECISIONS.md) and the
  [historical backlog](BACKLOG.md) for context only. The former Svelte
  plan and server-held group keys were superseded by ADR 013.
