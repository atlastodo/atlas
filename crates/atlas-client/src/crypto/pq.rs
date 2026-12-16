//! Post-quantum halves of the account's public-key crypto, as `client-core`'s `crypto/pq.ts`
//! (docs/decisions/0007): X-Wing (ML-KEM-768 + X25519) seals and ML-DSA-65 co-signatures. The
//! account's keys derive from its app key (the DEK), the recovery X-Wing key from the phrase seed;
//! never from an X25519 or Ed25519 secret. Pinned by `test-vectors/pq_vectors.json`.

use ml_dsa::{EncodedSignature, EncodedVerifyingKey, MlDsa65, Signature, SigningKey, VerifyingKey};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use x_wing::{Decapsulate, Decapsulator, KeyExport};
use zeroize::Zeroize;

use super::{
    decrypt_aes_gcm, encrypt_aes_gcm_with_iv, from_hex, hkdf32, random_bytes, CryptoError,
    CryptoResult, EncryptedPayload,
};

pub const XWING_PUBLIC_KEY_BYTES: usize = 1216;
pub const XWING_CIPHERTEXT_BYTES: usize = 1120;
pub const MLDSA65_PUBLIC_KEY_BYTES: usize = 1952;
pub const MLDSA65_SIGNATURE_BYTES: usize = 3309;
/// Ed25519 (64 bytes) then ML-DSA-65.
pub const HYBRID_SIGNATURE_BYTES: usize = 64 + MLDSA65_SIGNATURE_BYTES;

const SEAL_INFO: &str = "atlas-seal-v2";
const FINGERPRINT_DOMAIN: &[u8] = b"atlas-pq-identity-v1";

/// The account's post-quantum identity, derived from an app key.
pub struct PqIdentity {
    pub kem_seed: [u8; 32],
    pub kem_public_key: String,
    signing_seed: [u8; 32],
    pub signing_public_key: String,
}

impl PqIdentity {
    /// Deterministic ML-DSA-65 over `message` (empty context). This client never delivers keys,
    /// so it signs only to check the vectors; senders sign hedged (`client-core`).
    pub fn sign_deterministic(&self, message: &[u8]) -> Vec<u8> {
        SigningKey::<MlDsa65>::from_seed(&self.signing_seed.into())
            .expanded_key()
            .sign_deterministic(message, &[])
            .expect("an empty context is valid")
            .encode()
            .to_vec()
    }
}

/// ML-DSA-65 over `message` (empty context) with the key of `seed` (FIPS 204 ξ): hedged, or
/// deterministic for the vectors.
pub fn ml_dsa_sign_seed(seed: &[u8; 32], message: &[u8], deterministic: bool) -> Vec<u8> {
    let key = SigningKey::<MlDsa65>::from_seed(&(*seed).into());
    let rnd: [u8; 32] = if deterministic {
        [0; 32]
    } else {
        random_bytes()
    };
    // M' = 0 ‖ |ctx| ‖ ctx ‖ M with an empty context (FIPS 204, Algorithm 2).
    key.expanded_key()
        .sign_internal(&[&[0u8, 0u8], message], &rnd.into())
        .encode()
        .to_vec()
}

impl PqIdentity {
    /// The ML-DSA-65 seed the identity signs with.
    pub fn signing_seed(&self) -> &[u8; 32] {
        &self.signing_seed
    }

    /// A post-quantum identity's signing half alone, from its ML-DSA-65 seed.
    pub fn from_signing_seed(signing_seed: [u8; 32]) -> PqIdentity {
        PqIdentity {
            kem_seed: [0; 32],
            kem_public_key: String::new(),
            signing_public_key: ml_dsa_public_key(&signing_seed),
            signing_seed,
        }
    }
}

impl PqIdentity {
    /// Hedged ML-DSA-65 over `message` (empty context), as senders sign.
    pub fn sign(&self, message: &[u8]) -> Vec<u8> {
        let rnd: [u8; 32] = random_bytes();
        // M' = 0 ‖ |ctx| ‖ ctx ‖ M with an empty context (FIPS 204, Algorithm 2).
        SigningKey::<MlDsa65>::from_seed(&self.signing_seed.into())
            .expanded_key()
            .sign_internal(&[&[0u8, 0u8], message], &rnd.into())
            .encode()
            .to_vec()
    }
}

impl Drop for PqIdentity {
    fn drop(&mut self) {
        self.kem_seed.zeroize();
        self.signing_seed.zeroize();
    }
}

pub fn derive_pq_identity(app_key: &[u8; 32]) -> PqIdentity {
    let kem_seed = hkdf32(app_key, None, "atlas-xwing-identity-v1");
    let signing_seed = hkdf32(app_key, None, "atlas-mldsa65-identity-v1");
    PqIdentity {
        kem_public_key: xwing_public_key(&kem_seed),
        signing_public_key: ml_dsa_public_key(&signing_seed),
        kem_seed,
        signing_seed,
    }
}

/// The recovery X-Wing seed, from the phrase's BIP-39 seed and the account salt.
pub fn derive_recovery_kem_seed(phrase_seed: &[u8], salt: &[u8]) -> [u8; 32] {
    hkdf32(phrase_seed, Some(salt), "atlas-recovery-kem-v1")
}

pub fn xwing_public_key(seed: &[u8; 32]) -> String {
    hex::encode(
        x_wing::DecapsulationKey::from(*seed)
            .encapsulation_key()
            .to_bytes(),
    )
}

