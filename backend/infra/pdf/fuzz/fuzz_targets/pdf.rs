//! Any bytes: `clean` gives a file that its check passes and that a second
//! pass does not change, or it names the file locked or signed, or it
//! refuses. A stop inside the PDF library counts as refused: in the
//! browser the module runs in its own worker, and a stop there sends
//! nothing. What must never happen: a written file that the check fails.
#![no_main]

use famichat_pdf::{clean, problems, Outcome};
use libfuzzer_sys::fuzz_target;
use std::panic::{catch_unwind, set_hook};
use std::sync::Once;

static QUIET: Once = Once::new();

fuzz_target!(|data: &[u8]| {
    QUIET.call_once(|| set_hook(Box::new(|_| {})));
    let Ok(Outcome::Clean(out)) = catch_unwind(|| clean(data)) else {
        return;
    };
    let found = problems(&out);
    assert!(found.is_empty(), "{found:?}");
    assert!(clean(&out) == Outcome::Clean(out.clone()), "a second pass changed the file");
});
