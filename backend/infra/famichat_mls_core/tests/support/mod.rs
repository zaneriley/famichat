//! Shared parts for the integration tests.
//!
//! Each test file compiles this module on its own and uses a part of it.
#![allow(
    dead_code,
    reason = "each test file compiles this module on its own and uses a part of it"
)]

pub mod model_server;
