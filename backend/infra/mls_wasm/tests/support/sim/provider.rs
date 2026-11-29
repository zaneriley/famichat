//! `SimProvider`: an OpenMLS provider for tests. A run with it repeats exactly
//! from a seed.
//!
//! The stock provider (`OpenMlsRustCrypto` 0.7) has three sources of random
//! bytes that a test cannot seed. `SimProvider` replaces each one:
//!
//! - `OpenMlsRand` (init keys, path secrets, reuse guards): a ChaCha20 stream
//!   seeded from (device seed, restart incarnation). OpenMLS 0.10 calls it
//!   only from one thread, so the order of the calls is fixed.
//! - `signature_key_gen`: bytes from the same stream.
//! - `hpke_seal` and `hpke_setup_sender_and_export`: the stock provider makes a
//!   new hpke-rs PRNG from the system for each call. Here the ephemeral key is
//!   a hash of (device seed, incarnation, recipient key, info, aad, plaintext).
//!   It has no counter, because on native builds OpenMLS seals path secrets on
//!   a rayon thread pool and the order of those calls is not fixed.
//!
//! All other operations go to the stock `RustCrypto` unchanged. A new
//! incarnation gives a new stream, so a device that restarts does not repeat
//! random bytes.
//!
//! The provider also records each AEAD encryption, for property C5.

use std::{
    collections::{BTreeMap, HashMap},
    fmt,
    sync::{Arc, Mutex},
    thread::{self, ThreadId},
};

use hpke_rs::{Context, Hpke, Mode};
use hpke_rs_crypto::{
    types::{AeadAlgorithm, KdfAlgorithm, KemAlgorithm, TwoStageKdfAlgorithm},
    HpkeCrypto,
};
use hpke_rs_rust_crypto::HpkeRustCrypto;
use openmls::prelude::tls_codec::SecretVLBytes;
use openmls_memory_storage::MemoryStorage;
use openmls_rust_crypto::RustCrypto;
use openmls_traits::{
    crypto::OpenMlsCrypto,
    random::OpenMlsRand,
    types::{
        AeadType, Ciphersuite, CryptoError, ExporterSecret, HashType, HpkeAeadType, HpkeCiphertext,
        HpkeConfig, HpkeKdfType, HpkeKemType, HpkeKeyPair, SignatureScheme,
    },
    OpenMlsProvider,
};
use rand_chacha::{
    rand_core::{Rng, SeedableRng},
    ChaCha20Rng,
};

use super::hash_parts;

/// The one ciphersuite of the simulator: 0x0001.
pub const CIPHERSUITE: Ciphersuite = Ciphersuite::MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519;

// ---------------------------------------------------------------------------
// Recorder
// ---------------------------------------------------------------------------

/// One call of `aead_encrypt`. It holds hashes only, no key bytes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AeadUse {
    pub device: String,
    pub incarnation: u32,
    /// Hash of the key.
    pub key: [u8; 32],
    /// Hash of the key and the nonce.
    pub key_nonce: [u8; 32],
}

#[derive(Debug, Default)]
struct RecorderState {
    aead_uses: Vec<AeadUse>,
    counters: BTreeMap<&'static str, u64>,
}

/// Records the crypto calls of all devices that share it. One recorder lives
/// for a whole run, across all devices and all restarts.
#[derive(Debug, Default)]
pub struct Recorder {
    state: Mutex<RecorderState>,
}

impl Recorder {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    fn count(&self, op: &'static str) {
        let mut state = self.state.lock().expect("recorder lock");
        *state.counters.entry(op).or_insert(0) += 1;
    }

    fn record_aead(&self, device: &str, incarnation: u32, key: &[u8], nonce: &[u8]) {
        let entry = AeadUse {
            device: device.to_owned(),
            incarnation,
            key: hash_parts("famichat-sim/aead-key", &[key]),
            key_nonce: hash_parts("famichat-sim/aead-key-nonce", &[key, nonce]),
        };
        self.state
            .lock()
            .expect("recorder lock")
            .aead_uses
            .push(entry);
    }

