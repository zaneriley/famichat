//! ATT-01: a sealed file. Any file opens again to itself, whole (`open`) and
//! segment by segment (`Opener`); any other bytes given as a blob, a
//! segment, a key, a hash or a size never panic and never open.
#![no_main]

use famichat_mls_core::blob::layout;
use famichat_mls_core::seal::{open, seal, Opener};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|bytes: &[u8]| {
    // 1. Honest: seal, then open both ways.
    let Some(sealed) = seal(bytes) else { return };
    assert_eq!(
        open(&sealed.key, &sealed.sha256, sealed.size, &sealed.blob).as_deref(),
        Some(bytes)
    );
    let l = layout(sealed.size).expect("a sealed size has a layout");
    let mut opener = Opener::new(&sealed.key, &sealed.sha256, sealed.size).expect("layout");
    let mut whole = Vec::new();
    for i in 0..l.count {
        let r = l.sealed_range(i).expect("segment");
        let (from, to) = (r.start as usize, r.end as usize);
        whole.extend(opener.push(&sealed.blob[from..to]).expect("opens"));
    }
    assert!(opener.finish());
    assert_eq!(whole, bytes);

    // 2. Hostile: the input read as key, hash, size and blob.
    if bytes.len() >= 72 {
        let key: [u8; 32] = bytes[0..32].try_into().expect("32");
        let sha: [u8; 32] = bytes[32..64].try_into().expect("32");
        let size = u64::from_be_bytes(bytes[64..72].try_into().expect("8"));
        // A claimed size must not make `open` take memory for it.
        assert_eq!(open(&key, &sha, size, &bytes[72..]), None);
        if let Some(mut o) = Opener::new(&key, &sha, size) {
            assert_eq!(o.push(&bytes[72..]), None);
            assert!(!o.finish());
        }
    }
    // 3. One changed byte of the blob never opens.
    if let Some(first) = bytes.first() {
        let mut blob = sealed.blob.clone();
        let at = usize::from(*first) % blob.len();
        blob[at] ^= 1;
        assert_eq!(open(&sealed.key, &sealed.sha256, sealed.size, &blob), None);
    }
});
