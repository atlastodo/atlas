//! `atlas-bridge`: the client core the apps call, over `atlas-client`.
//!
//! One entry point, [`call`]: a method name and its arguments as a JSON object, answered with
//! `{"ok": <result>}` or `{"err": {"code", "message"}}`. Byte strings travel as standard base64,
//! public keys and signatures as hex, as the protocol writes them. The same surface is exported as
//! a C function (`atlas_bridge_call`, for `dart:ffi`), through JNI (`dev.atlas.core.AtlasCore`, for
//! the React Native module on Android) and through `wasm-bindgen` (web, Electron, Bun).
//!
//! The core does no I/O: hosts make the requests, store the state and call in for every decision.

use atlas_client::apps::{register_app, AppDefinition};
use atlas_client::crypto::*;
use atlas_client::field_policy;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use serde_json::{json, Map, Value};

mod ffi;
#[cfg(target_os = "android")]
mod jni;
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
mod wasm;

/// The bridge's call surface version: bumped on any change a host must follow.
pub const BRIDGE_VERSION: u32 = 1;

/// A failed call: a stable code and a message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CallError {
    pub code: &'static str,
    pub message: String,
}

type R = Result<Value, CallError>;

fn bad_args(message: impl Into<String>) -> CallError {
    CallError {
        code: "bad_args",
        message: message.into(),
    }
}

impl From<CryptoError> for CallError {
    fn from(e: CryptoError) -> Self {
        CallError {
            code: "crypto",
            message: e.0,
        }
    }
}

/// Runs `method` with `args` (a JSON object) and answers in JSON.
pub fn call(method: &str, args: &str) -> String {
    let parsed: Result<Map<String, Value>, _> = if args.trim().is_empty() {
        Ok(Map::new())
    } else {
        serde_json::from_str(args)
    };
    let result = match parsed {
        Ok(a) => dispatch(method, &Args(a)),
        Err(e) => Err(bad_args(format!("arguments are not a JSON object: {e}"))),
    };
    match result {
        Ok(v) => json!({ "ok": v }).to_string(),
        Err(e) => json!({ "err": { "code": e.code, "message": e.message } }).to_string(),
    }
}

struct Args(Map<String, Value>);

impl Args {
    fn v(&self, k: &str) -> Result<&Value, CallError> {
        self.0
            .get(k)
            .ok_or_else(|| bad_args(format!("missing \"{k}\"")))
    }
    fn opt(&self, k: &str) -> Option<&Value> {
        self.0.get(k).filter(|v| !v.is_null())
    }
    fn s(&self, k: &str) -> Result<&str, CallError> {
        self.v(k)?
            .as_str()
            .ok_or_else(|| bad_args(format!("\"{k}\" is not a string")))
    }
    fn opt_s(&self, k: &str) -> Option<&str> {
        self.opt(k).and_then(Value::as_str)
    }
    fn u(&self, k: &str) -> Result<u64, CallError> {
        self.v(k)?
            .as_u64()
            .ok_or_else(|| bad_args(format!("\"{k}\" is not a whole number")))
    }
    fn opt_u8(&self, k: &str) -> Result<Option<u8>, CallError> {
        match self.opt(k) {
            Some(v) => {
                let n = v
                    .as_u64()
                    .ok_or_else(|| bad_args(format!("\"{k}\" is not a whole number")))?;
                Ok(Some(u8::try_from(n).map_err(|_| {
                    bad_args(format!("\"{k}\" is out of range"))
                })?))
            }
            None => Ok(None),
        }
    }
    fn u32(&self, k: &str) -> Result<u32, CallError> {
        u32::try_from(self.u(k)?).map_err(|_| bad_args(format!("\"{k}\" is out of range")))
    }
    fn usize(&self, k: &str) -> Result<usize, CallError> {
        usize::try_from(self.u(k)?).map_err(|_| bad_args(format!("\"{k}\" is out of range")))
    }
    fn opt_usize(&self, k: &str) -> Result<Option<usize>, CallError> {
        match self.opt(k) {
            Some(v) => {
                let n = v
                    .as_u64()
                    .ok_or_else(|| bad_args(format!("\"{k}\" is not a whole number")))?;
                Ok(Some(usize::try_from(n).map_err(|_| {
                    bad_args(format!("\"{k}\" is out of range"))
                })?))
            }
            None => Ok(None),
        }
    }
    fn bytes(&self, k: &str) -> Result<Vec<u8>, CallError> {
        from_base64(self.s(k)?).map_err(|_| bad_args(format!("\"{k}\" is not base64")))
    }
    fn opt_bytes(&self, k: &str) -> Result<Option<Vec<u8>>, CallError> {
        match self.opt_s(k) {
            Some(s) => Ok(Some(
                from_base64(s).map_err(|_| bad_args(format!("\"{k}\" is not base64")))?,
            )),
            None => Ok(None),
        }
    }
    fn b32(&self, k: &str) -> Result<[u8; 32], CallError> {
        self.bytes(k)?
            .try_into()
            .map_err(|_| bad_args(format!("\"{k}\" is not 32 bytes")))
    }
    fn opt_b32(&self, k: &str) -> Result<Option<[u8; 32]>, CallError> {
        match self.opt_bytes(k)? {
            Some(b) => {
                Ok(Some(b.try_into().map_err(|_| {
                    bad_args(format!("\"{k}\" is not 32 bytes"))
                })?))
            }
            None => Ok(None),
        }
    }
    fn de<T: serde::de::DeserializeOwned>(&self, k: &str) -> Result<T, CallError> {
        serde_json::from_value(self.v(k)?.clone()).map_err(|e| bad_args(format!("\"{k}\": {e}")))
    }
    fn scope(&self, k: &str) -> Result<KeyScope, CallError> {
        parse_scope(self.s(k)?)
    }
}

