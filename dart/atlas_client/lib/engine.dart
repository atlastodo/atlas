// The sync engine (spec/sync.md SY-S-*): the account's merged entities (per-field LWW), the
// outbox of ops not yet pushed, the pull cursor, and the loop that ties the app's data (its
// [SyncHost]) to them.
//
// A sync: diff the app's data against the merged state into ops (SY-S-2), push them, pull what
// changed since the cursor (a snapshot the first time), merge, diff again (edits made meanwhile),
// and rebuild the app's data from the merged state when it differs (SY-S-5).

import 'dart:async';
import 'dart:convert';

import 'api.dart';
import 'crypto/bytes.dart';
import 'crypto/field.dart';
import 'crypto/keys.dart';
import 'entity.dart';
import 'hlc.dart';
import 'listeners.dart';
import 'policy.dart';
import 'wire.dart';

/// One entity's merged state: its real kind (null while only a delete of it is known) and fields.
class SyncedEntity {
  SyncedEntity(this.kind);
  String? kind;
  final lww = LwwEntity();

  /// C7: kindless deletes carrying `access` or `scope` that cannot be checked against
  /// `forgedAccess` / `isPersonalOnly` until [kind] resolves.
  final pendingDeletes = <({Hlc ts, String? access, String? scope})>[];

  SyncedEntity _clone() {
    final c = SyncedEntity(kind);
    c.lww.fields.addAll(lww.fields);
    c.lww.deletedAt = lww.deletedAt;
    c.pendingDeletes.addAll(pendingDeletes);
    return c;
  }

  /// [stamp] writes a stamp (SY-S-12: compact, against the state's node table).
  Map<String, Object?> toJson([Object Function(Hlc)? stamp]) {
    final w = stamp ?? (Hlc t) => t.toJson();
    return {
      'k': kind,
      'f': {
        for (final e in lww.fields.entries) e.key: [e.value.value, w(e.value.ts)],
      },
      if (lww.deletedAt != null) 'd': w(lww.deletedAt!),
      if (pendingDeletes.isNotEmpty)
        'pd': [
          for (final d in pendingDeletes) {'ts': w(d.ts), if (d.access != null) 'access': d.access, if (d.scope != null) 'scope': d.scope},
        ],
    };
  }

  static SyncedEntity fromJson(Map j, [Hlc Function(Object?)? stamp]) {
    final r = stamp ?? (Object? o) => Hlc.fromJson(o as Map);
    final e = SyncedEntity(j['k'] as String?);
    for (final f in (j['f'] as Map).entries) {
      final pair = f.value as List;
      e.lww.set(f.key as String, pair[0], r(pair[1]));
    }
    if (j['d'] != null) e.lww.delete(r(j['d']));
    for (final d in (j['pd'] as List? ?? const []).cast<Map>()) {
      e.pendingDeletes.add((ts: r(d['ts']), access: d['access'] as String?, scope: d['scope'] as String?));
    }
    return e;
  }
}

/// SY-S-13: a change the server refused for good, taken out of the queue and undone here.
class RejectedChange {
  RejectedChange({
    required this.opId,
    required this.kind,
    required this.entityId,
    this.field,
    required this.status,
    required this.message,
    required this.atMs,
  });

  final String opId;
  final String kind;
  final String entityId;

  /// The field it set; null for a delete.
  final String? field;

  /// The HTTP status of the refusal (413: too large).
  final int status;

  /// The server's message.
  final String message;
  final int atMs;

  Map<String, Object?> toJson() => {
    'op': opId,
    'kind': kind,
    'entity': entityId,
    if (field != null) 'field': field,
    'status': status,
    'message': message,
    'at': atMs,
  };

  static RejectedChange fromJson(Map j) => RejectedChange(
    opId: j['op'] as String,
    kind: j['kind'] as String,
    entityId: j['entity'] as String,
    field: j['field'] as String?,
    status: (j['status'] as num).toInt(),
    message: j['message'] as String? ?? '',
    atMs: (j['at'] as num).toInt(),
  );
}

/// Everything sync keeps between launches for one account.
class SyncState {
  SyncState({required this.userId, required this.node});
  final String userId;

  /// This device's HLC node: the server's device id.
  final String node;
  final entities = <String, SyncedEntity>{};
  final outbox = <Operation>[];
  int cursor = 0;
  Hlc? clock;

  /// SY-S-11: the server's clock minus this device's, as last measured.
  int clockOffset = 0;

  /// SH-1: wire ops no held key opened yet (a shared project's key on its way); opened once it is.
  final locked = <Map<String, Object?>>[];

  /// SY-S-13: the changes the server refused for good, newest first, at most [maxRejected].
  final rejected = <RejectedChange>[];
  static const maxRejected = 50;

  /// SY-S-14: queued changes dropped since their project was left, until the notice is cleared.
  int leftDiscarded = 0;

  /// SY-S-8 / C11: persisted flag set when the next round must rebuild from a snapshot before
  /// diffing or pushing local edits (410 cursor_expired, refused-op undo, or explicit resync).
  bool resetPending = false;

  /// What the app held at the last diff or rebuild: local edits are the differences from it
  /// (a three-way merge, so a remote change merged but not yet shown is never taken for a revert).
  Map<String, MappedEntity> baseline = {};

  /// SY-S-12: stamps are written `[wall_ms, counter, n]`, `n` indexing one table of HLC nodes
  /// (a node is a 36-character uuid, otherwise repeated in every stamp). Version 1, a map per
  /// stamp, still reads.
  Map<String, Object?> toJson() {
    final nodes = <String, int>{};
    Object stamp(Hlc t) => [t.wallMs, t.counter, nodes.putIfAbsent(t.node, () => nodes.length)];
    final ents = {for (final e in entities.entries) e.key: e.value.toJson(stamp)};
    return {'v': 2, ..._head(), 'nodes': nodes.keys.toList(), 'entities': ents};
  }

  Map<String, Object?> _head() => {
    'userId': userId,
    'node': node,
    'cursor': cursor,
    'clock': clock?.toJson(),
    if (clockOffset != 0) 'clockOffset': clockOffset,
    'baseline': {
      for (final e in baseline.entries) e.key: {'k': e.value.kind, 'f': e.value.fields},
    },
    'outbox': [for (final o in outbox) o.toJson()],
    if (locked.isNotEmpty) 'locked': locked,
    if (rejected.isNotEmpty) 'rejected': [for (final r in rejected) r.toJson()],
    if (leftDiscarded != 0) 'leftDiscarded': leftDiscarded,
    if (resetPending) 'resetPending': true,
  };

