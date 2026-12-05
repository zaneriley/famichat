//! A real OpenMLS client for tests (`Famichat.MlsTestClient`).
//!
//! The server checks every commit and KeyPackage with OpenMLS (step S3), so
//! the Elixir tests and the measurement harness need real MLS bytes. This
//! crate makes them. It is compiled only in the test build: the module that
//! loads it is in `test/support`.
//!
//! A client is one device: a signature key, a credential and its own
//! storage. It can belong to many groups. A commit stays pending until the
//! caller merges or discards it, as a real client waits for the server.
//!
//! Every function returns `{:ok, value}` or `{:error, text}`.

use std::sync::Mutex;

use openmls::prelude::{
    tls_codec::{Deserialize as _, Serialize as _},
    *,
};
use openmls_basic_credential::SignatureKeyPair;
use openmls_rust_crypto::OpenMlsRustCrypto;
use rustler::{Binary, Encoder, Env, OwnedBinary, ResourceArc, Term};

/// The test client uses the suite that the server checks.
use famichat_mls_validator::check::CIPHERSUITE;

mod atoms {
    rustler::atoms! { ok, error, commit, application }
}

struct Client {
    provider: OpenMlsRustCrypto,
    signer: SignatureKeyPair,
    credential: CredentialWithKey,
}

/// A client behind a lock, so that Elixir can hold it as a reference.
pub struct ClientRef(Mutex<Client>);

#[rustler::resource_impl]
impl rustler::Resource for ClientRef {}

type Out<'a> = Result<Term<'a>, String>;

fn err(context: &str, e: impl std::fmt::Debug) -> String {
    format!("{context}: {e:?}")
}

fn bin<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    let mut owned = OwnedBinary::new(bytes.len());
    owned.as_mut_slice().copy_from_slice(bytes);
    owned.release(env).encode(env)
}

fn ok<'a>(env: Env<'a>, value: Term<'a>) -> Term<'a> {
    (atoms::ok(), value).encode(env)
}

fn reply<'a>(env: Env<'a>, result: Out<'a>) -> Term<'a> {
    match result {
        Ok(term) => ok(env, term),
        Err(text) => (atoms::error(), text).encode(env),
    }
}

fn serialize(message: &MlsMessageOut) -> Result<Vec<u8>, String> {
    message
        .tls_serialize_detached()
        .map_err(|e| err("serialize", e))
}

fn message_in(bytes: &[u8]) -> Result<MlsMessageIn, String> {
    MlsMessageIn::tls_deserialize_exact(bytes).map_err(|e| err("read message", e))
}

impl Client {
    fn new(identity: &[u8]) -> Result<Self, String> {
        let provider = OpenMlsRustCrypto::default();
        let signer = SignatureKeyPair::new(CIPHERSUITE.signature_algorithm())
            .map_err(|e| err("signer", e))?;
        signer
            .store(provider.storage())
            .map_err(|e| err("store signer", e))?;
        let credential = CredentialWithKey {
            credential: BasicCredential::new(identity.to_vec()).into(),
            signature_key: signer.public().into(),
        };
        Ok(Self {
            provider,
            signer,
            credential,
        })
    }

    fn group(&self, group_id: &[u8]) -> Result<MlsGroup, String> {
        MlsGroup::load(self.provider.storage(), &GroupId::from_slice(group_id))
            .map_err(|e| err("load group", e))?
            .ok_or_else(|| "no such group".to_string())
    }

    fn group_info(&self, group: &MlsGroup) -> Result<Vec<u8>, String> {
        let info = group
            .export_group_info(self.provider.crypto(), &self.signer, true)
            .map_err(|e| err("group info", e))?;
        serialize(&info)
    }
}

fn with<'a, T>(
    env: Env<'a>,
    client: &ResourceArc<ClientRef>,
    f: impl FnOnce(&Client) -> Result<T, String>,
    encode: impl FnOnce(Env<'a>, T) -> Term<'a>,
) -> Term<'a> {
    let result = match client.0.lock() {
        Ok(guard) => f(&guard).map(|value| encode(env, value)),
        Err(_) => Err("client lock poisoned".to_string()),
    };
    reply(env, result)
}

fn bytes_out<'a>(env: Env<'a>, bytes: Vec<u8>) -> Term<'a> {
    bin(env, &bytes)
}

