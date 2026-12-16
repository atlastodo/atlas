//! Integration tests for shared-project sync fan-out.
//!
//! A push on a shared project must replicate to every active member's partition and live channel,
//! be gated by the caller's role, and stop reaching a member once they're removed. Invite-accept
//! backfills the project's current state into the new member.

use std::collections::HashSet;
use std::time::Duration;

use atlas_server::{app, config::Config, db, state::AppState};
use axum::body::Body;
use axum::http::{Request, StatusCode};
use axum::Router;
use futures_util::StreamExt;
use http_body_util::BodyExt;
use serde_json::{json, Value};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message as WsMessage;
use tower::ServiceExt;
use uuid::Uuid;

mod common;
use common::wire::{self, opened, sealed, sets, tag, value_of, PROJECT, SEALED};

/// The credential a client sends for the account password: the auth hash it derives from it
/// (64 lowercase hex characters), which is what the server stores and compares.
const PASSWORD: &str = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90";

fn test_database_url() -> String {
    std::env::var("TEST_DATABASE_URL")
        .unwrap_or_else(|_| "postgres://atlas:atlas@127.0.0.1:5432/atlas_test".into())
}

async fn make_state() -> AppState {
    let pool = db::connect(&test_database_url()).await.expect("connect");
    db::migrate(&pool).await.expect("migrate");
    let config = Config {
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
    };
    AppState::new(pool, config)
}

async fn http(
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
        serde_json::from_slice(&bytes).unwrap()
    };
    (status, value)
}

struct User {
    token: String,
    id: String,
    email: String,
}

/// Adds the E2EE key material every signup must carry. Placeholders: these tests never decrypt.
fn with_keys(mut body: Value) -> Value {
    let wrapped = json!({ "iv": "A".repeat(16), "ct": "A".repeat(64) });
    let fields = body.as_object_mut().unwrap();
    fields.insert("salt".into(), json!("00".repeat(16)));
    fields.insert("public_key".into(), json!("11".repeat(32)));
    fields.insert("recovery_public_key".into(), json!("22".repeat(32)));
    for key in [
        "encrypted_dek",
        "encrypted_private_key",
        "recovery_encrypted_dek",
        "recovery_encrypted_private_key",
    ] {
        fields.insert(key.into(), wrapped.clone());
    }
    body
}

async fn new_user(router: &Router) -> User {
    let email = format!("s-{}@example.com", Uuid::now_v7());
    let (status, body) = http(
        router,
        "POST",
        "/auth/signup",
        None,
        with_keys(json!({ "email": email, "password": PASSWORD })),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    User {
        token: body["access_token"].as_str().unwrap().to_string(),
        id: body["user"]["id"].as_str().unwrap().to_string(),
        email,
    }
}

/// A set op of `field` on `entity` (a wire kind) in `scope`, stamped at `wall` by a fresh node.
fn op(
    entity: &str,
    entity_id: &str,
    scope: Option<&str>,
    field: &str,
    value: Value,
    wall: u64,
) -> Value {
    wire::set(
        entity,
        entity_id,
        scope,
        field,
        value,
        (wall, 0, Uuid::now_v7()),
    )
}

/// A project's op. Its scope does not route it (a project op goes to the project's members), so the
/// fixtures leave it out, as for a project no key was made for yet.
fn project_op(pid: &str, field: &str, value: Value, wall: u64) -> Value {
    op(PROJECT, pid, None, field, value, wall)
}

/// An op of sealed entity `eid` (task, section, comment, …) encrypted under project `pid`'s key.
fn item(eid: &str, pid: &str, field: &str, value: Value, wall: u64) -> Value {
    op(SEALED, eid, Some(pid), field, value, wall)
}

/// An op of sealed entity `eid` under the account's own key (no project, or a private one).
fn personal(eid: &str, field: &str, value: Value, wall: u64) -> Value {
    op(SEALED, eid, None, field, value, wall)
}

async fn push(router: &Router, token: &str, ops: Vec<Value>) -> StatusCode {
    let (status, _) = http(
        router,
        "POST",
        "/sync/push",
        Some(token),
        json!({ "operations": ops }),
    )
    .await;
    status
}

async fn invite_and_accept(router: &Router, owner: &User, invitee: &User, pid: &str, role: &str) {
    let (status, _) = http(
        router,
        "POST",
        &format!("/projects/{pid}/members"),
        Some(&owner.token),
        json!({ "email": invitee.email, "role": role }),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED, "invite");
    let (status, _) = http(
        router,
        "POST",
        &format!("/projects/{pid}/accept"),
        Some(&invitee.token),
        json!({}),
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT, "accept");
}

/// Read WS messages until one sets `field` to `value`, or time out.
async fn wait_for_field(
    ws: &mut (impl StreamExt<Item = Result<WsMessage, tokio_tungstenite::tungstenite::Error>> + Unpin),
    field: &str,
    value: &str,
    secs: u64,
) -> bool {
    tokio::time::timeout(Duration::from_secs(secs), async {
        while let Some(Ok(msg)) = ws.next().await {
            if let WsMessage::Text(text) = msg {
                let payload: Value = serde_json::from_str(&text).unwrap();
                for op in payload["operations"].as_array().unwrap_or(&vec![]) {
                    if op["field"] == tag(field) && value_of(op) == value {
                        return true;
                    }
                }
            }
        }
        false
    })
    .await
    .unwrap_or(false)
}

async fn spawn_server(state: &AppState) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = app(state.clone());
    tokio::spawn(async move {
        axum::serve(listener, server).await.unwrap();
    });
    addr.to_string()
}

/// Whether `ops` carry a set whose real value is `value`.
fn has_value(ops: &[Value], value: &str) -> bool {
    ops.iter().any(|o| o["op"] == "set" && value_of(o) == value)
}

#[tokio::test]
async fn accept_backfills_and_edits_fan_out_to_member() {
    let state = make_state().await;
    let addr = spawn_server(&state).await;
    let control = app(state.clone());

    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();

    // Alice creates a project and a task inside it.
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![project_op(&pid, "name", json!("Team"), 100)]
        )
        .await,
        StatusCode::OK
    );
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![
                item(&tid, &pid, "project_id", json!(pid), 200),
                item(&tid, &pid, "title", json!("orig"), 200),
            ],
        )
        .await,
        StatusCode::OK
    );

    // Share with Bob (editor) and accept.
    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;

    // Bob connects: the accept backfill should have delivered the task into his partition.
    let (status, ticket) = http(
        &control,
        "POST",
        "/sync/ws-ticket",
        Some(&bob.token),
        Value::Null,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{ticket:?}");
    let url = format!(
        "ws://{addr}/sync/ws?ticket={}&since=0&protocol=7",
        ticket["ticket"].as_str().unwrap()
    );
    let (mut ws, _) = tokio_tungstenite::connect_async(url).await.expect("ws");
    assert!(
        wait_for_field(&mut ws, "title", "orig", 5).await,
        "accept should backfill the existing task to the new member"
    );

    // A live edit by Alice fans out to Bob.
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![item(&tid, &pid, "title", json!("updated"), 300)]
        )
        .await,
        StatusCode::OK
    );
    assert!(
        wait_for_field(&mut ws, "title", "updated", 5).await,
        "a shared-project edit should reach the co-member live"
    );
}

#[tokio::test]
async fn a_new_item_fans_out_by_its_scope() {
    // The server learns an entity's project from the scope its ops carry, never from a field.
    let state = make_state().await;
    let control = app(state.clone());

    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();
    let mine = Uuid::now_v7().to_string();

    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("Team"), 100)],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;

    // A task Alice adds to the shared project after sharing, and one of her own.
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![
                item(&tid, &pid, "title", json!("Buy milk"), 500),
                item(&tid, &pid, "priority", json!(4), 500),
                personal(&mine, "title", json!("private"), 500),
            ],
        )
        .await,
        StatusCode::OK
    );

    let bob_ops = partition_ops(&control, &bob).await;
    let title = bob_ops
        .iter()
        .find(|o| sets(o, &tid, "title"))
        .expect("the title fans out");
    assert_eq!(value_of(title), "Buy milk");
    assert_eq!(title["entity"], SEALED);
    assert_eq!(title["scope"], pid.as_str());
    assert!(
        !bob_ops.iter().any(|o| o["entity_id"] == mine.as_str()),
        "an entity under the account's own key stays in its partition"
    );
}

/// An op of sealed entity `eid` under project `pid`'s key, of the `contribute` access class.
fn contribution(eid: &str, pid: &str, field: &str, value: Value, wall: u64) -> Value {
    let mut op = item(eid, pid, field, value, wall);
    op["access"] = json!("contribute");
    op
}

