//! The rules of the model server, one test for each rule.

mod support;

use famichat_mls_core::decide::{ClientMessageId, DeviceId, DeviceSet, Epoch, RowKind};
use support::model_server::{Answer, KeyPackageId, ModelServer, Post, UserId};

const A: DeviceId = DeviceId(1);
const B: DeviceId = DeviceId(2);
const C: DeviceId = DeviceId(3);

fn set(devices: &[DeviceId]) -> DeviceSet {
    devices.iter().copied().collect()
}

fn commit(sender: DeviceId, id: u128, epoch: u64, adds: &[DeviceId], removes: &[DeviceId]) -> Post {
    Post {
        sender,
        id: ClientMessageId(id),
        epoch: Epoch::new(epoch),
        kind: RowKind::Commit {
            adds: set(adds),
            removes: set(removes),
        },
        key_packages: Vec::new(),
    }
}

fn message(sender: DeviceId, id: u128, epoch: u64) -> Post {
    Post {
        sender,
        id: ClientMessageId(id),
        epoch: Epoch::new(epoch),
        kind: RowKind::Message,
        key_packages: Vec::new(),
    }
}

fn is_new(answer: &Answer) -> bool {
    matches!(answer, Answer::Stored { new: true, .. })
}

fn stale(epoch: u64, roster: &[DeviceId]) -> Answer {
    Answer::Stale {
        epoch: Epoch::new(epoch),
        roster: set(roster),
        orphaned: None,
    }
}

/// A, B and C are enrolled. A made the group and added B and C.
fn conversation() -> ModelServer {
    let mut server = ModelServer::new();
    server.enrol(A, UserId(1), 2);
    server.enrol(B, UserId(2), 2);
    server.enrol(C, UserId(1), 2);
    assert!(is_new(&server.post(commit(A, 1, 0, &[B, C], &[]))));
    server
}

#[test]
fn d1_a_conversation_accepts_one_commit_for_each_epoch() {
    let mut server = conversation();
    assert_eq!(server.security_epoch(), Epoch::new(1));

    assert!(is_new(&server.post(commit(A, 10, 1, &[], &[]))));
    assert_eq!(server.security_epoch(), Epoch::new(2));
    // A second commit for epoch 1 loses.
    assert_eq!(
        server.post(commit(B, 11, 1, &[], &[])),
        stale(2, &[A, B, C])
    );
    assert_eq!(server.security_epoch(), Epoch::new(2));
    assert_eq!(server.commits_in(usize::MAX), 2);
}

#[test]
fn d2_a_message_for_an_old_epoch_gets_stale_with_the_epoch_and_the_roster() {
    let mut server = conversation();
    assert!(is_new(&server.post(message(B, 20, 1))));
    assert_eq!(server.post(message(B, 21, 0)), stale(1, &[A, B, C]));
    assert_eq!(server.post(message(B, 22, 2)), stale(1, &[A, B, C]));
    assert_eq!(server.log().len(), 2);
    // A message does not move the epoch.
    assert_eq!(server.security_epoch(), Epoch::new(1));
}

#[test]
fn d3_a_key_package_is_given_one_time_and_the_last_resort_again() {
    let mut server = conversation();
    let claim = |server: &mut ModelServer| server.claim(A, &set(&[C]));
    assert_eq!(claim(&mut server), [KeyPackageId::OneTime(C, 0)]);
    assert_eq!(claim(&mut server), [KeyPackageId::OneTime(C, 1)]);
    assert_eq!(claim(&mut server), [KeyPackageId::LastResort(C)]);
    assert_eq!(claim(&mut server), [KeyPackageId::LastResort(C)]);
    // No KeyPackage for a device that left the roster, and none for a
    // device that is not active.
    server.remove_device(C);
    assert_eq!(claim(&mut server), []);
    assert_eq!(server.claim(C, &set(&[B])), []);
}

#[test]
fn d5_messages_get_stale_until_a_commit_row_removes_the_device() {
    let mut server = conversation();
    server.remove_device(C);
    assert_eq!(server.roster(), set(&[A, B]));
    assert!(server.removal_open());
    // The epoch is current, but the removal is open.
    assert_eq!(server.post(message(B, 30, 1)), stale(1, &[A, B]));
    // The removed device can post nothing.
    assert_eq!(server.post(message(C, 31, 1)), Answer::NotAllowed);
    // A commit that removes a different device does not close the gap.
    assert!(is_new(&server.post(commit(A, 32, 1, &[], &[]))));
    assert_eq!(server.post(message(B, 30, 2)), stale(2, &[A, B]));

    assert!(is_new(&server.post(commit(A, 33, 2, &[], &[C]))));
    assert!(!server.removal_open());
    assert!(is_new(&server.post(message(B, 30, 3))));
}

#[test]
fn d5_a_device_that_was_never_in_the_group_opens_no_removal() {
    let mut server = ModelServer::new();
    server.enrol(A, UserId(1), 2);
    server.enrol(B, UserId(2), 2);
    assert!(is_new(&server.post(commit(A, 1, 0, &[B], &[]))));
    server.enrol(C, UserId(1), 2);
    server.remove_device(C);
    assert!(!server.removal_open());
    assert!(is_new(&server.post(message(B, 40, 1))));
}

#[test]
fn d8_a_repeated_client_message_id_returns_the_stored_row() {
    let mut server = conversation();
    let first = server.post(message(B, 50, 1));
    let Answer::Stored { row, new: true } = first else {
        panic!("the first post makes a row");
    };
    let again = server.post(message(B, 50, 1));
    assert_eq!(
        again,
        Answer::Stored {
            row: row.clone(),
            new: false
        }
    );
    // Also after the epoch moved, and also for a commit.
    assert!(is_new(&server.post(commit(A, 51, 1, &[], &[]))));
    assert_eq!(
        server.post(message(B, 50, 1)),
        Answer::Stored { row, new: false }
    );
    assert!(!is_new(&server.post(commit(A, 51, 1, &[], &[]))));
    assert_eq!(server.log().len(), 3);
}

#[test]
fn a_welcome_is_only_for_an_active_device_that_the_commit_adds() {
    let mut server = conversation();
    let welcomes = server.welcomes(C);
    assert_eq!(welcomes.len(), 1);
    assert_eq!(welcomes[0].epoch, Epoch::new(1));
    assert_eq!(welcomes[0].members, set(&[A, B, C]));
    assert_eq!(server.welcomes(A), []);
    server.remove_device(C);
    assert_eq!(server.welcomes(C), []);
}
