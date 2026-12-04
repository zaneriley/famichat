//! The phase 1 gate: real client cores add, send and remove.
//!
//! Each node runs `execute::Device` over a seeded `SimProvider`: real OpenMLS,
//! real bytes. The model server holds the server rules. The host loop is in
//! `support/net.rs`.
//!
//! - `three_devices_add_send_and_remove`: the scripted gate.
//! - `random_runs_keep_the_rules`: many seeded runs with sends, new devices,
//!   removed devices and faults (reorder, duplicate, loss, lost outputs,
//!   restart). After each run settles, `check_settled` checks the rules.
//!   `CORE_GATE_RUNS` sets the number of runs.

#[path = "support/model_server.rs"]
#[allow(
    dead_code,
    reason = "shared test support; this test uses only a part of it"
)]
mod model_server;
#[path = "support/net.rs"]
mod net;
#[path = "support/sim/mod.rs"]
mod sim;

use std::collections::BTreeMap;

use famichat_mls_core::decide::{ClientMessageId, DeviceId, Membership, RowKind};
use famichat_mls_core::execute::{device_of, Event};
use model_server::UserId;
use net::{Faults, Net};
use openmls::prelude::{
    tls_codec::Deserialize as _, MlsMessageIn, OpenMlsProvider as _, ProcessedMessageContent,
};
use sim::SimRng;

const A: DeviceId = DeviceId(0xA);
const B: DeviceId = DeviceId(0xB);
const C: DeviceId = DeviceId(0xC);

fn id(n: u128) -> ClientMessageId {
    ClientMessageId(n)
}

/// The rules after a run settled. Returns the number of messages checked.
fn check_settled(net: &Net) -> usize {
    let log = net.server.log();
    let roster = net.server.roster();
    let epoch = net.server.security_epoch();
    let active = net.active();
    assert!(!active.is_empty());

    // No node stopped and none refused a Welcome: all clients are honest.
    for (device, node) in &net.nodes {
        assert!(
            node.stops.is_empty(),
            "{device:?} stopped: {:?}",
            node.stops
        );
        assert_eq!(node.welcomes_refused, 0, "{device:?} refused a Welcome");
    }

    // Each active node is in the group, read the whole log, and sent all its
    // messages. Its group is the roster.
    let mut authenticators = BTreeMap::new();
    for device in &active {
        let node = &net.nodes[device];
        let view = node.conversation.state().view();
        assert_eq!(view.membership(), Membership::Member, "{device:?}");
        assert_eq!(view.next().get(), log.len() as u64, "{device:?} read all");
        assert_eq!(view.epoch(), epoch, "{device:?} epoch");
        assert_eq!(view.members(), &roster, "{device:?} group is the roster");
        assert!(view.unsent().is_empty(), "{device:?} sent all");
        let group = node.group().expect("group");
        assert_eq!(group.epoch().as_u64(), epoch.get(), "{device:?} MLS epoch");
        let members: famichat_mls_core::decide::DeviceSet = group
            .members()
            .map(|m| device_of(&m.credential).expect("device id"))
            .collect();
        assert_eq!(members, roster, "{device:?} MLS members");
        authenticators.insert(*device, group.epoch_authenticator().as_slice().to_vec());
    }
    let first = authenticators.values().next().expect("one node");
    assert!(
        authenticators.values().all(|a| a == first),
        "all nodes agree on the group: {authenticators:?}"
    );
    assert_eq!(
        net.server.group(),
        roster,
        "the commit rows give the roster"
    );

    // Each message of an active sender is in the log one time.
    for (sender, message) in net.texts.keys() {
        if !net.server.is_active(*sender) {
            continue;
        }
        let rows = log
            .iter()
            .filter(|r| r.row.sender == *sender && r.row.id == *message)
            .count();
        assert_eq!(rows, 1, "{sender:?} {message:?} is in the log one time");
    }

    // Each message row is shown one time, with its text, to each node that
    // was in the group at that row, and to no other node. Its sender sees it
    // as sent one time.
    let mut checked = 0;
    for (index, stored) in log.iter().enumerate() {
        if stored.row.kind != RowKind::Message {
            continue;
        }
        checked += 1;
        let position = stored.row.position;
        let sender = stored.row.sender;
        let text = &net.texts[&(sender, stored.row.id)];
        // A message waits until the group holds another device, so no
        // message comes before the first commit.
        assert!(
            net.server.commits_in(index) > 0,
            "no message before the first commit"
        );
        let group = net.server.group_after(index);
        assert!(group.contains(sender), "a message comes from a member");
        assert!(
            group.iter().any(|d| d != sender),
            "no message into a group of one"
        );
        for (device, node) in &net.nodes {
            let shown: Vec<_> = node
                .shown
                .iter()
                .filter(|s| s.position == position)
                .collect();
            let sent = node.sent.iter().filter(|(p, _)| *p == position).count();
            if *device == sender {
                assert!(shown.is_empty());
                if net.server.is_active(*device) {
                    assert_eq!(sent, 1, "{device:?} sees its message as sent");
                }
            } else if group.contains(*device) && net.server.is_active(*device) {
                assert_eq!(shown.len(), 1, "{device:?} shows {position:?} one time");
                assert_eq!(&shown[0].text, text, "{device:?} shows the right text");
                assert_eq!(shown[0].sender, sender);
            } else if !group.contains(*device) {
                assert!(
                    shown.is_empty(),
                    "{device:?} was not in the group at {position:?}"
                );
            }
        }
    }

    // A node shows the messages in log order.
    for node in net.nodes.values() {
        let positions: Vec<u64> = node.shown.iter().map(|s| s.position.get()).collect();
        assert!(positions.windows(2).all(|w| w[0] < w[1]), "log order");
    }

    // No AEAD key and nonce were used two times, in any node or restart.
    assert!(
        net.recorder().key_nonce_reuses().is_empty(),
        "an AEAD key and nonce were used two times"
    );
    checked
}

