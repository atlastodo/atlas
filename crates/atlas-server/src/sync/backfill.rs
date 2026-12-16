//! The accept backfill: a shared project copied from its owner's partition into a new member's,
//! with fields their old tombstones would hide rewritten above them.

use std::collections::{HashMap, HashSet};

use atlas_core::{Change, Hlc, WireOperation};
use sqlx::{PgConnection, Postgres, Transaction};
use uuid::Uuid;

use super::apply::partition_heads;
use super::revoke::project_keys;
use super::snapshot::keys_ops;
use super::{entity_str, successor_hlc, EntityKey};
use crate::error::AppResult;

async fn keys_ops_by_key(
    conn: &mut PgConnection,
    user: Uuid,
    keys: &[EntityKey],
) -> AppResult<HashMap<EntityKey, Vec<WireOperation>>> {
    let mut by_key: HashMap<EntityKey, Vec<WireOperation>> = HashMap::new();
    for op in keys_ops(conn, user, keys).await? {
        by_key
            .entry((entity_str(op.entity).to_string(), op.entity_id))
            .or_default()
            .push(op);
    }
    Ok(by_key)
}

/// The newest tombstone `member` holds for each of `keys`. The project's Delete ops (under its
/// current or legacy wire kind) are read from the op log too, since retention may have purged the
/// tombstone row a device still holds.
async fn member_floors(
    conn: &mut PgConnection,
    member: Uuid,
    project_id: Uuid,
    keys: &[EntityKey],
) -> AppResult<HashMap<EntityKey, Hlc>> {
    let entities: Vec<&str> = keys.iter().map(|(e, _)| e.as_str()).collect();
    let ids: Vec<Uuid> = keys.iter().map(|(_, id)| *id).collect();
    let has_project = keys
        .iter()
        .any(|(e, id)| *id == project_id && (e == "project" || e == "todo.project"));
    let rows: Vec<(String, Uuid, i64, i32, Uuid)> = sqlx::query_as(
        "SELECT t.entity, t.entity_id, t.hlc_wall_ms, t.hlc_counter, t.hlc_node
           FROM UNNEST($2::text[], $3::uuid[]) AS k(entity, entity_id)
           JOIN entity_tombstones t
             ON t.user_id = $1 AND t.entity = k.entity AND t.entity_id = k.entity_id
         UNION ALL
         SELECT entity, entity_id, hlc_wall_ms, hlc_counter, hlc_node FROM operations
          WHERE $5 AND user_id = $1 AND entity IN ('project', 'todo.project')
            AND entity_id = $4 AND is_delete",
    )
    .bind(member)
    .bind(&entities)
    .bind(&ids)
    .bind(project_id)
    .bind(has_project)
    .fetch_all(&mut *conn)
    .await?;
    let mut floors: HashMap<EntityKey, Hlc> = HashMap::new();
    for (entity, entity_id, wall, counter, node) in rows {
        let ts = Hlc {
            wall_ms: wall as u64,
            counter: counter as u32,
            node,
        };
        let floor = floors.entry((entity, entity_id)).or_insert(ts);
        *floor = (*floor).max(ts);
    }
    Ok(floors)
}

async fn keys_written_since(
    conn: &mut PgConnection,
    user: Uuid,
    head: i64,
) -> AppResult<HashSet<EntityKey>> {
    let rows: Vec<EntityKey> = sqlx::query_as(
        "SELECT DISTINCT entity, entity_id FROM operations WHERE user_id = $1 AND server_seq > $2",
    )
    .bind(user)
    .bind(head)
    .fetch_all(conn)
    .await?;
    Ok(rows.into_iter().collect())
}

/// What [`accept_backfill_ops`] builds from: `owner`'s copy of the project and `member`'s
/// tombstones for it.
pub(crate) struct BackfillRead {
    owner: Uuid,
    member: Uuid,
    project_id: Uuid,
    owner_head: i64,
    member_head: i64,
    keys: Vec<EntityKey>,
    ops: HashMap<EntityKey, Vec<WireOperation>>,
    floors: HashMap<EntityKey, Hlc>,
}

