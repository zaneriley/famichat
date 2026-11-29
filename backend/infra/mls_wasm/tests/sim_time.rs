//! Lifetimes on the virtual clock. OpenMLS 0.10 takes the time from the
//! caller, so a test can make a KeyPackage or a leaf expire.

#[path = "support/sim/mod.rs"]
mod sim;

use openmls::{
    group::{ProcessMessageError, WelcomeError},
    key_packages::errors::KeyPackageVerifyError,
    prelude::ValidationError,
    treesync::errors::LifetimeError,
};
use sim::{
    device::{DeviceError, Processed, KEY_PACKAGE_LIFETIME_SECS, KEY_PACKAGE_MARGIN_SECS},
    World,
};

/// alice and bob in one conversation. alice's leaf comes from her commit and
/// has no lifetime. bob's leaf comes from his KeyPackage and has one.
fn alice_and_bob() -> World {
    let mut w = World::new(21);
    for name in ["alice", "bob", "carol"] {
        w.add_device(name);
    }
    let bob_kp = w.upload_key_package("bob", false);
    w.create_conversation("alice", b"conversation-1");
    let add = w.commit_add("alice", &[&bob_kp]);
    w.accept("alice", &add);
    w.join("bob", &add.welcome.expect("Welcome"));
    w
}

#[test]
fn a_key_package_expires_on_the_virtual_clock() {
    let mut w = alice_and_bob();
    let made_at = w.clock.now_secs();
    let carol_kp = w.upload_key_package("carol", false);

    // One second before the end, the KeyPackage is still good. The add is
    // only tried here, on a copy of alice, and not sent.
    w.clock.advance_secs(KEY_PACKAGE_LIFETIME_SECS - 1);
    let mut copy =
        sim::TestDevice::restore(&w.snapshot("alice"), 1, w.recorder.clone(), w.clock.clone())
            .expect("restore");
    copy.commit_add(&[&carol_kp.bytes]).expect("still valid");

    // At the end of its lifetime, alice refuses it.
    w.clock.advance_secs(1);
    match w.device_mut("alice").commit_add(&[&carol_kp.bytes]) {
        Err(DeviceError::KeyPackage(error)) => assert_eq!(
            *error,
            KeyPackageVerifyError::LifetimeError(LifetimeError::Expired {
                not_after: made_at + KEY_PACKAGE_LIFETIME_SECS,
                now: made_at + KEY_PACKAGE_LIFETIME_SECS,
            })
        ),
        other => panic!("the add must fail: {other:?}"),
    }
    assert!(!w.device("alice").has_pending_commit());
}

#[test]
fn a_key_package_from_the_future_is_refused() {
    // carol's clock is ahead of alice's by more than the margin. Here the
    // clock is shared, so carol makes the KeyPackage and alice reads it with a
    // clock of her own that is behind.
    let mut w = alice_and_bob();
    let carol_kp = w.upload_key_package("carol", false);
    let behind = sim::SimClock::new();
    w.clock.advance_secs(KEY_PACKAGE_MARGIN_SECS + 1);
    let late_kp = w.upload_key_package("carol", false);
    let mut alice =
        sim::TestDevice::restore(&w.snapshot("alice"), 1, w.recorder.clone(), behind.clone())
            .expect("restore");
    match alice.commit_add(&[&late_kp.bytes]) {
        Err(DeviceError::KeyPackage(error)) => assert_eq!(
            *error,
            KeyPackageVerifyError::LifetimeError(LifetimeError::NotValidYet {
                not_before: behind.now_secs() + 1,
                now: behind.now_secs(),
            })
        ),
        other => panic!("the add must fail: {other:?}"),
    }
    // Control: the KeyPackage that carol made at alice's time is accepted.
    alice.commit_add(&[&carol_kp.bytes]).expect("valid");
}

#[test]
fn a_reader_refuses_a_commit_that_adds_an_expired_key_package() {
    // alice makes the commit while the KeyPackage is good. bob reads the
    // commit after the KeyPackage expired, with his own check.
    let mut w = alice_and_bob();
    let carol_kp = w.upload_key_package("carol", false);
    let add = w.commit_add("alice", &[&carol_kp]);
    w.clock.advance_secs(KEY_PACKAGE_LIFETIME_SECS);
    let row = w.accept("alice", &add);
    match w.read(row, "bob") {
        Err(DeviceError::Process(error)) => assert!(matches!(
            *error,
            ProcessMessageError::ValidationError(ValidationError::KeyPackageVerifyError(
                KeyPackageVerifyError::LifetimeError(LifetimeError::Expired { .. })
            ))
        )),
        other => panic!("the read must fail: {other:?}"),
    }
    assert_eq!(w.device("bob").epoch().expect("epoch"), 1);
}

#[test]
fn a_joiner_refuses_a_tree_with_an_expired_leaf_until_that_member_commits() {
    // bob's leaf is still the one from his KeyPackage. After 84 days it is
    // past its lifetime. Members go on: they do not check leaves that are in
    // the tree already. A new device does check the whole tree when it joins.
    let mut w = alice_and_bob();
    w.clock.advance_secs(KEY_PACKAGE_LIFETIME_SECS);

    let row = w.send("bob", b"bob, 84 days later");
    w.deliver(row, &["alice"]);

    let carol_kp = w.upload_key_package("carol", false);
    let add = w.commit_add("alice", &[&carol_kp]);
    let row = w.accept("alice", &add);
    assert_eq!(
        w.read(row, "bob").expect("bob reads the add"),
        Processed::Commit {
            self_removed: false
        }
    );
    match w.device_mut("carol").join(&add.welcome.expect("Welcome")) {
        // OpenMLS does not export the inner error type, so it is matched by
        // its name.
        Err(DeviceError::Welcome(error)) => match *error {
            WelcomeError::PublicGroupError(inner) => assert!(
                format!("{inner:?}").starts_with("LeafNodeValidation(Lifetime(Expired {"),
                "{inner:?}"
            ),
            other => panic!("not the expected error: {other:?}"),
        },
        other => panic!("the join must fail: {:?}", other.err()),
    }

    // bob makes a commit. His new leaf has no lifetime. A device that is
    // added after that joins.
    w.add_device("dave");
    let update = w.commit_update("bob");
    let row = w.accept("bob", &update);
    w.deliver(row, &["alice"]);
    // carol is a member that never joined. alice removes her and adds dave.
    let remove = w.commit_remove("alice", &["carol"]);
    let row = w.accept("alice", &remove);
    w.deliver(row, &["bob"]);
    let dave_kp = w.upload_key_package("dave", false);
    let add = w.commit_add("alice", &[&dave_kp]);
    let row = w.accept("alice", &add);
    w.deliver(row, &["bob"]);
    w.join("dave", &add.welcome.expect("Welcome"));
    let row = w.send("dave", b"dave joined");
    w.deliver(row, &["alice", "bob"]);
}
