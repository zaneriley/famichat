//! `TestDevice`: a thin device for tests. It drives a real OpenMLS `MlsGroup`
//! with a `SimProvider`. It has no network and no server: the test moves the
//! bytes between devices.
//!
//! This is scaffolding. The execute part of the client core will replace it.
//! It follows the pending commit rule of the design: a device keeps its own
//! commit as pending, and the test says when the commit is applied
//! (`merge_pending`) or dropped (`clear_pending`).

use std::sync::Arc;

use openmls::{
    group::{
        CommitBuilderStageError, CreateCommitError, CreateMessageError, LeafNodeLifetimePolicy,
        MergeCommitError, MergePendingCommitError, MlsGroupStateError, ProcessMessageError,
        WelcomeError,
    },
    key_packages::errors::KeyPackageVerifyError,
    prelude::{
        tls_codec::{Deserialize as _, Serialize as _},
        BasicCredential, Capabilities, CommitMessageBundle, ContentType, CredentialType,
        CredentialWithKey, ExtensionType, GroupId, KeyPackage, KeyPackageBundle, KeyPackageIn,
        LeafNodeIndex, Lifetime, MlsGroup, MlsGroupCreateConfig, MlsGroupJoinConfig,
        MlsMessageBodyIn, MlsMessageIn, OpenMlsProvider, ProcessedMessageContent, ProtocolVersion,
        StagedWelcome, WireFormatPolicy, MIXED_PLAINTEXT_WIRE_FORMAT_POLICY,
    },
};
use openmls_basic_credential::SignatureKeyPair;
use openmls_memory_storage::MemoryStorageError;
use openmls_traits::{crypto::OpenMlsCrypto, storage::StorageProvider};

use super::{
    clock::SimClock,
    provider::{Recorder, SimProvider, StorageSnapshot, CIPHERSUITE},
};

/// How long a KeyPackage is valid after the device makes it: 84 days, the
/// OpenMLS default.
pub const KEY_PACKAGE_LIFETIME_SECS: u64 = 60 * 60 * 24 * 28 * 3;

/// A KeyPackage is valid from one hour before the device makes it, so that a
/// reader with a clock that is a little behind accepts it. This is the OpenMLS
/// default too.
pub const KEY_PACKAGE_MARGIN_SECS: u64 = 60 * 60;

// Time. All lifetimes come from the `SimClock` of the device, and each check
// of a lifetime gets the time of that clock (`LeafNodeLifetimePolicy::VerifyAt`):
// the KeyPackages that a commit adds, the leaves in the tree of a Welcome, and
// the leaves in each commit or proposal that the device reads. No lifetime
// check in this file reads the system clock. OpenMLS 0.10 still reads it in
// one place: the `added_at` stamp of stored message secrets.

type StorageError = MemoryStorageError;

/// An error of a `TestDevice`. The OpenMLS error is kept as a value, so a test
/// can match the exact variant.
#[derive(Debug)]
pub enum DeviceError {
    /// The device is in no conversation.
    NoGroup,
    /// The device has its own commit pending and got a different commit. The
    /// caller must drop the pending commit first (`clear_pending`).
    PendingCommit,
    /// The device named in a remove is not a member.
    NotAMember(String),
    /// The bytes are not the expected MLS message.
    Parse(String),
    KeyPackage(Box<KeyPackageVerifyError>),
    GroupState(Box<MlsGroupStateError>),
    CreateCommit(Box<CreateCommitError>),
    StageCommit(Box<CommitBuilderStageError<StorageError>>),
    CreateMessage(Box<CreateMessageError>),
    Process(Box<ProcessMessageError<StorageError>>),
    MergeCommit(Box<MergeCommitError<StorageError>>),
    MergePending(Box<MergePendingCommitError<StorageError>>),
    Welcome(Box<WelcomeError<StorageError>>),
    Storage(String),
}

/// The bytes that a commit makes. The device keeps the commit as pending.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommitOut {
    pub commit: Vec<u8>,
    /// One Welcome for all added devices. `None` if the commit adds no device.
    pub welcome: Option<Vec<u8>>,
}

/// What a device learned from one row of the conversation log.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Processed {
    /// The plain text of a message.
    Message(Vec<u8>),
    /// A commit of a different member. The device applied it.
    Commit { self_removed: bool },
    /// A proposal or other content. The simulator does not use these.
    Other,
}

