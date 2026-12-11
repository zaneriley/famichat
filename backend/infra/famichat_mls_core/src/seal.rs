//! Seal and open one file (ATT-01, ATT-03): the cryptography on the layout
//! of `blob`.
//!
//! - `seal` makes a new random 32-byte key for each file. It takes no key,
//!   so no caller can seal two files with one key (an AES-GCM nonce must
//!   never repeat under one key).
//! - The SHA-256 of the whole blob goes into the message with the key.
//!   `open` checks it before it opens any segment. AES-GCM does not commit
//!   to a key, so a person who knows the key could make other bytes that
//!   open; the hash, signed inside the message, refuses them (red team R2).
//! - `open` gives the bytes of the file only when every segment opens at
//!   its place. The file size is in each segment's additional data, so a
//!   blob opens only as a file of the size that the message names.

//!
//! Two ways to do the AES-256-GCM of a segment, one set of rules:
//!
//! - `Sealer` and `Checker` hold the rules and no cipher: the key, which
//!   segment is next, its nonce and additional data, which file bytes and
//!   how many zero bytes it holds, and the SHA-256 of the blob. The host
//!   does the AES-GCM of each `Step` with its own code (in a browser:
//!   WebCrypto, which uses the processor's AES instructions; media round
//!   M2: 64 MiB sealed in 0.4 s, not 2.9 s). A nonce is given for the
//!   next segment only, and the key is made in `Sealer::new`, so the rule
//!   "one key, one file, each nonce once" stays in this module.
//! - `seal`, `open` and `Opener` do the same with the AES-GCM of this
//!   crate. `seal` and `Opener` run on `Sealer` and `Checker`, so both
//!   ways give the same bytes (the page's tests seal with one and open
//!   with the other).

#![deny(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic
)]

use aes_gcm::aead::{Aead, AeadInOut, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Key, Nonce, Tag};
use sha2::{Digest, Sha256};

use std::ops::Range;

use crate::blob::{layout, nonce, Layout, TAG};

/// One sealed file: what goes in the message (`key`, `sha256`, `size`) and
/// what goes to the server (`blob`).
#[derive(Clone, PartialEq, Eq)]
pub struct Sealed {
    /// The key of this file only.
    pub key: [u8; 32],
    /// The SHA-256 of `blob`.
    pub sha256: [u8; 32],
    /// The size of the file.
    pub size: u64,
    /// The bytes for the server: each segment and its tag, in order.
    pub blob: Vec<u8>,
}

impl std::fmt::Debug for Sealed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Sealed")
            .field("size", &self.size)
            .field("blob_len", &self.blob.len())
            .finish_non_exhaustive()
    }
}

/// The file, sealed with a new random key, or `None` when the random
/// source fails or the file is too large for the layout.
pub fn seal(file: &[u8]) -> Option<Sealed> {
    let mut key = [0_u8; 32];
    getrandom::fill(&mut key).ok()?;
    seal_with(key, file)
}

/// `seal` with a given key. Private: each key seals one file only.
fn seal_with(key: [u8; 32], file: &[u8]) -> Option<Sealed> {
    let size = u64::try_from(file.len()).ok()?;
    let mut sealer = Sealer::with_key(key, size)?;
    let cipher = Aes256Gcm::new(&Key::<Aes256Gcm>::from(key));
    let mut blob = Vec::with_capacity(usize::try_from(sealer.sealed_len()?).ok()?);
    while let Some(step) = sealer.step() {
        // The file bytes of this segment, then zero bytes up to its end,
        // are put in the blob and sealed there (no copy of the segment);
        // its tag follows.
        let at = blob.len();
        let from = usize::try_from(step.file.start).ok()?;
        let to = usize::try_from(step.file.end).ok()?;
        blob.extend_from_slice(file.get(from..to)?);
        blob.resize(
            blob.len().checked_add(usize::try_from(step.zeros).ok()?)?,
            0,
        );
        let tag = cipher
            .encrypt_inout_detached(
                &Nonce::from(step.nonce),
                &step.aad,
                blob.get_mut(at..)?.into(),
            )
            .ok()?;
        blob.extend_from_slice(&tag);
        if !sealer.sealed(blob.get(at..)?) {
            return None;
        }
    }
    let sha256 = sealer.finish()?;
    Some(Sealed {
        key,
        sha256,
        size,
        blob,
    })
}

