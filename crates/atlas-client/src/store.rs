//! The in-memory store (`store.ts`, without persistence): entities are bags of fields resolved by
//! field-level last-writer-wins over HLC stamps, as on the server. Local writes stamp a new HLC and
//! queue an op in the outbox; remote ops merge idempotently.
//!
//! Entities keep the order they first appeared in, and fields the order they were first set, as
//! the TypeScript `Map`s do: lists built from the store come out in the same order on both.
//!
//! What the sync decoder could not attribute to a real kind waits aside (sync protocol 7): a value
//! no key here opened ([`SealedPending`], opened by [`Store::revive_sealed`]) and a tombstone of an
//! entity not seen yet, which the entity takes over when it arrives.

use std::collections::{HashMap, HashSet};

use atlas_core::{Change, Hlc, HlcClock, Operation};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use uuid::Uuid;

use crate::crypto::{is_encrypted_envelope, FieldEnvelope};

/// The server's `MAX_FUTURE_SKEW_MS`: a later stamp would pin the clock.
pub const MAX_CLOCK_DRIFT_MS: u64 = 5 * 60_000;

#[derive(Debug, Clone)]
struct FieldState {
    value: Value,
    ts: Hlc,
    op: Uuid,
}

#[derive(Debug, Clone, Default)]
struct EntityState {
    fields: Vec<(String, FieldState)>,
    deleted: Option<Hlc>,
    deleted_op: Option<Uuid>,
}

impl EntityState {
    fn field(&self, name: &str) -> Option<&FieldState> {
        self.fields.iter().find(|(n, _)| n == name).map(|(_, f)| f)
    }

    fn field_mut(&mut self, name: &str) -> Option<&mut FieldState> {
        self.fields
            .iter_mut()
            .find(|(n, _)| n == name)
            .map(|(_, f)| f)
    }

    fn set_field(&mut self, name: &str, state: FieldState) {
        match self.field_mut(name) {
            Some(f) => *f = state,
            None => self.fields.push((name.to_owned(), state)),
        }
    }

    fn visible(&self, ts: &Hlc) -> bool {
        self.deleted.is_none_or(|d| *ts > d)
    }

    fn visible_fields(&self) -> Map<String, Value> {
        let mut out = Map::new();
        for (name, fs) in &self.fields {
            if self.visible(&fs.ts) {
                out.insert(name.clone(), fs.value.clone());
            }
        }
        out
    }
}

#[derive(Debug, Default)]
struct Kind {
    order: Vec<String>,
    by_id: HashMap<String, EntityState>,
}

/// An entity's id and its visible fields.
#[derive(Debug, Clone)]
pub struct ResolvedEntity {
    pub id: String,
    pub fields: Map<String, Value>,
}

/// A field whose envelope a key here opened (see [`Store::revive_locked`]).
#[derive(Debug, Clone)]
pub struct Opened {
    pub value: Value,
    pub key_id: String,
    pub scope: crate::crypto::KeyScope,
    pub version: u8,
}

#[derive(Debug, Clone)]
pub struct RevivedField {
    pub entity: String,
    pub entity_id: String,
    pub field: String,
    pub ts: Hlc,
    pub opened: Opened,
}

/// A v3 value no key here opened yet, kept where it arrived: its wire kind, entity, tag and scope.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SealedPending {
    pub wire: String,
    pub entity_id: String,
    pub field: String,
    pub scope: Option<String>,
    pub envelope: FieldEnvelope,
    pub ts: Hlc,
    /// Who pushed the op, as the server said: an entry's writer field must name them once opened.
    /// Absent in state saved before it was kept, which then fails that check.
    #[serde(default)]
    pub pushed_by: Option<String>,
    /// The access class the server served the op with (decision 0008).
    #[serde(default)]
    pub access: atlas_core::Access,
}

/// A sealed value opened by [`Store::revive_sealed`]'s callback.
#[derive(Debug, Clone)]
pub struct OpenedSealed {
    pub kind: String,
    pub field: String,
    pub value: Value,
    pub key_id: String,
    pub scope: crate::crypto::KeyScope,
}

