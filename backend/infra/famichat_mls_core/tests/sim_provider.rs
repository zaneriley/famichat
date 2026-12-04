//! Tests of `SimProvider` alone: it works with the stock provider, and its
//! random bytes are a function of (device seed, restart incarnation).

#[path = "support/sim/mod.rs"]
mod sim;

use openmls_rust_crypto::OpenMlsRustCrypto;
use openmls_traits::{
    crypto::OpenMlsCrypto,
    random::OpenMlsRand,
    types::{HpkeConfig, SignatureScheme},
    OpenMlsProvider,
};
use sim::{provider::CIPHERSUITE, Recorder, SimClock, SimProvider, SimRng};

fn hpke_config() -> HpkeConfig {
    HpkeConfig(
        CIPHERSUITE.hpke_kem_algorithm(),
        CIPHERSUITE.hpke_kdf_algorithm(),
        CIPHERSUITE.hpke_aead_algorithm(),
    )
}

fn sim(seed: u64, incarnation: u32) -> SimProvider {
    SimProvider::new("device", seed, incarnation, Recorder::new())
}

const INFO: &[u8] = b"info";
const AAD: &[u8] = b"aad";
const PLAIN: &[u8] = b"a path secret";

#[test]
fn hpke_seal_by_sim_opens_with_stock_provider_and_the_reverse() {
    let stock = OpenMlsRustCrypto::default();
    let sim = sim(1, 0);
    let recipient = stock
        .crypto()
        .derive_hpke_keypair(hpke_config(), &[7u8; 32])
        .expect("recipient key");

    // Sim seals, stock opens.
    let sealed = sim
        .crypto()
        .hpke_seal(hpke_config(), &recipient.public, INFO, AAD, PLAIN)
        .expect("sim seal");
    let opened = stock
        .crypto()
        .hpke_open(hpke_config(), &sealed, &recipient.private, INFO, AAD)
        .expect("stock open");
    assert_eq!(opened, PLAIN);

    // Stock seals, sim opens.
    let sealed = stock
        .crypto()
        .hpke_seal(hpke_config(), &recipient.public, INFO, AAD, PLAIN)
        .expect("stock seal");
    let opened = sim
        .crypto()
        .hpke_open(hpke_config(), &sealed, &recipient.private, INFO, AAD)
        .expect("sim open");
    assert_eq!(opened, PLAIN);

    // A wrong aad must fail, so the test above does not pass for a trivial reason.
    let sealed = sim
        .crypto()
        .hpke_seal(hpke_config(), &recipient.public, INFO, AAD, PLAIN)
        .expect("sim seal");
    assert!(stock
        .crypto()
        .hpke_open(hpke_config(), &sealed, &recipient.private, INFO, b"other")
        .is_err());
}

#[test]
fn hpke_export_by_sim_matches_stock_receiver_and_the_reverse() {
    let stock = OpenMlsRustCrypto::default();
    let sim = sim(1, 0);
    let recipient = stock
        .crypto()
        .derive_hpke_keypair(hpke_config(), &[9u8; 32])
        .expect("recipient key");

    let (enc, sender_secret) = sim
        .crypto()
        .hpke_setup_sender_and_export(hpke_config(), &recipient.public, INFO, b"ctx", 32)
        .expect("sim sender");
    let receiver_secret = stock
        .crypto()
        .hpke_setup_receiver_and_export(hpke_config(), &enc, &recipient.private, INFO, b"ctx", 32)
        .expect("stock receiver");
    assert_eq!(sender_secret.to_vec(), receiver_secret.to_vec());

    let (enc, sender_secret) = stock
        .crypto()
        .hpke_setup_sender_and_export(hpke_config(), &recipient.public, INFO, b"ctx", 32)
        .expect("stock sender");
    let receiver_secret = sim
        .crypto()
        .hpke_setup_receiver_and_export(hpke_config(), &enc, &recipient.private, INFO, b"ctx", 32)
        .expect("sim receiver");
    assert_eq!(sender_secret.to_vec(), receiver_secret.to_vec());
}

#[test]
fn signature_key_from_sim_signs_and_stock_verifies() {
    let stock = OpenMlsRustCrypto::default();
    let sim = sim(1, 0);
    let (private, public) = sim
        .crypto()
        .signature_key_gen(SignatureScheme::ED25519)
        .expect("key");
    let signature = sim
        .crypto()
        .sign(SignatureScheme::ED25519, b"data", &private)
        .expect("sign");
    stock
        .crypto()
        .verify_signature(SignatureScheme::ED25519, b"data", &public, &signature)
        .expect("stock verifies");
}

