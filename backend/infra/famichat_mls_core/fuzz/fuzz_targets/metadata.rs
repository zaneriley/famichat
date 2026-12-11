//! ATT-05 and the media spec's metadata rules: any file a person picks
//! (photos and movies).
//! Removal never panics; what it gives is clean, and a second pass changes
//! nothing (so nothing it keeps is metadata that it would remove).
//! A movie cleaned from parts of the file (round M4) is refused or is the
//! same bytes as from the whole file, and a second copy is the same again.
#![no_main]

use famichat_mls_core::metadata::{
    gif, gif_clean, heif, jpeg, jpeg_clean, mp3, mp3_clean, png, webp, webp_clean,
};
use famichat_mls_core::movie::{movie, Cleaner};
use libfuzzer_sys::fuzz_target;

/// The movie made twice from parts of at least `window` bytes.
fn from_parts(bytes: &[u8], window: usize) -> Option<(Vec<u8>, Vec<u8>)> {
    let mut cleaner = Cleaner::new(bytes.len() as u64)?;
    let mut copy = |cleaner: &mut Cleaner| {
        let mut out = Vec::new();
        while let Some(want) = cleaner.want() {
            let from = usize::try_from(want.at).ok()?;
            let len = usize::try_from(want.len).ok()?.max(window);
            let to = from.saturating_add(len).min(bytes.len());
            out.extend(cleaner.give(bytes.get(from..to)?).ok()?);
        }
        (cleaner.out_len() == Some(out.len() as u64)).then_some(out)
    };
    let first = copy(&mut cleaner)?;
    assert!(cleaner.again());
    let second = copy(&mut cleaner)?;
    Some((first, second))
}

fuzz_target!(|bytes: &[u8]| {
    if let Ok(out) = jpeg(bytes) {
        assert!(jpeg_clean(&out));
        assert_eq!(jpeg(&out).as_deref(), Ok(out.as_slice()));
    }
    if let Ok(out) = png(bytes) {
        assert_eq!(png(&out).as_deref(), Ok(out.as_slice()));
    }
    // Rounds M7, M8, M10: what each gives passes the check written apart
    // from it, a second pass gives the same bytes, and it is not longer
    // than the file (a GIF: by the end byte at most).
    if let Ok(out) = webp(bytes) {
        assert!(webp_clean(&out));
        assert!(out.len() <= bytes.len());
        assert_eq!(webp(&out).as_deref(), Ok(out.as_slice()));
    }
    if let Ok(out) = gif(bytes) {
        assert!(gif_clean(&out));
        assert!(out.len() <= bytes.len() + 1);
        assert_eq!(gif(&out).as_deref(), Ok(out.as_slice()));
    }
    if let Ok(out) = mp3(bytes) {
        assert!(mp3_clean(&out));
        assert!(out.len() <= bytes.len());
        assert_eq!(mp3(&out).as_deref(), Ok(out.as_slice()));
    }
    let whole = movie(bytes);
    if let Ok(out) = &whole {
        assert_eq!(movie(out).as_deref(), Ok(out.as_slice()));
    }
    // The size of the parts comes from the file, so the fuzzer picks it.
    let window = usize::from(bytes.first().copied().unwrap_or(0)) * 3;
    let parts = from_parts(bytes, window);
    assert_eq!(parts.is_some(), whole.is_ok());
    if let (Some((first, second)), Ok(out)) = (parts, &whole) {
        assert_eq!(&first, out);
        assert_eq!(&second, out);
    }
    let mut once = bytes.to_vec();
    if heif(&mut once).is_ok() {
        assert_eq!(once.len(), bytes.len());
        let mut twice = once.clone();
        assert!(heif(&mut twice).is_ok());
        assert_eq!(twice, once);
    }
});