/// A KeyPackage that a device made, with what a test needs to check the store.
#[derive(Debug, Clone)]
pub struct KeyPackageOut {
    /// The TLS bytes of the KeyPackage. This is what the device uploads.
    pub bytes: Vec<u8>,
    pub last_resort: bool,
    /// The private init key. Tests use it only to search the store.
    pub init_private_key: Vec<u8>,
    key_package: KeyPackage,
}

/// The whole state of a device at one moment: its store and its signature
/// key. A test keeps it to stop and restart a device, or to restore an old
/// copy as a fault.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceSnapshot {
    pub name: String,
    pub seed: u64,
    pub incarnation: u32,
    pub signer_private: Vec<u8>,
    pub signer_public: Vec<u8>,
    pub group_id: Option<Vec<u8>>,
    pub storage: StorageSnapshot,
}

/// One member of a group, as a device sees it.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct MemberView {
    pub leaf_index: u32,
    pub identity: String,
    pub signature_key: Vec<u8>,
}

pub struct TestDevice {
    name: String,
    seed: u64,
    provider: SimProvider,
    signer: SignatureKeyPair,
    /// The private signature key. `SignatureKeyPair` does not give it back.
    signer_private: Vec<u8>,
    credential: CredentialWithKey,
    clock: SimClock,
    group: Option<MlsGroup>,
}

/// Commits are public MLS messages, so that the server can check them later.
/// Application messages are always private MLS messages.
const WIRE_FORMAT_POLICY: WireFormatPolicy = MIXED_PLAINTEXT_WIRE_FORMAT_POLICY;

fn join_config() -> MlsGroupJoinConfig {
    MlsGroupJoinConfig::builder()
        .wire_format_policy(WIRE_FORMAT_POLICY)
        .use_ratchet_tree_extension(true)
        .build()
}

/// The capabilities in each leaf. OpenMLS 0.10 starts from empty lists, so
/// the leaf names its ciphersuite and credential type. A last-resort
/// KeyPackage carries the last-resort extension, and OpenMLS rejects a
/// KeyPackage whose leaf does not list each of its extensions.
fn capabilities() -> Capabilities {
    Capabilities::builder()
        .ciphersuites(vec![CIPHERSUITE])
        .credentials(vec![CredentialType::Basic])
        .extensions(vec![ExtensionType::LastResort])
        .build()
}

fn credential_for(name: &str, signer: &SignatureKeyPair) -> CredentialWithKey {
    CredentialWithKey {
        credential: BasicCredential::new(name.as_bytes().to_vec()).into(),
        signature_key: signer.public().into(),
    }
}

impl TestDevice {
    /// A new device. Its signature key comes from the seed. The name is the
    /// identity in its credential.
    pub fn new(name: &str, seed: u64, recorder: Arc<Recorder>, clock: SimClock) -> Self {
        let provider = SimProvider::new(name, seed, 0, recorder);
        let scheme = CIPHERSUITE.signature_algorithm();
        let (private, public) = provider
            .crypto()
            .signature_key_gen(scheme)
            .expect("signature key generation");
        let signer = SignatureKeyPair::from_raw(scheme, private.clone(), public);
        let credential = credential_for(name, &signer);
        Self {
            name: name.to_owned(),
            seed,
            provider,
            signer,
            signer_private: private,
            credential,
            clock,
            group: None,
        }
    }

    /// A lifetime that starts now, on the clock of the device.
    fn lifetime(&self) -> Lifetime {
        let now = self.clock.now_secs();
        Lifetime::init(
            now - KEY_PACKAGE_MARGIN_SECS,
            now + KEY_PACKAGE_LIFETIME_SECS,
        )
    }