/// Decision 0008: in a shared project an `edit` op takes an editor, a `contribute` op any member,
/// and a commenter writes only the contributions they first pushed. Every served op of a
/// contribution says so, whoever pushed it and however.
#[tokio::test]
async fn commenters_add_only_their_own_contributions() {
    let state = make_state().await;
    let control = app(state.clone());

    let alice = new_user(&control).await;
    let carol = new_user(&control).await;
    let dave = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();

    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("P"), 100)],
    )
    .await;
    push(
        &control,
        &alice.token,
        vec![
            item(&tid, &pid, "project_id", json!(pid), 200),
            item(&tid, &pid, "title", json!("orig"), 200),
        ],
    )
    .await;
    invite_and_accept(&control, &alice, &carol, &pid, "commenter").await;
    invite_and_accept(&control, &alice, &dave, &pid, "editor").await;

    // A commenter edits nothing: not a task, not a new section, not the project.
    let sid = Uuid::now_v7().to_string();
    for op in [
        item(&tid, &pid, "title", json!("edited"), 400),
        item(&sid, &pid, "project_id", json!(pid), 450),
        project_op(&pid, "name", json!("renamed"), 460),
    ] {
        assert_eq!(
            push(&control, &carol.token, vec![op.clone()]).await,
            StatusCode::FORBIDDEN,
            "{op}"
        );
    }
    // Nor passes off an existing entity as a contribution.
    assert_eq!(
        push(
            &control,
            &carol.token,
            vec![contribution(&tid, &pid, "title", json!("mine"), 470)]
        )
        .await,
        StatusCode::FORBIDDEN
    );

    // A comment is a contribution: hers, fanned out, and served as one.
    let cid = Uuid::now_v7().to_string();
    assert_eq!(
        push(
            &control,
            &carol.token,
            vec![
                contribution(&cid, &pid, "task_id", json!(tid), 500),
                contribution(&cid, &pid, "body", json!("looks good"), 500),
            ],
        )
        .await,
        StatusCode::OK
    );
    let body = |ops: &[Value], cid: &str| {
        ops.iter()
            .filter(|o| sets(o, cid, "body"))
            .map(|o| (value_of(o), o["access"].clone()))
            .collect::<Vec<_>>()
    };
    assert_eq!(
        body(&partition_ops(&control, &alice).await, &cid),
        [(json!("looks good"), json!("contribute"))]
    );
    // She re-writes her own.
    assert_eq!(
        push(
            &control,
            &carol.token,
            vec![contribution(&cid, &pid, "body", json!("looks great"), 510)]
        )
        .await,
        StatusCode::OK
    );

    // Someone else's comment is not hers to touch; an editor's it is.
    let other = Uuid::now_v7().to_string();
    push(
        &control,
        &alice.token,
        vec![
            contribution(&other, &pid, "task_id", json!(tid), 600),
            contribution(&other, &pid, "body", json!("ship it"), 600),
        ],
    )
    .await;
    assert_eq!(
        push(
            &control,
            &carol.token,
            vec![contribution(&other, &pid, "body", json!("no"), 610)]
        )
        .await,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        push(
            &control,
            &dave.token,
            vec![contribution(
                &other,
                &pid,
                "body",
                json!("edited by dave"),
                620
            )]
        )
        .await,
        StatusCode::OK
    );

    // An editor's op of a contribution that claims the edit class is still served as one.
    assert_eq!(
        push(
            &control,
            &dave.token,
            vec![item(&cid, &pid, "body", json!("moderated"), 700)]
        )
        .await,
        StatusCode::OK
    );
    assert!(body(&partition_ops(&control, &alice).await, &cid)
        .contains(&(json!("moderated"), json!("contribute"))));
    // And a task op is served as the edit class (no `access`).
    assert!(partition_ops(&control, &alice)
        .await
        .iter()
        .filter(|o| o["entity_id"] == tid.as_str())
        .all(|o| o.get("access").is_none()));
}

/// Only an entity members share by project can be a contribution (decision 0008).
#[tokio::test]
async fn only_shared_kinds_are_contributions() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let mut op = project_op(&pid, "name", json!("P"), 100);
    op["access"] = json!("contribute");
    assert_eq!(
        push(&control, &alice.token, vec![op]).await,
        StatusCode::BAD_REQUEST
    );
}

#[tokio::test]
async fn only_owner_can_delete_or_archive_a_shared_project() {
    // Deleting/archiving the project entity itself is owner-only, so an editor can't remove a shared
    // project out from under its owner (they leave instead). Editors keep rename/restyle. The two
    // fields keep their names on the wire for this; their values stay encrypted.
    let state = make_state().await;
    let control = app(state.clone());

    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();

    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("P"), 100)],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;

    // An editor may rename/restyle the project entity...
    assert_eq!(
        push(
            &control,
            &bob.token,
            vec![project_op(&pid, "name", json!("renamed by editor"), 300)]
        )
        .await,
        StatusCode::OK,
        "editor may rename a shared project"
    );

    // ...but may NOT soft-delete it...
    assert_eq!(
        push(
            &control,
            &bob.token,
            vec![project_op(&pid, "deleted_at", json!(400), 400)]
        )
        .await,
        StatusCode::FORBIDDEN,
        "editor must not soft-delete a shared project"
    );

    // ...nor archive it.
    assert_eq!(
        push(
            &control,
            &bob.token,
            vec![project_op(&pid, "archived_at", json!(500), 500)]
        )
        .await,
        StatusCode::FORBIDDEN,
        "editor must not archive a shared project"
    );

    // The owner may soft-delete it, and it fans out to the editor's partition.
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![project_op(&pid, "deleted_at", json!(600), 600)]
        )
        .await,
        StatusCode::OK,
        "owner may soft-delete a shared project"
    );
    let deleted_fanned_out = partition_ops(&control, &bob).await.iter().any(|o| {
        o["entity"] == PROJECT && o["field"] == "deleted_at" && opened(&o["value"]) == 600
    });
    assert!(
        deleted_fanned_out,
        "the owner's delete should reach every member"
    );
}

#[tokio::test]
async fn owner_can_delete_a_private_project() {
    // A project with no members is private to its creator: no membership gate applies, so the owner
    // can soft-delete it freely.
    let state = make_state().await;
    let control = app(state.clone());

    let alice = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();

    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("private"), 100)],
    )
    .await;
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![project_op(&pid, "deleted_at", json!(200), 200)]
        )
        .await,
        StatusCode::OK,
        "an unshared project's owner may delete it"
    );
}

#[tokio::test]
async fn removed_member_stops_receiving_ops() {
    let state = make_state().await;
    let control = app(state.clone());

    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();

    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("P"), 100)],
    )
    .await;
    push(
        &control,
        &alice.token,
        vec![item(&tid, &pid, "project_id", json!(pid), 200)],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;

    // Remove Bob.
    let (status, _) = http(
        &control,
        "DELETE",
        &format!("/projects/{pid}/members/{}", bob.id),
        Some(&alice.token),
        json!({}),
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT);

    // Alice edits after the removal.
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![item(&tid, &pid, "title", json!("after-removal"), 900)]
        )
        .await,
        StatusCode::OK
    );

    // Bob's partition never receives the post-removal edit.
    assert!(
        !has_value(&partition_ops(&control, &bob).await, "after-removal"),
        "a removed member must not receive further ops"
    );
}

/// A project with a section, a task and a comment on it, shared by Alice with Bob. Returns the
/// project id and the ids of its items.
async fn shared_project_with_items(
    control: &Router,
    alice: &User,
    bob: &User,
) -> (String, Vec<String>) {
    let pid = Uuid::now_v7().to_string();
    let sid = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();
    let cid = Uuid::now_v7().to_string();
    let ops = vec![
        project_op(&pid, "name", json!("P"), 100),
        item(&sid, &pid, "project_id", json!(pid), 110),
        item(&tid, &pid, "project_id", json!(pid), 120),
        item(&cid, &pid, "task_id", json!(tid), 130),
    ];
    assert_eq!(push(control, &alice.token, ops).await, StatusCode::OK);
    invite_and_accept(control, alice, bob, &pid, "editor").await;
    (pid.clone(), vec![pid, sid, tid, cid])
}

/// Every item of the project and every membership row is hidden in `ops`.
fn project_revoked(ops: &[Value], items: &[String]) {
    for id in items {
        assert!(task_hidden(ops, id), "item {id} still shows");
    }
    let members: HashSet<&str> = ops
        .iter()
        .filter(|o| o["entity"] == "project_member")
        .map(|o| o["entity_id"].as_str().unwrap())
        .collect();
    assert!(members.len() >= 2, "the leaver held both memberships");
    for id in members {
        assert!(task_hidden(ops, id), "membership {id} still shows");
    }
}