/// One segment for the host to seal or open with AES-256-GCM.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Step {
    /// The nonce of this segment.
    pub nonce: [u8; 12],
    /// The additional data of this segment.
    pub aad: [u8; 9],
    /// The file bytes that this segment holds (empty when it is all
    /// padding).
    pub file: Range<u64>,
    /// The zero bytes after them: sealed with them, cut off when opened.
    pub zeros: u64,
}

fn step_of(l: &Layout, i: u32) -> Option<Step> {
    let (file, zeros) = l.held(i)?;
    Some(Step {
        nonce: nonce(i),
        aad: l.aad(),
        file,
        zeros,
    })
}

/// The rules of sealing one file, without the cipher (see the module
/// documentation): for each segment in order, `step` says what to seal and
/// `sealed` takes the result.
pub struct Sealer {
    key: [u8; 32],
    layout: Layout,
    hasher: Sha256,
    next: u32,
    /// The tag of each sealed segment (16 bytes for each MiB of the file).
    tags: Vec<[u8; TAG_LEN]>,
}

const TAG_LEN: usize = 16;

/// The tag of a sealed segment: its last 16 bytes.
fn tag_of(segment: &[u8]) -> Option<[u8; TAG_LEN]> {
    segment.last_chunk::<TAG_LEN>().copied()
}

impl Sealer {
    /// A sealer for a file of `size` bytes, with a new random key, or
    /// `None` when the random source fails or the size has no layout.
    pub fn new(size: u64) -> Option<Self> {
        let mut key = [0_u8; 32];
        getrandom::fill(&mut key).ok()?;
        Self::with_key(key, size)
    }

    fn with_key(key: [u8; 32], size: u64) -> Option<Self> {
        Some(Self {
            key,
            layout: layout(size)?,
            hasher: Sha256::new(),
            next: 0,
            tags: Vec::new(),
        })
    }

    /// The key of this file only.
    pub fn key(&self) -> &[u8; 32] {
        &self.key
    }

    /// The length of the whole blob.
    pub fn sealed_len(&self) -> Option<u64> {
        self.layout.sealed_len()
    }

    /// The next segment to seal, or `None` when every segment is sealed.
    /// It is the same segment until `sealed` takes its result.
    pub fn step(&self) -> Option<Step> {
        step_of(&self.layout, self.next)
    }

    /// Takes the sealed bytes of the segment that `step` gave (the sealed
    /// file bytes and zeros, then the tag). False when they do not have
    /// that segment's length; nothing changes then.
    pub fn sealed(&mut self, segment: &[u8]) -> bool {
        let Some(range) = self.layout.sealed_range(self.next) else {
            return false;
        };
        let Some(next) = self.next.checked_add(1) else {
            return false;
        };
        if u64::try_from(segment.len()).ok() != range.end.checked_sub(range.start) {
            return false;
        }
        let Some(tag) = tag_of(segment) else {
            return false;
        };
        self.hasher.update(segment);
        self.tags.push(tag);
        self.next = next;
        true
    }

    /// The SHA-256 of the blob, or `None` when a segment is not sealed
    /// yet.
    pub fn finish(self) -> Option<[u8; 32]> {
        self.repeat().map(|(sha256, _)| sha256)
    }

    /// The SHA-256 of the blob, and the rules to seal the same file a
    /// second time (see `Repeat`), or `None` when a segment is not sealed
    /// yet.
    pub fn repeat(self) -> Option<([u8; 32], Repeat)> {
        (self.next == self.layout.count).then(|| {
            let repeat = Repeat {
                layout: self.layout,
                tags: self.tags,
                next: 0,
                refused: false,
            };
            (self.hasher.finalize().into(), repeat)
        })
    }
}

