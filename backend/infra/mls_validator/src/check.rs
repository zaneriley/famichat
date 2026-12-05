//! The checks, without any Rustler type, so that `cargo test` covers them.
//!
//! The server never holds a private key. It holds the public state of each
//! group (OpenMLS `PublicGroup`): the ratchet tree, the group context and the
//! transcript hashes. With it, it can check what any member can check about a
//! commit: the signature and membership tag framing, the epoch, each proposal,
//! the path, and the confirmation tag that binds the new epoch.
//!
//! The state of one group is kept by the caller as bytes (`State`). Each call
//! reads it, works on its own copy, and returns the new bytes. Nothing is kept
//! between calls.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::RwLock;

use openmls::group::ProposalStore;
use openmls::prelude::{tls_codec::Deserialize as _, *};
use openmls_memory_storage::MemoryStorage;
use openmls_rust_crypto::RustCrypto;

/// The one cipher suite that the server accepts: the hybrid post-quantum
/// suite of the client core (`famichat_mls_core::execute::CIPHERSUITE`).
pub const CIPHERSUITE: Ciphersuite = Ciphersuite::MLS_128_MLKEM768X25519_AES128GCM_SHA256_Ed25519;

/// The largest state, in bytes, that `decode_state` accepts. A group of a few
/// hundred devices is far below this.
const MAX_STATE_BYTES: usize = 16 * 1024 * 1024;

/// Why a check failed. `code` is a stable name for the caller; `detail` is
/// the OpenMLS error text, for logs. Neither holds secret data: every input
/// is public.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    /// The bytes are not an MLS message.
    Malformed(String),
    /// An MLS message, but not of the kind this call takes.
    WrongKind,
    /// Not the cipher suite of `CIPHERSUITE`.
    WrongCiphersuite,
    /// The commit is for another group.
    WrongGroup,
    /// The commit is for another epoch than the group's current one.
    WrongEpoch,
    /// The commit carries a proposal that version 1 does not use.
    UnsupportedProposal,
    /// A device that stays in the group has another signature key after the
    /// commit.
    SignatureKeyChanged,
    /// OpenMLS refused the message: a bad signature, a bad tag, a bad path, a
    /// bad KeyPackage, and so on.
    Invalid(String),
    /// The stored state cannot be read. This is a server fault.
    BadState(String),
}

impl Error {
    pub fn code(&self) -> &'static str {
        match self {
            Error::Malformed(_) => "malformed",
            Error::WrongKind => "wrong_kind",
            Error::WrongCiphersuite => "wrong_ciphersuite",
            Error::WrongGroup => "wrong_group",
            Error::WrongEpoch => "wrong_epoch",
            Error::UnsupportedProposal => "unsupported_proposal",
            Error::SignatureKeyChanged => "signature_key_changed",
            Error::Invalid(_) => "invalid",
            Error::BadState(_) => "bad_state",
        }
    }

    pub fn detail(&self) -> String {
        match self {
            Error::Malformed(d) | Error::Invalid(d) | Error::BadState(d) => d.clone(),
            other => other.code().to_string(),
        }
    }
}

/// What a valid KeyPackage says about its device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyPackageInfo {
    pub signature_key: Vec<u8>,
    /// The content of the credential (the identity of a basic credential).
    pub credential: Vec<u8>,
    /// Seconds since the Unix epoch.
    pub not_after: u64,
}

/// The members of a group, by their signature keys, in leaf order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GroupSummary {
    pub group_id: Vec<u8>,
    pub epoch: u64,
    pub members: Vec<Vec<u8>>,
}

/// What a valid commit did. Devices are named by signature key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommitSummary {
    /// The epoch the commit was for.
    pub epoch: u64,
    /// The epoch the group is in after it.
    pub new_epoch: u64,
    pub sender: Vec<u8>,
    pub added: Vec<Vec<u8>>,
    pub removed: Vec<Vec<u8>>,
    /// The members after the commit, in leaf order.
    pub members: Vec<Vec<u8>>,
}

fn message(bytes: &[u8]) -> Result<MlsMessageIn, Error> {
    MlsMessageIn::tls_deserialize_exact(bytes).map_err(|e| Error::Malformed(format!("{e:?}")))
}