#[tokio::test]
async fn leaving_a_project_revokes_all_of_it_from_the_leaver() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let (pid, items) = shared_project_with_items(&control, &alice, &bob).await;

    let (status, _) = http(
        &control,
        "DELETE",
        &format!("/projects/{pid}/members/{}", bob.id),
        Some(&bob.token),
        json!({}),
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT);

    project_revoked(&partition_ops(&control, &bob).await, &items);
    // Alice keeps her copy.
    let alice_ops = partition_ops(&control, &alice).await;
    assert!(items.iter().all(|id| !task_hidden(&alice_ops, id)));
}

/// Members who left before leaving revoked everything kept the project's items and the other
/// memberships; the startup sweep revokes them.
#[tokio::test]
async fn the_sweep_revokes_what_earlier_leavers_kept() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let (pid, items) = shared_project_with_items(&control, &alice, &bob).await;

    // The old leave: Bob's membership goes, his partition gets only a project tombstone.
    let (project_id, bob_id) = (
        Uuid::parse_str(&pid).unwrap(),
        Uuid::parse_str(&bob.id).unwrap(),
    );
    sqlx::query("DELETE FROM project_members WHERE project_id = $1 AND user_id = $2")
        .bind(project_id)
        .bind(bob_id)
        .execute(&state.pool)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO entity_tombstones (user_id, entity, entity_id, hlc_wall_ms, hlc_counter, hlc_node)
         VALUES ($1, 'todo.project', $2, 1, 0, $3)",
    )
    .bind(bob_id)
    .bind(project_id)
    .bind(Uuid::nil())
    .execute(&state.pool)
    .await
    .unwrap();
    assert!(!task_hidden(
        &partition_ops(&control, &bob).await,
        &items[2]
    ));

    // At least this one: other tests share the database.
    assert!(
        atlas_server::sync::revoke_left_projects(&state)
            .await
            .unwrap()
            >= 1
    );
    project_revoked(&partition_ops(&control, &bob).await, &items);

    // A second run finds nothing left to revoke, and says so.
    let before = partition_ops(&control, &bob).await.len();
    assert_eq!(
        atlas_server::sync::revoke_left_projects(&state)
            .await
            .unwrap(),
        0
    );
    assert_eq!(partition_ops(&control, &bob).await.len(), before);
}

#[tokio::test]
async fn every_delivered_op_names_its_pusher() {
    // Clients check an activity's actor against `pushed_by`, so only the server may say who pushed:
    // a member cannot forge activity-feed history attributed to another member.
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let carol = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();

    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("P"), 100)],
    )
    .await;
    push(
        &control,
        &alice.token,
        vec![item(&tid, &pid, "title", json!("t"), 200)],
    )
    .await;
    invite_and_accept(&control, &alice, &carol, &pid, "editor").await;

    // Carol pushes an activity claiming to come from Alice, in the op and in its value.
    let aid = Uuid::now_v7().to_string();
    let mut forged = item(&aid, &pid, "actor_id", json!(alice.id), 500);
    forged["pushed_by"] = json!(alice.id);
    assert_eq!(
        push(
            &control,
            &carol.token,
            vec![item(&aid, &pid, "task_id", json!(tid), 500), forged],
        )
        .await,
        StatusCode::OK
    );

    // Alice receives it as pushed by Carol; the server leaves the encrypted value alone.
    let alice_ops = partition_ops(&control, &alice).await;
    let actor = alice_ops
        .iter()
        .find(|o| sets(o, &aid, "actor_id"))
        .expect("the activity fans out");
    assert_eq!(actor["pushed_by"], carol.id.as_str());
    assert_eq!(value_of(actor), alice.id.as_str());
    // Alice's own ops name her, the server's own name nobody.
    let own = alice_ops.iter().find(|o| sets(o, &tid, "title")).unwrap();
    assert_eq!(own["pushed_by"], alice.id.as_str());
    let member = alice_ops
        .iter()
        .find(|o| o["entity"] == "project_member")
        .unwrap();
    assert!(member["pushed_by"].is_null(), "{member:?}");
}

#[tokio::test]
async fn rejects_implausibly_future_hlc_wall_clock() {
    // An op timestamped far in the future would win field-level LWW forever. On a shared
    // project that lets any member pin a field's value against every co-member permanently, so the
    // push path rejects a wall clock beyond a small future skew. Past timestamps stay fine.
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let tid = Uuid::now_v7().to_string();

    // wall_ms in the year ~2255 — a valid i64, but far past any plausible clock skew.
    let far_future: u64 = 9_000_000_000_000;
    let (status, body) = http(
        &control,
        "POST",
        "/sync/push",
        Some(&alice.token),
        json!({ "operations": [personal(&tid, "title", json!("pinned"), far_future)] }),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::BAD_REQUEST,
        "a far-future HLC wall clock must be rejected"
    );
    // Coded, with the server's clock, so a client can tell a skewed clock (transient: fix the
    // clock and retry) from a permanently bad batch.
    assert_eq!(body["code"], "clock_skew", "{body:?}");
    let server_time = body["server_time"].as_i64().expect("server_time");
    let local = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;
    assert!(
        (server_time - local).abs() < 60_000,
        "{server_time} vs {local}"
    );

    // A current-time timestamp is accepted.
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![personal(&tid, "title", json!("ok"), now_ms)]
        )
        .await,
        StatusCode::OK,
        "a current-time HLC wall clock is fine"
    );
}

#[tokio::test]
async fn cannot_hijack_ownership_of_another_users_private_project() {
    // A client may push a project Set op with ANY entity_id into its own partition. Ownership of a
    // not-yet-shared project must NOT be inferred from that caller-writable partition, or an
    // attacker who learns a victim's project UUID could plant a matching op and then bootstrap
    // themselves as owner via the invite endpoint — locking the real owner out of their own project.
    let state = make_state().await;
    let control = app(state.clone());

    let alice = new_user(&control).await; // genuine creator
    let mallory = new_user(&control).await; // attacker
    let carol = new_user(&control).await; // invite target
    let pid = Uuid::now_v7().to_string();

    // Alice creates a private project (committed first: the recorded creator).
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![project_op(&pid, "name", json!("Secret"), 100)]
        )
        .await,
        StatusCode::OK
    );

    // Mallory plants a project op with Alice's project UUID in her own partition.
    assert_eq!(
        push(
            &control,
            &mallory.token,
            vec![project_op(&pid, "name", json!("Pwned"), 200)]
        )
        .await,
        StatusCode::OK
    );

    // Mallory tries to bootstrap herself as owner by inviting someone → must be rejected (404):
    // she did not create this project, so she can't manage it.
    let (status, _) = http(
        &control,
        "POST",
        &format!("/projects/{pid}/members"),
        Some(&mallory.token),
        json!({ "email": carol.email, "role": "editor" }),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::NOT_FOUND,
        "an attacker must not manage a project they didn't create"
    );

    // Alice's own ops of the project no longer in the log (say retention, or her client dropping
    // the legacy ones) leave the creator as recorded.
    sqlx::query("DELETE FROM operations WHERE user_id = $1 AND entity_id = $2")
        .bind(Uuid::parse_str(&alice.id).unwrap())
        .bind(Uuid::parse_str(&pid).unwrap())
        .execute(&state.pool)
        .await
        .unwrap();
    let (status, _) = http(
        &control,
        "POST",
        &format!("/projects/{pid}/members"),
        Some(&mallory.token),
        json!({ "email": carol.email, "role": "editor" }),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    // And Alice retains sync access to her own project (project is not silently marked shared).
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![item(
                &Uuid::now_v7().to_string(),
                &pid,
                "project_id",
                json!(pid),
                300
            )]
        )
        .await,
        StatusCode::OK
    );

    // The genuine creator can still share it.
    let (status, _) = http(
        &control,
        "POST",
        &format!("/projects/{pid}/members"),
        Some(&alice.token),
        json!({ "email": carol.email, "role": "editor" }),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::CREATED,
        "the real creator can still share the project"
    );
}

