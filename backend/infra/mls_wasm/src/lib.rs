//! The client core (ADR 013): the MLS member on one device.
//!
//! - `decide`: the pure step function. It says what to do with one input.
//! - `execute`: does it with OpenMLS.
//!
//! The browser binding is not built yet. Until then the crate is checked for
//! `wasm32-unknown-unknown` (`./run wasm:check`) and tested with `cargo test`.

pub mod decide;
#[cfg(not(kani))]
pub mod execute;
