//! Cases with a known answer, one for each decision in `decide`.
//!
//! The step rules say what must hold for every step. They do not say which
//! branch a step must take. A fault that takes the wrong branch and still
//! keeps the rules passes them. These cases give the exact state and effects
//! for each branch. `cargo-mutants` found the branches that had no case.

use super::*;

fn set(ids: &[u128]) -> DeviceSet {
    ids.iter().map(|id| DeviceId(*id)).collect()
}

fn roster_of(devices: &[u128], own_person: &[u128]) -> Roster {
    Roster {
        devices: set(devices),
        own_person: set(own_person),
        orphaned: None,
    }
}

fn commit(position: u64, epoch: u64, sender: u128, adds: &[u128], removes: &[u128]) -> Input {
    Input::Row(LogRow {
        position: LogPosition(position),
        epoch: Epoch(epoch),
        sender: DeviceId(sender),
        id: ClientMessageId(100 + u128::from(position)),
        kind: RowKind::Commit {
            adds: set(adds),
            removes: set(removes),
        },
    })
}

fn message(position: u64, epoch: u64, sender: u128, id: u128) -> Input {
    Input::Row(LogRow {
        position: LogPosition(position),
        epoch: Epoch(epoch),
        sender: DeviceId(sender),
        id: ClientMessageId(id),
        kind: RowKind::Message,
    })
}

fn run(state: &State, inputs: Vec<Input>) -> (State, Vec<Effect>) {
    let mut state = state.clone();
    let mut last = Vec::new();
    for input in inputs {
        (state, last) = decide(&state, input);
        assert!(state.view.well_formed());
    }
    (state, last)
}

/// Device 1 made the conversation and waits before it adds device 2.
fn waiting() -> State {
    let inputs = vec![
        Input::NewConversation,
        Input::Roster(roster_of(&[1, 2], &[1])),
    ];
    let (state, effects) = run(&State::new(DeviceId(1)), inputs);
    assert_eq!(effects, vec![Effect::StartWait]);
    assert_eq!(state.view.work, Work::Waiting);
    state
}

/// Device 1 holds a pending commit that adds device 2.
fn pending() -> State {
    let (state, effects) = run(&waiting(), vec![Input::WaitElapsed]);
    assert_eq!(effects, vec![Effect::ClaimKeyPackages(set(&[2]))]);
    let (state, effects) = run(&state, vec![Input::KeyPackages(set(&[2]))]);
    let made = Effect::MakeCommit {
        adds: set(&[2]),
        removes: set(&[]),
    };
    assert_eq!(effects, vec![made, Effect::PostCommit { epoch: Epoch(0) }]);
    state
}

/// Device 1 in the group of devices 1 and 2, at epoch 1, with nothing to do.
fn pair() -> State {
    let (state, effects) = run(&pending(), vec![commit(0, 0, 1, &[2], &[])]);
    assert_eq!(effects, vec![Effect::MergePendingCommit]);
    assert_eq!(state.view.members, set(&[1, 2]));
    assert_eq!(state.view.epoch, Epoch(1));
    assert_eq!(state.view.next, LogPosition(1));
    assert_eq!(state.view.work, Work::Idle);
    state
}

fn stopped_with(state: &State, input: Input, report: Report) {
    let (after, effects) = decide(state, input);
    assert_eq!(after.view.membership, Membership::Stopped);
    assert_eq!(effects, vec![Effect::StopAndReport(report)]);
    // The steps of the failed input are not kept.
    assert_eq!(after.view.members, state.view.members);
    assert_eq!(after.view.epoch, state.view.epoch);
    assert_eq!(after.view.next, state.view.next);
}

fn nothing_happens(state: &State, input: Input) {
    let (after, effects) = decide(state, input);
    assert_eq!(&after, state);
    assert_eq!(effects, vec![]);
}

#[test]
fn the_view_shows_the_roster_and_the_unsent_messages() {
    let (state, _) = run(&waiting(), vec![Input::Send(ClientMessageId(7))]);
    assert_eq!(state.view().roster(), &set(&[1, 2]));
    assert!(state.view().roster_fresh());
    // The group holds only device 1, so the message waits.
    let unsent = Unsent {
        id: ClientMessageId(7),
        posted_in: None,
    };
    assert_eq!(state.view().unsent(), &[unsent]);
}