    /// How many times each operation ran, by name.
    pub fn counters(&self) -> BTreeMap<&'static str, u64> {
        self.state.lock().expect("recorder lock").counters.clone()
    }

    pub fn counter(&self, op: &str) -> u64 {
        let state = self.state.lock().expect("recorder lock");
        state.counters.get(op).copied().unwrap_or(0)
    }

    /// All recorded AEAD encryptions. The order is the call order on one
    /// thread. OpenMLS 0.10 does not call `aead_encrypt` from its thread pool.
    pub fn aead_uses(&self) -> Vec<AeadUse> {
        self.state.lock().expect("recorder lock").aead_uses.clone()
    }

    fn groups(&self, pick: fn(&AeadUse) -> [u8; 32]) -> Vec<Vec<AeadUse>> {
        let mut by_hash: BTreeMap<[u8; 32], Vec<AeadUse>> = BTreeMap::new();
        for entry in self.aead_uses() {
            by_hash.entry(pick(&entry)).or_default().push(entry);
        }
        by_hash.into_values().filter(|g| g.len() > 1).collect()
    }

    /// Groups of encryptions that used the same key. This is the strong
    /// check for C5. It must always be empty: MLS uses each AEAD key one time.
    /// A message key comes from one step of a ratchet. The key of the Welcome
    /// comes from one joiner secret. The sender data key comes from a sample
    /// of the ciphertext that it protects.
    pub fn key_reuses(&self) -> Vec<Vec<AeadUse>> {
        self.groups(|e| e.key)
    }

    /// Groups of encryptions that used the same key and the same nonce. This
    /// is the weak check. It does not find a message key that a device used
    /// again after its state went back, because OpenMLS mixes four random
    /// bytes (the reuse guard) into each nonce.
    pub fn key_nonce_reuses(&self) -> Vec<Vec<AeadUse>> {
        self.groups(|e| e.key_nonce)
    }
}

// ---------------------------------------------------------------------------
// Crypto and rand
// ---------------------------------------------------------------------------

/// The error of the ordered random stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SimRandError {
    LockPoisoned,
}

impl fmt::Display for SimRandError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "the lock of the random stream is poisoned")
    }
}

impl std::error::Error for SimRandError {}

/// The crypto and rand part of `SimProvider`.
#[derive(Debug)]
pub struct SimCrypto {
    inner: RustCrypto,
    device: String,
    incarnation: u32,
    /// Hash of (device seed, incarnation). All random bytes come from it.
    stream_key: [u8; 32],
    ordered: Mutex<ChaCha20Rng>,
    /// The thread that made this provider. The ordered stream is read only
    /// from this thread.
    owner: ThreadId,
    recorder: Arc<Recorder>,
}

impl SimCrypto {
    fn new(device: &str, seed: u64, incarnation: u32, recorder: Arc<Recorder>) -> Self {
        let stream_key = hash_parts(
            "famichat-sim/stream",
            &[&seed.to_be_bytes(), &incarnation.to_be_bytes()],
        );
        let ordered_seed = hash_parts("famichat-sim/ordered", &[&stream_key]);
        Self {
            // `RustCrypto` seeds a private RNG from the system here. No call
            // below reaches a method that reads it.
            inner: RustCrypto::default(),
            device: device.to_owned(),
            incarnation,
            stream_key,
            ordered: Mutex::new(ChaCha20Rng::from_seed(ordered_seed)),
            owner: thread::current().id(),
            recorder,
        }
    }

    /// Reads the ordered stream. A read from a different thread would make
    /// the order depend on the scheduler, so it is a bug in the simulator.
    fn fill_ordered(&self, out: &mut [u8]) -> Result<(), SimRandError> {
        assert_eq!(
            thread::current().id(),
            self.owner,
            "the ordered random stream was read from a thread pool"
        );
        let mut rng = self
            .ordered
            .lock()
            .map_err(|_| SimRandError::LockPoisoned)?;
        rng.fill_bytes(out);
        Ok(())
    }

    /// The input key material of an HPKE ephemeral key. It is a function of
    /// the stream key and the inputs of the call, with no counter.
    fn hpke_ikm(&self, label: &str, pk_r: &[u8], parts: &[&[u8]]) -> [u8; 32] {
        let mut all: Vec<&[u8]> = vec![&self.stream_key, pk_r];
        all.extend_from_slice(parts);
        hash_parts(label, &all)
    }
}

