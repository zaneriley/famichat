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

use crate::blob::{layout, nonce, TAG};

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
    let l = layout(size)?;
    let cipher = Aes256Gcm::new(&Key::<Aes256Gcm>::from(key));
    let mut blob = Vec::with_capacity(usize::try_from(l.sealed_len()?).ok()?);
    for i in 0..l.count {
        let range = l.plain_range(i)?;
        let start = usize::try_from(range.start).ok()?;
        let end = usize::try_from(range.end).ok()?;
        // The file bytes of this segment, then zero bytes up to its end,
        // are put in the blob and sealed there (no copy of the segment);
        // its tag follows.
        let at = blob.len();
        blob.extend_from_slice(file.get(start.min(file.len())..end.min(file.len()))?);
        blob.resize(at.checked_add(end.checked_sub(start)?)?, 0);
        let tag = cipher
            .encrypt_inout_detached(&Nonce::from(nonce(i)), &l.aad(), blob.get_mut(at..)?.into())
            .ok()?;
        blob.extend_from_slice(&tag);
    }
    let sha256: [u8; 32] = Sha256::digest(&blob).into();
    Some(Sealed {
        key,
        sha256,
        size,
        blob,
    })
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
    layout: crate::blob::Layout,
    sha256: [u8; 32],
    hasher: Sha256,
    next: u32,
}

impl Opener {
    /// An opener for the blob that a message names, or `None` for a size
    /// that has no layout.
    pub fn new(key: &[u8; 32], sha256: &[u8; 32], size: u64) -> Option<Self> {
        Some(Self {
            cipher: Aes256Gcm::new(&Key::<Aes256Gcm>::from(*key)),
            layout: layout(size)?,
            sha256: *sha256,
            hasher: Sha256::new(),
            next: 0,
        })
    }

    /// The file bytes of the next segment (the padding cut off the last),
    /// or `None` when it has the wrong length, does not open at its place,
    /// or the blob has no more segments. After a `None`, every push and
    /// `finish` fail.
    pub fn push(&mut self, segment: &[u8]) -> Option<Vec<u8>> {
        let opened = self.open_next(segment);
        if opened.is_none() {
            self.next = u32::MAX;
        }
        opened
    }

    fn open_next(&mut self, segment: &[u8]) -> Option<Vec<u8>> {
        let sealed = self.layout.sealed_range(self.next)?;
        if u64::try_from(segment.len()).ok()? != sealed.end.checked_sub(sealed.start)? {
            return None;
        }
        self.hasher.update(segment);
        let mut plain = self
            .cipher
            .decrypt(
                &Nonce::from(nonce(self.next)),
                Payload {
                    msg: segment,
                    aad: &self.layout.aad(),
                },
            )
            .ok()?;
        let range = self.layout.plain_range(self.next)?;
        let file_end = range.end.min(self.layout.size);
        plain.truncate(usize::try_from(file_end.saturating_sub(range.start)).ok()?);
        self.next = self.next.checked_add(1)?;
        Some(plain)
    }

    /// True when every segment was pushed and opened, and the whole blob
    /// has the SHA-256 that the message names.
    pub fn finish(self) -> bool {
        let digest: [u8; 32] = self.hasher.finalize().into();
        self.next == self.layout.count && digest == self.sha256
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
}