  static SyncState fromJson(Map j) {
    final s = SyncState(userId: j['userId'] as String, node: j['node'] as String)
      ..cursor = j['cursor'] as int? ?? 0
      ..clock = j['clock'] == null ? null : Hlc.fromJson(j['clock'] as Map)
      ..clockOffset = (j['clockOffset'] as num?)?.toInt() ?? 0
      ..resetPending = j['resetPending'] == true
      ..baseline = {
        for (final e in (j['baseline'] as Map? ?? const {}).entries)
          e.key as String: MappedEntity((e.value as Map)['k'] as String, ((e.value as Map)['f'] as Map).cast<String, Object?>()),
      };
    s.outbox.addAll([for (final o in (j['outbox'] as List? ?? const [])) Operation.fromJson(o as Map)]);
    s.locked.addAll([for (final o in (j['locked'] as List? ?? const [])) (o as Map).cast<String, Object?>()]);
    s.rejected.addAll([for (final r in (j['rejected'] as List? ?? const [])) RejectedChange.fromJson(r as Map)]);
    s.leftDiscarded = (j['leftDiscarded'] as num?)?.toInt() ?? 0;
    final nodes = [for (final n in (j['nodes'] as List? ?? const [])) n as String];
    Hlc stamp(Object? o) =>
        o is List ? Hlc((o[0] as num).toInt(), (o[1] as num).toInt(), nodes[(o[2] as num).toInt()]) : Hlc.fromJson(o as Map);
    for (final e in (j['entities'] as Map? ?? const {}).entries) {
      s.entities[e.key as String] = SyncedEntity.fromJson(e.value as Map, stamp);
    }
    return s;
  }
}

enum SyncPhase { idle, syncing, offline, error }

/// The app's side of sync: its data as entities, and that data rebuilt from the merged state.
abstract interface class SyncHost {
  /// The app's data now, by entity id.
  Map<String, MappedEntity> entities();

  /// The fields an entity of [kind] is created with besides those the app set.
  Map<String, Object?> createDefaults(String kind);

  /// Whether the app holds an entity of [kind] with [fields] (others stay in the merged state).
  bool isMappable(String kind, Map<String, Object?> fields);

  /// Rebuilds the app's data from [merged] (each entity [isMappable]) where it differs, and
  /// returns the entities the app holds afterwards: the baseline the next diff runs against.
  Map<String, MappedEntity> rebuild(List<MapEntry<String, MappedEntity>> merged);

  /// The app's data as [merged] shows it, for tests and debugging.
  Object? dataOf(Iterable<MapEntry<String, MappedEntity>> merged);
}

/// Drives sync for one signed-in account.
class SyncEngine with Listeners {
  SyncEngine({
    required this.host,
    required this.api,
    required this.keyring,
    required this.state,
    this.save,
    FieldPolicy? policy,
    int Function()? clockMs,
  }) : policy = policy ?? FieldPolicy(),
       _clockMs = clockMs ?? (() => DateTime.now().millisecondsSinceEpoch) {
    _clock = HlcClock(state.node);
    if (state.clock != null) _clock.rewind(state.clock!);
    codec = WireCodec(this.policy);
  }

  final SyncHost host;
  final AtlasApi api;
  final Keyring keyring;
  final SyncState state;
  final FieldPolicy policy;

  /// Persists [state] (called after each change to it).
  final Future<void> Function(SyncState state)? save;
  final int Function() _clockMs;
  late final WireCodec codec;
  late final HlcClock _clock;

  /// Runs first in each round (AT-2: attachments upload, so their metadata goes out in it).
  Future<void> Function()? beforeRound;

  SyncPhase phase = SyncPhase.idle;
  Object? lastError;

  /// Whether this round moves data: true (with a notify) once ops go out in a push or pulled ops
  /// change what this device holds; false again when the round ends. A round that only checks
  /// leaves it false. See docs/architecture.md (Client sync round ordering).
  bool transferring = false;

  void _transfer() {
    if (transferring) return;
    transferring = true;
    notifyListeners();
  }

  DateTime? lastSynced;

  /// Values no held key opened (shared projects whose key has not arrived).
  int get locked => state.locked.length;

  /// SH-1: runs in each round before the local diff and again after a pull that changed project
  /// membership: fetches and opens the project keys (true when it added any).
  Future<bool> Function()? hydrateKeys;

  void _keepLocked(DecodeReport report) {
    final have = {for (final o in state.locked) o['id']};
    state.locked.addAll(report.locked.where((o) => !have.contains(o['id'])));
  }

  /// SH-1: opens the kept values a newly held key opens; true when any of them won.
  Future<bool> reviveLocked() async {
    if (state.locked.isEmpty) return false;
    final ops = [...state.locked];
    state.locked.clear();
    final report = DecodeReport();
    final changed = _apply(
      await codec.decode(ops, keyring, kindOf: (id) => state.entities[id]?.kind, report: report, legacyOpen: legacyOpen),
    );
    _keepLocked(report);
    return changed;
  }

  // ─── SH-2: the key-trust state (atlas-todo's `…e2ee` preference) ──────────────────────────

  /// Its fields as merged.
  Map<String, Object?> get trustFields => state.entities[keyTrustId]?.lww.visible ?? const {};

  /// Records one fact; each is its own field, so devices recording different facts never clash.
  void writeTrust(String field, Object? value) {
    if (jsonEqual(trustFields[field], value)) return;
    final ent = state.entities[keyTrustId] ??= SyncedEntity('preference');
    final op = Operation.set(id: _uuid(), entity: 'preference', entityId: keyTrustId, field: field, value: value, ts: _tick());
    ent.lww.set(field, value, op.ts);
    state.outbox.add(op);
  }

  // ─── SH-3: rescoping ─────────────────────────────────────────────────────────────────────

  String _scopeOf(String kind, String id) => policy.resolveScope(
    kind,
    id,
    rawField: (k, id, f) => state.entities[id]?.lww.fields[f]?.value,
    exists: (k, id) => state.entities.containsKey(id),
  );

