//! Integration tests for the account's post-quantum public keys (`auth::pq`, docs/decisions/0007):
//! published at signup or once by `PUT /auth/pq-identity`, handed out with the other identity keys,
//! and the phrase's X-Wing key kept in step with the phrase.

use atlas_server::{app, config::Config, db, state::AppState};
use axum::body::Body;
use axum::http::{Request, StatusCode};
use axum::Router;
use http_body_util::BodyExt;
use serde_json::{json, Value};
use tower::ServiceExt;
use uuid::Uuid;

const PASSWORD: &str = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90";

fn test_database_url() -> String {
    std::env::var("TEST_DATABASE_URL")
        .unwrap_or_else(|_| "postgres://atlas:atlas@127.0.0.1:5432/atlas_test".into())
}

async fn setup() -> Router {
    let pool = db::connect(&test_database_url()).await.expect("connect");
    db::migrate(&pool).await.expect("migrate");
    app(AppState::new(
        pool,
        Config {
            database_url: test_database_url(),
            jwt_secret: b"integration-test-secret-32-bytes-x".to_vec(),
            access_ttl_seconds: 900,
            refresh_ttl_seconds: 3600,
            port: 8080,
            admin_emails: Vec::new(),
            signup_enabled: true,
            activity_retention_days: 0,
            bug_reports_enabled: true,
            op_retention_days: 0,
            max_push_bytes: 2 * 1024 * 1024,
            refresh_token_retention_days: 30,
            attachments_enabled: false,
            blob_backend: atlas_server::config::BlobBackend::Fs,
            blob_dir: None,
            max_blob_bytes: 25 * 1024 * 1024,
            blob_quota_bytes: 1024 * 1024 * 1024,
            blob_gc_grace_days: 7,
            max_blob_transfers: 16,
            apps: vec!["todo".into()],
            passkeys: None,
            android_asset_links: None,
            static_dir: None,
        },
    ))
}

async fn send(
    router: &Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Value,
) -> (StatusCode, Value) {
    let mut b = Request::builder()
        .method(method)
        .uri(uri)
        .header("content-type", "application/json")
        .header("x-atlas-sync-protocol", "7");
    if let Some(t) = token {
        b = b.header("authorization", format!("Bearer {t}"));
    }
    let req = b
        .body(Body::from(serde_json::to_vec(&body).unwrap()))
        .unwrap();
    let res = router.clone().oneshot(req).await.unwrap();
    let status = res.status();
    let bytes = res.into_body().collect().await.unwrap().to_bytes();
    let value = if bytes.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).unwrap_or(Value::Null)
    };
    (status, value)
}

fn wrapped(tag: &str) -> Value {
    json!({ "iv": "A".repeat(16), "ct": tag })
}

/// A signup body with the E2EE key material every account carries, plus `extra` fields.
fn signup_body(email: &str, extra: Value) -> Value {
    let mut body = json!({
        "email": email,
        "password": PASSWORD,
        "salt": "00".repeat(16),
        "public_key": "11".repeat(32),
        "recovery_public_key": "22".repeat(32),
        "encrypted_dek": wrapped("dek"),
        "encrypted_private_key": wrapped("priv"),
        "recovery_encrypted_dek": wrapped("rdek"),
        "recovery_encrypted_private_key": wrapped("rpriv"),
    });
    for (k, v) in extra.as_object().unwrap() {
        body[k] = v.clone();
    }
    body
}

fn unique_email() -> String {
    format!("id-{}@example.com", Uuid::now_v7())
}

async fn signup(router: &Router, email: &str, extra: Value) -> Value {
    let (status, body) = send(
        router,
        "POST",
        "/auth/signup",
        None,
        signup_body(email, extra),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED, "signup: {body}");
    body
}

fn xwing(n: u8) -> String {
    use x_wing::{Decapsulator, KeyExport};
    hex::encode(
        x_wing::DecapsulationKey::from([n; 32])
            .encapsulation_key()
            .to_bytes(),
    )
}

fn mldsa(n: u8) -> String {
    format!("{n:02x}").repeat(1952)
}

async fn pq_identity(router: &Router, token: &str) -> Value {
    let (status, body) = send(router, "GET", "/auth/pq-identity", Some(token), json!({})).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body
}

