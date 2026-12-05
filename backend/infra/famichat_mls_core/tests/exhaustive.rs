//! An exhaustive search over every order of events, up to a bound.
//!
//! The clients run the real `decide` function. A small fake takes the place
//! of the execution part: it turns effects into requests with no
//! cryptography. The server is the model server. The search visits every
//! state that the bound allows.
//!
//! Events: a client step, a log row given to a client, the roster or a
//! Welcome given to a client, the end of the random wait, a stop and restart
//! of a client, one request that reaches the server two times, one lost
//! request or response, one device enrolled, one device removed, one event
//! row that the server writes (such as "a person joined"), an admin who
//! closes the group (CNV-11), a message that a person asks to send, and a
//! person who unsends a message in the log, which the server erases to a
//! tombstone (MSG-09).
//!
//! Safety. The search checks the eight invariants of the protocol model in
//! the verification strategy:
//!
//! 1. One commit for each epoch, and each commit moves the epoch by one (D1).
//! 2. What a client applied is a prefix of the log (S1, C6).
//! 3. A client applies no commit that is not in the log (C3).
//! 4. At most one pending commit, dropped when a different commit took the
//!    epoch (C3).
//! 5. One log row for each client message id (D8).
//! 6. While a removed device is in the group, the server accepts no message
//!    and no client sends one (D5, C4).
//! 7. A one-time KeyPackage is in at most one commit (D3).
//! 8. The saved version never goes down, and the fake saves before it sends
//!    (C1, C2).
//! 9. After the row that closes the group, the log has no message or commit,
//!    and a client stops only at that row (CNV-11, E2).
//! 10. An unsent message is erased for good: a retry of it is a repeat that
//!     gives the tombstone, and every client reads past the tombstone with
//!     the message no longer unsent (MSG-09, E3). Invariant 5 counts
//!     tombstones, so a retry never makes a second row.
//!
//! It also fails if an honest client stops with any other report.
//!
//! Progress (S4). When faults stop, no continuation runs in a cycle, and
//! every continuation ends in a settled state: all gaps closed, each active
//! client a member at the epoch of the server, each message in the log. In a
//! closed group, settled means each member client stopped at the close row. The
//! random wait is a free choice of which waiting client goes first, so this
//! covers every outcome of the wait, also two clients at the same time.
//!
//! What a pass does not show:
//!
//! - Anything about OpenMLS, about the Elixir server, or about runs past the
//!   bound.
//! - A client that lies. All clients here are honest.
//! - An answer that arrives late. The client gets the answer in the same
//!   step in which the server handles the request, or never.
//! - A stop between `decide` and the save. It is the same as a lost answer
//!   for most inputs, but the search does not model it as its own event.
//! - The roster arrives as the server has it at that moment. An old roster
//!   never arrives after a newer one.
//! - A close that erases the log before the close row (the server does, CNV-11).
//!   Here the rows stay. A client that reads past an erased commit reaches
//!   only server rows and the close row, so the Kani proof of E3 covers it.

mod support;

use std::collections::{HashMap, VecDeque};
use std::hash::{BuildHasherDefault, Hash, Hasher};
use std::rc::Rc;
use std::time::Instant;

use famichat_mls_core::decide::{
    decide, ClientMessageId, DeviceId, DeviceSet, Effect, Input, LogPosition, LogRow, Membership,
    Report, Roster, RowKind, State, Work,
};
use support::model_server::{Answer, KeyPackageId, ModelServer, Post, UserId};

/// How far the search goes. One conversation and three clients: A and B are
/// members at the start, C joins when its device is enrolled. A and C belong
/// to the same person.
#[derive(Clone, Copy, Debug)]
struct Bound {
    /// Stops and restarts of a client.
    stops: u8,
    /// Requests that reach the server two times.
    duplicates: u8,
    /// Requests or responses that are lost.
    losses: u8,
    /// Messages that people ask to send.
    sends: u8,
    /// Clients that may send, by index.
    senders: &'static [usize],
    /// Devices that may be removed, by client index.
    removable: &'static [usize],
    /// How many devices are removed.
    removes: u8,
    /// System rows that the server writes, such as "a person joined".
    system_rows: u8,
    /// Closes of the group by an admin: 0 or 1 (CNV-11).
    closes: u8,
    /// Unsends of the message in the log: 0 or 1 (MSG-09).
    unsends: u8,
    /// Commits after the start. The search fails if a run needs more.
    commits: u64,
    /// One-time KeyPackages of each device.
    key_packages: u8,
}

/// The smallest useful bound from the verification strategy: three clients,
/// four epochs, two stops, one repeated request, one lost request. The start
/// uses the first epoch, so three more commits make four epochs.
///
/// It takes about a minute with no optimisation, so it is not in the
/// default run. CI runs it with `--release`.
const STRATEGY_BOUND: Bound = Bound {
    stops: 2,
    duplicates: 1,
    losses: 1,
    sends: 1,
    senders: &[1],
    removable: &[2],
    removes: 1,
    system_rows: 0,
    closes: 0,
    unsends: 0,
    commits: 3,
    key_packages: 2,
};

/// The default run: the strategy bound in five parts. The first has the
/// repeated request and no loss. The second has the loss and no repeated
/// request. The third has a system row of the server, with neither. The
/// fourth has a close of the group at any point, with neither. The fifth
/// has an unsend of the message at any point, with the loss: a lost answer
/// leaves the message unsent on its device when the server erases it.
/// Only runs with two of them in one run are left to `STRATEGY_BOUND`,
/// `SYSTEM_ROW_BOUND`, `CLOSE_BOUND` and `UNSEND_BOUND`.
const DEFAULT_BOUNDS: [Bound; 5] = [
    Bound {
        losses: 0,
        ..STRATEGY_BOUND
    },
    Bound {
        duplicates: 0,
        ..STRATEGY_BOUND
    },
    Bound {
        duplicates: 0,
        losses: 0,
        system_rows: 1,
        ..STRATEGY_BOUND
    },
    Bound {
        duplicates: 0,
        losses: 0,
        closes: 1,
        ..STRATEGY_BOUND
    },
    Bound {
        duplicates: 0,
        unsends: 1,
        ..STRATEGY_BOUND
    },
];