impl BackfillRead {
    /// Read on `conn`, whose transaction must see one snapshot, so the heads mark exactly what
    /// the read saw. Ops it missed have a higher seq than the head it read.
    pub(crate) async fn read(
        conn: &mut PgConnection,
        owner: Uuid,
        member: Uuid,
        project_id: Uuid,
    ) -> AppResult<Self> {
        let heads = partition_heads(conn, &[owner, member]).await?;
        let keys = project_keys(conn, owner, project_id).await?;
        let ops = keys_ops_by_key(conn, owner, &keys).await?;
        let floors = member_floors(conn, member, project_id, &keys).await?;
        Ok(Self {
            owner,
            member,
            project_id,
            owner_head: heads.get(&owner).copied().unwrap_or(0),
            member_head: heads.get(&member).copied().unwrap_or(0),
            keys,
            ops,
            floors,
        })
    }

    /// [`BackfillRead::read`] in its own read-only snapshot transaction without
    /// [`SYNC_WRITE_LOCK`](super::SYNC_WRITE_LOCK), so copying a large project does not block
    /// pushes.
    pub(crate) async fn read_unlocked(
        pool: &sqlx::PgPool,
        owner: Uuid,
        member: Uuid,
        project_id: Uuid,
    ) -> AppResult<Self> {
        let mut tx = pool.begin().await?;
        sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
            .execute(&mut *tx)
            .await?;
        let read = Self::read(&mut tx, owner, member, project_id).await?;
        tx.commit().await?;
        Ok(read)
    }

    pub(crate) fn owner(&self) -> Uuid {
        self.owner
    }
}

/// The accept backfill for `member`: `owner`'s copy of the project, plus each field that copy
/// shows but a tombstone in `member`'s partition hides, rewritten just above that tombstone
/// ([`successor_hlc`]).
///
/// `read` may be older than `tx`, which holds [`SYNC_WRITE_LOCK`](super::SYNC_WRITE_LOCK): keys
/// written since the read's heads, and the key set itself when the owner's partition changed,
/// are read again.
pub(crate) async fn accept_backfill_ops(
    tx: &mut Transaction<'_, Postgres>,
    read: BackfillRead,
) -> AppResult<Vec<WireOperation>> {
    let BackfillRead {
        owner,
        member,
        project_id,
        owner_head,
        member_head,
        keys,
        mut ops,
        mut floors,
    } = read;
    let owner_changed = keys_written_since(tx, owner, owner_head).await?;
    let member_changed = keys_written_since(tx, member, member_head).await?;
    let keys = if owner_changed.is_empty() && member_changed.is_empty() {
        keys
    } else {
        let read_keys: HashSet<EntityKey> = keys.iter().cloned().collect();
        let keys = if owner_changed.is_empty() {
            keys
        } else {
            project_keys(tx, owner, project_id).await?
        };
        let reread: Vec<EntityKey> = keys
            .iter()
            .filter(|k| owner_changed.contains(*k) || !read_keys.contains(*k))
            .cloned()
            .collect();
        if !reread.is_empty() {
            for key in &reread {
                ops.remove(key);
            }
            ops.extend(keys_ops_by_key(tx, owner, &reread).await?);
        }
        let reread: HashSet<EntityKey> = reread.into_iter().collect();
        let refloor: Vec<EntityKey> = keys
            .iter()
            .filter(|k| member_changed.contains(*k) || reread.contains(*k))
            .cloned()
            .collect();
        if !refloor.is_empty() {
            for key in &refloor {
                floors.remove(key);
            }
            floors.extend(member_floors(tx, member, project_id, &refloor).await?);
        }
        keys
    };

    // Mirror `bind_to_recipients` in `push.rs`: skip any sealed entity the joiner already holds
    // personally (`scope IS NULL`, e.g. `keyTrustId`) or in another project
    // (`scope != project_id`), unless a move previously revoked it from them.
    let sealed_ids: Vec<Uuid> = keys
        .iter()
        .filter(|(e, _)| e == "todo.sealed")
        .map(|(_, id)| *id)
        .collect();
    let held_elsewhere: HashSet<Uuid> = if sealed_ids.is_empty() {
        HashSet::new()
    } else {
        let rows: Vec<Uuid> = sqlx::query_scalar(
            "SELECT s.entity_id
               FROM entity_scopes s
              WHERE s.user_id = $1
                AND s.entity = 'todo.sealed'
                AND s.entity_id = ANY($2)
                AND s.scope IS DISTINCT FROM $3
                AND NOT EXISTS (
                    SELECT 1 FROM revoked_entities v
                     WHERE v.user_id = s.user_id AND v.entity_id = s.entity_id
                )",
        )
        .bind(member)
        .bind(&sealed_ids)
        .bind(project_id)
        .fetch_all(&mut **tx)
        .await?;
        rows.into_iter().collect()
    };

    let mut out: Vec<WireOperation> = Vec::new();
    for key in &keys {
        if key.0 == "todo.sealed" && held_elsewhere.contains(&key.1) {
            continue;
        }
        if let Some(key_ops) = ops.remove(key) {
            out.extend(filter_backfill_ops(key_ops, project_id));
        }
    }
    let rewrites = rewrite_above_floors(&out, &floors);
    out.extend(rewrites);
    Ok(out)
}