#[tokio::test]
async fn pushes_of_names_or_plaintext_are_rejected_whole() {
    // The server sees wire kinds, tags and envelopes only: a field name it does not act on, a
    // plaintext value or an older envelope means a client would leak what protocol 7 hides, so the
    // push is refused outright, and nothing of the batch is applied.
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();
    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("P"), 100)],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;

    let sha = "ab".repeat(32);
    let ts = json!({ "wall_ms": 300, "counter": 0, "node": Uuid::now_v7() });
    let raw = |entity: &str, scope: Option<&str>, field: &str, value: Value| {
        json!({
            "id": Uuid::now_v7(), "entity": entity, "entity_id": tid, "scope": scope,
            "op": "set", "field": field, "value": value, "ts": ts,
        })
    };
    let cases = [
        raw(SEALED, Some(&pid), "title", sealed(json!("x"))),
        raw(SEALED, Some(&pid), "project_id", json!(pid)),
        raw(SEALED, Some(&pid), &tag("title"), json!("Buy milk")),
        raw(SEALED, Some(&pid), &tag("title"), Value::Null),
        raw(
            SEALED,
            Some(&pid),
            &tag("title"),
            json!({ "__enc": 2, "kid": "k", "iv": "i", "ct": "c" }),
        ),
        raw(SEALED, Some(&pid), "blob_sha", sealed(json!(sha))),
        raw(SEALED, Some(&pid), "thumb_sha", json!(pid)),
        raw(SEALED, Some(&pid), "blob_sha", json!(format!("{sha}0"))),
        raw(PROJECT, Some(&pid), "archived_at", json!(1)),
        raw("task", None, "title", json!("legacy")),
        raw("project_member", None, "role", json!("owner")),
    ];
    for case in cases {
        let (status, body) = http(
            &control,
            "POST",
            "/sync/push",
            Some(&alice.token),
            json!({ "operations": [item(&tid, &pid, "notes", json!("fine"), 300), case.clone()] }),
        )
        .await;
        assert!(
            status == StatusCode::BAD_REQUEST || status == StatusCode::FORBIDDEN,
            "{case}: {status} {body}"
        );
    }
    assert!(
        !has_value(&partition_ops(&control, &alice).await, "fine"),
        "a rejected batch must not be partially applied"
    );

    // Tags with envelopes, a lowercase sha and null pass.
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![
                item(&tid, &pid, "title", json!("fine"), 400),
                item(&tid, &pid, "assignee_id", Value::Null, 401),
                item(&tid, &pid, "blob_sha", json!(sha), 402),
                item(&tid, &pid, "thumb_sha", Value::Null, 402),
            ],
        )
        .await,
        StatusCode::OK
    );
}

#[tokio::test]
async fn a_sealed_value_reaches_the_member_unchanged_with_its_scope() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();
    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("P"), 100)],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;

    let title = item(&tid, &pid, "title", json!("secret"), 500);
    assert_eq!(
        push(&control, &alice.token, vec![title.clone()]).await,
        StatusCode::OK
    );

    let got = partition_ops(&control, &bob)
        .await
        .into_iter()
        .find(|o| o["entity_id"] == tid.as_str())
        .expect("the title fans out");
    for key in ["entity", "entity_id", "scope", "field", "value", "ts"] {
        assert_eq!(got[key], title[key], "{key}");
    }
}

/// Server-authored ops (membership rows, revocation tombstones) must order after the client writes
/// they follow, even when the writer's clock runs a little ahead of the server's.
#[tokio::test]
async fn server_authored_ops_order_after_accepted_client_writes() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();

    // Alice's clock runs four minutes fast: inside the tolerated skew, so the write is accepted.
    let ahead = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64
        + 4 * 60 * 1000;
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![project_op(&pid, "name", json!("P"), ahead)]
        )
        .await,
        StatusCode::OK
    );
    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;

    let member_walls: Vec<u64> = partition_ops(&control, &alice)
        .await
        .iter()
        .filter(|op| op["entity"] == "project_member")
        .map(|op| op["ts"]["wall_ms"].as_u64().unwrap())
        .collect();
    assert!(!member_walls.is_empty());
    assert!(
        member_walls.iter().all(|w| *w >= ahead),
        "membership ops {member_walls:?} must not order before the accepted write at {ahead}"
    );
}

/// Every op in `user`'s partition (one pull page is enough for these fixtures).
async fn partition_ops(control: &Router, user: &User) -> Vec<Value> {
    let (status, page) = http(
        control,
        "GET",
        "/sync/pull?since=0&limit=1000",
        Some(&user.token),
        Value::Null,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{page:?}");
    page["operations"].as_array().unwrap().clone()
}

fn hlc_of(op: &Value) -> (u64, u64, String) {
    (
        op["ts"]["wall_ms"].as_u64().unwrap(),
        op["ts"]["counter"].as_u64().unwrap(),
        op["ts"]["node"].as_str().unwrap().to_string(),
    )
}

/// Whether `ops` leave entity `id` hidden: a Delete newer than every Set of it.
fn task_hidden(ops: &[Value], id: &str) -> bool {
    let of_entity = || ops.iter().filter(move |o| o["entity_id"] == id);
    let Some(delete) = of_entity()
        .filter(|o| o["op"] == "delete")
        .map(hlc_of)
        .max()
    else {
        return false;
    };
    of_entity()
        .filter(|o| o["op"] == "set")
        .all(|o| hlc_of(o) < delete)
}

/// Moving a task between projects re-scopes it: members of the project it left who cannot see its
/// new project get the move and a tombstone, while members of the new project get the task.
#[tokio::test]
async fn moving_a_task_out_of_a_shared_project_revokes_it_for_members_left_behind() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await; // project A only
    let carol = new_user(&control).await; // project B only
    let dave = new_user(&control).await; // both
    let (a, b) = (Uuid::now_v7().to_string(), Uuid::now_v7().to_string());
    let tid = Uuid::now_v7().to_string();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;

    push(
        &control,
        &alice.token,
        vec![
            project_op(&a, "name", json!("A"), now),
            project_op(&b, "name", json!("B"), now),
        ],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &a, "editor").await;
    invite_and_accept(&control, &alice, &dave, &a, "editor").await;
    invite_and_accept(&control, &alice, &carol, &b, "editor").await;
    invite_and_accept(&control, &alice, &dave, &b, "editor").await;
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![
                item(&tid, &a, "project_id", json!(a), now + 1),
                item(&tid, &a, "title", json!("in A"), now + 1),
            ],
        )
        .await,
        StatusCode::OK
    );
    assert!(!task_hidden(&partition_ops(&control, &bob).await, &tid));

    // Alice moves the task to B, re-writing its fields under the new scope.
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![
                item(&tid, &b, "title", json!("in B"), now + 2),
                item(&tid, &b, "project_id", json!(b), now + 2),
            ],
        )
        .await,
        StatusCode::OK
    );

    let bob_ops = partition_ops(&control, &bob).await;
    assert!(
        bob_ops
            .iter()
            .any(|o| o["entity_id"] == tid.as_str() && o["scope"] == b.as_str()),
        "a member of the old project learns of the move"
    );
    assert!(
        task_hidden(&bob_ops, &tid),
        "a member who cannot see the new project loses the task"
    );
    assert!(
        !has_value(&bob_ops, "in B"),
        "the re-scoped fields stay with the new project's members"
    );

    let dave_ops = partition_ops(&control, &dave).await;
    assert!(
        !task_hidden(&dave_ops, &tid),
        "a member of both keeps the task"
    );
    let carol_ops = partition_ops(&control, &carol).await;
    assert!(!task_hidden(&carol_ops, &tid));
    assert!(has_value(&carol_ops, "in B"));
}

/// A revocation tombstone must beat whatever a member holds, but a far-future stamp stored in a
/// partition (one written before pushes were bounded) must not carry the server clock with it:
/// every later server-authored op would inherit it.
#[tokio::test]
async fn a_far_future_stored_stamp_does_not_advance_the_server_clock() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let (a, b) = (Uuid::now_v7().to_string(), Uuid::now_v7().to_string());
    let tid = Uuid::now_v7().to_string();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    push(
        &control,
        &alice.token,
        vec![
            project_op(&a, "name", json!("A"), now),
            project_op(&b, "name", json!("B"), now),
        ],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &a, "editor").await;
    push(
        &control,
        &alice.token,
        vec![
            item(&tid, &a, "project_id", json!(a), now + 1),
            item(&tid, &a, "title", json!("in A"), now + 1),
        ],
    )
    .await;

    // A year ahead, planted straight into Bob's materialized state.
    let far = now + 365 * 24 * 60 * 60 * 1000;
    let planted_node = Uuid::now_v7();
    sqlx::query(
        "INSERT INTO entity_fields
             (user_id, entity, entity_id, field, value, hlc_wall_ms, hlc_counter, hlc_node, scope)
         VALUES ($1, 'todo.sealed', $2, $5, '\"late\"', $3, 0, $4, $6)",
    )
    .bind(Uuid::parse_str(&bob.id).unwrap())
    .bind(Uuid::parse_str(&tid).unwrap())
    .bind(far as i64)
    .bind(planted_node)
    .bind(tag("notes"))
    .bind(Uuid::parse_str(&a).unwrap())
    .execute(&state.pool)
    .await
    .unwrap();

    // Moving the task to B, which Bob cannot see, revokes it for him.
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![item(&tid, &b, "project_id", json!(b), now + 2)],
        )
        .await,
        StatusCode::OK
    );

    let (wall, counter, node): (i64, i32, Uuid) = sqlx::query_as(
        "SELECT hlc_wall_ms, hlc_counter, hlc_node FROM entity_tombstones
          WHERE user_id = $1 AND entity = 'todo.sealed' AND entity_id = $2",
    )
    .bind(Uuid::parse_str(&bob.id).unwrap())
    .bind(Uuid::parse_str(&tid).unwrap())
    .fetch_one(&state.pool)
    .await
    .unwrap();
    assert!(
        (wall as u64, counter, node) > (far, 0, planted_node),
        "the tombstone beats the far-future field"
    );

    let next = state.clock.lock().unwrap().now(now);
    assert!(
        next.wall_ms < far,
        "the server clock stayed near real time, not at {far}: {next:?}"
    );
}

