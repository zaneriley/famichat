//! The decision part of the client core.
//!
//! `decide` is a pure step function. The caller gives the saved state of one
//! conversation and one input. It gets back the changed state and a list of
//! effects. The caller saves the state, and only then carries out the effects.
//!
//! This module has no OpenMLS type, no cryptography, no input or output, no
//! clock and no random source. The execution part and the host do that work.
//!
//! Each rule names the property it holds (C1, C3, C4, C6, C9) from the
//! verification strategy, a rule for server rows (E1, E2, E3), or a rule for
//! a group that starts again (R1, R2, R3).
//!
//! A group starts again (ADR 013, "A group with no device left") when no
//! device of the group is in the roster. A roster device then makes a new
//! group: a new first commit, for epoch 0. In the log a commit for epoch 0
//! is the start of a group:
//!
//! - R1: a client whose group has not started in the log (a member at
//!   epoch 0) moves past every row until a commit for epoch 0. Its own is
//!   the start of its group. Another device's means that device won: the
//!   client leaves its group and waits for a Welcome.
//! - R2: a member of a started group that is not in the roster and reads a
//!   commit for epoch 0 leaves its group and waits for the Welcome of the
//!   new one. A member in the roster stops: the server cannot have taken
//!   that commit, so it is an old one given again.
//! - R3: a client outside the group, in the roster, that reads that the
//!   group is orphaned makes a new group. The roster answer gives the end
//!   of the log at that time; the client moves past every row before it,
//!   so the first commit of the old group is not read as a new start.

#![deny(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic
)]

