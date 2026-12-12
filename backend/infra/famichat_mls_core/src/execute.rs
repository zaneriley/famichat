//! The execute part of the client core.
//!
//! `decide` says what to do. This part does it with OpenMLS: it opens the
//! bytes of a log row, makes and applies commits, encrypts and decrypts. It
//! has no input or output of its own, no clock and no random source of its
//! own. The host gives one event and the time. The core gives back what the
//! host must send, fetch or show.
//!
//! The host saves the conversation and the store of the provider together,
//! and only then carries out the outputs. A stop between the two steps loses
//! nothing: the unsent messages and the pending commit are in the saved state.
//!
//! The rules of this part:
//!
//! - The core opens the bytes of a row only when `decide` reads that row
//!   (`View::reads_row`). Each fact that `decide` gets about a row comes from
//!   the MLS message, not from the server: the sender, the epoch, the kind,
//!   and the devices that a commit adds and removes.
//! - A device id is the identity of the MLS credential: 16 bytes, big-endian.
//! - Its own commit is applied only when the log shows it (OpenMLS reports
//!   `OwnPendingCommit`, by the confirmation tag).
//! - A row that OpenMLS refuses stops the conversation (`Input::Refused`).

#![deny(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing
)]

use std::collections::BTreeMap;

use openmls::prelude::{HashType, OpenMlsCrypto};
use openmls::{
    group::{LeafNodeLifetimePolicy, StagedCommit},
    prelude::{
        tls_codec::{Deserialize as _, Serialize as _},
        BasicCredential, Capabilities, Ciphersuite, ContentType, Credential, CredentialType,
        CredentialWithKey, ExtensionType, GroupId, KeyPackage, KeyPackageIn, LeafNodeIndex,
        Lifetime, MlsGroup, MlsGroupCreateConfig, MlsGroupJoinConfig, MlsMessageBodyIn,
        MlsMessageIn, MlsMessageOut, OpenMlsProvider, ProcessedMessageContent, Proposal,
        ProtocolVersion, StagedWelcome, WireFormatPolicy, MIXED_PLAINTEXT_WIRE_FORMAT_POLICY,
    },
};
use openmls_basic_credential::SignatureKeyPair;

use crate::decide::{
    self, ClientMessageId, DeviceId, DeviceSet, Effect, Epoch, Input, LogPosition, LogRow,
    Membership, Report, Roster, RowKind, State,
};

/// The one cipher suite of Famichat: hybrid post-quantum key exchange
/// (ML-KEM-768 + X25519, X-Wing), AES-128-GCM, SHA-256, Ed25519 signatures.
/// Z chose it on 2026-12-03 (ADR 013 note). OpenMLS 0.10.0-rc.1 gives it the
/// draft codepoint 0x004F; the IANA value will differ, so the published RFC
/// means one move of every group to a new one.
///
/// The server checks the same suite (`famichat_mls_validator::check`), and
/// the Elixir code reads it from there. A test proves that the two agree:
/// the golden KeyPackage of `examples/golden_messages.rs` passes the server
/// check (`key_packages_test.exs`).
pub const CIPHERSUITE: Ciphersuite = Ciphersuite::MLS_128_MLKEM768X25519_AES128GCM_SHA256_Ed25519;

/// How long a KeyPackage or a leaf is valid after the device makes it:
/// 84 days, the OpenMLS default.
pub const LIFETIME_SECS: u64 = 60 * 60 * 24 * 28 * 3;

/// A lifetime starts one hour before the device makes it, so that a reader
/// whose clock is a little behind accepts it. This is the OpenMLS default.
pub const LIFETIME_MARGIN_SECS: u64 = 60 * 60;

/// Each application message is padded to a multiple of this many bytes, so
/// that its size tells the server only a range of text lengths. A short text
/// message fits in one block.
pub const PADDING_BYTES: usize = 256;

/// Commits are public MLS messages, so that the server can check them later.
/// Application messages are always private MLS messages.
const WIRE_FORMAT_POLICY: WireFormatPolicy = MIXED_PLAINTEXT_WIRE_FORMAT_POLICY;