pub fn ml_dsa_public_key(seed: &[u8; 32]) -> String {
    hex::encode(
        SigningKey::<MlDsa65>::from_seed(&(*seed).into())
            .expanded_key()
            .verifying_key()
            .encode(),
    )
}

fn is_lower_hex(s: &str, bytes: usize) -> bool {
    s.len() == bytes * 2 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

pub fn is_xwing_public_key(hex: &str) -> bool {
    is_lower_hex(hex, XWING_PUBLIC_KEY_BYTES)
}

pub fn is_ml_dsa65_public_key(hex: &str) -> bool {
    is_lower_hex(hex, MLDSA65_PUBLIC_KEY_BYTES)
}

/// Hex SHA-256 over the domain, the X-Wing key and the ML-DSA-65 key: what pins and safety
/// numbers cover.
pub fn pq_fingerprint(kem_public_key: &str, signing_public_key: &str) -> CryptoResult<String> {
    let kem = from_hex(&kem_public_key.to_lowercase())?;
    let sig = from_hex(&signing_public_key.to_lowercase())?;
    if kem.len() != XWING_PUBLIC_KEY_BYTES || sig.len() != MLDSA65_PUBLIC_KEY_BYTES {
        return Err(CryptoError::new("not a post-quantum identity"));
    }
    let mut h = Sha256::new();
    h.update(FINGERPRINT_DOMAIN);
    h.update(&kem);
    h.update(&sig);
    Ok(hex::encode(h.finalize()))
}

/// `{ kem: "xwing", encapsulated, encryptedKey }`: a key sealed with X-Wing.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PqSealedKey {
    pub kem: String,
    pub encapsulated: String,
    #[serde(rename = "encryptedKey")]
    pub encrypted_key: EncryptedPayload,
}

/// X-Wing to `recipient_hex` with the given 64 bytes of randomness, then HKDF-SHA256 (`info`) to
/// an AES-256-GCM key. Returns the encapsulation (hex) and the sealed bytes.
pub fn xwing_seal_with(
    target: &[u8],
    recipient_hex: &str,
    info: &str,
    aad: &[u8],
    randomness: [u8; 64],
    iv: [u8; 12],
) -> CryptoResult<(String, EncryptedPayload)> {
    let pk = from_hex(&recipient_hex.to_lowercase())?;
    let pk = x_wing::EncapsulationKey::try_from(pk.as_slice())
        .map_err(|_| CryptoError::new("not an X-Wing public key"))?;
    let (ct, shared) = pk.encapsulate_deterministic(&randomness.into());
    let key = hkdf32(shared.as_slice(), None, info);
    Ok((
        hex::encode(ct),
        encrypt_aes_gcm_with_iv(&key, target, aad, iv)?,
    ))
}

pub fn xwing_open(
    encapsulated: &str,
    encrypted: &EncryptedPayload,
    seed: &[u8; 32],
    info: &str,
    aad: &[u8],
) -> CryptoResult<Vec<u8>> {
    let ct = from_hex(&encapsulated.to_lowercase())?;
    let ct: x_wing::Ciphertext = ct
        .as_slice()
        .try_into()
        .map_err(|_| CryptoError::new("not an X-Wing ciphertext"))?;
    let shared = x_wing::DecapsulationKey::from(*seed).decapsulate(&ct);
    decrypt_aes_gcm(&hkdf32(shared.as_slice(), None, info), encrypted, aad)
}

pub fn seal_key_pq_with(
    target: &[u8],
    recipient_hex: &str,
    randomness: [u8; 64],
    iv: [u8; 12],
) -> CryptoResult<PqSealedKey> {
    let (encapsulated, encrypted_key) =
        xwing_seal_with(target, recipient_hex, SEAL_INFO, &[], randomness, iv)?;
    Ok(PqSealedKey {
        kem: "xwing".into(),
        encapsulated,
        encrypted_key,
    })
}

pub fn seal_key_pq(target: &[u8], recipient_hex: &str) -> CryptoResult<PqSealedKey> {
    seal_key_pq_with(target, recipient_hex, random_bytes(), random_bytes())
}

pub fn unseal_key_pq(sealed: &PqSealedKey, kem_seed: &[u8; 32]) -> CryptoResult<Vec<u8>> {
    if sealed.kem != "xwing" {
        return Err(CryptoError::new("not an X-Wing seal"));
    }
    xwing_open(
        &sealed.encapsulated,
        &sealed.encrypted_key,
        kem_seed,
        SEAL_INFO,
        &[],
    )
}

/// Whether `signature` is `public_key`'s (hex) ML-DSA-65 signature over `message` (empty
/// context). Never panics.
pub fn ml_dsa_verify(public_key: &str, signature: &[u8], message: &[u8]) -> bool {
    let check = || -> Option<bool> {
        let pk = from_hex(&public_key.to_lowercase()).ok()?;
        let pk = EncodedVerifyingKey::<MlDsa65>::try_from(pk.as_slice()).ok()?;
        let sig = EncodedSignature::<MlDsa65>::try_from(signature).ok()?;
        let sig = Signature::<MlDsa65>::decode(&sig)?;
        Some(VerifyingKey::<MlDsa65>::decode(&pk).verify_with_context(message, &[], &sig))
    };
    check().unwrap_or(false)
}
