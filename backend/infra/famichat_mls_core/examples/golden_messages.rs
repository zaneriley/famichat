//! Golden bytes for the server's MLS header reader.
//!
//! The Phoenix server never decrypts an MLS message, but it reads the clear
//! header of each one (`Famichat.Chat.MlsHeader`). This example makes
//! real OpenMLS messages at known epochs and writes them, with the values the
//! reader must find, to
//! `backend/test/support/fixtures/mls/golden_messages.json`. It also writes
//! the GroupInfo of epoch 0, which the server needs with the first commit
//! (step S3), so that the fixture's commits can be sent to a real server
//! (`scripts/mls_delivery_demo.sh`).
//!
//! Run from `backend/infra`:
//!
//! ```text
//! cargo run -p famichat_mls_core --example golden_messages
//! ```
//!
//! The keys are random, so every run writes different bytes. The fixture in
//! the repository is one committed run; regenerate it only when the wire
//! format decision changes.
//!
//! Wire format (ADR 013): a commit is a `PublicMessage`, an application
//! message is a `PrivateMessage`. The MLS group id is the 16 raw bytes of the
//! conversation UUID.

use std::{env, fs, path::PathBuf};

use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use openmls::prelude::{tls_codec::Serialize as _, *};
use openmls_basic_credential::SignatureKeyPair;
use openmls_rust_crypto::OpenMlsRustCrypto;
use serde_json::{json, Value};

const CIPHERSUITE: Ciphersuite = Ciphersuite::MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519;

/// The conversation id of the fixture, as text and as the 16 bytes that are
/// the MLS group id.
const CONVERSATION_ID: &str = "0f1e2d3c-4b5a-4978-8695-a4b3c2d1e0f9";
const GROUP_ID: [u8; 16] = [
    0x0f, 0x1e, 0x2d, 0x3c, 0x4b, 0x5a, 0x49, 0x78, 0x86, 0x95, 0xa4, 0xb3, 0xc2, 0xd1, 0xe0, 0xf9,
];

/// Authenticated data longer than 63 bytes, so that its length needs a
/// two-byte variable-length integer (RFC 9420, section 2.1.2).
const LONG_AAD: [u8; 80] = [0xa5; 80];

struct Device {
    provider: OpenMlsRustCrypto,
    signer: SignatureKeyPair,
    credential: CredentialWithKey,
}

impl Device {
    fn new(identity: &str) -> Result<Self, String> {
        let provider = OpenMlsRustCrypto::default();
        let signer = SignatureKeyPair::new(CIPHERSUITE.signature_algorithm())
            .map_err(|e| format!("signer: {e:?}"))?;
        signer
            .store(provider.storage())
            .map_err(|e| format!("store signer: {e:?}"))?;
        let credential = CredentialWithKey {
            credential: BasicCredential::new(identity.as_bytes().to_vec()).into(),
            signature_key: signer.public().into(),
        };
        Ok(Self {
            provider,
            signer,
            credential,
        })
    }
}

fn bytes_of(message: &MlsMessageOut) -> Result<Vec<u8>, String> {
    message
        .tls_serialize_detached()
        .map_err(|e| format!("serialize: {e:?}"))
}

