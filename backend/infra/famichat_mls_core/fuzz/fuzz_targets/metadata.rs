//! ATT-05 and the media spec's metadata rules: any file a person picks
//! (photos and movies).
//! Removal never panics; what it gives is clean, and a second pass changes
//! nothing (so nothing it keeps is metadata that it would remove).
#![no_main]

use famichat_mls_core::metadata::{heif, jpeg, jpeg_clean, png};
use famichat_mls_core::movie::movie;
use libfuzzer_sys::fuzz_target;

fuzz_target!(|bytes: &[u8]| {
    if let Ok(out) = jpeg(bytes) {
        assert!(jpeg_clean(&out));
        assert_eq!(jpeg(&out).as_deref(), Ok(out.as_slice()));
    }
    if let Ok(out) = png(bytes) {
        assert_eq!(png(&out).as_deref(), Ok(out.as_slice()));
    }
    if let Ok(out) = movie(bytes) {
        assert_eq!(movie(&out).as_deref(), Ok(out.as_slice()));
    }
    let mut once = bytes.to_vec();
    if heif(&mut once).is_ok() {
        assert_eq!(once.len(), bytes.len());
        let mut twice = once.clone();
        assert!(heif(&mut twice).is_ok());
        assert_eq!(twice, once);
    }
});
