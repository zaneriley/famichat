//! `Net`: real client cores (`execute::Device` over a `SimProvider`) and the
//! model server, joined by a host loop that moves bytes.
//!
//! Each node has a queue of events. The host loop takes one event, gives it
//! to the core, saves the new state, and carries out the outputs: a post
//! goes to the model server, a fetch puts events on the queue of the node.
//! A new row goes to the queue of each active node, as the channel push of
//! the real server does.
//!
//! Faults, each from the seeded scheduler of the run:
//! - the next event is taken from a random place in the queue (reorder);
//! - an event is put on the queue two times (duplicate);
//! - an event is lost;
//! - the host stops after the core saved the state, before it carried out
//!   the outputs (lost outputs);
//! - the host stops before it saved the state: the node starts again from
//!   the last saved state, with a new random stream (restart).
//!
//! `settle` then runs without faults and gives `Retry` and the roster to
//! each node until nothing changes.

use std::collections::{BTreeMap, VecDeque};
use std::sync::Arc;

use famichat_mls_core::decide::{ClientMessageId, DeviceId, LogPosition, LogRow, Report, RowKind};
use famichat_mls_core::execute::{Conversation, Device, Event, Output, RosterVersion, ServerRow};
use openmls::prelude::{GroupId, MlsGroup, OpenMlsProvider as _};

use crate::model_server::{Answer, KeyPackageId, ModelServer, Post, UserId};
use crate::sim::{provider::StorageSnapshot, Recorder, SimClock, SimProvider, SimRng};

/// The id of the one conversation of a run. It is the MLS group id.
pub const CONVERSATION: [u8; 16] = *b"famichat-conv-01";

/// The chance of each fault, in parts of 1000.
#[derive(Clone, Copy, Debug, Default)]
pub struct Faults {
    pub reorder: u64,
    pub duplicate: u64,
    pub loss: u64,
    pub lost_outputs: u64,
    pub restart: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Shown {
    pub position: LogPosition,
    pub sender: DeviceId,
    pub text: Vec<u8>,
}

pub struct Node {
    pub device: Device<SimProvider>,
    pub conversation: Conversation,
    seed: u64,
    incarnation: u32,
    /// The last saved state: the store of the provider and the conversation.
    saved: (StorageSnapshot, Conversation),
    queue: VecDeque<Event>,
    pub shown: Vec<Shown>,
    pub sent: Vec<(LogPosition, ClientMessageId)>,
    pub stops: Vec<Report>,
    pub welcomes_refused: u32,
    pub restarts: u32,
}

impl Node {
    /// The OpenMLS group of the node, read from its store.
    pub fn group(&self) -> Option<MlsGroup> {
        MlsGroup::load(
            self.device.provider().storage(),
            &GroupId::from_slice(&CONVERSATION),
        )
        .expect("read the store")
    }
}

/// Counts of what a run did, for the report of a test.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Counts {
    pub steps: u64,
    pub reorders: u64,
    pub duplicates: u64,
    pub losses: u64,
    pub lost_outputs: u64,
    pub restarts: u64,
    pub stale: u64,
}

pub struct Net {
    pub server: ModelServer,
    pub nodes: BTreeMap<DeviceId, Node>,
    recorder: Arc<Recorder>,
    pub clock: SimClock,
    seed: u64,
    /// The bytes of each row, by position.
    pub bytes: BTreeMap<u64, Vec<u8>>,
    /// The Welcome of each commit row that has one, by position.
    welcomes: BTreeMap<u64, Vec<u8>>,
    key_packages: BTreeMap<KeyPackageId, Vec<u8>>,
    /// The text of each message that a node asked to send.
    pub texts: BTreeMap<(DeviceId, ClientMessageId), Vec<u8>>,
    pub counts: Counts,
    /// The roster version: one more at each enrolment and removal.
    roster_version: u64,
}

fn node_seed(run_seed: u64, device: DeviceId) -> u64 {
    run_seed
        .rotate_left(17)
        .wrapping_mul(0x9e37_79b9_7f4a_7c15)
        .wrapping_add(device.0 as u64)
}

impl Net {
    pub fn new(seed: u64) -> Self {
        Self {
            server: ModelServer::new(),
            nodes: BTreeMap::new(),
            recorder: Recorder::new(),
            clock: SimClock::new(),
            seed,
            bytes: BTreeMap::new(),
            welcomes: BTreeMap::new(),
            key_packages: BTreeMap::new(),
            texts: BTreeMap::new(),
            counts: Counts::default(),
            roster_version: 0,
        }
    }

    fn now(&self) -> u64 {
        self.clock.now_secs()
    }