#[test]
fn a_message_waits_until_the_group_holds_another_device() {
    let (state, effects) = decide(&pending(), Input::Send(ClientMessageId(7)));
    assert_eq!(effects, vec![]);
    // The first commit adds device 2. The message leaves in epoch 1, which
    // device 2 can read.
    let (state, effects) = decide(&state, commit(0, 0, 1, &[2], &[]));
    let post = Effect::EncryptAndPost {
        id: ClientMessageId(7),
        epoch: Epoch(1),
    };
    assert_eq!(effects, vec![Effect::MergePendingCommit, post]);
    assert!(state.view.has_others());
}

#[test]
fn a_new_conversation_starts_only_on_a_device_that_read_nothing() {
    // Device 2 removes device 1. Device 1 is outside and has read two rows.
    let (state, effects) = run(&pair(), vec![commit(1, 1, 2, &[], &[1])]);
    assert_eq!(state.view.membership, Membership::Outside);
    assert_eq!(
        effects,
        vec![
            Effect::FetchRoster,
            Effect::ApplyCommit {
                position: LogPosition(1)
            }
        ]
    );
    nothing_happens(&state, Input::NewConversation);
    // A member does not start a second group.
    nothing_happens(&pair(), Input::NewConversation);
}

#[test]
fn stale_reads_the_log_only_for_a_member_behind_the_server() {
    let stale = |epoch| Input::Stale {
        epoch: Epoch(epoch),
        roster: roster_of(&[1, 2], &[1]),
    };
    let (_, effects) = decide(&pair(), stale(2));
    assert_eq!(
        effects,
        vec![Effect::FetchLog {
            from: LogPosition(1)
        }]
    );
    // The server is at the epoch of the client. There is nothing to read.
    let (_, effects) = decide(&pair(), stale(1));
    assert_eq!(effects, vec![]);
    // A device outside the group reads no log.
    let (_, effects) = decide(&State::new(DeviceId(1)), stale(5));
    assert_eq!(effects, vec![]);
}

#[test]
fn a_message_of_another_member_is_decrypted() {
    let (state, effects) = decide(&pair(), message(1, 1, 2, 50));
    assert_eq!(
        effects,
        vec![Effect::Decrypt {
            position: LogPosition(1)
        }]
    );
    assert_eq!(state.view.next, LogPosition(2));
}

#[test]
fn the_own_message_in_the_log_is_no_longer_unsent() {
    let (state, effects) = run(&pair(), vec![Input::Send(ClientMessageId(7))]);
    let post = Effect::EncryptAndPost {
        id: ClientMessageId(7),
        epoch: Epoch(1),
    };
    assert_eq!(effects, vec![post]);
    assert_eq!(state.view.unsent.len(), 1);
    let (state, effects) = decide(&state, message(1, 1, 1, 7));
    assert_eq!(effects, vec![]);
    assert!(state.view.unsent.is_empty());
}

#[test]
fn a_message_of_a_device_outside_the_group_stops_the_client() {
    stopped_with(&pair(), message(1, 1, 9, 50), Report::BadRow);
}

#[test]
fn the_own_commit_in_the_log_must_be_the_pending_commit() {
    // The adds are different.
    stopped_with(&pending(), commit(0, 0, 1, &[3], &[]), Report::BadCommit);
    // The removes are different.
    stopped_with(&pending(), commit(0, 0, 1, &[2], &[1]), Report::BadCommit);
    // The client holds no pending commit.
    let own = commit(1, 1, 1, &[3], &[]);
    stopped_with(&pair(), own, Report::OwnCommitUnknown);
}

#[test]
fn a_commit_that_does_not_fit_the_group_stops_the_client() {
    let bad = Report::BadCommit;
    // The sender is not in the group.
    stopped_with(&pair(), commit(1, 1, 9, &[3], &[]), bad);
    // It adds a device that is in the group.
    stopped_with(&pair(), commit(1, 1, 2, &[1], &[]), bad);
    // It removes a device that is not in the group.
    stopped_with(&pair(), commit(1, 1, 2, &[], &[9]), bad);
    // It removes its sender.
    stopped_with(&pair(), commit(1, 1, 2, &[], &[2]), bad);
}