/// Outcome of trying to open one [`SealedPending`] entry.
#[derive(Debug, Clone)]
pub enum SealedOutcome {
    /// Decrypted and accepted.
    Opened(OpenedSealed),
    /// Key not held yet (keep for a later revive).
    Keep,
    /// Decrypted and rejected as forged/invalid (drop permanently).
    Drop,
}

/// A delete of an entity whose kind was not known yet, kept until the entity arrives.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingTombstone {
    pub entity_id: String,
    pub ts: Hlc,
    pub op: Uuid,
    /// The access class the server served the delete with (decision 0008).
    #[serde(default)]
    pub access: atlas_core::Access,
}

pub type Clock = Box<dyn Fn() -> u64 + Send>;
pub type IdGen = Box<dyn FnMut() -> Uuid + Send>;

pub struct Store {
    clock: HlcClock,
    wall_clock: Clock,
    clock_offset: i64,
    new_id: IdGen,
    entities: Vec<(String, Kind)>,
    outbox: Vec<Operation>,
    applied: HashSet<Uuid>,
    acknowledged: Option<Hlc>,
    sealed: Vec<SealedPending>,
    pending_tombstones: HashMap<(String, atlas_core::Access), (Hlc, Uuid)>,
}

/// The entity id an op names, as a lowercase UUID string.
pub fn op_entity_id(op: &Operation) -> String {
    op.entity_id.to_string()
}

impl Store {
    /// A store whose ops are stamped by `node` (this client's device id).
    pub fn new(node: Uuid) -> Self {
        Self::with(node, Box::new(now_ms), Box::new(Uuid::new_v4))
    }

    pub fn with(node: Uuid, wall_clock: Clock, new_id: IdGen) -> Self {
        Self {
            clock: HlcClock::new(node),
            wall_clock,
            clock_offset: 0,
            new_id,
            entities: Vec::new(),
            outbox: Vec::new(),
            applied: HashSet::new(),
            acknowledged: None,
            sealed: Vec::new(),
            pending_tombstones: HashMap::new(),
        }
    }

    /// The physical clock the store stamps by, corrected by [`Store::align_clock`].
    pub fn now(&self) -> u64 {
        ((self.wall_clock)() as i64 + self.clock_offset).max(0) as u64
    }

    pub fn new_entity_id(&mut self) -> String {
        (self.new_id)().to_string()
    }

    fn kind(&self, entity: &str) -> Option<&Kind> {
        self.entities
            .iter()
            .find(|(k, _)| *k == entity)
            .map(|(_, v)| v)
    }

    fn kind_mut(&mut self, entity: &str) -> &mut Kind {
        if let Some(i) = self.entities.iter().position(|(k, _)| *k == entity) {
            return &mut self.entities[i].1;
        }
        self.entities.push((entity.to_owned(), Kind::default()));
        &mut self.entities.last_mut().expect("just pushed").1
    }

    fn state(&self, entity: &str, id: &str) -> Option<&EntityState> {
        self.kind(entity)?.by_id.get(id)
    }

    fn state_mut(&mut self, entity: &str, id: &str) -> Option<&mut EntityState> {
        self.entities
            .iter_mut()
            .find(|(k, _)| *k == entity)?
            .1
            .by_id
            .get_mut(id)
    }

    fn observe(&mut self, ts: Hlc) {
        let now = self.now();
        if ts.wall_ms > now + MAX_CLOCK_DRIFT_MS {
            return;
        }
        self.clock.update(ts, now);
    }

    fn note_acknowledged(&mut self, ts: Hlc) {
        if ts.wall_ms > self.now() + MAX_CLOCK_DRIFT_MS {
            return;
        }
        if self.acknowledged.is_none_or(|a| ts > a) {
            self.acknowledged = Some(ts);
        }
    }

    fn make_op(&mut self, entity: &str, id: &str, change: Change, ts: Hlc) -> Operation {
        Operation {
            id: (self.new_id)(),
            entity: entity.to_owned(),
            entity_id: Uuid::parse_str(id).expect("entity ids are UUIDs"),
            change,
            ts,
        }
    }