/// All bytes that one provider gives for a fixed list of calls.
fn outputs(seed: u64, incarnation: u32) -> Vec<Vec<u8>> {
    let provider = sim(seed, incarnation);
    let recipient = provider
        .crypto()
        .derive_hpke_keypair(hpke_config(), &[7u8; 32])
        .expect("recipient key");
    let sealed = provider
        .crypto()
        .hpke_seal(hpke_config(), &recipient.public, INFO, AAD, PLAIN)
        .expect("seal");
    let (enc, exported) = provider
        .crypto()
        .hpke_setup_sender_and_export(hpke_config(), &recipient.public, INFO, b"ctx", 32)
        .expect("export");
    let (sig_private, sig_public) = provider
        .crypto()
        .signature_key_gen(SignatureScheme::ED25519)
        .expect("key");
    vec![
        sealed.kem_output.as_slice().to_vec(),
        sealed.ciphertext.as_slice().to_vec(),
        enc,
        exported.to_vec(),
        sig_private,
        sig_public,
        provider.rand().random_vec(32).expect("random"),
        provider
            .rand()
            .random_array::<16>()
            .expect("random")
            .to_vec(),
    ]
}

#[test]
fn same_seed_and_incarnation_give_the_same_bytes() {
    assert_eq!(outputs(42, 0), outputs(42, 0));
}

#[test]
fn a_new_seed_or_a_new_incarnation_changes_every_output() {
    let base = outputs(42, 0);
    for other in [outputs(43, 0), outputs(42, 1)] {
        for (i, (a, b)) in base.iter().zip(&other).enumerate() {
            assert_ne!(a, b, "output {i} did not change");
        }
    }
}

#[test]
fn hpke_seal_has_no_counter() {
    // The same call gives the same bytes at any position in the run. So the
    // order in which a thread pool makes the calls cannot change the result.
    let provider = sim(5, 0);
    let recipient = provider
        .crypto()
        .derive_hpke_keypair(hpke_config(), &[7u8; 32])
        .expect("recipient key");
    let seal = |plain: &[u8]| {
        let sealed = provider
            .crypto()
            .hpke_seal(hpke_config(), &recipient.public, INFO, AAD, plain)
            .expect("seal");
        (
            sealed.kem_output.as_slice().to_vec(),
            sealed.ciphertext.as_slice().to_vec(),
        )
    };
    let first = seal(b"one");
    let second = seal(b"two");
    assert_ne!(
        first.0, second.0,
        "a new plaintext gives a new ephemeral key"
    );
    assert_eq!(first, seal(b"one"));
    assert_eq!(second, seal(b"two"));
}

#[test]
fn recorder_counts_calls_and_finds_a_reused_key_and_nonce() {
    use openmls_traits::types::AeadType;
    let recorder = Recorder::new();
    let provider = SimProvider::new("device", 1, 0, recorder.clone());
    let key = [1u8; 16];
    let encrypt = |nonce: &[u8; 12]| {
        provider
            .crypto()
            .aead_encrypt(AeadType::Aes128Gcm, &key, b"m", nonce, b"")
            .expect("encrypt");
    };

    encrypt(&[0u8; 12]);
    encrypt(&[9u8; 12]);
    assert_eq!(recorder.counter("aead_encrypt"), 2);
    assert_eq!(recorder.key_reuses().len(), 1);
    assert_eq!(recorder.key_reuses()[0].len(), 2);
    assert!(recorder.key_nonce_reuses().is_empty());

    // The same nonce again.
    encrypt(&[0u8; 12]);
    assert_eq!(recorder.key_nonce_reuses().len(), 1);

    // A different key is a different entry.
    provider
        .crypto()
        .aead_encrypt(AeadType::Aes128Gcm, &[2u8; 16], b"m", &[0u8; 12], b"")
        .expect("encrypt");
    assert_eq!(recorder.key_reuses().len(), 1);
}

#[test]
fn clock_and_scheduler_rng_are_under_test_control() {
    let clock = SimClock::new();
    let start = clock.now_ms();
    clock.advance_ms(1_500);
    assert_eq!(clock.now_ms(), start + 1_500);
    assert_eq!(clock.now_secs(), (start + 1_500) / 1000);

    let draw = |seed: u64| {
        let mut rng = SimRng::from_seed(seed);
        let mut order: Vec<u32> = (0..10).collect();
        rng.shuffle(&mut order);
        (rng.next_u64(), rng.below(1000), rng.chance(1, 2), order)
    };
    assert_eq!(draw(3), draw(3));
    assert_ne!(draw(3), draw(4));
    let mut rng = SimRng::from_seed(3);
    assert!((0..1000).all(|_| rng.below(7) < 7));
}