/// Sets up an HPKE base-mode sender (RFC 9180) with a given ephemeral key
/// seed. hpke-rs 0.8 takes a caller PRNG (`Hpke::new_with_rng`), but the PRNG type of
/// its RustCrypto backend cannot be built from a seed. Only the libcrux backend
/// takes any RNG, and the simulator keeps the backend of production. So the
/// DHKEM step (section 4.1, `Encap`) is done here with the hpke-rs primitives.
/// The key schedule and the AEAD are those of hpke-rs.
fn hpke_sender(
    config: HpkeConfig,
    pk_r: &[u8],
    info: &[u8],
    ikm_e: &[u8; 32],
) -> Result<(Vec<u8>, Context<HpkeRustCrypto>), CryptoError> {
    let HpkeConfig(HpkeKemType::DhKem25519, HpkeKdfType::HkdfSha256, aead) = config else {
        return Err(CryptoError::UnsupportedCiphersuite);
    };
    let aead = match aead {
        HpkeAeadType::AesGcm128 => AeadAlgorithm::Aes128Gcm,
        _ => return Err(CryptoError::UnsupportedAeadAlgorithm),
    };
    let kem = KemAlgorithm::DhKem25519;
    let kdf = KdfAlgorithm::HkdfSha256;
    // `Hpke::new` seeds a PRNG from the system. No call below reads it.
    let hpke = Hpke::<HpkeRustCrypto>::new(Mode::Base, kem, kdf, aead);

    // skE, pkE = DeriveKeyPair(ikm_e)
    let (sk_e, pk_e) = hpke
        .derive_key_pair(ikm_e)
        .map_err(|_| CryptoError::SenderSetupError)?
        .into_keys();
    let enc = pk_e.as_slice().to_vec();

    // dh = DH(skE, pkR); shared_secret = ExtractAndExpand(dh, enc || pkR)
    let dh = HpkeRustCrypto::dh(kem, pk_r, sk_e.as_slice())
        .map_err(|_| CryptoError::InvalidPublicKey)?;
    let suite_id = [b"KEM".as_slice(), &(kem as u16).to_be_bytes()].concat();
    let labeled_ikm = [b"HPKE-v1".as_slice(), &suite_id, b"eae_prk", &dh].concat();
    let prk = HpkeRustCrypto::kdf_extract(TwoStageKdfAlgorithm::HkdfSha256, &[], &labeled_ikm)
        .map_err(|_| CryptoError::SenderSetupError)?;
    let secret_len = kem.shared_secret_len();
    let labeled_info = [
        (secret_len as u16).to_be_bytes().as_slice(),
        b"HPKE-v1",
        &suite_id,
        b"shared_secret",
        &enc,
        pk_r,
    ]
    .concat();
    let shared_secret = HpkeRustCrypto::kdf_expand(
        TwoStageKdfAlgorithm::HkdfSha256,
        &prk,
        &labeled_info,
        secret_len,
    )
    .map_err(|_| CryptoError::SenderSetupError)?;

    let context = hpke
        .key_schedule(&shared_secret, info, &[], &[])
        .map_err(|_| CryptoError::SenderSetupError)?;
    Ok((enc, context))
}

impl OpenMlsCrypto for SimCrypto {
    fn supports(&self, ciphersuite: Ciphersuite) -> Result<(), CryptoError> {
        if ciphersuite == CIPHERSUITE {
            Ok(())
        } else {
            Err(CryptoError::UnsupportedCiphersuite)
        }
    }

    fn supported_ciphersuites(&self) -> Vec<Ciphersuite> {
        vec![CIPHERSUITE]
    }

    fn hkdf_extract(
        &self,
        hash_type: HashType,
        salt: &[u8],
        ikm: &[u8],
    ) -> Result<SecretVLBytes, CryptoError> {
        self.recorder.count("hkdf_extract");
        self.inner.hkdf_extract(hash_type, salt, ikm)
    }

    fn hmac(
        &self,
        hash_type: HashType,
        key: &[u8],
        message: &[u8],
    ) -> Result<SecretVLBytes, CryptoError> {
        self.recorder.count("hmac");
        self.inner.hmac(hash_type, key, message)
    }