/// `new(identity)` → a new client.
#[rustler::nif]
fn new<'a>(env: Env<'a>, identity: Binary<'a>) -> Term<'a> {
    let result = Client::new(identity.as_slice())
        .map(|client| ResourceArc::new(ClientRef(Mutex::new(client))).encode(env));
    reply(env, result)
}

/// `signature_key(client)` → the public signature key.
#[rustler::nif]
fn signature_key<'a>(env: Env<'a>, client: ResourceArc<ClientRef>) -> Term<'a> {
    with(env, &client, |c| Ok(c.signer.public().to_vec()), bytes_out)
}

/// `key_package(client)` → a new KeyPackage (an MLSMessage).
#[rustler::nif]
fn key_package<'a>(env: Env<'a>, client: ResourceArc<ClientRef>) -> Term<'a> {
    with(
        env,
        &client,
        |c| {
            let bundle = KeyPackage::builder()
                .build(CIPHERSUITE, &c.provider, &c.signer, c.credential.clone())
                .map_err(|e| err("key package", e))?;
            serialize(&MlsMessageOut::from(bundle.key_package().clone()))
        },
        bytes_out,
    )
}

/// `create_group(client, group_id)` → the GroupInfo of the new group at
/// epoch 0, with the ratchet tree.
#[rustler::nif]
fn create_group<'a>(
    env: Env<'a>,
    client: ResourceArc<ClientRef>,
    group_id: Binary<'a>,
) -> Term<'a> {
    with(
        env,
        &client,
        |c| {
            let config = MlsGroupCreateConfig::builder()
                .ciphersuite(CIPHERSUITE)
                .wire_format_policy(PURE_PLAINTEXT_WIRE_FORMAT_POLICY)
                .use_ratchet_tree_extension(true)
                .build();
            let group = MlsGroup::new_with_group_id(
                &c.provider,
                &c.signer,
                &config,
                GroupId::from_slice(group_id.as_slice()),
                c.credential.clone(),
            )
            .map_err(|e| err("create group", e))?;
            c.group_info(&group)
        },
        bytes_out,
    )
}

/// `group_info(client, group_id)` → the GroupInfo at the current epoch.
#[rustler::nif]
fn group_info<'a>(env: Env<'a>, client: ResourceArc<ClientRef>, group_id: Binary<'a>) -> Term<'a> {
    with(
        env,
        &client,
        |c| c.group_info(&c.group(group_id.as_slice())?),
        bytes_out,
    )
}

/// `epoch(client, group_id)` → the current epoch of the client's group.
#[rustler::nif]
fn epoch<'a>(env: Env<'a>, client: ResourceArc<ClientRef>, group_id: Binary<'a>) -> Term<'a> {
    with(
        env,
        &client,
        |c| Ok(c.group(group_id.as_slice())?.epoch().as_u64()),
        |env, epoch| epoch.encode(env),
    )
}

/// `add(client, group_id, key_packages)` → `{commit, welcome}`. The commit
/// stays pending.
#[rustler::nif]
fn add<'a>(
    env: Env<'a>,
    client: ResourceArc<ClientRef>,
    group_id: Binary<'a>,
    key_packages: Vec<Binary<'a>>,
) -> Term<'a> {
    with(
        env,
        &client,
        |c| {
            let mut group = c.group(group_id.as_slice())?;
            let mut packages = Vec::with_capacity(key_packages.len());
            for bytes in &key_packages {
                let key_package = match message_in(bytes.as_slice())?.extract() {
                    MlsMessageBodyIn::KeyPackage(kp) => kp
                        .validate(c.provider.crypto(), ProtocolVersion::Mls10)
                        .map_err(|e| err("key package", e))?,
                    _ => return Err("not a KeyPackage".to_string()),
                };
                packages.push(key_package);
            }
            let (commit, welcome, _) = group
                .add_members(&c.provider, &c.signer, &packages)
                .map_err(|e| err("add", e))?;
            Ok((serialize(&commit)?, serialize(&welcome)?))
        },
        |env, (commit, welcome)| (bin(env, &commit), bin(env, &welcome)).encode(env),
    )
}

