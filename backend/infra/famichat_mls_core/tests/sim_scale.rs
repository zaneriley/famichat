//! A scale smoke test: 50 devices in one conversation.
//!
//! It prints the time of each phase. Run it with
//! `cargo test -p famichat_mls_core --test sim_scale -- --nocapture`.

#[path = "support/sim/mod.rs"]
mod sim;

use std::time::{Duration, Instant};

use sim::{hex, World};

const DEVICES: usize = 50;

struct Timings(Vec<(&'static str, Duration, usize)>);

impl Timings {
    /// Runs one phase and records its time. `steps` is the number of device
    /// steps in the phase.
    fn phase<T>(&mut self, name: &'static str, steps: usize, run: impl FnOnce() -> T) -> T {
        let start = Instant::now();
        let out = run();
        self.0.push((name, start.elapsed(), steps));
        out
    }

    fn print(&self) {
        for (name, time, steps) in &self.0 {
            let each = time.as_secs_f64() * 1000.0 / *steps as f64;
            println!(
                "  {name:<34} {:>9.1} ms  {steps:>5} steps  {each:>7.3} ms each",
                time.as_secs_f64() * 1000.0
            );
        }
    }
}

fn names() -> Vec<String> {
    (0..DEVICES).map(|i| format!("device-{i:02}")).collect()
}

/// All names but the given ones.
fn others<'a>(names: &'a [String], not: &[&str]) -> Vec<&'a str> {
    names
        .iter()
        .map(String::as_str)
        .filter(|name| !not.contains(name))
        .collect()
}

fn run(seed: u64) -> (World, Timings) {
    let names = names();
    let creator = names[0].as_str();
    let mut t = Timings(Vec::new());
    let mut w = World::new(seed);

    let key_packages = t.phase("enrol, one KeyPackage each", DEVICES, || {
        for name in &names {
            w.add_device(name);
        }
        names[1..]
            .iter()
            .map(|name| w.upload_key_package(name, false))
            .collect::<Vec<_>>()
    });

    // One commit adds 49 devices, with one Welcome for all of them.
    w.create_conversation(creator, b"big conversation");
    let add = t.phase("commit that adds 49 devices", 1, || {
        let refs: Vec<_> = key_packages.iter().collect();
        let add = w.commit_add(creator, &refs);
        w.accept(creator, &add);
        add
    });
    let welcome = add.welcome.expect("Welcome");
    t.phase("join from the Welcome", DEVICES - 1, || {
        for name in &names[1..] {
            w.join(name, &welcome);
        }
    });

    // Each device sends one message. All others read it.
    t.phase("send and read, 50 messages", DEVICES * DEVICES, || {
        for name in &names {
            let row = w.send(name, format!("hello from {name}").as_bytes());
            w.deliver(row, &others(&names, &[name]));
        }
    });

    // Five devices make a commit, one after the other. All others read it.
    t.phase("5 commits, each read by 49", 5 * DEVICES, || {
        for name in names.iter().step_by(DEVICES / 5) {
            let update = w.commit_update(name);
            let row = w.accept(name, &update);
            w.deliver(row, &others(&names, &[name]));
        }
    });

    // Two devices race. The second drops its commit and tries again.
    t.phase("2 commits race, one tries again", 2 * DEVICES + 2, || {
        let (first, second) = (names[3].as_str(), names[4].as_str());
        let winner = w.commit_update(first);
        let _lost = w.commit_update(second);
        let row = w.accept(first, &winner);
        w.device_mut(second).clear_pending().expect("clear");
        w.deliver(row, &others(&names, &[first]));
        let again = w.commit_update(second);
        let row = w.accept(second, &again);
        w.deliver(row, &others(&names, &[second]));
    });

    // The creator removes the last device.
    let removed = names[DEVICES - 1].as_str();
    t.phase("commit that removes 1 device", DEVICES, || {
        let remove = w.commit_remove(creator, &[removed]);
        let row = w.accept(creator, &remove);
        w.deliver(row, &others(&names, &[creator]));
    });

    t.phase("send and read, 10 messages", 10 * (DEVICES - 1), || {
        for name in names.iter().take(10) {
            let row = w.send(name, format!("after the removal, from {name}").as_bytes());
            w.deliver(row, &others(&names, &[name, removed]));
        }
    });

    (w, t)
}

#[test]
fn fifty_devices_in_one_conversation() {
    let start = Instant::now();
    let (world, timings) = run(50);
    let one_run = start.elapsed();

    let names = names();
    let removed = &names[DEVICES - 1];
    // Epoch 1 from the add, 5 commits, 2 from the race, 1 from the removal.
    let final_epoch = 9;
    let reference = world.device(&names[0]);
    let authenticator = reference.epoch_authenticator().expect("authenticator");
    let members = reference.members().expect("members");
    assert_eq!(members.len(), DEVICES - 1);
    assert!(members.iter().all(|m| &m.identity != removed));
    for name in &names[..DEVICES - 1] {
        let device = world.device(name);
        assert_eq!(device.epoch().expect("epoch"), final_epoch, "{name}");
        assert_eq!(
            device.epoch_authenticator().expect("authenticator"),
            authenticator
        );
        assert_eq!(device.members().expect("members"), members);
    }
    assert!(!world.device(removed).is_active());
    assert!(world.recorder.key_reuses().is_empty());

    // The run repeats exactly at this size too. Here most HPKE seals run on
    // the thread pool of OpenMLS.
    let (again, _) = run(50);
    assert_eq!(world.trace.diff(&again.trace), Vec::<usize>::new());
    assert_eq!(world.trace.digest(), again.trace.digest());
    assert_eq!(world.reports, again.reports);

    let counters = world.recorder.counters();
    println!(
        "50 devices, one run: {:.1} ms",
        one_run.as_secs_f64() * 1000.0
    );
    timings.print();
    println!(
        "  hpke_seal calls: {}, of these on a pool thread: {}",
        counters["hpke_seal"],
        counters
            .get("hpke_seal_on_pool_thread")
            .copied()
            .unwrap_or(0)
    );
    println!(
        "  trace: {} entries, digest {}",
        world.trace.len(),
        hex(&world.trace.digest())
    );
}
