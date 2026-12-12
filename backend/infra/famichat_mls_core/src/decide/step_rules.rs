//! The rules of one step, as assertions.
//!
//! The Kani proofs run them for every state and input of a bounded size:
//! up to three devices, up to two unsent messages, any counter value.
//! A test runs them on stable Rust for a listed set of states and inputs.

#![allow(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    clippy::panic,
    reason = "assertions for tests and proofs; a failed rule must panic"
)]

use super::*;

fn commit_of(input: &Input) -> Option<(&LogRow, &DeviceSet, &DeviceSet)> {
    match input {
        Input::Row(row) => match &row.kind {
            RowKind::Commit { adds, removes } => Some((row, adds, removes)),
            RowKind::Message | RowKind::System { .. } | RowKind::Tombstone => None,
        },
        _ => None,
    }
}

/// One group of assertions in `check_step`.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Rule {
    /// The new state is well formed, and a stopped client stays stopped.
    Shape,
    C1,
    C3,
    C4,
    /// C6, the part about the saved state.
    C6,
    /// C6, the part about the effects.
    C6Effects,
    C9,
    /// A system row that the server wrote changes only the position.
    E1,
    /// The system row that closes the group stops the client, with nothing
    /// posted (CNV-11).
    E2,
    /// A tombstone changes only the position, and an unsent message of this
    /// device with its id (MSG-09).
    E3,
    /// A client whose group has not started moves past each row but a
    /// commit for epoch 0, and opens none.
    R1,
    /// A commit for epoch 0 of another device: the client leaves its group
    /// and waits for a Welcome from that row.
    R2,
    /// A group is made only for a new conversation, or by a roster device
    /// outside an orphaned group.
    R3,
}

/// The rules to check. A Kani proof takes one rule, so that the solver can
/// leave out what the rule does not read. The test takes all.
#[derive(Clone, Copy)]
pub(super) struct Rules(pub Option<Rule>);

impl Rules {
    fn has(self, rule: Rule) -> bool {
        self.0.is_none_or(|only| only == rule)
    }
}