#[tokio::test]
async fn signup_publishes_the_post_quantum_keys() {
    let router = setup().await;
    let email = unique_email();
    let auth = signup(
        &router,
        &email,
        json!({
            "kem_public_key": xwing(1),
            "pq_signing_public_key": mldsa(2),
            "recovery_kem_public_key": xwing(3),
        }),
    )
    .await;
    assert_eq!(auth["kem_public_key"], xwing(1));
    assert_eq!(auth["pq_signing_public_key"], mldsa(2));
    assert_eq!(auth["recovery_kem_public_key"], xwing(3));
    let token = auth["access_token"].as_str().unwrap();
    let stored = pq_identity(&router, token).await;
    assert_eq!(
        stored,
        json!({ "kem_public_key": xwing(1), "pq_signing_public_key": mldsa(2) })
    );

    let (status, login) = send(
        &router,
        "POST",
        "/auth/login",
        None,
        json!({ "email": email, "password": PASSWORD }),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{login}");
    assert_eq!(login["kem_public_key"], xwing(1));
    assert_eq!(login["recovery_kem_public_key"], xwing(3));

    let (status, published) = send(
        &router,
        "GET",
        &format!("/users/public-key?email={email}"),
        Some(token),
        json!({}),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{published}");
    assert_eq!(published["kem_public_key"], xwing(1));
    assert_eq!(published["pq_signing_public_key"], mldsa(2));
}

#[tokio::test]
async fn signup_checks_the_post_quantum_keys() {
    let router = setup().await;
    for extra in [
        json!({ "kem_public_key": xwing(1) }),
        json!({ "pq_signing_public_key": mldsa(2) }),
        json!({ "kem_public_key": mldsa(2), "pq_signing_public_key": xwing(1) }),
        json!({ "kem_public_key": "zz".repeat(1216), "pq_signing_public_key": mldsa(2) }),
        json!({ "recovery_kem_public_key": "22".repeat(32) }),
    ] {
        let (status, body) = send(
            &router,
            "POST",
            "/auth/signup",
            None,
            signup_body(&unique_email(), extra.clone()),
        )
        .await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{extra}: {body}");
    }
}

#[tokio::test]
async fn an_account_publishes_its_post_quantum_keys_once() {
    let router = setup().await;
    let auth = signup(&router, &unique_email(), json!({})).await;
    let token = auth["access_token"].as_str().unwrap();
    assert!(auth.get("kem_public_key").is_none());
    assert_eq!(
        pq_identity(&router, token).await,
        json!({ "kem_public_key": null, "pq_signing_public_key": null })
    );
    let put = |kem: String, sig: String| {
        let router = router.clone();
        let token = token.to_owned();
        async move {
            send(
                &router,
                "PUT",
                "/auth/pq-identity",
                Some(&token),
                json!({ "kem_public_key": kem, "pq_signing_public_key": sig }),
            )
            .await
        }
    };
    // A fresh sign-in may install them.
    assert_eq!(put(xwing(4), mldsa(5)).await.0, StatusCode::NO_CONTENT);
    // The same keys again are a no-op; others are refused and the first stay.
    assert_eq!(put(xwing(4), mldsa(5)).await.0, StatusCode::NO_CONTENT);
    let (status, body) = put(xwing(6), mldsa(5)).await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert_eq!(body["code"], "pq_identity_already_set");
    assert_eq!(put(xwing(4), mldsa(7)).await.0, StatusCode::CONFLICT);
    assert_eq!(
        pq_identity(&router, token).await,
        json!({ "kem_public_key": xwing(4), "pq_signing_public_key": mldsa(5) })
    );
    let (status, _) = put("ab".into(), mldsa(5)).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn the_post_quantum_routes_need_a_session() {
    let router = setup().await;
    let (status, _) = send(&router, "GET", "/auth/pq-identity", None, json!({})).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let (status, _) = send(
        &router,
        "PUT",
        "/auth/pq-identity",
        None,
        json!({ "kem_public_key": xwing(1), "pq_signing_public_key": mldsa(2) }),
    )
    .await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn replacing_the_phrase_replaces_its_post_quantum_key() {
    let router = setup().await;
    let email = unique_email();
    let auth = signup(
        &router,
        &email,
        json!({ "recovery_kem_public_key": xwing(3) }),
    )
    .await;
    let token = auth["access_token"].as_str().unwrap();
    let replace = |kem: Option<String>| {
        let router = router.clone();
        let token = token.to_owned();
        async move {
            let mut body = json!({
                "current_password": PASSWORD,
                "recovery_public_key": "33".repeat(32),
                "recovery_encrypted_dek": wrapped("rdek2"),
                "recovery_encrypted_private_key": wrapped("rpriv2"),
            });
            if let Some(kem) = kem {
                body["recovery_kem_public_key"] = json!(kem);
            }
            send(
                &router,
                "POST",
                "/auth/recovery-key/replace",
                Some(&token),
                body,
            )
            .await
        }
    };
    assert_eq!(replace(Some(xwing(8))).await.0, StatusCode::NO_CONTENT);
    let (_, login) = send(
        &router,
        "POST",
        "/auth/login",
        None,
        json!({ "email": email, "password": PASSWORD }),
    )
    .await;
    assert_eq!(login["recovery_kem_public_key"], xwing(8));
    // A client predating the keys clears it: it belonged to the old phrase.
    assert_eq!(replace(None).await.0, StatusCode::NO_CONTENT);
    let (_, login) = send(
        &router,
        "POST",
        "/auth/login",
        None,
        json!({ "email": email, "password": PASSWORD }),
    )
    .await;
    assert!(login.get("recovery_kem_public_key").is_none(), "{login}");
}
