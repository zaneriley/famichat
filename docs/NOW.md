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

The microphone appears only when the browser reports an audio input and
installed on-device recognition for the interface language. Dictation
edits a draft. The person still presses Send. Other browsers keep the
ordinary text field and any dictation their keyboard provides.

The mixed media viewer and branded audio player are design studies.
Sending a file does not establish that the browser can play or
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

**QR sign-in in the private experiment.** Use a test profile. Keep the
browser where you already chat open. Tap your initial and **Sign in on
another device**. Open the sign-in page on the new screen. On either
screen, tap the QR icon. Choose **Scan QR code** on the other screen.
Only scan a screen you control.

Check that the six digits match. Choose **Approve** where you already
chat or **Deny** to stop. Confirm your name on the new screen with
**Sign in**. This adds a fresh device for future messages. For an
existing browser with saved history, use its passkey instead.

The [QR sign-in test](../verification/device-approval/browser/qr_sign_in.js)
covers both directions with camera frames from a canvas. The request
expires after two minutes. Signing out the approver before the new
device finishes stops the sign-in. This experiment needs independent
review and a physical phone check before release.

**Passkey sign-in.** Sign in with your passkey in the new browser. **Link this device** appears
there only if approval is needed. If both already show chat, neither needs
a QR code. Two tabs sharing one browser profile count as one device.

If your passkey is on a phone, choose **Use a nearby phone** on the
new browser’s sign-in screen. Select the phone in the system prompt.
Scan a system QR with the phone’s camera. The browser chooses whether
to offer this method. Keep Bluetooth on and the two devices close.
An open chat on a phone does not guarantee that it holds your passkey.

For chat approval on the original device, tap your initial, then
**Sign in on another device**. You can open this screen first. In the
number experiment it follows the incoming request. A temporary
**New sign-in · Review device** shortcut also appears in the chat.
Sign out is in the same profile menu.

In the [private experiment](decisions/016-device-linking.md#linking-state-machine-in-the-app),
choose **Compare numbers** on the original browser. Compare all six digits
yourself. Confirm on both screens if they match. Otherwise stop linking.

**One live scan in the private experiment.** Use a test profile. After
passkey sign-in, choose **Show QR code** on the new browser. Where you
already chat, tap **New sign-in · Review device**, then **Scan QR code**.
Scan your own screen in FamiChat. Never scan a code someone sent you.
Check the request and tap **Approve device**. Keep both screens open.
The new browser receives the approval automatically. Only new messages arrive.

If the camera is unavailable, choose **Compare numbers instead** on the
new browser. This starts a fresh request. To use the two-way exchange
below, choose **Use a saved image instead**. It replaces the live code.

Sign-in establishes a session. When an active device is already enrolled,
it must approve the new browser before that browser can publish its first
KeyPackage. Keep the request and approval private.

If the Home Screen app inherited a session but has no local keys, choose
**Link with passkey** in the app. This creates a separate device after
passkey verification. Keep the original browser signed in for approval.

### What can appear during sign-in

| Condition | Screen | Check |
| --- | --- | --- |
| Missing or invalid session | Sign in | Home redirects before rendering any chat. |
| App script or device check pending | Neutral device check | Hold the script and the enrollment response separately. No chat header, messages or composer can appear. |
| Personal style differs from the shared style | Personal style | Sample the first three frames with a visible header after reload. |
| Session copied without keys | Link with passkey | A retry keeps both the original session and its history intact. |
| Approval required | Link this device | Dismissing the dialog returns to the link action. |
| Approval accepted, waiting for group access | Keep the other device online | The composer stays hidden until the group admits the new device. |
| Startup failed | Retry | A failed check cannot open the chat. |

### Transfer a request and approval

These are FamiChat linking codes for a browser that has already signed in.
On the original device, tap your initial, **Sign in on another device**,
then **Other methods**. Keep both codes private.

**On one phone** you can switch between the Home Screen app and the
browser where you already chat. Use the phone clipboard directly.

1. In the new browser choose **Copy request**.
2. In the browser you already use, tap **Paste request**.
   Review the request and choose **Approve and copy**.
3. Return to the new browser and choose **Paste approval**. Keep the
   original device online until the chat opens.

If clipboard access fails, use the browser’s copy or paste menu.

**On two screens** keep both browsers open.

1. In the new browser choose **Show QR code**. If you see **Use a saved image instead**, choose it to switch to the two-way exchange.
2. Where you already chat, tap **Scan QR code**. Point the camera
   at the new screen. Review the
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
uses virtual passkeys in Chromium. In the number run the original test
authenticator signs the challenge. The new browser has no passkey before
sign-in or after a reply and reload. The harness simulates the OS
transport. The one-scan run feeds the new browser’s code to the original
browser through a simulated camera. It checks that the camera stops,
chat stays locked before approval and a reply arrives after reload.
Hardware QR scanning, proximity and browser support still need
independent checks. The other runs check a saved image, rotated JPEGs,
a simulated camera stream and clipboard transfer after reload. The trusted
browser opens linking first. In the QR run a second request arrives between
review and approval. Only the reviewed browser can send. The later browser
still needs approval after reload. Hardware checks remain open.

See the [proposed QR reader design](decisions/015-qr-scanning-on-devices.md) for the browser and native apps.

### Can I approve once and return to chat?

Direct exchange still needs both transfers. The number experiment needs
a decision on each device. A shared passkey and a fresh challenge
cannot identify which browser you meant to approve. A simulator test found
no broadcast channel between Safari and the Home Screen app.

[The device linking proposal](decisions/016-device-linking.md) covers
automatic pairing, a comparison on both screens and a private scan.
It includes the experiments, their limits and the checks before release.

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