    pub fn set(
        &mut self,
        entity: impl AsRef<str>,
        id: &str,
        field: &str,
        value: Value,
    ) -> Operation {
        let ts = self.clock.now(self.now());
        let op = self.make_op(
            entity.as_ref(),
            id,
            Change::Set {
                field: field.to_owned(),
                value,
            },
            ts,
        );
        self.merge(&op);
        self.outbox.push(op.clone());
        op
    }

    /// Write `value` at a given stamp; `None` when it does not beat the current value.
    pub fn rewrite_field(
        &mut self,
        entity: impl AsRef<str>,
        id: &str,
        field: &str,
        value: Value,
        ts: Hlc,
    ) -> Option<Operation> {
        let op = self.make_op(
            entity.as_ref(),
            id,
            Change::Set {
                field: field.to_owned(),
                value,
            },
            ts,
        );
        self.observe(ts);
        if !self.merge(&op) {
            return None;
        }
        self.outbox.push(op.clone());
        Some(op)
    }

    /// A tombstone for the entity.
    pub fn remove(&mut self, entity: impl AsRef<str>, id: &str) -> Operation {
        let ts = self.clock.now(self.now());
        let op = self.make_op(entity.as_ref(), id, Change::Delete, ts);
        self.merge(&op);
        self.outbox.push(op.clone());
        op
    }

    /// Merge one remote op; idempotent, queues nothing.
    pub fn apply_remote(&mut self, op: &Operation) -> bool {
        self.apply_remote_batch(std::slice::from_ref(op))
    }

    pub fn apply_remote_batch(&mut self, ops: &[Operation]) -> bool {
        let mut changed = false;
        for op in ops {
            self.observe(op.ts);
            self.note_acknowledged(op.ts);
            changed |= self.merge(op);
        }
        changed
    }

    fn merge(&mut self, op: &Operation) -> bool {
        if !self.applied.insert(op.id) {
            return false;
        }
        let id = op_entity_id(op);
        let mut pending: Option<(Hlc, Uuid)> = None;
        for access in [atlas_core::Access::Edit, atlas_core::Access::Contribute] {
            if let Some((ts, del_op)) = self.pending_tombstones.remove(&(id.clone(), access)) {
                if !crate::apps::forged_access(&op.entity, access)
                    && pending.is_none_or(|(p_ts, _)| ts > p_ts)
                {
                    pending = Some((ts, del_op));
                }
            }
        }
        let kind = self.kind_mut(&op.entity);
        if !kind.by_id.contains_key(&id) {
            kind.order.push(id.clone());
            // A tombstone that arrived before the entity's kind was known is the entity's.
            let state = EntityState {
                deleted: pending.map(|(ts, _)| ts),
                deleted_op: pending.map(|(_, op)| op),
                ..EntityState::default()
            };
            kind.by_id.insert(id.clone(), state);
        } else if let Some((ts, del_op)) = pending {
            let state = kind.by_id.get_mut(&id).expect("exists");
            if state.deleted.is_none_or(|d| ts > d) {
                state.deleted = Some(ts);
                state.deleted_op = Some(del_op);
            }
        }
        let state = kind.by_id.get_mut(&id).expect("just inserted");
        match &op.change {
            Change::Delete => {
                let changed = state.deleted.is_none_or(|d| op.ts > d);
                if changed {
                    state.deleted = Some(op.ts);
                    state.deleted_op = Some(op.id);
                }
                changed
            }
            Change::Set { field, value } => {
                let changed = match state.field(field) {
                    None => true,
                    Some(existing) => {
                        op.ts > existing.ts
                            || (op.ts == existing.ts
                                && is_encrypted_envelope(&existing.value)
                                && !is_encrypted_envelope(value))
                    }
                };
                if changed {
                    state.set_field(
                        field,
                        FieldState {
                            value: value.clone(),
                            ts: op.ts,
                            op: op.id,
                        },
                    );
                }
                changed
            }
        }
    }

    /// The entity's visible fields; `None` when it is unknown or a tombstone hides every field.
    pub fn get(&self, entity: impl AsRef<str>, id: &str) -> Option<Map<String, Value>> {
        let state = self.state(entity.as_ref(), id)?;
        let visible = state.visible_fields();
        if state.deleted.is_some() && visible.is_empty() {
            return None;
        }
        Some(visible)
    }

