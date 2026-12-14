//! The sync wire format, protocol 7 (`wire.ts`; `docs/decisions/0006-opaque-sync-metadata.md`).
//!
//! On the wire an op names a wire kind (`todo.sealed`, …) instead of its real kind, the scope whose
//! key encrypted it (`scope`: a project id, or null for the account's own key), and a field that is
//! an opaque per-entity tag unless the manifest makes it public. The real kind and field travel
//! inside the value's v3 envelope. Rows written before protocol 7 carry their real kind as the wire
//! kind and are read as before.

use atlas_core::{Change, EntityKind, Hlc, Operation};
use serde_json::{json, Value};
use uuid::Uuid;

use crate::crypto::Keyring;
use crate::crypto::{
    field_tag, field_tag_key, open_sealed_field, seal_field, FieldEnvelope, FieldLocation,
    KeyScope, SealedField, DEK_KEY_ID,
};
use crate::error::{Error, Result};
use crate::field_policy::{
    is_legacy_wire_kind, is_public_field, kinds_of_wire, legacy_encrypted, real_kind_of,
    should_encrypt_field, wire_kind_of,
};
use crate::scope::ScopeKey;
use crate::store::{op_entity_id, OpenedSealed, PendingTombstone, SealedPending, Store};

/// The wire name of `field` of `kind` entity `id` under `key`: its tag, or the field when public.
pub fn wire_field_of(key: &[u8; 32], kind: &str, id: &str, field: &str) -> String {
    if is_public_field(kind, field) {
        field.to_owned()
    } else {
        field_tag(&field_tag_key(key), id, kind, field)
    }
}

/// `op` on the wire, with `k`, the key of its scope.
pub fn encode_op(op: &Operation, k: &ScopeKey) -> Result<Value> {
    let kind = op.entity.as_str();
    let wire = wire_kind_of(kind)
        .filter(|w| *w != "project_member")
        .ok_or_else(|| Error::Protocol(format!("cannot push {kind} ops")))?;
    let id = op_entity_id(op);
    let scope = match &k.scope {
        KeyScope::Personal => Value::Null,
        KeyScope::Project(p) => Value::from(p.as_str()),
    };
    let ts = json!({ "wall_ms": op.ts.wall_ms, "counter": op.ts.counter, "node": op.ts.node });
    let mut out = match &op.change {
        Change::Delete => json!({
            "id": op.id, "entity": wire, "entity_id": id, "scope": scope, "op": "delete", "ts": ts,
        }),
        Change::Set { field, value } => {
            let wire_field = wire_field_of(&k.key, kind, &id, field);
            let value = if should_encrypt_field(kind, field) {
                let at = FieldLocation {
                    entity: &wire,
                    entity_id: &id,
                    field: &wire_field,
                };
                let sealed = SealedField {
                    kind: kind.to_owned(),
                    field: field.clone(),
                    value: value.clone(),
                };
                seal_field(&k.key, &k.key_id, &k.scope, at, &sealed)?.to_value()
            } else {
                value.clone()
            };
            json!({
                "id": op.id, "entity": wire, "entity_id": id, "scope": scope, "op": "set",
                "field": wire_field, "value": value, "ts": ts,
            })
        }
    };
    if crate::apps::access_of(kind) == atlas_core::Access::Contribute {
        out["access"] = json!("contribute");
    }
    Ok(out)
}

/// The access class the server served `w` with.
fn served_access(w: &Value) -> atlas_core::Access {
    match w.get("access").and_then(Value::as_str) {
        Some("contribute") => atlas_core::Access::Contribute,
        _ => atlas_core::Access::Edit,
    }
}

/// Result of attempting to open a v3 sealed envelope.
pub(crate) enum SealOpen {
    Opened(OpenedSealed),
    /// Key not held yet or decryption/binding failed (keep aside for later).
    Locked,
    /// Violates scope/trust invariants (drop permanently).
    Dropped,
}

