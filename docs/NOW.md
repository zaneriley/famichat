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

Sign-in establishes a session. When an active device is already enrolled,
it must approve the new browser before that browser can publish its first
KeyPackage. Keep the request and approval private.

1. In the new browser choose **Copy request**.
2. In the browser you already use, tap the chat name, choose **Link another
   device** and paste the request. Review it before approving.
3. Return to the new browser and choose **Paste approval**. Keep the
   original device online until the chat opens.

Copy and paste require a way to transfer text between the two browsers.
If automatic clipboard access fails, use the browser's copy or paste
menu. Alternatively, use **Show QR code**. Each browser can scan the
other screen or open a QR image transferred directly between your devices.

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

The [three-browser test](../verification/device-approval/browser/link.js)
uses virtual passkeys in Chromium. It runs once with saved QR images and
again with clipboard transfer, cancellation and a reload. The independent
hardware check remains open.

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
