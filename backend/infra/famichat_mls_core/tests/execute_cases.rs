//! Known-answer cases for the execute part: one case for each check that
//! the random runs of `core_gate` do not reach often enough.

#[path = "support/model_server.rs"]
#[allow(
    dead_code,
    reason = "shared test support; this test uses only a part of it"
)]
mod model_server;
#[path = "support/net.rs"]
#[allow(
    dead_code,
    reason = "shared test support; this test uses only a part of it"
)]
mod net;
#[path = "support/sim/mod.rs"]
mod sim;

use famichat_mls_core::decide::{
    ClientMessageId, DeviceId, DeviceSet, Epoch, LogPosition, Membership, Report, Roster,
};
use famichat_mls_core::execute::{
    key_package_in, Device, Event, Output, RosterVersion, ServerRow, LIFETIME_MARGIN_SECS,
    LIFETIME_SECS,
};
use model_server::UserId;
use net::Net;
use openmls::group::LeafNodeLifetimePolicy;
use openmls::prelude::{HashType, OpenMlsCrypto, OpenMlsProvider as _, ProtocolVersion};
use sim::{Recorder, SimProvider};

const A: DeviceId = DeviceId(0xA);
const B: DeviceId = DeviceId(0xB);
const C: DeviceId = DeviceId(0xC);

fn device(me: DeviceId) -> Device<SimProvider> {
    let provider = SimProvider::new(&format!("device-{}", me.0), me.0 as u64, 0, Recorder::new());
    Device::new(provider, me).expect("device")
}

fn set(devices: &[DeviceId]) -> DeviceSet {
    devices.iter().copied().collect()
}

/// A and B in one group at epoch 1, and A's message `m1` at position 1.
fn pair() -> Net {
    let mut net = Net::new(3);
    net.enrol(A, UserId(1), 1);
    net.enrol(B, UserId(2), 1);
    net.push(A, Event::NewConversation);
    net.settle(20);
    net.send(A, ClientMessageId(1), b"m1");
    net.settle(20);
    assert_eq!(net.server.log().len(), 2);
    net
}

#[test]
fn a_key_package_is_valid_from_one_hour_before_to_84_days_after() {
    let a = device(A);
    let now = 1_800_000_000;
    let bytes = a.key_package(now, false).expect("KeyPackage");
    let key_package = key_package_in(&bytes)
        .expect("an MLSMessage with a KeyPackage")
        .validate_with_lifetime_policy(
            a.provider().crypto(),
            ProtocolVersion::Mls10,
            LeafNodeLifetimePolicy::VerifyAt(now),
        )
        .expect("valid");
    let lifetime = key_package.life_time();
    assert_eq!(lifetime.not_before(), now - 60 * 60);
    assert_eq!(lifetime.not_after(), now + 84 * 24 * 60 * 60);
    assert_eq!(LIFETIME_MARGIN_SECS, 3_600);
    assert_eq!(LIFETIME_SECS, 7_257_600);
}

#[test]
fn only_what_the_person_sees_is_saved_with_the_state() {
    let id = ClientMessageId(1);
    let position = LogPosition::new(0);
    let epoch = famichat_mls_core::decide::Epoch::new(0);
    let local = [
        Output::Show {
            position,
            sender: A,
            id,
            text: Vec::new(),
        },
        Output::Sent { position, id },
        Output::WelcomeRefused,
        Output::Stopped(Report::BadRow),
    ];
    let remote = [
        Output::PostMessage {
            id,
            epoch,
            bytes: Vec::new(),
        },
        Output::PostCommit {
            id,
            epoch,
            bytes: Vec::new(),
            welcome: None,
            group_info: None,
            adds: DeviceSet::new(),
            removes: DeviceSet::new(),
        },
        Output::ClaimKeyPackages(DeviceSet::new()),
        Output::StartWait,
        Output::FetchLog { from: position },
        Output::FetchRoster,
        Output::FetchWelcome,
    ];
    assert!(local.iter().all(Output::is_local));
    assert!(!remote.iter().any(Output::is_local));
}

