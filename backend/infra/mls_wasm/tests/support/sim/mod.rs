//! The simulator base: test code only.
//!
//! - `provider`: `SimProvider`, an OpenMLS provider whose random bytes come
//!   from a device seed, with a recorder for AEAD keys.
//! - `clock`: `SimClock` (virtual time) and `SimRng` (seeded scheduler RNG).
//! - `device`: `TestDevice`, a thin device that drives a real `MlsGroup`.
//! - `trace`: a hash over every byte string that a run sends.
//! - `world`: the devices of one run and the conversation log.
//! - `scenario`: the scripted scenario of the repeat test and the checks.
//!
//! Each test file declares this module with
//! `#[path = "support/sim/mod.rs"] mod sim;`.

// Each test binary compiles its own copy and uses only a part of it.
#![allow(
    dead_code,
    unused_imports,
    reason = "each test binary compiles its own copy and uses only a part of it"
)]

pub mod clock;
pub mod device;
pub mod provider;
pub mod scenario;
pub mod trace;
pub mod world;

pub use clock::{SimClock, SimRng};
pub use device::{CommitOut, DeviceError, DeviceSnapshot, Processed, TestDevice};
pub use provider::{Recorder, SimProvider};
pub use trace::Trace;
pub use world::World;

use sha2::{Digest, Sha256};

/// SHA-256 over a domain label and a list of parts. Each part has a length
/// prefix, so two different lists never give the same input.
pub fn hash_parts(domain: &str, parts: &[&[u8]]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update((domain.len() as u64).to_be_bytes());
    hasher.update(domain.as_bytes());
    for part in parts {
        hasher.update((part.len() as u64).to_be_bytes());
        hasher.update(part);
    }
    hasher.finalize().into()
}

/// Lower-case hex, for test output.
pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