/// Take one step and check the rules on it.
pub(super) fn check_step(old: &State, input: &Input, rules: Rules) {
    let (new, effects) = decide(old, input.clone());
    let (o, n) = (&old.view, &new.view);
    let count = |wanted: fn(&Effect) -> bool| effects.iter().filter(|e| wanted(e)).count();
    let stopped = n.membership == Membership::Stopped;
    let was_member = o.membership == Membership::Member;
    let next_commit = commit_of(input).filter(|(row, ..)| was_member && row.position == o.next);
    let own_row = next_commit.is_some_and(|(row, ..)| row.sender == o.me);
    let other_row = next_commit.is_some_and(|(row, ..)| row.sender != o.me);
    // R1, R2: a commit for epoch 0 of another device starts a new group.
    let new_group_row = next_commit.is_some_and(|(row, ..)| {
        row.sender != o.me
            && row.starts_group()
            && (o.epoch == Epoch(0) || !o.roster.contains(o.me))
    });
    // R2: a member in the roster cannot see a new first commit: it stops.
    let replayed_start = next_commit.is_some_and(|(row, ..)| {
        row.sender != o.me && row.starts_group() && o.epoch != Epoch(0) && o.roster.contains(o.me)
    });
    // R1: a commit before the start of this client's group is moved past.
    let before_start =
        next_commit.is_some_and(|(row, ..)| o.epoch == Epoch(0) && !row.starts_group());
    // R3: a roster device outside an orphaned group makes a new group.
    let restart_from = match input {
        Input::Roster(roster) | Input::Stale { roster, .. } => roster
            .orphaned
            .filter(|_| o.membership == Membership::Outside && roster.devices.contains(o.me)),
        _ => None,
    };
    let restarts = restart_from.is_some();

    if let Input::Rejected(id) = input {
        if !stopped {
            let mut expected = o.clone();
            expected.unsent.retain(|message| message.id != *id);
            assert!(
                n == &expected && effects.is_empty(),
                "only the refused id leaves"
            );
        }
    }

    if rules.has(Rule::Shape) {
        assert!(n.well_formed(), "the new state is well formed");
        assert!(n.me == o.me, "the device id never changes");
        if o.membership == Membership::Stopped {
            assert!(
                new == *old && effects.is_empty(),
                "a stopped client takes no step"
            );
        }
        if stopped && !effects.is_empty() {
            assert!(
                effects.len() == 1 && count(|e| matches!(e, Effect::StopAndReport(_))) == 1,
                "a client that stops does nothing else"
            );
        }
    }

    if rules.has(Rule::C1) {
        // C1: the version never goes down. It goes up with each change.
        assert!(new.version >= old.version, "C1");
        let at_end = old.version.next().is_none();
        assert!(
            (n == o && new.version == old.version)
                || new.version > old.version
                || (at_end && stopped),
            "C1: a changed state has a higher version"
        );
    }

    if rules.has(Rule::C3) {
        // C3: the client applies its own commit only when it reads it in the
        // log, and drops it when a different commit took the epoch.
        let had_pending = matches!(o.work, Work::Pending(_));
        let merges = count(|e| matches!(e, Effect::MergePendingCommit));
        let clears = count(|e| matches!(e, Effect::ClearPendingCommit));
        let makes = count(|e| matches!(e, Effect::MakeCommit { .. }));
        assert!(
            merges == 0 || (merges == 1 && own_row && had_pending),
            "C3: own commit applied only when read in the log"
        );
        assert!(
            clears == 0 || (clears == 1 && other_row && had_pending),
            "C3: own commit dropped only for a different commit"
        );
        assert!(merges + clears <= 1, "a pending commit is used one time");
        if had_pending && other_row && !new_group_row && !before_start && !stopped {
            let at = |wanted: fn(&Effect) -> bool| effects.iter().position(wanted);
            let dropped = at(|e| matches!(e, Effect::ClearPendingCommit));
            let applied = at(|e| matches!(e, Effect::ApplyCommit { .. }));
            assert!(
                dropped.is_some() && applied.is_some() && dropped < applied,
                "C3: the drop comes before the client reads on"
            );
        }
        if had_pending && merges + clears == 0 {
            assert!(
                n.work == o.work && makes == 0,
                "a pending commit does not go away"
            );
        }
        assert!(makes <= 1, "at most one new commit");
        if makes == 1 {
            let Work::Pending(commit) = &n.work else {
                panic!("a new commit is kept as pending");
            };
            // The commit closes the gap. It removes each device that is not in
            // the roster.
            let (to_add, to_remove) = n.gap();
            assert!(commit.adds.is_subset(&to_add) && commit.removes == to_remove);
            assert!(n.roster.contains(n.me));
        }
        if matches!(n.work, Work::Pending(_)) && n.work != o.work {
            assert!(makes == 1, "a pending commit comes from MakeCommit");
        }
    }

    if rules.has(Rule::C4) {
        // C4: no message leaves while the group holds a device that is not in
        // the roster.
        for effect in effects.iter() {
            if let Effect::EncryptAndPost { id, epoch } = effect {
                assert!(n.members.is_subset(&n.roster), "C4");
                assert!(n.membership == Membership::Member && *epoch == n.epoch);
                assert!(!matches!(n.work, Work::Pending(_)));
                // A device that joins later can read the message.
                assert!(n.has_others(), "no message into a group of one");
                // A retry uses the id that the person's request had.
                assert!(n.unsent.iter().any(|u| u.id == *id));
            }
        }
    }

    let row = match input {
        Input::Row(row) => Some(row),
        _ => None,
    };
    if rules.has(Rule::C6) {
        // C6: rows are read strictly in position order.
        assert!(n.next >= o.next, "C6: the position never goes back");
        let joins = matches!(input, Input::Welcome { .. }) && o.membership == Membership::Outside;
        if n.next != o.next {
            let read_next = row.is_some_and(|r| was_member && r.position == o.next);
            assert!(
                joins || restarts || (read_next && Some(n.next) == o.next.next()),
                "C6: one row at a time"
            );
        }
        if n.epoch != o.epoch {
            let leaves = (new_group_row || restarts) && n.epoch == Epoch(0);
            assert!(
                joins || leaves || (next_commit.is_some() && Some(n.epoch) == o.epoch.next()),
                "a commit row moves the epoch by one"
            );
        }
        if n.members != o.members {
            assert!(joins || restarts || next_commit.is_some() || *input == Input::NewConversation);
        }
    }

    if rules.has(Rule::C6Effects) {
        // C6: no effect reads a row that is not the next one.
        for effect in effects.iter() {
            if let Effect::Decrypt { position } | Effect::ApplyCommit { position } = effect {
                assert!(
                    row.is_some_and(|r| r.position == o.next) && *position == o.next,
                    "C6: only the next row is read"
                );
            }
        }
        // The execute part opens the bytes of a row only if `reads_row`.
        if let Some(row) = row.filter(|r| !o.reads_row(r.position)) {
            let fetch = [Effect::FetchLog { from: o.next }];
            let missing = was_member && row.position > o.next;
            // A row out of order changes nothing, but a message of this
            // device in the log is no longer unsent.
            let mut expected = o.clone();
            if row.position < o.next && row.holds_message_of(o.me) {
                expected.unsent.retain(|u| u.id != row.id);
            }
            // A change to the view can fill a counter and stop the client.
            if !stopped {
                assert!(*n == expected, "C6: a row out of order changes nothing");
                let expected = if missing { &fetch[..] } else { &[] };
                assert!(
                    effects.iter().eq(expected.iter()),
                    "C6: a missing position stops the read"
                );
            }
        }
    }

    if rules.has(Rule::E1) {
        // E1: the client moves past the next system row, whatever its epoch,
        // sender or id. The row does not change the group or the epoch, and
        // the client does not open it.
        let system = row.filter(|r| {
            r.kind == RowKind::System { closes: false } && was_member && r.position == o.next
        });
        let room = o.next.next().is_some() && old.version.next().is_some();
        if system.is_some() && room {
            assert!(!stopped, "E1: a system row does not stop the client");
            assert!(
                Some(n.next) == o.next.next(),
                "E1: the position moves by one"
            );
            assert!(
                n.epoch == o.epoch && n.members == o.members && n.membership == o.membership,
                "E1: a system row does not change the group"
            );
            let opens = |e: &Effect| {
                matches!(
                    e,
                    Effect::Decrypt { .. }
                        | Effect::ApplyCommit { .. }
                        | Effect::JoinFromWelcome { .. }
                )
            };
            assert!(
                count(opens) == 0,
                "E1: the client does not open a system row"
            );
        }
    }

    if rules.has(Rule::E2) {
        // E2: the row that closes the group stops the client, whatever its
        // epoch, sender or id. The only effect is the report: no message,
        // commit or claim leaves, also for unsent messages and a pending
        // commit. A stopped client takes no more steps (Shape), so nothing
        // is posted after it.
        let close = row.filter(|r| {
            r.kind == RowKind::System { closes: true } && was_member && r.position == o.next
        });
        if close.is_some() {
            assert!(stopped, "E2: the close row stops the client");
            assert!(
                effects
                    .iter()
                    .eq([Effect::StopAndReport(Report::Closed)].iter()),
                "E2: the client reports the close and posts nothing"
            );
        }
    }

    if rules.has(Rule::E3) {
        // E3: the client moves past the next tombstone, whatever its epoch
        // and sender. It opens nothing and does not change the group. The
        // unsent message with the tombstone's id is in the log; every other
        // unsent message stays.
        let tombstone =
            row.filter(|r| r.kind == RowKind::Tombstone && was_member && r.position == o.next);
        let room = o.next.next().is_some() && old.version.next().is_some();
        if let Some(r) = tombstone.filter(|_| room) {
            assert!(!stopped, "E3: a tombstone does not stop the client");
            assert!(
                Some(n.next) == o.next.next(),
                "E3: the position moves by one"
            );
            assert!(
                n.epoch == o.epoch && n.members == o.members && n.membership == o.membership,
                "E3: a tombstone does not change the group"
            );
            let opens = |e: &Effect| {
                matches!(
                    e,
                    Effect::Decrypt { .. }
                        | Effect::ApplyCommit { .. }
                        | Effect::JoinFromWelcome { .. }
                )
            };
            assert!(count(opens) == 0, "E3: the client opens no tombstone");
            assert!(
                n.unsent.iter().all(|u| u.id != r.id),
                "E3: the message of the tombstone is not unsent"
            );
            assert!(
                o.unsent
                    .iter()
                    .filter(|u| u.id != r.id)
                    .all(|u| n.unsent.iter().any(|k| k.id == u.id)),
                "E3: every other unsent message stays"
            );
        }
    }

    let opens = |e: &Effect| {
        matches!(
            e,
            Effect::Decrypt { .. } | Effect::ApplyCommit { .. } | Effect::JoinFromWelcome { .. }
        )
    };

    if rules.has(Rule::R1) {
        // R1: before its group starts in the log, a client moves past each
        // row but a commit for epoch 0 and the close row. It opens none.
        let before_start = row.filter(|r| {
            was_member
                && o.epoch == Epoch(0)
                && r.position == o.next
                && !r.starts_group()
                && r.kind != (RowKind::System { closes: true })
        });
        let room = o.next.next().is_some() && old.version.next().is_some();
        if before_start.is_some() && room {
            assert!(
                !stopped,
                "R1: a row before the start does not stop the client"
            );
            assert!(
                Some(n.next) == o.next.next(),
                "R1: the position moves by one"
            );
            assert!(
                n.epoch == o.epoch && n.members == o.members && n.membership == o.membership,
                "R1: a row before the start does not change the group"
            );
            assert!(
                count(opens) == 0,
                "R1: the client opens no row before the start"
            );
        }
    }

    if rules.has(Rule::R2) {
        // R2: a commit for epoch 0 of another device: the client leaves its
        // group, drops its pending commit, and waits at that row for the
        // Welcome of the new group. Nothing leaves.
        if new_group_row && old.version.next().is_some() {
            let had_pending = matches!(o.work, Work::Pending(_));
            assert!(!stopped, "R2: a new group does not stop the client");
            assert!(
                n.membership == Membership::Outside && n.members.is_empty(),
                "R2: the client leaves its group"
            );
            assert!(n.next == o.next, "R2: the Welcome of this row stays usable");
            assert!(n.work == Work::Idle && n.epoch == Epoch(0));
            let clears = count(|e| matches!(e, Effect::ClearPendingCommit));
            assert!(
                clears == usize::from(had_pending),
                "R2: a pending commit is dropped"
            );
            assert!(count(|e| matches!(e, Effect::FetchWelcome)) == 1);
            assert!(
                effects.len() == clears + 1,
                "R2: nothing else is done, nothing is posted"
            );
        }
        if replayed_start {
            assert!(
                stopped
                    && effects
                        .iter()
                        .eq([Effect::StopAndReport(Report::BadCommit)].iter()),
                "R2: an old first commit given again stops a member in the roster"
            );
        }
    }

    if rules.has(Rule::R3) {
        // R3: a group is made for a new conversation, or by a roster device
        // outside an orphaned group, and nowhere else. The new group holds
        // only this device, at epoch 0.
        let creates = count(|e| matches!(e, Effect::CreateGroup));
        assert!(creates <= 1, "R3: one group at a time");
        if creates == 1 {
            assert!(
                restarts || *input == Input::NewConversation,
                "R3: no group is made from any other input"
            );
            assert!(n.membership == Membership::Member && n.epoch == Epoch(0));
            assert!(n.members.contains(n.me) && !n.has_others());
            assert!(
                effects.first() == Some(&Effect::CreateGroup),
                "R3: the group is made before any other effect"
            );
        }
        if let Some(log_end) = restart_from.filter(|_| !stopped) {
            assert!(creates == 1, "R3: an orphaned group starts again");
            assert!(
                n.next >= log_end,
                "R3: the rows of the old group are not read"
            );
        }
    }

    if rules.has(Rule::C9) {
        // C9: a commit that does not fit the roster makes the client read the
        // roster again before it closes a gap.
        // A commit for epoch 0 is not applied (R2): the Welcome of the new
        // group is checked instead.
        if let Some((_, adds, removes)) =
            next_commit.filter(|_| other_row && !new_group_row && !before_start && !stopped)
        {
            if !adds.is_subset(&o.roster) || !removes.is_disjoint(&o.roster) {
                assert!(!n.roster_fresh, "C9");
            }
        }
        // A commit closes the gap that a fresh roster shows.
        if count(|e| matches!(e, Effect::MakeCommit { .. })) > 0 {
            assert!(
                o.roster_fresh || matches!(input, Input::Roster(_) | Input::Stale { .. }),
                "no commit from an old roster"
            );
        }
        let closes_gap = |e: &Effect| matches!(e, Effect::StartWait | Effect::ClaimKeyPackages(_));
        if count(closes_gap) > 0 {
            assert!(
                n.roster_fresh || *input == Input::Retry,
                "no new work on a gap with an old roster"
            );
        }
    }
}
#[cfg(kani)]
mod proofs {
    use super::*;