#[test]
fn a_conversation_keeps_its_group_id() {
    assert_eq!(
        device(A).open(b"conversation-x").group_id(),
        b"conversation-x"
    );
}

#[test]
fn a_commit_id_is_a_uuid_v8_made_from_the_commit_bytes() {
    let net = pair();
    let row = &net.server.log()[0].row;
    let digest = net.nodes[&A]
        .device
        .provider()
        .crypto()
        .hash(HashType::Sha2_256, &net.bytes[&0])
        .expect("hash");
    let mut expected = [0u8; 16];
    expected.copy_from_slice(&digest[..16]);
    expected[6] = (expected[6] & 0x0f) | 0x80;
    expected[8] = (expected[8] & 0x3f) | 0x80;
    let id = row.id.0.to_be_bytes();
    assert_eq!(id, expected);
    assert_eq!(id[6] >> 4, 8, "version 8");
    assert_eq!(id[8] >> 6, 0b10, "RFC 9562 variant");
}

#[test]
fn a_client_moves_past_an_event_row_of_the_server() {
    let mut net = pair();
    // Position 2: "a person joined". Position 3: A's next message. B gets
    // the event late, after the message, and reads both in order.
    net.server.write_system_row();
    net.send(A, ClientMessageId(2), b"m2");
    net.settle(20);
    let b = &net.nodes[&B];
    assert!(b.stops.is_empty(), "B stopped: {:?}", b.stops);
    assert_eq!(b.conversation.state().view().next(), LogPosition::new(4));
    assert_eq!(b.shown.last().map(|s| s.text.as_slice()), Some(&b"m2"[..]));
    // A pushed event moves a node that is at the end of the log.
    net.write_system_row();
    net.settle(20);
    assert_eq!(
        net.nodes[&B].conversation.state().view().next(),
        LogPosition::new(5)
    );
}

#[test]
fn both_clients_stop_at_the_close_row_and_nothing_follows_it() {
    let mut net = pair();
    // A's message is in the log before the close. B's send comes after the
    // close row reached B, so it never leaves (CNV-11, rule E2).
    net.send(A, ClientMessageId(2), b"m2");
    net.settle(20);
    net.close();
    net.send(B, ClientMessageId(3), b"m3");
    net.settle(20);
    for device in [A, B] {
        assert_eq!(net.nodes[&device].stops, vec![Report::Closed]);
    }
    let log = net.server.log();
    assert_eq!(
        log.last().map(|s| s.row.position),
        Some(LogPosition::new(log.len() as u64 - 1))
    );
    assert!(net.server.is_closed());
    assert!(net.nodes[&A].shown.iter().all(|s| s.text != b"m3"));
}

#[test]
fn an_old_row_of_an_own_message_ends_a_repeated_send() {
    let mut net = pair();
    let row = net.row(1);
    let node = net.nodes.get_mut(&A).expect("A");
    let now = 0;
    // The person sends the same message again, for example after a restart
    // of the message pane. The core posts it again.
    let send = Event::Send {
        id: ClientMessageId(1),
        text: b"m1".to_vec(),
    };
    node.device.step(&mut node.conversation, now, send);
    assert_eq!(node.conversation.state().view().unsent().len(), 1);
    // The server gives the stored row back. The core read it before.
    node.device
        .step(&mut node.conversation, now, Event::Row(row));
    assert!(node.conversation.state().view().unsent().is_empty());
}