/// Taking a task out of a shared project removes it for the members left behind, so it takes an
/// editor, as editing it in place does (decision 0008).
#[tokio::test]
async fn only_an_editor_may_move_a_task_out_of_a_shared_project() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let (a, private) = (Uuid::now_v7().to_string(), Uuid::now_v7().to_string());
    let tid = Uuid::now_v7().to_string();

    push(
        &control,
        &alice.token,
        vec![project_op(&a, "name", json!("A"), 100)],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &a, "commenter").await;
    push(
        &control,
        &alice.token,
        vec![item(&tid, &a, "project_id", json!(a), 200)],
    )
    .await;
    push(
        &control,
        &bob.token,
        vec![project_op(&private, "name", json!("mine"), 300)],
    )
    .await;

    assert_eq!(
        push(
            &control,
            &bob.token,
            vec![item(&tid, &a, "title", json!("still commenting"), 400)],
        )
        .await,
        StatusCode::FORBIDDEN,
        "a commenter does not edit the task in place"
    );
    assert_eq!(
        push(
            &control,
            &bob.token,
            vec![personal(&tid, "project_id", json!(private), 500)],
        )
        .await,
        StatusCode::FORBIDDEN,
        "a commenter may not move the task out"
    );
    assert!(
        !task_hidden(&partition_ops(&control, &alice).await, &tid),
        "the refused move revoked nothing"
    );
}

/// The value a device folding `ops` shows for `id`'s `field`: its newest Set, unless a newer
/// Delete of `id` hides it.
fn visible_value(ops: &[Value], id: &str, field: &str) -> Option<Value> {
    let delete = ops
        .iter()
        .filter(|o| o["entity_id"] == id && o["op"] == "delete")
        .map(hlc_of)
        .max();
    let set = ops
        .iter()
        .filter(|o| {
            if o["entity"] == "project_member" {
                o["entity_id"] == id && o["op"] == "set" && o["field"] == field
            } else {
                sets(o, id, field)
            }
        })
        .max_by_key(|o| hlc_of(o))?;
    match delete {
        Some(d) if hlc_of(set) <= d => None,
        _ => Some(value_of(set)),
    }
}

/// The entity id of `user_id`'s `project_member` row for `pid` in `ops`.
fn member_row(ops: &[Value], pid: &str, user_id: &str) -> Option<String> {
    let ids = |field: &str, value: &str| -> Vec<String> {
        ops.iter()
            .filter(|o| {
                o["entity"] == "project_member" && o["field"] == field && o["value"] == value
            })
            .map(|o| o["entity_id"].as_str().unwrap().to_string())
            .collect()
    };
    let for_project = ids("project_id", pid);
    ids("user_id", user_id)
        .into_iter()
        .find(|id| for_project.contains(id))
}

async fn remove_member(control: &Router, owner: &User, pid: &str, member: &User) {
    let (status, _) = http(
        control,
        "DELETE",
        &format!("/projects/{pid}/members/{}", member.id),
        Some(&owner.token),
        json!({}),
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT, "remove");
}

/// A member who was removed and accepts a new invite sees the project again: the removal left a
/// project tombstone newer than every field the owner holds, which the backfill must outrank.
#[tokio::test]
async fn a_removed_member_who_accepts_again_sees_the_project() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let carol = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();

    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("P"), 100)],
    )
    .await;
    push(
        &control,
        &alice.token,
        vec![
            item(&tid, &pid, "project_id", json!(pid), 200),
            item(&tid, &pid, "title", json!("before"), 200),
        ],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;
    invite_and_accept(&control, &alice, &carol, &pid, "editor").await;

    remove_member(&control, &alice, &pid, &bob).await;
    assert_eq!(
        visible_value(&partition_ops(&control, &bob).await, &pid, "name"),
        None,
        "the removal hides the project"
    );

    // While Bob is away, the task changes and Carol leaves.
    push(
        &control,
        &alice.token,
        vec![item(&tid, &pid, "title", json!("while away"), 300)],
    )
    .await;
    remove_member(&control, &alice, &pid, &carol).await;

    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;
    let ops = partition_ops(&control, &bob).await;
    assert_eq!(visible_value(&ops, &pid, "name"), Some(json!("P")));
    assert_eq!(
        visible_value(&ops, &tid, "title"),
        Some(json!("while away"))
    );
    assert_eq!(visible_value(&ops, &tid, "project_id"), Some(json!(pid)));
    let carol_row = member_row(&ops, &pid, &carol.id).expect("carol's old row");
    assert_eq!(
        visible_value(&ops, &carol_row, "state"),
        None,
        "a collaborator who left meanwhile is gone"
    );

    // The rewrite outranks the tombstone and nothing later: an edit after the accept still wins.
    let rewrite = ops
        .iter()
        .filter(|o| sets(o, &pid, "name"))
        .map(hlc_of)
        .max()
        .unwrap();
    let removal = ops
        .iter()
        .filter(|o| o["entity_id"] == pid.as_str() && o["op"] == "delete")
        .map(hlc_of)
        .max()
        .unwrap();
    assert_eq!(
        (rewrite.0, rewrite.1),
        (removal.0, removal.1),
        "the rewrite lands just above the removal's tombstone"
    );
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("renamed"), now)],
    )
    .await;
    assert_eq!(
        visible_value(&partition_ops(&control, &bob).await, &pid, "name"),
        Some(json!("renamed"))
    );
}

/// Retention can purge the removal's tombstone row while a device still holds the tombstone; the
/// project's Delete op stays in the log, and the backfill outranks it all the same.
#[tokio::test]
async fn a_returning_member_sees_the_project_after_its_tombstone_row_was_purged() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();

    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("P"), 100)],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;
    remove_member(&control, &alice, &pid, &bob).await;

    // What retention leaves of the removal: the fields it hid and its row are gone.
    let (bob_id, project) = (
        bob.id.parse::<Uuid>().unwrap(),
        pid.parse::<Uuid>().unwrap(),
    );
    for table in ["entity_fields", "entity_tombstones"] {
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "DELETE FROM {table} WHERE user_id = $1 AND entity = 'todo.project' AND entity_id = $2"
        )))
        .bind(bob_id)
        .bind(project)
        .execute(&state.pool)
        .await
        .unwrap();
    }

    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;
    assert_eq!(
        visible_value(&partition_ops(&control, &bob).await, &pid, "name"),
        Some(json!("P")),
        "a device replaying the removal's Delete still sees the project"
    );
}

/// Alice's shared project `pid` with Bob as editor, a task `tid` in it that Bob's device holds
/// (`held`), and `private`, a project of Alice's that Bob is not in.
struct AwayWorld {
    state: AppState,
    control: Router,
    alice: User,
    bob: User,
    pid: String,
    private: String,
    tid: String,
    held: Vec<Value>,
    now: u64,
}