    pub fn list(&self, entity: impl AsRef<str>) -> Vec<ResolvedEntity> {
        let Some(kind) = self.kind(entity.as_ref()) else {
            return Vec::new();
        };
        kind.order
            .iter()
            .filter_map(|id| {
                let state = &kind.by_id[id];
                let fields = state.visible_fields();
                if state.deleted.is_some() && fields.is_empty() {
                    return None;
                }
                Some(ResolvedEntity {
                    id: id.clone(),
                    fields,
                })
            })
            .collect()
    }

    pub fn is_empty(&self) -> bool {
        self.entities.iter().all(|(_, k)| k.by_id.is_empty())
    }

    /// Whether any op for the entity was merged, tombstoned or not.
    pub fn exists(&self, entity: impl AsRef<str>, id: &str) -> bool {
        self.state(entity.as_ref(), id).is_some()
    }

    /// The winning value of a field, hidden by a tombstone or not.
    pub fn raw_field(&self, entity: impl AsRef<str>, id: &str, field: &str) -> Option<&Value> {
        self.state(entity.as_ref(), id)?
            .field(field)
            .map(|f| &f.value)
    }

    /// The winning value and HLC stamp of a field, hidden by a tombstone or not.
    pub fn raw_field_with_ts(
        &self,
        entity: impl AsRef<str>,
        id: &str,
        field: &str,
    ) -> Option<(&Value, Hlc)> {
        self.state(entity.as_ref(), id)?
            .field(field)
            .map(|f| (&f.value, f.ts))
    }

    /// The stamp of a visible field.
    pub fn field_ts(&self, entity: impl AsRef<str>, id: &str, field: &str) -> Option<Hlc> {
        let state = self.state(entity.as_ref(), id)?;
        let fs = state.field(field)?;
        state.visible(&fs.ts).then_some(fs.ts)
    }

    pub fn visible_field_states(
        &self,
        entity: impl AsRef<str>,
        id: &str,
    ) -> Vec<(String, Value, Hlc)> {
        let Some(state) = self.state(entity.as_ref(), id) else {
            return Vec::new();
        };
        state
            .fields
            .iter()
            .filter(|(_, fs)| state.visible(&fs.ts))
            .map(|(n, fs)| (n.clone(), fs.value.clone(), fs.ts))
            .collect()
    }

    /// Open stored envelopes with `open`, keeping their stamps: nothing is pushed.
    pub fn revive_locked(
        &mut self,
        mut open: impl FnMut(&Store, &str, &str, &str, &Value) -> Option<Opened>,
    ) -> Vec<RevivedField> {
        let mut found = Vec::new();
        for (entity, kind) in &self.entities {
            for id in &kind.order {
                for (field, fs) in &kind.by_id[id].fields {
                    if !is_encrypted_envelope(&fs.value) {
                        continue;
                    }
                    if let Some(opened) = open(self, entity, id, field, &fs.value) {
                        found.push(RevivedField {
                            entity: entity.clone(),
                            entity_id: id.clone(),
                            field: field.clone(),
                            ts: fs.ts,
                            opened,
                        });
                    }
                }
            }
        }
        for r in &found {
            let op_id = (self.new_id)();
            self.applied.insert(op_id);
            let state = self
                .state_mut(&r.entity, &r.entity_id)
                .expect("found above");
            let fs = state.field_mut(&r.field).expect("found above");
            fs.value = r.opened.value.clone();
            fs.op = op_id;
        }
        found
    }

    /// The entity's tombstone stamp, if it has one.
    pub fn tombstone_ts(&self, entity: impl AsRef<str>, id: &str) -> Option<Hlc> {
        self.state(entity.as_ref(), id)?.deleted
    }

    /// The real kind of the entity held by this id.
    pub fn kind_of(&self, id: &str) -> Option<String> {
        self.entities
            .iter()
            .find(|(_, k)| k.by_id.contains_key(id))
            .map(|(e, _)| e.clone())
    }