/// One event from the host.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    /// The person makes a new conversation on this device.
    NewConversation,
    /// A row of the conversation log, as the server gives it.
    Row(ServerRow),
    /// A row that the server wrote, such as "a person joined" (log kind
    /// `system`). It has no MLS bytes. The client moves past it, but for the
    /// row of event `closed` (CNV-11): there the client stops and posts
    /// nothing more.
    SystemRow {
        /// The position of the row in the log.
        position: LogPosition,
        /// True for the row of event `closed`.
        closes: bool,
    },
    /// A row that the server erased (log kind `tombstone`, MSG-09). It has
    /// no MLS bytes. The client moves past it; the id is the client message
    /// id that the row kept.
    Tombstone {
        /// The position of the row in the log.
        position: LogPosition,
        /// The client message id that the row kept.
        id: ClientMessageId,
    },
    /// The server answered `stale` to a post, with the roster.
    Stale {
        epoch: Epoch,
        roster: Roster,
        version: RosterVersion,
    },
    /// The roster, read from the server.
    Roster {
        roster: Roster,
        version: RosterVersion,
    },
    /// The person sends a message. A retry by the host uses the same id.
    Send { id: ClientMessageId, text: Vec<u8> },
    /// A definitive refusal of one application message, never a timeout.
    Rejected(ClientMessageId),
    /// The random wait before closing a gap is over.
    WaitElapsed,
    /// The KeyPackages that the server gave, with the device that each is for.
    KeyPackages(Vec<(DeviceId, Vec<u8>)>),
    /// A Welcome for this device. `position` is the commit row that made it.
    Welcome {
        position: LogPosition,
        bytes: Vec<u8>,
    },
    /// A timer tick or a restart.
    Retry,
}

/// The version of a roster. The server makes it larger at each change of
/// the roster. The core keeps the largest version it saw and ignores an
/// older roster, which can come late: with an old roster, a client would
/// remove devices that are active.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct RosterVersion(pub u64);

/// One row of the conversation log, as the server gives it. The core trusts
/// only the position and the client message id. It reads all other facts
/// from the MLS message.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServerRow {
    pub position: LogPosition,
    pub epoch: Epoch,
    pub sender: DeviceId,
    pub id: ClientMessageId,
    pub bytes: Vec<u8>,
}

/// One thing for the host to do, in order.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Output {
    /// Post an application message row.
    PostMessage {
        id: ClientMessageId,
        epoch: Epoch,
        bytes: Vec<u8>,
    },
    /// Post a commit row. The Welcome is for the added devices. The first
    /// commit of a group (epoch 0) also carries the GroupInfo of epoch 0,
    /// with the ratchet tree, from which the server starts its public state.
    PostCommit {
        id: ClientMessageId,
        epoch: Epoch,
        bytes: Vec<u8>,
        welcome: Option<Vec<u8>>,
        /// The GroupInfo of epoch 0, for the first commit only.
        group_info: Option<Vec<u8>>,
        adds: DeviceSet,
        removes: DeviceSet,
    },
    /// Claim one KeyPackage for each device, then give `Event::KeyPackages`.
    ClaimKeyPackages(DeviceSet),
    /// Wait a short random time, then give `Event::WaitElapsed`.
    StartWait,
    /// Read the log from this position.
    FetchLog {
        from: LogPosition,
    },
    FetchRoster,
    FetchWelcome,
    /// Show the text of a message of another device.
    Show {
        position: LogPosition,
        sender: DeviceId,
        /// The client message id of the row, which later events name.
        id: ClientMessageId,
        text: Vec<u8>,
    },
    /// A message of this device is in the log.
    Sent {
        position: LogPosition,
        id: ClientMessageId,
    },
    /// A Welcome could not be used. The device stays outside the group.
    WelcomeRefused,
    /// The conversation stopped. The person must be told.
    Stopped(Report),
}

impl Output {
    /// True for an output that the host saves with the state, in the same
    /// transaction: what the person sees. The host carries out each other
    /// output after the save, and a stop between the two loses nothing.
    pub fn is_local(&self) -> bool {
        matches!(
            self,
            Output::Show { .. } | Output::Sent { .. } | Output::WelcomeRefused | Output::Stopped(_)
        )
    }
}