async fn away_world() -> AwayWorld {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let (pid, private) = (Uuid::now_v7().to_string(), Uuid::now_v7().to_string());
    let tid = Uuid::now_v7().to_string();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    push(
        &control,
        &alice.token,
        vec![
            project_op(&pid, "name", json!("P"), 100),
            project_op(&private, "name", json!("mine"), 100),
        ],
    )
    .await;
    push(
        &control,
        &alice.token,
        vec![
            item(&tid, &pid, "project_id", json!(pid), 200),
            item(&tid, &pid, "title", json!("t"), 200),
        ],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;
    let held = partition_ops(&control, &bob).await;
    AwayWorld {
        state,
        control,
        alice,
        bob,
        pid,
        private,
        tid,
        held,
        now,
    }
}

/// Alice moves the task to `target` (`None`: her Inbox, under her own key) as her client writes it:
/// the move at `wall`, and the task's fields rewritten under the new scope just above their old
/// stamps.
async fn alice_moves(w: &AwayWorld, target: Option<&str>, wall: u64) {
    assert_eq!(
        push(
            &w.control,
            &w.alice.token,
            vec![
                op(SEALED, &w.tid, target, "project_id", json!(target), wall),
                op(SEALED, &w.tid, target, "title", json!("rescoped"), 201),
            ],
        )
        .await,
        StatusCode::OK
    );
}

/// A member whose device was offline while a task moved out of the project gets the move and the
/// revocation when it syncs again. An edit it made to the task meanwhile, newer than the
/// revocation, must not bring the task back, in its partition or on its device: the server refuses
/// it, like an edit of a task that moved to a shared project the member is not in. What the member
/// added to the task, such as a comment, is still taken.
#[tokio::test]
async fn an_edit_made_while_away_does_not_bring_back_a_task_moved_out() {
    for to_inbox in [false, true] {
        let w = away_world().await;
        let target = if to_inbox {
            None
        } else {
            Some(w.private.as_str())
        };
        let (_, head) = http(
            &w.control,
            "GET",
            "/sync/pull?since=0",
            Some(&w.bob.token),
            Value::Null,
        )
        .await;
        let cursor = head["cursor"].as_i64().unwrap();
        alice_moves(&w, target, w.now).await;

        // What the device pulls on its return hides the task it holds.
        let (_, page) = http(
            &w.control,
            "GET",
            &format!("/sync/pull?since={cursor}"),
            Some(&w.bob.token),
            Value::Null,
        )
        .await;
        let mut device = w.held.clone();
        device.extend(page["operations"].as_array().unwrap().iter().cloned());
        assert!(task_hidden(&device, &w.tid), "to inbox: {to_inbox}");

        // The device pushes first, though: its edit from after the move, in the scope it knew, is
        // refused.
        assert_eq!(
            push(
                &w.control,
                &w.bob.token,
                vec![item(
                    &w.tid,
                    &w.pid,
                    "title",
                    json!("edited while away"),
                    w.now + 1000
                )],
            )
            .await,
            StatusCode::FORBIDDEN,
            "to inbox: {to_inbox}"
        );
        let partition = partition_ops(&w.control, &w.bob).await;
        assert!(task_hidden(&partition, &w.tid), "to inbox: {to_inbox}");
        assert!(!has_value(&partition, "edited while away"));

        let comment = Uuid::now_v7().to_string();
        assert_eq!(
            push(
                &w.control,
                &w.bob.token,
                vec![
                    item(&comment, &w.pid, "task_id", json!(w.tid), w.now + 1000),
                    item(&comment, &w.pid, "body", json!("hi"), w.now + 1000),
                ],
            )
            .await,
            StatusCode::OK,
            "to inbox: {to_inbox}: what the member created is kept"
        );
    }
}

/// Retention purges the revocation's tombstone with the fields it hid. An edit the member made
/// before the move, which the tombstone would have hidden, must not bring the task back either.
#[tokio::test]
async fn a_task_moved_out_stays_gone_once_retention_purged_its_tombstone() {
    let w = away_world().await;
    alice_moves(&w, Some(&w.private), w.now).await;

    let bob: Uuid = w.bob.id.parse().unwrap();
    sqlx::query("UPDATE operations SET created_at = now() - interval '60 days' WHERE user_id = $1")
        .bind(bob)
        .execute(&w.state.pool)
        .await
        .unwrap();
    sqlx::query(
        "UPDATE entity_tombstones SET received_at = now() - interval '60 days' WHERE user_id = $1",
    )
    .bind(bob)
    .execute(&w.state.pool)
    .await
    .unwrap();
    atlas_server::retention::purge_once(&w.state.pool, 30)
        .await
        .unwrap();
    let (_, snapshot) = http(
        &w.control,
        "GET",
        "/sync/snapshot?limit=1000",
        Some(&w.bob.token),
        Value::Null,
    )
    .await;
    assert!(
        !snapshot["operations"]
            .as_array()
            .unwrap()
            .iter()
            .any(|o| o["entity_id"] == w.tid.as_str()),
        "retention took the tombstone and the fields it hid"
    );

    assert_eq!(
        push(
            &w.control,
            &w.bob.token,
            vec![item(
                &w.tid,
                &w.pid,
                "title",
                json!("edited before the move"),
                300
            )],
        )
        .await,
        StatusCode::FORBIDDEN
    );
    let (_, snapshot) = http(
        &w.control,
        "GET",
        "/sync/snapshot?limit=1000",
        Some(&w.bob.token),
        Value::Null,
    )
    .await;
    assert!(!snapshot["operations"]
        .as_array()
        .unwrap()
        .iter()
        .any(|o| o["entity_id"] == w.tid.as_str()));
}

/// A task that comes back within a member's reach is theirs to edit again: moved back into the
/// project, or by the member joining the project it went to. Once back, the member may also move
/// it out themselves, into their own Inbox, and keep editing it there.
#[tokio::test]
async fn a_task_back_within_reach_can_be_edited_again() {
    let w = away_world().await;
    alice_moves(&w, Some(&w.private), w.now).await;
    alice_moves(&w, Some(&w.pid), w.now + 1).await;
    assert_eq!(
        push(
            &w.control,
            &w.bob.token,
            vec![item(&w.tid, &w.pid, "title", json!("back"), w.now + 2)]
        )
        .await,
        StatusCode::OK
    );
    assert_eq!(
        push(
            &w.control,
            &w.bob.token,
            vec![personal(&w.tid, "project_id", Value::Null, w.now + 3)],
        )
        .await,
        StatusCode::OK,
        "an editor may move it out"
    );
    assert_eq!(
        push(
            &w.control,
            &w.bob.token,
            vec![personal(&w.tid, "title", json!("mine now"), w.now + 4)]
        )
        .await,
        StatusCode::OK
    );

    // Moved to a project Bob then joins.
    let w = away_world().await;
    alice_moves(&w, Some(&w.private), w.now).await;
    invite_and_accept(&w.control, &w.alice, &w.bob, &w.private, "editor").await;
    assert_eq!(
        push(
            &w.control,
            &w.bob.token,
            vec![item(
                &w.tid,
                &w.private,
                "title",
                json!("joined"),
                w.now + 1
            )],
        )
        .await,
        StatusCode::OK
    );
    assert!(!task_hidden(
        &partition_ops(&w.control, &w.bob).await,
        &w.tid
    ));
}

/// Accepting copies the project without the sync-write lock and catches up under it. Pushes that
/// land while the accept is under way must go through (the lock is not held for the copy) and
/// reach the joiner exactly once, with the result a copy made under the lock would give: an edit's
/// new value, a new task, a task moved out gone, and a task moved in with its comment, which the
/// client moves with it.
#[tokio::test]
async fn pushes_during_an_accept_reach_the_joiner_exactly_once() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let (pid, private) = (Uuid::now_v7().to_string(), Uuid::now_v7().to_string());
    let [edited, moved_out, moved_in, comment] = [(); 4].map(|_| Uuid::now_v7().to_string());
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    push(
        &control,
        &alice.token,
        vec![
            project_op(&pid, "name", json!("P"), 100),
            project_op(&private, "name", json!("mine"), 100),
            item(&edited, &pid, "project_id", json!(pid), 200),
            item(&edited, &pid, "title", json!("before"), 200),
            item(&moved_out, &pid, "project_id", json!(pid), 200),
            item(&moved_out, &pid, "title", json!("leaving"), 200),
            personal(&moved_in, "project_id", json!(private), 200),
            personal(&moved_in, "title", json!("arriving"), 200),
            personal(&comment, "task_id", json!(moved_in), 200),
            personal(&comment, "body", json!("along for the ride"), 200),
        ],
    )
    .await;
    let (status, _) = http(
        &control,
        "POST",
        &format!("/projects/{pid}/members"),
        Some(&alice.token),
        json!({ "email": bob.email, "role": "editor" }),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);

    // Hold the invite's row: the accept reads the project, then waits here, short of the lock.
    let mut blocker = state.pool.begin().await.unwrap();
    let blocker_pid: i32 = sqlx::query_scalar("SELECT pg_backend_pid()")
        .fetch_one(&mut *blocker)
        .await
        .unwrap();
    sqlx::query("SELECT 1 FROM project_members WHERE project_id = $1 AND user_id = $2 FOR UPDATE")
        .bind(pid.parse::<Uuid>().unwrap())
        .bind(bob.id.parse::<Uuid>().unwrap())
        .execute(&mut *blocker)
        .await
        .unwrap();
    let accept = {
        let (control, token, pid) = (control.clone(), bob.token.clone(), pid.clone());
        tokio::spawn(async move {
            http(
                &control,
                "POST",
                &format!("/projects/{pid}/accept"),
                Some(&token),
                json!({}),
            )
            .await
            .0
        })
    };
    let waiting = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let blocked: bool = sqlx::query_scalar(
                "SELECT EXISTS (SELECT 1 FROM pg_stat_activity
                                 WHERE $1 = ANY(pg_blocking_pids(pid)))",
            )
            .bind(blocker_pid)
            .fetch_one(&state.pool)
            .await
            .unwrap();
            if blocked {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    assert!(waiting.is_ok(), "the accept never reached the invite row");

    let during = |ops: Vec<Value>| {
        let (control, token) = (control.clone(), alice.token.clone());
        async move {
            // Would hang (and time out) if the accept held the sync-write lock while it waits.
            tokio::time::timeout(Duration::from_secs(10), push(&control, &token, ops))
                .await
                .expect("a push during the accept goes through")
        }
    };
    let new_tasks: Vec<String> = (0..3).map(|_| Uuid::now_v7().to_string()).collect();
    for (i, task) in new_tasks.iter().enumerate() {
        let title = format!("new {i}");
        let ops = vec![
            item(task, &pid, "project_id", json!(pid), now),
            item(task, &pid, "title", json!(title), now),
        ];
        assert_eq!(during(ops).await, StatusCode::OK);
    }
    let ops = vec![item(&edited, &pid, "title", json!("during"), now)];
    assert_eq!(during(ops).await, StatusCode::OK);
    let ops = vec![personal(&moved_out, "project_id", json!(private), now)];
    assert_eq!(during(ops).await, StatusCode::OK);
    let ops = vec![
        item(&moved_in, &pid, "project_id", json!(pid), now),
        item(&moved_in, &pid, "title", json!("arrived"), now),
        item(&comment, &pid, "body", json!("along for the ride"), now),
    ];
    assert_eq!(during(ops).await, StatusCode::OK);

    blocker.rollback().await.unwrap();
    assert_eq!(accept.await.unwrap(), StatusCode::NO_CONTENT);
    let after = Uuid::now_v7().to_string();
    push(
        &control,
        &alice.token,
        vec![
            item(&after, &pid, "project_id", json!(pid), now + 1),
            item(&after, &pid, "title", json!("after"), now + 1),
        ],
    )
    .await;

    let ops = partition_ops(&control, &bob).await;
    for title in ["new 0", "new 1", "new 2", "during", "arrived", "after"] {
        let copies = ops
            .iter()
            .filter(|o| o["op"] == "set" && value_of(o) == title)
            .count();
        assert_eq!(copies, 1, "{title:?} reaches the joiner exactly once");
    }
    for (i, task) in new_tasks.iter().enumerate() {
        assert_eq!(
            visible_value(&ops, task, "title"),
            Some(json!(format!("new {i}")))
        );
    }
    assert_eq!(visible_value(&ops, &edited, "title"), Some(json!("during")));
    assert!(
        !ops.iter().any(|o| o["entity_id"] == moved_out.as_str()),
        "a task that left before the accept committed is not copied"
    );
    assert_eq!(
        visible_value(&ops, &moved_in, "project_id"),
        Some(json!(pid))
    );
    assert_eq!(
        visible_value(&ops, &comment, "body"),
        Some(json!("along for the ride")),
        "the moved-in task's comment comes with it"
    );
    assert_eq!(visible_value(&ops, &after, "title"), Some(json!("after")));
}