    /// Tells OpenMLS to check lifetimes at the time of the clock of the device.
    fn lifetime_policy(&self) -> LeafNodeLifetimePolicy {
        LeafNodeLifetimePolicy::VerifyAt(self.clock.now_secs())
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn incarnation(&self) -> u32 {
        self.provider.incarnation()
    }

    fn group(&self) -> Result<&MlsGroup, DeviceError> {
        self.group.as_ref().ok_or(DeviceError::NoGroup)
    }

    // -- KeyPackages --------------------------------------------------------

    fn build_key_package(&self, last_resort: bool) -> KeyPackageOut {
        let mut builder = KeyPackage::builder()
            .key_package_lifetime(self.lifetime())
            .leaf_node_capabilities(capabilities());
        if last_resort {
            builder = builder.mark_as_last_resort();
        }
        let bundle: KeyPackageBundle = builder
            .build(
                CIPHERSUITE,
                &self.provider,
                &self.signer,
                self.credential.clone(),
            )
            .expect("build KeyPackage");
        let bytes = bundle
            .key_package()
            .tls_serialize_detached()
            .expect("serialize KeyPackage");
        KeyPackageOut {
            bytes,
            last_resort,
            init_private_key: bundle.init_private_key().to_vec(),
            key_package: bundle.key_package().clone(),
        }
    }

    /// Makes a KeyPackage for one use and saves its private keys.
    pub fn key_package(&self) -> KeyPackageOut {
        self.build_key_package(false)
    }

    /// Makes the last-resort KeyPackage. It can be used more than one time.
    pub fn last_resort_key_package(&self) -> KeyPackageOut {
        self.build_key_package(true)
    }

    /// True if the store still has the private keys of this KeyPackage.
    pub fn has_key_package(&self, key_package: &KeyPackageOut) -> bool {
        let hash_ref = key_package
            .key_package
            .hash_ref(self.provider.crypto())
            .expect("KeyPackage reference");
        let stored: Option<KeyPackageBundle> = self
            .provider
            .storage()
            .key_package(&hash_ref)
            .expect("read KeyPackage from the store");
        stored.is_some()
    }

    /// True if any value in the store holds these secret bytes. The store
    /// keeps values as JSON, where a byte string is a list of numbers, so the
    /// search looks for that form and for the raw bytes.
    pub fn store_contains_secret(&self, secret: &[u8]) -> bool {
        let as_json = serde_json::to_vec(secret).expect("JSON of bytes");
        // Without the brackets, so it also matches inside a longer list.
        let json_inner = &as_json[1..as_json.len() - 1];
        let contains = |haystack: &[u8], needle: &[u8]| {
            !needle.is_empty() && haystack.windows(needle.len()).any(|w| w == needle)
        };
        self.provider
            .snapshot_storage()
            .values()
            .any(|value| contains(value, secret) || contains(value, json_inner))
    }

    // -- Group --------------------------------------------------------------

    /// Creates the group of a conversation. The device is its only member.
    pub fn create_conversation(&mut self, conversation_id: &[u8]) {
        let config = MlsGroupCreateConfig::builder()
            .ciphersuite(CIPHERSUITE)
            .wire_format_policy(WIRE_FORMAT_POLICY)
            .use_ratchet_tree_extension(true)
            .lifetime(self.lifetime())
            .capabilities(capabilities())
            .build();
        let group = MlsGroup::new_with_group_id(
            &self.provider,
            &self.signer,
            &config,
            GroupId::from_slice(conversation_id),
            self.credential.clone(),
        )
        .expect("create group");
        self.group = Some(group);
    }

    /// Makes one commit that adds all the given KeyPackages, with one Welcome
    /// for all of them. The commit stays pending.
    pub fn commit_add(&mut self, key_packages: &[&[u8]]) -> Result<CommitOut, DeviceError> {
        let mut validated = Vec::with_capacity(key_packages.len());
        for bytes in key_packages {
            let key_package = KeyPackageIn::tls_deserialize_exact(bytes)
                .map_err(|e| DeviceError::Parse(format!("KeyPackage: {e:?}")))?
                .validate_with_lifetime_policy(
                    self.provider.crypto(),
                    ProtocolVersion::Mls10,
                    self.lifetime_policy(),
                )
                .map_err(|e| DeviceError::KeyPackage(Box::new(e)))?;
            validated.push(key_package);
        }
        self.commit(|builder| builder.propose_adds(validated).force_self_update(true))
    }

    /// Builds one commit with the commit builder and keeps it pending. The
    /// builder checks the lifetime of each added KeyPackage at the time of
    /// the clock of the device.
    fn commit(
        &mut self,
        proposals: impl for<'a> FnOnce(
            openmls::group::CommitBuilder<'a, openmls::group::Initial>,
        )
            -> openmls::group::CommitBuilder<'a, openmls::group::Initial>,
    ) -> Result<CommitOut, DeviceError> {
        let policy = self.lifetime_policy();
        let group = self.group.as_mut().ok_or(DeviceError::NoGroup)?;
        if !group.is_active() {
            return Err(DeviceError::GroupState(Box::new(
                MlsGroupStateError::UseAfterEviction,
            )));
        }
        if group.pending_commit().is_some() {
            return Err(DeviceError::GroupState(Box::new(
                MlsGroupStateError::PendingCommit,
            )));
        }
        let bundle: CommitMessageBundle = proposals(group.commit_builder())
            .leaf_node_lifetime_policy(policy)
            .load_psks(self.provider.storage())
            .map_err(|e| DeviceError::CreateCommit(Box::new(e)))?
            .build(
                self.provider.rand(),
                self.provider.crypto(),
                &self.signer,
                |_| true,
            )
            .map_err(|e| DeviceError::CreateCommit(Box::new(e)))?
            .stage_commit(&self.provider)
            .map_err(|e| DeviceError::StageCommit(Box::new(e)))?;
        let welcome = bundle
            .to_welcome_msg()
            .map(|w| w.to_bytes().expect("serialize Welcome"));
        Ok(CommitOut {
            commit: bundle.into_commit().to_bytes().expect("serialize commit"),
            welcome,
        })
    }