    /// Keep a delete of an entity whose kind is not known yet, for the entity to take over.
    pub fn add_pending_tombstone(&mut self, tombstone: PendingTombstone) {
        if !self.applied.insert(tombstone.op) {
            return;
        }
        let key = (tombstone.entity_id, tombstone.access);
        let entry = self
            .pending_tombstones
            .entry(key)
            .or_insert((tombstone.ts, tombstone.op));
        if tombstone.ts > entry.0 {
            *entry = (tombstone.ts, tombstone.op);
        }
    }

    /// Tombstones of entities whose kind is not known yet.
    pub fn pending_tombstones(&self) -> Vec<PendingTombstone> {
        self.pending_tombstones
            .iter()
            .map(|((entity_id, access), (ts, op))| PendingTombstone {
                entity_id: entity_id.clone(),
                ts: *ts,
                op: *op,
                access: *access,
            })
            .collect()
    }

    /// Keep a value no key here opened; the newest per wire kind, entity and tag.
    pub fn add_sealed(&mut self, pending: SealedPending) {
        match self.sealed.iter_mut().find(|s| {
            s.wire == pending.wire && s.entity_id == pending.entity_id && s.field == pending.field
        }) {
            Some(s) if s.ts >= pending.ts => {}
            Some(s) => *s = pending,
            None => self.sealed.push(pending),
        }
    }

    /// The values no key here opened yet.
    pub fn sealed(&self) -> &[SealedPending] {
        &self.sealed
    }

    /// Open the values kept sealed with `open`: each becomes its real kind's field at the same
    /// stamp. Nothing is pushed. Returns what opened, with its stamp.
    pub fn revive_sealed(
        &mut self,
        mut open: impl FnMut(&SealedPending) -> Option<OpenedSealed>,
    ) -> Vec<(OpenedSealed, String, Hlc)> {
        self.revive_sealed_checked(|p| match open(p) {
            Some(opened) => SealedOutcome::Opened(opened),
            None => SealedOutcome::Keep,
        })
    }

    /// Open the values kept sealed with `open`, dropping entries rejected as forged/invalid.
    pub fn revive_sealed_checked(
        &mut self,
        mut open: impl FnMut(&SealedPending) -> SealedOutcome,
    ) -> Vec<(OpenedSealed, String, Hlc)> {
        let mut revived = Vec::new();
        let mut kept = Vec::new();
        for pending in std::mem::take(&mut self.sealed) {
            match open(&pending) {
                SealedOutcome::Opened(opened) => {
                    revived.push((opened, pending.entity_id, pending.ts))
                }
                SealedOutcome::Keep => kept.push(pending),
                SealedOutcome::Drop => {}
            }
        }
        self.sealed = kept;
        for (opened, id, ts) in &revived {
            let op = Operation {
                id: (self.new_id)(),
                entity: opened.kind.clone(),
                entity_id: Uuid::parse_str(id).expect("entity ids are UUIDs"),
                change: Change::Set {
                    field: opened.field.clone(),
                    value: opened.value.clone(),
                },
                ts: *ts,
            };
            self.merge(&op);
        }
        revived
    }

    /// Drop the synced state, keeping the outbox, before a rebuild from the snapshot.
    pub fn reset_synced(&mut self) {
        self.entities.clear();
        self.applied.clear();
        self.acknowledged = None;
        self.sealed.clear();
        self.pending_tombstones.clear();
        for op in self.outbox.clone() {
            self.merge(&op);
        }
    }

    /// The ops the current state is built from (each field's winner and each tombstone), with the
    /// values as held here: what rebuilds this state in another store.
    pub fn winning_ops(&self) -> Vec<Operation> {
        let mut out = Vec::new();
        for (entity, kind) in &self.entities {
            for id in &kind.order {
                let state = &kind.by_id[id];
                let Ok(entity_id) = Uuid::parse_str(id) else {
                    continue;
                };
                if let (Some(ts), Some(op)) = (state.deleted, state.deleted_op) {
                    out.push(Operation {
                        id: op,
                        entity: entity.clone(),
                        entity_id,
                        change: Change::Delete,
                        ts,
                    });
                }
                for (field, fs) in &state.fields {
                    out.push(Operation {
                        id: fs.op,
                        entity: entity.clone(),
                        entity_id,
                        change: Change::Set {
                            field: field.clone(),
                            value: fs.value.clone(),
                        },
                        ts: fs.ts,
                    });
                }
            }
        }
        out
    }

