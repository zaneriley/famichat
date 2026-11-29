//! The scripted scenario that the repeat test and the strong-form checks use.
//!
//! Members: alice, bob, carol, and later dave. eve is never a member.
//!
//! | Epoch | What happens |
//! | --- | --- |
//! | 0 | alice creates the conversation. Her commit adds bob and carol. |
//! | 1 | Messages from all three. alice and bob each make a commit. alice's takes the epoch. bob drops his. |
//! | 2 | bob makes his commit again. |
//! | 3 | Messages. alice's commit adds dave (the late joiner). |
//! | 4 | Messages. carol's state is copied. alice's commit removes carol. |
//! | 5 | Messages. bob makes a commit. |
//! | 6 | Messages. |

use super::{
    device::{CommitOut, DeviceError, DeviceSnapshot},
    world::World,
};

pub const CONVERSATION_ID: &[u8] = b"conversation-1";

/// What a test saw of one KeyPackage in the store of its device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyPackageCheck {
    pub device: String,
    pub last_resort: bool,
    pub bundle_before_join: bool,
    pub init_key_before_join: bool,
    pub bundle_after_join: bool,
    pub init_key_after_join: bool,
}

pub struct Outcome {
    pub world: World,
    /// bob's commit that lost epoch 1.
    pub lost_commit: CommitOut,
    /// What bob answered when he got alice's commit while his own was pending.
    pub loser_before_clear: Result<(), DeviceError>,
    /// The position of the commit that adds dave.
    pub dave_join_row: usize,
    /// dave's state right after he joined.
    pub dave_after_join: DeviceSnapshot,
    /// carol's state before the commit that removes her.
    pub carol_before_removal: DeviceSnapshot,
    /// The position of the commit that removes carol.
    pub removal_row: usize,
    pub key_package_checks: Vec<KeyPackageCheck>,
}

