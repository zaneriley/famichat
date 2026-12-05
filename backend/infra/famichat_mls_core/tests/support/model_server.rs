//! A model of the server for one conversation, as pure Rust.
//!
//! It holds the rules that the client core depends on:
//!
//! - D1: one commit for each epoch. A commit moves the epoch by one.
//! - D2: a message only for the current epoch. If not, `stale` with the
//!   current epoch and the roster.
//! - D3: a KeyPackage is given one time. The last-resort KeyPackage is the
//!   exception.
//! - D5: `stale` for each message while a device that left the roster has no
//!   commit row that removes it.
//! - D8: a post with a client message id that is in the log returns the
//!   stored row.
//! - The server writes its own system rows, such as "a person joined", at
//!   any time. They have no MLS content and change no epoch.
//! - A group starts again (ADR 013): while no device of the group is in
//!   the roster (`orphaned`), the server takes a commit for epoch 0, the
//!   first commit of a new group. The epoch starts again from it.
//! - CNV-11: after the row that closes the group, the server takes no
//!   message or commit (`closed`). A repeated post still gets its stored
//!   row (D8), as the Elixir server does.
//!
//! The model has no table of group members. It reads what the commit rows say.

use std::collections::BTreeMap;
use std::rc::Rc;

use famichat_mls_core::decide::{
    ClientMessageId, DeviceId, DeviceSet, Epoch, LogPosition, LogRow, Roster, RowKind,
};

/// A person. A device belongs to one person and never moves.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct UserId(pub u8);

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum KeyPackageId {
    OneTime(DeviceId, u8),
    LastResort(DeviceId),
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct Device {
    user: UserId,
    active: bool,
    /// One-time KeyPackages that were uploaded.
    uploaded: u8,
    /// One-time KeyPackages that were given out.
    claimed: u8,
}

/// A post of one row. The model keeps the KeyPackage ids of a commit so
/// that a test can check that none is used two times.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Post {
    pub sender: DeviceId,
    pub id: ClientMessageId,
    pub epoch: Epoch,
    pub kind: RowKind,
    pub key_packages: Vec<KeyPackageId>,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct StoredRow {
    pub row: LogRow,
    pub key_packages: Vec<KeyPackageId>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Answer {
    /// The row is in the log. `new` is false when it was there before (D8).
    Stored { row: LogRow, new: bool },
    Stale {
        epoch: Epoch,
        roster: DeviceSet,
        orphaned: Option<LogPosition>,
    },
    /// The sender is not an active device of the conversation.
    NotAllowed,
    /// The group is closed (CNV-11).
    Closed,
}

/// The Welcome that a commit row holds for one added device.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Welcome {
    pub position: LogPosition,
    pub epoch: Epoch,
    pub members: DeviceSet,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Hash)]
pub struct ModelServer {
    // Shared, so that a copy of the server is cheap for a search.
    devices: Rc<BTreeMap<DeviceId, Device>>,
    log: Rc<Vec<StoredRow>>,
    security_epoch: u64,
}

impl ModelServer {
    pub fn new() -> Self {
        Self::default()
    }

    /// Enrol a device of a person in the conversation. The device uploads
    /// `one_time` KeyPackages and one last-resort KeyPackage.
    pub fn enrol(&mut self, device: DeviceId, user: UserId, one_time: u8) {
        assert!(
            !self.devices.contains_key(&device),
            "a device id is enrolled one time and never moves"
        );
        Rc::make_mut(&mut self.devices).insert(
            device,
            Device {
                user,
                active: true,
                uploaded: one_time,
                claimed: 0,
            },
        );
    }

    /// Remove a device. It leaves the roster and does not come back.
    pub fn remove_device(&mut self, device: DeviceId) {
        if let Some(found) = Rc::make_mut(&mut self.devices).get_mut(&device) {
            found.active = false;
        }
    }

