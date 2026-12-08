//! The client core (ADR 013): the MLS member on one device.
//!
//! - `decide`: the pure step function. It says what to do with one input.
//! - `execute`: does it with OpenMLS.
//! - `host`: the JSON interface for a host (browser or test host). It
//!   speaks the server's API.
//! - `store`: what a device keeps between steps, and its provider.
//! - `content`: what a message says, and the fold that turns the log into
//!   what a person sees. Pure, like `decide`.
//! - `blob`: the layout of an encrypted file (padding, segments, nonce and
//!   additional data). Pure, like `decide`.
//! - `metadata`: remove the metadata of a photo before it is sealed.
//!   Pure, like `decide`.
//! - `preview`: the ThumbHash preview of a picture.
//! - `seal`: seal and open a file with AES-256-GCM on that layout.
//! - `wasm`: the browser binding (wasm32 only), built by
//!   `scripts/build-core-wasm.sh`.

pub mod blob;
pub mod content;
pub mod decide;
#[cfg(not(kani))]
pub mod execute;
#[cfg(not(kani))]
pub mod host;
pub mod metadata;
pub mod movie;
#[cfg(not(kani))]
pub mod preview;
#[cfg(not(kani))]
pub mod seal;
#[cfg(not(kani))]
pub mod store;
#[cfg(all(target_arch = "wasm32", not(kani)))]
pub mod wasm;