/// A counter that can only go up, one step at a time, with a checked step.
macro_rules! counter {
    ($(#[$doc:meta])* $name:ident) => {
        $(#[$doc])*
        #[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub struct $name(u64);

        impl $name {
            pub const fn new(value: u64) -> Self {
                Self(value)
            }

            pub const fn get(self) -> u64 {
                self.0
            }

            /// The next value, or `None` at the end of the range.
            pub fn next(self) -> Option<Self> {
                self.0.checked_add(1).map(Self)
            }
        }
    };
}

// Kani is slow on heap data. Its proofs use small models of the set and of
// the list, with the same functions.
#[cfg(not(kani))]
mod device_set;
#[cfg(kani)]
#[path = "decide/device_set_model.rs"]
mod device_set;
#[cfg(kani)]
mod list_model;
#[cfg(not(kani))]
pub(crate) mod saved;
#[cfg(test)]
mod step_cases;
#[cfg(any(test, kani))]
mod step_rules;

/// The effects of one step.
#[cfg(not(kani))]
pub type Effects = Vec<Effect>;
#[cfg(kani)]
pub type Effects = list_model::List<Effect, 8>;
#[cfg(not(kani))]
type UnsentList = Vec<Unsent>;
#[cfg(kani)]
type UnsentList = list_model::List<Unsent, 3>;

pub use device_set::DeviceSet;

counter!(
    /// The epoch of a conversation.
    Epoch
);
counter!(
    /// The version of the saved state. It never goes down (C1).
    StateVersion
);
counter!(
    /// The position of a row in the conversation log.
    LogPosition
);

/// The id of a device. It belongs to one person and never moves.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct DeviceId(pub u128);

/// The id that the client gives to a message. A retry uses the same id.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ClientMessageId(pub u128);

/// The roster of a conversation, as the server gives it to this client.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Roster {
    /// The active devices of the people in the conversation.
    pub devices: DeviceSet,
    /// The roster devices that belong to the person of this client.
    pub own_person: DeviceSet,
    /// Set when no device of the MLS group is in the roster: the group can
    /// start again (R3). It holds the end of the log at that time: every
    /// row before it belongs to the old group.
    pub orphaned: Option<LogPosition>,
}

/// One row of the conversation log.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct LogRow {
    pub position: LogPosition,
    /// The epoch that the row was sent in. A commit moves the epoch by one.
    pub epoch: Epoch,
    pub sender: DeviceId,
    pub id: ClientMessageId,
    pub kind: RowKind,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum RowKind {
    Message,
    Commit {
        adds: DeviceSet,
        removes: DeviceSet,
    },
    /// A row that the server wrote, such as "a person joined". It has no
    /// MLS content and does not change the group. `decide` reads only its
    /// position and `closes`.
    ///
    /// `closes` is true for the row that says an admin closed the group
    /// (CNV-11). After it the server takes no message or commit, so the
    /// client stops there (rule E2). Every other system row the client moves
    /// past (rule E1).
    System {
        /// True for the row that closes the group.
        closes: bool,
    },
    /// An entry that the server erased (ADR 014): only its position and
    /// its client message id are left. In an open group only a message is
    /// erased (unsend); a close erases every row before the close row. The
    /// client moves past it and opens nothing (rule E3). The server keeps
    /// each client message id once per conversation, so a tombstone with
    /// the id of an unsent message of this device is that message: it is no
    /// longer unsent, also when it was erased before the client read it.
    Tombstone,
}

impl LogRow {
    /// A system row at this position. Its other fields are not read.
    pub fn system(position: LogPosition) -> Self {
        Self::server_row(position, false)
    }

    /// The system row that closes the group, at this position.
    pub fn close(position: LogPosition) -> Self {
        Self::server_row(position, true)
    }

    /// An erased entry at this position, with the client message id it kept.
    pub fn tombstone(position: LogPosition, id: ClientMessageId) -> Self {
        Self {
            id,
            kind: RowKind::Tombstone,
            ..Self::server_row(position, false)
        }
    }

    /// A commit for epoch 0: the start of a group (R1, R2).
    pub fn starts_group(&self) -> bool {
        matches!(self.kind, RowKind::Commit { .. }) && self.epoch == Epoch::new(0)
    }

    /// This row shows that the message `id` of `me` is in the log: a message
    /// that `me` sent, or a tombstone that kept the id.
    fn holds_message_of(&self, me: DeviceId) -> bool {
        match self.kind {
            RowKind::Message => self.sender == me,
            RowKind::Tombstone => true,
            RowKind::Commit { .. } | RowKind::System { .. } => false,
        }
    }

    fn server_row(position: LogPosition, closes: bool) -> Self {
        Self {
            position,
            epoch: Epoch::new(0),
            sender: DeviceId(0),
            id: ClientMessageId(0),
            kind: RowKind::System { closes },
        }
    }
}

/// One event from the host.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Input {
    /// The person makes a new conversation on this device.
    NewConversation,
    /// A row read from the conversation log.
    Row(LogRow),
    /// The server answered `stale` to a post.
    Stale { epoch: Epoch, roster: Roster },
    /// The roster, read from the server.
    Roster(Roster),
    /// The person asks to send a message.
    Send(ClientMessageId),
    /// The delivery service permanently refused this application post.
    /// The host keeps the failed submission for explicit retry or removal.
    Rejected(ClientMessageId),
    /// The random wait before closing a gap is over.
    WaitElapsed,
    /// The server gave KeyPackages for these devices.
    KeyPackages(DeviceSet),
    /// A Welcome for this device. `position` is the commit row that made it.
    /// `epoch` and `members` describe the group after that commit.
    Welcome {
        position: LogPosition,
        epoch: Epoch,
        members: DeviceSet,
    },
    /// A timer tick or a restart. The client sends again what is not done.
    Retry,
    /// The execute part refused the next log row: its bytes are not a valid
    /// MLS message for this group, or the execute part failed on its own
    /// work. The client stops.
    Refused(Report),
}

