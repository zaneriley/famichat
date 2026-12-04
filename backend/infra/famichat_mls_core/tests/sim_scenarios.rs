//! The strong-form checks of the verification strategy, on the scripted
//! scenario (`support/sim/scenario.rs`) and on two small fault runs.
//!
//! Each check expects an exact error variant of OpenMLS 0.10. "It failed" is
//! not enough: a device with no state also fails.

#[path = "support/sim/mod.rs"]
mod sim;

use std::collections::BTreeMap;

use openmls::{
    framing::errors::MessageDecryptionError,
    group::{MlsGroupStateError, ProcessMessageError, WelcomeError},
    prelude::{tls_codec::Deserialize as _, MlsMessageBodyIn, MlsMessageIn, ValidationError},
};
use sim::{
    device::{DeviceError, Processed},
    scenario,
    world::RowKind,
    Recorder, TestDevice, World,
};

/// A short name for the error of a failed read.
#[derive(Debug, PartialEq, Eq)]
enum ReadError {
    /// The row is from a different epoch than the group of the device.
    WrongEpoch,
    /// The AEAD refused the bytes: the device has the wrong key.
    WrongKey,
    /// The membership tag of a public commit is wrong: the device does not
    /// have the membership key of the group.
    WrongMembershipKey,
    /// The row is from a past epoch whose secrets the device does not have.
    NoSecretsForPastEpoch,
    /// The ratchet key for this message was used and deleted before.
    KeyAlreadyUsed,
    /// The device applied a commit that removes it.
    Removed,
}

fn read_error(result: Result<Processed, DeviceError>) -> ReadError {
    let error = match result {
        Ok(processed) => panic!("the read must fail, but it gave {processed:?}"),
        Err(DeviceError::Process(error)) => *error,
        Err(other) => panic!("not a read error: {other:?}"),
    };
    match error {
        ProcessMessageError::ValidationError(ValidationError::WrongEpoch) => ReadError::WrongEpoch,
        ProcessMessageError::ValidationError(ValidationError::UnableToDecrypt(
            MessageDecryptionError::AeadError,
        )) => ReadError::WrongKey,
        // OpenMLS 0.10 does not export `SecretTreeError`, so these two
        // variants are matched by their name.
        ProcessMessageError::ValidationError(ValidationError::UnableToDecrypt(
            MessageDecryptionError::SecretTreeError(inner),
        )) => match format!("{inner:?}").as_str() {
            "TooDistantInThePast" => ReadError::NoSecretsForPastEpoch,
            "SecretReuseError" => ReadError::KeyAlreadyUsed,
            other => panic!("a secret tree error that the checks do not expect: {other}"),
        },
        ProcessMessageError::ValidationError(ValidationError::InvalidMembershipTag) => {
            ReadError::WrongMembershipKey
        }
        ProcessMessageError::GroupStateError(MlsGroupStateError::UseAfterEviction) => {
            ReadError::Removed
        }
        other => panic!("an error that the checks do not expect: {other:?}"),
    }
}

// ---------------------------------------------------------------------------
// S1: all member clients agree
// ---------------------------------------------------------------------------

#[test]
fn s1_devices_at_the_same_epoch_report_the_same_authenticator_and_members() {
    let outcome = scenario::run(7);
    let world = &outcome.world;

    // Each device that got to epoch N reports the same epoch authenticator
    // and the same member list.
    let mut by_epoch: BTreeMap<u64, Vec<&sim::world::EpochReport>> = BTreeMap::new();
    for report in &world.reports {
        by_epoch.entry(report.epoch).or_default().push(report);
    }
    assert_eq!(
        by_epoch.keys().copied().collect::<Vec<_>>(),
        [0, 1, 2, 3, 4, 5, 6]
    );
    for (epoch, reports) in &by_epoch {
        let first = reports[0];
        for report in reports {
            assert_eq!(
                report.authenticator, first.authenticator,
                "epoch {epoch}: {} and {} differ",
                report.device, first.device
            );
            assert_eq!(report.members, first.members, "epoch {epoch}");
        }
    }
    // The check has something to compare: these epochs have this many reports.
    let count = |epoch: u64| by_epoch[&epoch].len();
    assert_eq!(
        [
            count(0),
            count(1),
            count(2),
            count(3),
            count(4),
            count(5),
            count(6)
        ],
        [1, 3, 3, 3, 4, 3, 3]
    );
    // Two epochs never share an authenticator.
    let mut authenticators: Vec<_> = by_epoch.values().map(|r| &r[0].authenticator).collect();
    authenticators.sort();
    authenticators.dedup();
    assert_eq!(authenticators.len(), 7);

    // When the run settles, each member is at the last epoch, and the members
    // of each group are the roster.
    let roster = ["alice", "bob", "dave"];
    for name in roster {
        let device = world.device(name);
        assert_eq!(device.epoch().expect("epoch"), 6);
        let members: Vec<String> = device
            .members()
            .expect("members")
            .into_iter()
            .map(|m| m.identity)
            .collect();
        assert_eq!(members, roster, "the group of {name}");
    }
}