pub(crate) fn open_sealed_checked(
    keyring: &Keyring,
    wire: &str,
    id: &str,
    wire_field: &str,
    scope: Option<&str>,
    envelope: &FieldEnvelope,
) -> SealOpen {
    let is_trust = Uuid::parse_str(id).ok() == Some(crate::trust::KEY_TRUST_UUID);
    if is_trust && (scope.is_some() || envelope.kid != DEK_KEY_ID) {
        return SealOpen::Dropped;
    }
    let (key, key_scope) = match scope {
        None if envelope.kid == DEK_KEY_ID => (*keyring.dek(), KeyScope::Personal),
        None => return SealOpen::Locked,
        Some(p) => match keyring.project_key(p, &envelope.kid) {
            Some(k) => (*k, KeyScope::Project(p.to_owned())),
            None => return SealOpen::Locked,
        },
    };
    let at = FieldLocation {
        entity: wire,
        entity_id: id,
        field: wire_field,
    };
    let Ok(sealed) = open_sealed_field(&key, &key_scope, at, envelope) else {
        return SealOpen::Locked;
    };
    let kind = sealed.kind;
    if wire_kind_of(&kind).as_deref() != Some(wire)
        || wire_field_of(&key, &kind, id, &sealed.field) != wire_field
    {
        return SealOpen::Locked;
    }
    if scope.is_some() && crate::apps::is_personal_only(&kind) {
        return SealOpen::Dropped;
    }
    SealOpen::Opened(OpenedSealed {
        kind,
        field: sealed.field,
        value: sealed.value,
        key_id: envelope.kid.clone(),
        scope: key_scope,
    })
}

/// Open a v3 value that arrived as `wire`.`wire_field` of `id` in `scope`: only with a held key of
/// that scope, only when its plaintext names a kind of that wire kind, and only when the wire field
/// is that field's tag (or the field itself, when public).
pub fn open_sealed(
    keyring: &Keyring,
    wire: &str,
    id: &str,
    wire_field: &str,
    scope: Option<&str>,
    envelope: &FieldEnvelope,
) -> Option<OpenedSealed> {
    match open_sealed_checked(keyring, wire, id, wire_field, scope, envelope) {
        SealOpen::Opened(o) => Some(o),
        SealOpen::Locked | SealOpen::Dropped => None,
    }
}

/// One decoded wire op.
pub struct Decoded {
    pub op: Operation,
    /// For a value opened from a v3 envelope: the key and scope it opened with.
    pub opened: Option<(String, KeyScope)>,
    /// It arrived under a legacy kind.
    pub legacy: bool,
}

/// What a page decodes to besides its ops: values kept sealed and tombstones without a kind.
#[derive(Debug, Clone, Default)]
pub struct Aside {
    pub sealed: Vec<SealedPending>,
    pub tombstones: Vec<PendingTombstone>,
}

fn parse_ts(w: &Value) -> Option<Hlc> {
    serde_json::from_value(w.get("ts")?.clone()).ok()
}

