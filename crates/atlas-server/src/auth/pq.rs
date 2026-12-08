//! The account's post-quantum public keys (docs/decisions/0007): an X-Wing key deliveries are
//! sealed to and an ML-DSA-65 key that co-signs them, both derived by the client from the DEK, and
//! a recovery X-Wing key derived from the phrase. The server stores the public halves, checks only
//! their shape, and never signs, verifies or decapsulates anything with them.
//!
//! Like the Ed25519 signing key ([`super::identity`]), the account keys are set once:
//! `PUT /auth/pq-identity` stores them for an account that has none and refuses different ones
//! afterwards, because co-members pin them.

use axum::extract::State;
use axum::http::StatusCode;
use axum::Json;
use serde::{Deserialize, Serialize};

use super::InteractiveAuthUser;
use crate::error::{AppError, AppResult};
use crate::state::AppState;

/// An X-Wing public key: 1216 bytes (ML-KEM-768's 1184, then X25519's 32).
pub const KEM_PUBLIC_KEY_BYTES: usize = 1216;
/// An ML-DSA-65 public key.
pub const PQ_SIGNING_PUBLIC_KEY_BYTES: usize = 1952;
/// A hybrid delivery signature: Ed25519 (64 bytes) then ML-DSA-65 (3309).
pub const HYBRID_SIGNATURE_BYTES: usize = 64 + 3309;

fn is_lower_hex(s: &str, bytes: usize) -> bool {
    s.len() == bytes * 2 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// A field that must be a key of `bytes` bytes in lowercase hex, and (for X-Wing) parse as one.
fn check(field: &str, value: &str, bytes: usize) -> AppResult<()> {
    let ok = is_lower_hex(value, bytes)
        && (bytes != KEM_PUBLIC_KEY_BYTES || super::recovery::parse_kem_key(value).is_some());
    if ok {
        Ok(())
    } else {
        Err(AppError::BadRequest(format!(
            "{field} must be {bytes} bytes of lowercase hex"
        )))
    }
}

pub fn validate_kem_key(field: &str, value: &str) -> AppResult<()> {
    check(field, value, KEM_PUBLIC_KEY_BYTES)
}

/// The account's two post-quantum keys come together or not at all.
pub fn validate_identity(kem: Option<&str>, signing: Option<&str>) -> AppResult<()> {
    match (kem, signing) {
        (None, None) => Ok(()),
        (Some(kem), Some(signing)) => {
            validate_kem_key("kem_public_key", kem)?;
            check(
                "pq_signing_public_key",
                signing,
                PQ_SIGNING_PUBLIC_KEY_BYTES,
            )
        }
        _ => Err(AppError::BadRequest(
            "kem_public_key and pq_signing_public_key go together".into(),
        )),
    }
}

/// Lowercased and trimmed, as stored.
pub fn normalize(key: Option<&str>) -> Option<String> {
    key.map(|k| k.trim().to_ascii_lowercase())
        .filter(|k| !k.is_empty())
}

/// A delivery signature: Ed25519 alone (64 bytes) or hybrid. Only the shape is checked;
/// recipients verify it against the keys they pinned.
pub fn is_delivery_signature(sig: &str) -> bool {
    is_lower_hex(sig, 64) || is_lower_hex(sig, HYBRID_SIGNATURE_BYTES)
}

#[derive(Debug, Serialize)]
pub struct PqIdentityView {
    pub kem_public_key: Option<String>,
    pub pq_signing_public_key: Option<String>,
}

/// `GET /auth/pq-identity` — the caller's published post-quantum keys (nulls until set).
pub async fn get_pq_identity(
    State(state): State<AppState>,
    user: super::AuthUser,
) -> AppResult<Json<PqIdentityView>> {
    let (kem_public_key, pq_signing_public_key): (Option<String>, Option<String>) =
        sqlx::query_as("SELECT kem_public_key, pq_signing_public_key FROM users WHERE id = $1")
            .bind(user.user_id)
            .fetch_optional(&state.pool)
            .await?
            .ok_or(AppError::NotFound)?;
    Ok(Json(PqIdentityView {
        kem_public_key,
        pq_signing_public_key,
    }))
}

#[derive(Debug, Deserialize)]
pub struct PutPqIdentityRequest {
    #[serde(default)]
    pub kem_public_key: String,
    #[serde(default)]
    pub pq_signing_public_key: String,
    #[serde(default)]
    pub current_password: Option<String>,
    #[serde(default)]
    pub reauth_token: Option<String>,
}

/// `PUT /auth/pq-identity` — store the caller's post-quantum keys, once. Repeating the stored keys
/// is a no-op; others are a 409 `pq_identity_already_set`. The first install needs the same proof
/// as the signing key's (`current_password`, `reauth_token`, or a fresh sign-in).
pub async fn put_pq_identity(
    State(state): State<AppState>,
    InteractiveAuthUser(user): InteractiveAuthUser,
    Json(req): Json<PutPqIdentityRequest>,
) -> AppResult<StatusCode> {
    let kem = req.kem_public_key.trim().to_ascii_lowercase();
    let signing = req.pq_signing_public_key.trim().to_ascii_lowercase();
    validate_identity(Some(&kem), Some(&signing))?;
    let has_keys: bool =
        sqlx::query_scalar("SELECT kem_public_key IS NOT NULL FROM users WHERE id = $1")
            .bind(user.user_id)
            .fetch_optional(&state.pool)
            .await?
            .ok_or(AppError::NotFound)?;
    if !has_keys {
        super::identity::require_install_proof(
            &state,
            &user,
            req.current_password.as_deref(),
            req.reauth_token.as_deref(),
        )
        .await?;
    }
    let stored: Option<(Option<String>, Option<String>)> = sqlx::query_as(
        "UPDATE users
            SET kem_public_key = COALESCE(kem_public_key, $2),
                pq_signing_public_key = CASE WHEN kem_public_key IS NULL THEN $3
                                             ELSE pq_signing_public_key END,
                updated_at = now()
          WHERE id = $1
      RETURNING kem_public_key, pq_signing_public_key",
    )
    .bind(user.user_id)
    .bind(&kem)
    .bind(&signing)
    .fetch_optional(&state.pool)
    .await?;
    match stored {
        None => Err(AppError::NotFound),
        Some((Some(k), Some(s))) if k == kem && s == signing => Ok(StatusCode::NO_CONTENT),
        Some(_) => Err(AppError::PqIdentityAlreadySet),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PQ_VECTORS: &str = include_str!("../../../../test-vectors/pq_vectors.json");

    #[test]
    fn keys_and_signatures_are_checked_for_shape() {
        let v: serde_json::Value = serde_json::from_str(PQ_VECTORS).unwrap();
        let kem = v["identity"]["kem_public_key"].as_str().unwrap();
        let sig = v["identity"]["pq_signing_public_key"].as_str().unwrap();
        assert!(validate_identity(Some(kem), Some(sig)).is_ok());
        assert!(validate_identity(None, None).is_ok());
        assert!(validate_identity(Some(kem), None).is_err());
        assert!(validate_identity(Some(sig), Some(kem)).is_err());
        assert!(validate_identity(Some(&kem.to_ascii_uppercase()), Some(sig)).is_err());
        assert!(is_delivery_signature(&"ab".repeat(64)));
        assert!(is_delivery_signature(
            v["delivery"]["signature"].as_str().unwrap()
        ));
        assert!(!is_delivery_signature(&"ab".repeat(65)));
        assert!(!is_delivery_signature(&"AB".repeat(64)));
    }
}