/// One instruction for the execution part or the host.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Effect {
    /// Make a new group that holds only this device.
    CreateGroup,
    /// Wait a short random time, then give `WaitElapsed`.
    StartWait,
    /// Claim one KeyPackage for each device, then give `KeyPackages`.
    ClaimKeyPackages(DeviceSet),
    /// Make one commit and keep it as pending.
    MakeCommit { adds: DeviceSet, removes: DeviceSet },
    /// Post the pending commit row for this epoch.
    PostCommit { epoch: Epoch },
    /// Apply this client's own pending commit.
    MergePendingCommit,
    /// Drop this client's own pending commit.
    ClearPendingCommit,
    /// Apply the commit of another client from the row at this position.
    ApplyCommit { position: LogPosition },
    /// Encrypt the message with this id in this epoch and post it.
    EncryptAndPost { id: ClientMessageId, epoch: Epoch },
    /// Decrypt the message row at this position.
    Decrypt { position: LogPosition },
    /// Join the group from the Welcome of the commit row at this position.
    JoinFromWelcome { position: LogPosition },
    /// Read the log from this position.
    FetchLog { from: LogPosition },
    /// Read the roster.
    FetchRoster,
    /// Fetch the Welcome for this device.
    FetchWelcome,
    /// Stop work on this conversation and tell the person.
    StopAndReport(Report),
}

/// Why a client stopped.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Report {
    /// A commit does not fit the group or the roster (C9).
    BadCommit,
    /// A row has the wrong epoch or a sender that is not in the group.
    BadRow,
    /// The log holds a commit of this client that the client does not hold.
    OwnCommitUnknown,
    /// A counter reached the end of its range.
    CounterFull,
    /// The execute part failed on its own work, for example in its store.
    LocalError,
    /// An admin closed the group (CNV-11). This is not a fault: the
    /// conversation takes nothing more, and its unsent messages stay unsent.
    Closed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Membership {
    /// Not in the group. The client waits for a Welcome.
    Outside,
    Member,
    /// The client found a bad commit or row. It takes no more steps.
    Stopped,
}

/// A commit that this client made and has not yet read in the log.
///
/// It can be used one time: `merge` or `clear` takes it by value. Only this
/// module can make one, so no other code can apply or drop a commit.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct PendingCommit {
    adds: DeviceSet,
    removes: DeviceSet,
}

impl PendingCommit {
    pub fn adds(&self) -> &DeviceSet {
        &self.adds
    }

    pub fn removes(&self) -> &DeviceSet {
        &self.removes
    }

    fn merge(self) -> Effect {
        Effect::MergePendingCommit
    }

    fn clear(self) -> Effect {
        Effect::ClearPendingCommit
    }
}

/// What the client does about a gap. At most one pending commit, by shape.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Work {
    Idle,
    /// In the random wait before closing a gap.
    Waiting,
    /// Asked the server for KeyPackages.
    Claiming,
    /// Made a commit for the current epoch. It is not yet read in the log.
    Pending(PendingCommit),
}

impl Work {
    fn take_pending(&mut self) -> Option<PendingCommit> {
        match std::mem::replace(self, Work::Idle) {
            Work::Pending(commit) => Some(commit),
            other => {
                *self = other;
                None
            }
        }
    }
}

/// A message that the person asked to send and that is not yet in the log.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Unsent {
    pub id: ClientMessageId,
    /// The epoch of the last post, if any.
    pub posted_in: Option<Epoch>,
}

/// All of the saved state but the version.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct View {
    me: DeviceId,
    membership: Membership,
    epoch: Epoch,
    /// The position of the next log row to read.
    next: LogPosition,
    /// The devices in the group, as this client sees it.
    members: DeviceSet,
    roster: DeviceSet,
    /// Devices of this client's person, from all rosters seen.
    own_person: DeviceSet,
    /// False from a commit that does not fit the roster until the roster is
    /// read again. The client closes no gap while this is false.
    roster_fresh: bool,
    work: Work,
    /// The unsent output that is part of the saved state (C2).
    unsent: UnsentList,
}

/// The saved state of one conversation on one device.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct State {
    version: StateVersion,
    view: View,
}

impl State {
    /// A device that is not in the group and has read nothing.
    pub fn new(me: DeviceId) -> Self {
        let view = View {
            me,
            membership: Membership::Outside,
            epoch: Epoch::new(0),
            next: LogPosition::new(0),
            members: DeviceSet::new(),
            roster: DeviceSet::new(),
            own_person: DeviceSet::new(),
            roster_fresh: false,
            work: Work::Idle,
            unsent: UnsentList::new(),
        };
        Self {
            version: StateVersion::new(0),
            view,
        }
    }

