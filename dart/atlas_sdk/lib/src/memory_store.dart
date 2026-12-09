// The account's entities in memory: the [SyncHost] a headless session syncs, as client-core's
// LocalStore is for the TypeScript SDK.

import 'dart:math';

import 'package:atlas_client/engine.dart';
import 'package:atlas_client/entity.dart';
import 'package:atlas_client/listeners.dart';

final _random = Random.secure();

/// A random (version 4) uuid, the id of a new entity.
String newEntityId() {
  final b = List<int>.generate(16, (_) => _random.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

/// Every entity the session can open, by id. Writes are pushed by the session's next sync.
class MemoryStore with Listeners implements SyncHost {
  final _entities = <String, MappedEntity>{};

  /// The entity [id], or null.
  MappedEntity? get(String id) => _entities[id];

  /// The entities of [kind] (all of them without one), by id.
  Map<String, MappedEntity> all([String? kind]) => {
    for (final e in _entities.entries)
      if (kind == null || e.value.kind == kind) e.key: e.value,
  };

  /// Creates an entity of [kind] with [fields]; returns its id.
  String create(String kind, Map<String, Object?> fields) {
    final id = newEntityId();
    _entities[id] = MappedEntity(kind, Map.of(fields));
    notifyListeners();
    return id;
  }

  /// Sets [fields] of entity [id] (others keep their values; a null clears one).
  void update(String id, Map<String, Object?> fields) {
    final e = _entities[id];
    if (e == null) throw StateError('no entity $id');
    _entities[id] = MappedEntity(e.kind, {...e.fields, ...fields});
    notifyListeners();
  }

  /// Deletes entity [id].
  void delete(String id) {
    if (_entities.remove(id) != null) notifyListeners();
  }

  @override
  Map<String, MappedEntity> entities() => Map.of(_entities);

  @override
  Map<String, Object?> createDefaults(String kind) => const {};

  @override
  bool isMappable(String kind, Map<String, Object?> fields) => true;

  @override
  Map<String, MappedEntity> rebuild(List<MapEntry<String, MappedEntity>> merged) {
    _entities
      ..clear()
      ..addEntries([for (final e in merged) MapEntry(e.key, MappedEntity(e.value.kind, Map.of(e.value.fields)))]);
    notifyListeners();
    return entities();
  }

  @override
  Object? dataOf(Iterable<MapEntry<String, MappedEntity>> merged) => {
    for (final e in merged) e.key: {'kind': e.value.kind, ...e.value.fields},
  };
}