/// Decode one page of wire ops (`decodeOps`). `open_legacy` reads a protocol 6 value by the old
/// rules (`None` drops it). A delete takes the kind of the entity this page or `store` knows by its
/// id, else waits aside; a value no held key opens waits aside sealed.
pub fn decode_ops(
    wire_ops: &[Value],
    keyring: &Keyring,
    store: &Store,
    mut open_legacy: impl FnMut(Operation) -> Option<Operation>,
) -> (Vec<Decoded>, Aside) {
    let mut out: Vec<Decoded> = Vec::new();
    let mut aside = Aside::default();
    let mut page_kinds: Vec<(String, String)> = Vec::new();
    let mut kindless: Vec<PendingTombstone> = Vec::new();
    for w in wire_ops {
        let entity = w.get("entity").and_then(Value::as_str).unwrap_or_default();
        let (Some(id), Some(op_id), Some(ts)) = (
            w.get("entity_id").and_then(Value::as_str),
            w.get("id")
                .and_then(Value::as_str)
                .and_then(|s| Uuid::parse_str(s).ok()),
            parse_ts(w),
        ) else {
            continue;
        };
        let Ok(entity_uuid) = Uuid::parse_str(id) else {
            continue;
        };
        let canonical_id = entity_uuid.to_string();
        let is_trust = entity_uuid == crate::trust::KEY_TRUST_UUID;
        let is_delete = w.get("op").and_then(Value::as_str) == Some("delete");
        // No device deletes the key-trust state (its facts are cleared field by field), and a
        // delete carries no envelope the server could not forge: one would wipe every pin.
        if is_delete && is_trust {
            continue;
        }
        let make = |kind: String, change: Change| Operation {
            id: op_id,
            entity: kind,
            entity_id: entity_uuid,
            change,
            ts,
        };
        if is_legacy_wire_kind(entity) || entity == "project_member" {
            let Some(kind) = EntityKind::from_wire(entity) else {
                continue;
            };
            let kind = String::from(kind);
            page_kinds.push((canonical_id, kind.clone()));
            let legacy = entity != "project_member";
            if is_delete {
                out.push(Decoded {
                    op: make(kind, Change::Delete),
                    opened: None,
                    legacy,
                });
                continue;
            }
            let (Some(field), Some(value)) =
                (w.get("field").and_then(Value::as_str), w.get("value"))
            else {
                continue;
            };
            let op = make(
                kind,
                Change::Set {
                    field: field.to_owned(),
                    value: value.clone(),
                },
            );
            if !legacy || !legacy_encrypted(entity, field) {
                out.push(Decoded {
                    op,
                    opened: None,
                    legacy,
                });
            } else if let Some(op) = open_legacy(op) {
                out.push(Decoded {
                    op,
                    opened: None,
                    legacy,
                });
            }
            continue;
        }
        if kinds_of_wire(entity).is_empty() {
            continue; // a kind this build does not know: nothing here could show it
        }
        let scope = w.get("scope").and_then(Value::as_str);
        if is_trust && scope.is_some() {
            // The key-trust state is personal-only (DEK): refuse project-key writes.
            continue;
        }
        if is_delete {
            let access = served_access(w);
            match real_kind_of(entity, None).or_else(|| store.kind_of(&canonical_id)) {
                Some(kind)
                    if crate::apps::forged_access(&kind, access)
                        || (scope.is_some() && crate::apps::is_personal_only(&kind)) => {}
                Some(kind) => out.push(Decoded {
                    op: make(kind, Change::Delete),
                    opened: None,
                    legacy: false,
                }),
                None => kindless.push(PendingTombstone {
                    entity_id: canonical_id,
                    ts,
                    op: op_id,
                    access,
                }),
            }
            continue;
        }
        let (Some(field), Some(value)) = (w.get("field").and_then(Value::as_str), w.get("value"))
        else {
            continue;
        };
        if let Some(kind) = real_kind_of(entity, Some(field)).filter(|k| {
            is_public_field(k.as_str(), field) && !should_encrypt_field(k.as_str(), field)
        }) {
            if is_trust
                || crate::apps::forged_access(&kind, served_access(w))
                || (scope.is_some() && crate::apps::is_personal_only(&kind))
            {
                continue;
            }
            page_kinds.push((canonical_id, kind.clone()));
            let change = Change::Set {
                field: field.to_owned(),
                value: value.clone(),
            };
            out.push(Decoded {
                op: make(kind, change),
                opened: None,
                legacy: false,
            });
            continue;
        }
        let Some(envelope) = FieldEnvelope::from_value_v3(value) else {
            continue; // no sealed envelope: dropped
        };
        let opened = match open_sealed_checked(keyring, entity, id, field, scope, &envelope) {
            SealOpen::Opened(o) => o,
            SealOpen::Dropped => continue,
            SealOpen::Locked => {
                aside.sealed.push(SealedPending {
                    wire: entity.to_owned(),
                    entity_id: id.to_owned(),
                    field: field.to_owned(),
                    scope: scope.map(str::to_owned),
                    envelope,
                    ts,
                    pushed_by: w
                        .get("pushed_by")
                        .and_then(Value::as_str)
                        .map(str::to_owned),
                    access: served_access(w),
                });
                continue;
            }
        };
        if crate::apps::forged_access(&opened.kind, served_access(w)) {
            // A member's contribution that only an editor may write (decision 0008).
            continue;
        }
        if crate::apps::actor_field_of(&opened.kind).as_deref() == Some(opened.field.as_str()) {
            // The server says who pushed an op; an entry naming someone else as its writer is forged.
            let pushed_by = w.get("pushed_by").and_then(Value::as_str);
            if pushed_by.is_none() || opened.value.as_str() != pushed_by {
                continue;
            }
        }
        page_kinds.push((canonical_id, opened.kind.clone()));
        let change = Change::Set {
            field: opened.field,
            value: opened.value,
        };
        out.push(Decoded {
            op: make(opened.kind, change),
            opened: Some((opened.key_id, opened.scope)),
            legacy: false,
        });
    }
    // A delete whose entity only this page names.
    for tombstone in kindless {
        match page_kinds.iter().find(|(i, _)| *i == tombstone.entity_id) {
            Some((_, kind)) if crate::apps::forged_access(kind, tombstone.access) => {}
            Some((_, kind)) => out.push(Decoded {
                op: Operation {
                    id: tombstone.op,
                    entity: kind.clone(),
                    entity_id: Uuid::parse_str(&tombstone.entity_id).expect("parsed above"),
                    change: Change::Delete,
                    ts: tombstone.ts,
                },
                opened: None,
                legacy: false,
            }),
            None => aside.tombstones.push(tombstone),
        }
    }
    (out, aside)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn keys() -> (Keyring, ScopeKey, ScopeKey) {
        let mut keyring = Keyring::new([7u8; 32], [8u8; 32], None);
        let key_id = keyring.set_project_key("p1", [9u8; 32]);
        let personal = ScopeKey {
            key: [7u8; 32],
            key_id: DEK_KEY_ID.into(),
            scope: KeyScope::Personal,
        };
        let project = ScopeKey {
            key: [9u8; 32],
            key_id,
            scope: KeyScope::Project("p1".into()),
        };
        (keyring, personal, project)
    }

    fn set(kind: EntityKind, id: Uuid, field: &str, value: Value) -> Operation {
        Operation::set(
            kind,
            id,
            field,
            value,
            Hlc {
                wall_ms: 5,
                counter: 0,
                node: Uuid::nil(),
            },
        )
    }

    #[test]
    fn a_served_delete_of_the_key_trust_state_is_dropped() {
        crate::testing::register_test_app();
        let (keyring, personal, project) = keys();
        let store = Store::new(Uuid::nil());
        assert_eq!(
            crate::trust::KEY_TRUST_UUID.to_string(),
            crate::trust::KEY_TRUST_ID
        );
        let delete = |entity: &str, entity_id: &str| {
            json!({
                "id": Uuid::now_v7(), "entity": entity, "entity_id": entity_id,
                "op": "delete", "ts": { "wall_ms": 9_999_999_999_999u64, "counter": 0, "node": Uuid::nil() },
            })
        };
        let upper = crate::trust::KEY_TRUST_ID.to_uppercase();
        let compact = crate::trust::KEY_TRUST_ID.replace('-', "");
        let (decoded, aside) = decode_ops(
            &[
                delete("todo.sealed", crate::trust::KEY_TRUST_ID),
                delete("todo.sealed", &upper),
                delete("todo.sealed", &compact),
                delete("preference", crate::trust::KEY_TRUST_ID),
                delete("preference", &upper),
            ],
            &keyring,
            &store,
            Some,
        );
        assert_eq!(decoded.len(), 0);
        assert!(aside.tombstones.is_empty());

        // Key-trust state and personal-only kinds sealed under a project key are dropped (not kept).
        let forged_trust = encode_op(
            &set(
                EntityKind::Preference,
                crate::trust::KEY_TRUST_UUID,
                "accepted:p1",
                json!(true),
            ),
            &project,
        )
        .unwrap();
        let forged_label = encode_op(
            &set(EntityKind::Label, Uuid::new_v4(), "name", json!("forged")),
            &project,
        )
        .unwrap();
        let valid_trust = encode_op(
            &set(
                EntityKind::Preference,
                crate::trust::KEY_TRUST_UUID,
                "keys_initialized",
                json!(true),
            ),
            &personal,
        )
        .unwrap();
        let (decoded, aside) = decode_ops(
            &[forged_trust, forged_label, valid_trust],
            &keyring,
            &store,
            Some,
        );
        assert_eq!(decoded.len(), 1);
        assert_eq!(decoded[0].op.entity_id, crate::trust::KEY_TRUST_UUID);
        assert!(aside.sealed.is_empty());
    }

    #[test]
    fn encodes_and_decodes_like_the_typescript_client() {
        crate::testing::register_test_app();
        let (keyring, personal, project) = keys();
        let store = Store::new(Uuid::nil());
        let task = Uuid::new_v4();
        let title = encode_op(
            &set(EntityKind::Task, task, "title", json!("Secret")),
            &project,
        )
        .unwrap();
        assert_eq!(title["entity"], "todo.sealed");
        assert_eq!(title["scope"], "p1");
        assert_eq!(title["field"].as_str().unwrap().len(), 32);
        assert_eq!(title["value"]["__enc"], 3);
        assert!(!title.to_string().contains("Secret") && !title.to_string().contains("title"));
        let blob = encode_op(
            &set(
                EntityKind::Attachment,
                Uuid::new_v4(),
                "blob_sha",
                json!("a".repeat(64)),
            ),
            &personal,
        )
        .unwrap();
        assert_eq!(
            (blob["field"].as_str(), blob["scope"].is_null()),
            (Some("blob_sha"), true)
        );

        let (ops, aside) = decode_ops(&[title.clone(), blob], &keyring, &store, Some);
        assert_eq!(ops.len(), 2);
        assert_eq!(ops[0].op.entity, EntityKind::Task);
        assert!(
            matches!(&ops[0].op.change, Change::Set { field, value } if field == "title" && value == "Secret")
        );
        assert_eq!(ops[1].op.entity, EntityKind::Attachment);
        assert!(aside.sealed.is_empty());

        // Without the project key the title waits sealed; moved under another tag it never opens.
        let bare = Keyring::new([7u8; 32], [8u8; 32], None);
        let (ops, aside) = decode_ops(std::slice::from_ref(&title), &bare, &store, Some);
        assert!(ops.is_empty());
        assert_eq!(aside.sealed.len(), 1);
        let mut moved = title.clone();
        moved["field"] = json!("0".repeat(32));
        let (ops, aside) = decode_ops(&[moved], &keyring, &store, Some);
        assert!(ops.is_empty() && aside.sealed.len() == 1);
    }

    /// Decision 0008: a contributing kind's ops are marked, and an op served as a contribution
    /// opens only as a contributing kind, also once a later key revives it.
    #[test]
    fn a_contribution_opens_only_as_a_contributing_kind() {
        crate::testing::register_test_app();
        let (keyring, _, project) = keys();
        let store = Store::new(Uuid::nil());
        let comment = encode_op(
            &set(EntityKind::Comment, Uuid::new_v4(), "body", json!("hi")),
            &project,
        )
        .unwrap();
        assert_eq!(comment["access"], "contribute");
        let mut task = encode_op(
            &set(EntityKind::Task, Uuid::new_v4(), "title", json!("mine now")),
            &project,
        )
        .unwrap();
        assert!(task.get("access").is_none());
        assert_eq!(
            decode_ops(&[comment.clone(), task.clone()], &keyring, &store, Some)
                .0
                .len(),
            2
        );
        task["access"] = json!("contribute");
        let (ops, _) = decode_ops(&[comment, task.clone()], &keyring, &store, Some);
        assert_eq!(ops.len(), 1);
        assert_eq!(ops[0].op.entity, EntityKind::Comment);

        // Sealed until the project's key arrives, then still refused.
        let mut store = Store::new(Uuid::nil());
        let mut later = Keyring::new(
            crate::crypto::random_bytes(),
            crate::crypto::random_bytes(),
            None,
        );
        let (_, aside) = decode_ops(&[task], &later, &store, Some);
        for pending in aside.sealed {
            store.add_sealed(pending);
        }
        later.set_project_key("p1", [9u8; 32]);
        assert_eq!(
            crate::scope::revive_locked_values(&mut store, &later, Some("me"), true).0,
            0
        );
        assert!(
            store.sealed().is_empty(),
            "forged contribution is dropped during revive"
        );
    }

    #[test]
    fn forged_contribute_deletes_and_public_fields_are_dropped() {
        crate::testing::register_test_app();
        let (keyring, _, project) = keys();
        let mut store = Store::new(Uuid::nil());
        let task_id = Uuid::new_v4();
        let comment_id = Uuid::new_v4();
        let del_ts = Hlc {
            wall_ms: 20,
            counter: 0,
            node: Uuid::nil(),
        };
        // Forged contribute delete for a task whose kind is not yet known (deferred across pages).
        let mut forged_task_del = encode_op(
            &Operation::delete(EntityKind::Task, task_id, del_ts),
            &project,
        )
        .unwrap();
        forged_task_del["access"] = json!("contribute");
        let valid_comment_del = encode_op(
            &Operation::delete(EntityKind::Comment, comment_id, del_ts),
            &project,
        )
        .unwrap();
        assert_eq!(valid_comment_del["access"], "contribute");

        let (ops, aside) = decode_ops(
            &[forged_task_del.clone(), valid_comment_del.clone()],
            &keyring,
            &store,
            Some,
        );
        assert!(ops.is_empty());
        assert_eq!(aside.tombstones.len(), 2);
        for t in aside.tombstones {
            store.add_pending_tombstone(t);
        }

        // Now the task and comment arrive: the forged task delete is dropped, the comment delete applies.
        let task_set = encode_op(
            &set(EntityKind::Task, task_id, "title", json!("alive")),
            &project,
        )
        .unwrap();
        let comment_set = encode_op(
            &set(EntityKind::Comment, comment_id, "body", json!("gone")),
            &project,
        )
        .unwrap();
        let (ops, _) = decode_ops(&[task_set.clone(), comment_set], &keyring, &store, Some);
        for d in ops {
            store.apply_remote(&d.op);
        }
        assert_eq!(
            store.get(EntityKind::Task, &task_id.to_string()).unwrap()["title"],
            "alive"
        );
        assert!(store
            .get(EntityKind::Comment, &comment_id.to_string())
            .is_none());

        // Same-page kindless forged contribute delete is dropped too.
        let task2 = Uuid::new_v4();
        let mut forged_same_page = encode_op(
            &Operation::delete(EntityKind::Task, task2, del_ts),
            &project,
        )
        .unwrap();
        forged_same_page["access"] = json!("contribute");
        let task2_set = encode_op(
            &set(EntityKind::Task, task2, "title", json!("kept")),
            &project,
        )
        .unwrap();
        let (ops, _) = decode_ops(
            &[forged_same_page, task2_set],
            &keyring,
            &Store::new(Uuid::nil()),
            Some,
        );
        assert_eq!(ops.len(), 1);
        assert!(matches!(ops[0].op.change, Change::Set { .. }));

        // Public plaintext field (`blob_sha` on attachment) served with `access: contribute` is dropped.
        let mut blob = encode_op(
            &set(
                EntityKind::Attachment,
                Uuid::new_v4(),
                "blob_sha",
                json!("a".repeat(64)),
            ),
            &project,
        )
        .unwrap();
        blob["access"] = json!("contribute");
        let (ops, _) = decode_ops(&[blob], &keyring, &Store::new(Uuid::nil()), Some);
        assert!(ops.is_empty());
    }

    #[test]
    fn a_revived_activity_actor_must_be_its_pusher() {
        crate::testing::register_test_app();
        let (_, _, project) = keys();
        // The project's key is not here yet: both stay sealed.
        let mut keyring = Keyring::new(
            crate::crypto::random_bytes(),
            crate::crypto::random_bytes(),
            None,
        );
        let mut store = Store::new(Uuid::nil());
        let (forged, real) = (Uuid::new_v4(), Uuid::new_v4());
        let actor = |id: Uuid, pushed_by: &str| {
            let mut op = encode_op(
                &set(EntityKind::Activity, id, "actor_id", json!("me")),
                &project,
            )
            .unwrap();
            op["pushed_by"] = json!(pushed_by);
            op
        };
        let (_, aside) = decode_ops(
            &[actor(forged, "someone else"), actor(real, "me")],
            &keyring,
            &store,
            Some,
        );
        assert_eq!(aside.sealed.len(), 2);
        for pending in aside.sealed {
            store.add_sealed(pending);
        }
        keyring.set_project_key("p1", [9u8; 32]);
        crate::scope::revive_locked_values(&mut store, &keyring, Some("me"), true);

        let actor_of = |id: Uuid| {
            store
                .get(EntityKind::Activity, &id.to_string())
                .and_then(|f| f.get("actor_id").cloned())
        };
        assert_eq!(actor_of(real), Some(json!("me")));
        assert_eq!(actor_of(forged), None);
        assert!(store.sealed().is_empty(), "forged actor entry is dropped");
    }

    #[test]
    fn an_activity_actor_must_be_its_pusher_and_a_delete_finds_its_kind() {
        crate::testing::register_test_app();
        let (keyring, _, project) = keys();
        let store = Store::new(Uuid::nil());
        let activity = Uuid::new_v4();
        let mut actor = encode_op(
            &set(EntityKind::Activity, activity, "actor_id", json!("me")),
            &project,
        )
        .unwrap();
        actor["pushed_by"] = json!("someone else");
        assert!(
            decode_ops(std::slice::from_ref(&actor), &keyring, &store, Some)
                .0
                .is_empty()
        );
        actor["pushed_by"] = json!("me");
        assert_eq!(decode_ops(&[actor], &keyring, &store, Some).0.len(), 1);

        let id = Uuid::new_v4();
        let del = encode_op(
            &Operation::delete(
                EntityKind::Comment,
                id,
                Hlc {
                    wall_ms: 9,
                    counter: 0,
                    node: Uuid::nil(),
                },
            ),
            &project,
        )
        .unwrap();
        let body = encode_op(&set(EntityKind::Comment, id, "body", json!("x")), &project).unwrap();
        let (ops, _) = decode_ops(&[del.clone(), body], &keyring, &store, Some);
        assert!(ops
            .iter()
            .any(|d| d.op.entity == EntityKind::Comment && matches!(d.op.change, Change::Delete)));
        let (ops, aside) = decode_ops(&[del], &keyring, &store, Some);
        assert!(ops.is_empty());
        assert_eq!(aside.tombstones.len(), 1);
    }
}