    fn provider(&self, device: DeviceId, seed: u64, incarnation: u32) -> SimProvider {
        SimProvider::new(
            &format!("device-{}", device.0),
            seed,
            incarnation,
            self.recorder.clone(),
        )
    }

    /// Enrols a device: it makes `one_time` KeyPackages and a last-resort
    /// one, and uploads them. Each active node then reads the roster.
    pub fn enrol(&mut self, device: DeviceId, user: UserId, one_time: u8) {
        let seed = node_seed(self.seed, device);
        let core = Device::new(self.provider(device, seed, 0), device).expect("new device");
        let now = self.now();
        for n in 0..one_time {
            let bytes = core.key_package(now, false).expect("KeyPackage");
            self.key_packages
                .insert(KeyPackageId::OneTime(device, n), bytes);
        }
        let last = core.key_package(now, true).expect("last-resort KeyPackage");
        self.key_packages
            .insert(KeyPackageId::LastResort(device), last);
        self.server.enrol(device, user, one_time);
        let conversation = core.open(&CONVERSATION);
        let saved = (core.provider().snapshot_storage(), conversation.clone());
        self.nodes.insert(
            device,
            Node {
                device: core,
                conversation,
                seed,
                incarnation: 0,
                saved,
                queue: VecDeque::new(),
                shown: Vec::new(),
                sent: Vec::new(),
                stops: Vec::new(),
                welcomes_refused: 0,
                restarts: 0,
            },
        );
        self.roster_changed();
    }

    /// Removes a device. It leaves the roster and gets nothing more.
    pub fn remove(&mut self, device: DeviceId) {
        self.server.remove_device(device);
        if let Some(node) = self.nodes.get_mut(&device) {
            node.queue.clear();
        }
        self.roster_changed();
    }

    fn roster_changed(&mut self) {
        self.roster_version += 1;
        let active: Vec<DeviceId> = self.active();
        for device in active {
            let event = self.roster_event(device);
            self.push(device, event);
        }
    }

    /// The roster as the server gives it to one device, with its version.
    pub fn roster_event(&self, device: DeviceId) -> Event {
        Event::Roster {
            roster: self.server.roster_for(device),
            version: RosterVersion(self.roster_version),
        }
    }

    pub fn active(&self) -> Vec<DeviceId> {
        self.nodes
            .keys()
            .copied()
            .filter(|d| self.server.is_active(*d))
            .collect()
    }

    pub fn push(&mut self, device: DeviceId, event: Event) {
        if !self.server.is_active(device) {
            return;
        }
        if let Some(node) = self.nodes.get_mut(&device) {
            node.queue.push_back(event);
        }
    }

    pub fn send(&mut self, device: DeviceId, id: ClientMessageId, text: &[u8]) {
        self.texts.insert((device, id), text.to_vec());
        self.push(
            device,
            Event::Send {
                id,
                text: text.to_vec(),
            },
        );
    }

    pub fn recorder(&self) -> &Arc<Recorder> {
        &self.recorder
    }

    pub fn pending(&self) -> bool {
        self.nodes.values().any(|n| !n.queue.is_empty())
    }

    /// Runs until no queue has an event, with the faults of `faults`.
    pub fn run(&mut self, rng: &mut SimRng, faults: Faults, max_steps: u64) {
        let mut steps = 0;
        while self.pending() {
            steps += 1;
            assert!(
                steps <= max_steps,
                "the run did not end in {max_steps} steps"
            );
            let ready: Vec<DeviceId> = self
                .nodes
                .iter()
                .filter(|(_, n)| !n.queue.is_empty())
                .map(|(d, _)| *d)
                .collect();
            let device = ready[rng.index(ready.len())];
            self.step_node(device, rng, faults);
        }
    }