#[test]
fn three_devices_add_send_and_remove() {
    let mut net = Net::new(1);
    net.enrol(A, UserId(1), 2);
    net.enrol(B, UserId(2), 2);
    net.push(A, Event::NewConversation);
    net.settle(20);
    assert_eq!(net.server.security_epoch().get(), 1, "one commit adds B");

    net.send(A, id(1), b"hello from A");
    net.send(B, id(2), b"hello from B");
    net.settle(20);
    assert_eq!(check_settled(&net), 2);

    // C is a new device of a third person. A member adds it.
    net.enrol(C, UserId(3), 2);
    net.settle(20);
    net.send(C, id(3), b"hello from C");
    net.settle(20);
    assert_eq!(check_settled(&net), 3);
    assert_eq!(
        net.nodes[&A].shown.last().expect("shown").text,
        b"hello from C"
    );

    // C is removed. The next message waits until a commit removes C.
    let c_store = net.nodes[&C].device.provider().snapshot_storage();
    let c_conversation = net.nodes[&C].conversation.clone();
    net.remove(C);
    net.send(A, id(4), b"after C left");
    net.settle(20);
    assert_eq!(check_settled(&net), 4);
    let commits_after: Vec<_> = net
        .server
        .log()
        .iter()
        .filter(|s| matches!(&s.row.kind, RowKind::Commit { removes, .. } if removes.contains(C)))
        .collect();
    assert_eq!(commits_after.len(), 1, "one commit removes C");
    let removal = commits_after[0].row.position.get();
    let message = net
        .server
        .log()
        .iter()
        .find(|s| s.row.id == id(4))
        .expect("message 4")
        .row
        .position
        .get();
    assert!(message > removal, "the message comes after the removal");

    // C, from its last saved state, reads the rest of the log. It applies
    // the commit that removes it and shows nothing more.
    let provider =
        sim::SimProvider::with_storage("device-12", 999, 7, net.recorder().clone(), &c_store);
    let key = net.nodes[&C].device.signature_key().to_vec();
    let c = famichat_mls_core::execute::Device::load(provider, C, &key).expect("load C");
    let mut conversation = c_conversation;
    let now = net.clock.now_secs();
    let mut shown = Vec::new();
    for position in conversation.state().view().next().get()..net.server.log().len() as u64 {
        let outputs = c.step(&mut conversation, now, Event::Row(net.row(position)));
        shown.extend(
            outputs
                .into_iter()
                .filter(|o| matches!(o, famichat_mls_core::execute::Output::Show { .. })),
        );
    }
    assert!(shown.is_empty(), "C shows no message after its removal");
    assert_eq!(
        conversation.state().view().membership(),
        Membership::Outside
    );

    // And the group of C, as it was before the removal, cannot open the
    // message: its epoch is gone.
    let mut group = openmls::prelude::MlsGroup::load(
        c.provider().storage(),
        &openmls::prelude::GroupId::from_slice(&net::CONVERSATION),
    )
    .expect("store")
    .expect("group of C");
    let bytes = net.bytes[&message].clone();
    let protocol = MlsMessageIn::tls_deserialize_exact(&bytes)
        .expect("message")
        .try_into_protocol_message()
        .expect("protocol message");
    let opened = group.process_message(c.provider(), protocol);
    assert!(
        !matches!(
            opened.map(|p| p.into_content()),
            Ok(ProcessedMessageContent::ApplicationMessage(_))
        ),
        "C cannot read the message"
    );
    println!(
        "gate: {:?}, log rows {}",
        net.counts,
        net.server.log().len()
    );
}