fn parse_scope(label: &str) -> Result<KeyScope, CallError> {
    match label.strip_prefix("project:") {
        Some(p) if !p.is_empty() => Ok(KeyScope::Project(p.to_owned())),
        _ if label == "personal" => Ok(KeyScope::Personal),
        _ => Err(bad_args(format!("not a key scope: {label}"))),
    }
}

fn b64(bytes: impl AsRef<[u8]>) -> Value {
    Value::from(to_base64(bytes.as_ref()))
}

fn to_json<T: serde::Serialize>(v: &T) -> Value {
    serde_json::to_value(v).expect("serializes")
}

/// A sealed key in either form: `{ kem: "xwing", … }` or `{ ephemeralPublicKey, … }`.
enum AnySealed {
    X25519(SealedKey),
    Xwing(PqSealedKey),
}

impl AnySealed {
    fn parse(v: &Value) -> Result<Self, CallError> {
        let v = match v.as_str() {
            Some(s) => serde_json::from_str(s).map_err(|_| bad_args("sealed key is not JSON"))?,
            None => v.clone(),
        };
        if v.get("kem").is_some() {
            serde_json::from_value(v)
                .map(AnySealed::Xwing)
                .map_err(|e| bad_args(format!("sealed key: {e}")))
        } else {
            serde_json::from_value(v)
                .map(AnySealed::X25519)
                .map_err(|e| bad_args(format!("sealed key: {e}")))
        }
    }
    fn seal(&self) -> DeliverySeal<'_> {
        match self {
            AnySealed::X25519(s) => s.into(),
            AnySealed::Xwing(s) => s.into(),
        }
    }
    fn to_value(&self) -> Value {
        match self {
            AnySealed::X25519(s) => to_json(s),
            AnySealed::Xwing(s) => to_json(s),
        }
    }
}

fn delivery<'a>(a: &'a Args, sealed: &'a AnySealed) -> Result<DeliveryFields<'a>, CallError> {
    Ok(DeliveryFields {
        project_id: a.s("projectId")?,
        recipient_id: a.s("recipientId")?,
        key_id: a.s("keyId")?,
        sealed: sealed.seal(),
    })
}

/// Fixed bytes for a vector (`iv`, `randomness`), when given.
fn fixed<const N: usize>(a: &Args, k: &str) -> Result<Option<[u8; N]>, CallError> {
    match a.opt_bytes(k)? {
        Some(b) => {
            Ok(Some(b.try_into().map_err(|_| {
                bad_args(format!("\"{k}\" is not {N} bytes"))
            })?))
        }
        None => Ok(None),
    }
}

/// A KDF the host chose (`{ kdf_version, kdf_params }`). A server's is checked against the protocol's
/// bounds first (`kdfFromWire`); here only that the parameters are usable, so tests and old
/// accounts can name other PBKDF2 counts.
fn kdf_of(v: &Value) -> Result<PasswordKdf, CallError> {
    let p = v.get("kdf_params").unwrap_or(&Value::Null);
    let n = |k: &str| {
        p.get(k)
            .and_then(Value::as_u64)
            .filter(|&n| n >= 1)
            .and_then(|n| u32::try_from(n).ok())
            .ok_or_else(|| bad_args(format!("kdf_params.{k} is not a positive integer")))
    };
    match v.get("kdf_version").and_then(Value::as_u64) {
        Some(1) => Ok(PasswordKdf::Pbkdf2 {
            iterations: n("iterations")?,
        }),
        Some(2) => Ok(PasswordKdf::Argon2id {
            memory_kib: n("memory_kib")?,
            iterations: n("iterations")?,
            parallelism: n("parallelism")?,
        }),
        _ => Err(bad_args("a KDF needs kdf_version 1 or 2 and kdf_params")),
    }
}

