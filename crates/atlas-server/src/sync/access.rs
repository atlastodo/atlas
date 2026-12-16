//! Access classes (`docs/decisions/0008-access-classes.md`): which sealed entities are
//! contributions, who first pushed each, and the class every served op carries.
//!
//! The server knows the two classes only. Which kinds are contributions is the app definition's
//! choice, which reaches the server as the class on each op.

use std::collections::{HashMap, HashSet};

use atlas_core::{Access, WireKind, WireOperation};
use sqlx::PgConnection;
use uuid::Uuid;

use crate::error::AppResult;

/// Where a contribution's record lives: its project, or for the author's own data the author.
/// Project and account ids are both v4/v7 UUIDs, so the two never meet.
pub(super) fn scope_key(scope: Option<Uuid>, author: Uuid) -> Uuid {
    scope.unwrap_or(author)
}

/// The recorded author of each of `ids` that is a contribution, by entity and scope key (`None`
/// when the original author's account was purged).
pub(super) async fn authors(
    conn: &mut PgConnection,
    ids: &[Uuid],
) -> AppResult<HashMap<(Uuid, Uuid), Option<Uuid>>> {
    if ids.is_empty() {
        return Ok(HashMap::new());
    }
    let rows: Vec<(Uuid, Uuid, Option<Uuid>)> = sqlx::query_as(
        "SELECT entity_id, COALESCE(scope, author), author FROM contributions
          WHERE entity_id = ANY($1) AND COALESCE(scope, author) IS NOT NULL",
    )
    .bind(ids)
    .fetch_all(conn)
    .await?;
    Ok(rows
        .into_iter()
        .map(|(id, key, a)| ((id, key), a))
        .collect())
}

/// Which of `ids` some account other than `caller` already holds in a project as a sealed entity
/// or as an unmigrated protocol-6 `edit`-class entity (`task`, `section`, `attachment`, `project`).
/// Legacy `comment`/`activity` rows are excluded so commenters can still migrate their own
/// contributions.
pub(super) async fn held_by_others(
    conn: &mut PgConnection,
    caller: Uuid,
    ids: &[Uuid],
) -> AppResult<HashSet<(Uuid, Uuid)>> {
    if ids.is_empty() {
        return Ok(HashSet::new());
    }
    let rows: Vec<(Uuid, Uuid)> = sqlx::query_as(
        "SELECT DISTINCT entity_id, scope FROM entity_scopes
          WHERE entity = 'todo.sealed' AND entity_id = ANY($1) AND user_id <> $2
            AND scope IS NOT NULL
         UNION
         SELECT DISTINCT f.entity_id,
                CASE WHEN (f.value #>> '{}') ~* '^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$'
                     THEN (f.value #>> '{}')::uuid END AS scope
           FROM entity_fields f
          WHERE f.entity IN ('task', 'section')
            AND f.field = 'project_id'
            AND f.entity_id = ANY($1)
            AND f.user_id <> $2
            AND (f.value #>> '{}') ~* '^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$'
         UNION
         SELECT DISTINCT f.entity_id,
                CASE WHEN (tp.value #>> '{}') ~* '^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$'
                     THEN (tp.value #>> '{}')::uuid END AS scope
           FROM entity_fields f
           JOIN entity_fields tp
             ON tp.user_id = f.user_id AND tp.entity = 'task' AND tp.field = 'project_id'
            AND tp.entity_id = CASE WHEN (f.value #>> '{}') ~* '^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$'
                                    THEN (f.value #>> '{}')::uuid END
          WHERE f.entity = 'attachment'
            AND f.field = 'task_id'
            AND f.entity_id = ANY($1)
            AND f.user_id <> $2
            AND (tp.value #>> '{}') ~* '^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$'
         UNION
         SELECT DISTINCT f.entity_id, f.entity_id AS scope
           FROM entity_fields f
          WHERE f.entity = 'project'
            AND f.entity_id = ANY($1)
            AND f.user_id <> $2",
    )
    .bind(ids)
    .bind(caller)
    .fetch_all(conn)
    .await?;
    Ok(rows.into_iter().collect())
}

/// Record each `(entity, scope)` as a contribution first pushed there by `author`; an existing
/// record stays.
pub(super) async fn pin(
    conn: &mut PgConnection,
    author: Uuid,
    entries: &[(Uuid, Option<Uuid>)],
) -> AppResult<()> {
    if entries.is_empty() {
        return Ok(());
    }
    let ids: Vec<Uuid> = entries.iter().map(|e| e.0).collect();
    let scopes: Vec<Option<Uuid>> = entries.iter().map(|e| e.1).collect();
    sqlx::query(
        "INSERT INTO contributions (entity_id, scope, author)
         SELECT id, scope, $1 FROM UNNEST($2::uuid[], $3::uuid[]) AS t(id, scope)
         ON CONFLICT (entity_id, (COALESCE(scope, author))) DO NOTHING",
    )
    .bind(author)
    .bind(&ids)
    .bind(&scopes)
    .execute(conn)
    .await?;
    Ok(())
}

/// A move `caller` made of `entity_id` from `old` to `new`: its record, if any, follows it (into
/// the caller's own data it becomes theirs), unless the new scope has one already.
pub(super) async fn follow_move(
    conn: &mut PgConnection,
    caller: Uuid,
    entity_id: Uuid,
    old: Option<Uuid>,
    new: Option<Uuid>,
) -> AppResult<()> {
    sqlx::query(
        "UPDATE contributions c SET scope = $3, author = CASE WHEN $3 IS NULL THEN $4 ELSE c.author END
          WHERE c.entity_id = $1 AND COALESCE(c.scope, c.author) = $2
            AND NOT EXISTS (SELECT 1 FROM contributions d
                             WHERE d.entity_id = $1 AND COALESCE(d.scope, d.author) = $5)",
    )
    .bind(entity_id)
    .bind(scope_key(old, caller))
    .bind(new)
    .bind(caller)
    .bind(scope_key(new, caller))
    .execute(conn)
    .await?;
    Ok(())
}

/// Give every sealed op served to `user` the class its entity has on record in the scope `user`
/// holds it in, whatever its pusher claimed.
pub(super) async fn stamp(
    conn: &mut PgConnection,
    user: Uuid,
    ops: &mut [WireOperation],
) -> AppResult<()> {
    let mut ids: Vec<Uuid> = ops
        .iter()
        .filter(|op| op.entity == WireKind::TodoSealed)
        .map(|op| op.entity_id)
        .collect();
    ids.sort_unstable();
    ids.dedup();
    let pinned: HashSet<Uuid> = if ids.is_empty() {
        HashSet::new()
    } else {
        sqlx::query_scalar(
            "SELECT c.entity_id FROM contributions c
               JOIN entity_scopes es
                 ON es.user_id = $1 AND es.entity = 'todo.sealed' AND es.entity_id = c.entity_id
              WHERE c.entity_id = ANY($2)
                AND COALESCE(c.scope, c.author) = COALESCE(es.scope, $1)",
        )
        .bind(user)
        .bind(&ids)
        .fetch_all(conn)
        .await?
        .into_iter()
        .collect()
    };
    for op in ops.iter_mut() {
        op.access = if op.entity == WireKind::TodoSealed && pinned.contains(&op.entity_id) {
            Access::Contribute
        } else {
            Access::Edit
        };
    }
    Ok(())
}