fn entry(name: &str, kind: &str, wire_format: &str, epoch: u64, aad: &[u8], bytes: &[u8]) -> Value {
    json!({
        "name": name,
        "kind": kind,
        "wire_format": wire_format,
        "content_type": kind,
        "epoch": epoch,
        "group_id_hex": hex(&GROUP_ID),
        "authenticated_data_bytes": aad.len(),
        "bytes": B64.encode(bytes),
    })
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn run() -> Result<Value, String> {
    let alice = Device::new("alice-device")?;
    let bob = Device::new("bob-device")?;

    // Bob's KeyPackage, as he would upload it to the server.
    let bob_bundle = KeyPackage::builder()
        .build(
            CIPHERSUITE,
            &bob.provider,
            &bob.signer,
            bob.credential.clone(),
        )
        .map_err(|e| format!("key package: {e:?}"))?;
    let bob_key_package = bob_bundle.key_package().clone();
    let key_package_bytes = bytes_of(&MlsMessageOut::from(bob_key_package.clone()))?;
    let key_package_not_after = bob_key_package.life_time().not_after();

    // Bob's last-resort KeyPackage (same client, so the same signature key),
    // and a KeyPackage of Alice's device.
    let bob_last_resort = KeyPackage::builder()
        .mark_as_last_resort()
        .build(
            CIPHERSUITE,
            &bob.provider,
            &bob.signer,
            bob.credential.clone(),
        )
        .map_err(|e| format!("last-resort key package: {e:?}"))?;
    let last_resort_bytes = bytes_of(&MlsMessageOut::from(bob_last_resort.key_package().clone()))?;
    let alice_bundle = KeyPackage::builder()
        .build(
            CIPHERSUITE,
            &alice.provider,
            &alice.signer,
            alice.credential.clone(),
        )
        .map_err(|e| format!("key package: {e:?}"))?;
    let alice_key_package_bytes =
        bytes_of(&MlsMessageOut::from(alice_bundle.key_package().clone()))?;

    // Commits go out as PublicMessage, application messages as PrivateMessage.
    let config = MlsGroupCreateConfig::builder()
        .ciphersuite(CIPHERSUITE)
        .wire_format_policy(PURE_PLAINTEXT_WIRE_FORMAT_POLICY)
        .use_ratchet_tree_extension(true)
        .build();

    let mut group = MlsGroup::new_with_group_id(
        &alice.provider,
        &alice.signer,
        &config,
        GroupId::from_slice(&GROUP_ID),
        alice.credential.clone(),
    )
    .map_err(|e| format!("create group: {e:?}"))?;

    // The GroupInfo of epoch 0, with the ratchet tree. The server starts its
    // public state of the group from it, with the first commit (step S3).
    let group_info = group
        .export_group_info(alice.provider.crypto(), &alice.signer, true)
        .map_err(|e| format!("group info: {e:?}"))?;
    let group_info_bytes = bytes_of(&group_info)?;

    let mut messages = Vec::new();

    // Epoch 0: Alice adds Bob. One commit and one Welcome.
    let epoch = group.epoch().as_u64();
    let (commit, welcome, _group_info) = group
        .add_members(&alice.provider, &alice.signer, &[bob_key_package])
        .map_err(|e| format!("add members: {e:?}"))?;
    group
        .merge_pending_commit(&alice.provider)
        .map_err(|e| format!("merge: {e:?}"))?;
    messages.push(entry(
        "commit that adds a device",
        "commit",
        "public_message",
        epoch,
        &[],
        &bytes_of(&commit)?,
    ));
    let welcome_bytes = bytes_of(&welcome)?;

    // Epoch 1: an application message.
    let epoch = group.epoch().as_u64();
    let application = group
        .create_message(&alice.provider, &alice.signer, b"golden plain text marker")
        .map_err(|e| format!("create message: {e:?}"))?;
    messages.push(entry(
        "application message",
        "application",
        "private_message",
        epoch,
        &[],
        &bytes_of(&application)?,
    ));

    // Epoch 1: an application message with long authenticated data.
    group.set_aad(LONG_AAD.to_vec());
    let application = group
        .create_message(&alice.provider, &alice.signer, b"golden plain text marker")
        .map_err(|e| format!("create message: {e:?}"))?;
    messages.push(entry(
        "application message with long authenticated data",
        "application",
        "private_message",
        epoch,
        &LONG_AAD,
        &bytes_of(&application)?,
    ));

    // Epoch 1: Alice removes Bob, again with long authenticated data. OpenMLS
    // clears the authenticated data after each message, so it is set again.
    group.set_aad(LONG_AAD.to_vec());
    let (commit, _welcome, _group_info) = group
        .remove_members(&alice.provider, &alice.signer, &[LeafNodeIndex::new(1)])
        .map_err(|e| format!("remove members: {e:?}"))?;
    group
        .merge_pending_commit(&alice.provider)
        .map_err(|e| format!("merge: {e:?}"))?;
    messages.push(entry(
        "commit that removes a device, with long authenticated data",
        "commit",
        "public_message",
        epoch,
        &LONG_AAD,
        &bytes_of(&commit)?,
    ));

    // Epoch 2: an application message after the removal.
    let epoch = group.epoch().as_u64();
    let application = group
        .create_message(&alice.provider, &alice.signer, b"golden plain text marker")
        .map_err(|e| format!("create message: {e:?}"))?;
    messages.push(entry(
        "application message after a removal",
        "application",
        "private_message",
        epoch,
        &[],
        &bytes_of(&application)?,
    ));

    Ok(json!({
        "generator": "backend/infra/famichat_mls_core/examples/golden_messages.rs",
        "openmls": "0.10.0-rc.1",
        "cipher_suite": 1,
        "conversation_id": CONVERSATION_ID,
        "group_id_hex": hex(&GROUP_ID),
        "plain_text_marker": "golden plain text marker",
        "messages": messages,
        "group_info": {
            "wire_format": "group_info",
            "epoch": 0,
            "bytes": B64.encode(&group_info_bytes),
        },
        "welcome": {
            "wire_format": "welcome",
            "bytes": B64.encode(&welcome_bytes),
        },
        "key_package": {
            "wire_format": "key_package",
            "bytes": B64.encode(&key_package_bytes),
            "signature_key": B64.encode(bob.signer.public()),
            "credential_type": 1,
            "credential_identity": "bob-device",
            "not_after": key_package_not_after,
        },
        "last_resort_key_package": {
            "wire_format": "key_package",
            "bytes": B64.encode(&last_resort_bytes),
            "signature_key": B64.encode(bob.signer.public()),
            "credential_identity": "bob-device",
        },
        "sender_key_package": {
            "wire_format": "key_package",
            "bytes": B64.encode(&alice_key_package_bytes),
            "signature_key": B64.encode(alice.signer.public()),
            "credential_identity": "alice-device",
        },
    }))
}

fn main() {
    let output = env::args().nth(1).map(PathBuf::from).unwrap_or_else(|| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../../test/support/fixtures/mls/golden_messages.json")
    });

    let fixture = match run() {
        Ok(fixture) => fixture,
        Err(reason) => {
            eprintln!("golden_messages: {reason}");
            std::process::exit(1);
        }
    };

    if let Some(parent) = output.parent() {
        fs::create_dir_all(parent).expect("create fixture directory");
    }
    let mut text = serde_json::to_string_pretty(&fixture).expect("fixture is JSON");
    text.push('\n');
    fs::write(&output, text).expect("write fixture");
    println!("wrote {}", output.display());
}