  /// Re-writes [id]'s readable fields, sealed with the key of the scope it has now. With
  /// [freshClock] false (first-time share), stamps at `successorHlc` so concurrent offline edits
  /// still win; with [freshClock] true (moving across scopes), stamps from the current clock so
  /// the moved entity beats any older revocation tombstone a collaborator holds from a project
  /// they previously left. Skips what someone else wrote.
  int _rewrite(String id, {Set<String> skipFields = const {}, bool freshClock = false}) {
    final e = state.entities[id];
    final kind = e?.kind;
    if (e == null || kind == null || e.lww.deleted) return 0;
    final actor = policy.actorFieldOf(kind);
    final userId = state.userId;
    if (actor != null && e.lww.visible[actor] != null && e.lww.visible[actor] != userId) return 0;
    var n = 0;
    final deleted = e.lww.deletedAt;
    for (final f in [...e.lww.fields.entries]) {
      if (deleted != null && !(f.value.ts > deleted)) continue;
      if (skipFields.contains(f.key) || FieldEnvelope.tryParse(f.value.value) != null) continue;
      final ts = freshClock ? _tick() : successorHlc(f.value.ts);
      e.lww.set(f.key, f.value.value, ts);
      state.outbox.add(Operation.set(id: _uuid(), entity: kind, entityId: id, field: f.key, value: f.value.value, ts: ts));
      n++;
    }
    return n;
  }

  /// SH-3: on first share, everything in [projectId] goes under the project key.
  int rescopeProject(String projectId) {
    var n = 0;
    for (final e in [...state.entities.entries]) {
      final kind = e.value.kind;
      if (kind == null || kind == 'project_member' || e.key == keyTrustId) continue;
      if (_scopeOf(kind, e.key) == 'project:$projectId') n += _rewrite(e.key);
    }
    return n;
  }

  /// SH-3: after [id] moved scope, it and everything taking its scope from it, recursively.
  int _rescopeTree(String id, Set<String> fresh, [int depth = 0]) {
    var n = _rewrite(id, skipFields: fresh, freshClock: true);
    if (depth > 16) return n;
    final kind = state.entities[id]?.kind;
    for (final e in state.entities.entries) {
      final k = e.value.kind;
      final links = k == null ? null : policy.scopeLinksOf(k);
      if (links == null) continue;
      final first = links.where((l) {
        final v = e.value.lww.visible[l.field];
        return v is String && v.isNotEmpty;
      }).firstOrNull;
      if (first != null && first.kind == kind && e.value.lww.visible[first.field] == id) n += _rescopeTree(e.key, const {}, depth + 1);
    }
    return n;
  }

  Future<({SyncPhase phase, Object? error})>? _running;
  Completer<({SyncPhase phase, Object? error})>? _again;

  int get pending => state.outbox.length;

  String _uuid() {
    final b = randomBytes(16);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = bytesToHex(b);
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }

  /// The skew measured by the last `clock_skew` refusal; null once a push goes through.
  int? clockSkewMs;

  int _now() => _clockMs() + state.clockOffset;

  Hlc _tick() {
    final t = _clock.now(_now());
    state.clock = t;
    return t;
  }

  /// The visible fields of each entity the port shows.
  Iterable<MapEntry<String, MappedEntity>> _merged() sync* {
    for (final e in state.entities.entries) {
      final kind = e.value.kind;
      if (kind == null || e.value.lww.deleted) continue;
      yield MapEntry(e.key, MappedEntity(kind, e.value.lww.visible));
    }
  }

  /// SY-S-2: the app's changes since the baseline, as ops into the outbox. Synchronous, so no
  /// edit slips between diffing and rebuilding.
  int diffLocal() {
    final now = host.entities();
    var made = 0;
    // SH-3: entities whose scope link changes, with their scope before.
    final moved = <String, String>{};
    final written = <String, Set<String>>{};
    void emit(Operation op, SyncedEntity ent) {
      op.isDelete ? ent.lww.delete(op.ts) : ent.lww.set(op.field!, op.value, op.ts);
      state.outbox.add(op);
      made++;
    }

    for (final e in now.entries) {
      final id = e.key, kind = e.value.kind;
      final base = state.baseline[id];
      var ent = state.entities[id];
      final creating = base == null && (ent == null || ent.lww.deleted || ent.kind == null);
      final fields = {if (creating) ...host.createDefaults(kind), ...e.value.fields};
      for (final f in fields.entries) {
        final changed = base == null
            ? f.value != null || creating && host.createDefaults(kind).containsKey(f.key)
            : !jsonEqual(base.fields[f.key], f.value);
        if (!changed) continue;
        if (base != null && policy.linkFields.contains(f.key) && !moved.containsKey(id)) moved[id] = _scopeOf(kind, id);
        (written[id] ??= {}).add(f.key);
        ent ??= state.entities[id] = SyncedEntity(kind);
        if (ent.kind == null) {
          ent.kind = kind;
          _drainPendingDeletes(ent);
        }
        emit(Operation.set(id: _uuid(), entity: kind, entityId: id, field: f.key, value: f.value, ts: _tick()), ent);
      }
    }
    for (final id in state.baseline.keys.toSet().difference(now.keys.toSet())) {
      final ent = state.entities[id];
      if (ent == null || ent.kind == null || ent.lww.deleted) continue;
      emit(Operation.delete(id: _uuid(), entity: ent.kind!, entityId: id, ts: _tick()), ent);
    }
    state.baseline = now;
    for (final m in moved.entries) {
      final kind = state.entities[m.key]?.kind;
      if (kind != null && _scopeOf(kind, m.key) != m.value) made += _rescopeTree(m.key, written[m.key] ?? const {});
    }
    return made;
  }

  bool _drainPendingDeletes(SyncedEntity ent) {
    final kind = ent.kind;
    if (kind == null || ent.pendingDeletes.isEmpty) return false;
    var changed = false;
    for (final pd in ent.pendingDeletes) {
      if (!policy.forgedAccess(kind, pd.access) && !(pd.scope != null && policy.isPersonalOnly(kind))) {
        changed |= ent.lww.delete(pd.ts);
      }
    }
    ent.pendingDeletes.clear();
    return changed;
  }

  /// Protocol-7 remote fields that won during [_apply]: (entityId, field) -> (wireScope, ts).
  final _pulledSetWins = <(String, String), (String?, Hlc)>{};

  /// Merges decoded remote ops; true when any won.
  bool _apply(List<Operation> ops, {Map<String, SyncedEntity>? entities, HlcClock? clock, Map<(String, String), (String?, Hlc)>? setWins}) {
    final target = entities ?? state.entities;
    final clk = clock ?? _clock;
    final live = entities == null;
    final wins = setWins ?? (live ? _pulledSetWins : null);
    var changed = false;
    for (final op in ops) {
      clk.update(op.ts, _now());
      if (live) state.clock = clk.current;
      final kind = policy.isSealedWireKind(op.entity) ? null : op.entity;
      final ent = target[op.entityId] ??= SyncedEntity(kind);
      final wasKindless = ent.kind == null;
      if (kind != null) ent.kind ??= kind;
      if (wasKindless && ent.kind != null) changed |= _drainPendingDeletes(ent);
      if (op.isDelete) {
        if (ent.kind != null) {
          if (!policy.forgedAccess(ent.kind!, op.access) && !(op.scope != null && policy.isPersonalOnly(ent.kind!))) {
            changed |= ent.lww.delete(op.ts);
          }
        } else if (op.access == 'contribute' || op.scope != null) {
          ent.pendingDeletes.add((ts: op.ts, access: op.access, scope: op.scope));
        } else {
          changed |= ent.lww.delete(op.ts);
        }
      } else {
        final won = ent.lww.set(op.field!, op.value, op.ts);
        if (won && wins != null && !op.legacy && op.entity != 'project_member') {
          wins[(op.entityId, op.field!)] = (op.scope, op.ts);
        }
        changed |= won;
      }
    }
    return changed;
  }