fn kdf_json(kdf: PasswordKdf) -> Value {
    let (version, params) = kdf_to_wire(kdf);
    json!({ "kdf_version": version, "kdf_params": params })
}

fn identity_of(v: &Value) -> Result<(String, String, String, Option<String>), CallError> {
    let s = |k: &str| {
        v.get(k)
            .and_then(Value::as_str)
            .map(str::to_owned)
            .ok_or_else(|| bad_args(format!("identity needs \"{k}\"")))
    };
    Ok((
        s("userId")?,
        s("publicKey")?,
        s("signingKey")?,
        v.get("pqFingerprint")
            .and_then(Value::as_str)
            .map(str::to_owned),
    ))
}

/// The sender's post-quantum identity: from `pqSeed` (its ML-DSA-65 seed) or `appKey`.
fn pq_signer(a: &Args) -> Result<Option<PqIdentity>, CallError> {
    if let Some(seed) = a.opt_b32("pqSeed")? {
        return Ok(Some(PqIdentity::from_signing_seed(seed)));
    }
    Ok(a.opt_b32("appKey")?.map(|k| derive_pq_identity(&k)))
}

fn blob_header_arg(a: &Args) -> Result<Vec<u8>, CallError> {
    let h = a.bytes("header")?;
    parse_blob_header(&h)?;
    Ok(h)
}

/// A token as `token` (its text) or as `id` and `secret` (base64).
fn api_token(a: &Args) -> Result<ApiTokenParts, CallError> {
    let invalid = || CallError {
        code: "invalid_api_token",
        message: "not an Atlas API token".into(),
    };
    match a.opt_s("token") {
        Some(t) => parse_api_token(t).map_err(|_| invalid()),
        None => {
            let id = a.s("id")?;
            if uuid::Uuid::parse_str(id).is_err() {
                return Err(invalid());
            }
            Ok(ApiTokenParts {
                id: id.to_lowercase(),
                secret: a.b32("secret")?,
            })
        }
    }
}

fn api_token_json(p: &ApiTokenParts) -> Value {
    json!({ "token": format_api_token(p), "id": p.id, "secret": to_base64(&p.secret) })
}