/// The rules of sealing a file a second time (media round M4). A sender
/// that does not hold the file seals it twice with one key: first for the
/// SHA-256 that goes in the message, then segment by segment for the
/// upload. A nonce must never seal two different texts, so a segment of
/// the second time may leave the device only when `same` says that it is
/// the segment of the first time (a file that changed on the disk between
/// the two is refused here, not sent).
///
/// `same` compares the tags. The tag of AES-GCM is a keyed check of the
/// sealed bytes under the same key, nonce and additional data: equal
/// texts give equal sealed bytes and tags, and different sealed bytes
/// give the same tag with a chance of about 2^-100 for a segment of
/// 1 MiB.
pub struct Repeat {
    layout: Layout,
    tags: Vec<[u8; TAG_LEN]>,
    next: u32,
    refused: bool,
}

impl Repeat {
    /// The next segment to seal again, or `None` after the last one or
    /// after a segment that was not the same.
    pub fn step(&self) -> Option<Step> {
        if self.refused {
            return None;
        }
        step_of(&self.layout, self.next)
    }

    /// True when `segment` has the length and the tag of this segment's
    /// first sealing; the next segment is then due. After false, there
    /// are no more steps.
    pub fn same(&mut self, segment: &[u8]) -> bool {
        let range = self.layout.sealed_range(self.next);
        let len = range.and_then(|r| r.end.checked_sub(r.start));
        let first = usize::try_from(self.next)
            .ok()
            .and_then(|i| self.tags.get(i));
        let same = !self.refused
            && first.is_some()
            && len.is_some()
            && u64::try_from(segment.len()).ok() == len
            && tag_of(segment).as_ref() == first;
        if same {
            self.next = self.next.saturating_add(1);
        } else {
            self.refused = true;
        }
        same
    }

    /// True when every segment was sealed again and was the same.
    pub fn done(&self) -> bool {
        !self.refused && self.next == self.layout.count
    }
}

/// The rules of opening one blob as its segments come, without the cipher
/// (see the module documentation): `push` takes the next sealed segment
/// and says how to open it; `finish` checks the SHA-256 of the whole blob.
/// Until `finish` gives true, the bytes are only as sure as one segment's
/// tag (Z decision DV2: a player may show them, and stops when `finish`
/// fails).
pub struct Checker {
    layout: Layout,
    sha256: [u8; 32],
    hasher: Sha256,
    next: u32,
}

impl Checker {
    /// A checker for the blob that a message names, or `None` for a size
    /// that has no layout.
    pub fn new(sha256: &[u8; 32], size: u64) -> Option<Self> {
        Some(Self {
            layout: layout(size)?,
            sha256: *sha256,
            hasher: Sha256::new(),
            next: 0,
        })
    }

    /// Takes the next sealed segment and says how to open it: its nonce
    /// and additional data, and how many of the opened bytes are file
    /// bytes. `None` when the segment has the wrong length or the blob has
    /// no more segments; after a `None`, every push and `finish` fail.
    pub fn push(&mut self, segment: &[u8]) -> Option<Step> {
        let step = self.check(segment);
        if step.is_none() {
            self.refuse();
        }
        step
    }

    fn check(&mut self, segment: &[u8]) -> Option<Step> {
        let sealed = self.layout.sealed_range(self.next)?;
        if u64::try_from(segment.len()).ok()? != sealed.end.checked_sub(sealed.start)? {
            return None;
        }
        let step = step_of(&self.layout, self.next)?;
        self.hasher.update(segment);
        self.next = self.next.checked_add(1)?;
        Some(step)
    }

    /// The host could not open the segment that `push` took: every later
    /// push and `finish` fail.
    pub fn refuse(&mut self) {
        self.next = u32::MAX;
    }

    /// True when every segment was pushed and the whole blob has the
    /// SHA-256 that the message names.
    pub fn finish(self) -> bool {
        let digest: [u8; 32] = self.hasher.finalize().into();
        self.next == self.layout.count && digest == self.sha256
    }
}