#[test]
fn a_commit_that_fits_the_group_and_the_roster_is_applied() {
    let roster = Input::Roster(roster_of(&[1, 2, 3], &[1]));
    let (state, _) = run(&pair(), vec![roster]);
    let (state, effects) = decide(&state, commit(1, 1, 2, &[3], &[]));
    assert_eq!(
        effects,
        vec![Effect::ApplyCommit {
            position: LogPosition(1)
        }]
    );
    assert_eq!(state.view.members, set(&[1, 2, 3]));
    assert_eq!(state.view.epoch, Epoch(2));
    assert!(state.view.roster_fresh);
}

#[test]
fn a_welcome_takes_a_device_into_the_group() {
    let welcome = |position, members: &[u128]| Input::Welcome {
        position: LogPosition(position),
        epoch: Epoch(1),
        members: set(members),
    };
    let roster = Input::Roster(roster_of(&[1, 2], &[2]));
    let (outside, _) = run(&State::new(DeviceId(2)), vec![roster]);

    let (state, effects) = decide(&outside, welcome(0, &[1, 2]));
    assert_eq!(
        effects,
        vec![Effect::JoinFromWelcome {
            position: LogPosition(0)
        }]
    );
    assert_eq!(state.view.membership, Membership::Member);
    assert_eq!(state.view.members, set(&[1, 2]));
    assert_eq!(state.view.epoch, Epoch(1));
    assert_eq!(state.view.next, LogPosition(1));
    assert!(state.view.roster_fresh);

    // The group holds a device that the roster of this client does not.
    // The client reads the roster again before it removes the device.
    let (state, effects) = decide(&outside, welcome(0, &[1, 2, 3]));
    assert_eq!(
        effects,
        vec![
            Effect::FetchRoster,
            Effect::JoinFromWelcome {
                position: LogPosition(0)
            }
        ]
    );
    assert!(!state.view.roster_fresh);
    assert_eq!(state.view.work, Work::Idle);

    // A Welcome that does not name this device is not used.
    nothing_happens(&outside, welcome(0, &[1, 3]));
    // A member does not join again.
    nothing_happens(&pair(), welcome(5, &[1, 2]));
}

#[test]
fn an_old_welcome_does_not_take_the_client_back_in_the_log() {
    // Device 1 was removed by the row at position 1. Its next row is 2.
    let (removed, _) = run(&pair(), vec![commit(1, 1, 2, &[], &[1])]);
    assert_eq!(removed.view.next, LogPosition(2));
    let welcome = |position| Input::Welcome {
        position: LogPosition(position),
        epoch: Epoch(3),
        members: set(&[1, 2]),
    };
    nothing_happens(&removed, welcome(1));
    let (state, _) = decide(&removed, welcome(2));
    assert_eq!(state.view.membership, Membership::Member);
    assert_eq!(state.view.next, LogPosition(3));
}

#[test]
fn no_commit_is_made_when_the_server_gives_no_key_package() {
    let (state, _) = run(&waiting(), vec![Input::WaitElapsed]);
    let (state, effects) = decide(&state, Input::KeyPackages(set(&[])));
    assert_eq!(effects, vec![Effect::FetchRoster]);
    assert_eq!(state.view.work, Work::Idle);
    assert!(!state.view.roster_fresh);
}

#[test]
fn a_retry_asks_again_for_what_is_not_done() {
    let (_, effects) = decide(&pair(), Input::Retry);
    assert_eq!(
        effects,
        vec![Effect::FetchLog {
            from: LogPosition(1)
        }]
    );
    // A new device has no roster yet.
    let (_, effects) = decide(&State::new(DeviceId(1)), Input::Retry);
    assert_eq!(effects, vec![Effect::FetchWelcome, Effect::FetchRoster]);
    let (_, effects) = decide(&pending(), Input::Retry);
    assert_eq!(
        effects,
        vec![
            Effect::FetchLog {
                from: LogPosition(0)
            },
            Effect::PostCommit { epoch: Epoch(0) }
        ]
    );
}

#[test]
fn the_wait_continues_while_the_gap_is_open_and_ends_when_it_closes() {
    // A send during the wait starts no second wait. The group holds only
    // device 1, so the message waits too.
    let (state, effects) = decide(&waiting(), Input::Send(ClientMessageId(7)));
    assert_eq!(effects, vec![]);
    assert_eq!(state.view.work, Work::Waiting);
    // Device 2 leaves the roster. The gap is closed with no commit.
    let roster = Input::Roster(roster_of(&[1], &[1]));
    let (state, effects) = decide(&state, roster);
    assert_eq!(effects, vec![]);
    assert_eq!(state.view.work, Work::Idle);
}

