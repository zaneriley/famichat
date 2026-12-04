//! The trace of a run: every byte string that a device sends.

use super::hash_parts;

/// One sent byte string: its kind, the sender, and the SHA-256 of the bytes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TraceEntry {
    pub kind: &'static str,
    pub sender: String,
    pub len: usize,
    pub digest: [u8; 32],
}

/// The ordered list of all sent byte strings of a run. Two runs from the same
/// seed must give the same trace, byte for byte.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Trace {
    entries: Vec<TraceEntry>,
}

impl Trace {
    pub fn new() -> Self {
        Self::default()
    }

    /// Records one sent byte string. `kind` is `key_package`, `commit`,
    /// `welcome` or `message`.
    pub fn record(&mut self, kind: &'static str, sender: &str, bytes: &[u8]) {
        self.entries.push(TraceEntry {
            kind,
            sender: sender.to_owned(),
            len: bytes.len(),
            digest: hash_parts("famichat-sim/trace-entry", &[bytes]),
        });
    }

    pub fn entries(&self) -> &[TraceEntry] {
        &self.entries
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// One hash over the whole trace, in order.
    pub fn digest(&self) -> [u8; 32] {
        let mut acc = [0u8; 32];
        for entry in &self.entries {
            acc = hash_parts(
                "famichat-sim/trace",
                &[
                    &acc,
                    entry.kind.as_bytes(),
                    entry.sender.as_bytes(),
                    &entry.digest,
                ],
            );
        }
        acc
    }

    /// The positions where two traces differ. Empty if they are the same.
    pub fn diff(&self, other: &Trace) -> Vec<usize> {
        let longest = self.entries.len().max(other.entries.len());
        (0..longest)
            .filter(|&i| self.entries.get(i) != other.entries.get(i))
            .collect()
    }
}