/// The file in `blob`, or `None` when the blob is not the one that the
/// message names: another hash, another length or size, or a segment that
/// does not open at its place.
pub fn open(key: &[u8; 32], sha256: &[u8; 32], size: u64, blob: &[u8]) -> Option<Vec<u8>> {
    let l = layout(size)?;
    if u64::try_from(blob.len()).ok()? != l.sealed_len()? {
        return None;
    }
    let digest: [u8; 32] = Sha256::digest(blob).into();
    if &digest != sha256 {
        return None;
    }
    let cipher = Aes256Gcm::new(&Key::<Aes256Gcm>::from(*key));
    let mut file = Vec::with_capacity(usize::try_from(l.padded).ok()?);
    for i in 0..l.count {
        let range = l.sealed_range(i)?;
        let segment =
            blob.get(usize::try_from(range.start).ok()?..usize::try_from(range.end).ok()?)?;
        // The segment is opened where it stays in the file (no copy). A
        // segment that does not open gives no file at all.
        let (sealed, tag) =
            segment.split_at_checked(segment.len().checked_sub(usize::try_from(TAG).ok()?)?)?;
        let at = file.len();
        file.extend_from_slice(sealed);
        cipher
            .decrypt_inout_detached(
                &Nonce::from(nonce(i)),
                &l.aad(),
                file.get_mut(at..)?.into(),
                &Tag::try_from(tag).ok()?,
            )
            .ok()?;
    }
    file.truncate(usize::try_from(size).ok()?);
    Some(file)
}

/// Opens a blob one segment at a time, in order, as the segments come
/// (video loop V3: the receiver downloads while the sender uploads). Each
/// segment is checked by AES-GCM at its place when it is pushed; the
/// SHA-256 of the whole blob is checked by `finish`. Until `finish` gives
/// true, the bytes are only as sure as one segment's tag (Z decision DV2:
/// a player may show them, and stops when `finish` fails).
pub struct Opener {
    cipher: Aes256Gcm,
    checker: Checker,
}

impl Opener {
    /// An opener for the blob that a message names, or `None` for a size
    /// that has no layout.
    pub fn new(key: &[u8; 32], sha256: &[u8; 32], size: u64) -> Option<Self> {
        Some(Self {
            cipher: Aes256Gcm::new(&Key::<Aes256Gcm>::from(*key)),
            checker: Checker::new(sha256, size)?,
        })
    }

    /// The file bytes of the next segment (the padding cut off the last),
    /// or `None` when it has the wrong length, does not open at its place,
    /// or the blob has no more segments. After a `None`, every push and
    /// `finish` fail.
    pub fn push(&mut self, segment: &[u8]) -> Option<Vec<u8>> {
        let step = self.checker.push(segment)?;
        let opened = self.cipher.decrypt(
            &Nonce::from(step.nonce),
            Payload {
                msg: segment,
                aad: &step.aad,
            },
        );
        let Ok(mut plain) = opened else {
            self.checker.refuse();
            return None;
        };
        let keep = step.file.end.saturating_sub(step.file.start);
        plain.truncate(usize::try_from(keep).ok()?);
        Some(plain)
    }

    /// True when every segment was pushed and opened, and the whole blob
    /// has the SHA-256 that the message names.
    pub fn finish(self) -> bool {
        self.checker.finish()
    }
}

#[cfg(test)]
#[allow(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    clippy::expect_used,
    reason = "tests"
)]
mod tests {
    use super::*;
    use crate::blob::{SEGMENT, TAG};

    fn file(len: usize) -> Vec<u8> {
        (0..len)
            .map(|i| u8::try_from(i % 251).unwrap_or(0))
            .collect()
    }

    fn hash(blob: &[u8]) -> [u8; 32] {
        Sha256::digest(blob).into()
    }