/// Runs the scenario from one seed.
pub fn run(seed: u64) -> Outcome {
    let mut w = World::new(seed);
    for name in ["alice", "bob", "carol", "dave", "eve"] {
        w.add_device(name);
    }

    // Enrol: each device uploads one KeyPackage and one last-resort KeyPackage.
    let bob_kp = w.upload_key_package("bob", false);
    let _bob_last = w.upload_key_package("bob", true);
    let carol_kp = w.upload_key_package("carol", false);
    let _carol_last = w.upload_key_package("carol", true);
    let _dave_kp = w.upload_key_package("dave", false);
    let dave_last = w.upload_key_package("dave", true);
    let _eve_kp = w.upload_key_package("eve", false);
    let _eve_last = w.upload_key_package("eve", true);

    // Epoch 0 to 1: one commit adds bob and carol, with one Welcome.
    w.create_conversation("alice", CONVERSATION_ID);
    let add = w.commit_add("alice", &[&bob_kp, &carol_kp]);
    assert!(w.device("alice").has_pending_commit());
    assert_eq!(w.device("alice").epoch().expect("epoch"), 0);
    w.accept("alice", &add);
    let welcome = add.welcome.expect("Welcome");

    let before = |w: &World, name: &str, kp: &super::device::KeyPackageOut| {
        let device = w.device(name);
        (
            device.has_key_package(kp),
            device.store_contains_secret(&kp.init_private_key),
        )
    };
    let bob_before = before(&w, "bob", &bob_kp);
    let carol_before = before(&w, "carol", &carol_kp);
    w.join("bob", &welcome);
    w.join("carol", &welcome);
    let bob_after = before(&w, "bob", &bob_kp);
    let mut key_package_checks = vec![KeyPackageCheck {
        device: "bob".to_owned(),
        last_resort: false,
        bundle_before_join: bob_before.0,
        init_key_before_join: bob_before.1,
        bundle_after_join: bob_after.0,
        init_key_after_join: bob_after.1,
    }];
    let carol_after = before(&w, "carol", &carol_kp);
    key_package_checks.push(KeyPackageCheck {
        device: "carol".to_owned(),
        last_resort: false,
        bundle_before_join: carol_before.0,
        init_key_before_join: carol_before.1,
        bundle_after_join: carol_after.0,
        init_key_after_join: carol_after.1,
    });

    // Epoch 1: messages in both directions.
    let row = w.send("alice", b"alice at epoch 1");
    w.deliver(row, &["bob", "carol"]);
    let row = w.send("bob", b"bob at epoch 1");
    w.deliver(row, &["alice", "carol"]);
    let row = w.send("carol", b"carol at epoch 1");
    w.deliver(row, &["alice", "bob"]);

    // Epoch 1: alice and bob each make a commit. Both stay pending.
    let alice_commit = w.commit_update("alice");
    let bob_lost = w.commit_update("bob");
    // A message that arrives while the commits are pending is still read.
    let row = w.send("carol", b"carol while two commits are pending");
    w.deliver(row, &["alice", "bob"]);
    // alice's commit takes the epoch. bob gets `stale`.
    let commit_row = w.accept("alice", &alice_commit);
    let loser_before_clear = w
        .device_mut("bob")
        .process(&alice_commit.commit)
        .map(|_| ());
    w.device_mut("bob").clear_pending().expect("clear");
    w.deliver(commit_row, &["bob", "carol"]);

    // Epoch 2: bob makes his commit again. It takes the epoch.
    let bob_retry = w.commit_update("bob");
    assert_ne!(bob_retry.commit, bob_lost.commit);
    let row = w.accept("bob", &bob_retry);
    w.deliver(row, &["alice", "carol"]);

    // Epoch 3: messages, then a commit adds dave with his last-resort KeyPackage.
    let row = w.send("bob", b"bob at epoch 3");
    w.deliver(row, &["alice", "carol"]);
    let row = w.send("alice", b"alice at epoch 3");
    w.deliver(row, &["bob", "carol"]);
    let add_dave = w.commit_add("alice", &[&dave_last]);
    let dave_before = before(&w, "dave", &dave_last);
    let dave_join_row = w.accept("alice", &add_dave);
    w.deliver(dave_join_row, &["bob", "carol"]);
    w.join("dave", &add_dave.welcome.expect("Welcome"));
    let dave_after = before(&w, "dave", &dave_last);
    key_package_checks.push(KeyPackageCheck {
        device: "dave".to_owned(),
        last_resort: true,
        bundle_before_join: dave_before.0,
        init_key_before_join: dave_before.1,
        bundle_after_join: dave_after.0,
        init_key_after_join: dave_after.1,
    });
    let dave_after_join = w.snapshot("dave");

    // Epoch 4: messages, then a commit removes carol.
    let row = w.send("dave", b"dave at epoch 4");
    w.deliver(row, &["alice", "bob", "carol"]);
    let row = w.send("carol", b"carol at epoch 4");
    w.deliver(row, &["alice", "bob", "dave"]);
    let carol_before_removal = w.snapshot("carol");
    let remove = w.commit_remove("alice", &["carol"]);
    let removal_row = w.accept("alice", &remove);
    w.deliver(removal_row, &["bob", "dave", "carol"]);

    // Epoch 5: messages after the removal, then one more commit.
    let row = w.send("alice", b"alice at epoch 5");
    w.deliver(row, &["bob", "dave"]);
    let row = w.send("dave", b"dave at epoch 5");
    w.deliver(row, &["alice", "bob"]);
    let update = w.commit_update("bob");
    let row = w.accept("bob", &update);
    w.deliver(row, &["alice", "dave"]);

    // Epoch 6: messages.
    let row = w.send("bob", b"bob at epoch 6");
    w.deliver(row, &["alice", "dave"]);
    let row = w.send("alice", b"alice at epoch 6");
    w.deliver(row, &["bob", "dave"]);

    Outcome {
        world: w,
        lost_commit: bob_lost,
        loser_before_clear,
        dave_join_row,
        dave_after_join,
        carol_before_removal,
        removal_row,
        key_package_checks,
    }
}