    pub fn version(&self) -> StateVersion {
        self.version
    }

    /// The state without its version. Two states with the same view take the
    /// same steps.
    pub fn view(&self) -> &View {
        &self.view
    }
}

impl View {
    pub fn me(&self) -> DeviceId {
        self.me
    }

    pub fn membership(&self) -> Membership {
        self.membership
    }

    pub fn epoch(&self) -> Epoch {
        self.epoch
    }

    pub fn next(&self) -> LogPosition {
        self.next
    }

    pub fn members(&self) -> &DeviceSet {
        &self.members
    }

    pub fn roster(&self) -> &DeviceSet {
        &self.roster
    }

    pub fn own_person(&self) -> &DeviceSet {
        &self.own_person
    }

    pub fn roster_fresh(&self) -> bool {
        self.roster_fresh
    }

    pub fn work(&self) -> &Work {
        &self.work
    }

    #[cfg(not(kani))]
    pub fn unsent(&self) -> &[Unsent] {
        &self.unsent
    }

    /// True when the group holds a device other than this one.
    pub fn has_others(&self) -> bool {
        self.members.iter().any(|device| device != self.me)
    }

    /// True if `decide` reads the content of the log row at this position.
    /// For each other row, a step changes nothing or only asks for the
    /// missing rows, so the execute part need not open its bytes.
    pub fn reads_row(&self, position: LogPosition) -> bool {
        self.membership == Membership::Member && position == self.next
    }

    /// Roster devices that are not in the group, and group devices that are
    /// not in the roster.
    pub fn gap(&self) -> (DeviceSet, DeviceSet) {
        (
            self.roster.minus(&self.members),
            self.members.minus(&self.roster),
        )
    }

    /// The shape that each state made by `decide` has.
    pub fn well_formed(&self) -> bool {
        // A stopped client keeps the work that it had.
        let member = self.membership == Membership::Member;
        let inside = self.membership != Membership::Outside;
        let sets = [&self.members, &self.roster, &self.own_person];
        let pending_fits = match &self.work {
            Work::Idle => true,
            Work::Waiting | Work::Claiming => inside,
            Work::Pending(commit) => {
                inside
                    && commit.adds.is_sorted_set()
                    && commit.removes.is_sorted_set()
                    && commit.adds.is_disjoint(&self.members)
                    && commit.removes.is_subset(&self.members)
                    && !commit.removes.contains(self.me)
            }
        };
        let ids_differ = self
            .unsent
            .iter()
            .all(|u| self.unsent.iter().filter(|o| o.id == u.id).count() == 1);
        sets.iter().all(|s| s.is_sorted_set())
            && (!member || self.members.contains(self.me))
            && pending_fits
            && ids_differ
    }
}

/// Take one step. The caller saves the new state, then carries out the
/// effects in order.
pub fn decide(state: &State, input: Input) -> (State, Effects) {
    if state.view.membership == Membership::Stopped {
        return (state.clone(), Effects::new());
    }
    let mut view = state.view.clone();
    // Room for the effects of the longest step, so the list does not grow.
    let mut effects = Effects::with_capacity(8);
    let done = step(&mut view, &mut effects, input);
    // C1: the version goes up by one with each change and never goes down.
    let version = if view == state.view {
        Some(state.version)
    } else {
        state.version.next()
    };
    match (done, version) {
        (Ok(()), Some(version)) => (State { version, view }, effects),
        (Err(report), Some(_)) => stop(state, report),
        (_, None) => stop(state, Report::CounterFull),
    }
}

/// The old state, stopped. The steps of the failed input are not kept.
// The list model for Kani has no macro like `vec!`.
#[allow(
    clippy::vec_init_then_push,
    reason = "the list model for Kani has no macro like `vec!`"
)]
fn stop(state: &State, report: Report) -> (State, Effects) {
    let mut stopped = state.clone();
    stopped.view.membership = Membership::Stopped;
    // The version is kept only when it is at the end of its range.
    stopped.version = state.version.next().unwrap_or(state.version);
    let mut effects = Effects::with_capacity(1);
    effects.push(Effect::StopAndReport(report));
    (stopped, effects)
}