fn dispatch(method: &str, a: &Args) -> R {
    Ok(match method {
        "version" => json!({ "bridge": BRIDGE_VERSION, "crate": env!("CARGO_PKG_VERSION") }),

        // ─── App definitions and the field policy ───────────────────────────────────────
        "registerApp" => {
            let def = match a.v("definition")? {
                Value::String(s) => AppDefinition::from_json(s),
                v => AppDefinition::from_json(&v.to_string()),
            }
            .map_err(bad_args)?;
            register_app(def).map_err(|m| CallError {
                code: "app_definition",
                message: m,
            })?;
            Value::Null
        }
        "shouldEncryptField" => {
            field_policy::should_encrypt_field(a.s("kind")?, a.s("field")?).into()
        }
        "isPublicField" => field_policy::is_public_field(a.s("kind")?, a.s("field")?).into(),
        "wireKindOf" => field_policy::wire_kind_of(a.s("kind")?).into(),
        "realKindOf" => field_policy::real_kind_of(a.s("wire")?, a.opt_s("publicField")).into(),
        "kindsOfWire" => field_policy::kinds_of_wire(a.s("wire")?).into(),
        "isSealedWireKind" => field_policy::is_sealed_wire_kind(a.s("wire")?).into(),
        "isLegacyWireKind" => field_policy::is_legacy_wire_kind(a.s("wire")?).into(),
        "legacyEncrypted" => field_policy::legacy_encrypted(a.s("kind")?, a.s("field")?).into(),

        // ─── AES-GCM and key wraps ──────────────────────────────────────────────────────
        "encryptAesGcm" => to_json(&encrypt_aes_gcm_with_iv(
            &a.bytes("key")?,
            &a.bytes("data")?,
            &a.opt_bytes("aad")?.unwrap_or_default(),
            fixed(a, "iv")?.unwrap_or_else(random_bytes),
        )?),
        "decryptAesGcm" => b64(decrypt_aes_gcm(
            &a.bytes("key")?,
            &a.de("payload")?,
            &a.opt_bytes("aad")?.unwrap_or_default(),
        )?),
        "encryptJson" => to_json(&encrypt_json(&a.bytes("key")?, a.v("value")?)?),
        "decryptJson" => decrypt_json(&a.bytes("key")?, &a.de("payload")?)?,
        "generateKey" => b64(random_bytes::<32>()),
        "wrapKey" => to_json(&wrap_key(&a.bytes("target")?, &a.bytes("wrappingKey")?)?),
        "unwrapKey" => b64(unwrap_key(&a.de("wrapped")?, &a.bytes("wrappingKey")?)?),
        "wrapProjectKey" => to_json(&wrap_project_key(
            &a.bytes("pek")?,
            &a.bytes("dek")?,
            a.s("projectId")?,
        )?),
        "unwrapProjectKey" => {
            let w = a.v("wrapped")?;
            let payload: EncryptedPayload = a.de("wrapped")?;
            b64(unwrap_project_key(
                &payload,
                w.get("v"),
                &a.bytes("dek")?,
                a.s("projectId")?,
            )?)
        }
        "projectKeyId" => project_key_id(&a.bytes("pek")?).into(),
        "isEncryptedEnvelope" => is_encrypted_envelope(a.v("value")?).into(),

        // ─── Field envelopes ────────────────────────────────────────────────────────────
        "paddedLength" => {
            let len = match a.opt_usize("min")? {
                Some(min) => padded_length_from(a.usize("n")?, min)?,
                None => padded_length(a.usize("n")?)?,
            };
            u64::try_from(len)
                .map_err(|_| bad_args("padded length overflow"))?
                .into()
        }
        "encryptField" => {
            let at = FieldLocation {
                entity: a.s("entity")?,
                entity_id: a.s("entityId")?,
                field: a.s("field")?,
            };
            encrypt_field(
                &a.bytes("key")?,
                a.s("kid")?,
                &a.scope("scope")?,
                at,
                a.v("value")?,
            )?
            .to_value()
        }
        "decryptField" => {
            let at = FieldLocation {
                entity: a.s("entity")?,
                entity_id: a.s("entityId")?,
                field: a.s("field")?,
            };
            decrypt_field(&a.bytes("key")?, &a.scope("scope")?, at, &a.de("envelope")?)?
        }
        "sealField" => {
            let at = FieldLocation {
                entity: a.s("entity")?,
                entity_id: a.s("entityId")?,
                field: a.s("field")?,
            };
            let sealed = SealedField {
                kind: a.s("sealedKind")?.to_owned(),
                field: a.s("sealedField")?.to_owned(),
                value: a.v("value")?.clone(),
            };
            seal_field(
                &a.bytes("key")?,
                a.s("kid")?,
                &a.scope("scope")?,
                at,
                &sealed,
            )?
            .to_value()
        }
        "openSealedField" => {
            let at = FieldLocation {
                entity: a.s("entity")?,
                entity_id: a.s("entityId")?,
                field: a.s("field")?,
            };
            let env = FieldEnvelope::from_value_v3(a.v("envelope")?)
                .ok_or_else(|| bad_args("not a version 3 envelope"))?;
            let f = open_sealed_field(&a.bytes("key")?, &a.scope("scope")?, at, &env)?;
            json!({ "kind": f.kind, "field": f.field, "value": f.value })
        }
        "fieldTagKey" => b64(field_tag_key(&a.bytes("key")?)),
        "fieldTag" => {
            let tag_key: [u8; 32] = a.b32("tagKey")?;
            field_tag(&tag_key, a.s("entityId")?, a.s("kind")?, a.s("field")?).into()
        }

        // ─── X25519, X-Wing and sealed keys ─────────────────────────────────────────────
        "generateX25519Keypair" => {
            let (secret, public) = generate_x25519_keypair();
            json!({ "secretKey": to_base64(&secret), "publicKey": public })
        }
        "x25519PublicKey" => x25519_public_key(&a.b32("secretKey")?).into(),
        "sealKey" => to_json(&seal_key(&a.bytes("target")?, a.s("recipientPublicKey")?)?),
        "unsealKey" => b64(unseal_key(&a.de("sealed")?, &a.b32("secretKey")?)?),
        "sealKeyPq" => to_json(&seal_key_pq_with(
            &a.bytes("target")?,
            a.s("recipientKemPublicKey")?,
            fixed(a, "randomness")?.unwrap_or_else(random_bytes),
            fixed(a, "iv")?.unwrap_or_else(random_bytes),
        )?),
        "unsealKeyPq" => {
            let seed = match a.opt_b32("kemSeed")? {
                Some(s) => s,
                None => derive_pq_identity(&a.b32("appKey")?).kem_seed,
            };
            b64(unseal_key_pq(&a.de("sealed")?, &seed)?)
        }
        // Either form: X25519 with `secretKey`, X-Wing with the identity of `appKey`.
        "unsealAny" => match AnySealed::parse(a.v("sealed")?)? {
            AnySealed::X25519(s) => b64(unseal_key(&s, &a.b32("secretKey")?)?),
            AnySealed::Xwing(s) => b64(unseal_key_pq(
                &s,
                &derive_pq_identity(&a.b32("appKey")?).kem_seed,
            )?),
        },
        "xwingPublicKey" => xwing_public_key(&a.b32("seed")?).into(),
        "derivePqIdentity" => {
            let id = derive_pq_identity(&a.b32("appKey")?);
            json!({
                "kemSeed": to_base64(&id.kem_seed),
                "signingSeed": to_base64(id.signing_seed()),
                "kemPublicKey": id.kem_public_key,
                "signingPublicKey": id.signing_public_key,
                "fingerprint": pq_fingerprint(&id.kem_public_key, &id.signing_public_key)?,
            })
        }
        "deriveRecoveryKemSeed" => b64(derive_recovery_kem_seed(
            &a.bytes("phraseSeed")?,
            &a.bytes("salt")?,
        )),
        "pqFingerprint" => pq_fingerprint(a.s("kemPublicKey")?, a.s("signingPublicKey")?)?.into(),
        "isXwingPublicKey" => is_xwing_public_key(a.s("hex")?).into(),
        "isMlDsa65PublicKey" => is_ml_dsa65_public_key(a.s("hex")?).into(),
        "mlDsaSign" => hex::encode(ml_dsa_sign_seed(
            &a.b32("seed")?,
            &a.bytes("message")?,
            a.opt("deterministic").and_then(Value::as_bool) == Some(true),
        ))
        .into(),
        // X-Wing to a public key, then HKDF-SHA256 (`info`) to an AES-256-GCM key.
        "xwingSeal" => {
            let (encapsulated, encrypted_key) = xwing_seal_with(
                &a.bytes("target")?,
                a.s("recipientPublicKey")?,
                a.s("info")?,
                &a.opt_bytes("aad")?.unwrap_or_default(),
                fixed(a, "randomness")?.unwrap_or_else(random_bytes),
                fixed(a, "iv")?.unwrap_or_else(random_bytes),
            )?;
            json!({ "encapsulated": encapsulated, "encryptedKey": to_json(&encrypted_key) })
        }
        "xwingOpen" => {
            let sealed = a.v("sealed")?;
            let enc = sealed
                .get("encapsulated")
                .and_then(Value::as_str)
                .ok_or_else(|| bad_args("sealed needs \"encapsulated\""))?;
            let payload: EncryptedPayload =
                serde_json::from_value(sealed.get("encryptedKey").cloned().unwrap_or(Value::Null))
                    .map_err(|e| bad_args(format!("sealed.encryptedKey: {e}")))?;
            b64(xwing_open(
                enc,
                &payload,
                &a.b32("seed")?,
                a.s("info")?,
                &a.opt_bytes("aad")?.unwrap_or_default(),
            )?)
        }
        "mlDsaVerify" => {
            let sig =
                hex::decode(a.s("signature")?).map_err(|_| bad_args("signature is not hex"))?;
            ml_dsa_verify(a.s("publicKey")?, &sig, &a.bytes("message")?).into()
        }

        // ─── Signing identities and key deliveries ──────────────────────────────────────
        "generateSigningKeypair" => {
            let (secret, public) = generate_signing_keypair();
            json!({ "secretKey": to_base64(&secret), "publicKey": public })
        }
        "ed25519Sign" => ed25519_sign(&a.b32("secretKey")?, &a.bytes("message")?).into(),
        "ed25519Verify" => {
            ed25519_verify(a.s("publicKey")?, a.s("signature")?, &a.bytes("message")?).into()
        }
        "signingPublicKey" => signing_public_key(&a.b32("secretKey")?).into(),
        "wrapSigningKey" => {
            let p = wrap_signing_key(&a.b32("secretKey")?, &a.bytes("dek")?)?;
            json!({ "v": 1, "iv": p.iv, "ct": p.ct })
        }
        "unwrapSigningKey" => b64(unwrap_signing_key(
            &a.de("wrapped")?,
            &a.bytes("dek")?,
            a.s("publicKey")?,
        )?),
        "deliveryMessage" => {
            let sealed = AnySealed::parse(a.v("sealed")?)?;
            let version = a.opt_u8("version")?.unwrap_or(1);
            b64(delivery_message_v(&delivery(a, &sealed)?, version)?)
        }
        "signDelivery" => {
            let sealed = AnySealed::parse(a.v("sealed")?)?;
            sign_delivery(&a.b32("secretKey")?, &delivery(a, &sealed)?)?.into()
        }
        "signDeliveryHybrid" => {
            let sealed = AnySealed::parse(a.v("sealed")?)?;
            let pq = pq_signer(a)?.ok_or_else(|| bad_args("missing \"pqSeed\" or \"appKey\""))?;
            let f = delivery(a, &sealed)?;
            if a.opt("deterministic").and_then(Value::as_bool) == Some(true) {
                sign_delivery_hybrid_deterministic(&a.b32("secretKey")?, &pq, &f)?
            } else {
                sign_delivery_hybrid(&a.b32("secretKey")?, &pq, &f)?
            }
            .into()
        }
        "verifyDelivery" => {
            let sealed = AnySealed::parse(a.v("sealed")?)?;
            verify_delivery(a.s("publicKey")?, a.s("signature")?, &delivery(a, &sealed)?).into()
        }
        "verifyDeliveryFrom" => {
            let sealed = AnySealed::parse(a.v("sealed")?)?;
            verify_delivery_from(
                a.s("signingKey")?,
                a.opt_s("pqSigningKey"),
                a.s("signature")?,
                &delivery(a, &sealed)?,
            )
            .into()
        }
        // Seal a project key to a member (X-Wing when they published a key for it) and sign it,
        // hybrid when the sender's `appKey` is given (its post-quantum identity is published).
        "sealDelivery" => {
            let pek = a.bytes("pek")?;
            let sealed = match a.opt_s("recipientKemPublicKey") {
                Some(kem) => AnySealed::Xwing(seal_key_pq(&pek, kem)?),
                None => AnySealed::X25519(seal_key(&pek, a.s("recipientPublicKey")?)?),
            };
            let f = delivery(a, &sealed)?;
            let secret = a.b32("signingKey")?;
            let signature = match pq_signer(a)? {
                Some(pq) => sign_delivery_hybrid(&secret, &pq, &f)?,
                None => sign_delivery(&secret, &f)?,
            };
            json!({ "sealed": sealed.to_value(), "signature": signature })
        }
        "safetyNumber" => {
            let (au, ap, asg, apq) = identity_of(a.v("a")?)?;
            let (bu, bp, bsg, bpq) = identity_of(a.v("b")?)?;
            safety_number(
                &IdentityKeys {
                    user_id: &au,
                    public_key: &ap,
                    signing_key: &asg,
                    pq_fingerprint: apq.as_deref(),
                },
                &IdentityKeys {
                    user_id: &bu,
                    public_key: &bp,
                    signing_key: &bsg,
                    pq_fingerprint: bpq.as_deref(),
                },
            )?
            .into()
        }

        // ─── Passwords ──────────────────────────────────────────────────────────────────
        // A KDF is `{ kdf_version, kdf_params }`, as the server writes it.
        "kdfFromWire" => match kdf_from_wire(
            a.opt("kdf_version").unwrap_or(&Value::Null),
            a.opt("kdf_params").unwrap_or(&Value::Null),
        )? {
            Some(k) => kdf_json(k),
            None => Value::Null,
        },
        "kdfForNewCredential" => kdf_json(kdf_for_new_credential(
            a.opt("kdf_version").unwrap_or(&Value::Null),
        )),
        "generateSalt" => generate_salt().into(),
        "deriveAuthAndMek" => {
            let master = master_key(a.s("password")?, a.s("salt")?, kdf_of(a.v("kdf")?)?)?;
            let k = expand_master_key(&master);
            json!({
                "masterKey": to_base64(&master),
                "authHash": k.auth_hash,
                "mek": to_base64(&k.mek),
            })
        }
        "argon2id" => b64(argon2id(
            &a.bytes("password")?,
            &a.bytes("salt")?,
            a.u32("memoryKib")?,
            a.u32("iterations")?,
            a.u32("parallelism")?,
            a.usize("length")?,
        )?),

        // ─── Recovery phrase and root key ───────────────────────────────────────────────
        "generateRecoveryPhrase" => generate_recovery_phrase().into(),
        "validateRecoveryPhrase" => validate_recovery_phrase(a.s("phrase")?).into(),
        "deriveRecoveryKeys" => {
            let k = derive_recovery_keys(a.s("phrase")?, a.s("salt")?)?;
            json!({
                "wrapKey": to_base64(&k.wrap_key),
                "authSecretKey": to_base64(&k.auth_secret_key),
                "authPublicKey": k.auth_public_key,
                "kemSeed": to_base64(&k.kem_seed),
                "kemPublicKey": k.kem_public_key,
            })
        }
        "generateAccountId" => random_uuid().into(),
        "wrapRootKey" => to_json(&wrap_root_key(
            &a.b32("root")?,
            &a.b32("wrappingKey")?,
            a.s("userId")?,
            a.s("slot")?,
        )?),
        "unwrapRootKey" => b64(unwrap_root_key(
            &a.de("wrap")?,
            &a.b32("wrappingKey")?,
            a.s("userId")?,
            a.s("slot")?,
        )?),
        "sealRootKey" => to_json(&seal_root_key(
            &a.b32("root")?,
            a.s("recoveryPublicKey")?,
            a.s("userId")?,
        )?),
        "unsealRootKey" => b64(unseal_root_key(
            &a.de("sealed")?,
            &a.b32("recoverySecret")?,
            a.s("userId")?,
        )?),
        "sealRootKeyPq" => to_json(&seal_root_key_pq_with(
            &a.b32("root")?,
            a.s("recoveryKemPublicKey")?,
            a.s("userId")?,
            fixed(a, "randomness")?.unwrap_or_else(random_bytes),
            fixed(a, "iv")?.unwrap_or_else(random_bytes),
        )?),
        "unsealRootKeyPq" => b64(unseal_root_key_pq(
            &a.de("sealed")?,
            &a.b32("recoveryKemSeed")?,
            a.s("userId")?,
        )?),
        "openRecoverySlot" => b64(open_recovery_slot(
            &a.de("slot")?,
            &a.b32("wrapKey")?,
            &a.b32("secretKey")?,
            a.opt_b32("kemSeed")?.as_ref(),
            a.s("userId")?,
        )?),
        "wrapAppKey" => to_json(&wrap_app_key(
            &a.b32("appKey")?,
            &a.b32("root")?,
            a.s("userId")?,
            a.s("app")?,
        )?),
        "unwrapAppKey" => b64(unwrap_app_key(
            &a.de("wrap")?,
            &a.b32("root")?,
            a.s("userId")?,
            a.s("app")?,
        )?),
        "wrapAppPrivateKey" => to_json(&wrap_app_private_key(
            &a.b32("privateKey")?,
            &a.b32("appKey")?,
            a.s("userId")?,
            a.s("app")?,
        )?),
        "unwrapAppPrivateKey" => b64(unwrap_app_private_key(
            &a.de("wrap")?,
            &a.b32("appKey")?,
            a.s("userId")?,
            a.s("app")?,
        )?),

        // ─── API tokens ─────────────────────────────────────────────────────────────────
        "generateApiToken" => api_token_json(&generate_api_token()),
        "parseApiToken" | "formatApiToken" => api_token_json(&api_token(a)?),
        "deriveApiTokenKeys" => {
            let k = derive_api_token_keys(&api_token(a)?);
            json!({ "auth": k.auth, "wrapKey": to_base64(&k.wrap_key) })
        }
        "wrapKeysForApiToken" => {
            let w = wrap_keys_for_api_token(
                &api_token(a)?,
                a.s("userId")?,
                &a.b32("dek")?,
                &a.b32("privateKey")?,
            )?;
            json!({
                "wrapped_dek": to_json(&w.wrapped_dek),
                "wrapped_private_key": to_json(&w.wrapped_private_key),
            })
        }
        "unwrapApiTokenKeys" => {
            let (dek, pk) = unwrap_api_token_keys(
                &api_token(a)?,
                a.s("userId")?,
                &a.de("wrapped_dek")?,
                &a.de("wrapped_private_key")?,
            )?;
            json!({ "dek": to_base64(&dek), "privateKey": to_base64(&pk) })
        }
        "wrapAppKeysForApiToken" => to_json(&wrap_app_keys_for_api_token(
            &api_token(a)?,
            a.s("userId")?,
            a.s("app")?,
            &a.b32("appKey")?,
            &a.b32("privateKey")?,
        )?),
        "unwrapApiTokenAppKeys" => {
            let (key, pk) = unwrap_api_token_app_keys(
                &api_token(a)?,
                a.s("userId")?,
                a.s("app")?,
                &a.de("wraps")?,
            )?;
            json!({ "appKey": to_base64(&key), "privateKey": to_base64(&pk) })
        }

        // ─── Passkeys ───────────────────────────────────────────────────────────────────
        "passkeyPrfInput" => passkey_prf_input_base64url().into(),
        "normalizeCredentialId" => normalize_credential_id(a.s("credentialId")?)?.into(),
        "passkeySlot" => passkey_slot(a.s("credentialId")?)?.into(),
        "derivePasskeySlotKey" => b64(derive_passkey_slot_key(
            &a.bytes("prfOutput")?,
            a.s("credentialId")?,
        )?),
        "decodeBase64Url" => b64(decode_base64url(a.s("text")?)?),
        "encodeBase64Url" => URL_SAFE_NO_PAD.encode(a.bytes("data")?).into(),

        // ─── Sharing ────────────────────────────────────────────────────────────────────
        "sealInvitePreview" => to_json(&seal_invite_preview(
            &a.bytes("pek")?,
            a.s("kid")?,
            a.s("projectId")?,
            a.v("preview")?,
        )?),
        "openInvitePreview" => {
            open_invite_preview(&a.bytes("pek")?, a.s("projectId")?, &a.de("sealed")?)?
        }

        // ─── Attachments ────────────────────────────────────────────────────────────────
        "wrapAttachmentKey" => to_json(&wrap_attachment_key(
            &a.bytes("aek")?,
            &a.bytes("key")?,
            a.s("kid")?,
            &a.scope("scope")?,
            a.s("attachmentId")?,
        )?),
        "unwrapAttachmentKey" => b64(unwrap_attachment_key(
            a.v("wrapped")?,
            &a.bytes("key")?,
            &a.scope("scope")?,
            a.s("attachmentId")?,
        )?),
        "sealBlob" => {
            let chunk = a.opt_usize("chunkSize")?;
            let prefix = a.opt_bytes("noncePrefix")?;
            let sealed = match (prefix, chunk) {
                (None, None) => seal_blob(&a.bytes("aek")?, &a.bytes("data")?)?,
                (p, c) => seal_blob_with(
                    &a.bytes("aek")?,
                    &a.bytes("data")?,
                    match p {
                        Some(p) => p
                            .try_into()
                            .map_err(|_| bad_args("the nonce prefix must be 8 bytes"))?,
                        None => random_bytes(),
                    },
                    c.unwrap_or(BLOB_CHUNK_SIZE),
                )?,
            };
            b64(sealed)
        }
        // The chunk-level steps of a streamed blob; the host frames the stream.
        "blobHeader" => b64(blob_header(
            a.opt_usize("chunkSize")?.unwrap_or(BLOB_CHUNK_SIZE),
            fixed(a, "noncePrefix")?.unwrap_or_else(random_bytes),
        )?),
        "parseBlobHeader" => u64::try_from(parse_blob_header(&a.bytes("header")?)?)
            .map_err(|_| bad_args("chunk size overflow"))?
            .into(),
        "sealBlobChunk" => b64(seal_blob_chunk(
            &a.bytes("aek")?,
            &blob_header_arg(a)?,
            a.u32("index")?,
            &a.bytes("chunk")?,
            a.opt("last").and_then(Value::as_bool) == Some(true),
        )?),
        "openBlobChunk" => b64(open_blob_chunk(
            &a.bytes("aek")?,
            &blob_header_arg(a)?,
            a.u32("index")?,
            &a.bytes("sealed")?,
            a.opt("last").and_then(Value::as_bool) == Some(true),
        )?),
        "openLegacyBlob" => b64(open_legacy_blob(&a.bytes("aek")?, &a.bytes("blob")?)?),
        "openBlob" => b64(open_blob(
            &a.bytes("aek")?,
            &a.bytes("blob")?,
            a.opt_s("expectedPlainSha"),
        )?),
        "sealedBlobSize" => u64::try_from(sealed_blob_size(
            a.usize("plainSize")?,
            a.opt_usize("chunkSize")?.unwrap_or(BLOB_CHUNK_SIZE),
        )?)
        .map_err(|_| bad_args("blob size overflow"))?
        .into(),
        "maxPlainSize" => u64::try_from(max_plain_size(
            a.usize("blobSize")?,
            a.opt_usize("chunkSize")?.unwrap_or(BLOB_CHUNK_SIZE),
        )?)
        .map_err(|_| bad_args("blob size overflow"))?
        .into(),

        _ => {
            return Err(CallError {
                code: "unknown_method",
                message: format!("no method \"{method}\""),
            })
        }
    })
}

#[cfg(test)]
mod tests;
