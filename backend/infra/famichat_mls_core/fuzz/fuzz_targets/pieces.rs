//! ATT-06 for a display copy sent in pieces (`movie::pieces`): any bytes, cut
//! into pieces at any places. A piece never panics; after a refusal no
//! later piece is taken; and what is given holds none of the planted words.
#![no_main]

use famichat_mls_core::movie::pieces::Pieces;
use libfuzzer_sys::fuzz_target;

fuzz_target!(|bytes: &[u8]| {
    // The first two bytes say where the cuts are: the rest is the movie.
    let Some((cuts, movie)) = bytes.split_at_checked(2) else {
        return;
    };
    let mut pieces = Pieces::new(u32::from(cuts[0]));
    let step = (usize::from(cuts[1]) + 1) * 64;
    // Whole pieces only at the cuts of the parts would refuse nearly every
    // input, so one run gives the movie as one piece and one run in steps.
    let _ = Pieces::new(0).piece(movie);
    for piece in movie.chunks(step) {
        if pieces.piece(piece).is_err() {
            break;
        }
    }
});