    pub fn unsynced_ops(&self) -> Vec<Operation> {
        self.outbox.clone()
    }

    /// The server took these ops.
    pub fn mark_synced(&mut self, ids: &[Uuid]) {
        for id in ids {
            if let Some(i) = self.outbox.iter().position(|o| o.id == *id) {
                let op = self.outbox.remove(i);
                self.note_acknowledged(op.ts);
            }
        }
    }

    /// Take back ops the server refuses for good, so they stop masking the server's values.
    pub fn discard(&mut self, ids: &[Uuid]) {
        for id in ids {
            let Some(i) = self.outbox.iter().position(|o| o.id == *id) else {
                continue;
            };
            let op = self.outbox.remove(i);
            let eid = op_entity_id(&op);
            let Some(state) = self.state_mut(&op.entity, &eid) else {
                continue;
            };
            match &op.change {
                Change::Delete if state.deleted_op == Some(op.id) => {
                    state.deleted = None;
                    state.deleted_op = None;
                }
                Change::Set { field, .. } if state.field(field).is_some_and(|f| f.op == op.id) => {
                    state.fields.retain(|(n, _)| n != field);
                }
                _ => {}
            }
            if state.fields.is_empty() && state.deleted.is_none() {
                let kind = self.kind_mut(&op.entity);
                kind.by_id.remove(&eid);
                kind.order.retain(|x| *x != eid);
            }
        }
    }

    /// Stamp new ops by the server's clock after a fast-clock refusal.
    pub fn align_clock(&mut self, server_time_ms: u64) -> i64 {
        self.clock_offset = server_time_ms as i64 - (self.wall_clock)() as i64;
        self.clock_offset
    }

    /// After a `clock_skew` refusal (and [`Store::align_clock`]): re-stamp the unsynced ops stamped
    /// past `server_time_ms` + [`MAX_CLOCK_DRIFT_MS`], in their old order above every stamp the
    /// server holds that this store has seen, and wind the clock back. Returns how many.
    pub fn restamp_ahead(&mut self, server_time_ms: u64) -> usize {
        let limit = server_time_ms + MAX_CLOCK_DRIFT_MS;
        let mut ahead: Vec<Operation> = Vec::new();
        let mut floor = self.acknowledged;
        for op in &self.outbox {
            if op.ts.wall_ms > limit {
                ahead.push(op.clone());
            } else if floor.is_none_or(|f| op.ts > f) {
                floor = Some(op.ts);
            }
        }
        if ahead.is_empty() && self.clock.last().wall_ms <= limit {
            return 0;
        }
        if floor.is_some_and(|f| f.wall_ms > limit) {
            return 0;
        }
        self.clock.rewind(floor.unwrap_or(Hlc::zero(Uuid::nil())));
        if ahead.is_empty() {
            return 0;
        }
        ahead.sort_by_key(|o| o.ts);
        let now = self.now();
        for old in &ahead {
            let ts = self.clock.now(now);
            if let Some(o) = self.outbox.iter_mut().find(|o| o.id == old.id) {
                o.ts = ts;
            }
            let eid = op_entity_id(old);
            if let Some(state) = self.state_mut(&old.entity, &eid) {
                match &old.change {
                    Change::Delete => {
                        if state.deleted_op == Some(old.id) {
                            state.deleted = Some(ts);
                        }
                    }
                    Change::Set { field, .. } => {
                        if let Some(fs) = state.field_mut(field) {
                            if fs.op == old.id {
                                fs.ts = ts;
                            }
                        }
                    }
                }
            }
        }
        ahead.len()
    }
}

/// Milliseconds since the Unix epoch.
pub fn now_ms() -> u64 {
    #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
    return js_sys::Date::now() as u64;
    #[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests;
