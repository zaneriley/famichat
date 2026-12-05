//! The server checks against real OpenMLS clients.

#![allow(
    clippy::disallowed_types,
    reason = "the tests play the clients, which hold keys and private group state"
)]

use famichat_mls_validator::check::{self, Error, CIPHERSUITE};
use openmls::prelude::{tls_codec::Serialize as _, *};
use openmls_basic_credential::SignatureKeyPair;
use openmls_rust_crypto::OpenMlsRustCrypto;

const GROUP_ID: [u8; 16] = [7; 16];

struct Device {
    provider: OpenMlsRustCrypto,
    signer: SignatureKeyPair,
    credential: CredentialWithKey,
}

impl Device {
    fn new(name: &str) -> Self {
        let provider = OpenMlsRustCrypto::default();
        let signer = SignatureKeyPair::new(CIPHERSUITE.signature_algorithm()).unwrap();
        signer.store(provider.storage()).unwrap();
        let credential = CredentialWithKey {
            credential: BasicCredential::new(name.as_bytes().to_vec()).into(),
            signature_key: signer.public().into(),
        };
        Self {
            provider,
            signer,
            credential,
        }
    }

    fn key(&self) -> Vec<u8> {
        self.signer.public().to_vec()
    }

    fn key_package(&self) -> KeyPackage {
        self.key_package_of(CIPHERSUITE)
    }

    fn key_package_of(&self, suite: Ciphersuite) -> KeyPackage {
        KeyPackage::builder()
            .build(suite, &self.provider, &self.signer, self.credential.clone())
            .unwrap()
            .key_package()
            .clone()
    }

    fn group(&self, group_id: &[u8]) -> MlsGroup {
        self.group_of(group_id, CIPHERSUITE)
    }

    fn group_of(&self, group_id: &[u8], suite: Ciphersuite) -> MlsGroup {
        let config = MlsGroupCreateConfig::builder()
            .ciphersuite(suite)
            .wire_format_policy(PURE_PLAINTEXT_WIRE_FORMAT_POLICY)
            .use_ratchet_tree_extension(true)
            .build();
        MlsGroup::new_with_group_id(
            &self.provider,
            &self.signer,
            &config,
            GroupId::from_slice(group_id),
            self.credential.clone(),
        )
        .unwrap()
    }

    fn group_info(&self, group: &MlsGroup) -> Vec<u8> {
        bytes(
            &group
                .export_group_info(self.provider.crypto(), &self.signer, true)
                .unwrap(),
        )
    }

    fn join(&self, welcome: &MlsMessageOut) -> MlsGroup {
        let welcome = match MlsMessageIn::tls_deserialize_exact(bytes(welcome))
            .unwrap()
            .extract()
        {
            MlsMessageBodyIn::Welcome(welcome) => welcome,
            _ => panic!("not a welcome"),
        };
        let config = MlsGroupJoinConfig::builder()
            .wire_format_policy(PURE_PLAINTEXT_WIRE_FORMAT_POLICY)
            .use_ratchet_tree_extension(true)
            .build();
        StagedWelcome::new_from_welcome(&self.provider, &config, welcome, None)
            .unwrap()
            .into_group(&self.provider)
            .unwrap()
    }
}

use openmls::prelude::tls_codec::Deserialize as _;

fn bytes(message: &MlsMessageOut) -> Vec<u8> {
    message.tls_serialize_detached().unwrap()
}

fn key_package_bytes(key_package: &KeyPackage) -> Vec<u8> {
    bytes(&MlsMessageOut::from(key_package.clone()))
}

/// Alice's group with Bob in it, as the server sees it after the first
/// commit.
struct World {
    alice: Device,
    bob: Device,
    alice_group: MlsGroup,
    bob_group: MlsGroup,
    state: Vec<u8>,
}

fn world() -> World {
    let alice = Device::new("alice");
    let bob = Device::new("bob");
    let mut alice_group = alice.group(&GROUP_ID);

    let (state, _) = check::start_group(&alice.group_info(&alice_group)).unwrap();
    let (commit, welcome, _) = alice_group
        .add_members(&alice.provider, &alice.signer, &[bob.key_package()])
        .unwrap();
    let (state, _) = check::apply_commit(&state, &bytes(&commit)).unwrap();
    alice_group.merge_pending_commit(&alice.provider).unwrap();
    let bob_group = bob.join(&welcome);

    World {
        alice,
        bob,
        alice_group,
        bob_group,
        state,
    }
}