    fn hkdf_expand(
        &self,
        hash_type: HashType,
        prk: &[u8],
        info: &[u8],
        okm_len: usize,
    ) -> Result<SecretVLBytes, CryptoError> {
        self.recorder.count("hkdf_expand");
        self.inner.hkdf_expand(hash_type, prk, info, okm_len)
    }

    fn hash(&self, hash_type: HashType, data: &[u8]) -> Result<Vec<u8>, CryptoError> {
        self.recorder.count("hash");
        self.inner.hash(hash_type, data)
    }

    fn aead_encrypt(
        &self,
        alg: AeadType,
        key: &[u8],
        data: &[u8],
        nonce: &[u8],
        aad: &[u8],
    ) -> Result<Vec<u8>, CryptoError> {
        self.recorder.count("aead_encrypt");
        self.recorder
            .record_aead(&self.device, self.incarnation, key, nonce);
        self.inner.aead_encrypt(alg, key, data, nonce, aad)
    }

    fn aead_decrypt(
        &self,
        alg: AeadType,
        key: &[u8],
        ct_tag: &[u8],
        nonce: &[u8],
        aad: &[u8],
    ) -> Result<Vec<u8>, CryptoError> {
        self.recorder.count("aead_decrypt");
        self.inner.aead_decrypt(alg, key, ct_tag, nonce, aad)
    }

    /// The stock provider reads its private RNG here. This one takes the
    /// secret key bytes from the ordered stream of the device.
    fn signature_key_gen(&self, alg: SignatureScheme) -> Result<(Vec<u8>, Vec<u8>), CryptoError> {
        self.recorder.count("signature_key_gen");
        if alg != SignatureScheme::ED25519 {
            return Err(CryptoError::UnsupportedSignatureScheme);
        }
        let mut secret = [0u8; 32];
        self.fill_ordered(&mut secret)
            .map_err(|_| CryptoError::InsufficientRandomness)?;
        let signing_key = ed25519_dalek::SigningKey::from_bytes(&secret);
        let public = signing_key.verifying_key().to_bytes().to_vec();
        Ok((secret.to_vec(), public))
    }

    fn verify_signature(
        &self,
        alg: SignatureScheme,
        data: &[u8],
        pk: &[u8],
        signature: &[u8],
    ) -> Result<(), CryptoError> {
        self.recorder.count("verify_signature");
        self.inner.verify_signature(alg, data, pk, signature)
    }

    fn sign(&self, alg: SignatureScheme, data: &[u8], key: &[u8]) -> Result<Vec<u8>, CryptoError> {
        self.recorder.count("sign");
        self.inner.sign(alg, data, key)
    }

    fn hpke_seal(
        &self,
        config: HpkeConfig,
        pk_r: &[u8],
        info: &[u8],
        aad: &[u8],
        ptxt: &[u8],
    ) -> Result<HpkeCiphertext, CryptoError> {
        self.recorder.count("hpke_seal");
        if thread::current().id() != self.owner {
            // Evidence that OpenMLS called this from its thread pool.
            self.recorder.count("hpke_seal_on_pool_thread");
        }
        let ptxt_hash = hash_parts("famichat-sim/hpke-ptxt", &[ptxt]);
        let ikm = self.hpke_ikm("famichat-sim/hpke-seal", pk_r, &[info, aad, &ptxt_hash]);
        let (kem_output, mut context) = hpke_sender(config, pk_r, info, &ikm)?;
        let ciphertext = context
            .seal(aad, ptxt)
            .map_err(|_| CryptoError::HpkeEncryptionError)?;
        Ok(HpkeCiphertext {
            kem_output: kem_output.into(),
            ciphertext: ciphertext.into(),
        })
    }

    fn hpke_open(
        &self,
        config: HpkeConfig,
        input: &HpkeCiphertext,
        sk_r: &[u8],
        info: &[u8],
        aad: &[u8],
    ) -> Result<Vec<u8>, CryptoError> {
        self.recorder.count("hpke_open");
        self.inner.hpke_open(config, input, sk_r, info, aad)
    }

