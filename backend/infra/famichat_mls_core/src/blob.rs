//! The layout of a blob: how the bytes of one file are padded, cut into
//! segments and named for AES-GCM (ATT-01, ATT-03).
//!
//! A blob is the encrypted bytes of one attachment on the server. This
//! module holds only the rules of its layout; `seal` does the cryptography
//! with them. The rules:
//!
//! - The file is padded with zero bytes to `padded_len` of its size (Padme),
//!   so the server learns the size only within about 12 percent.
//! - The padded bytes are cut into segments of `SEGMENT` bytes; the last
//!   segment holds the rest. A blob has at least one segment.
//! - Each segment is encrypted on its own, with the segment number as the
//!   nonce and `aad` (version, file size) as the additional data. The
//!   size fixes the number of segments. So a segment opens only at its own
//!   place in a blob of its own file size: a cut, a swap, a reorder, an
//!   extension or another size fails.
//! - On the server, segment `i` is `sealed_range(i)` of the blob: the
//!   encrypted segment and its tag.
//!
//! Like `decide` and `content`, this module is pure
//! (scripts/lint/rust-decide-purity.sh).

#![deny(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic
)]

use std::ops::Range;

/// The bytes of a file in one segment (1 MiB). The last segment can hold
/// fewer.
pub const SEGMENT: u64 = 1 << 20;
/// The bytes that AES-GCM adds to each segment.
pub const TAG: u64 = 16;
/// The version of this layout. It is the first byte of each `aad`.
pub const VERSION: u8 = 1;

/// The size of a file after padding (Padme: the low bits of the size are
/// rounded up, and the larger the size, the more bits). At most
/// `size / 8` bytes are added, and `padded_len` of a padded size is the
/// same size. `None` only when the sum does not fit in 64 bits.
pub fn padded_len(size: u64) -> Option<u64> {
    if size < 2 {
        return Some(size);
    }
    // The size has `e + 1` significant bits; `e` has `s` of its own.
    let e = 63_u32.checked_sub(size.leading_zeros())?;
    let s = 32_u32.checked_sub(e.leading_zeros())?;
    let low = e.checked_sub(s)?;
    let mask = 1_u64.checked_shl(low)?.checked_sub(1)?;
    Some(size.checked_add(mask)? & !mask)
}

/// Where the segments of one blob lie.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Layout {
    /// The size of the file.
    pub size: u64,
    /// The size after padding.
    pub padded: u64,
    /// The number of segments, at least 1.
    pub count: u32,
}

/// The layout of a file of `size` bytes, or `None` when it has too many
/// segments to count in 32 bits.
pub fn layout(size: u64) -> Option<Layout> {
    let padded = padded_len(size)?;
    let full = padded / SEGMENT;
    let count = if padded % SEGMENT == 0 && full > 0 {
        full
    } else {
        full.checked_add(1)?
    };
    Some(Layout {
        size,
        padded,
        count: u32::try_from(count).ok()?,
    })
}

impl Layout {
    /// The bytes of the server's blob: each padded segment and its tag.
    pub fn sealed_len(&self) -> Option<u64> {
        self.padded
            .checked_add(u64::from(self.count).checked_mul(TAG)?)
    }

    /// Where segment `i` lies in the padded file, or `None` for a segment
    /// that the blob does not have.
    pub fn plain_range(&self, i: u32) -> Option<Range<u64>> {
        if i >= self.count {
            return None;
        }
        let start = u64::from(i).checked_mul(SEGMENT)?;
        let end = start.checked_add(SEGMENT)?.min(self.padded);
        Some(start..end)
    }

    /// What segment `i` holds before it is sealed: these file bytes, then
    /// this many zero bytes (the padding; only at the end of the file).
    /// `None` for a segment that the blob does not have.
    pub fn held(&self, i: u32) -> Option<(Range<u64>, u64)> {
        let plain = self.plain_range(i)?;
        let start = plain.start.min(self.size);
        let end = plain.end.min(self.size);
        let zeros = plain
            .end
            .checked_sub(plain.start)?
            .checked_sub(end.checked_sub(start)?)?;
        Some((start..end, zeros))
    }