#[test]
fn the_set_functions_give_the_known_answers() {
    assert!(set(&[1, 2]).is_disjoint(&set(&[3])));
    assert!(!set(&[1, 2]).is_disjoint(&set(&[2, 3])));
    assert!(set(&[1]).is_subset(&set(&[1, 2])));
    assert!(!set(&[1, 3]).is_subset(&set(&[1, 2])));
    assert_eq!(set(&[3, 1, 2, 1]), set(&[1, 2, 3]));
    assert_eq!(set(&[1, 2, 3]).minus(&set(&[2])), set(&[1, 3]));
    assert_eq!(set(&[1, 2, 3]).common(&set(&[2, 4])), set(&[2]));
}

#[test]
fn well_formed_refuses_each_bad_shape() {
    let good = pending();
    assert!(good.view.well_formed());
    let with = |change: fn(&mut View)| {
        let mut view = good.view.clone();
        change(&mut view);
        view
    };
    let pending_commit = |adds: &[u128], removes: &[u128]| {
        Work::Pending(PendingCommit {
            adds: set(adds),
            removes: set(removes),
        })
    };
    // The pending commit adds a device that is in the group.
    let mut view = good.view.clone();
    view.work = pending_commit(&[1], &[]);
    assert!(!view.well_formed());
    // The pending commit removes a device that is not in the group.
    view.work = pending_commit(&[2], &[9]);
    assert!(!view.well_formed());
    // The pending commit removes this device.
    view.work = pending_commit(&[2], &[1]);
    assert!(!view.well_formed());
    // A device outside the group has work.
    assert!(!with(|v| v.membership = Membership::Outside).well_formed());
    // A member is not in its own group.
    assert!(!with(|v| v.members = DeviceSet::new()).well_formed());
    // Two unsent messages have the same id.
    let twice = with(|v| {
        let unsent = Unsent {
            id: ClientMessageId(7),
            posted_in: None,
        };
        v.unsent = vec![unsent.clone(), unsent];
    });
    assert!(!twice.well_formed());
}

#[test]
fn a_refused_row_stops_the_client() {
    stopped_with(
        &pair(),
        Input::Refused(Report::BadCommit),
        Report::BadCommit,
    );
    stopped_with(
        &pending(),
        Input::Refused(Report::LocalError),
        Report::LocalError,
    );
}

#[test]
fn only_the_next_row_of_a_member_is_read() {
    let member = pair();
    assert!(member.view().reads_row(LogPosition(1)));
    assert!(!member.view().reads_row(LogPosition(0)));
    assert!(!member.view().reads_row(LogPosition(2)));
    let outside = State::new(DeviceId(1));
    assert!(!outside.view().reads_row(LogPosition(0)));
    let (stopped, _) = decide(&member, Input::Refused(Report::BadRow));
    assert!(!stopped.view().reads_row(LogPosition(1)));
}

#[test]
fn a_refused_post_stops_retrying_only_that_id() {
    let first = ClientMessageId(7);
    let second = ClientMessageId(8);
    let (state, _) = run(&pair(), vec![Input::Send(first), Input::Send(second)]);
    let (state, effects) = decide(&state, Input::Rejected(first));
    assert!(effects.is_empty());
    nothing_happens(&state, Input::Rejected(first));
    let (_, effects) = decide(&state, Input::Retry);
    assert_eq!(
        effects,
        vec![
            Effect::FetchLog {
                from: state.view.next
            },
            Effect::EncryptAndPost {
                id: second,
                epoch: Epoch(1)
            },
        ]
    );
}

#[test]
fn a_repeated_send_of_a_message_in_the_log_ends_when_the_row_comes_back() {
    let (state, _) = run(&pair(), vec![Input::Send(ClientMessageId(7))]);
    let (state, effects) = decide(&state, message(1, 1, 1, 7));
    assert_eq!(effects, vec![]);
    assert!(state.view.unsent.is_empty());
    // The host asks again to send message 7. The server answers with the
    // stored row, which this device read before.
    let (state, effects) = decide(&state, Input::Send(ClientMessageId(7)));
    let post = Effect::EncryptAndPost {
        id: ClientMessageId(7),
        epoch: Epoch(1),
    };
    assert_eq!(effects, vec![post]);
    let (state, effects) = decide(&state, message(1, 1, 1, 7));
    assert_eq!(effects, vec![]);
    assert!(state.view.unsent.is_empty());
    assert_eq!(state.view.next, LogPosition(2));
    // An old row of another device, or an old commit row, changes nothing.
    let (again, _) = decide(&state, Input::Send(ClientMessageId(8)));
    nothing_happens(&again, message(1, 1, 2, 8));
    nothing_happens(&again, commit(0, 0, 1, &[2], &[]));
}