    fn step_node(&mut self, device: DeviceId, rng: &mut SimRng, faults: Faults) {
        let now = self.now();
        let node = self.nodes.get_mut(&device).expect("node");
        let at = if node.queue.len() > 1 && rng.chance(faults.reorder, 1000) {
            self.counts.reorders += 1;
            rng.index(node.queue.len())
        } else {
            0
        };
        let event = node.queue.remove(at).expect("event");
        // A send or a new conversation is the person's own action. The
        // message pane keeps it until the core saved it, so no fault loses it.
        let is_send = matches!(event, Event::Send { .. } | Event::NewConversation);
        if !is_send && rng.chance(faults.loss, 1000) {
            self.counts.losses += 1;
            return;
        }
        if rng.chance(faults.duplicate, 1000) {
            self.counts.duplicates += 1;
            node.queue.push_back(event.clone());
        }
        self.counts.steps += 1;
        let outputs = node.device.step(&mut node.conversation, now, event.clone());
        if std::env::var("CORE_GATE_TRACE").is_ok_and(|t| t == format!("{}", device.0)) {
            let short = match &event {
                Event::Row(r) => format!("Row {:?}", r.position),
                Event::KeyPackages(k) => format!("KeyPackages {}", k.len()),
                Event::Welcome { position, .. } => format!("Welcome {position:?}"),
                other => format!("{other:?}"),
            };
            let outs: Vec<String> = outputs
                .iter()
                .map(|o| match o {
                    Output::PostCommit {
                        epoch,
                        adds,
                        removes,
                        ..
                    } => {
                        format!("PostCommit {epoch:?} +{adds:?} -{removes:?}")
                    }
                    Output::PostMessage { id, epoch, .. } => {
                        format!("PostMessage {id:?} {epoch:?}")
                    }
                    other => format!("{other:?}"),
                })
                .collect();
            eprintln!(
                "T {short}\n   -> {outs:?}\n   view {:?}",
                node.conversation.state().view()
            );
        }
        if rng.chance(faults.restart, 1000) {
            // The host stopped before it saved: start again from the last
            // saved state, with a new random stream.
            self.counts.restarts += 1;
            node.restarts += 1;
            node.incarnation += 1;
            let (storage, conversation) = node.saved.clone();
            let provider = SimProvider::with_storage(
                &format!("device-{}", device.0),
                node.seed,
                node.incarnation,
                self.recorder.clone(),
                &storage,
            );
            let key = node.device.signature_key().to_vec();
            node.device = Device::load(provider, device, &key).expect("load device");
            node.conversation = conversation;
            if is_send {
                node.queue.push_front(event);
            }
            node.queue.push_back(Event::Retry);
            return;
        }
        node.saved = (
            node.device.provider().snapshot_storage(),
            node.conversation.clone(),
        );
        // Show, Sent, Stopped and WelcomeRefused are saved with the state.
        // Only the outputs that go to the server come after the save.
        let (local, remote): (Vec<Output>, Vec<Output>) =
            outputs.into_iter().partition(Output::is_local);
        for output in local {
            self.carry_out(device, output);
        }
        if rng.chance(faults.lost_outputs, 1000) {
            self.counts.lost_outputs += 1;
            return;
        }
        for output in remote {
            self.carry_out(device, output);
        }
    }

    fn carry_out(&mut self, device: DeviceId, output: Output) {
        match output {
            Output::PostMessage { id, epoch, bytes } => {
                let post = Post {
                    sender: device,
                    id,
                    epoch,
                    kind: RowKind::Message,
                    key_packages: Vec::new(),
                };
                self.post(device, post, bytes, None);
            }
            Output::PostCommit {
                id,
                epoch,
                bytes,
                welcome,
                group_info,
                adds,
                removes,
            } => {
                // The Elixir server (S3) needs the GroupInfo of epoch 0 with
                // the first commit of a group, and reads it nowhere else.
                assert_eq!(
                    group_info.is_some(),
                    epoch.get() == 0,
                    "the first commit, and only it, carries the GroupInfo"
                );
                if let Some(info) = &group_info {
                    assert_eq!(group_info_epoch(info), 0, "the GroupInfo is of epoch 0");
                }
                let post = Post {
                    sender: device,
                    id,
                    epoch,
                    kind: RowKind::Commit { adds, removes },
                    key_packages: Vec::new(),
                };
                self.post(device, post, bytes, welcome);
            }
            Output::ClaimKeyPackages(devices) => {
                let given = self.server.claim(device, &devices);
                let given = given
                    .into_iter()
                    .map(|id| {
                        let for_device = match id {
                            KeyPackageId::OneTime(d, _) | KeyPackageId::LastResort(d) => d,
                        };
                        (for_device, self.key_packages[&id].clone())
                    })
                    .collect();
                self.push(device, Event::KeyPackages(given));
            }
            Output::StartWait => self.push(device, Event::WaitElapsed),
            Output::FetchLog { from } => {
                for position in from.get()..self.server.log().len() as u64 {
                    let event = self.log_entry(position);
                    self.push(device, event);
                }
            }
            Output::FetchRoster => {
                let event = self.roster_event(device);
                self.push(device, event);
            }
            Output::FetchWelcome => {
                for welcome in self.server.welcomes(device) {
                    let bytes = self.welcomes[&welcome.position.get()].clone();
                    self.push(
                        device,
                        Event::Welcome {
                            position: welcome.position,
                            bytes,
                        },
                    );
                }
            }
            Output::Show {
                position,
                sender,
                text,
                ..
            } => {
                let node = self.nodes.get_mut(&device).expect("node");
                node.shown.push(Shown {
                    position,
                    sender,
                    text,
                });
            }
            Output::Sent { position, id } => {
                let node = self.nodes.get_mut(&device).expect("node");
                node.sent.push((position, id));
            }
            Output::WelcomeRefused => {
                self.nodes.get_mut(&device).expect("node").welcomes_refused += 1;
            }
            Output::Stopped(report) => {
                self.nodes
                    .get_mut(&device)
                    .expect("node")
                    .stops
                    .push(report);
            }
        }
    }