/// The saved state of one conversation on one device, beside the store of
/// the provider. The host saves both in one transaction.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Conversation {
    pub(crate) group_id: Vec<u8>,
    pub(crate) state: State,
    /// The pending commit as it was posted, for a retry.
    pub(crate) posted_commit: Option<PostedCommit>,
    /// The text of each unsent message.
    pub(crate) texts: BTreeMap<ClientMessageId, Vec<u8>>,
    /// The version of the newest roster that `decide` got.
    pub(crate) roster_version: RosterVersion,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct PostedCommit {
    pub(crate) id: ClientMessageId,
    pub(crate) bytes: Vec<u8>,
    pub(crate) welcome: Option<Vec<u8>>,
    pub(crate) group_info: Option<Vec<u8>>,
    pub(crate) adds: DeviceSet,
    pub(crate) removes: DeviceSet,
}

impl Conversation {
    pub fn state(&self) -> &State {
        &self.state
    }

    pub fn group_id(&self) -> &[u8] {
        &self.group_id
    }
}

/// An error of the device outside a conversation step.
#[derive(Debug)]
pub enum DeviceError {
    Crypto(String),
    Storage(String),
    KeyPackage(String),
}

/// What one step keeps between opening the input and carrying out the
/// effects. Nothing of it is saved.
#[derive(Default)]
struct Held {
    group: Option<MlsGroup>,
    staged_commit: Option<StagedCommit>,
    welcome: Option<StagedWelcome>,
    text: Option<(DeviceId, ClientMessageId, Vec<u8>)>,
    own_message: Option<ClientMessageId>,
    key_packages: BTreeMap<DeviceId, KeyPackage>,
}

/// The client core of one device.
pub struct Device<P: OpenMlsProvider> {
    provider: P,
    me: DeviceId,
    signer: SignatureKeyPair,
    credential: CredentialWithKey,
}

/// The identity bytes of a device in its credential.
pub fn identity_of(device: DeviceId) -> Vec<u8> {
    device.0.to_be_bytes().to_vec()
}

/// The device id in a credential, if it is a basic credential of 16 bytes.
pub fn device_of(credential: &Credential) -> Option<DeviceId> {
    let basic = BasicCredential::try_from(credential.clone()).ok()?;
    let bytes: [u8; 16] = basic.identity().try_into().ok()?;
    Some(DeviceId(u128::from_be_bytes(bytes)))
}

fn capabilities() -> Capabilities {
    Capabilities::builder()
        .ciphersuites(vec![CIPHERSUITE])
        .credentials(vec![CredentialType::Basic])
        .extensions(vec![ExtensionType::LastResort])
        .build()
}

fn join_config() -> MlsGroupJoinConfig {
    MlsGroupJoinConfig::builder()
        .wire_format_policy(WIRE_FORMAT_POLICY)
        .padding_size(PADDING_BYTES)
        .use_ratchet_tree_extension(true)
        .build()
}

fn lifetime(now: u64) -> Lifetime {
    Lifetime::init(
        now.saturating_sub(LIFETIME_MARGIN_SECS),
        now.saturating_add(LIFETIME_SECS),
    )
}

/// The KeyPackage in an MLSMessage of wire format `mls_key_package`.
pub fn key_package_in(bytes: &[u8]) -> Option<KeyPackageIn> {
    match MlsMessageIn::tls_deserialize_exact(bytes).ok()?.extract() {
        MlsMessageBodyIn::KeyPackage(key_package) => Some(key_package),
        _ => None,
    }
}

fn local<E: std::fmt::Debug>(_: E) -> Report {
    Report::LocalError
}

fn serialize(message: &MlsMessageOut) -> Result<Vec<u8>, Report> {
    message.tls_serialize_detached().map_err(local)
}

impl<P: OpenMlsProvider> Device<P> {
    /// A new device with a new signature key. The key is saved in the store.
    pub fn new(provider: P, me: DeviceId) -> Result<Self, DeviceError> {
        let signer =
            SignatureKeyPair::generate(provider.crypto(), CIPHERSUITE.signature_algorithm())
                .map_err(|e| DeviceError::Crypto(format!("{e:?}")))?;
        signer
            .store(provider.storage())
            .map_err(|e| DeviceError::Storage(format!("{e:?}")))?;
        Ok(Self::with_signer(provider, me, signer))
    }

    /// A device from its store, after a restart.
    pub fn load(provider: P, me: DeviceId, signature_key: &[u8]) -> Result<Self, DeviceError> {
        let signer = SignatureKeyPair::read(
            provider.storage(),
            signature_key,
            CIPHERSUITE.signature_algorithm(),
        )
        .ok_or_else(|| DeviceError::Storage("no signature key in the store".to_owned()))?;
        Ok(Self::with_signer(provider, me, signer))
    }

