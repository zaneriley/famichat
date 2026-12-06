//! The boundary to JavaScript: bytes in, bytes out.
//!
//! The browser loads this crate as WebAssembly (`wasm32-wasip1`: Lepton's
//! encoder reads the clock, which `wasm32-unknown-unknown` does not have)
//! with no generated glue. `assets/js/packing.js` is the only caller and
//! gives the few WASI functions that the standard library asks for.

#![allow(
    unsafe_code,
    reason = "the WebAssembly ABI passes raw pointers to and from JavaScript"
)]

fn into_raw(bytes: Vec<u8>) -> *mut u8 {
    Box::into_raw(bytes.into_boxed_slice()).cast::<u8>()
}

/// # Safety
/// `ptr` and `len` must come from one call of [`packing_alloc`] or
/// [`packing_run`], and must not be used again.
unsafe fn from_raw(ptr: *mut u8, len: usize) -> Vec<u8> {
    // SAFETY: the caller gives a buffer that `into_raw` made, with its length.
    unsafe { Box::from_raw(core::ptr::slice_from_raw_parts_mut(ptr, len)).into_vec() }
}

/// Gives the caller `len` bytes to write the input into.
#[no_mangle]
pub extern "C" fn packing_alloc(len: usize) -> *mut u8 {
    into_raw(vec![0u8; len])
}

/// Takes back a buffer that the caller got from this module.
///
/// # Safety
/// `ptr` and `len` must be a buffer from [`packing_alloc`] (with the same
/// `len`) or a result of [`packing_run`] (with `len` = 4 + the length that
/// its first four bytes give). The buffer must not be used again.
#[no_mangle]
pub unsafe extern "C" fn packing_free(ptr: *mut u8, len: usize) {
    // SAFETY: as this function's contract says.
    drop(unsafe { from_raw(ptr, len) });
}

/// Packs (`unpack` = 0) or unpacks (`unpack` = 1) the input. Takes the input
/// buffer (and frees it) and returns a new buffer: four bytes of length
/// (little endian), then that many bytes. Length 0 means refused.
///
/// # Safety
/// `ptr` and `len` must be a buffer from [`packing_alloc`] with the same
/// `len`, filled by the caller. The buffer must not be used again. The
/// caller must free the result with [`packing_free`].
#[no_mangle]
pub unsafe extern "C" fn packing_run(ptr: *mut u8, len: usize, unpack: u32) -> *mut u8 {
    // SAFETY: as this function's contract says.
    let input = unsafe { from_raw(ptr, len) };
    let output = if unpack == 0 {
        crate::pack(&input)
    } else {
        crate::unpack(&input)
    }
    .unwrap_or_default();
    let length = u32::try_from(output.len()).unwrap_or(0);
    let body = if length == 0 { &[][..] } else { &output[..] };
    let mut framed = Vec::with_capacity(4 + body.len());
    framed.extend_from_slice(&length.to_le_bytes());
    framed.extend_from_slice(body);
    into_raw(framed)
}