    /// The proofs cover each state with up to this number of devices and
    /// unsent messages, and any value of each counter.
    const DEVICES: u8 = 3;

    fn any_set() -> DeviceSet {
        let mut set = DeviceSet::new();
        for id in 1..=u128::from(DEVICES) {
            if kani::any() {
                set.insert(DeviceId(id));
            }
        }
        set
    }

    fn any_device() -> DeviceId {
        let id: u8 = kani::any();
        kani::assume((1..=DEVICES).contains(&id));
        DeviceId(u128::from(id))
    }

    fn any_message_id() -> ClientMessageId {
        let id: u8 = kani::any();
        kani::assume((1..=3).contains(&id));
        ClientMessageId(u128::from(id))
    }

    fn any_roster() -> Roster {
        Roster {
            devices: any_set(),
            own_person: any_set(),
            orphaned: kani::any::<bool>().then(|| LogPosition(kani::any())),
        }
    }

    fn any_state(unsent_len: usize) -> State {
        let work = match kani::any::<u8>() {
            0 => Work::Idle,
            1 => Work::Waiting,
            2 => Work::Claiming,
            _ => Work::Pending(PendingCommit {
                adds: any_set(),
                removes: any_set(),
            }),
        };
        let membership = match kani::any::<u8>() {
            0 => Membership::Outside,
            1 => Membership::Member,
            _ => Membership::Stopped,
        };
        // The number of unsent messages is fixed for each proof. Kani is
        // slow on a list whose length it does not know.
        let mut unsent = UnsentList::with_capacity(unsent_len);
        for _ in 0..unsent_len {
            unsent.push(Unsent {
                id: any_message_id(),
                posted_in: kani::any::<bool>().then(|| Epoch(kani::any())),
            });
        }
        let view = View {
            me: any_device(),
            membership,
            epoch: Epoch(kani::any()),
            next: LogPosition(kani::any()),
            members: any_set(),
            roster: any_set(),
            own_person: any_set(),
            roster_fresh: kani::any(),
            work,
            unsent,
        };
        kani::assume(view.well_formed());
        State {
            version: StateVersion(kani::any()),
            view,
        }
    }