  String? _myRole(String projectId) {
    for (final e in state.entities.values) {
      if (e.kind != 'project_member' || e.lww.deleted) continue;
      final f = e.lww.visible;
      if (f['project_id'] == projectId && f['user_id'] == state.userId && f['state'] == 'active') {
        return f['role'] as String?;
      }
    }
    return null;
  }

  bool _canWriteProject(String kind, String projectId) {
    final role = _myRole(projectId);
    if (role == 'owner' || role == 'editor') return true;
    if (role == 'commenter' && policy.contributes(kind)) return true;
    return false;
  }

  /// Re-seals any winning remote protocol-7 field whose wire scope no longer matches the entity's
  /// current merged scope (personal→shared, shared→personal, or project A→project B), so every
  /// device and collaborator in the current scope can read it.
  void _resealMismatchedScope() {
    if (_pulledSetWins.isEmpty) return;
    final left = _leftProjects();
    for (final entry in _pulledSetWins.entries) {
      final (id, field) = entry.key;
      final (opScope, opTs) = entry.value;
      final ent = state.entities[id];
      final kind = ent?.kind;
      if (ent == null || kind == null || ent.lww.deleted || kind == 'project_member' || id == keyTrustId) continue;
      final fv = ent.lww.fields[field];
      if (fv == null || fv.ts != opTs) continue;
      if (ent.lww.deletedAt != null && !(fv.ts > ent.lww.deletedAt!)) continue;
      if (FieldEnvelope.tryParse(fv.value) != null) continue;
      final actor = policy.actorFieldOf(kind);
      if (actor != null && ent.lww.visible[actor] != null && ent.lww.visible[actor] != state.userId) continue;
      final scope = _scopeOf(kind, id);
      if (scope == 'unknown') continue;
      String? targetScope;
      if (scope.startsWith('project:')) {
        final pid = scope.substring(8);
        if (left.contains(pid)) continue;
        if (_sharedProject(pid)) {
          if (!_canWriteProject(kind, pid) || keyring.canonicalProjectKey(pid) == null) continue;
          targetScope = pid;
        } else {
          if (state.entities[pid]?.lww.deleted != false) continue;
          targetScope = null;
        }
      } else if (scope == 'personal') {
        targetScope = null;
      } else {
        continue;
      }
      if (opScope == targetScope) continue;
      final ts = targetScope != null ? _tick() : successorHlc(fv.ts);
      ent.lww.set(field, fv.value, ts);
      state.outbox.add(Operation.set(id: _uuid(), entity: kind, entityId: id, field: field, value: fv.value, ts: ts));
    }
    _pulledSetWins.clear();
  }

  /// SY-S-5: rebuilds the app's data from the merged state when what it shows differs.
  void _rebuild() {
    final merged = _merged().where((e) => host.isMappable(e.value.kind, e.value.fields)).toList();
    state.baseline = host.rebuild(merged);
  }

  /// Whether [projectId] has active members (it is shared).
  bool isShared(String projectId) => _sharedProject(projectId);

  bool _sharedProject(String projectId) => state.entities.values.any((e) {
    if (e.kind != 'project_member' || e.lww.deleted) return false;
    final f = e.lww.visible;
    return f['project_id'] == projectId && f['state'] == 'active';
  });

  /// The key an op is sealed with; null defers it (a shared project whose key is not here).
  ScopeKey? _keyFor(Operation op) => keyForEntity(op.entity, op.entityId);

  /// The key an entity of [kind] is sealed with now; null while its scope is unknown or a shared
  /// project's key is missing.
  ScopeKey? keyForEntity(String kind, String id) {
    final scope = policy.resolveScope(
      kind,
      id,
      rawField: (k, id, f) => state.entities[id]?.lww.fields[f]?.value,
      exists: (k, id) => state.entities.containsKey(id),
    );
    if (scope == 'unknown') return null;
    if (scope.startsWith('project:')) {
      final pid = scope.substring(8);
      if (_sharedProject(pid)) {
        final k = keyring.canonicalProjectKey(pid);
        return k == null ? null : ScopeKey(k.key, k.keyId, KeyScope.project(pid));
      }
    }
    return ScopeKey(keyring.dek, dekKeyId, const KeyScope.personal());
  }

  /// The furthest a stamp may run ahead of the server's clock (atlas-server's MAX_FUTURE_SKEW_MS).
  static const maxClockDriftMs = 5 * 60 * 1000;

  /// SY-S-11: pushes the outbox; a `clock_skew` refusal (this clock runs fast) aligns the clock to
  /// the server's, re-stamps the ops it could never take and pushes again, once. Whatever is still
  /// refused stays queued.
  Future<void> _push() async {
    if (_dropLeft() > 0) await save?.call(state);
    for (var retried = false; ; retried = true) {
      try {
        await _pushBatches();
        clockSkewMs = null;
        return;
      } on ApiError catch (e) {
        if (e.status != 400 || e.code != 'clock_skew') rethrow;
        final serverTime = (e.body as Map)['server_time'];
        if (serverTime is! num) return;
        clockSkewMs = state.clockOffset = serverTime.toInt() - _clockMs();
        if (retried || restampAhead(serverTime.toInt()) == 0) return;
        await save?.call(state);
      }
    }
  }