fn step(view: &mut View, effects: &mut Effects, input: Input) -> Result<(), Report> {
    match input {
        Input::NewConversation => {
            let unused = view.membership == Membership::Outside
                && view.next == LogPosition::new(0)
                && view.members.is_empty();
            if unused {
                view.membership = Membership::Member;
                view.members.insert(view.me);
                view.epoch = Epoch::new(0);
                effects.push(Effect::CreateGroup);
            }
        }
        Input::Row(row) => return read_row(view, effects, row),
        Input::Stale { epoch, roster } => {
            take_roster(view, effects, roster);
            if epoch > view.epoch && view.membership == Membership::Member {
                effects.push(Effect::FetchLog { from: view.next });
            }
        }
        Input::Roster(roster) => take_roster(view, effects, roster),
        Input::Rejected(id) => {
            view.unsent.retain(|message| message.id != id);
            return Ok(());
        }
        Input::Send(id) => {
            if !view.unsent.iter().any(|u| u.id == id) {
                view.unsent.push(Unsent {
                    id,
                    posted_in: None,
                });
            }
        }
        Input::WaitElapsed => {
            if view.work == Work::Waiting {
                view.work = Work::Idle;
                settle(view, effects, true);
            }
            return Ok(());
        }
        Input::KeyPackages(devices) => return take_key_packages(view, effects, &devices),
        Input::Welcome {
            position,
            epoch,
            members,
        } => return join(view, effects, position, epoch, members),
        Input::Retry => retry(view, effects),
        Input::Refused(report) => return Err(report),
    }
    settle(view, effects, false);
    Ok(())
}

fn take_roster(view: &mut View, effects: &mut Effects, roster: Roster) {
    view.own_person = view.own_person.union(&roster.own_person);
    view.roster = roster.devices;
    view.roster_fresh = true;
    // R3: no device of the group is left, and this device is in the roster:
    // it makes a new group. It moves past the rows of the old group (R1).
    let orphaned_at = roster
        .orphaned
        .filter(|_| view.membership == Membership::Outside && view.roster.contains(view.me));
    if let Some(log_end) = orphaned_at {
        view.next = view.next.max(log_end);
        view.membership = Membership::Member;
        view.members = DeviceSet::new();
        view.members.insert(view.me);
        view.epoch = Epoch::new(0);
        view.work = Work::Idle;
        effects.push(Effect::CreateGroup);
    }
}

/// A commit for epoch 0 of another device: a new group started (R1, R2).
/// The client leaves its group and waits for a Welcome from that commit, so
/// `next` stays at the commit row.
fn leave_for_new_group(view: &mut View, effects: &mut Effects) {
    if let Some(commit) = view.work.take_pending() {
        effects.push(commit.clear());
    }
    view.membership = Membership::Outside;
    view.members = DeviceSet::new();
    view.epoch = Epoch::new(0);
    view.work = Work::Idle;
    effects.push(Effect::FetchWelcome);
}