// ---------------------------------------------------------------------------
// C3: the pending commit rule
// ---------------------------------------------------------------------------

#[test]
fn c3_the_device_that_lost_the_epoch_drops_its_commit_and_tries_again() {
    let mut outcome = scenario::run(7);
    // bob got alice's commit while his own was pending. The test device
    // refuses it until the pending commit is dropped.
    assert!(matches!(
        outcome.loser_before_clear,
        Err(DeviceError::PendingCommit)
    ));
    // The commit that lost epoch 1 is refused by each member later on.
    for name in ["alice", "bob", "dave"] {
        let result = outcome
            .world
            .device_mut(name)
            .process(&outcome.lost_commit.commit);
        assert_eq!(read_error(result), ReadError::WrongEpoch, "{name}");
    }
}

// ---------------------------------------------------------------------------
// S2: only members can read
// ---------------------------------------------------------------------------

#[test]
fn s2_a_device_that_was_never_a_member_reads_nothing() {
    let mut outcome = scenario::run(7);
    let log = outcome.world.log.clone();
    let welcomes = outcome.world.welcomes.clone();
    assert_eq!(welcomes.len(), 2);
    let eve = outcome.world.device_mut("eve");

    // eve holds each Welcome and has her own KeyPackages. No Welcome is for her.
    for welcome in &welcomes {
        match eve.join(welcome) {
            Err(DeviceError::Welcome(error)) => {
                assert!(matches!(*error, WelcomeError::NoMatchingKeyPackage));
            }
            other => panic!("eve must not join: {:?}", other.err()),
        }
    }

    // eve makes her own group with the id of the conversation and moves it to
    // the epoch of each row. So the read does not fail only because she has no
    // group or the wrong epoch number. It fails because she has the wrong keys.
    // A commit is a public MLS message: eve can see what it adds and removes,
    // as the server can. She cannot apply it, because its membership tag is
    // made with a key of the group.
    eve.create_conversation(scenario::CONVERSATION_ID);
    assert_eq!(log.len(), 18);
    for (position, row) in log.iter().enumerate() {
        while eve.epoch().expect("epoch") < row.epoch {
            eve.commit_update().expect("update");
            eve.merge_pending().expect("merge");
        }
        assert_eq!(eve.epoch().expect("epoch"), row.epoch);
        let expected = match row.kind {
            RowKind::Commit => ReadError::WrongMembershipKey,
            RowKind::Message => ReadError::WrongKey,
        };
        assert_eq!(
            read_error(eve.process(&row.bytes)),
            expected,
            "row {position}"
        );
    }
}

#[test]
fn s2_a_late_joiner_reads_nothing_from_before_its_join() {
    let outcome = scenario::run(7);
    let log = &outcome.world.log;
    // dave as he was right after he joined at epoch 4.
    let mut dave = TestDevice::restore(
        &outcome.dave_after_join,
        1,
        outcome.world.recorder.clone(),
        outcome.world.clock.clone(),
    )
    .expect("restore");
    assert_eq!(dave.epoch().expect("epoch"), 4);

    let earlier = &log[..=outcome.dave_join_row];
    assert_eq!(earlier.len(), 10);
    for (position, row) in earlier.iter().enumerate() {
        assert!(row.epoch < 4);
        let expected = match row.kind {
            RowKind::Message => ReadError::NoSecretsForPastEpoch,
            RowKind::Commit => ReadError::WrongEpoch,
        };
        assert_eq!(
            read_error(dave.process(&row.bytes)),
            expected,
            "row {position}"
        );
    }
    // Control: the same restored device does read the rows after its join.
    let later = &log[outcome.dave_join_row + 1..];
    let mut read = 0;
    for row in later.iter().filter(|row| row.sender != "dave") {
        dave.process(&row.bytes)
            .expect("dave reads a row after his join");
        read += 1;
    }
    assert_eq!(read, 6);
}

#[test]
fn the_log_holds_public_commits_and_private_messages() {
    // The design sends a commit as a public MLS message, so that the server
    // can check it later. An application message is always a private one.
    let outcome = scenario::run(7);
    for (position, row) in outcome.world.log.iter().enumerate() {
        let message = MlsMessageIn::tls_deserialize_exact(&row.bytes).expect("an MLS message");
        match (row.kind, message.extract()) {
            (RowKind::Commit, MlsMessageBodyIn::PublicMessage(_)) => {}
            (RowKind::Message, MlsMessageBodyIn::PrivateMessage(_)) => {}
            (kind, _) => panic!("row {position} of kind {kind:?} has the wrong wire format"),
        }
    }
}