#[test]
fn a_tombstone_ends_an_unsent_message_and_the_client_reads_on() {
    let mut net = pair();
    let next = net.server.log().len() as u64;
    // A message waits for its row. The server stored it and erased it
    // before A read the row (MSG-09): the row is a tombstone with its id.
    net.server.write_tombstone(ClientMessageId(9));
    let node = net.nodes.get_mut(&A).expect("A");
    let send = Event::Send {
        id: ClientMessageId(9),
        text: b"m9".to_vec(),
    };
    node.device.step(&mut node.conversation, 0, send);
    assert_eq!(node.conversation.state().view().unsent().len(), 1);
    let tombstone = Event::Tombstone {
        position: LogPosition::new(next),
        id: ClientMessageId(9),
    };
    let outputs = node.device.step(&mut node.conversation, 0, tombstone);
    assert!(!outputs.iter().any(|o| matches!(o, Output::Stopped(_))));
    let view = node.conversation.state().view();
    assert!(view.unsent().is_empty());
    assert_eq!(view.next(), LogPosition::new(next + 1));
    // The next real message, from B, opens as usual for A after the
    // tombstone. B reads the tombstone from the log and then its own row.
    net.send(B, ClientMessageId(10), b"m10");
    net.settle(20);
    for device in [A, B] {
        let node = &net.nodes[&device];
        assert!(
            node.stops.is_empty(),
            "{device:?} stopped: {:?}",
            node.stops
        );
        assert_eq!(
            node.conversation.state().view().next(),
            LogPosition::new(next + 2)
        );
    }
    let a = &net.nodes[&A];
    assert_eq!(a.shown.last().map(|s| s.text.as_slice()), Some(&b"m10"[..]));
}

#[test]
fn a_row_that_does_not_open_stops_the_client_with_its_kind() {
    let net = pair();
    let next = net.server.log().len() as u64;
    let epoch = net.server.security_epoch();
    let node = &net.nodes[&B];
    let bad_row = |bytes: &[u8]| ServerRow {
        position: LogPosition::new(next),
        epoch,
        sender: A,
        id: ClientMessageId(99),
        bytes: bytes.to_vec(),
    };

    // An old commit of A: its epoch is gone.
    let mut conversation = node.conversation.clone();
    let commit = bad_row(&net.bytes[&0]);
    let outputs = node.device.step(&mut conversation, 0, Event::Row(commit));
    assert_eq!(outputs, vec![Output::Stopped(Report::BadCommit)]);

    // A message of A with a changed ciphertext.
    let mut conversation = node.conversation.clone();
    let mut bytes = net.bytes[&1].clone();
    let last = bytes.last_mut().expect("bytes");
    *last ^= 1;
    let outputs = node
        .device
        .step(&mut conversation, 0, Event::Row(bad_row(&bytes)));
    assert_eq!(outputs, vec![Output::Stopped(Report::BadRow)]);
}

#[test]
fn a_key_package_must_name_the_device_it_was_claimed_for() {
    let a = device(A);
    let b = device(B);
    let c = device(C);
    let now = 1_800_000_000;
    let roster = Event::Roster {
        roster: Roster {
            devices: set(&[A, B]),
            own_person: set(&[A, B]),
            orphaned: None,
        },
        version: RosterVersion(1),
    };
    let claim = |conversation: &mut _| {
        a.step(conversation, now, Event::NewConversation);
        let outputs = a.step(conversation, now, roster.clone());
        assert_eq!(outputs, vec![Output::ClaimKeyPackages(set(&[B]))]);
    };

    // A KeyPackage of C, given as the KeyPackage of B, is not used.
    let mut conversation = a.open(b"conversation-k");
    claim(&mut conversation);
    let of_c = c.key_package(now, false).expect("KeyPackage");
    let outputs = a.step(&mut conversation, now, Event::KeyPackages(vec![(B, of_c)]));
    assert_eq!(outputs, vec![Output::FetchRoster]);

    // The KeyPackage of B is used.
    let mut conversation = a.open(b"conversation-l");
    claim(&mut conversation);
    let of_b = b.key_package(now, false).expect("KeyPackage");
    let outputs = a.step(&mut conversation, now, Event::KeyPackages(vec![(B, of_b)]));
    assert!(
        matches!(&outputs[..], [Output::PostCommit { adds, .. }] if *adds == set(&[B])),
        "{outputs:?}"
    );
}

