//! `World`: the devices of one run, the conversation log, and the trace.
//!
//! There is no model server here yet. The test plays the server: it says
//! which commit takes an epoch (`accept`) and who reads which row (`deliver`).

use std::{collections::BTreeMap, sync::Arc};

use super::{
    clock::SimClock,
    device::{
        CommitOut, DeviceError, DeviceSnapshot, KeyPackageOut, MemberView, Processed, TestDevice,
    },
    hash_parts,
    provider::Recorder,
    trace::Trace,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RowKind {
    Commit,
    Message,
}

/// One row of the conversation log.
#[derive(Debug, Clone)]
pub struct LogRow {
    pub kind: RowKind,
    pub sender: String,
    /// The epoch of the sender when it made the row.
    pub epoch: u64,
    pub bytes: Vec<u8>,
    /// The plain text of a message. The test keeps it to check each read.
    pub plaintext: Option<Vec<u8>>,
}

/// What one device reports when it gets to an epoch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EpochReport {
    pub device: String,
    pub epoch: u64,
    pub authenticator: Vec<u8>,
    pub members: Vec<MemberView>,
}

pub struct World {
    seed: u64,
    pub recorder: Arc<Recorder>,
    /// The one clock of the run. Each device reads it.
    pub clock: SimClock,
    pub devices: BTreeMap<String, TestDevice>,
    pub trace: Trace,
    pub log: Vec<LogRow>,
    /// Each Welcome that a device sent, in order.
    pub welcomes: Vec<Vec<u8>>,
    pub reports: Vec<EpochReport>,
}

/// The seed of one device: a hash of the run seed and the device name.
pub fn device_seed(run_seed: u64, name: &str) -> u64 {
    let digest = hash_parts(
        "famichat-sim/device-seed",
        &[&run_seed.to_be_bytes(), name.as_bytes()],
    );
    u64::from_be_bytes(digest[..8].try_into().expect("8 bytes"))
}

impl World {
    pub fn new(seed: u64) -> Self {
        Self {
            seed,
            recorder: Recorder::new(),
            clock: SimClock::new(),
            devices: BTreeMap::new(),
            trace: Trace::new(),
            log: Vec::new(),
            welcomes: Vec::new(),
            reports: Vec::new(),
        }
    }

    pub fn add_device(&mut self, name: &str) {
        let device = TestDevice::new(
            name,
            device_seed(self.seed, name),
            self.recorder.clone(),
            self.clock.clone(),
        );
        self.devices.insert(name.to_owned(), device);
    }

    pub fn device(&self, name: &str) -> &TestDevice {
        self.devices.get(name).expect("device exists")
    }

    pub fn device_mut(&mut self, name: &str) -> &mut TestDevice {
        self.devices.get_mut(name).expect("device exists")
    }

    /// The device makes a KeyPackage and uploads it.
    pub fn upload_key_package(&mut self, name: &str, last_resort: bool) -> KeyPackageOut {
        let device = self.device(name);
        let key_package = if last_resort {
            device.last_resort_key_package()
        } else {
            device.key_package()
        };
        self.trace.record("key_package", name, &key_package.bytes);
        key_package
    }

    pub fn create_conversation(&mut self, name: &str, conversation_id: &[u8]) {
        self.device_mut(name).create_conversation(conversation_id);
        self.report(name);
    }

    fn record_commit(&mut self, name: &str, out: &CommitOut) {
        self.trace.record("commit", name, &out.commit);
        if let Some(welcome) = &out.welcome {
            self.trace.record("welcome", name, welcome);
            self.welcomes.push(welcome.clone());
        }
    }

    /// The device makes a commit that adds devices and sends it. The commit
    /// stays pending.
    pub fn commit_add(&mut self, name: &str, key_packages: &[&KeyPackageOut]) -> CommitOut {
        let bytes: Vec<&[u8]> = key_packages.iter().map(|k| k.bytes.as_slice()).collect();
        let out = self.device_mut(name).commit_add(&bytes).expect("add");
        self.record_commit(name, &out);
        out
    }