  /// SY-S-11: gives the outbox ops stamped past [serverTimeMs] + [maxClockDriftMs] new stamps from
  /// the corrected clock, in their old order and above every other stamp this device holds, so each
  /// still beats exactly what it beat before; and winds the clock back. The server never took those
  /// ops, so they keep their ids. Returns how many were re-stamped.
  int restampAhead(int serverTimeMs) {
    final limit = serverTimeMs + maxClockDriftMs;
    final ahead = <int>[];
    Hlc? floor;
    void lift(Hlc ts) {
      if (ts.wallMs <= limit && (floor == null || ts > floor!)) floor = ts;
    }

    for (var i = 0; i < state.outbox.length; i++) {
      if (state.outbox[i].ts.wallMs > limit) ahead.add(i);
    }
    for (final e in state.entities.values) {
      for (final f in e.lww.fields.values) {
        lift(f.ts);
      }
      if (e.lww.deletedAt != null) lift(e.lww.deletedAt!);
    }
    for (final op in state.outbox) {
      lift(op.ts);
    }
    if (ahead.isEmpty && _clock.current.wallMs <= limit) return 0;
    _clock.rewind(floor ?? Hlc(0, 0, state.node));
    state.clock = _clock.current;
    if (ahead.isEmpty) return 0;
    ahead.sort((a, b) => state.outbox[a].ts.compareTo(state.outbox[b].ts));
    for (final i in ahead) {
      final old = state.outbox[i];
      final ts = _tick();
      final ent = state.entities[old.entityId];
      if (old.isDelete) {
        state.outbox[i] = Operation.delete(id: old.id, entity: old.entity, entityId: old.entityId, ts: ts);
        if (ent != null && ent.lww.deletedAt == old.ts) ent.lww.deletedAt = ts;
      } else {
        state.outbox[i] = Operation.set(
          id: old.id,
          entity: old.entity,
          entityId: old.entityId,
          field: old.field!,
          value: old.value,
          ts: ts,
        );
        final f = ent?.lww.fields[old.field!];
        if (f != null && f.ts == old.ts) ent!.lww.fields[old.field!] = FieldValue(f.value, ts);
      }
    }
    return ahead.length;
  }

  /// Scope-link chain depth of [kind] (0 for roots like projects/personal kinds, 1 for tasks/sections,
  /// 2 for comments/activities/attachments) so parents always push before scope-linked children.
  int _linkDepth(String kind, [int depth = 0]) {
    if (depth > 8) return depth;
    final links = policy.scopeLinksOf(kind);
    if (links == null || links.isEmpty) return 0;
    var best = 1;
    for (final l in links) {
      if (l.kind != null) {
        final d = 1 + _linkDepth(l.kind!, depth + 1);
        if (d > best) best = d;
      }
    }
    return best;
  }

  /// Whether [kind]/[id] links (directly or transitively) to any entity in [targets].
  bool _linksToAny(String kind, String id, Set<String> targets, [int depth = 0]) {
    if (depth > 8 || targets.isEmpty) return false;
    final links = policy.scopeLinksOf(kind);
    if (links == null) return false;
    final ent = state.entities[id];
    if (ent == null) return false;
    for (final l in links) {
      final target = ent.lww.fields[l.field]?.value;
      if (target is! String || target.isEmpty) continue;
      if (targets.contains(target)) return true;
      if (l.kind != null && _linksToAny(l.kind!, target, targets, depth + 1)) return true;
    }
    return false;
  }

  /// Entity ids refused for good during the current [_pushBatches] pass; child ops linking to
  /// them are deferred until after the undo snapshot so a rejected move cannot leak a child op.
  final _rejectedInPush = <String>{};

  /// The ops that can go out now, sealed, 200 at a time; those whose project key has not arrived
  /// wait in the queue without holding back the rest (SY-S-13). Parents push before scope-linked
  /// children so a refused parent move defers its children until after the undo snapshot.
  Future<void> _pushBatches() async {
    _rejectedInPush.clear();
    final ready = <Operation>[];
    for (final op in [...state.outbox]) {
      if (_keyFor(op) != null) ready.add(op);
    }
    ready.sort((a, b) => _linkDepth(a.entity).compareTo(_linkDepth(b.entity)));
    for (var i = 0; i < ready.length; i += 200) {
      final ops = <Operation>[];
      final wire = <Map<String, Object?>>[];
      for (final op in ready.sublist(i, (i + 200).clamp(0, ready.length))) {
        if (_linksToAny(op.entity, op.entityId, _rejectedInPush)) continue;
        final k = _keyFor(op);
        if (k == null) continue;
        ops.add(op);
        wire.add(await codec.encode(op, k, keyring));
      }
      if (ops.isEmpty) continue;
      await _pushSplit(ops, wire);
      await save?.call(state);
    }
  }

  /// SY-S-13: pushes [ops]; a refusal for good splits them until the refused op stands alone.
  Future<void> _pushSplit(List<Operation> ops, List<Map<String, Object?>> wire) async {
    if (_rejectedInPush.isNotEmpty) {
      final keepOps = <Operation>[];
      final keepWire = <Map<String, Object?>>[];
      for (var i = 0; i < ops.length; i++) {
        if (!_linksToAny(ops[i].entity, ops[i].entityId, _rejectedInPush)) {
          keepOps.add(ops[i]);
          keepWire.add(wire[i]);
        }
      }
      if (keepOps.isEmpty) return;
      ops = keepOps;
      wire = keepWire;
    }
    try {
      _transfer();
      await api.push(wire);
      final sent = ops.toSet();
      state.outbox.removeWhere(sent.contains);
    } on ApiError catch (e) {
      if (!refusedForGood(e)) rethrow;
      if (ops.length == 1) {
        _reject(ops.single, e);
        return;
      }
      final mid = ops.length >> 1;
      await _pushSplit(ops.sublist(0, mid), wire.sublist(0, mid));
      await _pushSplit(ops.sublist(mid), wire.sublist(mid));
    }
  }

  /// SY-S-13: whether [e] refuses the pushed ops themselves, so pushing them again would fail the
  /// same way: not the account as a whole, a busy server or a clock running fast.
  static bool refusedForGood(ApiError e) {
    final error = e.body is Map ? (e.body as Map)['error'] : null;
    return switch (e.status) {
      413 || 422 => true,
      400 => e.code != 'clock_skew',
      403 => e.code == null && error != 'account_scheduled_deletion' && error != 'account_disabled',
      _ => false,
    };
  }

  /// Set when a round took an op out of the queue: the next pull rebuilds without it.
  bool _undo = false;

