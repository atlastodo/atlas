//! The Ed25519 identity signing key, delivery signatures and safety numbers (`identity.ts`).

use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use sha2::{Digest, Sha512};

use super::{
    decrypt_aes_gcm, encrypt_aes_gcm_with_iv, from_base64, from_hex, from_hex32, json_aad,
    ml_dsa_verify, random_bytes, CryptoError, CryptoResult, EncryptedPayload, PqIdentity,
    PqSealedKey, SealedKey, HYBRID_SIGNATURE_BYTES,
};

pub fn signing_public_key(secret: &[u8; 32]) -> String {
    hex::encode(SigningKey::from_bytes(secret).verifying_key().as_bytes())
}

fn signing_wrap_aad(public_key: &str) -> Vec<u8> {
    json_aad(&[
        "atlas-signing-key-wrap".into(),
        1.into(),
        public_key.to_lowercase().into(),
    ])
}

/// `{ v: 1, iv, ct }`: the signing key's secret half under the DEK, bound to its public half.
pub fn wrap_signing_key_with_iv(
    secret: &[u8; 32],
    dek: &[u8],
    iv: [u8; 12],
) -> CryptoResult<EncryptedPayload> {
    encrypt_aes_gcm_with_iv(
        dek,
        secret,
        &signing_wrap_aad(&signing_public_key(secret)),
        iv,
    )
}

pub fn wrap_signing_key(secret: &[u8; 32], dek: &[u8]) -> CryptoResult<EncryptedPayload> {
    wrap_signing_key_with_iv(secret, dek, random_bytes())
}

/// Open a stored signing key published as `public_key`; fails unless it is that key's secret.
pub fn unwrap_signing_key(
    wrapped: &EncryptedPayload,
    dek: &[u8],
    public_key: &str,
) -> CryptoResult<[u8; 32]> {
    let secret: [u8; 32] = decrypt_aes_gcm(dek, wrapped, &signing_wrap_aad(public_key))?
        .try_into()
        .map_err(|_| CryptoError::new("the signing key is not 32 bytes"))?;
    if signing_public_key(&secret) != public_key.to_lowercase() {
        return Err(CryptoError::new(
            "the stored signing key does not match the published one",
        ));
    }
    Ok(secret)
}

/// A delivered project key: sealed to the recipient's X25519 key, or with X-Wing.
#[derive(Clone, Copy)]
pub enum DeliverySeal<'a> {
    X25519(&'a SealedKey),
    Xwing(&'a PqSealedKey),
}

impl<'a> From<&'a SealedKey> for DeliverySeal<'a> {
    fn from(s: &'a SealedKey) -> Self {
        Self::X25519(s)
    }
}

impl<'a> From<&'a PqSealedKey> for DeliverySeal<'a> {
    fn from(s: &'a PqSealedKey) -> Self {
        Self::Xwing(s)
    }
}

/// What a project key delivery signature covers.
#[derive(Clone, Copy)]
pub struct DeliveryFields<'a> {
    pub project_id: &'a str,
    pub recipient_id: &'a str,
    pub key_id: &'a str,
    pub sealed: DeliverySeal<'a>,
}

const DELIVERY_DOMAIN: &str = "atlas-key-delivery-v1";
const DELIVERY_DOMAIN_V2: &str = "atlas-key-delivery-v2";

fn length_prefixed(parts: &[Vec<u8>]) -> Vec<u8> {
    let mut out = Vec::new();
    for part in parts {
        out.extend_from_slice(&(part.len() as u32).to_be_bytes());
        out.extend_from_slice(part);
    }
    out
}

/// Each part length-prefixed (u32 big-endian); ids lowercased; the sealed key as bytes. Version 1
/// covers an X25519 seal; version 2 (hybrid) names the seal's form, so neither passes for the other.
pub fn delivery_message_v(f: &DeliveryFields<'_>, version: u8) -> CryptoResult<Vec<u8>> {
    let head = [
        f.project_id.to_lowercase().into_bytes(),
        f.recipient_id.to_lowercase().into_bytes(),
        f.key_id.as_bytes().to_vec(),
    ];
    let (form, kem, payload) = match f.sealed {
        DeliverySeal::X25519(s) => (
            "x25519",
            from_hex(&s.ephemeral_public_key)?,
            &s.encrypted_key,
        ),
        DeliverySeal::Xwing(s) => (
            "xwing",
            from_hex(&s.encapsulated.to_lowercase())?,
            &s.encrypted_key,
        ),
    };
    let iv = from_base64(&payload.iv)?;
    let ct = from_base64(&payload.ct)?;
    let mut parts = Vec::new();
    match version {
        1 => {
            if form != "x25519" {
                return Err(CryptoError::new(
                    "a version 1 delivery is sealed with X25519",
                ));
            }
            parts.push(DELIVERY_DOMAIN.as_bytes().to_vec());
            parts.extend(head);
            parts.push(kem);
        }
        2 => {
            parts.push(DELIVERY_DOMAIN_V2.as_bytes().to_vec());
            parts.extend(head);
            parts.push(form.as_bytes().to_vec());
            parts.push(kem);
        }
        _ => return Err(CryptoError::new("unknown delivery version")),
    }
    parts.push(iv);
    parts.push(ct);
    Ok(length_prefixed(&parts))
}

pub fn delivery_message(f: &DeliveryFields<'_>) -> CryptoResult<Vec<u8>> {
    delivery_message_v(f, 1)
}

pub fn sign_delivery(secret: &[u8; 32], f: &DeliveryFields<'_>) -> CryptoResult<String> {
    let sig = SigningKey::from_bytes(secret).sign(&delivery_message(f)?);
    Ok(hex::encode(sig.to_bytes()))
}