#[test]
fn key_packages_after_an_old_roster_make_no_commit() {
    // Device 1 claims a KeyPackage for device 3.
    let inputs = vec![
        Input::Roster(roster_of(&[1, 2, 3], &[1])),
        Input::WaitElapsed,
    ];
    let (state, effects) = run(&pair(), inputs);
    assert_eq!(effects, vec![Effect::ClaimKeyPackages(set(&[3]))]);
    // Device 2 adds devices 3 and 4 first. Device 4 is not in the roster of
    // device 1, so the roster of device 1 is old.
    let (state, effects) = run(&state, vec![commit(1, 1, 2, &[3, 4], &[])]);
    assert_eq!(
        effects,
        vec![
            Effect::FetchRoster,
            Effect::ApplyCommit {
                position: LogPosition(1)
            }
        ]
    );
    // The KeyPackage comes after that. With the old roster, device 4 looks
    // like a device to remove. The client makes no commit.
    let (state, effects) = decide(&state, Input::KeyPackages(set(&[3])));
    assert_eq!(effects, vec![]);
    assert_eq!(state.view.work, Work::Idle);
    // The new roster shows no gap.
    let (state, effects) = decide(&state, Input::Roster(roster_of(&[1, 2, 3, 4], &[1])));
    assert_eq!(effects, vec![]);
    assert_eq!(state.view.work, Work::Idle);
}

#[test]
fn a_system_row_moves_the_client_and_the_close_row_stops_it() {
    // An unsent message that is posted, and one that waits for the row.
    let (member, _) = run(&pair(), vec![Input::Send(ClientMessageId(7))]);
    let (after, effects) = decide(&member, Input::Row(LogRow::system(LogPosition(1))));
    assert_eq!(effects, vec![]);
    assert_eq!(after.view.next, LogPosition(2));
    // CNV-11: the close row stops the client with the report alone, also
    // with a message unsent and a commit pending. It ends the retries.
    stopped_with(
        &after,
        Input::Row(LogRow::close(LogPosition(2))),
        Report::Closed,
    );
    stopped_with(
        &pending(),
        Input::Row(LogRow::close(LogPosition(0))),
        Report::Closed,
    );
    let (closed, _) = decide(&after, Input::Row(LogRow::close(LogPosition(2))));
    nothing_happens(&closed, Input::Retry);
    nothing_happens(&closed, Input::Send(ClientMessageId(8)));
    // A close row that is not the next one only asks for the missing rows.
    let (same, effects) = decide(&after, Input::Row(LogRow::close(LogPosition(3))));
    assert_eq!(same, after);
    assert_eq!(
        effects,
        vec![Effect::FetchLog {
            from: LogPosition(2)
        }]
    );
}

#[test]
fn a_tombstone_moves_the_client_and_ends_the_unsent_message_it_names() {
    // MSG-09: two messages wait to be sent. The server erased message 7
    // before this device read its row.
    let (member, _) = run(
        &pair(),
        vec![
            Input::Send(ClientMessageId(7)),
            Input::Send(ClientMessageId(8)),
        ],
    );
    let tombstone = LogRow::tombstone(LogPosition(1), ClientMessageId(7));
    let (after, effects) = decide(&member, Input::Row(tombstone.clone()));
    assert_eq!(effects, vec![]);
    assert_eq!(after.view.next, LogPosition(2));
    assert_eq!(after.view.epoch, member.view.epoch);
    let ids: Vec<_> = after.view.unsent.iter().map(|u| u.id).collect();
    assert_eq!(ids, vec![ClientMessageId(8)]);
    // Read again, or out of order, it changes nothing more. A tombstone of
    // a message read before still ends the unsent message it names.
    let (same, effects) = decide(&after, Input::Row(tombstone));
    assert_eq!((same.view, effects), (after.view.clone(), vec![]));
    let late = LogRow::tombstone(LogPosition(0), ClientMessageId(8));
    let (done, _) = decide(&after, Input::Row(late));
    assert!(done.view.unsent.is_empty());
    assert_eq!(done.view.next, LogPosition(2));
}