/// The strategy bound with one system row of the server at any point.
const SYSTEM_ROW_BOUND: Bound = Bound {
    system_rows: 1,
    ..STRATEGY_BOUND
};

/// The strategy bound with a close of the group at any point.
const CLOSE_BOUND: Bound = Bound {
    closes: 1,
    ..STRATEGY_BOUND
};

/// The strategy bound with an unsend of the message at any point: before or
/// after a client reads it, while its sender still retries it, and with the
/// repeated request and the loss.
const UNSEND_BOUND: Bound = Bound {
    unsends: 1,
    ..STRATEGY_BOUND
};

/// A and B are both removed, so no device of the group is left, and C is
/// enrolled at any point. When C comes after both removals, it starts the
/// group again (R3); a group of one makes no commit, so it settles alone at
/// epoch 0. C also sends the message. One stop, one repeated request, one
/// lost request.
const RESTART_BOUND: Bound = Bound {
    stops: 1,
    senders: &[2],
    removable: &[0, 1],
    removes: 2,
    ..STRATEGY_BOUND
};

/// Any client can send the message and any device can be removed.
const LARGE_BOUND: Bound = Bound {
    senders: &[0, 1, 2],
    removable: &[0, 1, 2],
    ..STRATEGY_BOUND
};

const DEVICES: [(DeviceId, UserId); 3] = [
    (DeviceId(1), UserId(1)),
    (DeviceId(2), UserId(2)),
    (DeviceId(3), UserId(1)),
];

/// A fast hasher that takes whole words and keeps two sums. The default
/// hasher is slow in a build with no optimisation.
struct WordHasher(u64, u64);

impl WordHasher {
    fn add(&mut self, word: u64) {
        self.0 = (self.0.rotate_left(5) ^ word).wrapping_mul(0x9e37_79b9_7f4a_7c15);
        self.1 = (self.1.rotate_left(23) ^ word).wrapping_mul(0xc2b2_ae3d_27d4_eb4f);
    }
}

impl Hasher for WordHasher {
    fn finish(&self) -> u64 {
        self.0 ^ (self.0 >> 29)
    }

    fn write(&mut self, bytes: &[u8]) {
        bytes.iter().for_each(|byte| self.add(u64::from(*byte)));
    }

    fn write_u8(&mut self, value: u8) {
        self.add(u64::from(value));
    }

    fn write_u64(&mut self, value: u64) {
        self.add(value);
    }

    fn write_usize(&mut self, value: usize) {
        self.add(value as u64);
    }

    fn write_u128(&mut self, value: u128) {
        self.add(value as u64);
        self.add((value >> 64) as u64);
    }
}

/// The visited set keeps a 128-bit fingerprint of each state, not the state.
/// Two states with one fingerprint would hide one of them. With a few
/// million states the chance is far below one in a trillion.
fn fingerprint(world: &World) -> u128 {
    let mut hasher = WordHasher(0x243f_6a88_85a3_08d3, 0x1319_8a2e_0370_7344);
    world.hash(&mut hasher);
    let high = hasher.1 ^ (hasher.1 >> 31);
    (u128::from(high) << 64) | u128::from(hasher.finish())
}

/// The fingerprint is a hash already.
#[derive(Default)]
struct Passthrough(u64);

impl Hasher for Passthrough {
    fn finish(&self) -> u64 {
        self.0
    }

    fn write(&mut self, _bytes: &[u8]) {
        unreachable!("only fingerprints are hashed");
    }

