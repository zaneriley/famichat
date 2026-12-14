//! Read one QR code locally. Only the caller knows what the text means.
use rxing::{helpers::detect_in_luma_slice, BarcodeFormat, Exceptions};

/// A failure that retrying the same capture cannot fix.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum FrameError {
    /// The frame is outside the input bounds or has a different layout.
    #[error("invalid QR frame")]
    Invalid,
    /// The decoder failed internally.
    #[error("QR reader failed")]
    Decoder,
}

#[cfg(target_arch = "wasm32")]
impl From<FrameError> for wasm_bindgen::JsValue {
    fn from(error: FrameError) -> Self {
        Self::from_str(&error.to_string())
    }
}

/// Read upright, tightly packed RGBA8 rows. A frame without a readable code
/// returns `Ok(None)` so the camera can try the next frame.
///
/// # Errors
/// Returns [`FrameError::Invalid`] for an edge outside 1..=1280 or a wrong
/// byte count, and [`FrameError::Decoder`] on an internal reader failure.
#[cfg_attr(target_arch = "wasm32", wasm_bindgen::prelude::wasm_bindgen)]
pub fn decode_rgba(pixels: &[u8], width: u32, height: u32) -> Result<Option<String>, FrameError> {
    if !(1..=1280).contains(&width) || !(1..=1280).contains(&height) {
        return Err(FrameError::Invalid);
    }
    let expected = width
        .checked_mul(height)
        .and_then(|n| n.checked_mul(4))
        .and_then(|n| usize::try_from(n).ok());
    if expected != Some(pixels.len()) {
        return Err(FrameError::Invalid);
    }
    let luma: Vec<_> = pixels
        .as_chunks::<4>()
        .0
        .iter()
        .map(|&[red, green, blue, _]| {
            // Rounded luminance with weights that sum to 256.
            let weighted = 77 * u16::from(red) + 150 * u16::from(green) + 29 * u16::from(blue);
            (weighted + 128).to_be_bytes()[0]
        })
        .collect();
    // QR_CODE runs both of rxing's QR detection passes. Calling just
    // QRCodeReader loses small codes that the first pass can still read.
    match detect_in_luma_slice(&luma, width, height, Some(BarcodeFormat::QR_CODE)) {
        Ok(code) => Ok(Some(code.getText().to_owned())),
        Err(
            Exceptions::NotFoundException(_)
            | Exceptions::ChecksumException(_)
            | Exceptions::FormatException(_),
        ) => Ok(None),
        Err(_) => Err(FrameError::Decoder),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_invalid_dimensions_and_wrong_byte_counts() {
        for (w, h) in [(0, 1), (1, 0), (1281, 1), (1, 1281), (u32::MAX, u32::MAX)] {
            assert_eq!(decode_rgba(&[], w, h), Err(FrameError::Invalid));
        }
        for size in [3, 5] {
            assert_eq!(decode_rgba(&vec![0; size], 1, 1), Err(FrameError::Invalid));
        }
    }

    #[test]
    fn blank_frames_are_retryable() {
        for edge in [1, 24, 1280] {
            let size = usize::try_from(edge * edge * 4).unwrap();
            assert_eq!(decode_rgba(&vec![255; size], edge, edge), Ok(None));
        }
    }
}