/// An op id is one op's. A push may not carry two different ops under one id, an id the caller
/// already stored is a retry (not authorized again, not applied), and an id another account's op
/// already has is refused: recipients would take the new op for the one they hold.
#[tokio::test]
async fn an_op_id_names_one_op_across_the_server() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let (a, private) = (Uuid::now_v7().to_string(), Uuid::now_v7().to_string());
    let tid = Uuid::now_v7().to_string();
    push(
        &control,
        &alice.token,
        vec![project_op(&a, "name", json!("A"), 100)],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &a, "editor").await;
    push(
        &control,
        &alice.token,
        vec![item(&tid, &a, "project_id", json!(a), 200)],
    )
    .await;
    // An op of Alice's own that Bob never receives.
    let alices = personal(&Uuid::now_v7().to_string(), "title", json!("private"), 250);
    push(&control, &alice.token, vec![alices.clone()]).await;
    push(
        &control,
        &bob.token,
        vec![project_op(&private, "name", json!("mine"), 300)],
    )
    .await;

    // Two different ops under one id in one push.
    let edit = item(&tid, &a, "title", json!("edit"), 400);
    let mut moved = personal(&tid, "project_id", json!(private), 500);
    moved["id"] = edit["id"].clone();
    assert_eq!(
        push(&control, &bob.token, vec![edit.clone(), moved.clone()]).await,
        StatusCode::BAD_REQUEST
    );

    // The editor's edit lands; reusing its id for a move later is a retry, not a move.
    assert_eq!(push(&control, &bob.token, vec![edit]).await, StatusCode::OK);
    assert_eq!(
        push(&control, &bob.token, vec![moved]).await,
        StatusCode::OK
    );
    assert!(
        !task_hidden(&partition_ops(&control, &alice).await, &tid),
        "the reused id moved nothing"
    );

    // Alice's op id, reused by Bob for an op that would reach Alice: she would skip it as held.
    let mut forged = item(&Uuid::now_v7().to_string(), &a, "title", json!("x"), 600);
    forged["id"] = alices["id"].clone();
    assert_eq!(
        push(&control, &bob.token, vec![forged]).await,
        StatusCode::CONFLICT
    );
}

/// A co-member's op reaches a member only where the member holds the entity in a scope the op was
/// authorized against. Even an editor of Alice's project cannot overwrite or delete Alice's personal
/// entities (the key-trust record's id is the same for every account) or her private project's
/// items by naming their ids in the shared project.
#[tokio::test]
async fn a_co_member_cannot_write_into_entities_held_outside_the_shared_project() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let (a, private) = (Uuid::now_v7().to_string(), Uuid::now_v7().to_string());
    let (mine, secret) = (Uuid::now_v7().to_string(), Uuid::now_v7().to_string());
    push(
        &control,
        &alice.token,
        vec![
            project_op(&a, "name", json!("A"), 100),
            project_op(&private, "name", json!("mine"), 100),
            personal(&mine, "title", json!("alice's own"), 200),
            item(&secret, &private, "title", json!("private item"), 200),
        ],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &a, "editor").await;

    for id in [&mine, &secret] {
        assert_eq!(
            push(
                &control,
                &bob.token,
                vec![item(id, &a, "title", json!("overwritten"), 300)]
            )
            .await,
            StatusCode::OK
        );
        let delete = wire::delete(SEALED, id, Some(&a), (400, 0, Uuid::now_v7()));
        assert_eq!(
            push(&control, &bob.token, vec![delete]).await,
            StatusCode::OK
        );
    }
    let ops = partition_ops(&control, &alice).await;
    assert_eq!(
        visible_value(&ops, &mine, "title"),
        Some(json!("alice's own"))
    );
    assert_eq!(
        visible_value(&ops, &secret, "title"),
        Some(json!("private item"))
    );
}

/// Decision 0008: a contribution is recorded in the project its op was authorized against. A
/// member of another project pushing `contribute` ops of ids they learned (a task of someone
/// else's, the key-trust record's fixed id) pins them in their own project only: every other
/// account's copy is still served as the edit class.
#[tokio::test]
async fn a_contribution_pin_stays_in_its_project() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let eve = new_user(&control).await;
    let mallory = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();
    let trust = "00000000-0000-4000-8000-00000000e2ee";

    push(
        &control,
        &alice.token,
        vec![project_op(&pid, "name", json!("P"), 100)],
    )
    .await;
    push(
        &control,
        &alice.token,
        vec![
            item(&tid, &pid, "title", json!("orig"), 200),
            personal(trust, "trust", json!("alice-trust"), 200),
        ],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;

    let qid = Uuid::now_v7().to_string();
    push(
        &control,
        &eve.token,
        vec![project_op(&qid, "name", json!("Q"), 100)],
    )
    .await;
    invite_and_accept(&control, &eve, &mallory, &qid, "editor").await;
    assert_eq!(
        push(
            &control,
            &eve.token,
            vec![
                contribution(&tid, &qid, "title", json!("pin"), 300),
                contribution(trust, &qid, "trust", json!("pin"), 300),
            ],
        )
        .await,
        StatusCode::OK
    );

    for user in [&alice, &bob] {
        let ops = partition_ops(&control, user).await;
        let theirs: Vec<&Value> = ops
            .iter()
            .filter(|o| o["entity_id"] == tid.as_str() || o["entity_id"] == trust)
            .collect();
        assert!(!theirs.is_empty());
        for o in theirs {
            assert_eq!(o.get("access"), None, "{o}");
        }
    }
    // Eve's own copies are hers to mark.
    let eves = partition_ops(&control, &eve).await;
    assert!(eves
        .iter()
        .any(|o| o["entity_id"] == tid.as_str() && o["access"] == "contribute"));
}

