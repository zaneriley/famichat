# Photo loop: the measured rounds

The media spec asks for the smallest file, no loss where possible, and no
waiting. Each round tries one technique on the same photos and measures it
before and after. A change is kept only when it is better and the checks
still pass:

- R2: no metadata.
- R3: the pixels are identical, or the copy is the named lossy display copy.

CI then locks the new number:

- `sizes.json` and `real/sizes.json`, checked by `check.sh`.
- `DISPLAY_BLOB_LIMIT` in `verification/blobs/browser/photo.js`.

Photos: `real/fetch.sh` downloads them and pins each by SHA-256. There are 3
phone-size photos of 7 to 12 MP and 1 flower of 3.4 MP. Each is a JPEG of
quality 92 or 95 with a real Nikon EXIF block (GPS, serial, maker notes).
The corpus (`corpus/`) holds the edge cases.

Times are from headless Chromium in the cloud container. One core is used
for the WebAssembly.

## The original file (must stay byte for byte the same picture)

| Round | Technique | Size (4 real photos) | Pixels identical | Time | Result |
|---|---|---|---|---|---|
| 0 | Old path: drawn again at 2560 px, q85 | −67% | no (lossy) | | replaced by PR 97 |
| 0 | PR 97: metadata removed, coded picture kept | −0.2% | yes, byte for byte | | baseline |
| 1 | jpegtran optimize + progressive | −4 to −7% | yes | | rejected: round 2b gains 3 to 4 times more |
| 2 | JPEG XL, lossless recompression of the JPEG | −12 to −23% | yes | | rejected: Firefox cannot show JPEG XL |
| 2a | WebP lossless, from the JPEG pixels | +214 to +308% | yes | 2 to 10 s | rejected: larger, because the JPEG noise must be stored |
| 2b | **Lepton packing** (`infra/packing`), unpacked on arrival | **−19.4 to −25.5%** | yes, byte for byte | pack with check 0.25 to 0.85 s (worker); unpack 0.12 to 0.43 s | **kept** (ATT-09) |
| 4a | HEIC: metadata items filled with zeros (PR 97) | −0.2 to −0.5% | yes | | baseline for HEIC |

| 4b | HEIC as WebP lossless | +407% | yes | 7 s | rejected |
| 4c | HEIC as "AVIF lossless" (Pillow) | −15% | **no**: max pixel difference 23 | 0.5 s | rejected: not lossless (the check caught it) |
| 4d | HEIC as PNG | +832% | yes | | rejected |
| 4e | PNG drawn again through the browser canvas (PR 96 path) | **+49 to +67%** | yes (8-bit sRGB) | 11 to 129 ms | replaced by 4f |
| 4f | **PNG: metadata chunks dropped** (`metadata::png`), pixel data byte for byte | −0.4% (corpus) | yes, byte for byte | under 1 ms | **kept** |
| 4g | PNG as WebP lossless | −27% (flower.png) | yes | 18 s | rejected: too slow to make on a phone |

So HEIC stays as it is: it is the smallest lossless form. A PNG no longer
grows on the way.

Note on 2b: a CMYK JPEG is not packed, because Lepton handles only 1 or 3
colour components. It is sent as it is.

## The display copy (the one named lossy exception)

Score: SSIM on luminance (`bench/score.py`), using two measures:

- **Seen:** the copy and the original are both scaled to 960 px. This is
  the size of the chat bubble (20rem at 3x), where the copy is shown.
- **Own:** the copy at its own size, against a lossless drawing of the
  same size.

The values in the table are the mean over the 4 photos.

| Round | Technique | Mean size | Seen | Own | Encode | Result |
|---|---|---|---|---|---|---|
| 3.0 | Browser WebP q0.8, 1600 px (PR 97) | 263 kB | 0.9764 | 0.9600 | 204 ms | baseline |
| 3a | AVIF (libaom wasm, speed 6) q60, 1600 px | 199 kB | 0.9746 | 0.9576 | 2.7 s | rejected: 13 times slower than the baseline |
| 3b | AVIF speed 8 q50, 1600 px | 126 kB | 0.9515 | 0.9229 | 0.75 s | rejected: visibly softer, slow |
| 3c | MozJPEG (wasm) q75, 1600 px | 224 kB | 0.9739 | 0.9377 | 297 ms | rejected: 3e is as small and 8 times faster |
| 3d | libwebp wasm method 6, sharp YUV, q75 | 207 kB | 0.9681 | 0.9437 | 511 ms | rejected: lower seen score, slower |
| 3e | **Browser JPEG q0.65, 1600 px** | **230 kB (−13%)** | **0.9764** | 0.9393 | **36 ms** | **kept** |
| 3f | 3e, then packed with Lepton | **185 kB (−30% from 3.0)** | same (lossless) | same | +61 to 85 ms pack, +30 to 43 ms unpack | **kept** |
| 3g | 1280 px, any encoder, at or near 150 kB | 135 to 152 kB | 0.946 to 0.953 | | | rejected: seen score drops by about 0.025 |

Under the "own" measure (a full-screen view at 1600 px), JPEG q0.65 is
softer than WebP q0.8 (0.939 against 0.960). A tap opens the full original,
so the display copy is shown only in the bubble.

In the browser check (photo.js, a synthetic 12 MP photo), the display copy
B downloads went from 214,358 bytes (WebP) to a 159,760-byte blob (JPEG,
packed, sealed and padded).

## Send speed (time from picking the photo to the receiver seeing it)

Measured with `photo.js`, which prints the times. The input is a synthetic 12 MP photo of 1.2 MB, and both people use Chromium on one machine. The
"phone" network (`--net phone`) gives 30 Mbit/s down, 10 Mbit/s up and 40 ms of
latency to both people. Earlier reports gave 3.9 s, but that time included
the test making its own photo. The true times are below.

| Round | Technique | Message shown on B: local / phone | Display copy shown: local / phone | Result |
|---|---|---|---|---|
| 5.0 | Rounds 2b and 3 (pack, then upload the photo, then the copy) | 774 / 1,481 to 1,501 ms | 862 / 1,620 to 1,640 ms | baseline |
| 5a | Same, without packing (control) | n/a / 1,773 ms | n/a / 1,898 ms | packing is faster on a phone network (−16%) |
| 5b | Packing worker started when the chat opens | 732 ms (−6%) | 811 ms | kept |
| 5c | Lepton built with wasm SIMD | pack −10 to −20% (bench/packing.js) | | kept |
| 5d | Two packing workers; the display copy uploads while the photo packs | **559 ms (−28%) / 1,200 to 1,251 ms (−17%)** | **623 / 1,339 to 1,388 ms** | kept |
| 6 | The message goes as soon as the display copy is up; the full photo follows in its own entry (`original` event, ATT-10) | **381 to 411 ms (−30%) / 746 to 775 ms (−40%)** | **449 to 484 / 885 to 913 ms (−33%)** | kept |

| 6b | Same, the display copy is not packed (Z chose speed over 86 kB) | **303 to 327 ms / 594 to 606 ms (−20%)** | **325 to 352 / 715 to 728 ms** | kept; copy blob 160 → 250 kB |

| 7 | The receiver opens the row that the server pushes (`new_msg` now has the log row's shape) instead of reading the log again | **293 to 307 / 560 to 561 ms** | 331 to 335 / 679 to 681 ms | kept; text messages gain the same |

| 8 | The message carries an inline copy (JPEG 800 px, quality 0.5, about 50 kB, SSIM 0.85 at chat size) with the blur; the display copy and the file follow in `follow` entries (ATT-11) | first picture **307 to 323 / 413 to 455 ms** | 366 to 388 / 704 to 746 ms | kept |
| 8b | Hold the display copy's upload until the message is in, so the message has the upload line alone | first picture 433 to 437 ms phone | 894 to 967 ms phone | rejected: 10 to 20 ms sooner, sharp copy 200 ms later |
| 8c | Inline copy 640 px (about 34 kB) | 439 to 529 ms phone | | rejected: no gain beyond noise |
| 9 | The display copy is drawn in a worker; on the page it blocked the message for 30 ms | first picture **257 to 267 / 386 to 400 ms** | 361 to 400 / 766 ms | kept |

| 10a | Decode at a smaller size with `createImageBitmap` resize options | decode 59 → 86 ms (Chromium decodes whole, then shrinks) | | rejected |
| 10 | Decode the JPEG at 1/4 or 1/2 scale inside the decoder (`ImageDecoder` with a requested size); the 1600 px copy is decoded and drawn in the worker; the page never decodes the whole photo | first picture **211 to 239 / 339 to 389 ms** | 300 to 352 / 691 to 798 ms | kept |

Round 10 quality (real set, SSIM at chat size, mean): inline copy 0.835 → 0.842
(60 → 49 kB); display copy 0.9757 → 0.9743 (249 → 223 kB). Browsers without
`ImageDecoder` keep the round 9 path.

Round 9 timeline on the sender (local): the page gets the file at 107 ms;
removing metadata 8 ms, decoding the 12 MP photo 43 ms, blur 2 ms, inline
copy 24 ms; the message goes at 190 ms. The core encrypts it (6 ms), saves
its state (3 to 16 ms, before it posts: a crash must not reuse a key), and
posts it (18 ms). The receiver gets it at 223 ms, opens it (7 ms), saves
(9 ms), and draws the inline copy at 255 ms. From the moment the page has the
file: 148 ms local, about 280 ms on the phone network.

The test hands the photo to the page through Playwright: the page gets the
file 109 to 111 ms after the pick. A person's file picker does not have this
step, so pick to shown on a phone would be about 110 ms less.

Round 6 control, same day, same machine (round 5 code): message 540 / 1,213 to
1,351 ms, display copy 600 / 1,350 to 1,490 ms, full photo on B 787 / 1,775 to
1,877 ms. With round 6 the full photo lands on B at 757 to 804 / 1,737 to
1,765 ms: no later than before. The photo's own packing (about 200 ms local,
600 ms on the phone network) no longer delays the message.

