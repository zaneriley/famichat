//! Packing: a JPEG made smaller without loss, then made again byte for byte.
//!
//! The sender packs the JPEG (after `famichat_mls_core::metadata::jpeg`) with
//! Lepton (Microsoft, Apache-2.0). Lepton keeps the coded picture of the
//! JPEG and stores it with a better model, so the packed file is about one
//! fifth smaller. The receiver unpacks it to the same bytes that the sender
//! had. No pixel changes, so this is not a lossy step (media spec R3).
//!
//! The browser runs this crate as its own WebAssembly module
//! (`scripts/build-packing-wasm.sh`), apart from the client core: when bad
//! bytes stop the module, the core and its keys are not touched.

#[cfg(target_arch = "wasm32")]
mod abi;

use lepton_jpeg::{decode_lepton, encode_lepton, EnabledFeatures, SingleThreadPool};
use std::io::Cursor;

/// The largest file that this module takes, packed or not: the largest
/// file that a person can send (`MAX_FILE_BYTES` in assets/js/attachments.js).
pub const MAX_BYTES: usize = 100_000_000;

// Lepton's own limits on size, pixels and work, which also stop a packed
// file that says it is a very large picture.
fn features() -> EnabledFeatures {
    let mut features = EnabledFeatures::compat_lepton_vector_write();
    features.max_jpeg_file_size = u32::try_from(MAX_BYTES).unwrap_or(u32::MAX);
    features
}

/// The packed form of a JPEG, or `None` when Lepton cannot pack it, when
/// unpacking does not give the same bytes again, or when it is not smaller.
/// The sender then sends the JPEG as it is.
pub fn pack(jpeg: &[u8]) -> Option<Vec<u8>> {
    if jpeg.len() > MAX_BYTES {
        return None;
    }
    let mut packed = Cursor::new(Vec::new());
    encode_lepton(
        &mut Cursor::new(jpeg),
        &mut packed,
        &features(),
        &SingleThreadPool::default(),
    )
    .ok()?;
    let packed = packed.into_inner();
    // The check that the receiver will get the same bytes.
    (packed.len() < jpeg.len() && unpack(&packed).as_deref() == Some(jpeg)).then_some(packed)
}

/// The JPEG in a packed file, or `None` when the bytes are not a packed
/// file that Lepton can read within its limits.
pub fn unpack(packed: &[u8]) -> Option<Vec<u8>> {
    if packed.len() > MAX_BYTES {
        return None;
    }
    let mut jpeg = Vec::new();
    decode_lepton(
        &mut Cursor::new(packed),
        &mut jpeg,
        &features(),
        &SingleThreadPool::default(),
    )
    .ok()?;
    (jpeg.len() <= MAX_BYTES).then_some(jpeg)
}

#[cfg(test)]
mod tests {
    use super::{pack, unpack};

    fn corpus(name: &str) -> Vec<u8> {
        let path = format!(
            "{}/../../../verification/media/corpus/{name}",
            env!("CARGO_MANIFEST_DIR")
        );
        std::fs::read(&path).unwrap_or_else(|e| panic!("{path}: {e}"))
    }

    // req: ATT-09
    #[test]
    fn a_packed_jpeg_is_smaller_and_unpacks_to_the_same_bytes() {
        for name in ["jpeg-phone.jpg", "jpeg-progressive.jpg", "jpeg-cmyk.jpg"] {
            let jpeg = corpus(name);
            let Some(packed) = pack(&jpeg) else {
                // A file that Lepton does not pack goes as it is.
                continue;
            };
            assert!(packed.len() < jpeg.len(), "{name}");
            assert_eq!(unpack(&packed).as_deref(), Some(&jpeg[..]), "{name}");
        }
        let jpeg = corpus("jpeg-phone.jpg");
        assert!(pack(&jpeg).is_some(), "the phone photo packs");
    }

    // req: ATT-09
    #[test]
    fn bytes_that_are_not_a_jpeg_or_a_packed_file_are_refused() {
        assert_eq!(pack(b""), None);
        assert_eq!(pack(b"not a picture"), None);
        assert_eq!(unpack(b""), None);
        assert_eq!(unpack(&corpus("jpeg-phone.jpg")), None);
    }

    // req: ATT-09
    #[test]
    fn a_changed_or_cut_packed_file_never_panics() {
        let packed = pack(&corpus("jpeg-phone.jpg")).expect("packs");
        for end in [0, 1, 10, packed.len() / 2, packed.len() - 1] {
            let _ = unpack(&packed[..end]);
        }
        let mut state = 0x9E37_79B9_u32;
        for _ in 0..300 {
            let mut changed = packed.clone();
            for _ in 0..4 {
                state ^= state << 13;
                state ^= state >> 17;
                state ^= state << 5;
                let at = usize::try_from(state).unwrap_or(0) % changed.len();
                changed[at] ^= u8::try_from(state >> 24).unwrap_or(1) | 1;
            }
            let _ = unpack(&changed);
        }
    }
}