    /// Where segment `i` lies in the server's blob, its tag included.
    pub fn sealed_range(&self, i: u32) -> Option<Range<u64>> {
        let plain = self.plain_range(i)?;
        let before = u64::from(i).checked_mul(TAG)?;
        let start = plain.start.checked_add(before)?;
        let end = plain.end.checked_add(before)?.checked_add(TAG)?;
        Some(start..end)
    }
}

/// The AES-GCM nonce of segment `i`: eight zero bytes, then `i`. Each key
/// seals one file only (`seal`), so the segment number is enough.
pub fn nonce(i: u32) -> [u8; 12] {
    let mut nonce = [0_u8; 12];
    let [a, b, c, d] = i.to_be_bytes();
    nonce[8..].copy_from_slice(&[a, b, c, d]);
    nonce
}

impl Layout {
    /// The additional data of each segment: the version and the file
    /// size. The size fixes the segment count, so no segment of a longer
    /// or shorter file opens here, and a blob cut after any segment has the
    /// wrong length.
    pub fn aad(&self) -> [u8; 9] {
        let mut aad = [0_u8; 9];
        aad[0] = VERSION;
        aad[1..].copy_from_slice(&self.size.to_be_bytes());
        aad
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

    // req: ATT-01
    #[test]
    fn padding_adds_at_most_an_eighth_and_is_stable() {
        let sizes = (0..70_000_u64)
            .chain((0..64).map(|bit| 1_u64 << bit))
            .chain((1..64).map(|bit| (1_u64 << bit) - 1))
            .chain([u64::MAX / 2, u64::MAX / 3]);
        for size in sizes {
            let Some(padded) = padded_len(size) else {
                continue;
            };
            assert!(padded >= size, "{size}");
            assert!(padded - size <= size / 8, "{size} -> {padded}");
            assert_eq!(padded_len(padded), Some(padded), "{size}");
        }
    }

    // req: ATT-01
    #[test]
    fn padding_hides_the_low_bits() {
        // Sizes from 1 MiB to 2 MiB pad to at most 2^5 values (s = 5) in
        // that range, and the top ones to 2 MiB.
        let mut seen = std::collections::BTreeSet::new();
        for size in (1 << 20)..(1 << 21) {
            seen.insert(padded_len(size));
        }
        assert!(seen.len() <= 33, "{}", seen.len());
    }

    // req: ATT-01
    #[test]
    fn segments_cover_the_padded_file_and_the_blob() {
        for size in [
            0,
            1,
            2,
            1000,
            SEGMENT - 1,
            SEGMENT,
            SEGMENT + 1,
            5 * SEGMENT + 7,
            100_000_000,
        ] {
            let l = layout(size).expect("layout");
            let mut plain = 0;
            let mut sealed = 0;
            for i in 0..l.count {
                let p = l.plain_range(i).expect("plain");
                let s = l.sealed_range(i).expect("sealed");
                assert_eq!(p.start, plain);
                assert_eq!(s.start, sealed);
                assert_eq!(s.end - s.start, p.end - p.start + TAG);
                if i + 1 < l.count {
                    assert_eq!(p.end - p.start, SEGMENT);
                }
                plain = p.end;
                sealed = s.end;
            }
            assert_eq!(plain, l.padded, "{size}");
            assert_eq!(Some(sealed), l.sealed_len(), "{size}");
            assert_eq!(l.plain_range(l.count), None);
        }
    }

    // req: ATT-01
    #[test]
    fn the_nonce_is_the_segment_and_the_aad_is_the_size() {
        let one = layout(300).expect("layout");
        assert_eq!(one.aad(), [VERSION, 0, 0, 0, 0, 0, 0, 1, 44]);
        assert_eq!(layout(SEGMENT + 1).map(|l| l.count), Some(2));
        assert_eq!(nonce(258), [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2]);
    }
}

#[cfg(kani)]
#[allow(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    clippy::expect_used,
    reason = "proofs: Kani checks overflow itself"
)]
mod proofs {
    use super::*;