    // req: ATT-01
    #[test]
    fn a_sealed_file_opens_to_the_same_bytes() {
        let segment = usize::try_from(SEGMENT).unwrap_or(0);
        for len in [
            0,
            1,
            2,
            100,
            4096,
            segment - 1,
            segment,
            segment + 1,
            3 * segment + 5,
        ] {
            let f = file(len);
            let s = seal(&f).expect("seal");
            assert_eq!(s.size, len as u64);
            assert_eq!(
                Some(s.blob.len() as u64),
                layout(s.size).and_then(|l| l.sealed_len())
            );
            assert_eq!(open(&s.key, &s.sha256, s.size, &s.blob), Some(f), "{len}");
        }
    }

    // req: ATT-01
    #[test]
    fn two_seals_of_one_file_share_no_key_and_no_bytes() {
        let f = file(5000);
        let a = seal(&f).expect("seal");
        let b = seal(&f).expect("seal");
        assert_ne!(a.key, b.key);
        assert_ne!(a.blob, b.blob);
        assert_ne!(a.sha256, b.sha256);
    }

    // req: ATT-01
    #[test]
    fn the_server_never_gets_the_file_bytes() {
        let f = b"a family photo, with words that must not show".repeat(40);
        let s = seal(&f).expect("seal");
        assert!(!s.blob.windows(16).any(|w| f.windows(16).any(|v| v == w)));
    }

    // req: ATT-01
    #[test]
    fn any_changed_bit_is_refused() {
        let f = file(3000);
        let s = seal(&f).expect("seal");
        for at in [0, 1, 100, s.blob.len() / 2, s.blob.len() - 1] {
            let mut bad = s.blob.clone();
            bad[at] ^= 1;
            assert_eq!(open(&s.key, &s.sha256, s.size, &bad), None, "{at}");
        }
        let mut key = s.key;
        key[0] ^= 1;
        assert_eq!(open(&key, &s.sha256, s.size, &s.blob), None);
        assert_eq!(open(&s.key, &s.sha256, s.size + 1, &s.blob), None);
        assert_eq!(open(&s.key, &s.sha256, s.size - 1, &s.blob), None);
    }

    // req: ATT-01
    #[test]
    fn another_blob_is_refused() {
        let s = seal(&file(3000)).expect("seal");
        let t = seal(&file(3000)).expect("seal");
        assert_eq!(open(&s.key, &s.sha256, s.size, &t.blob), None);
        assert_eq!(open(&s.key, &t.sha256, s.size, &t.blob), None);
    }

    /// Red team R2: a person who knows the key makes new bytes that AES-GCM
    /// opens. Only the hash in the message refuses them.
    // req: ATT-01
    #[test]
    fn bytes_made_with_the_right_key_are_refused_by_the_hash() {
        let real = file(3000);
        let s = seal(&real).expect("seal");
        let forged = seal_with(
            s.key,
            &file(2999).into_iter().chain([7]).collect::<Vec<_>>(),
        )
        .expect("seal");
        assert_eq!(forged.blob.len(), s.blob.len());
        // GCM alone opens the forged bytes: this is the attack.
        assert!(open(&s.key, &forged.sha256, s.size, &forged.blob).is_some());
        // With the hash from the real message, they are refused.
        assert_eq!(open(&s.key, &s.sha256, s.size, &forged.blob), None);
    }

    /// A cut, a swap, a reorder and an extension each fail, even when the
    /// attacker also gives the hash of the bytes it made (a person who
    /// knows nothing of the key, with the server).
    // req: ATT-01
    #[test]
    fn segments_open_only_at_their_place() {
        let segment = usize::try_from(SEGMENT + TAG).unwrap_or(0);
        let s = seal(&file(3 * usize::try_from(SEGMENT).unwrap_or(0) + 10)).expect("seal");
        let parts: Vec<&[u8]> = s.blob.chunks(segment).collect();
        assert_eq!(parts.len(), 4);
        let swapped = [parts[1], parts[0], parts[2], parts[3]].concat();
        let cut = parts[..3].concat();
        let doubled = [parts[0], parts[1], parts[2], parts[2], parts[3]].concat();
        for bad in [swapped, cut, doubled] {
            let hash = hash(&bad);
            for size in [s.size, (bad.len() as u64).saturating_sub(4 * TAG)] {
                assert_eq!(open(&s.key, &hash, size, &bad), None);
            }
        }
        // The first three segments of a longer blob are not a shorter file:
        // the size is in each segment's additional data.
        let short = parts[..3].concat();
        let hash = hash(&short);
        assert_eq!(open(&s.key, &hash, 3 * SEGMENT, &short), None);
    }

