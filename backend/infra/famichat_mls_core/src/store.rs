//! What a device keeps between steps, and the provider that a host uses.
//!
//! - `DeviceProvider`: RustCrypto for crypto and random bytes (in the
//!   browser, `crypto.getRandomValues`), and the OpenMLS store in memory.
//!   The host saves the store after each step (`entries`) and gives it back
//!   after a restart (`from_entries`).
//! - The saved form of a `Conversation` (`Conversation::to_saved`,
//!   `Conversation::from_saved`).
//!
//! Each saved form has one encoding, and reading it back gives the same
//! value. Bytes that are not a saved form give `None`.

use std::collections::BTreeMap;

use openmls::prelude::OpenMlsProvider;
use openmls_memory_storage::MemoryStorage;
use openmls_rust_crypto::RustCrypto;

use crate::decide::saved::{count, put_set, Reader};
use crate::decide::{ClientMessageId, State};
use crate::execute::{Conversation, PostedCommit, RosterVersion};

/// The provider of a device in a host.
#[derive(Default)]
pub struct DeviceProvider {
    crypto: RustCrypto,
    storage: MemoryStorage,
}

impl OpenMlsProvider for DeviceProvider {
    type CryptoProvider = RustCrypto;
    type RandProvider = RustCrypto;
    type StorageProvider = MemoryStorage;

    fn storage(&self) -> &Self::StorageProvider {
        &self.storage
    }

    fn crypto(&self) -> &Self::CryptoProvider {
        &self.crypto
    }

    fn rand(&self) -> &Self::RandProvider {
        &self.crypto
    }
}

impl DeviceProvider {
    /// Every entry of the store, in key order.
    pub fn entries(&self) -> Vec<(Vec<u8>, Vec<u8>)> {
        let values = match self.storage.values.read() {
            Ok(values) => values,
            Err(poisoned) => poisoned.into_inner(),
        };
        let sorted: BTreeMap<_, _> = values.iter().collect();
        sorted
            .into_iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect()
    }

    /// A provider with the saved entries in its store.
    pub fn from_entries(entries: Vec<(Vec<u8>, Vec<u8>)>) -> Self {
        let provider = Self::default();
        if let Ok(mut values) = provider.storage.values.write() {
            values.extend(entries);
        }
        provider
    }
}

const FORM: u8 = 1;

impl Conversation {
    /// The saved form of this conversation (without the OpenMLS store).
    pub fn to_saved(&self) -> Vec<u8> {
        let mut out = vec![FORM];
        put_bytes(&mut out, &self.group_id);
        put_bytes(&mut out, &self.state.to_saved());
        match &self.posted_commit {
            None => out.push(0),
            Some(posted) => {
                out.push(1);
                out.extend(posted.id.0.to_be_bytes());
                put_bytes(&mut out, &posted.bytes);
                put_option(&mut out, posted.welcome.as_deref());
                put_option(&mut out, posted.group_info.as_deref());
                put_set(&mut out, &posted.adds);
                put_set(&mut out, &posted.removes);
            }
        }
        out.extend(count(self.texts.len()).to_be_bytes());
        for (id, text) in &self.texts {
            out.extend(id.0.to_be_bytes());
            put_bytes(&mut out, text);
        }
        out.extend(self.roster_version.0.to_be_bytes());
        out
    }

    /// The conversation of a saved form, or `None`.
    pub fn from_saved(saved: &[u8]) -> Option<Conversation> {
        let mut r = Reader(saved);
        if r.u8()? != FORM {
            return None;
        }
        let group_id = take_bytes(&mut r)?;
        let state = State::from_saved(&take_bytes(&mut r)?)?;
        let posted_commit = match r.u8()? {
            0 => None,
            1 => Some(PostedCommit {
                id: ClientMessageId(r.u128()?),
                bytes: take_bytes(&mut r)?,
                welcome: option(&mut r)?,
                group_info: option(&mut r)?,
                adds: r.set()?,
                removes: r.set()?,
            }),
            _ => return None,
        };
        let mut texts = BTreeMap::new();
        let mut last = None;
        for _ in 0..r.u32()? {
            let id = ClientMessageId(r.u128()?);
            // Rising ids: one form for each map.
            if last.is_some_and(|l| l >= id) {
                return None;
            }
            last = Some(id);
            texts.insert(id, take_bytes(&mut r)?);
        }
        let roster_version = RosterVersion(r.u64()?);
        if !r.0.is_empty() {
            return None;
        }
        Some(Conversation {
            group_id,
            state,
            posted_commit,
            texts,
            roster_version,
        })
    }
}

fn put_bytes(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend(count(bytes.len()).to_be_bytes());
    out.extend(bytes);
}

fn put_option(out: &mut Vec<u8>, bytes: Option<&[u8]>) {
    match bytes {
        None => out.push(0),
        Some(bytes) => {
            out.push(1);
            put_bytes(out, bytes);
        }
    }
}

/// Bytes after their u32 length.
fn take_bytes(r: &mut Reader<'_>) -> Option<Vec<u8>> {
    let len = usize::try_from(r.u32()?).ok()?;
    let (head, rest) = r.0.split_at_checked(len)?;
    r.0 = rest;
    Some(head.to_vec())
}

fn option(r: &mut Reader<'_>) -> Option<Option<Vec<u8>>> {
    match r.u8()? {
        0 => Some(None),
        1 => Some(Some(take_bytes(r)?)),
        _ => None,
    }
}