fn read_row(view: &mut View, effects: &mut Effects, row: LogRow) -> Result<(), Report> {
    // A device outside the group reads no rows. It waits for a Welcome.
    // A row that was read before changes nothing, with one exception: a
    // message of this device in the log is no longer unsent. A repeated
    // request to send a message that is in the log ends here.
    if !view.reads_row(row.position) {
        if row.position < view.next && row.holds_message_of(view.me) {
            view.unsent.retain(|u| u.id != row.id);
        }
        if view.membership == Membership::Member && row.position > view.next {
            effects.push(Effect::FetchLog { from: view.next });
        }
        return Ok(());
    }
    // C6: rows are read strictly in position order (`reads_row`). A missing
    // position stops the read until the log gives it.
    let starts_group = row.starts_group();
    let started = view.epoch != Epoch::new(0);
    if starts_group && row.sender != view.me {
        // R1, R2: another device started a group. The server takes a new
        // first commit only while no device of the group is in the roster.
        // So a member of a started group that is in the roster cannot see
        // one: it is an old first commit given again, and the client stops.
        if started && view.roster.contains(view.me) {
            return Err(Report::BadCommit);
        }
        leave_for_new_group(view, effects);
        return Ok(());
    }
    // R1: a row before the start of this client's group. The client moves
    // past it and opens nothing. One path with the other rows keeps the
    // proofs small: `settle` is in one place only.
    let before_start = !started && !starts_group;
    // A server row has no epoch.
    let has_epoch = !matches!(row.kind, RowKind::System { .. } | RowKind::Tombstone);
    if !before_start && has_epoch && row.epoch != view.epoch {
        return Err(Report::BadRow);
    }
    // E2: the client posts nothing after a closed group's last row.
    if row.kind == (RowKind::System { closes: true }) {
        return Err(Report::Closed);
    }
    let after = row.position.next().ok_or(Report::CounterFull)?;
    match row.kind {
        _ if before_start => {
            if row.holds_message_of(view.me) {
                view.unsent.retain(|u| u.id != row.id);
            }
        }
        RowKind::Message if row.sender == view.me => {
            // A sender cannot decrypt its own message. The row shows that
            // the message is in the log.
            view.unsent.retain(|u| u.id != row.id);
        }
        RowKind::Message if view.members.contains(row.sender) => effects.push(Effect::Decrypt {
            position: row.position,
        }),
        RowKind::Message => return Err(Report::BadRow),
        RowKind::Commit { adds, removes } => {
            read_commit(view, effects, row.position, row.sender, adds, removes)?;
        }
        // E3: a tombstone opens nothing. It may be this device's message.
        RowKind::Tombstone => view.unsent.retain(|u| u.id != row.id),
        RowKind::System { .. } => {}
    }
    view.next = after;
    settle(view, effects, false);
    Ok(())
}

fn read_commit(
    view: &mut View,
    effects: &mut Effects,
    position: LogPosition,
    sender: DeviceId,
    adds: DeviceSet,
    removes: DeviceSet,
) -> Result<(), Report> {
    let pending = view.work.take_pending();
    if sender == view.me {
        // C3: the client applies its own commit only here, when it reads the
        // commit in the log.
        let commit = pending.ok_or(Report::OwnCommitUnknown)?;
        if commit.adds != adds || commit.removes != removes {
            return Err(Report::BadCommit);
        }
        effects.push(commit.merge());
    } else {
        // C3: a different commit took this epoch. The client drops its own
        // commit before it reads on.
        if let Some(commit) = pending {
            effects.push(commit.clear());
        }
        // C9: the commit must fit the group.
        let fits_group = view.members.contains(sender)
            && adds.is_disjoint(&view.members)
            && removes.is_subset(&view.members)
            && !removes.contains(sender);
        if !fits_group {
            return Err(Report::BadCommit);
        }
        // C9: the commit must fit the roster. This client's copy of the
        // roster can be older than the commit, so a commit that does not fit
        // is no reason to stop. The client applies it, because the log is
        // the one order of commits. Then it reads the roster again before it
        // closes any gap. C4 holds back messages in the meantime.
        if !adds.is_subset(&view.roster) || !removes.is_disjoint(&view.roster) {
            view.roster_fresh = false;
            effects.push(Effect::FetchRoster);
        }
        effects.push(Effect::ApplyCommit { position });
    }
    view.members = view.members.union(&adds).minus(&removes);
    view.epoch = view.epoch.next().ok_or(Report::CounterFull)?;
    if !view.members.contains(view.me) {
        view.membership = Membership::Outside;
        view.work = Work::Idle;
    }
    Ok(())
}

fn join(
    view: &mut View,
    effects: &mut Effects,
    position: LogPosition,
    epoch: Epoch,
    members: DeviceSet,
) -> Result<(), Report> {
    // An old Welcome must not take the client back in the log.
    let usable = view.membership == Membership::Outside
        && position >= view.next
        && members.contains(view.me)
        && members.is_sorted_set();
    if !usable {
        return Ok(());
    }
    view.next = position.next().ok_or(Report::CounterFull)?;
    view.epoch = epoch;
    if !members.is_subset(&view.roster) {
        view.roster_fresh = false;
        effects.push(Effect::FetchRoster);
    }
    view.members = members;
    view.membership = Membership::Member;
    effects.push(Effect::JoinFromWelcome { position });
    settle(view, effects, false);
    Ok(())
}