    /// Every segment's blob pushed through `Opener`, in order: the file
    /// bytes it gives, and whether `finish` passed.
    fn streamed(s: &Sealed, sha256: &[u8; 32], blob: &[u8]) -> (Option<Vec<u8>>, bool) {
        let mut opener = Opener::new(&s.key, sha256, s.size).expect("layout");
        let mut out = Vec::new();
        for part in blob.chunks(usize::try_from(SEGMENT + TAG).unwrap_or(0)) {
            match opener.push(part) {
                Some(plain) => out.extend_from_slice(&plain),
                None => return (None, false),
            }
        }
        (Some(out), opener.finish())
    }

    /// The opener gives the same bytes as `open`, segment by segment, and
    /// `finish` passes exactly when `open` does. Sizes cover a last segment
    /// that is all padding (a file over 8 MiB can have one).
    // req: ATT-01
    #[test]
    fn opening_segment_by_segment_gives_the_same_file_as_open() {
        let segment = usize::try_from(SEGMENT).unwrap_or(0);
        for len in [
            0,
            1,
            100,
            segment - 1,
            segment,
            segment + 1,
            9 * segment + 7,
        ] {
            let f = file(len);
            let s = seal(&f).expect("seal");
            assert_eq!(
                streamed(&s, &s.sha256, &s.blob),
                (Some(f.clone()), true),
                "{len}"
            );
            // Another hash: every segment opens, but finish fails, as open.
            let other = hash(b"other");
            assert!(!streamed(&s, &other, &s.blob).1);
            assert_eq!(open(&s.key, &other, s.size, &s.blob), None);
        }
    }

    // req: ATT-01
    #[test]
    fn the_opener_refuses_a_segment_out_of_place_and_a_short_blob() {
        let segment = usize::try_from(SEGMENT + TAG).unwrap_or(0);
        let s = seal(&file(3 * usize::try_from(SEGMENT).unwrap_or(0) + 10)).expect("seal");
        let parts: Vec<&[u8]> = s.blob.chunks(segment).collect();
        let swapped = [parts[1], parts[0], parts[2], parts[3]].concat();
        let doubled = [parts[0], parts[1], parts[2], parts[2], parts[3]].concat();
        for bad in [&swapped, &doubled] {
            assert_eq!(streamed(&s, &hash(bad), bad).0, None);
        }
        // A cut blob: every segment it has opens, but finish fails.
        let cut = parts[..3].concat();
        assert!(!streamed(&s, &hash(&cut), &cut).1);
        // After a refused segment, the right one is refused too.
        let mut opener = Opener::new(&s.key, &s.sha256, s.size).expect("layout");
        assert!(opener.push(parts[1]).is_none());
        assert!(opener.push(parts[0]).is_none());
        assert!(!opener.finish());
        // One changed bit in any segment.
        for at in [0, segment + 5, s.blob.len() - 1] {
            let mut changed = s.blob.clone();
            changed[at] ^= 1;
            assert_eq!(streamed(&s, &s.sha256, &changed).0, None);
        }
    }

