//! Virtual time and the seeded scheduler RNG.

use std::sync::{
    atomic::{AtomicU64, Ordering},
    Arc,
};

use rand_chacha::{
    rand_core::{Rng, SeedableRng},
    ChaCha20Rng,
};

/// The virtual time at the start of each run: 2025-01-01T00:00:00Z, in
/// milliseconds since the Unix epoch.
pub const SIM_START_MS: u64 = 1_735_689_600_000;

/// A clock that moves only when a test moves it.
///
/// A clone is a handle to the same clock. All devices of one run share one
/// clock, and each device gives its time to OpenMLS for the lifetime checks
/// (see `device.rs`). The client core will take `now` as an input later.
#[derive(Debug, Clone)]
pub struct SimClock {
    now_ms: Arc<AtomicU64>,
}

impl SimClock {
    pub fn new() -> Self {
        Self {
            now_ms: Arc::new(AtomicU64::new(SIM_START_MS)),
        }
    }

    pub fn now_ms(&self) -> u64 {
        self.now_ms.load(Ordering::SeqCst)
    }

    pub fn now_secs(&self) -> u64 {
        self.now_ms() / 1000
    }

    /// Moves the clock forward. The clock never goes back.
    pub fn advance_ms(&self, ms: u64) {
        self.now_ms.fetch_add(ms, Ordering::SeqCst);
    }

    pub fn advance_secs(&self, secs: u64) {
        self.advance_ms(secs * 1000);
    }
}

impl Default for SimClock {
    fn default() -> Self {
        Self::new()
    }
}

/// The RNG of the scheduler: it picks the next device, the next operation and
/// the next fault. It is separate from the random bytes of each device, so a
/// change in the schedule does not change the keys of a device.
#[derive(Debug, Clone)]
pub struct SimRng {
    rng: ChaCha20Rng,
}

impl SimRng {
    pub fn from_seed(seed: u64) -> Self {
        Self {
            rng: ChaCha20Rng::seed_from_u64(seed),
        }
    }

    pub fn next_u64(&mut self) -> u64 {
        self.rng.next_u64()
    }

    /// A value in `0..bound`, with no modulo bias. `bound` must not be 0.
    pub fn below(&mut self, bound: u64) -> u64 {
        assert!(bound > 0, "bound must not be 0");
        let zone = u64::MAX - (u64::MAX % bound);
        loop {
            let value = self.rng.next_u64();
            if value < zone {
                return value % bound;
            }
        }
    }

    /// True with probability `numerator / denominator`.
    pub fn chance(&mut self, numerator: u64, denominator: u64) -> bool {
        self.below(denominator) < numerator
    }

    /// An index into a slice of length `len`. `len` must not be 0.
    pub fn index(&mut self, len: usize) -> usize {
        self.below(len as u64) as usize
    }

    /// Puts the items in a random order (Fisher-Yates).
    pub fn shuffle<T>(&mut self, items: &mut [T]) {
        for i in (1..items.len()).rev() {
            let j = self.index(i + 1);
            items.swap(i, j);
        }
    }
}
