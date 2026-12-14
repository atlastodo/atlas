use serde_json::{json, Value};

use super::call;

fn ok(method: &str, args: Value) -> Value {
    let out: Value = serde_json::from_str(&call(method, &args.to_string())).unwrap();
    match out.get("ok") {
        Some(v) => v.clone(),
        None => panic!("{method}: {out}"),
    }
}

fn err(method: &str, args: Value) -> String {
    let out: Value = serde_json::from_str(&call(method, &args.to_string())).unwrap();
    out["err"]["code"]
        .as_str()
        .unwrap_or_else(|| panic!("{method} succeeded: {out}"))
        .to_owned()
}

fn fixture(name: &str) -> Value {
    let path = format!("{}/../../test-vectors/{name}", env!("CARGO_MANIFEST_DIR"));
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

#[test]
fn answers_and_refuses_in_json() {
    assert_eq!(ok("version", json!({}))["bridge"], 1);
    assert_eq!(err("nope", json!({})), "unknown_method");
    assert_eq!(err("projectKeyId", json!({})), "bad_args");
    assert_eq!(
        serde_json::from_str::<Value>(&call("version", "[1]")).unwrap()["err"]["code"],
        "bad_args"
    );
}

#[test]
fn round_trips_through_the_json_surface() {
    let key = ok("generateKey", json!({}));
    let env = ok(
        "encryptField",
        json!({"key": key, "kid": "dek", "scope": "personal", "entity": "task", "entityId": "t1", "field": "title", "value": "Hi"}),
    );
    let back = ok(
        "decryptField",
        json!({"key": key, "scope": "personal", "entity": "task", "entityId": "t1", "field": "title", "envelope": env}),
    );
    assert_eq!(back, "Hi");
    assert_eq!(
        err(
            "decryptField",
            json!({"key": key, "scope": "project:p", "entity": "task", "entityId": "t1", "field": "title", "envelope": env}),
        ),
        "crypto"
    );

    // A delivery: sealed X-Wing to the recipient's identity, signed hybrid, verified, opened.
    let recipient_app = ok("generateKey", json!({}));
    let rid = ok("derivePqIdentity", json!({"appKey": recipient_app}));
    let signer = ok("generateSigningKeypair", json!({}));
    let sender_app = ok("generateKey", json!({}));
    let sid = ok("derivePqIdentity", json!({"appKey": sender_app}));
    let x = ok("generateX25519Keypair", json!({}));
    let pek = ok("generateKey", json!({}));
    let kid = ok("projectKeyId", json!({"pek": pek}));
    let d = ok(
        "sealDelivery",
        json!({
            "pek": pek, "projectId": "p", "recipientId": "u", "keyId": kid,
            "recipientPublicKey": x["publicKey"], "recipientKemPublicKey": rid["kemPublicKey"],
            "signingKey": signer["secretKey"], "appKey": sender_app,
        }),
    );
    assert_eq!(d["sealed"]["kem"], "xwing");
    let verified = ok(
        "verifyDeliveryFrom",
        json!({
            "signingKey": signer["publicKey"], "pqSigningKey": sid["signingPublicKey"],
            "signature": d["signature"], "projectId": "p", "recipientId": "u", "keyId": kid,
            "sealed": d["sealed"],
        }),
    );
    assert_eq!(verified, true);
    let opened = ok(
        "unsealAny",
        json!({"sealed": d["sealed"], "appKey": recipient_app}),
    );
    assert_eq!(opened, pek);
}

#[test]
fn reproduces_shared_vectors_through_the_surface() {
    let f = fixture("passkey_vectors.json");
    assert_eq!(ok("passkeyPrfInput", json!({})), f["prf_input"]);
    for v in f["vectors"].as_array().unwrap() {
        let prf = super::to_base64(&hex::decode(v["prf_output"].as_str().unwrap()).unwrap());
        let key = ok(
            "derivePasskeySlotKey",
            json!({"prfOutput": prf, "credentialId": v["credential_id"]}),
        );
        let root = ok(
            "unwrapRootKey",
            json!({"wrap": v["passkey_slot"], "wrappingKey": key, "userId": v["user_id"], "slot": v["slot"]}),
        );
        let hex_root =
            hex::encode(atlas_client::crypto::from_base64(root.as_str().unwrap()).unwrap());
        assert_eq!(hex_root, v["root_key"].as_str().unwrap());
    }
}

#[test]
fn rejects_out_of_range_numbers_and_invalid_utf8() {
    let key = ok("generateKey", json!({}));
    let header = ok("blobHeader", json!({}));
    assert_eq!(
        err(
            "sealBlobChunk",
            json!({"aek": key, "header": header, "index": (u32::MAX as u64) + 1, "chunk": ""}),
        ),
        "bad_args"
    );
    assert_eq!(
        err(
            "openBlobChunk",
            json!({"aek": key, "header": header, "index": (u32::MAX as u64) + 1, "sealed": ""}),
        ),
        "bad_args"
    );
    assert_eq!(
        err("sealedBlobSize", json!({"plainSize": 10, "chunkSize": 0})),
        "crypto"
    );
    assert_eq!(
        err("maxPlainSize", json!({"blobSize": 100, "chunkSize": 0})),
        "crypto"
    );
    assert_eq!(err("paddedLength", json!({"n": u64::MAX})), "crypto");

    // Invalid UTF-8 in FFI returns bad_args rather than lossy substitution.
    let bad = b"\xff\xfe\0";
    let method = b"version\0";
    unsafe {
        let ptr = crate::ffi::atlas_bridge_call(method.as_ptr().cast(), bad.as_ptr().cast());
        let out = std::ffi::CStr::from_ptr(ptr).to_str().unwrap().to_owned();
        crate::ffi::atlas_bridge_free(ptr);
        let parsed: Value = serde_json::from_str(&out).unwrap();
        assert_eq!(parsed["err"]["code"], "bad_args");
    }
}