    pub fn commit_remove(&mut self, name: &str, removed: &[&str]) -> CommitOut {
        let out = self
            .device_mut(name)
            .commit_remove(removed)
            .expect("remove");
        self.record_commit(name, &out);
        out
    }

    pub fn commit_update(&mut self, name: &str) -> CommitOut {
        let out = self.device_mut(name).commit_update().expect("update");
        self.record_commit(name, &out);
        out
    }

    /// The server accepts the commit: it becomes a row of the conversation
    /// log. The sender reads it there and applies its pending commit.
    /// Returns the position of the row.
    pub fn accept(&mut self, name: &str, out: &CommitOut) -> usize {
        let epoch = self.device(name).epoch().expect("epoch");
        self.log.push(LogRow {
            kind: RowKind::Commit,
            sender: name.to_owned(),
            epoch,
            bytes: out.commit.clone(),
            plaintext: None,
        });
        self.device_mut(name).merge_pending().expect("merge");
        self.report(name);
        self.log.len() - 1
    }

    pub fn join(&mut self, name: &str, welcome: &[u8]) {
        self.device_mut(name).join(welcome).expect("join");
        self.report(name);
    }

    /// The device encrypts a message and the server accepts it. Returns the
    /// position of the row.
    pub fn send(&mut self, name: &str, plaintext: &[u8]) -> usize {
        let epoch = self.device(name).epoch().expect("epoch");
        let bytes = self.device_mut(name).encrypt(plaintext).expect("encrypt");
        self.trace.record("message", name, &bytes);
        self.log.push(LogRow {
            kind: RowKind::Message,
            sender: name.to_owned(),
            epoch,
            bytes,
            plaintext: Some(plaintext.to_vec()),
        });
        self.log.len() - 1
    }

    /// Each named device reads the row. A read must succeed, and a message
    /// must give the plain text that the sender wrote.
    pub fn deliver(&mut self, row: usize, to: &[&str]) {
        for name in to {
            let log_row = self.log[row].clone();
            let processed = self
                .device_mut(name)
                .process(&log_row.bytes)
                .unwrap_or_else(|e| panic!("{name} failed to read row {row}: {e:?}"));
            match (log_row.kind, processed) {
                (RowKind::Message, Processed::Message(text)) => {
                    assert_eq!(Some(text), log_row.plaintext, "{name} read row {row}");
                }
                (RowKind::Commit, Processed::Commit { self_removed }) => {
                    if !self_removed {
                        self.report(name);
                    }
                }
                (kind, other) => panic!("{name} read row {row} ({kind:?}) as {other:?}"),
            }
        }
    }

    /// One device reads the row. The read may fail: the caller checks it.
    pub fn read(&mut self, row: usize, name: &str) -> Result<Processed, DeviceError> {
        let bytes = self.log[row].bytes.clone();
        self.device_mut(name).process(&bytes)
    }

    /// Records the epoch, the epoch authenticator and the member list that
    /// the device has now.
    pub fn report(&mut self, name: &str) {
        let device = self.device(name);
        let report = EpochReport {
            device: name.to_owned(),
            epoch: device.epoch().expect("epoch"),
            authenticator: device.epoch_authenticator().expect("authenticator"),
            members: device.members().expect("members"),
        };
        self.reports.push(report);
    }

    pub fn snapshot(&self, name: &str) -> DeviceSnapshot {
        self.device(name).snapshot()
    }

    /// Stops the device and starts it again from its saved state, with the
    /// next incarnation.
    pub fn restart(&mut self, name: &str) {
        let snapshot = self.snapshot(name);
        let next = snapshot.incarnation + 1;
        let device =
            TestDevice::restore(&snapshot, next, self.recorder.clone(), self.clock.clone())
                .expect("restart");
        self.devices.insert(name.to_owned(), device);
    }
}