    fn hpke_setup_sender_and_export(
        &self,
        config: HpkeConfig,
        pk_r: &[u8],
        info: &[u8],
        exporter_context: &[u8],
        exporter_length: usize,
    ) -> Result<(Vec<u8>, ExporterSecret), CryptoError> {
        self.recorder.count("hpke_setup_sender_and_export");
        let ikm = self.hpke_ikm(
            "famichat-sim/hpke-export",
            pk_r,
            &[
                info,
                exporter_context,
                &(exporter_length as u64).to_be_bytes(),
            ],
        );
        let (kem_output, context) = hpke_sender(config, pk_r, info, &ikm)?;
        let exported = context
            .export(exporter_context, exporter_length)
            .map_err(|_| CryptoError::ExporterError)?;
        Ok((kem_output, exported.into()))
    }

    fn hpke_setup_receiver_and_export(
        &self,
        config: HpkeConfig,
        enc: &[u8],
        sk_r: &[u8],
        info: &[u8],
        exporter_context: &[u8],
        exporter_length: usize,
    ) -> Result<ExporterSecret, CryptoError> {
        self.recorder.count("hpke_setup_receiver_and_export");
        self.inner.hpke_setup_receiver_and_export(
            config,
            enc,
            sk_r,
            info,
            exporter_context,
            exporter_length,
        )
    }

    /// This is `DeriveKeyPair` of RFC 9180. It has no random input.
    fn derive_hpke_keypair(
        &self,
        config: HpkeConfig,
        ikm: &[u8],
    ) -> Result<HpkeKeyPair, CryptoError> {
        self.recorder.count("derive_hpke_keypair");
        self.inner.derive_hpke_keypair(config, ikm)
    }
}

impl OpenMlsRand for SimCrypto {
    type Error = SimRandError;

    fn random_array<const N: usize>(&self) -> Result<[u8; N], Self::Error> {
        self.recorder.count("random");
        let mut out = [0u8; N];
        self.fill_ordered(&mut out)?;
        Ok(out)
    }

    fn random_vec(&self, len: usize) -> Result<Vec<u8>, Self::Error> {
        self.recorder.count("random");
        let mut out = vec![0u8; len];
        self.fill_ordered(&mut out)?;
        Ok(out)
    }
}

// ---------------------------------------------------------------------------
// Provider
// ---------------------------------------------------------------------------

/// The whole store of a device, as an ordered map. Its iteration order and
/// its hash do not depend on the hash map inside `MemoryStorage`.
pub type StorageSnapshot = BTreeMap<Vec<u8>, Vec<u8>>;

/// An `OpenMlsProvider` for tests: seeded crypto and rand, storage in memory.
///
/// Storage is the stock `MemoryStorage`. It keeps a `HashMap`, but it reads
/// and writes by key only. Its two scans (`values.iter().any(..)`) do not
/// depend on the order. A snapshot copies the map into a `BTreeMap`.
#[derive(Debug)]
pub struct SimProvider {
    crypto: SimCrypto,
    storage: MemoryStorage,
}

impl SimProvider {
    /// A provider for one incarnation of one device. `incarnation` starts at 0
    /// and grows by one at each restart.
    pub fn new(device: &str, seed: u64, incarnation: u32, recorder: Arc<Recorder>) -> Self {
        Self {
            crypto: SimCrypto::new(device, seed, incarnation, recorder),
            storage: MemoryStorage::default(),
        }
    }

    /// A provider that starts from a saved store.
    pub fn with_storage(
        device: &str,
        seed: u64,
        incarnation: u32,
        recorder: Arc<Recorder>,
        snapshot: &StorageSnapshot,
    ) -> Self {
        let provider = Self::new(device, seed, incarnation, recorder);
        let values: HashMap<Vec<u8>, Vec<u8>> = snapshot
            .iter()
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
        *provider.storage.values.write().expect("storage lock") = values;
        provider
    }

    /// A copy of the whole store, in key order.
    pub fn snapshot_storage(&self) -> StorageSnapshot {
        let values = self.storage.values.read().expect("storage lock");
        values
            .iter()
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect()
    }

    pub fn recorder(&self) -> &Arc<Recorder> {
        &self.crypto.recorder
    }

    pub fn incarnation(&self) -> u32 {
        self.crypto.incarnation
    }
}

impl OpenMlsProvider for SimProvider {
    type CryptoProvider = SimCrypto;
    type RandProvider = SimCrypto;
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