  void _reject(Operation op, ApiError e) {
    state.outbox.remove(op);
    _rejectedInPush.add(op.entityId);
    _undo = true;
    resetPending = true;
    final project = _projectOf(op.entity, op.entityId);
    if (project != null && _leftProjects().contains(project)) {
      state.leftDiscarded++;
      return;
    }
    // One entry per item and reason: an edit is several ops, refused alike.
    state.rejected.removeWhere((r) => r.entityId == op.entityId && r.status == e.status && r.message == e.message);
    state.rejected.insert(
      0,
      RejectedChange(
        opId: op.id,
        kind: op.entity,
        entityId: op.entityId,
        field: op.field,
        status: e.status,
        message: e.message,
        atMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (state.rejected.length > SyncState.maxRejected) state.rejected.removeRange(SyncState.maxRejected, state.rejected.length);
    atlasLog('sync: the server refused ${op.entity} ${op.entityId} for good (${e.status} ${e.message}); undone here');
  }

  /// SY-U-4: removes one rejected change from the list, or all of them.
  Future<void> dismissRejected([String? opId]) async {
    opId == null ? state.rejected.clear() : state.rejected.removeWhere((r) => r.opId == opId);
    await save?.call(state);
    notifyListeners();
  }

  /// SY-U-6: clears the notice of changes dropped for projects left.
  Future<void> dismissLeftDiscarded() async {
    state.leftDiscarded = 0;
    await save?.call(state);
    notifyListeners();
  }

  /// The shared project whose key seals [kind] entity [id], if any.
  String? _projectOf(String kind, String id) {
    final scope = _scopeOf(kind, id);
    return scope.startsWith('project:') ? scope.substring(8) : null;
  }

  /// This account's memberships: project id → whether it is active.
  /// Reads `user_id` and `project_id` from `lww.fields` (not `visible`) so tombstoned
  /// `project_member` rows written when leaving or being removed still register as left (SY-S-14).
  Map<String, bool> _memberships() {
    final out = <String, bool>{};
    for (final e in state.entities.values) {
      if (e.kind != 'project_member') continue;
      if (e.lww.fields['user_id']?.value != state.userId) continue;
      final pid = e.lww.fields['project_id']?.value;
      if (pid is! String) continue;
      final active = !e.lww.deleted && e.lww.visible['state'] == 'active';
      out[pid] = (out[pid] ?? false) || active;
    }
    return out;
  }

  /// SY-S-14: projects this account was a member of and is no longer. Includes both tombstoned or
  /// inactive `project_member` rows and accepted invites (`accepted:<pid>` in `keyTrustId`) that
  /// no longer have an active membership row (so a 410 snapshot purge or restart never misclassifies
  /// a left shared project as personal).
  Set<String> _leftProjects() {
    final mems = _memberships();
    final left = <String>{
      for (final m in mems.entries)
        if (!m.value) m.key,
    };
    if (state.cursor > 0) {
      for (final e in trustFields.entries) {
        if (e.key.startsWith('accepted:') && e.value == true) {
          final pid = e.key.substring(9);
          if (mems[pid] != true) left.add(pid);
        }
      }
    }
    return left;
  }

  /// Project scope of queued outbox entities remembered across a snapshot reset (`410` or undo),
  /// so offline ops targeting a left project whose keys are no longer held still get dropped by
  /// [_dropLeft] instead of falling back to personal scope.
  final _preResetProjects = <String, String>{};

  /// Whether [kind]/[id] links through a parent entity that was revoked/tombstoned (either empty
  /// or an unmappable tombstoned shell whose only remaining visible fields are offline edits).
  bool _orphanedByTombstone(String kind, String id, [int depth = 0]) {
    if (depth > 8) return false;
    final links = policy.scopeLinksOf(kind);
    if (links == null) return false;
    final ent = state.entities[id];
    if (ent == null) return false;
    for (final l in links) {
      final target = ent.lww.fields[l.field]?.value;
      if (target is! String || target.isEmpty) continue;
      final parent = state.entities[target];
      if (parent != null && parent.lww.deletedAt != null) {
        if (parent.lww.deleted) return true;
        final pk = parent.kind;
        if (pk != null && !host.isMappable(pk, parent.lww.visible)) return true;
      }
      if (l.kind != null && _orphanedByTombstone(l.kind!, target, depth + 1)) return true;
      return false;
    }
    return false;
  }

  /// Drops queued child ops whose parent was refused for good in this round and is now absent or
  /// tombstoned after the undo snapshot (e.g. a `created` activity for a 403-rejected new task).
  int _dropRejectedOrphans() {
    if (_rejectedInPush.isEmpty) return 0;
    bool orphaned(String kind, String id, [int depth = 0]) {
      if (depth > 8) return false;
      final links = policy.scopeLinksOf(kind);
      if (links == null) return false;
      final ent = state.entities[id];
      if (ent == null) return false;
      for (final l in links) {
        final target = ent.lww.fields[l.field]?.value;
        if (target is! String || target.isEmpty) continue;
        final parent = state.entities[target];
        if (_rejectedInPush.contains(target) && (parent == null || parent.lww.deleted)) return true;
        if (l.kind != null && orphaned(l.kind!, target, depth + 1)) return true;
      }
      return false;
    }

    final before = state.outbox.length;
    state.outbox.removeWhere((op) => orphaned(op.entity, op.entityId));
    return before - state.outbox.length;
  }

  /// SY-S-14: drops the queued changes to projects this account left (or children whose parent was
  /// revoked/tombstoned); how many.
  int _dropLeft() {
    final left = _leftProjects();
    final before = state.outbox.length;
    state.outbox.removeWhere(
      (op) =>
          left.contains(_projectOf(op.entity, op.entityId)) ||
          left.contains(_preResetProjects[op.entityId]) ||
          _orphanedByTombstone(op.entity, op.entityId),
    );
    final queuedIds = {for (final op in state.outbox) op.entityId};
    _preResetProjects.removeWhere((id, _) => !queuedIds.contains(id));
    final n = before - state.outbox.length;
    if (n > 0) {
      state.leftDiscarded += n;
      _undo = true;
      state.resetPending = true;
    }
    return n;
  }

  /// Removes locked ops that can never become visible or opened: those scoped to a project this
  /// account left/was removed from, or whose entity already holds a tombstone at or above the op.
  void _pruneLocked() {
    if (state.locked.isEmpty) return;
    final left = _leftProjects();
    state.locked.removeWhere((o) {
      final scope = o['scope'];
      if (scope is String && left.contains(scope)) return true;
      final eid = o['entity_id'];
      final tsRaw = o['ts'];
      if (eid is String && tsRaw is Map) {
        final ent = state.entities[eid];
        if (ent != null) {
          final opTs = Hlc.fromJson(tsRaw);
          final del = ent.lww.deletedAt;
          if (del != null && !(opTs > del)) return true;
          for (final pd in ent.pendingDeletes) {
            if (pd.access != 'contribute' && (pd.scope == null || pd.scope == scope) && !(opTs > pd.ts)) {
              return true;
            }
          }
        }
      }
      return false;
    });
  }

  /// SY-U-5: the shared projects this account is an active, non-owner member of whose key has not
  /// reached this device.
  List<String> keylessProjects() {
    final out = <String>[];
    for (final e in state.entities.values) {
      if (e.kind != 'project_member' || e.lww.deleted) continue;
      final f = e.lww.visible;
      final pid = f['project_id'];
      if (f['user_id'] != state.userId || f['state'] != 'active' || f['role'] == 'owner' || pid is! String) continue;
      if (keyring.canonicalProjectKey(pid) == null && !out.contains(pid)) out.add(pid);
    }
    return out..sort();
  }

  /// SY-U-5: leaves [projectId] on the server and drops the changes queued for it.
  Future<void> leaveProject(String projectId) async {
    await api.removeMember(projectId, state.userId);
    state.outbox.removeWhere((op) => _projectOf(op.entity, op.entityId) == projectId);
    await save?.call(state);
    notifyListeners();
  }

  /// SY-S-15: drops the merged state and the cursor, keeps the queue, and runs a round that takes
  /// a fresh snapshot with the queue on top. Throws what kept the round from finishing.
  Future<void> resync() async {
    state.resetPending = true;
    await save?.call(state);
    final r = await _syncOutcome();
    if (r.phase != SyncPhase.idle) {
      throw r.error ?? StateError('sync did not finish');
    }
  }

  /// Set when the server purged ops above the cursor (HTTP 410, socket close 4410): the next round
  /// rebuilds from a snapshot (SY-S-8). Persisted in [SyncState.resetPending].
  bool get resetPending => state.resetPending;
  set resetPending(bool value) => state.resetPending = value;

  Future<bool> _pull() async {
    if (state.resetPending) {
      await _pullSnapshot(reset: true);
      await _pullIncremental();
      return true;
    }
    try {
      var changed = false;
      if (state.cursor == 0) changed |= await _pullSnapshot(reset: false);
      changed |= await _pullIncremental();
      return changed;
    } on ApiError catch (e) {
      if (e.status != 410 || (e.code != null && e.code != 'cursor_expired')) rethrow;
      state.resetPending = true;
      await save?.call(state);
      await _pullSnapshot(reset: true);
      await _pullIncremental();
      return true;
    }
  }

  /// SY-L-1: whether a plaintext value in a protocol 6 row may still be an old client's: until the
  /// account's key-trust state records the migration finished.
  bool get legacyOpen => state.entities[keyTrustId]?.lww.visible['legacy_migrated'] != true;

  /// How often a migration pass that left something runs again.
  static const legacyRetry = Duration(hours: 1);
  bool _legacyDone = false;
  DateTime? _legacyNextAt;

  /// SY-L-2: one pass of the protocol 6 migration (client-core's `migrateLegacy`), when due. Each
  /// legacy entity this device holds is re-encoded from its merged copy (every visible field and
  /// the tombstone with its original stamp, so nothing changes on any device) and pushed, then the
  /// originals are dropped; one a current copy already covers is dropped as it is. Left for later:
  /// what this device lacks or cannot write (another member's activity, a scope without its key).
  /// Never fails the round.
  Future<({int reencoded, int covered, int left})?> migrateLegacy({bool force = false}) async {
    if (!force && (_legacyDone || (_legacyNextAt != null && DateTime.now().isBefore(_legacyNextAt!)))) return null;
    var reencoded = 0, covered = 0, left = 0;
    try {
      String? next;
      do {
        final page = await api.legacyKeys(next: next);
        next = page['next'] as String?;
        final drop = <Map<String, String>>[];
        final pending = <(Map<String, String>, List<Operation>)>[];
        for (final k in (page['entities'] as List? ?? const []).cast<Map>()) {
          final key = {'entity': '${k['entity']}', 'entity_id': '${k['entity_id']}'};
          if (k['covered'] == true) {
            drop.add(key);
            covered++;
            continue;
          }
          // Once the account finished, a legacy value here may be a forgery: leave it.
          final ops = legacyOpen ? _reencode(key['entity']!, key['entity_id']!) : null;
          if (ops == null || ops.isEmpty) {
            left++;
            continue;
          }
          pending.add((key, ops));
        }
        for (var i = 0; i < pending.length; i += 100) {
          final chunk = pending.sublist(i, (i + 100).clamp(0, pending.length));
          final wire = <Map<String, Object?>>[];
          final ok = <Map<String, String>>[];
          for (final (key, ops) in chunk) {
            final k = _keyFor(ops.first);
            if (k == null) {
              left++;
              continue;
            }
            for (final op in ops) {
              wire.add(await codec.encode(op, k, keyring));
            }
            ok.add(key);
          }
          if (wire.isEmpty) continue;
          final res = await api.push(wire);
          final deferred = {...(res['deferred'] as List? ?? const [])};
          for (final key in ok) {
            // An op waiting for its project's key went nowhere: keep the original.
            final ops = chunk.firstWhere((c) => c.$1 == key).$2;
            if (ops.any((o) => deferred.contains(o.id))) {
              left++;
              continue;
            }
            drop.add(key);
            reencoded++;
          }
        }
        if (drop.isNotEmpty) await api.dropLegacy(drop);
      } while (next != null);
      _legacyDone = left == 0;
    } on ApiError catch (e) {
      if (e.status == 404) _legacyDone = true; // a server without the routes has nothing to migrate
    } on Object {
      // Tried again after the retry interval.
    }
    _legacyNextAt = DateTime.now().add(legacyRetry);
    return (reencoded: reencoded, covered: covered, left: left);
  }

  /// The ops re-encoding [kind] entity [id] from the merged copy; null when this device cannot yet.
  List<Operation>? _reencode(String kind, String id) {
    final e = state.entities[id];
    if (e == null || e.kind != kind) return null;
    final actor = policy.actorFieldOf(kind);
    final deleted = e.lww.deletedAt;
    final ops = <Operation>[];
    for (final f in e.lww.fields.entries) {
      if (deleted != null && !(f.value.ts > deleted)) continue;
      if (FieldEnvelope.tryParse(f.value.value) != null) return null; // a value no key opened
      // Another member's entry is theirs to re-write.
      if (f.key == actor && f.value.value != state.userId) return null;
      ops.add(Operation.set(id: _uuid(), entity: kind, entityId: id, field: f.key, value: f.value.value, ts: f.value.ts));
    }
    if (deleted != null) ops.add(Operation.delete(id: _uuid(), entity: kind, entityId: id, ts: deleted));
    return ops;
  }

  /// Stages a full snapshot into fresh maps and swaps into [state] atomically only on completion,
  /// so a failed mid-snapshot pull never wipes local state or locked ops (C11, B14).
  Future<bool> _pullSnapshot({required bool reset}) async {
    final stagedEntities = <String, SyncedEntity>{
      if (!reset)
        for (final e in state.entities.entries) e.key: e.value._clone(),
    };
    final stagedLocked = <Map<String, Object?>>[if (!reset) ...state.locked];
    final stagedWins = <(String, String), (String?, Hlc)>{};
    final stagedClock = HlcClock(state.node);
    if (state.clock != null) stagedClock.rewind(state.clock!);
    if (reset) {
      for (final op in state.outbox) {
        final p = _projectOf(op.entity, op.entityId);
        if (p != null) _preResetProjects[op.entityId] = p;
      }
      for (final op in state.outbox) {
        final ent = stagedEntities[op.entityId] ??= SyncedEntity(op.entity);
        op.isDelete ? ent.lww.delete(op.ts) : ent.lww.set(op.field!, op.value, op.ts);
      }
    }
    var changed = false;
    String? kindOf(String id) => stagedEntities[id]?.kind;
    bool stagedLegacyOpen() => stagedEntities[keyTrustId]?.lww.visible['legacy_migrated'] != true;
    String? next;
    var cursor = 0;
    do {
      final page = await api.snapshot(next: next);
      final report = DecodeReport();
      final decoded = await codec.decode(
        page['operations'] as List,
        keyring,
        kindOf: kindOf,
        report: report,
        legacyOpen: stagedLegacyOpen(),
      );
      changed |= _apply(decoded, entities: stagedEntities, clock: stagedClock, setWins: stagedWins);
      if (changed) _transfer();
      final have = {for (final o in stagedLocked) o['id']};
      stagedLocked.addAll(report.locked.where((o) => !have.contains(o['id'])));
      cursor = page['cursor'] as int? ?? cursor;
      next = page['next'] as String?;
    } while (next != null);
    state.entities
      ..clear()
      ..addAll(stagedEntities);
    state.locked
      ..clear()
      ..addAll(stagedLocked);
    _pulledSetWins.addAll(stagedWins);
    state.cursor = cursor;
    if (state.clock != null || stagedClock.current != Hlc(0, 0, state.node)) {
      _clock.rewind(stagedClock.current);
      state.clock = _clock.current;
    }
    state.resetPending = false;
    await save?.call(state);
    return changed || reset;
  }

  Future<bool> _pullIncremental() async {
    var changed = false;
    String? kindOf(String id) => state.entities[id]?.kind;
    while (true) {
      final page = await api.pull(state.cursor);
      final ops = page['operations'] as List;
      final report = DecodeReport();
      changed |= _apply(await codec.decode(ops, keyring, kindOf: kindOf, report: report, legacyOpen: legacyOpen));
      if (changed) _transfer();
      _keepLocked(report);
      final cursor = page['cursor'] as int;
      final moved = cursor != state.cursor;
      state.cursor = cursor;
      await save?.call(state);
      if (ops.isEmpty || !moved) break;
    }
    return changed;
  }

  /// A round; while one runs, the one queued after it (so what changed meanwhile is in it).
  Future<void> sync() => _syncOutcome().then((_) {});

  Future<({SyncPhase phase, Object? error})> _syncOutcome() {
    if (_running != null) return (_again ??= Completer<({SyncPhase phase, Object? error})>()).future;
    final done = Completer<({SyncPhase phase, Object? error})>();
    _running = done.future;
    _round().then((result) {
      final again = _again;
      _again = null;
      if (again == null) {
        _running = null;
        done.complete(result);
        return;
      }
      // Keep _running pointing at the queued follow-up and start it on the next event-loop turn
      // so awaiters of `done` observe this round's finished `phase` before the next round starts.
      _running = again.future;
      done.complete(result);
      Timer.run(() {
        _running = null;
        again.complete(_syncOutcome());
      });
    });
    return done.future;
  }

  Future<({SyncPhase phase, Object? error})> _round() async {
    phase = SyncPhase.syncing;
    notifyListeners();
    try {
      // SY-S-4 / SY-U-1: diff and persist local edits BEFORE any network call (when not resetting),
      // so offline edits enter the outbox immediately with their original HLC stamps.
      if (!state.resetPending) {
        diffLocal();
        await save?.call(state);
      }
      await beforeRound?.call();
      final initial = state.cursor == 0;
      var revived = false;
      // C5: on initial sync (cursor == 0), pull first so keyTrustId is loaded before opening deliveries.
      if (!initial && !state.resetPending && hydrateKeys != null && await hydrateKeys!()) {
        revived = await reviveLocked();
      }
      final reset = state.resetPending;
      final members = _membersSignature();
      var changed = await _pull() || reset || revived;
      _undo = false; // the pull above rebuilt from a snapshot without previously refused ops
      if (hydrateKeys != null && (initial || reset || _membersSignature() != members)) {
        final hydrated = await hydrateKeys!();
        if (hydrated || initial || reset) changed |= await reviveLocked();
      }
      if (_dropLeft() > 0) {
        // SY-S-14: rebuild without discarded local edits to left projects before pushing.
        await _pull();
        changed = true;
        _undo = false;
      }
      _pruneLocked();
      _resealMismatchedScope();
      diffLocal(); // edits made while the network was busy (or attachments released by beforeRound)
      if (changed) _rebuild();
      await save?.call(state);
      if (state.outbox.isNotEmpty) await _push();
      while (_undo) {
        // SY-S-13 / SY-S-14: an op refused or dropped after the pull is undone now, not a round later.
        _undo = false;
        await _pull();
        if (_dropRejectedOrphans() > 0) {
          state.resetPending = true;
          await _pull();
        }
        diffLocal(); // edits made while the snapshot loaded
        _rebuild();
        await save?.call(state);
        // What the refused op held back goes out now. Each pass that comes back here took at least
        // one op out of the queue, so this ends.
        if (state.outbox.isNotEmpty) await _push();
      }
      if (_dropLeft() > 0) {
        await _pull();
        diffLocal();
        _rebuild();
        await save?.call(state);
      }
      _undo = false;
      _pruneLocked();
      await migrateLegacy();
      phase = SyncPhase.idle;
      lastError = null;
      lastSynced = DateTime.now();
    } on NetworkError catch (e) {
      phase = SyncPhase.offline;
      lastError = e;
    } catch (e, st) {
      phase = SyncPhase.error;
      lastError = e;
      atlasLog('sync failed: $e\n$st');
    }
    transferring = false;
    notifyListeners();
    return (phase: phase, error: lastError);
  }

  String _membersSignature() => [
    for (final e in state.entities.values)
      if (e.kind == 'project_member')
        '${e.lww.visible['project_id']}:${e.lww.visible['user_id']}:${e.lww.visible['state']}:${e.lww.visible['role']}',
  ].join('|');

  /// The app's data as the merged state shows it (for tests and debugging).
  String debugMerged() => jsonEncode(host.dataOf(_merged()));
}
