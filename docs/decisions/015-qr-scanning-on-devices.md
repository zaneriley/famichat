# ADR 015 — Read QR codes on the device

**Proposed technical design · 14 December 2026**

The default browser build uses jsQR. A test build uses the shared Rust
reader. The choice of default remains open pending physical camera tests.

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

[Contact checking](../../backend/assets/js/contact_check.js) and
[device linking](../../backend/assets/js/device_link.js) import only
[`./qr`](../../backend/assets/js/qr/index.js) for QR operations. It owns
drawing and the single worker constructor. Only device linking currently
uses [live capture](../../backend/assets/js/qr/camera.js). Both screens
send photos to the [same worker](../../backend/assets/js/qr/worker.js).

The [asset tests](../../backend/assets/tests/js/qr.test.js) check that
screens use the entry point, that the reader stays independent of
[trust decisions](../../backend/assets/js/device_trust.js) and that
cancelling a scan releases resources even when permission arrives late.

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
decoder failures must stop the retry loop. The [Rust reader](../../backend/infra/qr/src/lib.rs)
uses both QR detection passes. The single pass missed 20 of 48 small codes.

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

## How to compare the builds

From `backend/assets`, build one version at a time. Each command replaces
the local browser bundle. Run the first command to restore the default.

```sh
NODE_ENV=production node esbuild.config.mjs
FAMICHAT_QR_READER=rust NODE_ENV=production node esbuild.config.mjs
```

The [asset build](../../backend/assets/esbuild.config.mjs) checks that
only the worker includes the selected decoder. The bundled Rust worker
measured 335,563 gzip bytes against 47,187 for jsQR. The main chat bundle
was byte-identical. The table above measured separate trial assets.
Compare cold scans against split delivery before deciding how to ship Rust.

After a Rust edit, run `./run qr:wasm:build` from `backend` on the same
x86-64 Linux toolchain as CI. The [locked build](../../backend/scripts/build-core-wasm.sh)
writes the bindings and bytes in `assets/wasm/qr/`. CI checks both the QR
and MLS outputs against source. Keep `/js/qr_worker.js` and its replies
compatible with open tabs. Text means success, an empty string means a
miss and `null` means failure.

The [browser test](../../verification/device-approval/browser/link.js)
runs with both readers. It checks that a contact code cannot start device
review and that a signed approval for a different pending key fails before
enrollment. [Trust tests](../../backend/assets/tests/js/core_client.test.js)
cover contact mismatches and stale confirmation. The [approval model](../../verification/device-approval/tla/DeviceApproval.tla)
covers trust transitions. Camera behavior needs executable tests.

## Before changing the default

Compare iPhone Safari, Home Screen and Linux desktop cameras against jsQR
on the same screens. Record tap to first correct read, retries and failures
under glare, motion and low light. Require zero wrong reads in the test set,
improved small-code success and no regression in median cold scan time.
Otherwise keep jsQR behind the same entry point.
