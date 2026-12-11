//! The boundary to JavaScript: bytes in, bytes out.
//!
//! The browser loads this crate as WebAssembly (`wasm32-wasip1`: the PDF
//! library's dependencies ask for random bytes, which
//! `wasm32-unknown-unknown` does not have) with no generated glue.
//! `assets/wasm/pdf/run.js` is the only caller and gives the few WASI
//! functions that the standard library asks for.

#![allow(
    unsafe_code,
    reason = "the WebAssembly ABI passes raw pointers to and from JavaScript"
)]

use crate::Outcome;

fn into_raw(bytes: Vec<u8>) -> *mut u8 {
    Box::into_raw(bytes.into_boxed_slice()).cast::<u8>()
}

/// # Safety
/// `ptr` and `len` must come from one call of [`pdf_alloc`] or
/// [`pdf_run`], and must not be used again.
unsafe fn from_raw(ptr: *mut u8, len: usize) -> Vec<u8> {
    // SAFETY: the caller gives a buffer that `into_raw` made, with its length.
    unsafe { Box::from_raw(core::ptr::slice_from_raw_parts_mut(ptr, len)).into_vec() }
}

/// Gives the caller `len` bytes to write the input into.
#[no_mangle]
pub extern "C" fn pdf_alloc(len: usize) -> *mut u8 {
    into_raw(vec![0u8; len])
}

/// Takes back a buffer that the caller got from this module.
///
/// # Safety
/// `ptr` and `len` must be a buffer from [`pdf_alloc`] (with the same
/// `len`) or a result of [`pdf_run`] (with `len` = 5 + the length that its
/// bytes 1 to 4 give). The buffer must not be used again.
#[no_mangle]
pub unsafe extern "C" fn pdf_free(ptr: *mut u8, len: usize) {
    // SAFETY: as this function's contract says.
    drop(unsafe { from_raw(ptr, len) });
}

/// Cleans the input. Takes the input buffer (and frees it) and returns a
/// new buffer: one byte that says what happened (0 refused, 1 cleaned,
/// 2 locked: send as it is, 3 signed: send as it is), four bytes of length
/// (little endian), then that many bytes (the new file when cleaned, else
/// none).
///
/// # Safety
/// `ptr` and `len` must be a buffer from [`pdf_alloc`] with the same
/// `len`, filled by the caller. The buffer must not be used again. The
/// caller must free the result with [`pdf_free`].
#[no_mangle]
pub unsafe extern "C" fn pdf_run(ptr: *mut u8, len: usize) -> *mut u8 {
    // SAFETY: as this function's contract says.
    let input = unsafe { from_raw(ptr, len) };
    // A cleaned file comes with room for the five bytes before it.
    let (what, mut framed) = match crate::clean_owned(input, 5) {
        Outcome::Clean(bytes) if u32::try_from(bytes.len().saturating_sub(5)).is_ok() => {
            (1_u8, bytes)
        }
        Outcome::Locked => (2, vec![0; 5]),
        Outcome::Signed => (3, vec![0; 5]),
        Outcome::Clean(_) | Outcome::Refused => (0, vec![0; 5]),
    };
    let length = u32::try_from(framed.len().saturating_sub(5)).unwrap_or(0);
    if let Some(first) = framed.first_mut() {
        *first = what;
    }
    if let Some(place) = framed.get_mut(1..5) {
        place.copy_from_slice(&length.to_le_bytes());
    }
    framed.shrink_to_fit();
    into_raw(framed)
}