/// ADR 013, "A group with no device left": A and B leave, so no device of
/// the group is in the roster. C and D come later. A roster device makes a
/// new group (R3) with a first commit for epoch 0 that carries the GroupInfo
/// (the net checks this). If both try, one wins and the other joins from its
/// Welcome (R1). The new group reads none of the old messages.
// req: MEM-09
#[test]
fn an_orphaned_group_starts_again() {
    let d = DeviceId(0xD);
    let mut net = pair();
    net.remove(A);
    net.remove(B);
    net.enrol(C, UserId(3), 1);
    net.send(C, ClientMessageId(20), b"after the restart");
    net.settle(30);
    assert!(net.server.orphaned(), "a group of one makes no commit yet");
    net.enrol(d, UserId(4), 1);
    net.settle(30);

    assert!(!net.server.orphaned());
    assert_eq!(net.server.group(), set(&[C, d]));
    let starts: Vec<_> = net
        .server
        .log()
        .iter()
        .filter(|s| s.row.starts_group())
        .map(|s| s.row.sender)
        .collect();
    assert_eq!(
        starts.len(),
        2,
        "the first group and the new one: {starts:?}"
    );
    for device in [C, d] {
        let node = &net.nodes[&device];
        assert!(
            node.stops.is_empty(),
            "{device:?} stopped: {:?}",
            node.stops
        );
        assert_eq!(
            node.conversation.state().view().membership(),
            Membership::Member
        );
        assert!(node.shown.iter().all(|s| s.text != b"m1"), "no old message");
    }
    let shown_by_d: Vec<&[u8]> = net.nodes[&d]
        .shown
        .iter()
        .map(|s| s.text.as_slice())
        .collect();
    let sent_by_c = net.nodes[&C]
        .sent
        .iter()
        .any(|(_, id)| *id == ClientMessageId(20));
    assert!(sent_by_c, "C's message is in the log");
    assert_eq!(shown_by_d, vec![&b"after the restart"[..]]);
}

/// The server gives A's old first commit again, at a new position, to B:
/// B is a member in the roster, so the server cannot have taken it. B stops
/// (R2), and does not leave its group.
// req: MEM-09
#[test]
fn an_old_first_commit_given_again_stops_a_member() {
    let net = pair();
    let node = &net.nodes[&B];
    let mut conversation = node.conversation.clone();
    let row = ServerRow {
        position: LogPosition::new(net.server.log().len() as u64),
        epoch: Epoch::new(0),
        sender: A,
        id: ClientMessageId(98),
        bytes: net.bytes[&0].clone(),
    };
    let outputs = node.device.step(&mut conversation, 0, Event::Row(row));
    assert_eq!(outputs, vec![Output::Stopped(Report::BadCommit)]);
}

#[test]
fn the_size_of_a_message_tells_only_a_range_of_text_lengths() {
    use famichat_mls_core::execute::PADDING_BYTES;
    let mut net = pair();
    let mut size_of = |id: u128, text: &[u8]| {
        net.send(A, ClientMessageId(id), text);
        net.settle(20);
        let position = net.server.log().len() as u64 - 1;
        net.bytes[&position].len()
    };
    let short = size_of(2, b"hi");
    let longer = size_of(3, &[b'x'; 150]);
    let past_one_block = size_of(4, &[b'x'; PADDING_BYTES + 10]);
    assert_eq!(short, longer, "texts of 2 and 150 bytes look the same");
    assert!(
        past_one_block >= short + PADDING_BYTES,
        "a text past one block takes one more block"
    );
}

// req: SEC-06
#[test]
fn a_conversation_reads_back_from_its_saved_form() {
    use famichat_mls_core::execute::Conversation;
    let mut net = pair();
    // A pending commit and an unsent text are part of the saved form.
    net.send(B, ClientMessageId(7), b"not yet sent");
    let mut checked = 0;
    for node in net.nodes.values() {
        let saved = node.conversation.to_saved();
        assert_eq!(
            Conversation::from_saved(&saved).as_ref(),
            Some(&node.conversation)
        );
        for len in 0..saved.len() {
            assert_eq!(Conversation::from_saved(&saved[..len]), None);
        }
        for at in 0..saved.len() {
            let mut changed = saved.clone();
            changed[at] ^= 0x80;
            if let Some(other) = Conversation::from_saved(&changed) {
                assert_eq!(other.to_saved(), changed, "one form per conversation");
            }
        }
        checked += 1;
    }
    assert_eq!(checked, 2);
}
