//! Access classes (`docs/decisions/0008-access-classes.md`): which sealed entities are
//! contributions, who first pushed each, and the class every served op carries.
//!
//! The server knows the two classes only. Which kinds are contributions is the app definition's
//! choice, which reaches the server as the class on each op.

use std::collections::HashMap;

use atlas_core::{Access, WireKind, WireOperation};
use sqlx::PgConnection;
use uuid::Uuid;

use crate::error::AppResult;

/// The recorded author of each of `ids` that is a contribution.
pub(super) async fn authors(
    conn: &mut PgConnection,
    ids: &[Uuid],
) -> AppResult<HashMap<Uuid, Uuid>> {
    if ids.is_empty() {
        return Ok(HashMap::new());
    }
    let rows: Vec<(Uuid, Uuid)> =
        sqlx::query_as("SELECT entity_id, author FROM contributions WHERE entity_id = ANY($1)")
            .bind(ids)
            .fetch_all(conn)
            .await?;
    Ok(rows.into_iter().collect())
}

/// Which of `ids` some account other than `caller` already holds as a sealed entity.
pub(super) async fn held_by_others(
    conn: &mut PgConnection,
    caller: Uuid,
    ids: &[Uuid],
) -> AppResult<Vec<Uuid>> {
    if ids.is_empty() {
        return Ok(Vec::new());
    }
    Ok(sqlx::query_scalar(
        "SELECT DISTINCT entity_id FROM entity_scopes
          WHERE entity = 'todo.sealed' AND entity_id = ANY($1) AND user_id <> $2",
    )
    .bind(ids)
    .bind(caller)
    .fetch_all(conn)
    .await?)
}

/// Record `ids` as contributions first pushed by `author`; an existing record stays.
pub(super) async fn pin(conn: &mut PgConnection, author: Uuid, ids: &[Uuid]) -> AppResult<()> {
    if ids.is_empty() {
        return Ok(());
    }
    sqlx::query(
        "INSERT INTO contributions (entity_id, author)
         SELECT id, $1 FROM UNNEST($2::uuid[]) AS t(id)
         ON CONFLICT (entity_id) DO NOTHING",
    )
    .bind(author)
    .bind(ids)
    .execute(conn)
    .await?;
    Ok(())
}

/// Give every sealed op the class its entity has on record, whatever its pusher claimed.
pub(super) async fn stamp(conn: &mut PgConnection, ops: &mut [WireOperation]) -> AppResult<()> {
    let mut ids: Vec<Uuid> = ops
        .iter()
        .filter(|op| op.entity == WireKind::TodoSealed)
        .map(|op| op.entity_id)
        .collect();
    ids.sort_unstable();
    ids.dedup();
    let pinned = authors(conn, &ids).await?;
    for op in ops.iter_mut() {
        op.access = if op.entity == WireKind::TodoSealed && pinned.contains_key(&op.entity_id) {
            Access::Contribute
        } else {
            Access::Edit
        };
    }
    Ok(())
}
