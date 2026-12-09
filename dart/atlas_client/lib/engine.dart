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

  /// [stamp] writes a stamp (SY-S-12: compact, against the state's node table).
  Map<String, Object?> toJson([Object Function(Hlc)? stamp]) {
    final w = stamp ?? (Hlc t) => t.toJson();
    return {
      'k': kind,
      'f': {
        for (final e in lww.fields.entries) e.key: [e.value.value, w(e.value.ts)],
      },
      if (lww.deletedAt != null) 'd': w(lww.deletedAt!),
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
    return e;
  }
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
  };

  static SyncState fromJson(Map j) {
    final s = SyncState(userId: j['userId'] as String, node: j['node'] as String)
      ..cursor = j['cursor'] as int? ?? 0
      ..clock = j['clock'] == null ? null : Hlc.fromJson(j['clock'] as Map)
      ..clockOffset = (j['clockOffset'] as num?)?.toInt() ?? 0
      ..baseline = {
        for (final e in (j['baseline'] as Map? ?? const {}).entries)
          e.key as String: MappedEntity((e.value as Map)['k'] as String, ((e.value as Map)['f'] as Map).cast<String, Object?>()),
      };
    s.outbox.addAll([for (final o in (j['outbox'] as List? ?? const [])) Operation.fromJson(o as Map)]);
    s.locked.addAll([for (final o in (j['locked'] as List? ?? const [])) (o as Map).cast<String, Object?>()]);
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

  /// Re-writes [id]'s readable fields at the next stamp up (so each beats exactly the value it
  /// repeats), sealed with the key of the scope it has now. Skips what someone else wrote.
  int _rewrite(String id, {Set<String> skipFields = const {}}) {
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
      final ts = successorHlc(f.value.ts);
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
    var n = _rewrite(id, skipFields: fresh);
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

  Future<void>? _running;
  Completer<void>? _again;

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
        ent.kind ??= kind;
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

  /// Merges decoded remote ops; true when any won.
  bool _apply(List<Operation> ops) {
    var changed = false;
    for (final op in ops) {
      _clock.update(op.ts, _now());
      state.clock = _clock.current;
      final kind = op.entity == 'todo.sealed' ? null : op.entity;
      final ent = state.entities[op.entityId] ??= SyncedEntity(kind);
      if (kind != null) ent.kind ??= kind;
      changed |= op.isDelete ? ent.lww.delete(op.ts) : ent.lww.set(op.field!, op.value, op.ts);
    }
    return changed;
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

  /// The key an entity of [kind] is sealed with now; null while a shared project's key is missing.
  ScopeKey? keyForEntity(String kind, String id) {
    final scope = policy.resolveScope(
      kind,
      id,
      rawField: (k, id, f) => state.entities[id]?.lww.fields[f]?.value,
      exists: (k, id) => state.entities.containsKey(id),
    );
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

  Future<void> _pushBatches() async {
    while (state.outbox.isNotEmpty) {
      final batch = state.outbox.take(200).toList();
      final wire = <Map<String, Object?>>[];
      final sent = <Operation>[];
      for (final op in batch) {
        final k = _keyFor(op);
        if (k == null) continue;
        wire.add(await codec.encode(op, k, keyring));
        sent.add(op);
      }
      if (wire.isEmpty) return;
      await api.push(wire);
      state.outbox.removeWhere(sent.contains);
      await save?.call(state);
    }
  }

  /// Set when the server purged ops above the cursor (HTTP 410, socket close 4410): the next round
  /// rebuilds from a snapshot (SY-S-8).
  bool resetPending = false;

  /// SY-S-8: the merged state from a fresh snapshot, with the outbox re-applied on top. Entities the
  /// server purged (a delete this device never received) disappear instead of lingering.
  void _resetEntities() {
    state.entities.clear();
    state.cursor = 0;
    for (final op in state.outbox) {
      final ent = state.entities[op.entityId] ??= SyncedEntity(op.entity);
      op.isDelete ? ent.lww.delete(op.ts) : ent.lww.set(op.field!, op.value, op.ts);
    }
  }

  Future<bool> _pull() async {
    if (resetPending) {
      resetPending = false;
      _resetEntities();
    }
    try {
      return await _pullFrom();
    } on ApiError catch (e) {
      if (e.status != 410 || (e.code != null && e.code != 'cursor_expired')) rethrow;
      _resetEntities();
      await _pullFrom();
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

  Future<bool> _pullFrom() async {
    var changed = false;
    String? kindOf(String id) => state.entities[id]?.kind;
    if (state.cursor == 0) {
      String? next;
      var cursor = 0;
      do {
        final page = await api.snapshot(next: next);
        final report = DecodeReport();
        changed |= _apply(await codec.decode(page['operations'] as List, keyring, kindOf: kindOf, report: report, legacyOpen: legacyOpen));
        _keepLocked(report);
        cursor = page['cursor'] as int? ?? cursor;
        next = page['next'] as String?;
      } while (next != null);
      state.cursor = cursor;
      await save?.call(state);
    }
    while (true) {
      final page = await api.pull(state.cursor);
      final ops = page['operations'] as List;
      final report = DecodeReport();
      changed |= _apply(await codec.decode(ops, keyring, kindOf: kindOf, report: report, legacyOpen: legacyOpen));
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
  Future<void> sync() {
    if (_running != null) return (_again ??= Completer<void>()).future;
    return _running = _round().whenComplete(() {
      _running = null;
      final again = _again;
      _again = null;
      if (again != null) again.complete(sync());
    });
  }

  Future<void> _round() async {
    phase = SyncPhase.syncing;
    notifyListeners();
    try {
      await beforeRound?.call();
      var revived = false;
      if (hydrateKeys != null && await hydrateKeys!()) revived = await reviveLocked();
      diffLocal();
      await save?.call(state);
      await _push();
      final reset = resetPending;
      final members = _membersSignature();
      var changed = await _pull() || reset || revived;
      if (hydrateKeys != null && _membersSignature() != members && await hydrateKeys!()) changed |= await reviveLocked();
      diffLocal(); // edits made while the network was busy
      if (changed) _rebuild();
      await save?.call(state);
      if (state.outbox.isNotEmpty) await _push();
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
    notifyListeners();
  }

  String _membersSignature() => [
    for (final e in state.entities.values)
      if (e.kind == 'project_member')
        '${e.lww.visible['project_id']}:${e.lww.visible['user_id']}:${e.lww.visible['state']}:${e.lww.visible['role']}',
  ].join('|');

  /// The app's data as the merged state shows it (for tests and debugging).
  String debugMerged() => jsonEncode(host.dataOf(_merged()));
}