Where the time goes now (local): reading and removing metadata takes 10 ms,
decoding the photo 50 ms, the preview 2 ms and the display copy 46 ms.
Packing the photo with its check takes 465 ms, in a worker. Sealing and
uploading take 100 ms. On B, the message shows 40 ms after the upload.
Packing the photo was the longest step. Its check (unpack and compare)
is about a third of it. Since round 6 it runs after the message has gone.

## Verifiers for the photo path (after round 10)

Each one fails when its rule is broken.

| Verifier | What it checks | Found |
|---|---|---|
| TLA+ `verification/blobs/tla` (V1) | Follows in the blob model. New invariant `NoBlobOutlivesMessage`: unsend of a photo takes the blobs its follows brought. Planted bugs `bug_follow_own_entry` (the old tie) and `bug_follow_any_target` must fail. | The old tie broke it: each follow tied its blob to its own hidden entry, so unsend of the photo left the display copy and the full file on the server. Fixed: the post of a follow names the message (`follows`), and the server ties the blobs to it. A follow of an unsent message is kept and ties nothing (the sweep takes the blobs), so the outbox does not stop. |
| Rust `host::follow_into`, wasm `followInto` (V2) | The page fills an attachment with the core's rule, not its own copy. | The page's copy put a packed (Lepton) file on any type, a PNG too; the core's fold refuses that. |
| Rust one-byte-change search (V3) | Every one-byte change and every cut of 6 forms (whole, unpacked, inline first message, follow with display, with file, with both): no panic, one meaning. | Nothing. 0.3 s. |
| cargo-fuzz (V4), `verification/media/fuzz.sh` | `content_decode`: any bytes decode to one meaning. `metadata`: JPEG, PNG, HEIF removal never panics; JPEG result clean; a second pass changes nothing. 60 s per target per PR, 20 min nightly. | Nothing in 3 min each: 28.3 M decode runs (571 edges), 230 k metadata runs (450 edges). |

## Video rounds

Set: the GoPro HERO8 sample from gopro/gpmf-parser (4.4 MB, H.264, a GPS
track in its GPMF data, camera serials); an iPhone-like HEVC MOV (57 MB,
30 s, 15 Mbit/s, Apple location, make, model, software keys); an
Android-like H.264 MP4 (46 MB, 30 s, 12 Mbit/s, "loci" place). The last two
are made with ffmpeg from the GoPro clip. All three have `moov` at the end.
Times are from the pick to B (ms), local / phone network (30/10 Mbit/s,
40 ms). The test's own hand-over of the file is in these times.

| Round | Change | B sees something | B has the file | Metadata left on B | Kept |
|---|---|---|---|---|---|
| R0 | today: the message waits for the whole upload | GoPro 762 / 5,696; Android 5,661 / 58,421; iPhone 7,297 / 71,674 (a link only) | same + 10 to 180 | GoPro: GPS track, serial, model. iPhone: make, model, software | baseline |
| V1 | first frame (a `<video>` element on the picked file) is the inline copy; the message goes first; the file follows | first frame: GoPro 146 / 236; Android 250 / 311; iPhone: none (test Chromium has no HEVC decoder) | unchanged | unchanged (V2) | kept |
| V2 | the core (movie.rs) makes the movie again: `ftyp`, `moov`, `mdat`; only video and sound tracks; times zero; handler names, encoder name and vendor zeroed; read and cleaned after the message goes | first frame: GoPro 154 / 255; Android 229 / 327 (same as V1) | GoPro 856 / 5,903; Android 5,960 / 59,034; iPhone 6,846 / 71,726 (same as R0: the upload is the cost) | none: exiftool finds only playing fields; GoPro GPS track, serials, model, iPhone make, model, software, vendor "appl" gone | kept |

V1 also found that sealing a large file holds the page's thread, and the
core posts from that thread: the first frame of the 46 MB movie reached B
after 1,340 ms. The page now waits (at most 2 s) for the message to be in
the log before it seals the file: 250 ms.