/// Drops protocol-7 `Set` ops whose scope is not `project_id` (personal DEK rows from before
/// first share, or superseded rows from another project before a move) so a joining member never
/// receives ciphertext from another scope that would stay permanently locked. For `todo.project`,
/// unscoped rows (`scope: None`) are kept only when no `scope: Some(project_id)` row exists yet
/// (a project shared before rescoping).
fn filter_backfill_ops(ops: Vec<WireOperation>, project_id: Uuid) -> Vec<WireOperation> {
    let has_scoped_project = ops.iter().any(|op| {
        op.entity == atlas_core::WireKind::TodoProject
            && matches!(op.change, Change::Set { .. })
            && op.scope == Some(project_id)
    });
    ops.into_iter()
        .filter(|op| match (op.entity, &op.change) {
            (atlas_core::WireKind::TodoSealed, Change::Set { .. }) => op.scope == Some(project_id),
            (atlas_core::WireKind::TodoProject, Change::Set { .. }) => {
                if has_scoped_project {
                    op.scope == Some(project_id)
                } else {
                    op.scope.is_none() || op.scope == Some(project_id)
                }
            }
            _ => true,
        })
        .collect()
}

/// Rewrites visible `Set` ops at or below a member's prior tombstone `floor` above `floor`,
/// preserving their relative HLC order so superseded field tags from earlier project keys never
/// tie with or beat newer rotated tags on the re-joining member.
fn rewrite_above_floors(
    ops: &[WireOperation],
    floors: &HashMap<EntityKey, Hlc>,
) -> Vec<WireOperation> {
    let owner_tombs: HashMap<EntityKey, Hlc> = ops
        .iter()
        .filter(|op| matches!(op.change, Change::Delete))
        .map(|op| ((entity_str(op.entity).to_string(), op.entity_id), op.ts))
        .collect();
    let mut to_rewrite: HashMap<EntityKey, Vec<&WireOperation>> = HashMap::new();
    for op in ops {
        if !matches!(op.change, Change::Set { .. }) {
            continue;
        }
        let key = (entity_str(op.entity).to_string(), op.entity_id);
        let Some(&floor) = floors.get(&key) else {
            continue;
        };
        let shown = owner_tombs.get(&key).is_none_or(|tomb| op.ts > *tomb);
        if shown && op.ts <= floor {
            to_rewrite.entry(key).or_default().push(op);
        }
    }
    let mut rewrites = Vec::new();
    for (key, mut key_ops) in to_rewrite {
        let floor = floors[&key];
        key_ops.sort_by_key(|op| op.ts);
        let mut cursor = floor;
        let mut last_orig: Option<Hlc> = None;
        for op in key_ops {
            let Change::Set { field, value } = &op.change else {
                continue;
            };
            if last_orig != Some(op.ts) {
                cursor = successor_hlc(cursor);
                last_orig = Some(op.ts);
            }
            // The value stays bound to its scope and keeps its pusher (an activity's actor).
            rewrites.push(WireOperation {
                pushed_by: op.pushed_by,
                ..WireOperation::set(
                    op.entity,
                    op.entity_id,
                    op.scope,
                    field,
                    value.clone(),
                    cursor,
                )
            });
        }
    }
    rewrites
}

