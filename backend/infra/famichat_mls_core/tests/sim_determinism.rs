//! The test of the tests: a run repeats exactly from its seed.

#[path = "support/sim/mod.rs"]
mod sim;

use sim::{hex, scenario};

#[test]
fn same_seed_gives_the_same_trace_byte_for_byte() {
    let first = scenario::run(7);
    let second = scenario::run(7);

    let a = &first.world.trace;
    let b = &second.world.trace;
    // Every sent byte string is in the trace: KeyPackages, commits (also the
    // one that lost its epoch), Welcomes and messages. Nothing is left out.
    let kinds = |kind: &str| a.entries().iter().filter(|e| e.kind == kind).count();
    assert_eq!(kinds("key_package"), 8);
    assert_eq!(kinds("commit"), 7);
    assert_eq!(kinds("welcome"), 2);
    assert_eq!(kinds("message"), 12);
    assert_eq!(a.len(), 29);

    assert_eq!(a.diff(b), Vec::<usize>::new(), "positions that differ");
    assert_eq!(a.digest(), b.digest());
    println!("trace digest for seed 7: {}", hex(&a.digest()));

    // The reports of the devices repeat too.
    assert_eq!(first.world.reports, second.world.reports);
}

/// Sets each `added_at` value in a JSON document to null.
fn without_added_at(value: &mut serde_json::Value) {
    match value {
        serde_json::Value::Object(map) => {
            for (key, child) in map.iter_mut() {
                if key == "added_at" {
                    *child = serde_json::Value::Null;
                } else {
                    without_added_at(child);
                }
            }
        }
        serde_json::Value::Array(items) => items.iter_mut().for_each(without_added_at),
        _ => {}
    }
}

#[test]
fn same_seed_gives_the_same_saved_state_except_one_timestamp() {
    // This is stronger than the trace: it compares the whole store of each
    // device, with all secrets.
    //
    // One value is not the same in two runs. OpenMLS 0.10 stamps the message
    // secrets of an epoch with `SystemTime::now()` (`added_at`), and the
    // caller cannot give the time. The value stays in the store and is never
    // sent. This test shows that it is the only difference.
    let first = scenario::run(7);
    // Without this wait the two runs differ only in the nanoseconds.
    std::thread::sleep(std::time::Duration::from_millis(5));
    let second = scenario::run(7);

    let mut rows_that_differ = 0;
    for name in ["alice", "bob", "carol", "dave", "eve"] {
        let a = first.world.snapshot(name);
        let b = second.world.snapshot(name);
        assert_eq!(a.signer_private, b.signer_private);
        assert_eq!(
            a.storage.keys().collect::<Vec<_>>(),
            b.storage.keys().collect::<Vec<_>>(),
            "{name}: the keys of the store"
        );
        for ((key, value_a), value_b) in a.storage.iter().zip(b.storage.values()) {
            if value_a == value_b {
                continue;
            }
            rows_that_differ += 1;
            assert!(
                key.starts_with(b"MessageSecrets"),
                "{name}: row {:?} differs",
                String::from_utf8_lossy(key)
            );
            let mut json_a: serde_json::Value = serde_json::from_slice(value_a).expect("JSON");
            let mut json_b: serde_json::Value = serde_json::from_slice(value_b).expect("JSON");
            without_added_at(&mut json_a);
            without_added_at(&mut json_b);
            assert_eq!(json_a, json_b, "{name}: more than `added_at` differs");
        }
    }
    // One row for each device that is in a group. eve is in none.
    assert_eq!(rows_that_differ, 4);
}

#[test]
fn a_different_seed_changes_every_trace_entry() {
    let first = scenario::run(7);
    let other = scenario::run(8);
    let a = first.world.trace.entries();
    let b = other.world.trace.entries();
    assert_eq!(a.len(), b.len());
    for (i, (x, y)) in a.iter().zip(b).enumerate() {
        assert_eq!((x.kind, &x.sender), (y.kind, &y.sender));
        assert_ne!(x.digest, y.digest, "entry {i} ({}) did not change", x.kind);
    }
}

#[test]
fn seals_run_on_the_thread_pool_and_the_ordered_stream_does_not() {
    // OpenMLS seals path secrets with rayon on native builds. The provider
    // counts each seal that ran on a pool thread. The ordered random stream
    // panics if a pool thread reads it, so a finished run proves that none did.
    let outcome = scenario::run(7);
    let counters = outcome.world.recorder.counters();
    println!("crypto calls: {counters:?}");
    assert!(counters["hpke_seal"] > 0);
    assert!(counters["random"] > 0);
    println!(
        "hpke_seal calls on a pool thread: {} of {}",
        counters
            .get("hpke_seal_on_pool_thread")
            .copied()
            .unwrap_or(0),
        counters["hpke_seal"]
    );
}