    pub fn is_active(&self, device: DeviceId) -> bool {
        self.devices.get(&device).is_some_and(|d| d.active)
    }

    pub fn security_epoch(&self) -> Epoch {
        Epoch::new(self.security_epoch)
    }

    pub fn log(&self) -> &[StoredRow] {
        &self.log
    }

    pub fn row_at(&self, position: LogPosition) -> Option<&LogRow> {
        let index = usize::try_from(position.get()).ok()?;
        self.log.get(index).map(|stored| &stored.row)
    }

    /// The roster: the active devices of the people in the conversation.
    pub fn roster(&self) -> DeviceSet {
        let active = self.devices.iter().filter(|(_, d)| d.active);
        active.map(|(id, _)| *id).collect()
    }

    /// The roster as one device gets it.
    pub fn roster_for(&self, device: DeviceId) -> Roster {
        let user = self.devices.get(&device).map(|d| d.user);
        let own_person = self
            .devices
            .iter()
            .filter(|(_, d)| d.active && Some(d.user) == user);
        Roster {
            devices: self.roster(),
            own_person: own_person.map(|(id, _)| *id).collect(),
            orphaned: self.orphaned().then(|| self.end()),
        }
    }

    /// The group after the first `rows` rows, as the commit rows say.
    pub fn group_after(&self, rows: usize) -> DeviceSet {
        let mut group = DeviceSet::new();
        for stored in self.log.iter().take(rows) {
            if let RowKind::Commit { adds, removes } = &stored.row.kind {
                // A commit for epoch 0 starts a group: the device that makes
                // it made the group.
                if stored.row.epoch == Epoch::new(0) {
                    group = DeviceSet::new();
                    group.insert(stored.row.sender);
                }
                group = group.union(adds).minus(removes);
            }
        }
        group
    }

    pub fn group(&self) -> DeviceSet {
        self.group_after(self.log.len())
    }

    /// The epoch after the first `rows` rows: the number of commits since
    /// the last commit for epoch 0, which starts a group.
    pub fn epoch_after(&self, rows: usize) -> Epoch {
        let mut epoch = 0;
        for stored in self.log.iter().take(rows) {
            if stored.row.starts_group() {
                epoch = 0;
            }
            if matches!(stored.row.kind, RowKind::Commit { .. }) {
                epoch += 1;
            }
        }
        Epoch::new(epoch)
    }

    /// The number of commit rows in the first `rows` rows.
    pub fn commits_in(&self, rows: usize) -> u64 {
        let commits = self.log.iter().take(rows);
        commits
            .filter(|s| matches!(s.row.kind, RowKind::Commit { .. }))
            .count() as u64
    }

    /// True when the log has a group and none of its devices is in the
    /// roster: a roster device may start the group again.
    pub fn orphaned(&self) -> bool {
        let has_group = self
            .log
            .iter()
            .any(|s| matches!(s.row.kind, RowKind::Commit { .. }));
        has_group && self.group().is_disjoint(&self.roster())
    }

    /// D5: true while a device that left the roster has no commit row that
    /// removes it.
    pub fn removal_open(&self) -> bool {
        !self.group().is_subset(&self.roster())
    }

    /// Give one KeyPackage for each asked device that is in the roster (D3).
    pub fn claim(&mut self, by: DeviceId, devices: &DeviceSet) -> Vec<KeyPackageId> {
        if !self.is_active(by) {
            return Vec::new();
        }
        let mut given = Vec::new();
        let known = Rc::make_mut(&mut self.devices);
        for id in devices.iter() {
            let Some(device) = known.get_mut(&id).filter(|d| d.active) else {
                continue;
            };
            if device.claimed < device.uploaded {
                given.push(KeyPackageId::OneTime(id, device.claimed));
                device.claimed += 1;
            } else {
                given.push(KeyPackageId::LastResort(id));
            }
        }
        given
    }