#[cfg(test)]
mod tests {
    use super::*;
    use atlas_core::WireKind;
    use serde_json::json;

    #[test]
    fn backfill_rewrite_preserves_order_across_rotated_field_tags() {
        let entity_id = Uuid::now_v7();
        let project_id = Uuid::now_v7();
        let node = Uuid::now_v7();
        let t_old = Hlc {
            wall_ms: 100,
            counter: 0,
            node,
        };
        let t_new = Hlc {
            wall_ms: 200,
            counter: 0,
            node,
        };
        let floor = Hlc {
            wall_ms: 300,
            counter: 0,
            node,
        };

        let other_project = Uuid::now_v7();
        let tag_old = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        let tag_new = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
        let tag_foreign = "cccccccccccccccccccccccccccccccc";

        let raw = vec![
            WireOperation::set(
                WireKind::TodoSealed,
                entity_id,
                Some(project_id),
                tag_old,
                json!({"v": "old_key"}),
                t_old,
            ),
            WireOperation::set(
                WireKind::TodoSealed,
                entity_id,
                Some(project_id),
                tag_new,
                json!({"v": "new_key"}),
                t_new,
            ),
            WireOperation::set(
                WireKind::TodoSealed,
                entity_id,
                Some(other_project),
                tag_foreign,
                json!({"v": "other_project"}),
                t_old,
            ),
            WireOperation::set(
                WireKind::TodoSealed,
                entity_id,
                None,
                tag_foreign,
                json!({"v": "personal_dek"}),
                t_old,
            ),
        ];
        let ops = filter_backfill_ops(raw, project_id);
        assert_eq!(
            ops.len(),
            2,
            "foreign-scoped and personal rows must not leak into backfill"
        );
        let mut floors = HashMap::new();
        floors.insert(("todo.sealed".to_string(), entity_id), floor);

        let rewritten = rewrite_above_floors(&ops, &floors);
        assert_eq!(rewritten.len(), 2);
        let ts_old = rewritten
            .iter()
            .find(|o| matches!(&o.change, Change::Set { field, .. } if field.as_str() == tag_old))
            .unwrap()
            .ts;
        let ts_new = rewritten
            .iter()
            .find(|o| matches!(&o.change, Change::Set { field, .. } if field.as_str() == tag_new))
            .unwrap()
            .ts;
        assert!(ts_old > floor);
        assert!(
            ts_new > ts_old,
            "newer rotated field must still outrank older field after backfill"
        );
    }

    #[test]
    fn filter_backfill_keeps_unscoped_project_until_rescoped() {
        let project_id = Uuid::now_v7();
        let node = Uuid::now_v7();
        let ts = Hlc {
            wall_ms: 100,
            counter: 0,
            node,
        };
        let unscoped = vec![WireOperation::set(
            WireKind::TodoProject,
            project_id,
            None,
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            json!({"v": "pre_rescope"}),
            ts,
        )];
        assert_eq!(filter_backfill_ops(unscoped, project_id).len(), 1);

        let rescoped = vec![
            WireOperation::set(
                WireKind::TodoProject,
                project_id,
                None,
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                json!({"v": "personal_dek"}),
                ts,
            ),
            WireOperation::set(
                WireKind::TodoProject,
                project_id,
                Some(project_id),
                "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                json!({"v": "project_key"}),
                Hlc {
                    wall_ms: 101,
                    counter: 0,
                    node,
                },
            ),
        ];
        let filtered = filter_backfill_ops(rescoped, project_id);
        assert_eq!(filtered.len(), 1);
        assert_eq!(filtered[0].scope, Some(project_id));
    }
}