    /// The server writes a system row, such as "a person joined", and
    /// pushes its position to each active node.
    pub fn write_system_row(&mut self) {
        let row = self.server.write_system_row();
        self.push_system_row(row);
    }

    /// An admin closes the group (CNV-11): the server writes the close row
    /// and pushes it to each active node.
    #[allow(dead_code, reason = "only execute_cases closes a group")]
    pub fn close(&mut self) {
        let row = self.server.close();
        self.push_system_row(row);
    }

    fn push_system_row(&mut self, row: LogRow) {
        let event = system_event(&row).expect("a system row");
        for node in self.active() {
            self.push(node, event.clone());
        }
    }

    /// The row at this position, as the host gives it to the core.
    pub fn log_entry(&self, position: u64) -> Event {
        let stored = &self.server.log()[position as usize];
        system_event(&stored.row).unwrap_or_else(|| Event::Row(self.row(position)))
    }

    pub fn row(&self, position: u64) -> ServerRow {
        let stored = &self.server.log()[position as usize];
        ServerRow {
            position: stored.row.position,
            epoch: stored.row.epoch,
            sender: stored.row.sender,
            id: stored.row.id,
            bytes: self.bytes[&position].clone(),
        }
    }

    fn post(&mut self, device: DeviceId, post: Post, bytes: Vec<u8>, welcome: Option<Vec<u8>>) {
        match self.server.post(post) {
            Answer::Stored { row, new } => {
                let position = row.position.get();
                if new {
                    self.bytes.insert(position, bytes);
                    if let Some(welcome) = welcome {
                        self.welcomes.insert(position, welcome);
                    }
                    // The channel push: each active node gets the new row.
                    for node in self.active() {
                        let row = self.row(position);
                        self.push(node, Event::Row(row));
                    }
                } else {
                    let row = self.row(position);
                    self.push(device, Event::Row(row));
                }
            }
            Answer::Stale { epoch, .. } => {
                self.counts.stale += 1;
                let roster = self.server.roster_for(device);
                let version = RosterVersion(self.roster_version);
                self.push(
                    device,
                    Event::Stale {
                        epoch,
                        roster,
                        version,
                    },
                );
            }
            // The host reads the log and finds the close row.
            Answer::NotAllowed | Answer::Closed => {}
        }
    }

    /// Runs with no fault, and gives `Retry` and the roster to each active
    /// node, until a round changes nothing. Returns the number of rounds.
    pub fn settle(&mut self, max_rounds: u32) -> u32 {
        let mut rng = SimRng::from_seed(self.seed ^ 0x005e_771e);
        for round in 1..=max_rounds {
            self.run(&mut rng, Faults::default(), 100_000);
            let before: Vec<Conversation> = self
                .nodes
                .values()
                .map(|n| n.conversation.clone())
                .collect();
            let log_before = self.server.log().len();
            for device in self.active() {
                self.push(device, Event::Retry);
                let event = self.roster_event(device);
                self.push(device, event);
            }
            self.run(&mut rng, Faults::default(), 100_000);
            let after: Vec<Conversation> = self
                .nodes
                .values()
                .map(|n| n.conversation.clone())
                .collect();
            if before == after && log_before == self.server.log().len() {
                return round;
            }
        }
        panic!("the run did not settle in {max_rounds} rounds");
    }
}

/// The event for a row with no MLS bytes (a system row or a tombstone), as
/// the host gives it.
fn system_event(row: &LogRow) -> Option<Event> {
    match row.kind {
        RowKind::System { closes } => Some(Event::SystemRow {
            position: row.position,
            closes,
        }),
        RowKind::Tombstone => Some(Event::Tombstone {
            position: row.position,
            id: row.id,
        }),
        _ => None,
    }
}

/// The epoch of a GroupInfo message. It must have the ratchet tree, which
/// the server needs to start its public state.
fn group_info_epoch(bytes: &[u8]) -> u64 {
    use openmls::prelude::{tls_codec::Deserialize as _, MlsMessageBodyIn, MlsMessageIn};
    let message = MlsMessageIn::tls_deserialize_exact(bytes).expect("a GroupInfo message");
    let MlsMessageBodyIn::GroupInfo(info) = message.extract() else {
        panic!("not a GroupInfo");
    };
    assert!(
        info.extensions().ratchet_tree().is_some(),
        "the GroupInfo carries the ratchet tree"
    );
    info.epoch().as_u64()
}
