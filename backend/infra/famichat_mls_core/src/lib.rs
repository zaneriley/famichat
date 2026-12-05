//! The client core (ADR 013): the MLS member on one device.
//!
//! - `decide`: the pure step function. It says what to do with one input.
//! - `execute`: does it with OpenMLS.
//! - `host`: the JSON interface for a host (browser or test host). It
//!   speaks the server's API.
//! - `store`: what a device keeps between steps, and its provider.
//! - `content`: what a message says, and the fold that turns the log into
//!   what a person sees. Pure, like `decide`.
//!
//! The browser binding is not built yet. Until then the crate is checked for
//! `wasm32-unknown-unknown` (`./run wasm:check`) and tested with `cargo test`.

pub mod content;
pub mod decide;
#[cfg(not(kani))]
pub mod execute;
#[cfg(not(kani))]
pub mod host;
#[cfg(not(kani))]
pub mod store;