#[test]
fn s2_the_server_view_holds_no_plain_text() {
    // The server sees the rows of the log and the Welcomes, nothing else.
    // This is only the raw search. The search of all encodings in the real
    // database is a phase 2 check (D9).
    let outcome = scenario::run(7);
    let contains =
        |haystack: &[u8], needle: &[u8]| haystack.windows(needle.len()).any(|w| w == needle);
    let mut plaintexts = 0;
    for row in &outcome.world.log {
        let Some(plaintext) = &row.plaintext else {
            continue;
        };
        plaintexts += 1;
        for other in &outcome.world.log {
            assert!(!contains(&other.bytes, plaintext));
        }
    }
    assert_eq!(plaintexts, 12);
    // Control: the search finds a text that is there.
    assert!(contains(b"xx alice at epoch 1 xx", b"alice at epoch 1"));
}

// ---------------------------------------------------------------------------
// S3: a removed device reads nothing new
// ---------------------------------------------------------------------------

#[test]
fn s3_a_removed_device_restored_from_an_old_copy_reads_nothing_new() {
    let mut outcome = scenario::run(7);
    let log = outcome.world.log.clone();
    let recorder = outcome.world.recorder.clone();
    let after_removal = &log[outcome.removal_row + 1..];
    // One commit and four messages come after the commit that removes carol.
    assert_eq!(after_removal.len(), 5);
    assert_eq!(
        after_removal
            .iter()
            .filter(|r| r.kind == RowKind::Commit)
            .count(),
        1
    );

    // Copy A reads the log in order. It reads the commit that removes it.
    // That commit gives it no new secret. After it, each read fails.
    let mut carol = TestDevice::restore(
        &outcome.carol_before_removal,
        1,
        recorder.clone(),
        outcome.world.clock.clone(),
    )
    .expect("restore");
    assert_eq!(carol.epoch().expect("epoch"), 4);
    assert!(carol.is_active());
    assert_eq!(
        carol
            .process(&log[outcome.removal_row].bytes)
            .expect("the removal"),
        Processed::Commit { self_removed: true }
    );
    assert!(!carol.is_active());
    for (i, row) in after_removal.iter().enumerate() {
        assert_eq!(
            read_error(carol.process(&row.bytes)),
            ReadError::Removed,
            "A, row {i}"
        );
    }
    assert!(matches!(
        carol.encrypt(b"from a removed device"),
        Err(DeviceError::CreateMessage(_))
    ));

    // Copy B is hostile: it skips the commit that removes it, so its group
    // stays at epoch 4 with all its old secrets. Each later commit and message
    // still fails.
    let mut carol = TestDevice::restore(
        &outcome.carol_before_removal,
        2,
        recorder.clone(),
        outcome.world.clock.clone(),
    )
    .expect("restore");
    for (i, row) in after_removal.iter().enumerate() {
        assert_eq!(
            read_error(carol.process(&row.bytes)),
            ReadError::WrongEpoch,
            "B, row {i}"
        );
    }
    // Copy B can still encrypt in its old epoch. No member accepts the result.
    let stale = carol.encrypt(b"from a removed device").expect("old epoch");
    for name in ["alice", "bob", "dave"] {
        let result = outcome.world.device_mut(name).process(&stale);
        assert_eq!(
            read_error(result),
            ReadError::NoSecretsForPastEpoch,
            "{name}"
        );
    }

    // Control: the old copy is a working member of epoch 4. It reads a new
    // message of that epoch. So the failures above are not the failures of a
    // broken copy. The message comes from a copy of dave at epoch 4. Its first
    // message uses the key of a message that carol read before, so the control
    // uses the second.
    let scratch = Recorder::new();
    let mut carol = TestDevice::restore(
        &outcome.carol_before_removal,
        3,
        scratch.clone(),
        outcome.world.clock.clone(),
    )
    .expect("restore");
    let mut dave = TestDevice::restore(
        &outcome.dave_after_join,
        3,
        scratch,
        outcome.world.clock.clone(),
    )
    .expect("restore");
    dave.encrypt(b"not sent").expect("encrypt");
    let extra = dave.encrypt(b"one more at epoch 4").expect("encrypt");
    assert_eq!(
        carol.process(&extra).expect("carol reads at epoch 4"),
        Processed::Message(b"one more at epoch 4".to_vec())
    );
}

// ---------------------------------------------------------------------------
// C5: no key is used two times
// ---------------------------------------------------------------------------