    /// Makes one commit that removes the named devices. The commit stays
    /// pending.
    pub fn commit_remove(&mut self, names: &[&str]) -> Result<CommitOut, DeviceError> {
        let members = self.members()?;
        let mut indices = Vec::with_capacity(names.len());
        for name in names {
            let member = members
                .iter()
                .find(|m| m.identity == *name)
                .ok_or_else(|| DeviceError::NotAMember((*name).to_owned()))?;
            indices.push(LeafNodeIndex::new(member.leaf_index));
        }
        self.commit(|builder| builder.propose_removals(indices))
    }

    /// Makes one commit that only renews the keys of this device. The commit
    /// stays pending.
    pub fn commit_update(&mut self) -> Result<CommitOut, DeviceError> {
        self.commit(|builder| builder.force_self_update(true))
    }

    pub fn has_pending_commit(&self) -> bool {
        self.group
            .as_ref()
            .is_some_and(|g| g.pending_commit().is_some())
    }

    /// Applies the pending commit. The device does this when it reads its own
    /// commit in the conversation log.
    pub fn merge_pending(&mut self) -> Result<(), DeviceError> {
        let group = self.group.as_mut().ok_or(DeviceError::NoGroup)?;
        group
            .merge_pending_commit(&self.provider)
            .map_err(|e| DeviceError::MergePending(Box::new(e)))
    }

    /// Drops the pending commit. The device does this when a different commit
    /// took the epoch.
    pub fn clear_pending(&mut self) -> Result<(), DeviceError> {
        let group = self.group.as_mut().ok_or(DeviceError::NoGroup)?;
        group
            .clear_pending_commit(self.provider.storage())
            .map_err(|e| DeviceError::Storage(format!("{e:?}")))
    }

    /// Joins from a Welcome. The ratchet tree is in the Welcome extension.
    pub fn join(&mut self, welcome: &[u8]) -> Result<(), DeviceError> {
        let message = MlsMessageIn::tls_deserialize_exact(welcome)
            .map_err(|e| DeviceError::Parse(format!("Welcome: {e:?}")))?;
        let MlsMessageBodyIn::Welcome(welcome) = message.extract() else {
            return Err(DeviceError::Parse("not a Welcome".to_owned()));
        };
        let group = StagedWelcome::build_from_welcome(&self.provider, &join_config(), welcome)
            .map_err(|e| DeviceError::Welcome(Box::new(e)))?
            .leaf_node_lifetime_policy(self.lifetime_policy())
            .build()
            .map_err(|e| DeviceError::Welcome(Box::new(e)))?
            .into_group(&self.provider)
            .map_err(|e| DeviceError::Welcome(Box::new(e)))?;
        self.group = Some(group);
        Ok(())
    }