/// Decision 0008: an editor moving a member's comment to another project takes its record along,
/// so it stays a contribution there.
#[tokio::test]
async fn a_moved_contribution_stays_one() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let carol = new_user(&control).await;
    let bob = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let rid = Uuid::now_v7().to_string();
    let cid = Uuid::now_v7().to_string();

    push(
        &control,
        &alice.token,
        vec![
            project_op(&pid, "name", json!("P"), 100),
            project_op(&rid, "name", json!("R"), 100),
        ],
    )
    .await;
    invite_and_accept(&control, &alice, &carol, &pid, "commenter").await;
    invite_and_accept(&control, &alice, &bob, &rid, "editor").await;
    assert_eq!(
        push(
            &control,
            &carol.token,
            vec![contribution(&cid, &pid, "body", json!("hi"), 300)],
        )
        .await,
        StatusCode::OK
    );
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![contribution(&cid, &rid, "body", json!("hi"), 400)],
        )
        .await,
        StatusCode::OK
    );

    for user in [&alice, &bob] {
        let ops = partition_ops(&control, user).await;
        let comment: Vec<&Value> = ops
            .iter()
            .filter(|o| o["entity_id"] == cid.as_str())
            .collect();
        assert!(!comment.is_empty());
        assert!(
            comment.iter().all(|o| o["access"] == "contribute"),
            "{comment:?}"
        );
    }
}

/// Moving a `todo.sealed` entity between two shared projects must deliver every re-encrypted field
/// in the push to a co-member of both projects, not only the single winning scope op.
#[tokio::test]
async fn moving_sealed_entity_between_shared_projects_delivers_all_fields_to_co_member() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let p1 = Uuid::now_v7().to_string();
    let p2 = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();

    push(
        &control,
        &alice.token,
        vec![
            project_op(&p1, "name", json!("P1"), 100),
            project_op(&p2, "name", json!("P2"), 100),
        ],
    )
    .await;
    invite_and_accept(&control, &alice, &bob, &p1, "editor").await;
    invite_and_accept(&control, &alice, &bob, &p2, "editor").await;

    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![
                item(&tid, &p1, "project_id", json!(p1), 200),
                item(&tid, &p1, "title", json!("orig title"), 200),
                item(&tid, &p1, "notes", json!("orig notes"), 200),
            ],
        )
        .await,
        StatusCode::OK
    );

    // Move from p1 to p2 with every field re-encrypted under p2.
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![
                item(&tid, &p2, "project_id", json!(p2), 300),
                item(&tid, &p2, "title", json!("moved title"), 301),
                item(&tid, &p2, "notes", json!("moved notes"), 302),
            ],
        )
        .await,
        StatusCode::OK
    );

    let bob_ops = partition_ops(&control, &bob).await;
    assert_eq!(visible_value(&bob_ops, &tid, "project_id"), Some(json!(p2)));
    assert_eq!(
        visible_value(&bob_ops, &tid, "title"),
        Some(json!("moved title"))
    );
    assert_eq!(
        visible_value(&bob_ops, &tid, "notes"),
        Some(json!("moved notes"))
    );
}

/// Accept backfill must skip any `todo.sealed` entity the joiner already holds personally
/// (`scope IS NULL`, such as the fixed `keyTrustId` record) or in another project.
#[tokio::test]
async fn accept_backfill_does_not_overwrite_joiners_personal_entity() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let pid = Uuid::now_v7().to_string();
    let trust = "00000000-0000-4000-8000-00000000e2ee";

    // Bob already holds his own personal key-trust entity; Alice plants an entity with the same
    // id in her shared project with a newer timestamp.
    assert_eq!(
        push(
            &control,
            &bob.token,
            vec![personal(trust, "trust", json!("bob-trust"), 200)],
        )
        .await,
        StatusCode::OK
    );
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![
                project_op(&pid, "name", json!("P"), 100),
                item(trust, &pid, "trust", json!("forged-trust"), 500),
            ],
        )
        .await,
        StatusCode::OK
    );

    invite_and_accept(&control, &alice, &bob, &pid, "editor").await;
    let bob_ops = partition_ops(&control, &bob).await;
    assert_eq!(
        visible_value(&bob_ops, trust, "trust"),
        Some(json!("bob-trust"))
    );
}

/// A commenter cannot hijack an unmigrated protocol-6 `task` in a shared project by pushing a
/// `todo.sealed` `contribute` op with its entity id.
#[tokio::test]
async fn commenter_cannot_hijack_unmigrated_legacy_task_with_contribute() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let carol = new_user(&control).await;
    let pid = Uuid::now_v7();
    let tid = Uuid::now_v7();
    let alice_id: Uuid = alice.id.parse().unwrap();

    // Seed an unmigrated protocol-6 project and task directly into Alice's partition.
    common::legacy::record_creator(&state.pool, pid, alice_id).await;
    common::legacy::seed_legacy(
        &state.pool,
        alice_id,
        "project",
        pid,
        "name",
        json!("P"),
        100,
    )
    .await;
    common::legacy::seed_legacy(
        &state.pool,
        alice_id,
        "task",
        tid,
        "project_id",
        json!(pid.to_string()),
        150,
    )
    .await;
    common::legacy::seed_legacy(
        &state.pool,
        alice_id,
        "task",
        tid,
        "title",
        json!("legacy task"),
        150,
    )
    .await;

    invite_and_accept(&control, &alice, &carol, &pid.to_string(), "commenter").await;
    assert_eq!(
        push(
            &control,
            &carol.token,
            vec![contribution(
                &tid.to_string(),
                &pid.to_string(),
                "title",
                json!("hijacked"),
                300,
            )],
        )
        .await,
        StatusCode::FORBIDDEN
    );
}

/// Leaving or being removed from project P1 records `revoked_entities` for its sealed items so
/// that if the owner later moves one of those items (e.g. through personal scope) into project P2
/// and the former member joins P2, accept backfill delivers the item instead of skipping it as
/// `held_elsewhere` under P1.
#[tokio::test]
async fn removed_member_receives_task_moved_to_another_project_they_join() {
    let state = make_state().await;
    let control = app(state.clone());
    let alice = new_user(&control).await;
    let bob = new_user(&control).await;
    let p1 = Uuid::now_v7().to_string();
    let p2 = Uuid::now_v7().to_string();
    let tid = Uuid::now_v7().to_string();

    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![
                project_op(&p1, "name", json!("P1"), 100),
                project_op(&p2, "name", json!("P2"), 100),
                item(&tid, &p1, "title", json!("Moving task"), 150),
            ],
        )
        .await,
        StatusCode::OK
    );

    invite_and_accept(&control, &alice, &bob, &p1, "editor").await;
    let bob_p1 = partition_ops(&control, &bob).await;
    assert_eq!(
        visible_value(&bob_p1, &tid, "title"),
        Some(json!("Moving task"))
    );

    // Bob is removed from P1.
    let (status, _) = http(
        &control,
        "DELETE",
        &format!("/projects/{p1}/members/{}", bob.id),
        Some(&alice.token),
        json!({}),
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT);

    // Alice moves the task from P1 -> personal -> P2, then invites Bob to P2.
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![personal(&tid, "title", json!("Moving task"), 250)],
        )
        .await,
        StatusCode::OK
    );
    assert_eq!(
        push(
            &control,
            &alice.token,
            vec![item(&tid, &p2, "title", json!("Now in P2"), 350)],
        )
        .await,
        StatusCode::OK
    );

    invite_and_accept(&control, &alice, &bob, &p2, "editor").await;
    let bob_p2 = partition_ops(&control, &bob).await;
    assert_eq!(
        visible_value(&bob_p2, &tid, "title"),
        Some(json!("Now in P2"))
    );
}