/// One seeded run: an opening of two to four devices, then a mix of sends,
/// new devices, removed devices and system rows of the server, each followed
/// by a short run with faults. Returns the counts and the number of messages checked.
fn random_run(seed: u64) -> (net::Counts, usize) {
    let mut rng = SimRng::from_seed(seed);
    let mut net = Net::new(seed);
    let faults = Faults {
        reorder: 200,
        duplicate: 50,
        loss: 50,
        lost_outputs: 30,
        restart: 30,
    };
    let opening = 2 + rng.below(3);
    let mut next_device = 1u128;
    for _ in 0..opening {
        // Some devices belong to the same person.
        let user = UserId(1 + rng.below(3) as u8);
        net.enrol(DeviceId(next_device), user, 1 + rng.below(2) as u8);
        next_device += 1;
    }
    let first = DeviceId(1);
    net.push(first, Event::NewConversation);
    net.run(&mut rng, faults, 100_000);
    let mut message = 1u128;
    for _ in 0..12 {
        let active = net.active();
        match rng.below(10) {
            0 if next_device <= 8 => {
                let user = UserId(1 + rng.below(4) as u8);
                net.enrol(DeviceId(next_device), user, rng.below(2) as u8);
                next_device += 1;
            }
            1 if active.len() > 2 => {
                // A removal never takes the last active member of the group:
                // then no device could add anyone again. Before the first
                // commit, the group is the device that made it.
                let mut members = net.server.group();
                if net.server.log().is_empty() {
                    members.insert(first);
                }
                let device = active[rng.index(active.len())];
                let left = members.minus(&[device].into_iter().collect());
                if active.iter().any(|d| left.contains(*d)) {
                    net.remove(device);
                }
            }
            // The server writes a system row, such as "a person joined".
            2 => net.write_system_row(),
            _ => {
                let device = active[rng.index(active.len())];
                net.send(
                    device,
                    ClientMessageId(message),
                    format!("m{message}").as_bytes(),
                );
                message += 1;
            }
        }
        net.run(&mut rng, faults, 100_000);
    }
    net.settle(40);
    if std::env::var("CORE_GATE_DUMP").is_ok() {
        dump(seed, &net);
    }
    let checked = check_settled(&net);
    (net.counts, checked)
}

/// Prints the state of a run, to find why a check failed.
fn dump(seed: u64, net: &Net) {
    eprintln!(
        "seed {seed}: epoch {:?}, roster {:?}",
        net.server.security_epoch(),
        net.server.roster()
    );
    for stored in net.server.log() {
        eprintln!("  row {:?}", stored.row);
    }
    for (device, node) in &net.nodes {
        let view = node.conversation.state().view();
        eprintln!(
            "  {device:?} active {} {:?} next {:?} epoch {:?} members {:?} roster {:?} fresh {} work {:?} unsent {:?} stops {:?} refused {}",
            net.server.is_active(*device),
            view.membership(), view.next(), view.epoch(), view.members(), view.roster(),
            view.roster_fresh(), view.work(), view.unsent(), node.stops, node.welcomes_refused
        );
    }
}

#[test]
fn random_runs_keep_the_rules() {
    let runs: u64 = std::env::var("CORE_GATE_RUNS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(40);
    let mut total = net::Counts::default();
    let mut messages = 0;
    let first: u64 = std::env::var("CORE_GATE_FIRST")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    for seed in first..first + runs {
        eprintln!("seed {seed}");
        let (counts, checked) = random_run(seed);
        total.steps += counts.steps;
        total.reorders += counts.reorders;
        total.duplicates += counts.duplicates;
        total.losses += counts.losses;
        total.lost_outputs += counts.lost_outputs;
        total.restarts += counts.restarts;
        total.stale += counts.stale;
        messages += checked;
    }
    println!("random runs: {runs}, messages checked {messages}, {total:?}");
    assert!(total.restarts > 0 && total.lost_outputs > 0 && total.stale > 0);
}