/// alice and bob in one conversation at epoch 1, with one message read.
fn two_devices(seed: u64) -> World {
    let mut w = World::new(seed);
    w.add_device("alice");
    w.add_device("bob");
    let bob_kp = w.upload_key_package("bob", false);
    w.create_conversation("alice", scenario::CONVERSATION_ID);
    let add = w.commit_add("alice", &[&bob_kp]);
    w.accept("alice", &add);
    w.join("bob", &add.welcome.expect("Welcome"));
    let row = w.send("alice", b"one");
    w.deliver(row, &["bob"]);
    w
}

#[test]
fn c5_the_scenario_uses_each_key_one_time() {
    let outcome = scenario::run(7);
    let recorder = &outcome.world.recorder;
    // 12 messages, each with one content key and one sender data key, and
    // 2 Welcomes. A commit is a public MLS message and uses no AEAD key.
    assert_eq!(recorder.aead_uses().len(), 2 * 12 + 2);
    assert!(recorder.key_reuses().is_empty());
    assert!(recorder.key_nonce_reuses().is_empty());
}

#[test]
fn c5_no_key_is_used_again_after_a_stop_and_a_restart() {
    let mut w = two_devices(11);
    for round in 0..3 {
        // Stop and restart both devices, then send in both directions.
        w.restart("alice");
        w.restart("bob");
        assert_eq!(w.device("alice").incarnation(), round + 1);
        let row = w.send("alice", b"from alice after a restart");
        w.deliver(row, &["bob"]);
        let row = w.send("bob", b"from bob after a restart");
        w.deliver(row, &["alice"]);
    }
    // A restart with a commit pending: the pending commit is in the store.
    let update = w.commit_update("alice");
    w.restart("alice");
    assert!(w.device("alice").has_pending_commit());
    let row = w.accept("alice", &update);
    w.deliver(row, &["bob"]);
    let row = w.send("alice", b"after the commit");
    w.deliver(row, &["bob"]);

    // 8 messages with two keys each, and 1 Welcome. The 2 commits are public
    // MLS messages and use no AEAD key.
    assert_eq!(w.recorder.aead_uses().len(), 2 * 8 + 1);
    assert!(w.recorder.key_reuses().is_empty());
    assert!(w.recorder.key_nonce_reuses().is_empty());
}

#[test]
fn c5_the_recorder_finds_the_key_that_an_old_copy_uses_again() {
    // The fault: the saved state of alice goes back to an old copy (C1 is
    // broken), and alice sends again.
    let mut w = two_devices(11);
    let old_copy = w.snapshot("alice");
    let row = w.send("alice", b"two");
    w.deliver(row, &["bob"]);
    assert!(w.recorder.key_reuses().is_empty());

    let mut alice =
        TestDevice::restore(&old_copy, 1, w.recorder.clone(), w.clock.clone()).expect("restore");
    let again = alice.encrypt(b"two, from the old copy").expect("encrypt");

    // With real OpenMLS state, the old copy uses the message key of "two" a
    // second time. The recorder finds it.
    let reuses = w.recorder.key_reuses();
    assert_eq!(reuses.len(), 1, "one key was used two times");
    let incarnations: Vec<(&str, u32)> = reuses[0]
        .iter()
        .map(|u| (u.device.as_str(), u.incarnation))
        .collect();
    assert_eq!(incarnations, [("alice", 0), ("alice", 1)]);
    // The weak check does not find it: the reuse guard made the nonces differ.
    assert!(w.recorder.key_nonce_reuses().is_empty());

    // bob refuses the second message: he deleted that key when he read "two".
    let result = w.device_mut("bob").process(&again);
    assert_eq!(read_error(result), ReadError::KeyAlreadyUsed);
}

// ---------------------------------------------------------------------------
// D3, client side: the private key of a KeyPackage is gone after the join
// ---------------------------------------------------------------------------

#[test]
fn d3_the_key_package_private_key_is_gone_from_the_store_after_the_join() {
    let outcome = scenario::run(7);
    let checks = &outcome.key_package_checks;
    assert_eq!(checks.len(), 3);
    for check in checks {
        // Control: before the join, the store has the KeyPackage and the
        // search finds its private init key.
        assert!(check.bundle_before_join, "{check:?}");
        assert!(check.init_key_before_join, "{check:?}");
        if check.last_resort {
            // The last-resort KeyPackage stays: it is given more than one time.
            assert!(check.bundle_after_join, "{check:?}");
            assert!(check.init_key_after_join, "{check:?}");
        } else {
            assert!(!check.bundle_after_join, "{check:?}");
            assert!(!check.init_key_after_join, "{check:?}");
        }
    }
    let kinds: Vec<(&str, bool)> = checks
        .iter()
        .map(|c| (c.device.as_str(), c.last_resort))
        .collect();
    assert_eq!(kinds, [("bob", false), ("carol", false), ("dave", true)]);
}
