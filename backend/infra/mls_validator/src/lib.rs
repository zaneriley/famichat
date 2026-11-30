//! Famichat server: checks MLS commits and KeyPackages (step S3, ADR 013).
//!
//! The NIF functions of `Famichat.Chat.MlsValidator`. Each one is a pure
//! function of its bytes: the caller keeps the state of a group and passes it
//! in. They run on a dirty CPU scheduler. A panic becomes an Erlang exception
//! (the release profile keeps `panic = "unwind"` for this reason).
//!
//! Return values:
//!
//!   * `{:ok, value}` or `{:error, code, detail}`, where `code` is an atom from
//!     `check::Error::code` and `detail` is text for logs.
//!   * Devices are named by their MLS signature keys (binaries).
//!
//! The NIF wrapper is behind the `nif` feature, which the Mix build turns on.
//! Without it the crate has no rustler symbols, so `cargo test` can link.

pub mod check;

#[cfg(feature = "nif")]
mod nif;