| V3 | the file's follow (or message) goes as soon as the blob exists; the server ties a blob before it is complete and a download waits for a segment still to come; B downloads while A uploads (phone only below) | first frame unchanged | GoPro 5,903 → 4,689; Android 59,034 → 46,820; iPhone 71,726 → 56,557 | unchanged | kept |
| V3b | B opens each segment as it comes (`seal::Opener`), hash checked at the end | unchanged | Android 46,820 → 44,436 (open after last byte 3.4 s → 0.4 s); iPhone 56,557 → 55,024; GoPro 4,689 → 4,760 (noise) | unchanged | kept |
| V4 | B plays while it downloads: a play worker (service worker) answers the `<video>`'s ranges from opened segments; save link once the file is checked | movie playing on B (phone): GoPro 2,029, 0 stalls; Android 4,430, 6 stalls, 14.3 s stalled (12 Mbit/s movie on a 10 Mbit/s uplink: V5) | unchanged | unchanged | kept |
| M1 | remove SEI user data (payload type 5: x264/x265 settings strings, vendor UUIDs) from H.264/HEVC samples and from hvcC parameter sets; stsz rewritten | unchanged | unchanged | Android 46,232,984 → 46,232,220; iPhone 56,880,313 → 56,877,832; corpus 8,766 → 8,074. Decoded frames (framemd5) and audio packets identical; no x264/x265 string left | kept |
| V5a | Z decision: a 720p H.264 copy first. The movie worker (Mediabunny over WebCodecs) makes it (2 Mbit/s, 30 fps, key frame each 2 s, sound copied); the core cleans it; its follow goes when its blob exists; the original follows. Unusual video (WebM, MKV, AVI, unreadable, codec nobody plays) refused | Android copy made in 12.0 s (cloud CPU, software encoder) | Android (phone): plays at 13.4 s (V4: 4.4 s), 0 stalls (V4: 6, 14.3 s), ended 43.5 s (V4: 48.8 s); copy 7.9 MB; original done 43.8 s (V4: 44.4 s). GoPro needs no copy (480p H.264, 2.5 Mbit/s): 1.9 s, 0 stalls. iPhone HEVC: test Chromium cannot decode HEVC, so no copy (original alone) | copy SSIM 0.862 at 720p vs the original (ffmpeg x264 at the same 2 Mbit/s: 0.951); 3 and 4 Mbit/s give 0.874 and 0.881, so the limit is Chromium's software H.264 encoder, not bits | kept |
| V5b | the original uploads while the copy is made, both at once | plays at 3.2 s, but from the original (its follow came first), 5 stalls 5.7 s; copy done 27.8 s | – | – | rejected |
| V5c | as V5b, but the original gives way to the copy segment by segment and its follow waits for the copy's | plays 14.0 to 14.1 s, 0 stalls, original done 43.4 to 43.8 s: no gain over V5a (the cloud CPU is busy encoding) | – | – | rejected; try again on a phone with a hardware encoder |
| V7 | Z: "we can do better video performance and perceived video performance". The copy is a fragmented MP4 that leaves the encoder in parts (Mediabunny `fastStart: "fragmented"`, 2 s each); the core cleans each part (movie/pieces.rs); the sender seals and uploads pieces while the encoder runs: the first as soon as it has samples, each next one at least 1.5 times larger (256 KiB first, 16 at most); new event `piece {target, index, last, file}`; the receiver plays the display copy and its pieces as one stream (play worker). The original starts when piece 4 has gone. A message may hold 18 blobs | Android (phone): first piece sent 1.2 s after the pick (V5a: copy made in 12.0 s, then sent); all pieces sent at 17.2 s | Android (phone): plays at 1.8 s (V5a: 13.4 s), 0 stalls, ended 31.9 s (V5a: 43.5 s); original done 53.2 s (V5a: 43.8 s: the original now waits for the first 5 pieces and shares the uplink). Local: plays at 1.4 s, 1 stall of 0.12 s, original done 13.9 s. Tried: original at the first piece (50.6 s, but 1 stall of 1.3 s), original after the whole copy (56.9 s, 0 stalls), pieces twice as large each time (1 stall of 1.9 s) | copy 7.9 MB in 7 pieces, frames and sound the same as the encoder wrote (framemd5), no metadata (corpus movie-pieces.mp4: 9,240 → 8,298 B). Not seekable until the last piece came | kept |
| V8 | the original is read, cleaned and sealed in a worker (`/js/seal_worker.js`, the same core) from the moment the message has gone; its upload starts when the first piece has gone and waits before each segment while a piece uploads; each piece goes as soon as it is large enough (V7 kept one part back, so the second piece came 0.6 s later than it could) | Android (phone): original's follow at 3.4 s (V7: 9.2 s); all pieces sent at 14.5 to 15.5 s (V7: 17.2 s) | Android (phone, 3 runs): plays at 1.87 to 1.88 s (V7: 1.84 s), 0 stalls, ended 31.9 s; original done 49.9 to 50.0 s (V7: 53.2 s; floor on this uplink about 45 s). Before the last change, 3 of 6 runs had 1 stall of 0.2 to 0.45 s at 1.5 s of video. Local: plays at 1.3 s, original done 6.5 s (V7: 13.9 s), 1 stall of 0.8 to 1.6 s at 5 s of video in 3 of 3 runs, while the 46 MB original goes through at full speed (3.3 to 6.5 s). The receiver's check and store of the original is not the cause (measured: check 0 ms, store 62 ms on the page thread). Sender, server, database and receiver share 4 cores in this bench, so the likely cause is that the encoder gets too little CPU; to be measured on separate machines (open) | same bytes as V7 | kept |
| V8 Mac | the same commit measured on a Mac Studio (M3 Ultra, Chrome 158, real Android clip H.264 1080p 22 Mbit/s 20.6 s 56.7 MB; HEVC stand-in 57.2 MB 30 s), 3 runs each. Found: Mediabunny 1.66.5 gives every sound sample the length of a long first one, so the copy of the Android clip showed 108.2 s and late sound. Fixed at build time (esbuild.config.mjs, the build fails if the text is gone); corpus movie-vp9.mp4 now has a long first sound sample and the browser check fails without the fix (copy ends at 8.17 s of 1 s) | Android: all pieces sent at 5.5 s (phone), 2.2 s (no limit) | Android: first frame 1.21 to 1.25 s (phone), 0.66 s (no limit), 0 stalls, original done 55.0 s / 4.2 s. HEVC stand-in: 1.20 s / 0.64 s, 1 stall of 0.25 s at 0.8 s of video on the phone network (3 of 3, open), original done 57.3 s / 4.4 s. No local stall | copy length now the movie's own (cloud: 8.1 s for an 8.07 s movie, was 71 s) | kept |
| V9 | Mac Studio trace: Chrome uses the bytes of a stream in whole blocks of 32 KiB, so the end of a piece waits for the next piece. With the sound after the picture (the HEVC stand-in's copy) playback stopped at 0.82 s of video. The play worker now puts an empty 32 KiB `free` part after each piece, in the stream and in later range reads (the first try padded the stream only, and playing again after the end failed with a data source error: found on the Mac, now a bench check, B.replay) | no change | HEVC stand-in (Mac, phone network): 0 stalls in 3 runs (before: 1 stall of 0.25 s in each of 3); real Android clip: unchanged (first frame 1.2 s, 0 stalls, length 20.5 s). Replay in the cloud bench: fails on the stream-only padding, plays 2.5 s in 2.5 s with the fix. The replay fix is not yet run on the Mac | nothing more is uploaded | kept |
| V10 | jumps in a copy that came in pieces: a movie read from the stream has no known end, so the browser cannot jump in it (seekable 0 to 0; any jump restarted from 0, also after the last piece). When the last piece is known, the page makes a second player that reads the same bytes by position, moves it to the first player's time and puts it in its place | no change | cloud, Android, phone network: first play unchanged (first frame 2.0 s, 0 stalls, ended 32.1 s); after the end, seekable is 0 to 30 s, a jump to 15 s plays from 15 s (17.0 s after 2 s), replay plays 2.5 s in 2.5 s. Before: seekable 0 to 0. Not yet run on the Mac | no change | kept |
| V11 | Z: "No jump, it needs to feel smooth and instant, and we can be even faster." (1) One player from start to end: the receiver adds each opened segment of each piece to one Media Source buffer (ManagedMediaSource on iPhone, untested); the play worker stays only for browsers without Media Source. No second player. (2) The copy starts as soon as the look says it is needed, while the page takes the first frame. (3) Extra key frames at 0.5 s and 1 s, so the first parts are 0.5 s, 0.5 s and 1 s (first part 135 KB, was 530 KB; copy +0.3%); pieces 1 and 2 go part by part. (4) The original is sealed and uploaded only after piece 2 (it slowed the encoder and its 1 MiB segments held the uplink) | first piece made at 0.66 s after the pick | cloud, Android, phone network, 3 runs: first frame 0.98 to 1.01 s (V10: 2.0 to 2.4 s in the cloud); a jump back from 3 s to 0.5 s during the first play takes 33 to 57 ms in the same player (V10: restarted from 0); 1 stall of about 0.5 s at 1.9 s of video, because the cloud's software encoder makes the 2 to 4 s part too late (to be measured on the Mac); original done 51.3 to 51.8 s (V10: 50.3 s) | still at 0.50 to 0.52 s (unchanged) | kept |

New metrics (phone, V4): GoPro first byte on B 1,563, first frame shown
(requestVideoFrameCallback) 2,031, all 379 frames shown. Android first
byte 3,499, first frame 4,304, ended 48,839. The iPhone HEVC movie gives
sound and no picture in the test Chromium (no HEVC decoder); the save link
still comes. A display copy in H.264 (V5) fixes both the stalls and HEVC.

V2 sizes: GoPro 4,402,730 → 4,264,473 (−3.1%: GPS, timecode and two
other tracks gone); Android 46,233,602 → 46,232,984; iPhone 56,881,765 →
56,880,313. Every video and sound packet is the same (ffmpeg framemd5,
check.py). Offsets stay 32-bit (`stco`) below 4 GiB; 64-bit (`co64`)
tables made the Android file 6.5 kB larger. A first try cleaned the movie
before the message: the frame on B went from 250 to 348 ms (Android), so the
page now cleans it after the message. A movie the core refuses (fragmented,
or samples in another file) went with its place boxes blanked until
2026-12-09; it is now refused (see "Ratchet rounds", defect D2).

V2 gives no speed by itself: the receiver still waits for the whole file.
It is the base for playing while the file comes (V3, V4): a player needs
`moov` first.

## Ratchet rounds (from 2026-12-09)

Z, 2026-12-09: send high-resolution media as fast and with as little loss
as possible, and hold as little memory at one time as possible. Each round
uses a different technique and gives one row: size, sender time, receiver
time, same pixels or not, peak memory, kept or not. A defect found on the
way gets a check that fails if it comes back.

Peak memory is measured by `backend/infra/famichat_mls_core/tests/memory.rs`:
a counting allocator gives the most bytes a step holds at one time above its
input (the result is counted), as a multiple of the input size. Each step
has a limit in that file; the test fails above it. The allocator refuses
any single request above 256 MiB, so a file that claims a length that
nothing checks stops the test at once.

Start (main 2e800be with the D1 fix; `cargo test --release --test memory -- --nocapture`):

| step | input (bytes) | peak above input (bytes) | times the input | limit |
|---|---|---|---|---|
| movie: 8 MiB, table of sizes | 8,462,765 | 8,668,534 | 1.02 | 1.03 |
| movie: 8 MiB, PCM 4-byte samples | 8,397,229 | 16,918,359 | 2.01 | 2.02 |
| movie: corpus phone | 8,919 | 10,533 | 1.18 | 1.19 |
| pieces: corpus, one piece | 9,240 | 14,048 | 1.52 | 1.53 |
| jpeg: corpus phone | 86,569 | 158,687 | 1.83 | 1.84 |
| png: corpus screenshot | 330,160 | 524,648 | 1.58 | 1.59 |
| seal: 8 MiB | 8,388,608 | 10,485,904 | 1.25 | 1.26 |
| open: 8 MiB | 8,388,608 | 9,437,200 | 1.12 | 1.13 |

A step that only changes a file cannot be below 1.00 while it gives its
result as one new buffer. Below that needs a step that works in place or
in a stream.

Defects fixed in this start (2026-12-08 review):

| defect | before | after | check that fails if it comes back |
|---|---|---|---|
| D1: a movie that claims 2^32 one-byte samples (6,324 bytes; the review's 449 bytes of boxes) | `movie()` took 8 bytes for each claimed sample: malloc of 4 GiB, abort. The nightly fuzz run on main failed on 2026-12-08 and nobody was told | the claimed count is checked against the file (one size for all) or against `stsz` (a table) before any memory is taken: refused (`Cut`), 0 bytes taken | `tests/memory.rs` (aborts in 15 s without the fix); corpus/refused/movie-claims-2e32-samples.mp4 is a fuzz seed; the fuzzer has -malloc_limit_mb=256 (it found the defect again in under 20 s without the fix) |
| D2: a movie the core refuses (fragmented, or samples in another file) | the page sent it with only its place boxes blanked: make, model, serial number and encoder text stayed | the page refuses it (`cannot_prepare`); `stripPlace` and its 120 lines are gone | attachments.test.js "a movie the core refuses is refused, never sent as it was picked" |
| Fuzz failures not seen | a failed nightly run was only a red mark in the Actions list; the crashing input was only in a zip | the script prints each crashing input as base64 in the log; a failed nightly run opens an issue (or adds to the open one) with the run's link; the pull request run starts on any change of the core's media files; new targets `pieces` and `seal` | fuzz.sh without the fix prints the input and exits 1 |

Rounds. Sender and receiver times are the core's own steps for a movie of
64 MiB in Node (`node verification/media/bench/memory.mjs 64`, the same
WebAssembly file as the page; 2 runs, cloud machine). "Core peak" is the
size of the core's memory after the sender's steps, as a multiple of the
file; "page" is what the page's own code holds on top of that.

| round | change | size | sender | receiver | same bytes | peak memory | kept |
|---|---|---|---|---|---|---|---|
| start | main 2e800be with the D1 fix | blob 69,207,072 B for a file of 67,699,117 B (+2.2%, padding and tags) | clean 115 to 132 ms, seal 2,903 to 3,075 ms, blob out 67 to 74 ms | open 1,601 to 1,641 ms | yes | core 3.12x the file, page 3.02x; per step: seal 1.25x, open 1.12x, JPEG 1.83x, PNG 1.58x | |
| M1 | no temporary copies: each segment is sealed and opened where it stays (`encrypt_inout_detached`), the page takes the blob out of the core (`takeBlob`, no clone), JPEG and PNG results are written into one buffer of the right size | same bytes (0%) | clean 135 to 138 ms, seal 2,771 to 3,188 ms (no change beyond noise), blob out 37 to 41 ms (-45%) | open 1,531 to 1,746 ms (no change beyond noise) | yes (opened file compared with the clean file in the bench; seal, open and metadata tests; fuzz target `seal`) | core 2.09x (-33%), page 3.02x; per step: seal 1.00x, open 1.00x, JPEG 1.00x, PNG 1.00x; limits in `tests/memory.rs` moved down to these | kept |

| M2a (measured, not kept) | the core built for speed, not size (`opt-level = 3`), same AES-GCM inside the core | same bytes; core file 2,387 kB to 2,579 kB (+8%) | seal 2,229 to 2,340 ms (-22%) | open 1,070 to 1,140 ms (-31%) | yes | no change | not kept: M2 is 5 times faster than this |
| M2b (measured, not kept) | M2a with WebAssembly SIMD (`+simd128`) | same bytes; core file 2,502 kB (+5%) | seal 1,765 to 1,843 ms (-39%) | open 941 to 1,062 ms (-37%) | yes | no change | not kept: same reason; AES in WebAssembly has no hardware instructions with or without SIMD |
| M2 | the browser's own AES-256-GCM (WebCrypto, hardware AES) does each segment; the core still makes the key, gives each segment's nonce and additional data once and in order, says which file bytes and zeros it holds, and keeps the SHA-256 of the blob (`seal.rs` `Sealer`, `Checker`; page `seal.js`). The blob format does not change | same bytes on the wire (the core's own AES-GCM opens what the page sealed, and the page opens what the core sealed: `seal.test.js`) | seal 415 to 432 ms (-86%); 256 MiB: 1,442 ms (was 11,376 to 11,890) | open 368 to 396 ms (-77%); 256 MiB: 1,605 ms (was 6,023 to 6,305) | yes | core 2.09x (no change: sealing takes no core memory now, cleaning the movie sets the peak), page 3.02x | kept |

| M3 | movie tables: the sample sizes of a chunk are one entry when all samples have one size (PCM sound), else 4 bytes for each sample (was 8); the chunk table (`stsc`) is read once, not once for each chunk | same bytes: old and new code give the same file for the 3 corpus movies and 3 made ones (PCM, table of sizes, 1,999 chunk entries), compared with `cmp` | clean 148 to 167 ms (no change) | no change | yes | movie with PCM sound 2.01x to 1.01x; corpus phone movie 1.18x to 1.17x; limits moved down | kept |

| M4 | the sender never holds the movie. The core cleans it from parts of the file (`movie.rs` `Cleaner`: `want` says which bytes, `give` takes them and gives the next bytes of the new file); the seal worker reads the picked file 1 MiB at a time and seals segment by segment (`seal.js` `cleanedMovie`, `sealTwice`). The message needs the SHA-256 of the blob before the first segment goes, so the movie is sealed two times with one key: first for the SHA-256, then each segment for its upload. The core lets a segment of the second time out only when it has the tag of the first time (`seal.rs` `Repeat`): a nonce never seals two texts, also when the file changes on the disk in between. The device keeps its own movie as a Blob, not as bytes in the page | same bytes on the wire and in the file: the clean movie's SHA-256 is the same for the two ways (bench), old and new `movie()` give the same file for 6 movies (`cmp`), and the fuzz target compares parts with the whole | 258 MiB movie, until the message can go: 2,576 to 1,966 ms (-24%); all: 2,815 to 2,978 ms (+6%: the second sealing, which runs while the segments upload, so the uplink hides it). 65 MiB: 620 to 612 ms; all 691 to 883 ms | no change | yes | the whole process for a 258 MiB movie: 1,361 MiB to 126 MiB (-91%; an idle Node with the core is about 60 MiB); 65 MiB movie: 382 to 103 MiB. Core memory: 539 to 25 MiB (the movie's tables, about 0.1x; 0.07x in `tests/memory.rs`, limit 0.08x) | kept |

M4 is measured with `verification/media/bench/sender.mjs` (one process
for each way, so the most memory of the process is of that way only):

    node verification/media/bench/memory.mjs 256 make /tmp/m.mp4
    node verification/media/bench/sender.mjs whole /tmp/m.mp4
    node verification/media/bench/sender.mjs parts /tmp/m.mp4

Correction to M2 (peer review 2026-12-11): the start row's seal time of
2,903 to 3,075 ms was the first run of a new process. The review measured
the core's own cipher at 1,364 to 1,769 ms once warm. So the gain of M2 is
about 4 times, not 7. The rows of `tests/memory.rs` for seal and open
measure the core's cipher, which the page has not used since M2; the page
that seals a whole file (not a movie) holds 3.02 times the file, and no
test guards that number.

Not measured yet for M4: the browser itself with a phone movie on the
phone network (the page still holds the display copy, and the receiver
still holds the whole original: next candidates).

One number went up in M4: the 9 kB corpus movie takes 1.24x (was 1.17x),
because the cleaner holds the file's index beside the new one while it
makes it (624 bytes here; nothing that grows with the file). Limit 1.25x.

Checks added with M4:

- `movie/tests.rs`: the movie from parts is the same as from the whole
  file for parts of 0, 1, 7, 64, 4,096 bytes and the whole file, with and
  without user data units in the samples, and the second time too; for
  every cut and every one-byte change of two movies, parts and whole
  agree (both refuse, or both give the same bytes); fewer bytes than
  asked for are refused for good.
- Fuzz target `metadata`: for any bytes, the movie from parts (part size
  picked by the fuzzer) is refused when the whole is refused, else the
  same bytes, two times. 168,580 runs in 121 s, no finding.
- `tests/memory.rs`: an 8 MiB movie from parts of 64 KiB holds at most
  0.08x (table of sizes) and 0.04x (PCM) and gives the whole-file bytes.
- `seal.rs` test `a_second_sealing_passes_only_the_segments_of_the_first`:
  a changed byte in segment 0, 1 or the last stops the second time at
  that segment for good; a segment out of order, cut or longer is not
  passed. (The first form of `done()` said true after a refusal: this
  test found it before it was used.)
- `seal.test.js`: the blob from two sealings opens with the core's own
  AES-GCM; with a file changed in between, exactly the segments before
  the change come out; a movie read 1, 7, 500 bytes at a time is the
  core's whole-file movie; a refused or cut movie rejects.

| M5 | the receiver does not hold a movie or a document whole in the page: each opened segment goes into a Blob (the browser holds it), the Blob is used only after the hash of the whole blob passed, and the device keeps the Blob. A picture is still bytes (the page reads its type and size). A file with a display copy is not given to the player's list of parts | same bytes (`fetch_file.test.js`; the bench reads the saved file's length and a byte) | no change | 100 MiB: 1,801 to 2,022 ms (one run each; within noise of the other runs) | yes | all browser processes above idle, 64 MiB: 505 to 221 MiB (-56%); 100 MiB: 724 to 314 MiB (-57%). The page's process: 406 to 166 MiB and 639 to 208 MiB. 128 MiB and more: the old code never finished (D10); 256 MiB now 520 MiB | kept |
| M6 | where the browser can, each opened segment goes to a file in the browser's private file system for the site (`<blob id>.part`), and the file gets the blob's id as its name only after the whole blob's hash passed. The device store finds it there the next time. Else the Blob of M5 | same bytes | no change | 100 MiB: 1,873 to 1,935 ms; 256 MiB: 4,042 to 5,069 ms (against M5's 2,022 and 4,502: no clear change) | yes | all browser processes, 64 MiB: 221 to 163 MiB; 100 MiB: 314 to 216 MiB; 256 MiB: 520 to 289 MiB; 500 MiB: 293 MiB. The browser's own process: 263 to 9 MiB for 256 MiB. From 256 to 500 MiB the memory does not grow | kept |