    fn with_signer(provider: P, me: DeviceId, signer: SignatureKeyPair) -> Self {
        let credential = CredentialWithKey {
            credential: BasicCredential::new(identity_of(me)).into(),
            signature_key: signer.public().into(),
        };
        Self {
            provider,
            me,
            signer,
            credential,
        }
    }

    pub fn me(&self) -> DeviceId {
        self.me
    }

    pub fn provider(&self) -> &P {
        &self.provider
    }

    pub fn signature_key(&self) -> &[u8] {
        self.signer.public()
    }

    pub(crate) fn sign_approval(&self, statement: &[u8]) -> Option<Vec<u8>> {
        use openmls_traits::signatures::Signer as _;
        self.signer.sign(statement).ok()
    }

    /// The actual recipients, including the leaves a pending commit will
    /// introduce. Never infer these keys from the server's claim response.
    pub(crate) fn recipient_keys(
        &self,
        conversation: &Conversation,
    ) -> Result<Vec<(DeviceId, Vec<u8>)>, Report> {
        let Some(group) = self.load_group(conversation)? else {
            return Ok(Vec::new());
        };
        let mut keys = Vec::new();
        for member in group.members() {
            let id = device_of(&member.credential).ok_or(Report::BadCommit)?;
            keys.push((id, member.signature_key));
        }
        if let Some(commit) = group.pending_commit() {
            for queued in commit.queued_proposals() {
                if let Proposal::Add(add) = queued.proposal() {
                    let leaf = add.key_package().leaf_node();
                    let id = device_of(leaf.credential()).ok_or(Report::BadCommit)?;
                    keys.push((id, leaf.signature_key().as_slice().to_vec()));
                }
            }
        }
        Ok(keys)
    }

    /// Makes one KeyPackage and saves its private keys. The bytes are what
    /// the device uploads.
    pub fn key_package(&self, now: u64, last_resort: bool) -> Result<Vec<u8>, DeviceError> {
        let mut builder = KeyPackage::builder()
            .key_package_lifetime(lifetime(now))
            .leaf_node_capabilities(capabilities());
        if last_resort {
            builder = builder.mark_as_last_resort();
        }
        let bundle = builder
            .build(
                CIPHERSUITE,
                &self.provider,
                &self.signer,
                self.credential.clone(),
            )
            .map_err(|e| DeviceError::KeyPackage(format!("{e:?}")))?;
        // An MLSMessage of wire format `mls_key_package` (RFC 9420,
        // section 6): the form the server takes and gives back.
        MlsMessageOut::from(bundle.key_package().clone())
            .tls_serialize_detached()
            .map_err(|e| DeviceError::KeyPackage(format!("{e:?}")))
    }

    /// The saved state of a conversation that this device has not seen.
    /// The conversation id is the MLS group id.
    pub fn open(&self, conversation_id: &[u8]) -> Conversation {
        Conversation {
            group_id: conversation_id.to_vec(),
            state: State::new(self.me),
            posted_commit: None,
            texts: BTreeMap::new(),
            roster_version: RosterVersion::default(),
        }
    }

    /// Takes one step of a conversation. `now` is the time in seconds since
    /// the Unix epoch, for each lifetime check.
    pub fn step(&self, conversation: &mut Conversation, now: u64, event: Event) -> Vec<Output> {
        let mut outputs = Vec::new();
        let mut held = Held::default();
        let input = match self.open_event(conversation, now, event, &mut held, &mut outputs) {
            Ok(Some(input)) => input,
            Ok(None) => return outputs,
            Err(report) => Input::Refused(report),
        };
        let read_before = conversation.state.view().next();
        let (state, effects) = decide::decide(&conversation.state, input);
        conversation.state = state;
        if let Some(id) = held.own_message {
            if conversation.state.view().next() != read_before {
                outputs.push(Output::Sent {
                    position: read_before,
                    id,
                });
            }
        }
        for effect in effects {
            if let Err(report) = self.carry_out(conversation, now, effect, &mut held, &mut outputs)
            {
                let (state, effects) = decide::decide(&conversation.state, Input::Refused(report));
                conversation.state = state;
                for effect in effects {
                    if let Effect::StopAndReport(report) = effect {
                        outputs.push(Output::Stopped(report));
                    }
                }
                break;
            }
        }
        let unsent = conversation.state.view().unsent();
        conversation
            .texts
            .retain(|id, _| unsent.iter().any(|u| u.id == *id));
        outputs
    }