#[test]
fn a_valid_key_package_is_accepted_and_read() {
    let bob = Device::new("bob");
    let info = check::check_key_package(&key_package_bytes(&bob.key_package())).unwrap();
    assert_eq!(info.signature_key, bob.key());
    assert_eq!(info.credential, b"bob".to_vec());
    assert!(info.not_after > 0);
}

#[test]
fn a_key_package_with_a_changed_byte_is_refused() {
    let bob = Device::new("bob");
    let good = key_package_bytes(&bob.key_package());
    // Change each byte of the signed content in turn: every change must be
    // refused (as malformed or invalid), never accepted.
    let mut accepted = 0;
    for at in 4..good.len() {
        let mut bad = good.clone();
        bad[at] ^= 0x01;
        if check::check_key_package(&bad).is_ok() {
            accepted += 1;
        }
    }
    assert_eq!(accepted, 0);
}

/// The classical suite of version 1 (0x0001, X25519 only). A real KeyPackage
/// and a real GroupInfo of it, with valid signatures, are refused (SEC-05).
const CLASSICAL: Ciphersuite = Ciphersuite::MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519;

// req: SEC-05
#[test]
fn the_suite_is_the_hybrid_post_quantum_suite() {
    assert_eq!(
        CIPHERSUITE,
        Ciphersuite::MLS_128_MLKEM768X25519_AES128GCM_SHA256_Ed25519
    );
    assert_eq!(
        CIPHERSUITE.hpke_kem_algorithm(),
        HpkeKemType::XWingKemDraft6
    );
}

// req: SEC-05
#[test]
fn a_key_package_of_the_classical_suite_is_refused() {
    let alice = Device::new("alice");
    let classical = key_package_bytes(&alice.key_package_of(CLASSICAL));
    assert!(matches!(
        check::check_key_package(&classical),
        Err(Error::WrongCiphersuite)
    ));
}

// req: SEC-05
#[test]
fn a_group_info_of_the_classical_suite_is_refused() {
    let alice = Device::new("alice");
    let group = alice.group_of(&GROUP_ID, CLASSICAL);
    assert!(matches!(
        check::start_group(&alice.group_info(&group)),
        Err(Error::WrongCiphersuite)
    ));
}

#[test]
fn a_group_info_is_not_a_key_package() {
    let alice = Device::new("alice");
    let group = alice.group(&GROUP_ID);
    assert_eq!(
        check::check_key_package(&alice.group_info(&group)),
        Err(Error::WrongKind)
    );
}

#[test]
fn start_reads_the_one_member() {
    let alice = Device::new("alice");
    let group = alice.group(&GROUP_ID);
    let (_state, summary) = check::start_group(&alice.group_info(&group)).unwrap();
    assert_eq!(summary.group_id, GROUP_ID.to_vec());
    assert_eq!(summary.epoch, 0);
    assert_eq!(summary.members, vec![alice.key()]);
}

#[test]
fn start_refuses_a_group_info_with_a_bad_signature() {
    let alice = Device::new("alice");
    let group = alice.group(&GROUP_ID);
    let mut info = alice.group_info(&group);
    let last = info.len() - 1;
    info[last] ^= 0x01;
    assert!(matches!(check::start_group(&info), Err(Error::Invalid(_))));
}

#[test]
fn a_commit_that_adds_a_device_says_who_it_added() {
    let alice = Device::new("alice");
    let bob = Device::new("bob");
    let mut group = alice.group(&GROUP_ID);
    let (state, _) = check::start_group(&alice.group_info(&group)).unwrap();

    let (commit, _welcome, _) = group
        .add_members(&alice.provider, &alice.signer, &[bob.key_package()])
        .unwrap();
    let (_state, summary) = check::apply_commit(&state, &bytes(&commit)).unwrap();

    assert_eq!(summary.epoch, 0);
    assert_eq!(summary.new_epoch, 1);
    assert_eq!(summary.sender, alice.key());
    assert_eq!(summary.added, vec![bob.key()]);
    assert!(summary.removed.is_empty());
    assert_eq!(summary.members, vec![alice.key(), bob.key()]);
}