    /// The steps of a sealer: every file byte once and in order, zeros
    /// only as the layout pads, a nonce never given for two segments.
    // req: ATT-01
    #[test]
    fn the_steps_hold_each_file_byte_once_and_no_nonce_twice() {
        let segment = SEGMENT;
        for size in [
            0,
            1,
            4096,
            segment - 1,
            segment,
            segment + 1,
            9 * segment + 7,
        ] {
            let l = layout(size).expect("layout");
            let mut sealer = Sealer::with_key([1; 32], size).expect("sealer");
            let mut at = 0;
            let mut nonces = std::collections::BTreeSet::new();
            let mut padded = 0;
            while let Some(step) = sealer.step() {
                assert_eq!(sealer.step(), Some(step.clone()), "the same until sealed");
                assert_eq!(step.file.start, at.min(size));
                assert!(step.file.end <= size);
                at = step.file.end.max(at);
                padded += step.file.end - step.file.start + step.zeros;
                assert!(nonces.insert(step.nonce), "a nonce came twice");
                assert_eq!(step.aad, l.aad());
                let len = usize::try_from(step.file.end - step.file.start + step.zeros + TAG)
                    .unwrap_or(0);
                // A wrong length is not taken, and the step stays.
                assert!(!sealer.sealed(&vec![0; len + 1]));
                assert!(!sealer.sealed(&vec![0; len - 1]));
                assert_eq!(sealer.step(), Some(step));
                assert!(sealer.sealed(&vec![0; len]));
            }
            assert_eq!(at, size);
            assert_eq!(padded, l.padded);
            assert_eq!(nonces.len() as u64, u64::from(l.count));
            assert!(!sealer.sealed(&[]), "no segment after the last");
            assert!(sealer.finish().is_some());
        }
        // Not every segment sealed: no hash.
        let mut sealer = Sealer::with_key([1; 32], 3 * segment).expect("sealer");
        assert!(sealer.sealed(&vec![0; usize::try_from(segment + TAG).unwrap_or(0)]));
        assert_eq!(sealer.finish(), None);
    }

    /// A host that seals each step with its own AES-256-GCM (here: this
    /// crate's, as a stand-in) makes the blob of `seal`, and the checker's
    /// steps open it.
    // req: ATT-01
    #[test]
    fn a_host_that_follows_the_steps_makes_the_same_blob_and_opens_it() {
        let f = file(2 * usize::try_from(SEGMENT).unwrap_or(0) + 99);
        let reference = seal_with([9; 32], &f).expect("seal");
        let cipher = Aes256Gcm::new(&Key::<Aes256Gcm>::from([9; 32]));
        let mut sealer = Sealer::with_key([9; 32], f.len() as u64).expect("sealer");
        let mut blob = Vec::new();
        let mut segments = Vec::new();
        while let Some(step) = sealer.step() {
            let mut plain = f[step.file.start as usize..step.file.end as usize].to_vec();
            plain.resize(plain.len() + step.zeros as usize, 0);
            let sealed = cipher
                .encrypt(
                    &Nonce::from(step.nonce),
                    Payload {
                        msg: &plain,
                        aad: &step.aad,
                    },
                )
                .expect("encrypt");
            assert!(sealer.sealed(&sealed));
            blob.extend_from_slice(&sealed);
            segments.push(sealed);
        }
        assert_eq!(sealer.finish(), Some(reference.sha256));
        assert_eq!(blob, reference.blob);

        let mut checker = Checker::new(&reference.sha256, reference.size).expect("checker");
        let mut out = Vec::new();
        for sealed in &segments {
            let step = checker.push(sealed).expect("step");
            let plain = cipher
                .decrypt(
                    &Nonce::from(step.nonce),
                    Payload {
                        msg: sealed,
                        aad: &step.aad,
                    },
                )
                .expect("decrypt");
            out.extend_from_slice(&plain[..(step.file.end - step.file.start) as usize]);
        }
        assert!(checker.finish());
        assert_eq!(out, f);
    }

    /// One step of a host: the file bytes and zeros, sealed.
    fn host_seal(cipher: &Aes256Gcm, f: &[u8], step: &Step) -> Vec<u8> {
        let mut plain = f[step.file.start as usize..step.file.end as usize].to_vec();
        plain.resize(plain.len() + step.zeros as usize, 0);
        let payload = Payload {
            msg: &plain,
            aad: &step.aad,
        };
        cipher
            .encrypt(&Nonce::from(step.nonce), payload)
            .expect("encrypt")
    }

