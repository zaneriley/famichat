//! The preview of a picture (media spec R4): a ThumbHash, about 25 bytes,
//! that goes inside the encrypted message. The receiver draws it as a blur
//! of the right shape and colours the moment the message opens, before any
//! file arrives.
//!
//! A preview comes from another person, so `pixels` must take any bytes:
//! it checks the length first and never panics (the test below runs it on
//! many random and cut inputs).

use crate::content::MAX_PREVIEW_BYTES;

/// The most pixels across or down of the picture that `of` takes.
pub const MAX_SIDE: usize = 100;

/// The preview of a picture of `width` x `height` RGBA pixels (at most
/// `MAX_SIDE` each way), or `None` when the sizes do not fit the pixels.
pub fn of(width: usize, height: usize, rgba: &[u8]) -> Option<Vec<u8>> {
    if width == 0 || height == 0 || width > MAX_SIDE || height > MAX_SIDE {
        return None;
    }
    if rgba.len() != width.checked_mul(height)?.checked_mul(4)? {
        return None;
    }
    let hash = thumbhash::rgba_to_thumb_hash(width, height, rgba);
    (hash.len() <= MAX_PREVIEW_BYTES).then_some(hash)
}

/// The blur of a preview: width, height and RGBA pixels (at most 32 x 32),
/// or `None` when the bytes are not a preview.
pub fn pixels(preview: &[u8]) -> Option<(usize, usize, Vec<u8>)> {
    if preview.len() < 5 || preview.len() > MAX_PREVIEW_BYTES {
        return None;
    }
    let (width, height, rgba) = thumbhash::thumb_hash_to_rgba(preview).ok()?;
    let fits =
        width <= 32 && height <= 32 && rgba.len() == width.checked_mul(height)?.checked_mul(4)?;
    fits.then_some((width, height, rgba))
}

#[cfg(test)]
#[allow(
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::arithmetic_side_effects,
    reason = "tests"
)]
mod tests {
    use super::*;

    // req: ATT-08
    #[test]
    fn a_preview_is_small_and_draws_the_same_shape() {
        // A 100 x 50 picture: left half red, right half blue.
        let mut rgba = Vec::new();
        for _ in 0..50 {
            for x in 0..100 {
                rgba.extend_from_slice(if x < 50 {
                    &[255, 0, 0, 255]
                } else {
                    &[0, 0, 255, 255]
                });
            }
        }
        let hash = of(100, 50, &rgba).unwrap();
        assert!(hash.len() <= 32, "{} bytes", hash.len());
        let (w, h, blur) = pixels(&hash).unwrap();
        // ThumbHash keeps the shape roughly: 2 to 1 gives 32 x 16 to 18.
        assert!(w == 32 && (15..=18).contains(&h), "{w} x {h}");
        // Left is red, right is blue.
        assert!(blur[0] > blur[2]);
        let right = (w - 1) * 4;
        assert!(blur[right + 2] > blur[right]);
        assert_eq!(of(101, 1, &[0; 404]), None);
        assert_eq!(of(2, 2, &[0; 15]), None);
    }

    // req: ATT-08
    #[test]
    fn any_bytes_from_another_person_never_panic() {
        // A fixed seed, so a failure can be run again.
        let mut seed: u64 = 0x9E37_79B9_7F4A_7C15;
        let mut next = || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        for _ in 0..200_000 {
            let len = (next() % 70) as usize;
            let bytes: Vec<u8> = (0..len).map(|_| next() as u8).collect();
            if let Some((w, h, rgba)) = pixels(&bytes) {
                assert_eq!(rgba.len(), w * h * 4);
            }
        }
        for header in 0..=255u8 {
            for len in 0..12 {
                let _ = pixels(&vec![header; len]);
            }
        }
    }
}