#[test]
fn a_commit_that_removes_a_device_says_who_it_removed() {
    let mut w = world();
    let (commit, _, _) = w
        .alice_group
        .remove_members(&w.alice.provider, &w.alice.signer, &[LeafNodeIndex::new(1)])
        .unwrap();
    let (_state, summary) = check::apply_commit(&w.state, &bytes(&commit)).unwrap();
    assert_eq!(summary.sender, w.alice.key());
    assert_eq!(summary.removed, vec![w.bob.key()]);
    assert!(summary.added.is_empty());
    assert_eq!(summary.members, vec![w.alice.key()]);
}

#[test]
fn a_member_other_than_the_creator_can_commit() {
    let mut w = world();
    let bundle = w
        .bob_group
        .self_update(
            &w.bob.provider,
            &w.bob.signer,
            LeafNodeParameters::default(),
        )
        .unwrap();
    let (_state, summary) = check::apply_commit(&w.state, &bytes(bundle.commit())).unwrap();
    assert_eq!(summary.sender, w.bob.key());
    assert_eq!(summary.members, vec![w.alice.key(), w.bob.key()]);
}

#[test]
fn the_same_commit_twice_is_for_an_old_epoch() {
    let mut w = world();
    let bundle = w
        .alice_group
        .self_update(
            &w.alice.provider,
            &w.alice.signer,
            LeafNodeParameters::default(),
        )
        .unwrap();
    let commit = bytes(bundle.commit());
    let (state, _) = check::apply_commit(&w.state, &commit).unwrap();
    assert_eq!(check::apply_commit(&state, &commit), Err(Error::WrongEpoch));
}

#[test]
fn a_commit_with_any_changed_byte_is_refused() {
    let mut w = world();
    let bundle = w
        .alice_group
        .self_update(
            &w.alice.provider,
            &w.alice.signer,
            LeafNodeParameters::default(),
        )
        .unwrap();
    let good = bytes(bundle.commit());
    assert!(check::apply_commit(&w.state, &good).is_ok());

    let mut accepted = Vec::new();
    for at in 0..good.len() {
        let mut bad = good.clone();
        bad[at] ^= 0x01;
        if check::apply_commit(&w.state, &bad).is_ok() {
            accepted.push(at);
        }
    }

    // The message ends with two 32-byte MACs, each after a length byte:
    // the confirmation tag, then the membership tag. Both are keyed by
    // secrets of the epoch, which only members have, so the server cannot
    // check them (RFC 9420, sections 6.2 and 8.1). The members refuse a commit
    // with a bad tag. Every other byte must be checked here.
    let n = good.len();
    assert_eq!(good[n - 66], 32, "length of the confirmation tag");
    assert_eq!(good[n - 33], 32, "length of the membership tag");
    let tags: Vec<usize> = (n - 65..n - 33).chain(n - 32..n).collect();
    assert_eq!(accepted, tags, "unchecked bytes other than the two MACs");
}

#[test]
fn a_commit_signed_by_a_device_outside_the_group_is_refused() {
    let w = world();
    // Mallory makes her own group with the same group id and brings it to the
    // same epoch, then commits. Her commit names a leaf of the real group but
    // is not signed by its key and has no valid membership tag.
    let mallory = Device::new("mallory");
    let eve = Device::new("eve");
    let mut fake = mallory.group(&GROUP_ID);
    fake.add_members(&mallory.provider, &mallory.signer, &[eve.key_package()])
        .unwrap();
    fake.merge_pending_commit(&mallory.provider).unwrap();
    let bundle = fake
        .self_update(
            &mallory.provider,
            &mallory.signer,
            LeafNodeParameters::default(),
        )
        .unwrap();

    assert!(matches!(
        check::apply_commit(&w.state, &bytes(bundle.commit())),
        Err(Error::Invalid(_))
    ));
}

#[test]
fn a_commit_for_another_group_is_refused() {
    let w = world();
    let other = Device::new("alice2");
    let carol = Device::new("carol");
    let mut group = other.group(&[9; 16]);
    let (commit, _, _) = group
        .add_members(&other.provider, &other.signer, &[carol.key_package()])
        .unwrap();
    assert_eq!(
        check::apply_commit(&w.state, &bytes(&commit)),
        Err(Error::WrongGroup)
    );
}

