//! Famichat server: checks MLS commits and KeyPackages (step S3, ADR 013).
//!
//! Each check is a pure function of its bytes: the caller keeps the state of
//! a group and passes it in. The crate `famichat_mls_validator_nif` gives these
//! functions to Elixir as `Famichat.Chat.MlsValidator`. This crate has no NIF
//! code, so that `cargo test` links without the Erlang runtime.

pub mod check;