    /// Padme for every 64-bit size: no byte lost, at most an eighth added,
    /// and a padded size stays the same.
    #[kani::proof]
    fn padding_bounds() {
        let size: u64 = kani::any();
        if let Some(padded) = padded_len(size) {
            assert!(padded >= size);
            assert!(padded - size <= size / 8);
            assert!(padded_len(padded) == Some(padded));
        } else {
            // Only sizes near the top of the range overflow.
            assert!(size > u64::MAX - u64::MAX / 8);
        }
    }

    /// A larger file never pads to a smaller size, so the padded size
    /// orders like the size.
    #[kani::proof]
    fn padding_keeps_order() {
        let a: u64 = kani::any();
        let b: u64 = kani::any();
        if let (Some(pa), Some(pb)) = (padded_len(a), padded_len(b)) {
            if a <= b {
                assert!(pa <= pb);
            }
        }
    }

    /// Two different places (segment `i` of a file of `size` bytes,
    /// segment `j` of a file of `other` bytes) never share the nonce and the
    /// additional data. So a segment that opens at one place does not open
    /// at another: no reorder, and no cut or extension (the size changes).
    #[kani::proof]
    fn each_place_has_its_own_nonce_and_aad() {
        let (i, size, j, other): (u32, u64, u32, u64) =
            (kani::any(), kani::any(), kani::any(), kani::any());
        if let (Some(a), Some(b)) = (layout(size), layout(other)) {
            if i < a.count && j < b.count && (i, size) != (j, other) {
                assert!((nonce(i), a.aad()) != (nonce(j), b.aad()));
            }
        }
    }

    /// Segment `i` and segment `i + 1` touch, in the file and in the blob,
    /// and each sealed segment is its plain segment plus one tag. With the
    /// first segment at 0 and the last at the end, the segments cover each
    /// byte once.
    #[kani::proof]
    fn segments_touch() {
        let size: u64 = kani::any();
        let i: u32 = kani::any();
        if let Some(l) = layout(size) {
            if let (Some(p), Some(s)) = (l.plain_range(i), l.sealed_range(i)) {
                assert!(p.start < p.end || l.padded == 0);
                assert!(s.end - s.start == p.end - p.start + TAG);
                if i == 0 {
                    assert!(p.start == 0 && s.start == 0);
                }
                if i + 1 == l.count {
                    assert!(p.end == l.padded);
                    assert!(Some(s.end) == l.sealed_len());
                } else if let (Some(pn), Some(sn)) = (l.plain_range(i + 1), l.sealed_range(i + 1)) {
                    assert!(p.end == pn.start && s.end == sn.start);
                    assert!(p.end - p.start == SEGMENT);
                } else {
                    // A segment before the last always has a next one.
                    assert!(false);
                }
            }
        }
    }

    /// What the segments hold (`held`, the rule that a host follows when
    /// it seals with its own AES-GCM): segment `i` holds file bytes inside
    /// the file, then zeros, together as long as its plain segment; the
    /// file bytes of segment `i` and segment `i + 1` touch; the first
    /// starts at 0 and the last ends at the file's end. So every file byte
    /// is sealed once, in order, and the rest is zeros.
    #[kani::proof]
    fn segments_hold_each_file_byte_once() {
        let size: u64 = kani::any();
        let i: u32 = kani::any();
        if let Some(l) = layout(size) {
            if let (Some((file, zeros)), Some(p)) = (l.held(i), l.plain_range(i)) {
                assert!(file.start <= file.end && file.end <= size);
                assert!(file.end - file.start + zeros == p.end - p.start);
                if i == 0 {
                    assert!(file.start == 0);
                }
                if i + 1 == l.count {
                    assert!(file.end == size);
                } else if let Some((next, _)) = l.held(i + 1) {
                    assert!(file.end == next.start);
                    // Zeros come only after the last file byte.
                    assert!(zeros == 0 || next.start == next.end);
                } else {
                    assert!(false);
                }
            } else {
                assert!(l.held(i).is_none() && l.plain_range(i).is_none());
            }
        }
    }
}