    fn any_row_of(commit: bool) -> LogRow {
        LogRow {
            position: LogPosition(kani::any()),
            epoch: Epoch(kani::any()),
            sender: any_device(),
            id: any_message_id(),
            kind: if commit {
                RowKind::Commit {
                    adds: any_set(),
                    removes: any_set(),
                }
            } else {
                RowKind::Message
            },
        }
    }

    fn any_row() -> LogRow {
        let mut row = any_row_of(kani::any());
        if kani::any() {
            row.kind = if kani::any() {
                RowKind::Tombstone
            } else {
                RowKind::System {
                    closes: kani::any(),
                }
            };
        }
        row
    }

    fn any_tombstone() -> LogRow {
        let mut row = any_row_of(false);
        row.kind = RowKind::Tombstone;
        row
    }

    fn any_system_row(closes: bool) -> LogRow {
        let mut row = any_row_of(false);
        row.kind = RowKind::System { closes };
        row
    }

    fn any_stale() -> Input {
        Input::Stale {
            epoch: Epoch(kani::any()),
            roster: any_roster(),
        }
    }

    fn any_report() -> Report {
        match kani::any::<u8>() {
            0 => Report::BadCommit,
            1 => Report::BadRow,
            2 => Report::OwnCommitUnknown,
            3 => Report::CounterFull,
            4 => Report::Closed,
            _ => Report::LocalError,
        }
    }

