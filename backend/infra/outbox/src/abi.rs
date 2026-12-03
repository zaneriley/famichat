//! The boundary to JavaScript: JSON bytes in, JSON bytes out.
//!
//! The browser loads this crate as WebAssembly (`wasm32-unknown-unknown`)
//! with no generated glue. `assets/js/outbox.js` is the only caller.
//!
//! Input:  `{"state": State, "event": Event}`
//! Output: `{"state": State, "effects": [Effect], "stored": [Entry]}`
//!         or `{"error": "..."}` when the input is not valid.

#![allow(
    unsafe_code,
    reason = "the WebAssembly ABI passes raw pointers to and from JavaScript"
)]

use crate::{step, stored_entries, Effect, Entry, Event, State};
use serde::{Deserialize, Serialize};

#[derive(Deserialize)]
struct Input {
    state: State,
    event: Event,
}

#[derive(Serialize)]
struct Output {
    state: State,
    effects: Vec<Effect>,
    stored: Vec<Entry>,
}

#[derive(Serialize)]
struct Failure {
    error: String,
}

/// One step, from JSON to JSON. It does not panic on bad input.
pub fn step_json(input: &[u8]) -> Vec<u8> {
    let output = match serde_json::from_slice::<Input>(input) {
        Ok(Input { state, event }) => {
            let (state, effects) = step(&state, event);
            let stored = stored_entries(&state);
            serde_json::to_vec(&Output {
                state,
                effects,
                stored,
            })
        }
        Err(error) => serde_json::to_vec(&Failure {
            error: error.to_string(),
        }),
    };
    output.unwrap_or_else(|_| br#"{"error":"the result could not be written"}"#.to_vec())
}

fn into_raw(bytes: Vec<u8>) -> *mut u8 {
    Box::into_raw(bytes.into_boxed_slice()).cast::<u8>()
}

/// # Safety
/// `ptr` and `len` must come from one call of [`outbox_alloc`] or
/// [`outbox_step`], and must not be used again.
unsafe fn from_raw(ptr: *mut u8, len: usize) -> Vec<u8> {
    Box::from_raw(core::ptr::slice_from_raw_parts_mut(ptr, len)).into_vec()
}

/// Gives the caller `len` bytes to write the input into.
#[no_mangle]
pub extern "C" fn outbox_alloc(len: usize) -> *mut u8 {
    into_raw(vec![0u8; len])
}

/// Takes back a buffer that the caller got from this module.
///
/// # Safety
/// `ptr` and `len` must be a buffer from [`outbox_alloc`] (with the same
/// `len`) or a result of [`outbox_step`] (with `len` = 4 + the length that
/// its first four bytes give). The buffer must not be used again.
#[no_mangle]
pub unsafe extern "C" fn outbox_free(ptr: *mut u8, len: usize) {
    drop(from_raw(ptr, len));
}

/// Runs one step. Takes the input buffer (and frees it) and returns a new
/// buffer: four bytes of length (little endian), then that many JSON bytes.
///
/// # Safety
/// `ptr` and `len` must be a buffer from [`outbox_alloc`] with the same
/// `len`, filled by the caller. The buffer must not be used again. The
/// caller must free the result with [`outbox_free`].
#[no_mangle]
pub unsafe extern "C" fn outbox_step(ptr: *mut u8, len: usize) -> *mut u8 {
    let input = from_raw(ptr, len);
    let output = step_json(&input);
    let length = u32::try_from(output.len()).unwrap_or(0);
    let body = if length == 0 { &[][..] } else { &output[..] };
    let mut framed = Vec::with_capacity(4 + body.len());
    framed.extend_from_slice(&length.to_le_bytes());
    framed.extend_from_slice(body);
    into_raw(framed)
}