/// Checks a KeyPackage (an MLSMessage with wire format `mls_key_package`): its
/// signature, its lifetime, its leaf node and its cipher suite.
pub fn check_key_package(bytes: &[u8]) -> Result<KeyPackageInfo, Error> {
    let key_package_in = match message(bytes)?.extract() {
        MlsMessageBodyIn::KeyPackage(key_package) => key_package,
        _ => return Err(Error::WrongKind),
    };

    let key_package = key_package_in
        .validate(&RustCrypto::default(), ProtocolVersion::Mls10)
        .map_err(|e| Error::Invalid(format!("{e:?}")))?;

    if key_package.ciphersuite() != CIPHERSUITE {
        return Err(Error::WrongCiphersuite);
    }

    let leaf = key_package.leaf_node();

    Ok(KeyPackageInfo {
        signature_key: leaf.signature_key().as_slice().to_vec(),
        credential: leaf.credential().serialized_content().to_vec(),
        not_after: key_package.life_time().not_after(),
    })
}

/// Starts the public state of a group from a GroupInfo (an MLSMessage with
/// wire format `mls_group_info`) that carries the ratchet tree extension.
/// OpenMLS checks the signature of the GroupInfo with the key of its signer
/// leaf, and checks the tree against the group context.
pub fn start_group(group_info: &[u8]) -> Result<(Vec<u8>, GroupSummary), Error> {
    let verifiable = match message(group_info)?.extract() {
        MlsMessageBodyIn::GroupInfo(group_info) => group_info,
        _ => return Err(Error::WrongKind),
    };

    if verifiable.ciphersuite() != CIPHERSUITE {
        return Err(Error::WrongCiphersuite);
    }

    let tree = verifiable
        .extensions()
        .ratchet_tree()
        .ok_or_else(|| Error::Invalid("the GroupInfo has no ratchet tree extension".into()))?
        .ratchet_tree()
        .clone();

    let storage = MemoryStorage::default();
    let (group, _group_info) = PublicGroup::from_external(
        &RustCrypto::default(),
        &storage,
        tree,
        verifiable,
        ProposalStore::new(),
    )
    .map_err(|e| Error::Invalid(format!("{e:?}")))?;

    let summary = GroupSummary {
        group_id: group.group_id().as_slice().to_vec(),
        epoch: group.group_context().epoch().as_u64(),
        members: members(&group).into_values().collect(),
    };

    Ok((encode_state(group.group_id(), &storage)?, summary))
}

/// Checks a commit (a PublicMessage from a member) against the stored state,
/// and returns the new state and what the commit did.
pub fn apply_commit(state: &[u8], commit: &[u8]) -> Result<(Vec<u8>, CommitSummary), Error> {
    let (group_id, storage) = decode_state(state)?;
    let mut group = PublicGroup::load(&storage, &group_id)
        .map_err(|e| Error::BadState(format!("{e:?}")))?
        .ok_or_else(|| Error::BadState("no group in the state".into()))?;

    let protocol_message = message(commit)?
        .try_into_protocol_message()
        .map_err(|_| Error::WrongKind)?;

    if !matches!(protocol_message, ProtocolMessage::PublicMessage(_)) {
        return Err(Error::WrongKind);
    }
    if protocol_message.group_id() != group.group_id() {
        return Err(Error::WrongGroup);
    }
    let epoch = group.group_context().epoch();
    if protocol_message.epoch() != epoch {
        return Err(Error::WrongEpoch);
    }

    let crypto = RustCrypto::default();
    let processed = group
        .process_message(&crypto, protocol_message)
        .map_err(|e| Error::Invalid(format!("{e:?}")))?;

    let sender_index = match processed.sender() {
        Sender::Member(index) => *index,
        _ => return Err(Error::WrongKind),
    };

    let staged = match processed.into_content() {
        ProcessedMessageContent::StagedCommitMessage(staged) => *staged,
        _ => return Err(Error::WrongKind),
    };

    if staged.queued_proposals().any(|queued| {
        !matches!(
            queued.proposal(),
            Proposal::Add(_) | Proposal::Remove(_) | Proposal::Update(_)
        )
    }) {
        return Err(Error::UnsupportedProposal);
    }

    let before = members(&group);
    let sender = before
        .get(&sender_index.u32())
        .cloned()
        .ok_or_else(|| Error::Invalid("the sender is not a member".into()))?;

    let added: Vec<Vec<u8>> = staged
        .add_proposals()
        .map(|add| {
            add.add_proposal()
                .key_package()
                .leaf_node()
                .signature_key()
                .as_slice()
                .to_vec()
        })
        .collect();

    let removed: Vec<Vec<u8>> = staged
        .remove_proposals()
        .map(|remove| {
            before
                .get(&remove.remove_proposal().removed().u32())
                .cloned()
                .ok_or_else(|| Error::Invalid("a removed leaf is empty".into()))
        })
        .collect::<Result<_, _>>()?;

    group
        .merge_commit(&storage, staged)
        .map_err(|e| Error::BadState(format!("{e:?}")))?;

    let after = members(&group);

    // The devices after the commit must be the devices before it, less the
    // removed ones, plus the added ones. A device that stays keeps its
    // signature key: an update or a path may change its encryption key only.
    let mut expected: BTreeSet<&Vec<u8>> = before.values().collect();
    for key in &removed {
        expected.remove(key);
    }
    expected.extend(added.iter());
    let actual: BTreeSet<&Vec<u8>> = after.values().collect();
    if expected != actual {
        return Err(Error::SignatureKeyChanged);
    }

    let summary = CommitSummary {
        epoch: epoch.as_u64(),
        new_epoch: group.group_context().epoch().as_u64(),
        sender,
        added,
        removed,
        members: after.into_values().collect(),
    };

    Ok((encode_state(&group_id, &storage)?, summary))
}