    fn lifetime_policy(now: u64) -> LeafNodeLifetimePolicy {
        LeafNodeLifetimePolicy::VerifyAt(now)
    }

    /// Deletes the stored group of this conversation, if there is one.
    fn delete_group(&self, conversation: &Conversation) -> Result<(), Report> {
        if let Some(mut old) = self.load_group(conversation)? {
            old.delete(self.provider.storage()).map_err(local)?;
        }
        Ok(())
    }

    fn load_group(&self, conversation: &Conversation) -> Result<Option<MlsGroup>, Report> {
        MlsGroup::load(
            self.provider.storage(),
            &GroupId::from_slice(&conversation.group_id),
        )
        .map_err(local)
    }

    /// The group of this step, loaded from the store the first time.
    fn group<'h>(
        &self,
        conversation: &Conversation,
        held: &'h mut Held,
    ) -> Result<&'h mut MlsGroup, Report> {
        if held.group.is_none() {
            held.group = self.load_group(conversation)?;
        }
        held.group.as_mut().ok_or(Report::LocalError)
    }

    /// Turns a host event into the input of `decide`. `None` means that
    /// `decide` has nothing to do.
    fn open_event(
        &self,
        conversation: &mut Conversation,
        now: u64,
        event: Event,
        held: &mut Held,
        outputs: &mut Vec<Output>,
    ) -> Result<Option<Input>, Report> {
        let input = match event {
            Event::NewConversation => Input::NewConversation,
            Event::Row(row) => self.open_row(conversation, now, row, held)?,
            Event::SystemRow { position, closes } => Input::Row(if closes {
                LogRow::close(position)
            } else {
                LogRow::system(position)
            }),
            Event::Tombstone { position, id } => Input::Row(LogRow::tombstone(position, id)),
            Event::Stale {
                epoch,
                roster,
                version,
            } => {
                let roster = match Self::newer_roster(conversation, roster, version) {
                    Some(roster) => roster,
                    None => {
                        let view = conversation.state.view();
                        // An older roster: keep the newest one. Whether
                        // the group is orphaned is not known from it.
                        Roster {
                            devices: view.roster().clone(),
                            own_person: view.own_person().clone(),
                            orphaned: None,
                        }
                    }
                };
                Input::Stale { epoch, roster }
            }
            Event::Roster { roster, version } => {
                match Self::newer_roster(conversation, roster, version) {
                    Some(roster) => Input::Roster(roster),
                    None => return Ok(None),
                }
            }
            Event::Rejected(id) => Input::Rejected(id),
            Event::Send { id, text } => {
                conversation.texts.entry(id).or_insert(text);
                Input::Send(id)
            }
            Event::WaitElapsed => Input::WaitElapsed,
            Event::KeyPackages(given) => {
                Input::KeyPackages(self.open_key_packages(now, given, held))
            }
            Event::Welcome { position, bytes } => {
                if conversation.state.view().membership() != Membership::Outside {
                    return Ok(None);
                }
                match self.open_welcome(conversation, now, &bytes) {
                    Some((welcome, epoch, members)) => {
                        held.welcome = Some(welcome);
                        Input::Welcome {
                            position,
                            epoch,
                            members,
                        }
                    }
                    None => {
                        outputs.push(Output::WelcomeRefused);
                        return Ok(None);
                    }
                }
            }
            Event::Retry => Input::Retry,
        };
        Ok(Some(input))
    }

    /// The roster, if it is not older than the newest roster seen.
    fn newer_roster(
        conversation: &mut Conversation,
        roster: Roster,
        version: RosterVersion,
    ) -> Option<Roster> {
        if version < conversation.roster_version {
            return None;
        }
        conversation.roster_version = version;
        Some(roster)
    }

    /// Opens the bytes of the row that `decide` reads next. Any other row is
    /// given with its position only: `decide` does not read its content.
    fn open_row(
        &self,
        conversation: &Conversation,
        now: u64,
        row: ServerRow,
        held: &mut Held,
    ) -> Result<Input, Report> {
        if !conversation.state.view().reads_row(row.position) {
            // `decide` reads only the sender, the id and the kind of this
            // row. A commit is a public MLS message, so its kind is in the
            // clear. `decide` does not read the devices of the commit here.
            let commit = MlsMessageIn::tls_deserialize_exact(&row.bytes)
                .ok()
                .and_then(|m| m.try_into_protocol_message().ok())
                .is_some_and(|m| m.content_type() == ContentType::Commit);
            let kind = if commit {
                RowKind::Commit {
                    adds: DeviceSet::new(),
                    removes: DeviceSet::new(),
                }
            } else {
                RowKind::Message
            };
            return Ok(Input::Row(LogRow {
                position: row.position,
                epoch: row.epoch,
                sender: row.sender,
                id: row.id,
                kind,
            }));
        }
        let message = MlsMessageIn::tls_deserialize_exact(&row.bytes)
            .map_err(|_| Report::BadRow)?
            .try_into_protocol_message()
            .map_err(|_| Report::BadRow)?;
        let bad = match message.content_type() {
            ContentType::Commit => Report::BadCommit,
            _ => Report::BadRow,
        };
        // A commit for epoch 0 that this device did not post starts a new
        // group (R1, R2). This group cannot open it: it is signed in the
        // new group. `decide` reads only that it is a commit for epoch 0 of
        // another device; the Welcome of the new group is checked by MLS.
        let own_post = conversation
            .posted_commit
            .as_ref()
            .is_some_and(|posted| posted.bytes == row.bytes);
        if message.content_type() == ContentType::Commit
            && message.epoch().as_u64() == 0
            && !own_post
        {
            if row.sender == self.me {
                return Err(Report::BadCommit);
            }
            return Ok(Input::Row(LogRow {
                position: row.position,
                epoch: Epoch::new(0),
                sender: row.sender,
                id: row.id,
                kind: RowKind::Commit {
                    adds: DeviceSet::new(),
                    removes: DeviceSet::new(),
                },
            }));
        }
        let group = self.group(conversation, held)?;
        let processed = group
            .process_message_with_lifetime_policy(
                &self.provider,
                message,
                Self::lifetime_policy(now),
            )
            .map_err(|_| bad)?;
        let sender = device_of(processed.credential()).ok_or(bad)?;
        // The server and the MLS message must name the same sender.
        if sender != row.sender {
            return Err(bad);
        }
        let epoch = Epoch::new(processed.epoch().as_u64());
        let kind = match processed.into_content() {
            ProcessedMessageContent::ApplicationMessage(message) => {
                held.text = Some((sender, row.id, message.into_bytes()));
                RowKind::Message
            }
            ProcessedMessageContent::OwnPrivateMessage => {
                held.own_message = Some(row.id);
                RowKind::Message
            }
            ProcessedMessageContent::OwnPendingCommit => {
                let posted = conversation
                    .posted_commit
                    .as_ref()
                    .ok_or(Report::OwnCommitUnknown)?;
                RowKind::Commit {
                    adds: posted.adds.clone(),
                    removes: posted.removes.clone(),
                }
            }
            ProcessedMessageContent::StagedCommitMessage(staged) => {
                let (adds, removes) = commit_devices(group, &staged)?;
                held.staged_commit = Some(*staged);
                RowKind::Commit { adds, removes }
            }
            _ => return Err(Report::BadRow),
        };
        Ok(Input::Row(LogRow {
            position: row.position,
            epoch,
            sender,
            id: row.id,
            kind,
        }))
    }

    /// Keeps each KeyPackage that is valid now and whose credential names
    /// the device that the server says it is for.
    fn open_key_packages(
        &self,
        now: u64,
        given: Vec<(DeviceId, Vec<u8>)>,
        held: &mut Held,
    ) -> DeviceSet {
        for (device, bytes) in given {
            let Some(key_package) = key_package_in(&bytes) else {
                continue;
            };
            let Ok(key_package) = key_package.validate_with_lifetime_policy(
                self.provider.crypto(),
                ProtocolVersion::Mls10,
                Self::lifetime_policy(now),
            ) else {
                continue;
            };
            let names = device_of(key_package.leaf_node().credential());
            if names == Some(device) && key_package.ciphersuite() == CIPHERSUITE {
                held.key_packages.insert(device, key_package);
            }
        }
        held.key_packages.keys().copied().collect()
    }

    /// Stages a Welcome for this conversation. It gives the epoch and the
    /// members of the group after the commit.
    fn open_welcome(
        &self,
        conversation: &Conversation,
        now: u64,
        bytes: &[u8],
    ) -> Option<(StagedWelcome, Epoch, DeviceSet)> {
        let message = MlsMessageIn::tls_deserialize_exact(bytes).ok()?;
        let MlsMessageBodyIn::Welcome(welcome) = message.extract() else {
            return None;
        };
        // The Welcome of a new group (R1, R2) has the group id of the old
        // one; the old group is deleted when the client joins.
        let staged = StagedWelcome::build_from_welcome(&self.provider, &join_config(), welcome)
            .ok()?
            .replace_old_group()
            .leaf_node_lifetime_policy(Self::lifetime_policy(now))
            .build()
            .ok()?;
        if staged.group_context().group_id().as_slice() != conversation.group_id.as_slice() {
            return None;
        }
        let epoch = Epoch::new(staged.group_context().epoch().as_u64());
        let mut members = DeviceSet::new();
        for member in staged.members() {
            members.insert(device_of(&member.credential)?);
        }
        Some((staged, epoch, members))
    }

    fn carry_out(
        &self,
        conversation: &mut Conversation,
        now: u64,
        effect: Effect,
        held: &mut Held,
        outputs: &mut Vec<Output>,
    ) -> Result<(), Report> {
        match effect {
            Effect::CreateGroup => {
                // R3: a group that starts again has the same group id. The
                // state of the old group goes first.
                self.delete_group(conversation)?;
                let config = MlsGroupCreateConfig::builder()
                    .ciphersuite(CIPHERSUITE)
                    .wire_format_policy(WIRE_FORMAT_POLICY)
                    .padding_size(PADDING_BYTES)
                    .use_ratchet_tree_extension(true)
                    .lifetime(lifetime(now))
                    .capabilities(capabilities())
                    .build();
                let group = MlsGroup::new_with_group_id(
                    &self.provider,
                    &self.signer,
                    &config,
                    GroupId::from_slice(&conversation.group_id),
                    self.credential.clone(),
                )
                .map_err(local)?;
                held.group = Some(group);
            }
            Effect::MakeCommit { adds, removes } => {
                let posted = self.make_commit(conversation, now, &adds, &removes, held)?;
                conversation.posted_commit = Some(posted);
            }
            Effect::PostCommit { epoch } => {
                let posted = conversation
                    .posted_commit
                    .as_ref()
                    .ok_or(Report::LocalError)?;
                outputs.push(Output::PostCommit {
                    id: posted.id,
                    epoch,
                    bytes: posted.bytes.clone(),
                    welcome: posted.welcome.clone(),
                    group_info: posted.group_info.clone(),
                    adds: posted.adds.clone(),
                    removes: posted.removes.clone(),
                });
            }
            Effect::MergePendingCommit => {
                let group = self.group(conversation, held)?;
                group.merge_pending_commit(&self.provider).map_err(local)?;
                conversation.posted_commit = None;
            }
            Effect::ClearPendingCommit => {
                let group = self.group(conversation, held)?;
                group
                    .clear_pending_commit(self.provider.storage())
                    .map_err(local)?;
                conversation.posted_commit = None;
            }
            Effect::ApplyCommit { .. } => {
                let staged = held.staged_commit.take().ok_or(Report::LocalError)?;
                let group = self.group(conversation, held)?;
                group
                    .merge_staged_commit(&self.provider, staged)
                    .map_err(local)?;
            }
            Effect::EncryptAndPost { id, epoch } => {
                let text = conversation
                    .texts
                    .get(&id)
                    .ok_or(Report::LocalError)?
                    .clone();
                let group = self.group(conversation, held)?;
                let message = group
                    .create_message(&self.provider, &self.signer, &text)
                    .map_err(local)?;
                outputs.push(Output::PostMessage {
                    id,
                    epoch,
                    bytes: serialize(&message)?,
                });
            }
            Effect::Decrypt { position } => {
                let (sender, id, text) = held.text.take().ok_or(Report::LocalError)?;
                outputs.push(Output::Show {
                    position,
                    sender,
                    id,
                    text,
                });
            }
            Effect::JoinFromWelcome { .. } => {
                let welcome = held.welcome.take().ok_or(Report::LocalError)?;
                // R1, R2: the Welcome of a new group replaces the old group.
                self.delete_group(conversation)?;
                held.group = Some(welcome.into_group(&self.provider).map_err(local)?);
            }
            Effect::StartWait => outputs.push(Output::StartWait),
            Effect::ClaimKeyPackages(devices) => outputs.push(Output::ClaimKeyPackages(devices)),
            Effect::FetchLog { from } => outputs.push(Output::FetchLog { from }),
            Effect::FetchRoster => outputs.push(Output::FetchRoster),
            Effect::FetchWelcome => outputs.push(Output::FetchWelcome),
            Effect::StopAndReport(report) => outputs.push(Output::Stopped(report)),
        }
        Ok(())
    }

    /// Makes one commit that adds and removes these devices, and keeps it
    /// pending in the group.
    fn make_commit(
        &self,
        conversation: &Conversation,
        now: u64,
        adds: &DeviceSet,
        removes: &DeviceSet,
        held: &mut Held,
    ) -> Result<PostedCommit, Report> {
        let mut key_packages = Vec::new();
        for device in adds.iter() {
            key_packages.push(
                held.key_packages
                    .remove(&device)
                    .ok_or(Report::LocalError)?,
            );
        }
        let group = self.group(conversation, held)?;
        // The first commit of a group carries the GroupInfo of epoch 0.
        let group_info = if group.epoch().as_u64() == 0 {
            let info = group
                .export_group_info(self.provider.crypto(), &self.signer, true)
                .map_err(local)?;
            Some(serialize(&info)?)
        } else {
            None
        };
        let mut leaves = Vec::new();
        for device in removes.iter() {
            let leaf = group
                .members()
                .find(|m| device_of(&m.credential) == Some(device))
                .ok_or(Report::LocalError)?;
            leaves.push(LeafNodeIndex::new(leaf.index.u32()));
        }
        let bundle = group
            .commit_builder()
            .propose_adds(key_packages)
            .propose_removals(leaves)
            .force_self_update(true)
            .leaf_node_lifetime_policy(Self::lifetime_policy(now))
            .load_psks(self.provider.storage())
            .map_err(local)?
            .build(
                self.provider.rand(),
                self.provider.crypto(),
                &self.signer,
                |_| true,
            )
            .map_err(local)?
            .stage_commit(&self.provider)
            .map_err(local)?;
        let welcome = match bundle.to_welcome_msg() {
            Some(welcome) => Some(serialize(&welcome)?),
            None => None,
        };
        let bytes = serialize(&bundle.into_commit())?;
        let id = self.commit_id(&bytes)?;
        Ok(PostedCommit {
            id,
            bytes,
            welcome,
            group_info,
            adds: adds.clone(),
            removes: removes.clone(),
        })
    }

    /// The client message id of a commit: a UUID (version 8) made from a hash
    /// of its bytes. A retry posts the same bytes with the same id.
    fn commit_id(&self, bytes: &[u8]) -> Result<ClientMessageId, Report> {
        let digest = self
            .provider
            .crypto()
            .hash(HashType::Sha2_256, bytes)
            .map_err(local)?;
        let mut id: [u8; 16] = digest
            .get(..16)
            .and_then(|d| d.try_into().ok())
            .ok_or(Report::LocalError)?;
        if let (Some(version), Some(variant)) = (id.get(6).copied(), id.get(8).copied()) {
            id[6] = (version & 0x0f) | 0x80;
            id[8] = (variant & 0x3f) | 0x80;
        }
        Ok(ClientMessageId(u128::from_be_bytes(id)))
    }
}

/// The devices that a commit of another member adds and removes, read from
/// the commit. A commit that holds any other proposal is refused: an honest
/// Famichat client makes none.
fn commit_devices(
    group: &MlsGroup,
    staged: &StagedCommit,
) -> Result<(DeviceSet, DeviceSet), Report> {
    let mut adds = DeviceSet::new();
    let mut removes = DeviceSet::new();
    for queued in staged.queued_proposals() {
        match queued.proposal() {
            Proposal::Add(add) => {
                let device = device_of(add.key_package().leaf_node().credential())
                    .ok_or(Report::BadCommit)?;
                adds.insert(device);
            }
            Proposal::Remove(remove) => {
                let credential = group.member(remove.removed()).ok_or(Report::BadCommit)?;
                removes.insert(device_of(credential).ok_or(Report::BadCommit)?);
            }
            _ => return Err(Report::BadCommit),
        }
    }
    Ok((adds, removes))
}