    /// Reads one commit or message of a different member. A commit is applied
    /// at once: it is a row of the conversation log, so it took its epoch.
    pub fn process(&mut self, bytes: &[u8]) -> Result<Processed, DeviceError> {
        let message = MlsMessageIn::tls_deserialize_exact(bytes)
            .map_err(|e| DeviceError::Parse(format!("message: {e:?}")))?
            .try_into_protocol_message()
            .map_err(|e| DeviceError::Parse(format!("message: {e:?}")))?;
        if message.content_type() == ContentType::Commit && self.has_pending_commit() {
            return Err(DeviceError::PendingCommit);
        }
        let policy = self.lifetime_policy();
        let group = self.group.as_mut().ok_or(DeviceError::NoGroup)?;
        let processed = group
            .process_message_with_lifetime_policy(&self.provider, message, policy)
            .map_err(|e| DeviceError::Process(Box::new(e)))?;
        match processed.into_content() {
            ProcessedMessageContent::ApplicationMessage(message) => {
                Ok(Processed::Message(message.into_bytes()))
            }
            ProcessedMessageContent::StagedCommitMessage(staged) => {
                let self_removed = staged.self_removed();
                group
                    .merge_staged_commit(&self.provider, *staged)
                    .map_err(|e| DeviceError::MergeCommit(Box::new(e)))?;
                Ok(Processed::Commit { self_removed })
            }
            _ => Ok(Processed::Other),
        }
    }

    /// Encrypts one message.
    pub fn encrypt(&mut self, plaintext: &[u8]) -> Result<Vec<u8>, DeviceError> {
        let group = self.group.as_mut().ok_or(DeviceError::NoGroup)?;
        let message = group
            .create_message(&self.provider, &self.signer, plaintext)
            .map_err(|e| DeviceError::CreateMessage(Box::new(e)))?;
        Ok(message.to_bytes().expect("serialize message"))
    }

    // -- What a device reports ---------------------------------------------

    /// False after the device applied a commit that removes it.
    pub fn is_active(&self) -> bool {
        self.group.as_ref().is_some_and(MlsGroup::is_active)
    }

    pub fn epoch(&self) -> Result<u64, DeviceError> {
        Ok(self.group()?.epoch().as_u64())
    }

    pub fn epoch_authenticator(&self) -> Result<Vec<u8>, DeviceError> {
        Ok(self.group()?.epoch_authenticator().as_slice().to_vec())
    }

    /// The members of the group, in leaf order.
    pub fn members(&self) -> Result<Vec<MemberView>, DeviceError> {
        Ok(self
            .group()?
            .members()
            .map(|member| MemberView {
                leaf_index: member.index.u32(),
                identity: BasicCredential::try_from(member.credential)
                    .map(|c| String::from_utf8_lossy(c.identity()).into_owned())
                    .unwrap_or_default(),
                signature_key: member.signature_key,
            })
            .collect())
    }

    // -- Stop, restart, restore ---------------------------------------------

    /// A copy of the whole saved state. It reads the store only, as a restart
    /// does. State that OpenMLS keeps only in memory is not in it.
    pub fn snapshot(&self) -> DeviceSnapshot {
        DeviceSnapshot {
            name: self.name.clone(),
            seed: self.seed,
            incarnation: self.provider.incarnation(),
            signer_private: self.signer_private.clone(),
            signer_public: self.signer.public().to_vec(),
            group_id: self.group.as_ref().map(|g| g.group_id().to_vec()),
            storage: self.provider.snapshot_storage(),
        }
    }

    /// Starts a device from a saved state. `incarnation` must be a number that
    /// this device never used. It selects a new random stream.
    pub fn restore(
        snapshot: &DeviceSnapshot,
        incarnation: u32,
        recorder: Arc<Recorder>,
        clock: SimClock,
    ) -> Result<Self, DeviceError> {
        let provider = SimProvider::with_storage(
            &snapshot.name,
            snapshot.seed,
            incarnation,
            recorder,
            &snapshot.storage,
        );
        let signer = SignatureKeyPair::from_raw(
            CIPHERSUITE.signature_algorithm(),
            snapshot.signer_private.clone(),
            snapshot.signer_public.clone(),
        );
        let group = match &snapshot.group_id {
            Some(group_id) => Some(
                MlsGroup::load(provider.storage(), &GroupId::from_slice(group_id))
                    .map_err(|e| DeviceError::Storage(format!("{e:?}")))?
                    .ok_or_else(|| DeviceError::Storage("no group in the store".to_owned()))?,
            ),
            None => None,
        };
        let credential = credential_for(&snapshot.name, &signer);
        Ok(Self {
            name: snapshot.name.clone(),
            seed: snapshot.seed,
            provider,
            signer,
            signer_private: snapshot.signer_private.clone(),
            credential,
            clock,
            group,
        })
    }
}