/// A hybrid signature (hex): Ed25519 then ML-DSA-65 (deterministic: this client signs only for
/// the vectors), both over the version 2 message.
pub fn sign_delivery_hybrid_deterministic(
    secret: &[u8; 32],
    pq: &PqIdentity,
    f: &DeliveryFields<'_>,
) -> CryptoResult<String> {
    let message = delivery_message_v(f, 2)?;
    let mut out = SigningKey::from_bytes(secret)
        .sign(&message)
        .to_bytes()
        .to_vec();
    out.extend(pq.sign_deterministic(&message));
    Ok(hex::encode(out))
}

/// A hybrid signature (hex), hedged: how a sender signs a delivery once its post-quantum keys
/// are published.
pub fn sign_delivery_hybrid(
    secret: &[u8; 32],
    pq: &PqIdentity,
    f: &DeliveryFields<'_>,
) -> CryptoResult<String> {
    let message = delivery_message_v(f, 2)?;
    let mut out = SigningKey::from_bytes(secret)
        .sign(&message)
        .to_bytes()
        .to_vec();
    out.extend(pq.sign(&message));
    Ok(hex::encode(out))
}

/// A fresh Ed25519 secret and its public key (hex).
pub fn generate_signing_keypair() -> ([u8; 32], String) {
    let secret: [u8; 32] = super::random_bytes();
    let public = signing_public_key(&secret);
    (secret, public)
}

/// Whether `signature` (hex) is `public_key`'s (hex) Ed25519 signature over `message`.
pub fn ed25519_verify(public_key: &str, signature: &str, message: &[u8]) -> bool {
    let check = || -> Option<bool> {
        let key = VerifyingKey::from_bytes(&from_hex32(public_key).ok()?).ok()?;
        let sig: [u8; 64] = from_hex(signature).ok()?.try_into().ok()?;
        Some(key.verify(message, &Signature::from_bytes(&sig)).is_ok())
    };
    check().unwrap_or(false)
}

/// Ed25519 over `message` (hex signature).
pub fn ed25519_sign(secret: &[u8; 32], message: &[u8]) -> String {
    hex::encode(SigningKey::from_bytes(secret).sign(message).to_bytes())
}

/// Whether `signature` (hex) is `public_key`'s (hex) over the delivery. Never panics.
pub fn verify_delivery(public_key: &str, signature: &str, f: &DeliveryFields<'_>) -> bool {
    let check = || -> Option<bool> {
        let key = VerifyingKey::from_bytes(&from_hex32(public_key).ok()?).ok()?;
        let sig: [u8; 64] = from_hex(signature).ok()?.try_into().ok()?;
        let msg = delivery_message(f).ok()?;
        Some(key.verify(&msg, &Signature::from_bytes(&sig)).is_ok())
    };
    check().unwrap_or(false)
}

/// Verify a delivery against its signer's keys: once the signer's ML-DSA-65 key is known only a
/// hybrid signature counts, and both halves must verify. Never panics.
pub fn verify_delivery_from(
    signing_key: &str,
    pq_signing_key: Option<&str>,
    signature: &str,
    f: &DeliveryFields<'_>,
) -> bool {
    let Some(pq_key) = pq_signing_key else {
        return verify_delivery(signing_key, signature, f);
    };
    let check = || -> Option<bool> {
        let bytes = from_hex(&signature.to_lowercase()).ok()?;
        if bytes.len() != HYBRID_SIGNATURE_BYTES {
            return Some(false);
        }
        let message = delivery_message_v(f, 2).ok()?;
        let key = VerifyingKey::from_bytes(&from_hex32(signing_key).ok()?).ok()?;
        let ed: [u8; 64] = bytes[..64].try_into().ok()?;
        Some(
            key.verify(&message, &Signature::from_bytes(&ed)).is_ok()
                && ml_dsa_verify(pq_key, &bytes[64..], &message),
        )
    };
    check().unwrap_or(false)
}

/// One side of a safety number: an account id and its two identity public keys (hex).
pub struct IdentityKeys<'a> {
    pub user_id: &'a str,
    pub public_key: &'a str,
    pub signing_key: &'a str,
    /// `pq_fingerprint` of the account's post-quantum keys, when it has them (version 2).
    pub pq_fingerprint: Option<&'a str>,
}

fn fingerprint_digits(side: &IdentityKeys<'_>) -> CryptoResult<String> {
    let mut keys = from_hex32(side.public_key)?.to_vec();
    keys.extend_from_slice(&from_hex32(side.signing_key)?);
    // Version 2 adds the post-quantum fingerprint, so a swapped X-Wing or ML-DSA key shows too.
    let version = match side.pq_fingerprint {
        Some(pq) => {
            keys.extend_from_slice(&from_hex32(pq)?);
            2u8
        }
        None => 1u8,
    };
    let mut first = vec![0u8, version];
    first.extend_from_slice(&keys);
    first.extend_from_slice(side.user_id.to_lowercase().as_bytes());
    let mut hash = Sha512::digest(&first).to_vec();
    for _ in 0..5200 {
        let mut round = hash.clone();
        round.extend_from_slice(&keys);
        hash = Sha512::digest(&round).to_vec();
    }
    let mut digits = String::new();
    for chunk in 0..6 {
        let n = hash[chunk * 5..chunk * 5 + 5]
            .iter()
            .fold(0u64, |acc, &b| acc * 256 + u64::from(b));
        digits.push_str(&format!("{:05}", n % 100_000));
    }
    Ok(digits)
}

/// The 60-digit safety number of two accounts, the same from either side.
pub fn safety_number(a: &IdentityKeys<'_>, b: &IdentityKeys<'_>) -> CryptoResult<String> {
    let mut sides = [fingerprint_digits(a)?, fingerprint_digits(b)?];
    sides.sort();
    Ok(sides.concat())
}