    fn any_welcome() -> Input {
        Input::Welcome {
            position: LogPosition(kani::any()),
            epoch: Epoch(kani::any()),
            members: any_set(),
        }
    }

    // Each proof takes one rule, one kind of input and one number of unsent
    // messages. Kani also checks each for a panic or an overflow. Loops run
    // over at most three unsent messages and eight effects. Kani fails a
    // proof if a loop needs more turns than the unwind number, or if a list
    // gets more items than its model has room for.
    macro_rules! proofs {
        ($($name:ident: $rule:ident, $unsent:expr, $input:expr;)*) => {$(
            #[kani::proof]
            #[kani::unwind(10)]
            fn $name() {
                check_step(&any_state($unsent), &$input, Rules(Some(Rule::$rule)));
            }
        )*};
    }

    proofs! {
        // C1, and no panic or overflow, for each kind of input.
        c1_new_conversation: C1, 1, Input::NewConversation;
        // C1 for a log row is in four proofs, one for each kind of row,
        // because one proof for all kinds needs more memory than a CI
        // machine has.
        c1_commit_row: C1, 1, Input::Row(any_row_of(true));
        c1_message_row: C1, 1, Input::Row(any_row_of(false));
        c1_tombstone_row: C1, 1, Input::Row(any_tombstone());
        c1_system_row: C1, 1, Input::Row(any_system_row(kani::any()));
        c1_stale: C1, 1, any_stale();
        c1_roster: C1, 1, Input::Roster(any_roster());
        c1_send: C1, 0, Input::Send(any_message_id());
        c1_rejected: C1, 2, Input::Rejected(any_message_id());
        c1_wait_elapsed: C1, 1, Input::WaitElapsed;
        c1_key_packages: C1, 1, Input::KeyPackages(any_set());
        c1_welcome: C1, 1, any_welcome();
        c1_retry: C1, 1, Input::Retry;
        c1_refused: C1, 1, Input::Refused(any_report());
        // C3, for each input that can touch the pending commit.
        c3_log_row: C3, 0, Input::Row(any_row());
        c3_stale: C3, 0, any_stale();
        c3_roster: C3, 0, Input::Roster(any_roster());
        c3_wait_elapsed: C3, 0, Input::WaitElapsed;
        c3_key_packages: C3, 0, Input::KeyPackages(any_set());
        c3_retry: C3, 0, Input::Retry;
        // C4, for each input that can send a message.
        // C4 for a message row with one unsent message is the large proof
        // after this list.
        c4_commit_row: C4, 1, Input::Row(any_row_of(true));
        c4_stale: C4, 1, any_stale();
        c4_roster: C4, 1, Input::Roster(any_roster());
        c4_send: C4, 0, Input::Send(any_message_id());
        c4_wait_elapsed: C4, 1, Input::WaitElapsed;
        c4_key_packages: C4, 1, Input::KeyPackages(any_set());
        c4_welcome: C4, 1, any_welcome();
        c4_retry: C4, 1, Input::Retry;
        // C6, for the inputs that move the client in the log.
        c6_log_row: C6, 0, Input::Row(any_row());
        c6_welcome: C6, 0, any_welcome();
        c6_effects_log_row: C6Effects, 0, Input::Row(any_row());
        // C9, for a log row and for each input that can make a commit or
        // close a gap.
        c9_log_row: C9, 0, Input::Row(any_row());
        c9_stale: C9, 0, any_stale();
        c9_roster: C9, 0, Input::Roster(any_roster());
        c9_wait_elapsed: C9, 0, Input::WaitElapsed;
        c9_key_packages: C9, 0, Input::KeyPackages(any_set());
        c9_retry: C9, 0, Input::Retry;
        // E1, for a system row with any epoch, sender and id.
        e1_system_row: E1, 1, Input::Row(any_system_row(false));
        // E2, for the close row with any epoch, sender and id, and up to two
        // unsent messages that must not leave.
        e2_close_row: E2, 2, Input::Row(any_system_row(true));
        // E3, for a tombstone with any epoch, sender and id, and up to two
        // unsent messages: the one it names leaves the list, the other stays.
        e3_tombstone_row: E3, 2, Input::Row(any_tombstone());
        // R1, R2: rows before the start of a group, and a new group. R1
        // says nothing about unsent messages; with one unsent message the
        // proof needs more than 15 GB (C1 checks that case for a row).
        r1_log_row: R1, 0, Input::Row(any_row());
        r2_log_row: R2, 1, Input::Row(any_row_of(true));
        // R3, for each input; a group is made only where the rule says.
        r3_new_conversation: R3, 0, Input::NewConversation;
        r3_log_row: R3, 0, Input::Row(any_row());
        r3_stale: R3, 0, any_stale();
        r3_roster: R3, 0, Input::Roster(any_roster());
        r3_welcome: R3, 0, any_welcome();
        r3_retry: R3, 0, Input::Retry;
        r3_key_packages: R3, 0, Input::KeyPackages(any_set());
        r3_wait_elapsed: R3, 0, Input::WaitElapsed;
        // The shape of the state.
        shape_log_row: Shape, 0, Input::Row(any_row());
        shape_roster: Shape, 0, Input::Roster(any_roster());
        shape_welcome: Shape, 0, any_welcome();
        shape_refused: Shape, 1, Input::Refused(any_report());
    }

