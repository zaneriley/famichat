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
person's choices and at `qr/index.js` for a scan. For a missed code, check
frame sizing and retry in `qr/worker.js` first. If the Rust build alone misses
the same frame, check `infra/qr/src/lib.rs`.

```text
backend/
  assets/js/
    device_link.js       request, review and return screens
    contact_check.js     comparison and confirmation screen
    device_trust.js      signatures, pins and contact comparisons
    qr/
      index.js           draw, readPhoto, scanCamera and worker lifetime
      camera.js          permission, preview and frame capture
      worker.js          image sizing, retry and decoder selection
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

The [asset build](../../backend/assets/esbuild.config.mjs) checks resolved
imports on every build, including local rebuilds. Screens use the entry point
and the reader cannot import [trust decisions](../../backend/assets/js/device_trust.js).
The [reader tests](../../backend/assets/tests/js/qr.test.js) check cleanup
even when permission arrives late.

Keep the crate independent of Phoenix, MLS, storage and the UI. Keep the
decoder dependency private. Add native camera code in the app that first
needs it. No platform directories or forwarding modules are needed today.

## What crosses each boundary?

**Screen to browser reader.** `draw(canvas, text)` needs no decoder.
`readPhoto(file, signal)` and `scanCamera(video, signal)` each return one
promise. Only `decoded` carries text to the screen.

| Result | Screen behavior |
| --- | --- |
| `decoded` | Check the original text against the expected request, approval or contact. |
| `unreadable` | Ask for another photo. Live capture retries a missed frame. |
| `cancelled` | Return quietly when the person leaves or stops the scan. |
| `failed` | Distinguish denied permission, an unavailable camera and a failed reader. Keep paste available for linking and spoken comparison for contacts. |

An `AbortError` from a camera that the person still wants to use is a camera
failure. A withdrawn request is a cancellation.

**Contact comparison.** The saved status and the current interaction have
different lifetimes. Starting a replacement photo immediately clears the
previous match and closes the spoken comparison. One phase controls both
the visible actions and which clicks can take effect. Only a fresh match or
an explicit spoken comparison enables confirmation. Ignore late results
and block further decisions while saving.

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

From `backend` with the asset container running, build one version at a time.
Each command replaces the local browser bundle. The first restores the default.

```sh
docker compose exec -T js env FAMICHAT_QR_READER=jsqr NODE_ENV=production node esbuild.config.mjs
docker compose exec -T js env FAMICHAT_QR_READER=rust NODE_ENV=production node esbuild.config.mjs
```

Omitting the selector uses jsQR. Unknown values fail the build. Only the
worker may include the selected decoder. The bundled Rust worker
measured 335,563 gzip bytes against 47,187 for jsQR. The main chat bundle
was byte-identical. The table above measured separate trial assets.
Compare cold scans against split delivery before deciding how to ship Rust.

After a Rust edit, run `./run qr:wasm:build` from `backend` on the same
x86-64 Linux toolchain as CI. The [locked build](../../backend/scripts/build-bindgen-wasm.sh)
writes the bindings and bytes in `assets/wasm/qr/`. CI checks both the QR
and MLS outputs against source. Keep `/js/qr_worker.js` and its replies
compatible with open tabs. On this internal channel, nonempty text means
success, an empty string means a miss and `null` means failure. Only
`qr/index.js` translates these replies into screen results.

[CI](../../.github/workflows/reliable-send.yml) runs the [browser test](../../verification/device-approval/browser/link.js)
against each build. It checks that a contact code cannot start device
review and that a signed approval for a different pending key fails before
enrollment. [Trust tests](../../backend/assets/tests/js/core_client.test.js)
cover mismatches, late replies and all 16 ordered pairs of a match, a miss,
cancellation and reader failure. The [approval model](../../verification/device-approval/tla/DeviceApproval.tla)
covers trust transitions. Camera behavior needs executable tests.

## Before changing the default

Compare iPhone Safari, Home Screen and Linux desktop cameras against jsQR
on the same screens. Record tap to first correct read, retries and failures
under glare, motion and low light. Require zero wrong reads in the test set,
improved small-code success and no regression in median cold scan time.
Keep jsQR as the default until the comparison is complete. If Rust wins,
remove the jsQR dependency and branch. If jsQR wins, remove the browser
Rust branch and its generated files. Decide whether to retain the Rust crate
based on native use. In either case, delete the selector and duplicate CI run
and keep the same screen contract and tests.