    pub fn post(&mut self, post: Post) -> Answer {
        if !self.is_active(post.sender) {
            return Answer::NotAllowed;
        }
        // D8: a known client message id returns the stored row.
        let posted =
            |s: &&StoredRow| !matches!(s.row.kind, RowKind::System { .. }) && s.row.id == post.id;
        if let Some(stored) = self.log.iter().find(posted) {
            return Answer::Stored {
                row: stored.row.clone(),
                new: false,
            };
        }
        if self.is_closed() {
            return Answer::Closed;
        }
        // D1 and D2: the epoch of the post must be the current epoch.
        // D5: no message while a removal is open.
        let is_message = post.kind == RowKind::Message;
        // A group starts again: a commit for epoch 0, only while orphaned.
        let starts_again = !is_message && post.epoch == Epoch::new(0) && self.orphaned();
        if starts_again {
            self.security_epoch = 0;
        }
        if post.epoch != self.security_epoch() || (is_message && self.removal_open()) {
            return Answer::Stale {
                epoch: self.security_epoch(),
                roster: self.roster(),
                orphaned: self.orphaned().then(|| self.end()),
            };
        }
        let row = LogRow {
            position: LogPosition::new(self.log.len() as u64),
            epoch: post.epoch,
            sender: post.sender,
            id: post.id,
            kind: post.kind,
        };
        if !is_message {
            // D1: the epoch moves by one together with the commit row.
            self.security_epoch += 1;
        }
        Rc::make_mut(&mut self.log).push(StoredRow {
            row: row.clone(),
            key_packages: post.key_packages,
        });
        Answer::Stored { row, new: true }
    }

    /// The server writes a system row, such as "a person joined". Clients
    /// get only its position.
    pub fn write_system_row(&mut self) -> LogRow {
        self.write(LogRow::system(self.end()))
    }

    /// An admin closes the group (CNV-11). The server writes the close row
    /// one time; after it, no message or commit.
    pub fn close(&mut self) -> LogRow {
        assert!(!self.is_closed(), "a group closes one time");
        self.write(LogRow::close(self.end()))
    }

    /// The sender unsends the first message in the log (MSG-09). The server
    /// erases it: the row keeps its position and client message id only.
    /// Returns the tombstone, or `None` when the log has no message.
    pub fn unsend_first_message(&mut self) -> Option<LogRow> {
        let log = Rc::make_mut(&mut self.log);
        let stored = log.iter_mut().find(|s| s.row.kind == RowKind::Message)?;
        stored.row = LogRow::tombstone(stored.row.position, stored.row.id);
        Some(stored.row.clone())
    }

    /// A message `id` that was stored and erased before anyone read it: the
    /// log gets its tombstone at the end.
    pub fn write_tombstone(&mut self, id: ClientMessageId) -> LogRow {
        self.write(LogRow::tombstone(self.end(), id))
    }

    pub fn is_closed(&self) -> bool {
        self.log
            .iter()
            .any(|s| s.row.kind == RowKind::System { closes: true })
    }

    fn end(&self) -> LogPosition {
        LogPosition::new(self.log.len() as u64)
    }

    fn write(&mut self, row: LogRow) -> LogRow {
        Rc::make_mut(&mut self.log).push(StoredRow {
            row: row.clone(),
            key_packages: Vec::new(),
        });
        row
    }

    /// The Welcomes for one device. Only an active device gets them.
    pub fn welcomes(&self, device: DeviceId) -> Vec<Welcome> {
        if !self.is_active(device) {
            return Vec::new();
        }
        let mut found = Vec::new();
        for (index, stored) in self.log.iter().enumerate() {
            let RowKind::Commit { adds, .. } = &stored.row.kind else {
                continue;
            };
            if adds.contains(device) {
                found.push(Welcome {
                    position: stored.row.position,
                    epoch: Epoch::new(stored.row.epoch.get() + 1),
                    members: self.group_after(index + 1),
                });
            }
        }
        found
    }
}