    fn write_u128(&mut self, value: u128) {
        self.0 = value as u64;
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
enum Request {
    Claim(DeviceSet),
    Post(Post),
}

/// One client: the saved state of the decision part, the saved commit of the
/// fake execution part, and the requests that are on the way to the server.
#[derive(Clone, Debug)]
struct Client {
    state: State,
    /// The pending commit as the fake execution part keeps it. It is saved
    /// together with the state.
    commit: Option<Post>,
    /// Requests sent and not yet handled. A stop loses them.
    wire: Vec<Request>,
    /// One retry for each loss, so that a lost request is sent again.
    retries: u8,
}

// The version is left out. `decide` does not read it, so two states that
// differ only in the version have the same future.
impl PartialEq for Client {
    fn eq(&self, other: &Self) -> bool {
        self.state.view() == other.state.view()
            && self.commit == other.commit
            && self.wire == other.wire
            && self.retries == other.retries
    }
}
impl Eq for Client {}
impl Hash for Client {
    fn hash<H: Hasher>(&self, hasher: &mut H) {
        self.state.view().hash(hasher);
        self.commit.hash(hasher);
        self.wire.hash(hasher);
        self.retries.hash(hasher);
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct World {
    server: ModelServer,
    // Shared, so that a step copies only the client that it changes.
    clients: Vec<Rc<Client>>,
    /// A copy of one request that can reach the server a second time.
    duplicate: Option<(usize, Request)>,
    stops_left: u8,
    duplicates_left: u8,
    losses_left: u8,
    sends_left: u8,
    enrol_left: bool,
    removes_left: u8,
    system_rows_left: u8,
    closes_left: u8,
    unsends_left: u8,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Label {
    Start,
    Handle(usize),
    Row(usize),
    Roster(usize),
    Welcome(usize, u64),
    WaitElapsed(usize),
    Retry(usize),
    Send(usize),
    Stop(usize),
    LoseRequest(usize),
    LoseResponse(usize),
    Duplicate(usize),
    HandleDuplicate,
    EnrolDevice,
    RemoveDevice(usize),
    SystemRow,
    Close,
    Unsend,
}

impl Label {
    /// A fault, or an event from outside. The progress check allows none.
    fn is_fault(self) -> bool {
        !matches!(
            self,
            Label::Handle(_)
                | Label::Row(_)
                | Label::Roster(_)
                | Label::Welcome(..)
                | Label::WaitElapsed(_)
                | Label::Retry(_)
        )
    }
}

/// States that the search must visit. A search that never visits them
/// proves nothing.
#[derive(Debug, Default)]
struct Reach {
    pending_dropped: u64,
    pending_merged: u64,
    stale_for_epoch: u64,
    stale_for_removal: u64,
    stored_row_returned: u64,
    removal_gap_closed: u64,
    add_gap_closed: u64,
    joined_from_welcome: u64,
    restarted: u64,
    restarted_with_pending: u64,
    waited: u64,
    two_waiting: u64,
    last_resort_given: u64,
    message_accepted: u64,
    row_out_of_order: u64,
    system_row_read: u64,
    stopped_at_close: u64,
    post_after_close: u64,
    message_erased: u64,
    tombstone_read: u64,
    erased_while_unsent: u64,
    group_started_again: u64,
}

struct Run {
    bound: Bound,
    reach: Reach,
    /// The first rule that a step broke.
    broken: Option<String>,
    /// The step that broke it.
    broken_by: Option<Label>,
    /// Steps not taken because they need more commits than the bound.
    cut: u64,
}

impl Run {
    fn fail(&mut self, text: String) {
        self.broken.get_or_insert(text);
    }

    fn check(&mut self, holds: bool, text: &str) {
        if !holds {
            self.fail(text.to_string());
        }
    }
}

fn commit_id(sender: DeviceId, epoch: u64) -> ClientMessageId {
    ClientMessageId(1_000_000 + sender.0 * 1_000 + u128::from(epoch))
}

fn device(client: usize) -> DeviceId {
    DEVICES[client].0
}

fn new_client(index: usize) -> Client {
    Client {
        state: State::new(device(index)),
        commit: None,
        wire: Vec::new(),
        retries: 0,
    }
}

impl World {
    fn client_mut(&mut self, client: usize) -> &mut Client {
        Rc::make_mut(&mut self.clients[client])
    }

    fn active(&self, client: usize) -> bool {
        self.server.is_active(device(client))
    }

    /// Give one input to a client: decide, save, then carry out the effects.
    fn input(&mut self, run: &mut Run, client: usize, input: Input, claimed: &[KeyPackageId]) {
        let before = Rc::clone(&self.clients[client]);
        let old = &before.state;
        let own_commit_row = matches!(&input, Input::Row(row)
            if row.sender == device(client) && matches!(row.kind, RowKind::Commit { .. })
                && row.position == old.view().next());
        let (new, effects) = decide(old, input);
        // C1 and invariant 8: the saved version never goes down, and it goes
        // up when the state changes. The fake saves before it sends.
        run.check(new.version() >= old.version(), "C1: the version went down");
        run.check(
            (new.view() == old.view()) == (new.version() == old.version()),
            "C1: the state changed and the version did not",
        );
        run.check(new.view().well_formed(), "the new state is not well formed");
        // Save the new state. Only then carry out the effects.
        let mut after = Client {
            state: new,
            commit: before.commit.clone(),
            wire: before.wire.clone(),
            retries: before.retries,
        };
        let view = after.state.view();
        let mut send = |request: Request| {
            if !after.wire.contains(&request) {
                after.wire.push(request);
            }
        };
        for effect in effects {
            match effect {
                Effect::MakeCommit { adds, removes } => {
                    let key_packages: Vec<KeyPackageId> = claimed
                        .iter()
                        .copied()
                        .filter(|kp| match kp {
                            KeyPackageId::OneTime(d, _) | KeyPackageId::LastResort(d) => {
                                adds.contains(*d)
                            }
                        })
                        .collect();
                    run.check(
                        key_packages.len() == adds.iter().count(),
                        "a commit adds a device with no KeyPackage",
                    );
                    run.check(
                        after.commit.is_none(),
                        "invariant 4: a second pending commit",
                    );
                    after.commit = Some(Post {
                        sender: device(client),
                        id: commit_id(device(client), view.epoch().get()),
                        epoch: view.epoch(),
                        kind: RowKind::Commit { adds, removes },
                        key_packages,
                    });
                }
                Effect::PostCommit { epoch } => match after.commit.clone() {
                    Some(post) => {
                        run.check(
                            post.epoch == epoch,
                            "a pending commit of an old epoch is sent",
                        );
                        send(Request::Post(post));
                    }
                    None => run.fail("a commit is sent that was not made".into()),
                },
                Effect::MergePendingCommit => {
                    // Invariant 3: a commit is applied only when it is read
                    // in the log.
                    run.check(
                        own_commit_row,
                        "C3: own commit applied, not read in the log",
                    );
                    let commit = after.commit.take();
                    run.check(commit.is_some(), "C3: no pending commit to apply");
                    run.reach.pending_merged += 1;
                }
                Effect::ClearPendingCommit => {
                    let commit = after.commit.take();
                    run.check(commit.is_some(), "C3: no pending commit to drop");
                    run.reach.pending_dropped += 1;
                }
                Effect::EncryptAndPost { id, epoch } => {
                    // Invariant 6, client side (C4).
                    run.check(
                        view.members().is_subset(view.roster()),
                        "C4: a message is sent while the group holds a device not in the roster",
                    );
                    run.check(
                        view.membership() == Membership::Member && epoch == view.epoch(),
                        "a message is sent from outside the group or for an old epoch",
                    );
                    let post = Post {
                        sender: device(client),
                        id,
                        epoch,
                        kind: RowKind::Message,
                        key_packages: Vec::new(),
                    };
                    send(Request::Post(post));
                }
                Effect::ClaimKeyPackages(devices) => {
                    send(Request::Claim(devices));
                }
                Effect::StartWait => run.reach.waited += 1,
                Effect::JoinFromWelcome { .. } => run.reach.joined_from_welcome += 1,
                // Invariant 9: a client stops at the close row, and only
                // there. `decide` keeps the position of the row it stopped on.
                Effect::StopAndReport(Report::Closed) => {
                    let at = self.server.row_at(view.next());
                    run.check(
                        at.is_some_and(|r| r.kind == RowKind::System { closes: true }),
                        "E2: a client stopped as closed, not at the close row",
                    );
                    run.reach.stopped_at_close += 1;
                }
                Effect::StopAndReport(report) => {
                    run.fail(format!("an honest client stopped: {report:?}"));
                }
                // The model gives rows, the roster and Welcomes at any time,
                // so these need no request.
                // A group made after the first commit starts again (R3).
                Effect::CreateGroup => {
                    if self.server.commits_in(usize::MAX) > 0 {
                        run.reach.group_started_again += 1;
                    }
                }
                Effect::ApplyCommit { .. }
                | Effect::Decrypt { .. }
                | Effect::FetchLog { .. }
                | Effect::FetchRoster
                | Effect::FetchWelcome => {}
            }
        }
        {
            let client = &after;
            // Invariant 4: at most one pending commit, for the current epoch.
            let pending_fits = match (view.work(), &client.commit) {
                (Work::Pending(pending), Some(post)) => {
                    post.epoch == view.epoch()
                        && post.kind
                            == RowKind::Commit {
                                adds: pending.adds().clone(),
                                removes: pending.removes().clone(),
                            }
                }
                (Work::Pending(_), None) | (_, Some(_)) => false,
                (_, None) => true,
            };
            run.check(
                pending_fits,
                "invariant 4: the pending commit is not for this epoch",
            );
        }
        let moved =
            view.next() != old.view().next() || view.membership() != old.view().membership();
        self.clients[client] = Rc::new(after);
        if moved {
            self.check_client(run, client);
        }
        let waiting = self
            .clients
            .iter()
            .filter(|c| c.state.view().work() == &Work::Waiting);
        if waiting.count() >= 2 {
            run.reach.two_waiting += 1;
        }
    }

    /// The server handles one request. With `respond`, the client gets the
    /// answer. Returns false when the bound does not allow the step.
    fn handle(&mut self, run: &mut Run, client: usize, request: Request, respond: bool) -> bool {
        let me = device(client);
        match request {
            Request::Claim(devices) => {
                let given = self.server.claim(me, &devices);
                if given
                    .iter()
                    .any(|kp| matches!(kp, KeyPackageId::LastResort(_)))
                {
                    run.reach.last_resort_given += 1;
                }
                if respond && self.active(client) {
                    let got = given.iter().map(|kp| match kp {
                        KeyPackageId::OneTime(d, _) | KeyPackageId::LastResort(d) => *d,
                    });
                    self.input(run, client, Input::KeyPackages(got.collect()), &given);
                }
            }
            Request::Post(post) => {
                let before = self.server.clone();
                let epoch_before = self.server.security_epoch();
                let roster = self.server.roster();
                let kind = post.kind.clone();
                let post_epoch = post.epoch;
                let mut trial = self.server.clone();
                let answer = trial.post(post);
                let is_new = matches!(answer, Answer::Stored { new: true, .. });
                let is_commit = matches!(kind, RowKind::Commit { .. });
                if is_new && is_commit && self.server.commits_in(usize::MAX) > run.bound.commits {
                    run.cut += 1;
                    return false;
                }
                self.server = trial;
                match answer {
                    Answer::Stored { row, new } => {
                        if new {
                            self.check_log(run);
                            for index in 0..self.clients.len() {
                                self.give_out_of_order(run, index, &row);
                            }
                        }
                        match (&kind, new) {
                            (_, false) => run.reach.stored_row_returned += 1,
                            (RowKind::Message, true) => {
                                // Invariant 6, server side (D5).
                                run.check(
                                    !before.removal_open(),
                                    "D5: a message was accepted while a removal was open",
                                );
                                run.reach.message_accepted += 1;
                            }
                            (RowKind::System { .. } | RowKind::Tombstone, true) => {
                                run.fail("a client posted a server row".into())
                            }
                            (RowKind::Commit { adds, removes }, true) => {
                                if !removes.is_empty() && removes.is_disjoint(&roster) {
                                    run.reach.removal_gap_closed += 1;
                                }
                                if !adds.is_empty() && adds.is_subset(&roster) {
                                    run.reach.add_gap_closed += 1;
                                }
                            }
                        }
                        if respond {
                            self.input(run, client, Input::Row(row), &[]);
                        }
                    }
                    Answer::Stale {
                        epoch,
                        roster,
                        orphaned,
                    } => {
                        if post_epoch == epoch_before {
                            run.reach.stale_for_removal += 1;
                        } else {
                            run.reach.stale_for_epoch += 1;
                        }
                        if respond {
                            let own_person = self.server.roster_for(me).own_person;
                            let roster = Roster {
                                devices: roster,
                                own_person,
                                orphaned,
                            };
                            self.input(run, client, Input::Stale { epoch, roster }, &[]);
                        }
                    }
                    Answer::NotAllowed => {}
                    // The client finds the close row when it reads the log.
                    Answer::Closed => run.reach.post_after_close += 1,
                }
            }
        }
        true
    }

    /// Every step that can follow this state.
    fn next_states(&self, run: &mut Run) -> Vec<(Label, World)> {
        let mut found = Vec::new();
        let mut push = |run: &mut Run, label: Label, next: World| {
            if run.broken.is_some() && run.broken_by.is_none() {
                run.broken_by = Some(label);
            }
            found.push((label, next));
        };
        let bound = run.bound;
        let roster = self.server.roster();
        for client in 0..self.clients.len() {
            let me = device(client);
            let view = self.clients[client].state.view();
            let first = self.clients[client].wire.first().cloned();
            if let Some(request) = first {
                let mut pop = self.clone();
                pop.client_mut(client).wire.remove(0);

                let mut next = pop.clone();
                if next.handle(run, client, request.clone(), true) {
                    push(run, Label::Handle(client), next);
                }
                if self.losses_left > 0 {
                    let mut lost = pop.clone();
                    lost.losses_left -= 1;
                    lost.client_mut(client).retries += 1;
                    push(run, Label::LoseRequest(client), lost.clone());
                    if lost.handle(run, client, request.clone(), false) {
                        push(run, Label::LoseResponse(client), lost);
                    }
                }
                if self.duplicates_left > 0 {
                    let mut next = self.clone();
                    next.duplicates_left -= 1;
                    next.duplicate = Some((client, request));
                    push(run, Label::Duplicate(client), next);
                }
            }
            if !self.active(client) {
                continue;
            }
            if view.membership() == Membership::Member {
                if let Some(row) = self.server.row_at(view.next()) {
                    if matches!(row.kind, RowKind::System { .. }) {
                        run.reach.system_row_read += 1;
                    }
                    if row.kind == RowKind::Tombstone {
                        run.reach.tombstone_read += 1;
                        if view.unsent().iter().any(|u| u.id == row.id) {
                            run.reach.erased_while_unsent += 1;
                        }
                    }
                    let mut next = self.clone();
                    next.input(run, client, Input::Row(row.clone()), &[]);
                    push(run, Label::Row(client), next);
                }
            }
            // The host reads the roster when it changed, and the roster
            // says when the group is orphaned (R3).
            let orphaned_for_me = view.membership() == Membership::Outside
                && self.server.orphaned()
                && roster.contains(me);
            if view.roster() != &roster || !view.roster_fresh() || orphaned_for_me {
                let mut next = self.clone();
                let roster = self.server.roster_for(me);
                next.input(run, client, Input::Roster(roster), &[]);
                push(run, Label::Roster(client), next);
            }
            if view.membership() == Membership::Outside {
                for welcome in self.server.welcomes(me) {
                    if welcome.position < view.next() {
                        continue;
                    }
                    let label = Label::Welcome(client, welcome.position.get());
                    let mut next = self.clone();
                    let input = Input::Welcome {
                        position: welcome.position,
                        epoch: welcome.epoch,
                        members: welcome.members,
                    };
                    next.input(run, client, input, &[]);
                    push(run, label, next);
                }
            }
            if view.work() == &Work::Waiting {
                let mut next = self.clone();
                next.input(run, client, Input::WaitElapsed, &[]);
                push(run, Label::WaitElapsed(client), next);
            }
            if self.clients[client].retries > 0 {
                let mut next = self.clone();
                next.client_mut(client).retries -= 1;
                next.input(run, client, Input::Retry, &[]);
                push(run, Label::Retry(client), next);
            }
            if self.sends_left > 0 && bound.senders.contains(&client) {
                let mut next = self.clone();
                next.sends_left -= 1;
                let id = ClientMessageId(u128::from(self.sends_left) * 10 + me.0);
                next.input(run, client, Input::Send(id), &[]);
                push(run, Label::Send(client), next);
            }
            if self.stops_left > 0 {
                // A stop loses what was not yet sent. The saved state stays.
                // After the restart the client sends again what is not done.
                let mut next = self.clone();
                next.stops_left -= 1;
                next.client_mut(client).wire.clear();
                run.reach.restarted += 1;
                if matches!(view.work(), Work::Pending(_)) {
                    run.reach.restarted_with_pending += 1;
                }
                next.input(run, client, Input::Retry, &[]);
                // A stop that changes nothing only uses up the budget.
                if next.clients[client] != self.clients[client] {
                    push(run, Label::Stop(client), next);
                }
            }
            if self.removes_left > 0 && bound.removable.contains(&client) {
                let mut next = self.clone();
                next.removes_left -= 1;
                next.server.remove_device(me);
                // The server ends the sessions of a removed device. Nothing
                // it holds or sends can change the run from here, so all its
                // states count as one.
                next.clients[client] = Rc::new(new_client(client));
                next.duplicate = next.duplicate.filter(|(from, _)| *from != client);
                push(run, Label::RemoveDevice(client), next);
            }
        }
        if let Some((client, request)) = self.duplicate.clone() {
            let mut next = self.clone();
            next.duplicate = None;
            if next.handle(run, client, request, true) {
                push(run, Label::HandleDuplicate, next);
            }
        }
        if self.enrol_left {
            let mut next = self.clone();
            next.enrol_left = false;
            next.server
                .enrol(DEVICES[2].0, DEVICES[2].1, bound.key_packages);
            push(run, Label::EnrolDevice, next);
        }
        if self.system_rows_left > 0 {
            let mut next = self.clone();
            next.system_rows_left -= 1;
            let row = next.server.write_system_row();
            next.check_log(run);
            for index in 0..next.clients.len() {
                next.give_out_of_order(run, index, &row);
            }
            push(run, Label::SystemRow, next);
        }
        if self.closes_left > 0 {
            let mut next = self.clone();
            next.closes_left -= 1;
            let row = next.server.close();
            next.check_log(run);
            for index in 0..next.clients.len() {
                next.give_out_of_order(run, index, &row);
            }
            push(run, Label::Close, next);
        }
        if self.unsends_left > 0 {
            let mut next = self.clone();
            next.unsends_left -= 1;
            if let Some(row) = next.server.unsend_first_message() {
                run.reach.message_erased += 1;
                next.check_log(run);
                for index in 0..next.clients.len() {
                    next.give_out_of_order(run, index, &row);
                }
                push(run, Label::Unsend, next);
            }
        }
        found
    }

    /// The invariants of the protocol model that can be read from the log.
    /// The search checks them each time the log grows.
    fn check_log(&self, run: &mut Run) {
        let log = self.server.log();
        // Invariant 1 (D1): one commit for each epoch, in order.
        let mut commits = 0;
        // Invariant 9 (CNV-11): no message or commit after the close row.
        if let Some(close) = log
            .iter()
            .position(|s| s.row.kind == RowKind::System { closes: true })
        {
            run.check(
                log[close..]
                    .iter()
                    .all(|s| matches!(s.row.kind, RowKind::System { .. })),
                "CNV-11: a message or commit after the close row",
            );
        }
        // A system row or a tombstone of the server has no epoch.
        let mls_rows = || {
            log.iter()
                .filter(|s| !matches!(s.row.kind, RowKind::System { .. } | RowKind::Tombstone))
        };
        // Rows that hold a client message id: tombstones keep it.
        let id_rows = || {
            log.iter()
                .filter(|s| !matches!(s.row.kind, RowKind::System { .. }))
        };
        for stored in mls_rows() {
            let row = &stored.row;
            // A commit for epoch 0 starts a group again (ADR 013): the
            // epochs count from it.
            if row.starts_group() {
                commits = 0;
            }
            if matches!(row.kind, RowKind::Commit { .. }) {
                run.check(
                    row.epoch.get() == commits,
                    "D1: a commit is not for the next epoch",
                );
                commits += 1;
            } else {
                run.check(
                    row.epoch.get() == commits,
                    "D2: a message row of an old epoch",
                );
            }
        }
        run.check(
            self.server.security_epoch().get() == commits,
            "D1: the epoch is not the number of commits since the start",
        );
        // Invariant 5 (D8): one row for each client message id.
        // Invariant 7 (D3): a one-time KeyPackage is in at most one commit.
        for (index, stored) in id_rows().enumerate() {
            let later = || id_rows().skip(index + 1);
            run.check(
                later().all(|other| other.row.id != stored.row.id),
                "D8: two rows with one client message id",
            );
            for kp in &stored.key_packages {
                let one_time = matches!(kp, KeyPackageId::OneTime(..));
                run.check(
                    !(one_time && later().any(|other| other.key_packages.contains(kp))),
                    "D3: a one-time KeyPackage is in two commits",
                );
            }
        }
    }

    /// The invariants that can be read from one client and the log. The
    /// rows that a client has read never change, so the search checks them
    /// each time the client moves in the log.
    fn check_client(&self, run: &mut Run, index: usize) {
        let log = self.server.log();
        {
            let view = self.clients[index].state.view();
            if view.membership() != Membership::Member {
                return;
            }
            // Invariants 2 and 3 (S1, C3, C6): what the client applied is a
            // prefix of the log, so all clients at one position agree.
            let rows = usize::try_from(view.next().get()).unwrap_or(usize::MAX);
            run.check(rows <= log.len(), "C6: a client is past the end of the log");
            // A client whose group has not started reads no group (R1).
            run.check(
                view.epoch().get() == 0 || view.epoch() == self.server.epoch_after(rows),
                "S1: the epoch of a client is not the epoch of its log position",
            );
            run.check(
                // Before the first commit, the group is the device that made it.
                view.epoch().get() == 0 || view.members() == &self.server.group_after(rows),
                "S1: the members of a client are not the group of its log position",
            );
        }
    }

    /// C6: a row that is not the next one changes nothing.
    fn give_out_of_order(&self, run: &mut Run, index: usize, row: &LogRow) {
        let client = &self.clients[index];
        let view = client.state.view();
        if view.membership() != Membership::Member || row.position <= view.next() {
            return;
        }
        run.reach.row_out_of_order += 1;
        let (same, effects) = decide(&client.state, Input::Row(row.clone()));
        run.check(
            same == client.state && effects == [Effect::FetchLog { from: view.next() }],
            "C6: a row out of order changed the state",
        );
    }

    /// All gaps are closed, nothing is on the way, and each active client is
    /// a member at the end of the log with nothing left to send. In a closed
    /// group: nothing is on the way, and each active client stopped at the
    /// close row or never joined.
    fn settled(&self) -> bool {
        if self.server.is_closed() {
            return self.clients.iter().enumerate().all(|(index, client)| {
                let view = client.state.view();
                let at_close = self
                    .server
                    .row_at(view.next())
                    .is_some_and(|r| r.kind == RowKind::System { closes: true });
                !self.active(index)
                    || (client.wire.is_empty()
                        && match view.membership() {
                            Membership::Stopped => at_close,
                            Membership::Outside => true,
                            Membership::Member => false,
                        })
            });
        }
        // With no active device nothing can move until a device enrols,
        // and an enrolment is an event from outside.
        if !(0..self.clients.len()).any(|i| self.active(i)) {
            return true;
        }
        let roster = self.server.roster();
        let epoch = self.server.security_epoch();
        let end = LogPosition::new(self.server.log().len() as u64);
        let clients_done = self.clients.iter().enumerate().all(|(index, client)| {
            if !self.active(index) {
                return true;
            }
            let view = client.state.view();
            client.wire.is_empty()
                && view.membership() == Membership::Member
                && view.epoch() == epoch
                && view.next() == end
                && view.work() == &Work::Idle
                // A message waits while the group holds only this device:
                // it leaves when another device joins.
                && (view.unsent().is_empty() || !view.has_others())
                && view.roster() == &roster
        });
        if clients_done && self.server.group() == roster {
            return true;
        }
        // A group that started again with one device makes no commit (R3):
        // that device is a member of a group of one at epoch 0, past the
        // rows of the old group.
        let mut active = (0..self.clients.len()).filter(|&i| self.active(i));
        let (Some(only), None) = (active.next(), active.next()) else {
            return false;
        };
        let client = &self.clients[only];
        let view = client.state.view();
        self.server.orphaned()
            && client.wire.is_empty()
            && view.membership() == Membership::Member
            && view.epoch().get() == 0
            && !view.has_others()
            && view.next() == end
            && view.work() == &Work::Idle
            && view.roster() == &roster
    }
}

/// A and B are members. A made the conversation and added B with the normal
/// steps. C is not enrolled.
fn start(run: &mut Run) -> World {
    let mut server = ModelServer::new();
    server.enrol(DEVICES[0].0, DEVICES[0].1, run.bound.key_packages);
    server.enrol(DEVICES[1].0, DEVICES[1].1, run.bound.key_packages);
    let mut world = World {
        server,
        clients: (0..DEVICES.len()).map(|i| Rc::new(new_client(i))).collect(),
        duplicate: None,
        stops_left: 0,
        duplicates_left: 0,
        losses_left: 0,
        sends_left: 0,
        enrol_left: false,
        removes_left: 0,
        system_rows_left: 0,
        closes_left: 0,
        unsends_left: 0,
    };
    world.input(run, 0, Input::NewConversation, &[]);
    // With no faults there is one way to the first settled state, but for the
    // order of steps that do not depend on each other. Take the first step
    // each time.
    while !world.settled() {
        let mut steps = world.next_states(run);
        assert!(!steps.is_empty(), "the start does not settle");
        world = steps.swap_remove(0).1;
    }
    world.stops_left = run.bound.stops;
    world.duplicates_left = run.bound.duplicates;
    world.losses_left = run.bound.losses;
    world.sends_left = run.bound.sends;
    world.enrol_left = true;
    world.removes_left = run.bound.removes;
    world.system_rows_left = run.bound.system_rows;
    world.closes_left = run.bound.closes;
    world.unsends_left = run.bound.unsends;
    world
}

struct Outcome {
    states: usize,
    steps: usize,
    longest: u32,
    reach: Reach,
}

fn trace(parents: &[(u32, Label)], mut at: u32) -> String {
    let mut labels = Vec::new();
    while at != 0 {
        let (parent, label) = parents[at as usize];
        labels.push(format!("{label:?}"));
        at = parent;
    }
    labels.reverse();
    labels.join(" -> ")
}

fn search(name: &str, bound: Bound) -> Outcome {
    let started = Instant::now();
    let mut run = Run {
        bound,
        reach: Reach::default(),
        broken: None,
        broken_by: None,
        cut: 0,
    };
    let first = start(&mut run);
    first.check_log(&mut run);
    (0..first.clients.len()).for_each(|index| first.check_client(&mut run, index));
    assert_eq!(run.broken, None, "the start broke a rule");
    run.reach = Reach::default();

    let mut ids: HashMap<u128, u32, BuildHasherDefault<Passthrough>> = HashMap::default();
    let mut parents: Vec<(u32, Label)> = vec![(0, Label::Start)];
    let mut settled: Vec<bool> = Vec::new();
    // Steps with no fault, as (from, to).
    let mut quiet_steps: Vec<(u32, u32)> = Vec::new();
    let mut steps = 0usize;
    let mut queue = VecDeque::new();
    ids.insert(fingerprint(&first), 0);
    queue.push_back((0u32, first));

    while let Some((id, world)) = queue.pop_front() {
        if id % 200_000 == 0 && id > 0 {
            eprintln!("  ... {id} states checked, {} known", ids.len());
        }
        settled.push(world.settled());
        let next_states = world.next_states(&mut run);
        if let Some(text) = &run.broken {
            panic!(
                "{text}\n  after: {} -> {:?}\n  state before the last step: {world:?}",
                trace(&parents, id),
                run.broken_by
            );
        }
        for (label, next) in next_states {
            steps += 1;
            let known = ids.len() as u32;
            let print = fingerprint(&next);
            let to = match ids.get(&print) {
                Some(to) => *to,
                None => {
                    ids.insert(print, known);
                    parents.push((id, label));
                    queue.push_back((known, next));
                    known
                }
            };
            if !label.is_fault() && to != id {
                quiet_steps.push((id, to));
            }
        }
    }
    let states = ids.len();
    drop(ids);
    assert_eq!(settled.len(), states);
    assert_eq!(
        run.cut, 0,
        "{} steps need more commits than the bound allows",
        run.cut
    );

    // Progress (S4). With no more faults:
    // 1. No cycle: every continuation ends after a bounded number of steps.
    // 2. Every end is settled: no continuation ends in a stuck state.
    // Together: every continuation reaches a settled state. This is stronger
    // than "some continuation does", so the random wait cannot livelock.
    let mut out_degree = vec![0u32; states];
    let mut into: Vec<Vec<u32>> = vec![Vec::new(); states];
    for (from, to) in &quiet_steps {
        out_degree[*from as usize] += 1;
        into[*to as usize].push(*from);
    }
    for (id, degree) in out_degree.iter().enumerate() {
        assert!(
            *degree > 0 || settled[id],
            "progress: a state with no next step is not settled\n  after: {}",
            trace(&parents, id as u32)
        );
    }
    // Longest way to an end, from the ends backward.
    let mut longest = vec![0u32; states];
    let mut left = out_degree.clone();
    let mut ready: Vec<u32> = (0..states as u32)
        .filter(|id| left[*id as usize] == 0)
        .collect();
    let mut done = 0usize;
    while let Some(id) = ready.pop() {
        done += 1;
        for from in &into[id as usize] {
            let from = *from as usize;
            longest[from] = longest[from].max(longest[id as usize] + 1);
            left[from] -= 1;
            if left[from] == 0 {
                ready.push(from as u32);
            }
        }
    }
    if done != states {
        let stuck = (0..states).find(|id| left[*id] > 0).unwrap_or(0);
        panic!(
            "progress: a cycle of steps with no fault (possible livelock), {} states\n  one of them after: {}",
            states - done,
            trace(&parents, stuck as u32)
        );
    }
    let outcome = Outcome {
        states,
        steps,
        longest: longest.iter().copied().max().unwrap_or(0),
        reach: run.reach,
    };
    println!("exhaustive search, {name}: {bound:?}");
    println!(
        "  {} states explored, {} steps, {:.1} s",
        outcome.states,
        outcome.steps,
        started.elapsed().as_secs_f64()
    );
    println!(
        "  with no more faults every run settles in at most {} steps",
        outcome.longest
    );
    println!("  {:?}", outcome.reach);
    outcome
}

fn assert_reach(reach: &Reach, bound: Bound) {
    assert!(reach.pending_dropped > 0, "never dropped a pending commit");
    assert!(reach.pending_merged > 0, "never applied a pending commit");
    assert!(
        reach.stale_for_epoch > 0,
        "never got `stale` for an old epoch"
    );
    assert!(
        reach.stale_for_removal > 0,
        "never got `stale` for an open removal"
    );
    assert!(
        reach.stored_row_returned > 0,
        "a repeated id never got the stored row"
    );
    assert!(reach.removal_gap_closed > 0, "never closed a removal gap");
    assert!(reach.add_gap_closed > 0, "never closed an add gap");
    assert!(reach.joined_from_welcome > 0, "never joined from a Welcome");
    assert!(reach.restarted > 0, "never restarted a client");
    assert!(
        reach.restarted_with_pending > 0,
        "never restarted with a pending commit"
    );
    assert!(reach.waited > 0, "never waited before closing a gap");
    assert!(reach.two_waiting > 0, "never had two clients in the wait");
    assert!(reach.message_accepted > 0, "never had a message accepted");
    assert!(reach.row_out_of_order > 0, "never gave a row out of order");
    if bound.system_rows > 0 {
        assert!(reach.system_row_read > 0, "never read a system row");
    }
    if bound.unsends > 0 {
        assert!(reach.message_erased > 0, "never erased a message");
        assert!(reach.tombstone_read > 0, "never read a tombstone");
        assert!(
            reach.erased_while_unsent > 0,
            "never read the tombstone of a message the client still had unsent"
        );
    }
    if bound.closes > 0 {
        assert!(reach.stopped_at_close > 0, "never stopped at a close row");
        assert!(
            reach.post_after_close > 0,
            "never refused a post after the close"
        );
    }
}

/// For work on the search:
/// `BOUND=stops,duplicates,losses,sends,commits,system_rows,closes`.
#[test]
#[ignore = "a tool to try other bounds"]
fn try_a_bound() {
    let Ok(text) = std::env::var("BOUND") else {
        println!("no BOUND is set: this tool does nothing");
        return;
    };
    let n: Vec<u64> = text.split(',').filter_map(|v| v.parse().ok()).collect();
    let [stops, duplicates, losses, sends, commits, system_rows, closes] = n[..] else {
        panic!("set BOUND=stops,duplicates,losses,sends,commits,system_rows,closes");
    };
    let bound = Bound {
        stops: stops as u8,
        duplicates: duplicates as u8,
        losses: losses as u8,
        sends: sends as u8,
        system_rows: system_rows as u8,
        closes: closes as u8,
        commits,
        ..STRATEGY_BOUND
    };
    let outcome = search("chosen bound", bound);
    assert_reach(&outcome.reach, bound);
}

#[test]
fn every_order_of_events_keeps_the_rules_and_settles() {
    for (name, bound) in [
        "no loss",
        "no repeated request",
        "a system row",
        "a close",
        "an unsend",
    ]
    .into_iter()
    .zip(DEFAULT_BOUNDS)
    {
        let outcome = search(name, bound);
        assert_reach(&outcome.reach, bound);
    }
}

#[test]
#[ignore = "about a minute with no optimisation; CI runs it with --release"]
fn every_order_of_events_at_the_strategy_bound() {
    let outcome = search("strategy bound", STRATEGY_BOUND);
    assert_reach(&outcome.reach, STRATEGY_BOUND);
    assert!(
        outcome.reach.last_resort_given > 0,
        "never gave a last-resort KeyPackage"
    );
}

#[test]
#[ignore = "10.4 million states, about 140 seconds with --release"]
fn every_order_of_events_with_a_system_row_at_the_strategy_bound() {
    let outcome = search("strategy bound with a system row", SYSTEM_ROW_BOUND);
    assert_reach(&outcome.reach, SYSTEM_ROW_BOUND);
}

#[test]
#[ignore = "5.3 million states, about 75 seconds with --release"]
fn every_order_of_events_with_a_close_at_the_strategy_bound() {
    let outcome = search("strategy bound with a close", CLOSE_BOUND);
    assert_reach(&outcome.reach, CLOSE_BOUND);
}

#[test]
#[ignore = "1.9 million states, about 25 seconds with --release"]
fn every_order_of_events_with_an_unsend_at_the_strategy_bound() {
    let outcome = search("strategy bound with an unsend", UNSEND_BOUND);
    assert_reach(&outcome.reach, UNSEND_BOUND);
}

#[test]
#[ignore = "CI runs it with --release"]
fn every_order_of_events_with_a_group_that_starts_again() {
    let outcome = search("restart bound", RESTART_BOUND);
    assert_reach(&outcome.reach, RESTART_BOUND);
    assert!(
        outcome.reach.group_started_again > 0,
        "the group never started again"
    );
}

#[test]
#[ignore = "5.8 million states, about 80 seconds with --release"]
fn every_order_of_events_at_the_large_bound() {
    let outcome = search("large bound", LARGE_BOUND);
    assert_reach(&outcome.reach, LARGE_BOUND);
}