/// `remove(client, group_id, signature_keys)` → commit. It stays pending.
#[rustler::nif]
fn remove<'a>(
    env: Env<'a>,
    client: ResourceArc<ClientRef>,
    group_id: Binary<'a>,
    signature_keys: Vec<Binary<'a>>,
) -> Term<'a> {
    with(
        env,
        &client,
        |c| {
            let mut group = c.group(group_id.as_slice())?;
            let mut leaves = Vec::with_capacity(signature_keys.len());
            for key in &signature_keys {
                let member = group
                    .members()
                    .find(|m| m.signature_key == key.as_slice())
                    .ok_or_else(|| "no member with that signature key".to_string())?;
                leaves.push(member.index);
            }
            let (commit, _, _) = group
                .remove_members(&c.provider, &c.signer, &leaves)
                .map_err(|e| err("remove", e))?;
            serialize(&commit)
        },
        bytes_out,
    )
}

/// `update(client, group_id)` → a commit that renews the client's own leaf.
/// It stays pending.
#[rustler::nif]
fn update<'a>(env: Env<'a>, client: ResourceArc<ClientRef>, group_id: Binary<'a>) -> Term<'a> {
    with(
        env,
        &client,
        |c| {
            let mut group = c.group(group_id.as_slice())?;
            let bundle = group
                .self_update(&c.provider, &c.signer, LeafNodeParameters::default())
                .map_err(|e| err("update", e))?;
            serialize(bundle.commit())
        },
        bytes_out,
    )
}

/// `merge(client, group_id)` → merges the pending commit (the server accepted
/// it).
#[rustler::nif]
fn merge<'a>(env: Env<'a>, client: ResourceArc<ClientRef>, group_id: Binary<'a>) -> Term<'a> {
    with(
        env,
        &client,
        |c| {
            let mut group = c.group(group_id.as_slice())?;
            group
                .merge_pending_commit(&c.provider)
                .map_err(|e| err("merge", e))?;
            Ok(group.epoch().as_u64())
        },
        |env, epoch| epoch.encode(env),
    )
}

/// `discard(client, group_id)` → drops the pending commit (the server refused
/// it).
#[rustler::nif]
fn discard<'a>(env: Env<'a>, client: ResourceArc<ClientRef>, group_id: Binary<'a>) -> Term<'a> {
    with(
        env,
        &client,
        |c| {
            let mut group = c.group(group_id.as_slice())?;
            group
                .clear_pending_commit(c.provider.storage())
                .map_err(|e| err("discard", e))?;
            Ok(group.epoch().as_u64())
        },
        |env, epoch| epoch.encode(env),
    )
}

/// `forget(client, group_id)` → deletes the client's group, as a removed
/// device does before it can join the group again.
#[rustler::nif]
fn forget<'a>(env: Env<'a>, client: ResourceArc<ClientRef>, group_id: Binary<'a>) -> Term<'a> {
    with(
        env,
        &client,
        |c| {
            let mut group = c.group(group_id.as_slice())?;
            group
                .delete(c.provider.storage())
                .map_err(|e| err("forget", e))
        },
        |env, ()| atoms::ok().encode(env),
    )
}

/// `join(client, welcome)` → the group id of the group it joined.
#[rustler::nif]
fn join<'a>(env: Env<'a>, client: ResourceArc<ClientRef>, welcome: Binary<'a>) -> Term<'a> {
    with(
        env,
        &client,
        |c| {
            let welcome = match message_in(welcome.as_slice())?.extract() {
                MlsMessageBodyIn::Welcome(welcome) => welcome,
                _ => return Err("not a Welcome".to_string()),
            };
            let config = MlsGroupJoinConfig::builder()
                .wire_format_policy(PURE_PLAINTEXT_WIRE_FORMAT_POLICY)
                .use_ratchet_tree_extension(true)
                .build();
            let group = StagedWelcome::new_from_welcome(&c.provider, &config, welcome, None)
                .map_err(|e| err("welcome", e))?
                .into_group(&c.provider)
                .map_err(|e| err("join", e))?;
            Ok(group.group_id().as_slice().to_vec())
        },
        bytes_out,
    )
}

/// `send(client, group_id, plaintext)` → an application message.
#[rustler::nif]
fn send<'a>(
    env: Env<'a>,
    client: ResourceArc<ClientRef>,
    group_id: Binary<'a>,
    plaintext: Binary<'a>,
) -> Term<'a> {
    with(
        env,
        &client,
        |c| {
            let mut group = c.group(group_id.as_slice())?;
            let message = group
                .create_message(&c.provider, &c.signer, plaintext.as_slice())
                .map_err(|e| err("send", e))?;
            serialize(&message)
        },
        bytes_out,
    )
}