    /// A file sealed twice (media round M4): the second time gives the
    /// same blob, segment by segment. A file with one changed byte, a
    /// segment out of order or cut, or a segment of another length stops
    /// the second time for good: its bytes never leave.
    // req: ATT-01
    #[test]
    fn a_second_sealing_passes_only_the_segments_of_the_first() {
        let f = file(2 * usize::try_from(SEGMENT).unwrap_or(0) + 99);
        let reference = seal_with([9; 32], &f).expect("seal");
        let cipher = Aes256Gcm::new(&Key::<Aes256Gcm>::from([9; 32]));
        let first = || {
            let mut sealer = Sealer::with_key([9; 32], f.len() as u64).expect("sealer");
            assert!(Sealer::with_key([9; 32], f.len() as u64)
                .expect("sealer")
                .repeat()
                .is_none());
            while let Some(step) = sealer.step() {
                assert!(sealer.sealed(&host_seal(&cipher, &f, &step)));
            }
            let (sha256, repeat) = sealer.repeat().expect("repeat");
            assert_eq!(sha256, reference.sha256);
            repeat
        };

        let mut repeat = first();
        let mut blob = Vec::new();
        while let Some(step) = repeat.step() {
            assert!(!repeat.done());
            let sealed = host_seal(&cipher, &f, &step);
            assert!(repeat.same(&sealed));
            blob.extend_from_slice(&sealed);
        }
        assert!(repeat.done());
        assert_eq!(blob, reference.blob);
        assert!(!repeat.same(&[0; 32]), "nothing after the last segment");

        // The file changed between the two: in each segment in turn.
        for at in [0, SEGMENT as usize + 5, f.len() - 1] {
            let mut changed = f.clone();
            changed[at] ^= 1;
            let mut repeat = first();
            let mut passed = 0;
            while let Some(step) = repeat.step() {
                if repeat.same(&host_seal(&cipher, &changed, &step)) {
                    passed += 1;
                }
            }
            assert_eq!(passed, at / SEGMENT as usize, "byte {at}");
            assert!(!repeat.done());
        }

        // Out of order, cut, and longer.
        let mut repeat = first();
        let second = step_of(&layout(f.len() as u64).expect("layout"), 1).expect("step");
        assert!(!repeat.same(&host_seal(&cipher, &f, &second)));
        assert!(repeat.step().is_none());
        let mut repeat = first();
        let step = repeat.step().expect("step");
        let sealed = host_seal(&cipher, &f, &step);
        assert!(!repeat.same(&sealed[1..]));
        let mut repeat = first();
        assert!(!repeat.same(&[sealed.as_slice(), &[0]].concat()));
        assert!(!repeat.done());
    }

    // req: ATT-01
    #[test]
    fn the_checker_fails_for_good_after_a_wrong_length_or_a_refusal() {
        let s = seal(&file(3 * usize::try_from(SEGMENT).unwrap_or(0) + 10)).expect("seal");
        let parts: Vec<&[u8]> = s
            .blob
            .chunks(usize::try_from(SEGMENT + TAG).unwrap_or(0))
            .collect();
        // The last (short) segment first: wrong length. Then nothing passes.
        let mut checker = Checker::new(&s.sha256, s.size).expect("checker");
        assert_eq!(checker.push(parts[3]), None);
        assert_eq!(checker.push(parts[0]), None);
        assert!(!checker.finish());
        // The host says a segment did not open: finish fails, though every
        // segment came and the hash is right.
        let mut checker = Checker::new(&s.sha256, s.size).expect("checker");
        assert!(checker.push(parts[0]).is_some());
        checker.refuse();
        for part in &parts[1..] {
            assert_eq!(checker.push(part), None);
        }
        assert!(!checker.finish());
        // One segment more than the blob has.
        let mut checker = Checker::new(&s.sha256, s.size).expect("checker");
        for part in &parts {
            assert!(checker.push(part).is_some());
        }
        assert_eq!(checker.push(parts[3]), None);
        assert!(!checker.finish());
    }
}