M5 and M6 are measured with `node verification/media/bench/receiver.mjs SIZE [ASSETS]`:
the page's own `fetchFile` and `openStore` in headless Chromium with a
profile on the disk; resident memory of the browser's processes from
/proc each 50 ms, by kind of process. ASSETS can be another commit's
`backend/assets`, so old and new run under one script. One or two runs
for each number, cloud machine with 16 GB.

Two faults of the bench itself, found and fixed before these numbers: it
read the whole saved file back to compare it (that was 1x of the file in
the browser's process, not the page's doing), and it ran without a
profile, where Chromium keeps IndexedDB, files and the HTTP cache in
memory (a private window does the same: there M6 gains nothing).

Still held after M6: 160 to 285 MiB in the page's process while a large
file comes, and it does not grow past that. It is the downloaded and the
opened segments (2 MiB for each MiB of file) that the collector has not
freed yet. Not yet tried: fewer or reused buffers.

Defect found in M5 (D10): Chrome refuses a value of bytes over
133,169,152 bytes (127 MiB) in IndexedDB, and tells the transaction's
`onabort`. The device store listened only to `onerror`, so the write
never ended: with a file of 128 MiB the receiver waited for ever and the
save link never came (the sender's own copy the same before M4). No
movie was that large yet (limit 100 MB); the approved 500 MB limit would
have met it. Now the store rejects such a write, a file that cannot be
kept is still shown (it is here and checked), and movies and documents
are kept as Blobs, which have no such limit.
Checks: `fetch_file.test.js` (a store whose write the browser stops
rejects within 200 ms; a file is given when the store has no room; a
changed, missing or swapped segment or another hash gives and keeps
nothing); the bench at 128 MiB (old code: error from the store; new: the
file).

Checks added with M6 (`fetch_file.test.js`, a stand-in file system): the
file on the disk has the same bytes and is found again without a
download; when a segment or the whole hash fails, no file is left under
any name; a blob id that is not a plain name (`../up`, a dot, empty), a
browser without the writer or without rename, and a picture do not use
the disk.

Defect found by the fuzzer in CI on 2026-12-09 (D9, in the code since
the HEIC round; not from M3 or M4): a HEIF file whose metadata item
(EXIF) says that its data is at the file's first boxes. `heif()` filled
those bytes with zeros and said "clean, 2 items": the result was not a
HEIF file any more (a second pass said "not this format"). The same way,
two items with one id, or a metadata item that points at the picture's
bytes, could fill the picture with zeros. A phone does not make such a
file; a person who gets one from somewhere and sends it would send a
broken picture. Now zeros go only inside `idat` or a top-level `mdat`,
never over bytes that another item also has, and an id that comes twice
(in the item list or in the place list) is refused. The 3 real phone HEIC
files and the corpus file clean as before (same sizes).
Checks: `metadata.rs` test `heif_refuses_left_over_metadata_and_broken_files`
(for every one-byte change that passes: the picture's bytes are the same
and a second pass changes nothing; an EXIF item aimed at byte 0, 8, 40 or
at the picture is refused and nothing is changed); the fuzzer's input is
a seed (`corpus/refused/heif-metadata-item-over-the-file-boxes.heic`).
Also fixed: the fuzz script printed only the first 200 lines of a crash
input (11 kB of this one's 36 kB); it now prints all of it, gzip then
base64.

Defect found in M3 (D8): the core read the whole chunk table again for
each chunk. A movie of 588 kB with 24,000 table entries and 60,000 chunks
took 4.0 s to clean in a test build (1,150 million steps). Now one pass.
Check: `tests/memory.rs` cleans that movie and fails above 2 s (the old
code fails it with 3.97 s) and above 16 times its size in memory (9.5
times now: about 100 bytes of lists for each chunk, open).

Found in M1: the core sealed at about 22 MB/s and opened at about 40 MB/s
in WebAssembly (AES-GCM without the processor's AES instructions; the
core is also built for small size). For a 46 MB phone movie that was about
2 s of the sender's time. Measured apart for 64 MiB: the browser's AES-GCM
89 to 96 ms to seal and 69 to 71 ms to open, the browser's SHA-256 95 ms
(one call, not in parts), the core's SHA-256 in WebAssembly 270 to 300 ms.
After M2 the SHA-256 in the core is most of what is left (WebCrypto cannot
hash in parts, and the receiver needs that).

Checks added with M2: Kani proof `segments_hold_each_file_byte_once`
(blob.rs: each segment holds file bytes inside the file, then zeros; the
segments touch; first at 0, last at the end; 11 s; fails when `held` cuts
at the padded size); unit tests for the sealer's and checker's rules
(a nonce is given for one segment only, a wrong length is not taken, a
refusal is final); `seal.test.js` (each side opens the other's blob; a
changed bit, a swap, a cut, one segment more, another hash, key or size
are refused; after a refused segment the right ones fail too).

### Formats that had no rule (2026-12-11)

Before these rounds a WebP and a BMP were drawn again by the browser as a
JPEG of quality 0.85, at most 2,560 pixels long (lossy, and smaller in
pixels), and a GIF and an MP3 were sent with everything in them.

| round | change | size | sender | receiver | same picture or sound | peak memory | kept |
|---|---|---|---|---|---|---|---|
| M7 | WebP: the core makes the file again from its picture chunks, byte for byte (`VP8 `, `VP8L`, `ALPH`, colour profile, animation frames); EXIF, XMP, unknown chunks and bytes after the end are dropped; an orientation from 2 to 8 is written again as the only EXIF field | corpus: 19,288 to 15,770 (photo), 18,896 to 15,382 (drawing), 9,768 to 6,254 (animation). Phone size (3,992 x 2,992, 2.99 MB): 2,986,990 bytes sent; the old way sent 1,172,264 bytes of a 2,560 x 1,919 JPEG | 268 to 303 ms with its display copy of 278 kB (old way 275 to 279 ms, no display copy) | shows the display copy first, as for a JPEG | yes: every pixel (Pillow; Chromium); every frame, each frame's time and the loop count of an animation. Old way: no | core 1.00 x file | kept |
| M8 | GIF: the core keeps the header, colours, pictures, control blocks (time, transparent colour), the loop count and a colour profile; comments, text blocks, XMP and other application blocks, and bytes after the end are dropped | corpus animation: 44,218 to 40,844 | core step only (under 1 ms for 44 kB) | no change | yes: 4 of 4 frames, times, loop count 3 (Pillow; Chromium) | core 1.00 x file + 1 byte | kept |
| M9 | BMP and any other picture that the browser draws: sent as a PNG of the same size (was: JPEG 0.85, at most 2,560 long), then the PNG rule of round 4 | corpus: 9,270 to 7,782. Phone size (3,992 x 2,992, 35.8 MB BMP): 22,491,089 bytes (-37%); the old way sent 1,184,035 bytes, lossy and smaller in pixels | 863 to 873 ms with the display copy (old way 158 to 161 ms) | shows the display copy (279 kB) first | yes: every pixel as Chromium draws it. Old way: no | browser's drawing: one canvas of the picture | kept |
| M9b (measured, not kept) | the same as lossless WebP from the browser's canvas (quality 1) | 12,530,372 bytes (-65% of the BMP, -44% of the PNG) | encode alone 4,546 ms (PNG: 443 ms) | no change | yes | not measured | not kept: 4.1 s more on the sender, and Safari's canvas writes no WebP. On a 10 Mbit/s uplink the 10 MB less would win 8 s: a candidate for slow networks |
| M10 | MP3: the core keeps the sound frames, byte for byte, and nothing else: ID3v2 before the sound (text, cover picture), and ID3v1, APE, Lyrics3 and ID3v2 after it are dropped. Bytes that are no frame and no such tag: refused | corpus voice note: 7,539 to 4,466 | core step only | no change | yes: ffmpeg decodes the same samples and reads the same packets; Chromium decodes the same 44,100 samples | core 1.00 x file | kept |

How it is checked:

- `metadata/webp.rs`, `metadata/gif.rs`, `metadata/mp3.rs` (pure, in the
  purity lint). Each has a check written apart from it, on the rule only
  (`webp_clean`, `gif_clean`, `mp3_clean`), and tests: the exact bytes
  kept; every cut and a set of one-byte changes at every place is refused
  or gives a clean file that a second pass does not change; each thing
  the rule forbids fails the check.
- Fuzzer (`metadata` target): for any bytes, what each gives passes its
  check, is not longer than the file (GIF: one byte, the end byte) and a
  second pass gives the same bytes.
- `check.sh` on the corpus (6 new files with planted place, camera, names,
  a cover picture, tags and bytes after the end): exiftool finds no field
  outside the allowed ones, no planted word is in the bytes, Pillow gives
  the same frames, ffmpeg the same sound; controls fail on the originals,
  on a lossy copy and on a changed byte; sizes are in `sizes.json`.
- `browser/prepare.mjs` (new, in CI): the page's own `prepare` in
  Chromium. The file to send draws to the same pixels (WebP, BMP), decodes
  to the same frames, times and loop count (WebP and GIF animations) and
  to the same samples (MP3). Controls: a JPEG 0.9 copy, an animation less
  its last frame and the sound less one frame must differ.
- `tests/memory.rs`: one buffer of the file's size for each.

What is not done, and why:

- Orientation of a WebP: Chromium does not turn a WebP by its EXIF field
  (measured: 640 x 480 with orientation 6 draws 640 x 480). The field is
  kept, so each reader shows the file as it showed the picked one.
- The first frame of an MP3 can be the encoder's index of the file. It
  has the encoder's name and version (for example `LAME3.100`), no
  person's data. Players use it for the length and for jumps: it stays.
- A GIF's picture data and a WebP's coded data are not decoded: bytes
  that a decoder skips inside them stay.
- A colour profile stays byte for byte (it has a creation time): the same
  open point as for JPEG (review D7).
- PDF: done in M13 (below). Office files still go with their metadata.
- An animation gets no preview and no still display copy (as a GIF
  before).
- These rounds were not run through the real app between two browsers:
  the way from `prepare` to the receiver is the one of JPEG and PNG.

### The 500 MB movie, and what the sender holds (2026-12-11)

The approved limit for a movie is 500 MB; the page and the server stopped
at 100 MB. Before the limit could go up, the page had to hold a 500 MB
movie on both sides. Movie for these rounds: 484,249,403 bytes, 264 s,
1,080 lines, H.264 at 14.5 Mbit/s. All browser runs: headless Chromium,
software only, on the cloud box (no graphics card).

| round | change | size | sender | receiver | same picture or sound | peak memory | kept |
|---|---|---|---|---|---|---|---|
| M11 | The display copy's frames are made smaller from their own planes (area filter in `scale.js`, given to Mediabunny as its frame step) and no longer drawn on a canvas | copy: no change in rate (2 Mbit/s) | copy of a 30 s movie made in 3,445 ms (was 3,373); noise clip 8,204 (was 8,466); 4K 6,647 (was 6,269) | no change | the copy is the named lossy exception. SSIM of the copy's luma to the source at the copy's size: 0.831 (was 0.809), noise 0.9758 (was 0.9753), 4K 0.808 (was 0.788). Turned movies (90, 180, 270): same way up as before | copy worker's process, 1,080 lines: 682 to 176 MiB; noise 737 to 229; 4K 804 to 293; turned 682 to 684 before, 202 to 211 now | kept |
| M12 (measured, not kept) | Empty each array of bytes when its use ends (`transfer(0)`): the worker's read, plain and sealed bytes, and the page's segment after its PUT | no change | no change (12.1 to 12.3 s for the 484 MB movie's two sealings with no network) | not measured | not touched | page's process during the original's upload (`bench/upload.mjs`): 373 to 389 MiB before; worker only: 373 to 385; worker and page: 625 to 633, and growing by 1.04 MiB for each MiB sent | not kept |
| limit | Movies up to 500 MB (page `MAX_MOVIE_BYTES`, server `max_file_bytes`); other files stay at 100 MB. A movie over 100 MB goes only the way that never holds it whole: seal worker, a first frame and a display copy. Else it is refused (`too_large`) | - | 484 MB, no network limit: whole on the receiver about 49 s after the pick; display copy done at 91 s; 0 stalls | as left | original: byte-identical samples (M4's rule) | see below | kept |

What M12 shows: the browser frees an array of bytes when it next collects,
and it decides when to collect from the bytes it counts. An emptied array
is no longer counted, but the browser's own request still holds the body
of the PUT until a collection. So the page collected never, and grew
without end. With no emptying the page goes up and down between 170 and
390 MiB. The round is out of the code; `upload.mjs MOVIE ASSETS release`
shows it again.

What the two sides hold for the 484 MB movie:

| what | MiB | how measured |
|---|---|---|
| sender, page's process, original's upload only | 373 to 389 | `bench/upload.mjs`: the real seal worker, no test driver, PUT to a local sink |
| sender, copy worker | 176 to 293 | the worker alone (M11 row) |
| sender, all processes, real app under Playwright | 1,607 to 1,634 (page's process 1,064 to 1,089, browser's main process 490 to 492) | `bench/video.js --memory` |
| receiver, all processes, real app under Playwright | 543 to 558 (page's process 482 to 485) | the same |

The real-app number for the sender is too high, and by how much is known
only in part. A browser that Playwright drives keeps request bodies for
the driver: a bare page that PUTs 1 MiB bodies holds 290 MiB more under
Playwright than alone (alone: flat at 125 to 170 MiB). A forced collection
on the page does not lower the 1,064. The browser's main process holds the
sender's kept copy of the movie as a Blob (490 MiB; 19 MiB with no kept
copy at 165 MB).

Defects found by the peer review of 2026-12-11, fixed the same day:

| defect | what was wrong | fix | check that fails if it comes back |
|---|---|---|---|
| R1 | M9 was not lossless for a BMP with see-through pixels: the canvas keeps colours times alpha. 3,041 of 4,096 pixels of `bmp-alpha.bmp` differ (Pillow). CI compared the browser with itself and saw nothing | a BMP with 32 bits for each pixel goes as it is (a BMP has no place for a camera or a place); receivers show its display copy | `browser/prepare.mjs`: the sent bytes are the picked bytes; every still picture is also read by Pillow; control: Pillow must see the 3,041 pixels in a PNG from the canvas. `attachments.test.js` |
| R2 | `mp3` refused files that every player plays: a last frame cut by the end of the file, zero bytes before the sound or after it | zeros between tags are dropped; a cut last frame stays byte for byte; the walk back over the tags tries each tag that fits (an APE tag's name has `TAG` in it, which read as an ID3v1 tag once zeros came after) | unit tests in `mp3.rs`; the review's three files give the same decoded packets (ffmpeg). With zeros before the sound ffmpeg does not find the encoder's index, so it plays 1,105 samples more at the start of the picked file: the cleaned file plays as the encoder meant |
| R3 | an unfinished file on the disk stayed for ever when the tab closed | at start, each `.part` file older than a day is removed | `fetch_file.test.js` |
| limit test | `blobs_test.exs` passed with any limit over 500 MB | the test names the exact largest size | the test |

Still open from the review: the device never deletes files it kept. A
colour profile passes byte for byte: Z's decision of 2026-12-11 is that
the colour profile and the MP3 encoder frame stay, as the two named
exceptions.

### Planted faults (loop of 2026-12-11)

Z, 2026-12-11: the earlier rounds made claims that their checks did not
prove, and this loop must close those gaps. The method: each claim is in
`verification/claims/ledger.toml` with a check and one or more planted
faults (a change to the app's code that makes the claim false).
`verification/claims/run.py` runs the check on the code as it is (must
pass) and with each fault planted (must fail, with the named words in the
output). CI runs it in the job that has the tools.

Round 1, limits and old unfinished files. Faults planted against the
checks as they were at 59be250:

| claim | planted fault | checks before | checks now |
|---|---|---|---|
| the page refuses a movie over 500 MB | the movie limit is 5 GB | NOT SEEN (the test used the code's `MAX_MOVIE_BYTES`) | seen |
| the server takes the largest size | the largest size itself is refused | NOT SEEN (no test made a blob of that size) | seen |
| the server holds a family to 5 GB | the family limit is 50 GB | NOT SEEN (the test always set its own limit of 300 bytes) | seen |
| the page removes old unfinished downloads at start | the page never runs the removal | NOT SEEN (the test called the removal itself) | seen |
| 7 more edges of the same limits | limit itself refused, one byte over taken, 1 GB for other files, a year for unfinished files | 6 seen, 1 not tested | seen |

The limits are now in `verification/media/limits.json`; the tests of the
page and of the server read them from there.

Round 2, see-through pictures. The fix for R1 above was for a BMP with
32 bits for each pixel only, and it sent the file as it was. Two probes
with files that were not in the corpus:

| probe | result at 59be250 | now |
|---|---|---|
| an ICO with see-through pixels (64 x 64, alphas 3 to 255), sent file read by Pillow | 3,068 of 4,096 pixels differ (the browser against itself: same) | same pixels |
| the BMP of R1 with planted words after its pixels | sent with the words (`PLANTED`, `Tokyo`, `35.6586`, `iPhone`) | PNG, 440 bytes, no words |

Now there is one rule for every picture that is drawn again: when a pixel
is not opaque (`draw.seeThrough`), the page reads the pixels with alpha
apart (a WebGL texture from `createImageBitmap` with
`premultiplyAlpha: "none"`) and writes the PNG itself (`js/png.js`: IHDR,
IDAT, IEND only). A browser that cannot read them so does not send the
picture. The rule for the 32-bit BMP is gone, and no picture goes as it
is. Measured in the cloud Chromium (software graphics): `bmp-alpha.bmp`
and `ico-alpha.ico` both give Pillow the same 4,096 pixels; a noise ICO
(every colour and alpha random) too. Controls in the ledger: the picture
through the canvas, and the pixels read multiplied by alpha, must both
make Pillow see other pixels (seen: 3,041 and more of 4,096).

Round 3, the two named exceptions. Z's decision of 2026-12-11: the
colour profile and the MP3 encoder frame stay; a check must fail on any
other leftover. `check.py` reads the fields that exiftool knows, so it
cannot see a leftover that exiftool does not name. `blind.py` (run by
`check.sh`) does not read fields: it makes a second file with other
metadata (exiftool; for MP3, ffmpeg's copy with other tags and without
the encoder frame), cleans both, and compares the bytes.

| corpus file | result | measured |
|---|---|---|
| 3 JPEG, PNG, 2 WebP, GIF, 2 movies | pass | the same bytes with other metadata (35,213 to 328,744 bytes) |
| `jpeg-progressive.jpg`, `webp-moving.webp` | pass | the colour profile is the same 588 bytes before and after |
| `mp3-voice.mp3` | pass | the same 4,284 sound bytes; one frame of 182 bytes at the start differs, and it is the encoder frame (`Info`, `Lavc60.31`) |
| `photo-phone.heic` | open | 3,493 of 36,846 bytes are zeros in the place of the metadata; with other metadata the file is 152 bytes longer and 6 size bytes differ: the length of the metadata can be read from the sent file |
| `webp-photo.webp`, `movie-pieces.mp4` | skip | exiftool cannot write them (bytes after the end; a movie in pieces) |
| 3 real phone HEIC photos (1.2 to 3.0 MB) | open | 7,194 or 7,195 bytes of zeros; with other metadata +317 bytes, and 76 to 114 bytes of the table of places differ, nothing more |
| 4 real JPEG photos | pass | the same bytes with other metadata |

Controls in the ledger (each makes `blind.py` fail): a WebP that keeps its
XMP chunk, a JPEG that keeps its comments, an MP3 that keeps the tag after
its sound, and a copy of the MP3 that also has an encoder frame.

What this round does not show: metadata in a place that exiftool does not
write is not changed in the second file, so `blind.py` does not see it
(`check.py`'s planted words and the fuzz target cover other places). Kept
by earlier rules, and so the same in both files: the orientation, the
JPEG's dots per inch (JFIF), and the Adobe colour flag.

Round 4, memory of the code the page runs. The `seal` and `open` rows of
`tests/memory.rs` measure the core's own cipher; the page has not sealed
with it since M2. The rows now say so. The page's own way (`seal.js`
`sealFile`) has its check: `bench/seal_memory.mjs` runs it in Node on a
64 MiB and a 128 MiB file, each in its own process, and divides the growth
of the most memory by the growth of the file.

| run | max RSS, 64 MiB file | max RSS, 128 MiB file | multiple of the file | limit |
|---|---|---|---|---|
| 1 | 209 MiB | 338 MiB | 2.03 | 2.2 |
| 2 | 208 MiB | 336 MiB | 2.00 | 2.2 |
| 3 | 210 MiB | 337 MiB | 1.99 | 2.2 |
| control: a third copy of the file is held | | | over the limit (seen) | |
| control: each sealed segment is kept a second time | | | over the limit (seen) | |

This is Node's memory, not a browser's: the page's JavaScript and the core
are the same files, the AES-GCM is Node's. The picked file itself (one
more time the file in a browser) is not in this number.

Round 5, mutation run on the Rust cleaners. cargo-mutants 27.1.0 makes
each small change it knows in `metadata.rs` and `metadata/*.rs` and runs
the unit tests of `metadata`. No workflow ran it before.

| file | changes | caught | missed at 59be250 | missed now |
|---|---|---|---|---|
| `metadata.rs` (JPEG, PNG, HEIF) | 193 | 149 | 40 | 40 |
| `metadata/mp3.rs` | 113 | 101 (and 4 that never end: a test stops them) | 14 | 8 |
| `metadata/webp.rs` | 109 | 98 | 11 | 11 |
| `metadata/gif.rs` | 54 | 50 | 4 | 4 |
| all | 469 | 398 | 69 | 63 |

The numbers for each file are from one run for each file. The run of all
files at once (`mutants.sh`, 13 minutes on 4 cores) gave 397 caught, 63
missed, 5 that do not build and 4 that never end.

What the 14 of the MP3 cleaner showed: 6 rows of the frame length rules
(MPEG 1 layer I and II, MPEG 2 and 2.5 sample rates) could be deleted and
every check passed, because the corpus has one MP3 and the unit test had
7 headers. Two new checks:

- a unit test of all 756 headers that give a length, with the bit rates
  and formulas typed again from the standard: the 6 are caught;
- `mp3_matrix.py` (run by `check.sh`): ffmpeg makes 198 files (layer III
  at 9 sample rates, layer II at 6, every bit rate), the cleaner must take
  each one, and ffmpeg must decode the same sound from the cleaned file.
  198 of 198 pass. Controls in the ledger: without the MPEG 2.5 sample
  rates, and with layer II read by layer III's bit rates, the check fails.

Of the 63 still missed, 17 are in the checks of the cleaners' own output
(`clean_parts`, `webp_clean`, `frame_clean`, `gif_clean`, `mp3_clean`).
The fuzz target trusts these checks: a weaker one would pass the fuzzer.
They are the first candidates for the next round. 11 are in the reading of
a HEIF file's item places and box sizes (`locations`, `boxes`, `u64_be`,
`read_n`); a few are changes with no effect (`|` to `^` on bits that do
not meet). `verification/media/mutants.sh` runs the whole thing and
compares with `mutants.json`: more missed fails, and fewer missed fails
until the smaller number is written there. CI job "Mutation run on the
metadata cleaners" (fuzz.yml), when a cleaner changes.

Rounds 6 and 7 (2026-12-12), the 63 missed changes. For each one: a new
test that fails with the change, or the code that made the change have no
effect was removed.

| file | changes | missed before | missed now |
|---|---|---|---|
| `metadata.rs` (JPEG, PNG, HEIF) | 181 | 40 | 0 |
| `metadata/mp3.rs` | 95 | 8 | 0 |
| `metadata/webp.rs` | 106 | 11 | 0 |
| `metadata/gif.rs` | 51 | 4 | 0 |
| all (`mutants.sh`, 9 minutes) | 433 | 63 | 0 |

Of the 433: 427 caught, 4 that never end (all in the MP3 cleaner; the
60-second limit stops them) and 2 that do not build. There are 36 fewer
changes than in round 5 because code was removed.

- Round 6, the 17 in the checks of the cleaners' own output. What each
  check did not look at, and now has a test for: `jpeg_clean` took a JFIF
  block that was not the first part, a first block of the JFIF length with
  another name, an orientation block with another byte before or after the
  value, and an EXIF block of another kind with a good value at the same
  place. `webp_clean` took a file with only one of the two names of the
  header, a wrong byte after an odd length of 5, a first chunk that was not
  `VP8X`, a `VP8X` of another length, the EXIF flag without the chunk, two
  EXIF chunks without the flag, an orientation chunk with one other byte,
  and a frame with a chunk that is not a picture (the old test's frame
  failed on its flags first). `gif_clean` took another application's
  extension that had the form of a loop count. In `mp3_clean` the test
  `length > 0` could not be false: removed.
- Round 7, the 46 in the readers. HEIF: one test makes 72 files (index
  versions 0, 1, 2; item entries of version 2 and 3; places of 4 and 8
  bytes with a base; an extent index; metadata in `idat` or in `mdat`;
  `mdat` with a 64-bit size; the picture directly after the metadata) and
  needs that only the metadata bytes change. Before, the unit tests had
  one form (version 1, 4 bytes, `mdat`), so version 0 and 2, 8-byte
  places, version 3 entries and `idat` could be read wrong and no test saw
  it. New refusals with a test: index version 3, entry versions 1 and 4,
  a box shorter than its header, metadata that starts in `idat` and ends
  after it. JPEG: fill bytes, a part of length 2, a second JFIF or EXIF
  block, a field of the same type before the orientation, a marker that
  starts no part, tables and a scan with no frame, a frame with no scan.
  GIF, MP3, WebP: another application with the form of a loop count is
  dropped; one whole frame is sound; a tag of more than 127 bytes with a
  footer after the sound is dropped; the first of two EXIF chunks counts.
- Code with no effect, removed: the test of a block's end against the
  file's end in the GIF reader (the next read fails the same way); bit
  rate index 0 and 15 in the MP3 frame length (the table has no such
  row); `|` on bits that do not meet (WebP flags, EXIF and ID3 numbers:
  now a number, `from_be_bytes`, and one function for the ID3 size that
  refuses a high bit in the footer too); `HEAD_ROOM` is the number 56 and
  a test makes the sum.

`mutants.json` now says 0 for each file: a new change that no test sees
fails the CI job.

Round 8 (2026-12-12), the zeros in a cleaned HEIC. Until now `heif`
filled the data of each metadata item with zeros, in place. The file kept
its length, so the number of zeros told how long the EXIF and XMP were
(with a place or without one), and the entries of the removed items
stayed in the lists. The probe before the change, on the corpus HEIC with
text planted in three more places:

| planted text | cleaner before | cleaner now |
|---|---|---|
| in a `free` box after `mdat` | stays in the sent file | the box is dropped; the file is the same bytes as the clean corpus file |
| in a `uuid` box at the top | stays in the sent file | file refused |
| in a box of `meta` that the cleaner does not know (`udta`) | stays in the sent file | file refused |
| a moving AVIF (it has a movie track, `moov`, that the cleaner never read) | sent with the track as it is | file refused |

`heif` (now in `metadata/heif.rs`) makes a new file: `ftyp`, `meta` and
the data of the items that are not metadata. It drops each metadata item
with its entry, its place, its references and its data, every byte of
`mdat` and `idat` that no kept item has, and `free` boxes; it writes the
places of the kept items again. It refuses a top box that is not `ftyp`,
`meta`, `mdat` or `free`, a box of `meta` it does not know, and a file in
which something kept names a metadata item. `heif_clean` is the check on
its output, written apart (it found two faults of the first version of the
new cleaner: a kept reference from an item that is not in the list, and
bits of the method field that are not used).

| claim | check | control | result |
|---|---|---|---|
| the result does not depend on the metadata | `blind.py`: exiftool writes other metadata, both files are cleaned, same bytes (the HEIC exception is removed from the script) | ledger `metadata-blind`: XMP type taken off the list of metadata types; the bytes after the picture not dropped: both seen | corpus HEIC 36,846 to 33,214 bytes, same with other metadata; real HEIC 1 to 3: 2,994,255, 2,539,880 and 1,148,651 bytes, same with other metadata |
| a photo with its phone EXIF only, and the same photo with a Nikon's EXIF and XMP added, give the same file | `cmp` of the two cleaned files (real photo 1) | none in CI (the source photo is not in the real set as a case): measured by hand | same 2,994,255 bytes |
| the picture is the same | `check.py` R3: Pillow decodes both, pixels equal | a lossy copy is refused | pass for the corpus HEIC and 3 real HEIC (12, 7.4 and 12 megapixels, 36 to 55 picture items each) |
| the result is the file that never had the metadata | unit test: 144 forms of the index (as round 7, and `mdat` before or after `meta`), each built two times by the test, with and without metadata, references and `free` boxes; `heif(with)` must be `without`, byte for byte | mutation run | 144 of 144 |
| each refusal | unit tests: 5 groups (boxes, places, names of a metadata item, box sizes, every cut and one-byte change) | mutation run: 156 changes to `heif.rs`, first run 6 missed, now 0 | 498 changes in all cleaners: 489 caught, 4 never end, 5 do not build, 0 missed |

What this changes for a person: a HEIC or AVIF with a box the cleaner does
not know is refused (before: sent with that box). A moving AVIF or a HEIC
picture sequence is refused, because its movie track was never cleaned; to
send them, the track must go through the movie cleaner (not done).

Open after round 8:

- The time grows with the square of the number of items. Measured (debug
  build): 2,000 items 0.1 s, 8,000 items 1.6 s, 32,000 items (1.4 MB)
  26 s. Real photos have 38 to 57 items. The old cleaner had loops of the
  same kind. A file made to be slow can hold the sender's own tab.
- Text that stays in a kept part: the name of an item (`infe`), the name
  of the handler (`hdlr`), and properties (`iprp`, for example a `udes`
  description) are copied as they are. The blind check does not see them:
  exiftool does not write them.
- The fuzz target now needs `heif_clean` of each result; it ran in CI
  only, not here (no nightly toolchain in this container).

Not known: whether a graphics card gives the same bytes as the software
path (to run on the Mac and a phone). A noise PNG inside an ICO came out
18 bytes larger than the ICO (14,684 against 14,666): the writer has no
size ratchet yet. The largest side is the browser's `MAX_TEXTURE_SIZE`;
a larger see-through picture is refused.

Not done, and what follows:

- No run on a real phone or on the Mac. The cloud browser has no graphics
  card and never feels short of memory, so it collects late. M11 reads
  each frame back from the decoder (`copyTo`); with a hardware decoder
  that cost is not measured.
- The sender's kept copy should go to a file on the disk (as the
  receiver's in M6), not into a Blob: next candidate.
- `photo.js` in CI does not make a copy smaller (its movies are 360 lines
  high), so M11 is covered by `scale.test.js` (weights sum to 256, exact
  values, turns, both plane layouts) and by the bench only.
- The server's side of the limit: `blobs_test.exs` (the largest sealed
  size takes a 500 MB file with its padding; one byte more is refused).
  The family limit stays 5 GB of sealed bytes: about nine such movies.

### PDF without its metadata and old versions (M13, 2026-12-11)

Z's choice of 2026-12-11: a Rust PDF library in a worker, not a parser in
the pure core. The library is lopdf 0.48.0 (MIT). `backend/infra/pdf` is
its own crate and its own WebAssembly module (1,122,326 bytes, loaded
when the first PDF is picked), and runs in its own worker
(`/js/pdf/worker.js`): bad bytes that stop it do not touch the client
core. `cargo deny` lets only this crate use lopdf.

Before this round a PDF went as it was: title, author, program, dates,
XMP, each earlier saved version, and the EXIF of each photo inside.

| round | change | size | sender | receiver | same document | peak memory | kept |
|---|---|---|---|---|---|---|---|
| M13 | PDF: read to its newest version and written again from the objects that this version uses. Gone: document information and identifier, XMP streams, program-private data, dates, the author and time of notes, old versions, and EXIF, XMP, Photoshop data, comments and bytes after the end of each camera JPEG inside (coded picture byte for byte). Written with packed object tables | corpus: 93,306 to 73,218 (report with a photo, a note, a form field, an attached file and one old version), 88,857 to 73,237 (the same report saved the compact way). 1,021 real PDFs: 137,383,347 to 119,542,604 bytes (-13.0%); 15 of them grow, by at most 34 bytes (and one file with Brotli streams, which no tool here reads back to compare, by 2,605). A scan of 18 photo pages, 90,659,509 bytes: 90,652,191 (only its metadata goes; the photos are not coded again) | module step in WebAssembly: 9 to 15 ms for the 93 kB report, 77 ms for 8.1 MB, 315 to 358 ms for the 90.7 MB scan; real set (native): median under 1 ms, slowest 1,450 ms | no change | every page of the corpus files draws to the same pixels at 100 dots an inch (poppler), same text, same attached file, same form field and note text. Real set: of 1,021 cleaned files, 1,014 draw the same (first 5 pages, 50 dots an inch), 0 draw differently, 0 lose or gain a page, 7 cannot be compared (poppler does not draw the picked file, or draws it differently each time); text the same in 1,020 (the other one is the Brotli file: poppler reads no text from the picked file) | WebAssembly memory 2.02 x the file (175 MiB for the 90.7 MB scan); first version of the round 5.52 x (477 MiB) | kept |

What is not cleaned, by name:

- A PDF with a password or other protection (26 of the 1,127 real
  files) cannot be read without the password. It goes as it is, with its
  metadata. The same for a PDF that only an owner password protects (it
  opens without a password): not opened and written again here.
- A PDF with a digital signature (6 of 1,127) goes as it is: any change
  breaks the signature.
- A PDF that the library does not read whole is refused (74 of 1,127:
  the person sees "cannot be prepared"). The set is the test files of
  pdf.js, many made to break readers; a normal office PDF is read. The
  first version of this round let the library repair damaged files: 7 of
  them lost pages or page content with no word (one went from 1.15 MB to
  342 kB). Now the file must be read with no repair, every object that
  its table names must be there, every stream must have the length it
  says, and no object may point at nothing. Else: refused.
- JPEG 2000 and other pictures inside a PDF are not opened: metadata
  inside them stays. Text that the person wrote on a page stays, and so
  does the name inside an attached file. A form field keeps its name.
- Colour profiles stay byte for byte (as for a JPEG).

One more thing goes that the rule did not name at first: what the file's
trailer holds beside the document itself. LibreOffice can put the whole
source document into the PDF there ("hybrid PDF": 410 kB of the 918 kB
of one real file, with the source's own metadata). It draws nothing. The
written file keeps only the document's root, so that copy is gone, and
LibreOffice can no longer open such a PDF for editing.

How it is checked:

- `pdf/src/lib.rs` `problems`: reads a file and names each thing the rule
  forbids. 7 unit tests; one changes a clean file in 10 ways (among them
  Info, XMP, a date, a note's time and author, an unused object, a JPEG
  part) and each must be named.
- `verification/media/pdf_check.py` (in `check.sh`, in CI), written apart
  from the module, with other tools: exiftool must name no field outside
  a short list (version, page count, page layout, language); the planted
  words must not be in the bytes, in the bytes that qpdf opens, or in any
  picture that poppler takes out; every page must draw to the same pixels
  and give the same text; the attached file must be the same bytes.
  Controls: the picked files must fail the first part, and a file with a
  changed page must fail the second.
- `browser/prepare.mjs` (in CI): Chromium's page gives the corpus PDF to
  its worker and gets the bytes that the module writes; a locked and a
  signed PDF come back byte for byte.
- Fuzz target `pdf` (nightly, and on each change of the crate): any
  bytes; a written file must pass `problems` and must not change on a
  second pass. It found four defects in this round, each now a test:
  1. A clean file with the word `/Encrypt` inside a stream near its end
     was named locked on a second pass (a search in the bytes). Now the
     library's view says if a file that it read is locked.
  2. A metadata stream under a changed name (`Metada|a`) was taken out
     but still pointed at: the written file did not pass the module's own
     reading. Now the stream is made empty, and goes only when nothing
     points at it.
  3. A note with a changed `Subtype` name kept its author and time. Now
     every object that a page lists as an annotation is cleaned, whatever
     it says it is.
  4. The document information under a changed name in the trailer
     (`Inf0`) stayed in the file, with the author. Now only the root
     stays in the trailer.
  The last run on the final code: 648,995 runs in 501 s, no finding.
- `verification/media/real/pdfs.py` (not in CI, about 15 minutes): the
  run over the 1,127 real files above. It found the loss on repaired
  files, and that the library writes its table of objects with no
  compression (one file of 65,000 objects grew from 1,535,205 to
  1,870,186 bytes; with the table packed it is 1,354,805).

Not done:

- No run through the real app between two browsers (the page step and
  the worker ran in Chromium with no server), and no phone.
- The page holds the picked PDF and the cleaned one (2 x the file), and
  the module 2 x in its worker, at the same time: about 4 x a 100 MB PDF
  at the peak. Not measured in a browser.
- Office files (Word, Excel, PowerPoint) still go with their metadata.
- A PDF gets no preview picture.
- No test holds the module's 2.02 x memory: the number is from one run
  by hand (Node, the module's own memory size after the call).

Next candidates, by what the numbers say:

1. Done for the sender's original in M4. Left: the receiver holds the
   whole original (the opened bytes, then the store, then the save link);
   the sender holds the display copy whole; a movie without a first frame
   and every photo still go the whole-file way.
2. Speed: hash each sealed segment with WebCrypto and put the SHA-256 of
   those hashes in the message (a format change): about 190 ms for 64 MiB.
3. Done in M3.
4. Spec gaps of the review: WebP, BMP, GIF and MP3 done in M7 to M10.
   PDF done in M13. Left: Office metadata, other sound files
   (WAV, FLAC, OGG go as they are), and M9b for slow networks. The video
   limit is 500 MB since 2026-12-11. Left from it: the sender's kept copy
   on the disk, and a run on a real phone.
5. A fragmented MP4 is refused (D2): clean it in the core instead.

## To run a round again

```bash
verification/media/real/fetch.sh /tmp/real            # the photos
verification/media/check.sh --set /tmp/real --limits verification/media/real/sizes.json
node verification/media/bench/packing.js /tmp/real/*.jpg        # needs the app on :8101
node verification/media/bench/display.js /tmp/real/*.jpg        # writes /tmp/r3/rows.json
python3 verification/media/bench/score.py /tmp/r3/rows.json DIR_OF_ORIGINALS
```

`bench/codecs.js` with `bench/codecs.html` runs the wasm encoders (AVIF,
MozJPEG, libwebp from jSquash, Apache-2.0). It needs `npm install
@jsquash/avif @jsquash/jpeg @jsquash/webp` in a folder that a static server
serves on :8200. None of them is in the app.