/// Reads the members of a stored state.
pub fn group_summary(state: &[u8]) -> Result<GroupSummary, Error> {
    let (group_id, storage) = decode_state(state)?;
    let group = PublicGroup::load(&storage, &group_id)
        .map_err(|e| Error::BadState(format!("{e:?}")))?
        .ok_or_else(|| Error::BadState("no group in the state".into()))?;

    Ok(GroupSummary {
        group_id: group.group_id().as_slice().to_vec(),
        epoch: group.group_context().epoch().as_u64(),
        members: members(&group).into_values().collect(),
    })
}

/// Signature keys by leaf index.
fn members(group: &PublicGroup) -> BTreeMap<u32, Vec<u8>> {
    group
        .members()
        .map(|member| (member.index.u32(), member.signature_key))
        .collect()
}

// -- State bytes --------------------------------------------------------------
//
// version (1 byte, 1) | group id length (u32) | group id | entry count (u64) |
// entries, each: key length (u64) | value length (u64) | key | value
//
// The entries are the key-value pairs that OpenMLS wrote to an in-memory
// store for this one group, in key order so that equal states are equal
// bytes.

const STATE_VERSION: u8 = 1;

fn encode_state(group_id: &GroupId, storage: &MemoryStorage) -> Result<Vec<u8>, Error> {
    let values = storage
        .values
        .read()
        .map_err(|_| Error::BadState("storage lock".into()))?;
    let sorted: BTreeMap<&Vec<u8>, &Vec<u8>> = values.iter().collect();

    let id = group_id.as_slice();
    let mut out = Vec::new();
    out.push(STATE_VERSION);
    out.extend_from_slice(&(id.len() as u32).to_be_bytes());
    out.extend_from_slice(id);
    out.extend_from_slice(&(sorted.len() as u64).to_be_bytes());
    for (key, value) in sorted {
        out.extend_from_slice(&(key.len() as u64).to_be_bytes());
        out.extend_from_slice(&(value.len() as u64).to_be_bytes());
        out.extend_from_slice(key);
        out.extend_from_slice(value);
    }
    Ok(out)
}

fn decode_state(bytes: &[u8]) -> Result<(GroupId, MemoryStorage), Error> {
    if bytes.len() > MAX_STATE_BYTES {
        return Err(Error::BadState("state too large".into()));
    }

    let mut reader = Reader { bytes, at: 0 };
    if reader.take(1)? != [STATE_VERSION] {
        return Err(Error::BadState("unknown state version".into()));
    }
    let id_len = u32::from_be_bytes(reader.take(4)?.try_into().unwrap()) as usize;
    let group_id = GroupId::from_slice(reader.take(id_len)?);
    let count = reader.u64()?;

    let mut map = HashMap::new();
    for _ in 0..count {
        let key_len = reader.u64()? as usize;
        let value_len = reader.u64()? as usize;
        let key = reader.take(key_len)?.to_vec();
        let value = reader.take(value_len)?.to_vec();
        map.insert(key, value);
    }
    if reader.at != bytes.len() {
        return Err(Error::BadState("trailing bytes".into()));
    }

    Ok((
        group_id,
        MemoryStorage {
            values: RwLock::new(map),
        },
    ))
}

struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, len: usize) -> Result<&'a [u8], Error> {
        let end = self
            .at
            .checked_add(len)
            .filter(|end| *end <= self.bytes.len())
            .ok_or_else(|| Error::BadState("truncated state".into()))?;
        let slice = &self.bytes[self.at..end];
        self.at = end;
        Ok(slice)
    }

    fn u64(&mut self) -> Result<u64, Error> {
        Ok(u64::from_be_bytes(self.take(8)?.try_into().unwrap()))
    }
}
