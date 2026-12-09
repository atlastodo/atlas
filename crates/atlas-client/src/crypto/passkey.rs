//! A passkey's unlock slot (`passkey.ts`): the key that wraps the account root key under
//! `"passkey:<credential id>"`, derived from the passkey's WebAuthn PRF output. Every passkey
//! evaluates the same PRF input (SHA-256 of `"atlas-passkey-prf-v1"`); the slot key is
//! HKDF-SHA256 over the 32-byte output, salted with the raw credential id. Pinned by
//! `test-vectors/passkey_vectors.json`.

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use sha2::{Digest, Sha256};

use super::{hkdf32, CryptoError, CryptoResult};

pub const PASSKEY_PRF_LABEL: &str = "atlas-passkey-prf-v1";
const SLOT_INFO: &str = "atlas-passkey-slot-v1";

/// The PRF input every passkey evaluates (32 bytes).
pub fn passkey_prf_input() -> [u8; 32] {
    Sha256::digest(PASSKEY_PRF_LABEL.as_bytes()).into()
}

/// The PRF input as WebAuthn JSON carries it (unpadded base64url).
pub fn passkey_prf_input_base64url() -> String {
    URL_SAFE_NO_PAD.encode(passkey_prf_input())
}

/// A WebAuthn base64url field, padded or not.
pub fn decode_base64url(text: &str) -> CryptoResult<Vec<u8>> {
    URL_SAFE_NO_PAD
        .decode(text.trim_end_matches('='))
        .map_err(|_| CryptoError::new("not base64url"))
}

/// A credential id as unpadded base64url, the form slots and the server use.
pub fn normalize_credential_id(credential_id: &str) -> CryptoResult<String> {
    Ok(URL_SAFE_NO_PAD.encode(decode_base64url(credential_id)?))
}

/// The root key slot of a passkey.
pub fn passkey_slot(credential_id: &str) -> CryptoResult<String> {
    Ok(format!(
        "passkey:{}",
        normalize_credential_id(credential_id)?
    ))
}

/// The 32-byte key that wraps the root key in a passkey's slot.
pub fn derive_passkey_slot_key(prf_output: &[u8], credential_id: &str) -> CryptoResult<[u8; 32]> {
    if prf_output.len() != 32 {
        return Err(CryptoError::new("a PRF output is 32 bytes"));
    }
    Ok(hkdf32(
        prf_output,
        Some(&decode_base64url(credential_id)?),
        SLOT_INFO,
    ))
}
