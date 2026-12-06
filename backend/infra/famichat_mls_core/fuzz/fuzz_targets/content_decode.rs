//! ATT-03, ATT-10, ATT-11: any bytes a member sends. `decode` never panics,
//! and bytes that decode have one meaning: they encode back to themselves.
#![no_main]

use famichat_mls_core::content::{decode, encode};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|bytes: &[u8]| {
    if let Some(event) = decode(bytes) {
        assert_eq!(encode(&event).as_deref(), Some(bytes));
    }
});
