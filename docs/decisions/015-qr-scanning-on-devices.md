# ADR 015 — Read QR codes on the device

**Proposed technical design · 14 December 2026**

The browser ships jsQR. Rust has run only in an isolated trial.

A person can point a camera at another screen or choose a photo. **The reader
returns text. The screen the person opened determines what that text can mean.**

Share one Rust reader across the web app, Linux and iOS. Compile it to
WebAssembly for the browser and link it directly in native apps. Each platform
owns camera access, focus, orientation and preview. We can try this in the
[existing linking flow](../NOW.md#device-approval) without choosing a desktop
framework or requiring an Apple camera API.

## Which decision is the person making?

| Screen | Expected text | What can happen next |
| --- | --- | --- |
| Link another device, on the existing device | A request from another device for the same person | Show the request for review. Only **Approve device** can start signing. |
| Continue after approval, on the new device | An approval signed for this pending device | Verify the signature against the local identity, save the approving key, then request enrollment. |
| Check identity | A comparison code for the selected contact and both people's device sets | A match enables confirmation. Recheck the device sets before saving. A valid comparison that differs pauses sending. |

For example, scan a contact code while linking a device. Stay on the linking
screen and ask for the request. Nothing gets signed and the contact's status
stays unchanged. In **Check identity**, a different person's code is unreadable.
It cannot trigger a pause for the selected contact.

Treat every result as untrusted input. Never pick a screen by inspecting the
text. Pasted requests and approvals enter the same checks after skipping the
reader. Keep the direct handoff between devices. An invitation, recovery and
automatic delivery of an approval are separate decisions. This proposal changes
no message formats, server endpoints or [MLS rules](013-server-is-an-mls-delivery-service.md).

## Where to make a change

Group code by the behavior it owns. Start at the screen for a change to a
person's choices, at `qr/index.js` for a scan, and at `lib.rs` for a missed
code in an otherwise usable frame.

```text
backend/
  assets/js/
    device_link.js       request, review and return screens
    contact_check.js     comparison and confirmation screen
    device_trust.js      signatures, pins and contact comparisons
    qr/
      index.js           draw, readPhoto, scanCamera and worker lifetime
      camera.js          permission, preview and frame capture
      worker.js          image sizing, retry and WebAssembly calls
  infra/qr/
    Cargo.toml           famichat_qr in the existing Rust workspace
    src/lib.rs           pixels to text, with unit tests
```

Today [contact checking](../../backend/assets/js/contact_check.js) imports
drawing from [device linking](../../backend/assets/js/device_link.js). Both
screens and [camera capture](../../backend/assets/js/qr_camera.js) each start
the [same worker](../../backend/assets/js/qr_worker.js).

Move `draw` and its existing encoder into `qr/index.js`. Move the two loose
`qr_*.js` files into `qr/` as shown. Remove both screens' worker setup and
keep one constructor in `index.js`. That leaves **one fewer entry in
`assets/js/`**. Both screens import only `./qr` for QR operations. Only device
linking currently needs live capture. Leave [trust decisions](../../backend/assets/js/device_trust.js)
where they are.

Enforce the direction in the existing asset tests. Fail if a screen imports
QR internals, if a second worker constructor appears, or if QR imports a
screen or trust code.

Keep the crate independent of Phoenix, MLS, storage and the UI. Keep the
decoder dependency private. Add native camera code in the app that first
needs it. No platform directories or forwarding modules are needed today.

## What crosses each boundary?

**Screen to browser reader.** `draw(canvas, text)` needs no decoder.
`readPhoto(file, signal)` and `scanCamera(video, signal)` each return one
promise. Resolve with text on success or `null` for a photo with no readable
code. Reject cancellation with `AbortError`. Distinguish permission denial from
image or reader failure so the screen can offer another input method.
Keep copy and paste available for linking and spoken comparison for contacts.

**One scan at a time.** Start capture only on a person's action. Send the
visible square to the worker. Wait for a result before scheduling another
frame, initially 150 ms after a miss. For photos, try the full image at up to
1,280 pixels on the long edge. On a miss in a larger image, retry the central
square, at most 1,400 source pixels scaled to at most 1,024.

On success, failure, Back, page hide or screen teardown, stop the tracks,
clear timers, close bitmaps and terminate the worker. A late permission grant
must release its stream. A late result must never reach a new screen. Keep
frames and decoded text out of logs, persistent caches and uploads.

**Worker or native app to Rust.** Supply upright, tightly packed RGBA8 rows.

```rust
fn decode_rgba(pixels: &[u8], width: u32, height: u32)
    -> Result<Option<String>, FrameError>
```

Check each dimension is in `1..=1280` and the length equals
`width × height × 4` with checked arithmetic before conversion to luminance.
Return the text unchanged. Reserve `Ok(None)` for a miss. Invalid frames and
decoder failures must stop the retry loop. The trial collapsed these outcomes
into an empty string. Production needs the distinction.

## Why trial Rust?

We drew 48 synthetic approvals with the app's encoder. All readers used the
same resizing and retry rules. Times are warm median worker round trips on
desktop WebKit 26, excluding camera startup, download and signature checks.

| Reader | Exact reads, 117 px code in 640 px frame | Clear 960 px frame | Gzip bytes, trial assets |
| --- | ---: | ---: | ---: |
| jsQR 1.4.0 | 16/48 | 15 ms | 47,525 |
| ZXing-C++ via zxing-wasm 3.1.9 | 48/48 | 4 ms | 430,786 |
| [rxing](https://github.com/rxing-core/rxing) 0.9.4 | 48/48 | 4 ms | 272,796 |

Rust matched C++ here and fits our existing build. Native ARM64 Linux replay
read 240/240 generated images and rejected 48/48 blanks. An isolated Phoenix
run completed signed linking with simulated video, a JPEG and delivery after
reload. Real camera reliability remains open.

## How to ship and verify it

1. **Consolidate with jsQR first.** Keep `/js/qr_worker.js` and its
   reply format compatible with open tabs. Map text, empty string and
   `null` to success, miss and failure inside `qr/index.js`.
   In `assets/tests/js/qr.test.js`, cancel during permission and during
   decoding. Assert no stale result, live track or queued frame remains.
2. **Replace only the reader.** Build QR-only Rust with the existing
   [locked build process](../../backend/scripts/build-core-wasm.sh). Share
   those steps with the core build and compare both outputs in CI. Keep
   generated bindings and bytes in `assets/wasm/qr/`. Point the existing
   [worker entry](../../backend/assets/esbuild.config.mjs) at `qr/worker.js`.
   Bundling the bytes there costs 332,284 gzip bytes versus 272,796 split.
   Bundle only if saving a request improves cold scan time. Verify zero
   decoder bytes on chat open and QR display. Ship one decoder per build.
3. **Exercise the decisions.** Extend the [browser test](../../verification/device-approval/browser/link.js)
   with a wrong-purpose scan and an approval for a different pending key.
   Verify neither enrolls a device. Check contact mismatches and stale
   confirmation in [trust tests](../../backend/assets/tests/js/core_client.test.js).
   The [approval model](../../verification/device-approval/tla/DeviceApproval.tla)
   covers trust transitions. Camera behavior needs executable tests.
4. **Compare on physical devices before switching.** Test iPhone Safari,
   Home Screen and Linux desktop cameras against jsQR on the same screens.
   Record tap to first correct read, retries and failures under glare, motion
   and low light. Require zero wrong reads in the test set, improved small-code
   success and no regression in median cold scan time. Otherwise keep jsQR
   behind the same entry point.