enum Processed {
    Commit(u64),
    Application(Vec<u8>),
}

/// `process(client, group_id, message)` → `{:commit, new_epoch}` after it
/// merges a commit from another member, or `{:application, plaintext}`.
#[rustler::nif]
fn process<'a>(
    env: Env<'a>,
    client: ResourceArc<ClientRef>,
    group_id: Binary<'a>,
    message: Binary<'a>,
) -> Term<'a> {
    with(
        env,
        &client,
        |c| {
            let mut group = c.group(group_id.as_slice())?;
            let protocol = message_in(message.as_slice())?
                .try_into_protocol_message()
                .map_err(|e| err("not a protocol message", e))?;
            let processed = group
                .process_message(&c.provider, protocol)
                .map_err(|e| err("process", e))?;
            match processed.into_content() {
                ProcessedMessageContent::StagedCommitMessage(staged) => {
                    group
                        .merge_staged_commit(&c.provider, *staged)
                        .map_err(|e| err("merge", e))?;
                    Ok(Processed::Commit(group.epoch().as_u64()))
                }
                ProcessedMessageContent::ApplicationMessage(app) => {
                    Ok(Processed::Application(app.into_bytes()))
                }
                _ => Err("unexpected message content".to_string()),
            }
        },
        |env, processed| match processed {
            Processed::Commit(epoch) => (atoms::commit(), epoch).encode(env),
            Processed::Application(bytes) => (atoms::application(), bin(env, &bytes)).encode(env),
        },
    )
}

// -- The real client core -------------------------------------------------
//
// A device that runs `famichat_mls_core` through its JSON host interface,
// as the browser will. The test host (`Famichat.CoreHost`) moves the JSON
// between it and the server's API.

type Core = famichat_mls_core::host::Client<famichat_mls_core::store::DeviceProvider>;

/// A core device behind a lock, so that Elixir can hold it as a reference.
pub struct CoreRef(Mutex<Core>);

#[rustler::resource_impl]
impl rustler::Resource for CoreRef {}

fn with_core<'a>(
    env: Env<'a>,
    core: &ResourceArc<CoreRef>,
    f: impl FnOnce(&mut Core) -> Result<String, String>,
) -> Term<'a> {
    let result = match core.0.lock() {
        Ok(mut guard) => f(&mut guard).map(|text| text.encode(env)),
        Err(_) => Err("core lock poisoned".to_string()),
    };
    reply(env, result)
}

/// `core_new(device_id, user_id)` → a core device (UUID strings).
#[rustler::nif]
fn core_new<'a>(env: Env<'a>, device_id: String, user_id: String) -> Term<'a> {
    let result = Core::new(Default::default(), &device_id, &user_id)
        .map(|core| ResourceArc::new(CoreRef(Mutex::new(core))).encode(env))
        .map_err(|e| err("core", e));
    reply(env, result)
}

/// `core_key_package(core, now, last_resort)` → a KeyPackage, base64.
#[rustler::nif]
fn core_key_package<'a>(
    env: Env<'a>,
    core: ResourceArc<CoreRef>,
    now: u64,
    last_resort: bool,
) -> Term<'a> {
    with_core(env, &core, |c| {
        c.key_package(now, last_resort)
            .map_err(|e| err("key package", e))
    })
}

/// `core_step(core, conversation_id, now, event_json)` → the outputs, JSON.
#[rustler::nif]
fn core_step<'a>(
    env: Env<'a>,
    core: ResourceArc<CoreRef>,
    conversation_id: String,
    now: u64,
    event: String,
) -> Term<'a> {
    with_core(env, &core, |c| {
        c.step(&conversation_id, now, &event)
            .map_err(|e| err("step", e))
    })
}

/// `core_save(core)` → everything the device keeps, JSON.
#[rustler::nif]
fn core_save<'a>(env: Env<'a>, core: ResourceArc<CoreRef>) -> Term<'a> {
    with_core(env, &core, |c| Ok(c.save()))
}

/// `core_load(saved)` → the core device that `core_save` wrote.
#[rustler::nif]
fn core_load<'a>(env: Env<'a>, saved: String) -> Term<'a> {
    let result = Core::load(&saved)
        .map(|core| ResourceArc::new(CoreRef(Mutex::new(core))).encode(env))
        .map_err(|e| err("load", e));
    reply(env, result)
}

rustler::init!("Elixir.Famichat.MlsTestClient");