fn take_key_packages(
    view: &mut View,
    effects: &mut Effects,
    devices: &DeviceSet,
) -> Result<(), Report> {
    if view.work != Work::Claiming {
        return Ok(());
    }
    view.work = Work::Idle;
    // A commit after the claim can make the roster old. The gap is then not
    // known, so the client makes no commit. It claims again when the new
    // roster comes.
    if !view.roster.contains(view.me) || !view.roster_fresh {
        return Ok(());
    }
    let (wanted, removes) = view.gap();
    let adds = wanted.common(devices);
    if adds != wanted {
        // The server gives no KeyPackage for a device that left the roster.
        view.roster_fresh = false;
        effects.push(Effect::FetchRoster);
    }
    if !adds.is_empty() || !removes.is_empty() {
        make_commit(view, effects, adds, removes);
    }
    settle(view, effects, false);
    Ok(())
}

fn retry(view: &mut View, effects: &mut Effects) {
    match view.membership {
        Membership::Outside => effects.push(Effect::FetchWelcome),
        Membership::Member => effects.push(Effect::FetchLog { from: view.next }),
        Membership::Stopped => {}
    }
    if !view.roster_fresh {
        effects.push(Effect::FetchRoster);
    }
    match &view.work {
        Work::Idle => {}
        Work::Waiting => effects.push(Effect::StartWait),
        // `settle` asks again for what the gap needs now.
        Work::Claiming => view.work = Work::Idle,
        Work::Pending(_) => effects.push(Effect::PostCommit { epoch: view.epoch }),
    }
    // A retry of a message uses the same client message id.
    view.unsent.iter_mut().for_each(|u| u.posted_in = None);
}

fn make_commit(view: &mut View, effects: &mut Effects, adds: DeviceSet, removes: DeviceSet) {
    effects.push(Effect::MakeCommit {
        adds: adds.clone(),
        removes: removes.clone(),
    });
    effects.push(Effect::PostCommit { epoch: view.epoch });
    view.work = Work::Pending(PendingCommit { adds, removes });
}

/// Look at the gap and at the unsent messages after a change.
/// `waited` is true when the random wait is over.
fn settle(view: &mut View, effects: &mut Effects, waited: bool) {
    // A device that left the roster does nothing. Another client removes it.
    if view.membership != Membership::Member || !view.roster.contains(view.me) {
        return;
    }
    let (adds, removes) = view.gap();
    let gap = !adds.is_empty() || !removes.is_empty();
    if !gap && matches!(view.work, Work::Waiting | Work::Claiming) {
        view.work = Work::Idle;
    }
    if gap && view.work == Work::Idle && view.roster_fresh {
        // A device of the same person does not wait. Others wait first.
        let same_person = !adds.union(&removes).is_disjoint(&view.own_person);
        if !(waited || same_person) {
            view.work = Work::Waiting;
            effects.push(Effect::StartWait);
        } else if adds.is_empty() {
            make_commit(view, effects, adds, removes.clone());
        } else {
            view.work = Work::Claiming;
            effects.push(Effect::ClaimKeyPackages(adds));
        }
    }
    // C4: no message leaves while the group holds a device that is not in
    // the roster. The client removes the device first.
    // OpenMLS makes no message while a commit is pending.
    // A message waits while the group holds only this device: no device
    // that joins later can read a message of an earlier epoch.
    if removes.is_empty() && !matches!(view.work, Work::Pending(_)) && view.has_others() {
        let epoch = view.epoch;
        for unsent in view
            .unsent
            .iter_mut()
            .filter(|u| u.posted_in != Some(epoch))
        {
            unsent.posted_in = Some(epoch);
            effects.push(Effect::EncryptAndPost {
                id: unsent.id,
                epoch,
            });
        }
    }
}