    // A large proof: the solver needs about 17 GB of memory and 200 s. A
    // usual CI machine does not have that memory, so the proof runs only
    // with the feature `large-proofs`. The stable test and the exhaustive
    // search check this case on each run.
    #[cfg(feature = "large-proofs")]
    proofs! {
        c4_message_row_one_unsent: C4, 1, Input::Row(any_row_of(false));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MAX: u64 = u64::MAX;

    fn sets() -> Vec<DeviceSet> {
        (0..8u8)
            .map(|bits| {
                (1..=3u8)
                    .filter(|id| bits & (1 << (id - 1)) != 0)
                    .map(|id| DeviceId(u128::from(id)))
                    .collect()
            })
            .collect()
    }

    /// Every well-formed state over three devices with the given counters.
    fn states(version: u64, epoch: u64, next: u64, full: bool) -> Vec<State> {
        let me = DeviceId(1);
        let mut works = vec![Work::Idle, Work::Waiting, Work::Claiming];
        for adds in sets() {
            for removes in sets() {
                works.push(Work::Pending(PendingCommit {
                    adds: adds.clone(),
                    removes,
                }));
            }
        }
        let message = |id, posted_in: Option<u64>| Unsent {
            id: ClientMessageId(id),
            posted_in: posted_in.map(Epoch),
        };
        let mut unsents = vec![vec![], vec![message(1, Some(epoch)), message(2, None)]];
        let mut people = vec![(5, true)];
        if full {
            unsents.push(vec![message(1, None)]);
            people.extend([(1, true), (5, false)]);
        }
        let memberships = [Membership::Outside, Membership::Member, Membership::Stopped];
        let mut found = Vec::new();
        for membership in memberships {
            for members in sets() {
                for roster in sets() {
                    for work in &works {
                        for unsent in &unsents {
                            for (own_person, roster_fresh) in people.clone() {
                                let view = View {
                                    me,
                                    membership,
                                    epoch: Epoch(epoch),
                                    next: LogPosition(next),
                                    members: members.clone(),
                                    roster: roster.clone(),
                                    own_person: sets()[own_person].clone(),
                                    roster_fresh,
                                    work: work.clone(),
                                    unsent: unsent.clone(),
                                };
                                if view.well_formed() {
                                    found.push(State {
                                        version: StateVersion(version),
                                        view,
                                    });
                                }
                            }
                        }
                    }
                }
            }
        }
        found
    }

    /// Inputs near the counters of the state: the row before, the next row,
    /// the row after, this epoch and its neighbours.
    fn inputs(epoch: u64, next: u64, full: bool) -> Vec<Input> {
        let near = |value: u64| {
            let mut values = vec![value.saturating_sub(1), value, value.saturating_add(1)];
            values.dedup();
            values
        };
        let mut found = vec![
            Input::NewConversation,
            Input::WaitElapsed,
            Input::Retry,
            Input::Send(ClientMessageId(1)),
            Input::Send(ClientMessageId(9)),
            Input::Rejected(ClientMessageId(1)),
            Input::Rejected(ClientMessageId(9)),
            Input::Refused(Report::BadCommit),
            Input::Refused(Report::LocalError),
        ];
        // Commits that add and remove different devices, and one that adds
        // and removes the same device.
        let mut kinds = vec![
            RowKind::Message,
            RowKind::System { closes: false },
            RowKind::System { closes: true },
            RowKind::Tombstone,
        ];
        for adds in sets() {
            for removes in sets() {
                if adds.is_disjoint(&removes) || adds == sets()[2] {
                    kinds.push(RowKind::Commit {
                        adds: adds.clone(),
                        removes,
                    });
                }
            }
        }
        // Epoch 0 is the start of a group (R1, R2), so it is always there.
        let mut epochs = vec![epoch, 0];
        if full {
            epochs.push(epoch.saturating_add(1));
        }
        epochs.dedup();
        let epochs = &epochs[..];
        for position in near(next) {
            for row_epoch in epochs.iter().copied() {
                for sender in 1..=3 {
                    for kind in &kinds {
                        found.push(Input::Row(LogRow {
                            position: LogPosition(position),
                            epoch: Epoch(row_epoch),
                            sender: DeviceId(sender),
                            id: ClientMessageId(1),
                            kind: kind.clone(),
                        }));
                    }
                }
                for members in sets() {
                    found.push(Input::Welcome {
                        position: LogPosition(position),
                        epoch: Epoch(row_epoch),
                        members,
                    });
                }
            }
        }
        for devices in sets() {
            found.push(Input::KeyPackages(devices.clone()));
            for own_person in [sets()[1].clone(), sets()[5].clone()] {
                for orphaned in [
                    None,
                    Some(LogPosition(next)),
                    Some(LogPosition(next.saturating_add(2))),
                ] {
                    let roster = Roster {
                        devices: devices.clone(),
                        own_person: own_person.clone(),
                        orphaned,
                    };
                    found.push(Input::Roster(roster.clone()));
                    for stale_epoch in near(epoch) {
                        found.push(Input::Stale {
                            epoch: Epoch(stale_epoch),
                            roster: roster.clone(),
                        });
                    }
                }
            }
        }
        found
    }

    // req: SEC-06
    #[test]
    fn every_state_reads_back_from_its_saved_form() {
        let mut checked = 0;
        for (version, epoch, next) in [(0, 0, 0), (7, 3, 9), (MAX, MAX, MAX)] {
            for state in states(version, epoch, next, true) {
                let saved = state.to_saved();
                assert_eq!(State::from_saved(&saved), Some(state.clone()));
                checked += 1;
            }
        }
        assert!(checked > 10_000, "only {checked} states");
    }

    // req: SEC-06
    #[test]
    fn a_changed_saved_form_gives_no_state_or_a_well_formed_one() {
        let mut refused = 0;
        for state in states(7, 3, 9, false).iter().step_by(97) {
            let saved = state.to_saved();
            // Every shorter form, and every form with one byte changed.
            for len in 0..saved.len() {
                assert_eq!(State::from_saved(&saved[..len]), None);
            }
            let mut longer = saved.clone();
            longer.push(0);
            assert_eq!(State::from_saved(&longer), None);
            for at in 0..saved.len() {
                for bit in 0..8 {
                    let mut changed = saved.clone();
                    changed[at] ^= 1 << bit;
                    match State::from_saved(&changed) {
                        None => refused += 1,
                        Some(other) => {
                            assert!(other.view.well_formed());
                            assert_eq!(other.to_saved(), changed, "one form per state");
                        }
                    }
                }
            }
        }
        assert!(refused > 0);
    }

    fn check_all(version: u64, epoch: u64, next: u64, full: bool) -> usize {
        let inputs = inputs(epoch, next, full);
        let states = states(version, epoch, next, full);
        for state in &states {
            for input in &inputs {
                let step = std::panic::catch_unwind(|| check_step(state, input, Rules(None)));
                assert!(
                    step.is_ok(),
                    "a rule does not hold for\n  {state:?}\n  {input:?}\n  step: {:?}",
                    decide(state, input.clone())
                );
            }
        }
        states.len() * inputs.len()
    }

    /// The same assertions as the Kani proofs, on stable Rust, for every
    /// well-formed state over three devices and every input near it.
    #[test]
    fn step_rules_hold_for_every_small_state_and_input() {
        let steps = check_all(3, 1, 1, true);
        println!("step rules: {steps} steps checked");
        assert!(steps > 1_000_000);
    }

    /// The same, for a client whose group has not started in the log (R1).
    #[test]
    fn step_rules_hold_before_the_start_of_a_group() {
        let steps = check_all(3, 0, 1, true);
        println!("step rules: {steps} steps checked");
        assert!(steps > 1_000_000);
    }

    /// No panic and no overflow at the ends of the counters. Kani checks
    /// every counter value. This test checks the ends, with fewer inputs.
    #[test]
    fn step_rules_hold_at_the_ends_of_the_counters() {
        let ends = [
            (0, 0, 0),
            (MAX, 1, 1),
            (3, MAX, 1),
            (3, 1, MAX),
            (MAX, MAX, MAX),
        ];
        let steps: usize = ends
            .into_iter()
            .map(|(version, epoch, next)| check_all(version, epoch, next, false))
            .sum();
        println!("step rules at the ends of the counters: {steps} steps checked");
    }

    fn set(ids: &[u128]) -> DeviceSet {
        ids.iter().map(|id| DeviceId(*id)).collect()
    }

    fn roster(ids: &[u128]) -> Input {
        Input::Roster(Roster {
            devices: set(ids),
            own_person: set(&[1]),
            orphaned: None,
        })
    }

    fn commit_row(position: u64, epoch: u64, sender: u128, adds: &[u128]) -> Input {
        Input::Row(LogRow {
            position: LogPosition(position),
            epoch: Epoch(epoch),
            sender: DeviceId(sender),
            id: ClientMessageId(100 + u128::from(epoch)),
            kind: RowKind::Commit {
                adds: set(adds),
                removes: set(&[]),
            },
        })
    }

    fn run(state: &State, inputs: Vec<Input>) -> (State, Vec<Effect>) {
        let mut state = state.clone();
        let mut last = Vec::new();
        for input in inputs {
            (state, last) = decide(&state, input);
        }
        (state, last)
    }

    /// Design finding. The first form of C9 stopped the client when a commit
    /// did not fit its roster. The exhaustive search found this run: a
    /// device is enrolled, one client reads the new roster and adds the
    /// device, and a second client reads that commit before it reads the
    /// roster. The second client is honest and so is the commit, but the
    /// client stopped. Now it applies the commit and reads the roster again
    /// before it closes any gap.
    #[test]
    fn a_commit_that_is_newer_than_the_roster_does_not_stop_the_client() {
        // Device 1 makes the conversation and adds device 2.
        let state = State::new(DeviceId(1));
        let start = vec![
            Input::NewConversation,
            roster(&[1, 2]),
            Input::WaitElapsed,
            Input::KeyPackages(set(&[2])),
            commit_row(0, 0, 1, &[2]),
        ];
        let (state, _) = run(&state, start);
        assert_eq!(state.view.members, set(&[1, 2]));

        // Device 2 adds device 3. Device 1 has not yet seen device 3 in the
        // roster.
        let (state, effects) = run(&state, vec![commit_row(1, 1, 2, &[3])]);
        assert_eq!(state.view.membership, Membership::Member);
        assert_eq!(state.view.members, set(&[1, 2, 3]));
        assert!(!state.view.roster_fresh);
        assert!(effects.contains(&Effect::FetchRoster));
        // C4 holds a message back, and no commit removes device 3.
        let (state, effects) = run(&state, vec![Input::Send(ClientMessageId(7))]);
        assert_eq!(effects, vec![]);
        // The roster arrives. Nothing is left to close and the message goes.
        let (_, effects) = run(&state, vec![roster(&[1, 2, 3])]);
        let post = Effect::EncryptAndPost {
            id: ClientMessageId(7),
            epoch: Epoch(2),
        };
        assert_eq!(effects, vec![post]);
    }

    /// `stale` alone drops no pending commit. Only the log shows which
    /// commit took the epoch. A late `stale` for an old message can arrive
    /// when the commit of this client is already in the log.
    #[test]
    fn stale_keeps_the_pending_commit_until_the_log_is_read() {
        let state = State::new(DeviceId(1));
        let (state, _) = run(
            &state,
            vec![
                Input::NewConversation,
                roster(&[1, 2]),
                Input::WaitElapsed,
                Input::KeyPackages(set(&[2])),
            ],
        );
        assert!(matches!(state.view.work, Work::Pending(_)));
        let stale = Input::Stale {
            epoch: Epoch(1),
            roster: Roster {
                devices: set(&[1, 2]),
                own_person: set(&[1]),
                orphaned: None,
            },
        };
        let (state, effects) = run(&state, vec![stale]);
        assert!(matches!(state.view.work, Work::Pending(_)));
        assert_eq!(
            effects,
            vec![Effect::FetchLog {
                from: LogPosition(0)
            }]
        );
        let (state, effects) = run(&state, vec![commit_row(0, 0, 1, &[2])]);
        assert_eq!(effects, vec![Effect::MergePendingCommit]);
        assert_eq!(state.view.epoch, Epoch(1));
    }
}