#[test]
fn an_application_message_is_not_a_commit() {
    let mut w = world();
    let config = MlsGroupJoinConfig::builder()
        .wire_format_policy(PURE_CIPHERTEXT_WIRE_FORMAT_POLICY)
        .build();
    w.alice_group
        .set_configuration(w.alice.provider.storage(), &config)
        .unwrap();
    let message = w
        .alice_group
        .create_message(&w.alice.provider, &w.alice.signer, b"hello")
        .unwrap();
    assert_eq!(
        check::apply_commit(&w.state, &bytes(&message)),
        Err(Error::WrongKind)
    );
}

#[test]
fn a_device_that_changes_its_signature_key_is_refused() {
    let mut w = world();
    let new_signer = SignatureKeyPair::new(CIPHERSUITE.signature_algorithm()).unwrap();
    new_signer.store(w.alice.provider.storage()).unwrap();
    let new_credential = CredentialWithKey {
        credential: BasicCredential::new(b"alice".to_vec()).into(),
        signature_key: new_signer.public().into(),
    };
    let bundle = w
        .alice_group
        .self_update_with_new_signer(
            &w.alice.provider,
            &w.alice.signer,
            NewSignerBundle {
                signer: &new_signer,
                credential_with_key: new_credential,
            },
            LeafNodeParameters::default(),
        )
        .unwrap();
    assert_eq!(
        check::apply_commit(&w.state, &bytes(bundle.commit())),
        Err(Error::SignatureKeyChanged)
    );
}

#[test]
fn a_group_context_extensions_proposal_is_refused() {
    let mut w = world();
    let bundle = w
        .alice_group
        .commit_builder()
        .propose_group_context_extensions(Extensions::empty())
        .unwrap()
        .load_psks(w.alice.provider.storage())
        .unwrap()
        .build(
            w.alice.provider.rand(),
            w.alice.provider.crypto(),
            &w.alice.signer,
            |_| true,
        )
        .unwrap()
        .stage_commit(&w.alice.provider)
        .unwrap();
    assert_eq!(
        check::apply_commit(&w.state, &bytes(bundle.commit())),
        Err(Error::UnsupportedProposal)
    );
}

#[test]
fn the_state_follows_many_commits_and_has_stable_bytes() {
    let mut w = world();
    let mut state = w.state.clone();
    for round in 0..20 {
        let (group, device) = if round % 2 == 0 {
            (&mut w.alice_group, &w.alice)
        } else {
            (&mut w.bob_group, &w.bob)
        };
        let bundle = group
            .self_update(
                &device.provider,
                &device.signer,
                LeafNodeParameters::default(),
            )
            .unwrap();
        let commit = bytes(bundle.commit());
        group.merge_pending_commit(&device.provider).unwrap();
        let (next, summary) = check::apply_commit(&state, &commit).unwrap();
        assert_eq!(summary.new_epoch, round as u64 + 2);

        // The other device reads the same commit.
        let (other_group, other) = if round % 2 == 0 {
            (&mut w.bob_group, &w.bob)
        } else {
            (&mut w.alice_group, &w.alice)
        };
        let message = MlsMessageIn::tls_deserialize_exact(&commit)
            .unwrap()
            .try_into_protocol_message()
            .unwrap();
        let processed = other_group
            .process_message(&other.provider, message)
            .unwrap();
        if let ProcessedMessageContent::StagedCommitMessage(staged) = processed.into_content() {
            other_group
                .merge_staged_commit(&other.provider, *staged)
                .unwrap();
        }

        // The same input gives the same bytes.
        assert_eq!(check::apply_commit(&state, &commit).unwrap().0, next);
        state = next;
    }
    let summary = check::group_summary(&state).unwrap();
    assert_eq!(summary.epoch, 21);
    assert_eq!(summary.members, vec![w.alice.key(), w.bob.key()]);
}

#[test]
fn a_damaged_state_is_a_server_fault() {
    let w = world();
    let mut state = w.state.clone();
    state.truncate(state.len() - 1);
    assert!(matches!(
        check::group_summary(&state),
        Err(Error::BadState(_))
    ));
    assert!(matches!(
        check::group_summary(&[2, 0, 0]),
        Err(Error::BadState(_))
    ));
}
