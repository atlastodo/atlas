// The sync wire format, protocol 7 (spec/sync.md SY-W-*), after client-core's wire.ts and the
// Keyring of keyring.ts.
//
// On the wire an op names a wire kind (`todo.sealed`, …) instead of its real kind, the scope whose
// key encrypted it (a project id, or null for the account's own key), and a field that is an opaque
// per-entity tag unless the manifest makes it public. The real kind and field travel inside the
// value's v3 envelope. Rows written before protocol 7 (real kind names on the wire) are not read
// by this client yet (spec/MISSING.md).

import 'dart:typed_data';

import 'crypto/field.dart';
import 'crypto/keys.dart';
import 'crypto/primitives.dart';
import 'hlc.dart';
import 'policy.dart';

/// One change to one entity: a field set, or the entity deleted.
class Operation {
  const Operation.set({
    required this.id,
    required this.entity,
    required this.entityId,
    required String this.field,
    required this.value,
    required this.ts,
    this.scope,
    this.legacy = false,
  }) : isDelete = false,
       access = null;
  const Operation.delete({required this.id, required this.entity, required this.entityId, required this.ts, this.access, this.scope})
    : isDelete = true,
      field = null,
      value = null,
      legacy = false;

  final String id;
  final String entity; // the real kind (or wire kind for an unresolved kindless delete)
  final String entityId;
  final String? field;
  final Object? value;
  final Hlc ts;
  final bool isDelete;
  final String? access;
  final String? scope;
  final bool legacy;

  Map<String, Object?> toJson() => {
    'id': id,
    'entity': entity,
    'entity_id': entityId,
    'op': isDelete ? 'delete' : 'set',
    if (!isDelete) 'field': field,
    if (!isDelete) 'value': value,
    'ts': ts.toJson(),
  };

  factory Operation.fromJson(Map j) {
    final ts = Hlc.fromJson(j['ts'] as Map);
    return j['op'] == 'delete'
        ? Operation.delete(id: j['id'] as String, entity: j['entity'] as String, entityId: j['entity_id'] as String, ts: ts)
        : Operation.set(
            id: j['id'] as String,
            entity: j['entity'] as String,
            entityId: j['entity_id'] as String,
            field: j['field'] as String,
            value: j['value'],
            ts: ts,
          );
  }
}

/// The account's keys for the session: the DEK (the todo app key) and the project keys it holds.
/// Kept in memory only.
class Keyring {
  Keyring({required Uint8List dek, this.privateKey, this.publicKey, this.signingKey}) : _dek = dek {
    if (dek.length != 32) throw ArgumentError('DEK must be 32 bytes');
  }

  final Uint8List _dek;
  final Uint8List? privateKey;
  final String? publicKey;
  final Uint8List? signingKey;
  final _projectKeys = <String, Map<String, Uint8List>>{};
  final _canonical = <String, String>{};
  final _tagKeys = Expando<Uint8List>();

  Uint8List get dek => _dek;

  void addProjectKey(String projectId, String keyId, Uint8List pek) => (_projectKeys[projectId] ??= {})[keyId] = pek;
  void setCanonical(String projectId, String keyId) => _canonical[projectId] = keyId;
  String? canonicalKeyId(String projectId) => _canonical[projectId];
  Uint8List? projectKey(String projectId, String keyId) => _projectKeys[projectId]?[keyId];

  /// Every held project key, as (project, key id, key).
  Iterable<(String, String, Uint8List)> get projectKeys sync* {
    for (final p in _projectKeys.entries) {
      for (final k in p.value.entries) {
        yield (p.key, k.key, k.value);
      }
    }
  }

  /// The key new content of [projectId] is written with, when held.
  ({Uint8List key, String keyId})? canonicalProjectKey(String projectId) {
    final keys = _projectKeys[projectId];
    if (keys == null || keys.isEmpty) return null;
    final id = _canonical[projectId] ?? keys.keys.first;
    final key = keys[id];
    return key == null ? null : (key: key, keyId: id);
  }

  Uint8List tagKeyOf(Uint8List key) => _tagKeys[key] ??= fieldTagKey(key);
}

/// The key a scope encrypts with.
class ScopeKey {
  const ScopeKey(this.key, this.keyId, this.scope);
  final Uint8List key;
  final String keyId;
  final KeyScope scope;
}

class WireCodec {
  WireCodec(this.policy);
  final FieldPolicy policy;

  /// The wire name of [field] of a [kind] entity under [key]: its tag, or the field when public.
  String wireFieldOf(Keyring ring, Uint8List key, String kind, String entityId, String field) =>
      policy.isPublicField(kind, field) ? field : fieldTag(ring.tagKeyOf(key), entityId, kind, field);

  /// [op] as the server takes it, sealed with [k], the key of its scope.
  Future<Map<String, Object?>> encode(Operation op, ScopeKey k, Keyring ring) async {
    final wire = policy.wireKindOf(op.entity);
    if (wire == null || wire == 'project_member') throw ArgumentError('cannot push ${op.entity} ops');
    final base = <String, Object?>{
      'id': op.id,
      'entity': wire,
      'entity_id': op.entityId,
      'scope': k.scope.projectId,
      'ts': op.ts.toJson(),
      if (policy.contributes(op.entity)) 'access': 'contribute',
    };
    if (op.isDelete) return {...base, 'op': 'delete'};
    final field = wireFieldOf(ring, k.key, op.entity, op.entityId, op.field!);
    final value = policy.shouldEncrypt(op.entity, op.field!)
        ? (await sealField(
            k.key,
            k.keyId,
            k.scope,
            WireLocation(entity: wire, entityId: op.entityId, field: field),
            SealedField(kind: op.entity, field: op.field!, value: op.value),
          )).toJson()
        : op.value;
    return {...base, 'op': 'set', 'field': field, 'value': value};
  }

  List<ScopeKey> _keysFor(Keyring ring, String? scope, String kid) {
    if (scope == null) return kid == dekKeyId ? [ScopeKey(ring.dek, dekKeyId, const KeyScope.personal())] : const [];
    final key = ring.projectKey(scope, kid);
    return key == null ? const [] : [ScopeKey(key, kid, KeyScope.project(scope))];
  }

  /// Decodes one page of wire ops. Returns the ops it could open and counts the rest in [report]:
  /// values no held key opens (`locked`, kept so a later key can open them), malformed or forged
  /// values (`dropped`), and protocol 6 rows (`legacy`).
  ///
  /// SY-L-1: a protocol 6 row (its real kind on the wire, links in plaintext, values in version 1
  /// or 2 envelopes) is opened by the old rules. A plaintext value in a field that row kind
  /// encrypted is taken only while [legacyOpen] (the account has not finished the migration, and
  /// this page does not say it has): after that it can only be a forgery.
  Future<List<Operation>> decode(
    List wireOps,
    Keyring ring, {
    String? Function(String entityId)? kindOf,
    DecodeReport? report,
    bool legacyOpen = true,
  }) async {
    final out = <Operation?>[];
    final pageKinds = <String, String>{};
    final pendingDeletes = <(int, Object?, String?)>[];
    final legacyRows = <(int, Map)>[];
    for (final w in wireOps.cast<Map>()) {
      final ts = Hlc.fromJson(w['ts'] as Map);
      final id = w['id'] as String, entityId = w['entity_id'] as String, wire = w['entity'] as String;
      final isTrust = entityId.toLowerCase() == keyTrustId;
      // C4: no device deletes the key-trust state; a delete carries no envelope the server could not forge.
      if (w['op'] == 'delete' && isTrust) {
        report?.dropped++;
        continue;
      }
      if (wire == 'project_member') {
        pageKinds[entityId] = wire;
        out.add(
          w['op'] == 'delete'
              ? Operation.delete(id: id, entity: wire, entityId: entityId, ts: ts)
              : Operation.set(id: id, entity: wire, entityId: entityId, field: w['field'] as String, value: w['value'], ts: ts),
        );
        continue;
      }
      if (policy.isLegacyWireKind(wire)) {
        report?.legacy++;
        pageKinds[entityId] = wire;
        legacyRows.add((out.length, w));
        out.add(null);
        continue;
      }
      if (policy.kindsOfWire(wire).isEmpty) {
        report?.legacy++;
        continue;
      }
      final scope = w['scope'] as String?;
      if (isTrust && scope != null) {
        // C4: key-trust state is personal-only (DEK); refuse ops sealed under a project key.
        report?.dropped++;
        continue;
      }
      if (w['op'] == 'delete') {
        final kind = policy.realKindOf(wire) ?? kindOf?.call(entityId);
        if (kind != null && (policy.forgedAccess(kind, w['access']) || (scope != null && policy.isPersonalOnly(kind)))) {
          report?.dropped++;
          continue;
        }
        out.add(
          Operation.delete(
            id: id,
            entity: kind ?? wire,
            entityId: entityId,
            ts: ts,
            access: kind == null ? w['access'] as String? : null,
            scope: kind == null ? scope : null,
          ),
        );
        if (kind == null) pendingDeletes.add((out.length - 1, w['access'], scope));
        continue;
      }
      final field = w['field'] as String;
      final publicKind = policy.kindsOfWire(wire).any((k) => policy.isPublicField(k, field)) ? policy.realKindOf(wire, field) : null;
      if (publicKind != null && !policy.shouldEncrypt(publicKind, field)) {
        if (isTrust || policy.forgedAccess(publicKind, w['access']) || (scope != null && policy.isPersonalOnly(publicKind))) {
          report?.dropped++;
          continue;
        }
        pageKinds[entityId] = publicKind;
        out.add(Operation.set(id: id, entity: publicKind, entityId: entityId, field: field, value: w['value'], ts: ts, scope: scope));
        continue;
      }
      final env = FieldEnvelope.tryParse(w['value']);
      if (env == null || env.version != 3) {
        report?.dropped++;
        continue;
      }
      if (isTrust && (scope != null || env.kid != dekKeyId)) {
        report?.dropped++;
        continue;
      }
      final keys = _keysFor(ring, scope, env.kid!);
      if (keys.isEmpty) {
        if (scope == null) {
          report?.dropped++;
        } else {
          report?.locked.add(Map<String, Object?>.from(w));
        }
        continue;
      }
      SealedField? opened;
      for (final k in keys) {
        try {
          final s = await openSealedField(k.key, k.scope, WireLocation(entity: wire, entityId: entityId, field: field), env);
          // The plaintext must name a kind of this wire kind, and the wire field must be its tag.
          if (policy.wireKindOf(s.kind) == wire && wireFieldOf(ring, k.key, s.kind, entityId, s.field) == field) opened = s;
        } on CryptoFailure {
          // Not bound to this key, scope and place.
        }
        break;
      }
      if (opened == null) {
        // M10: we already hold the (scope, kid) key, so failure means corrupted or forged — drop instead of keeping locked forever.
        report?.dropped++;
        continue;
      }
      if (scope != null && policy.isPersonalOnly(opened.kind)) {
        report?.dropped++;
        continue;
      }
      if (isTrust && opened.kind != 'preference') {
        report?.dropped++;
        continue;
      }
      if (policy.forgedAccess(opened.kind, w['access'])) {
        // A member's contribution that only an editor may write (decision 0008).
        report?.dropped++;
        continue;
      }
      if (opened.field == policy.actorFieldOf(opened.kind) && (w['pushed_by'] == null || opened.value != w['pushed_by'])) {
        // The server says who pushed an op; an entry naming someone else as its writer is forged.
        report?.dropped++;
        continue;
      }
      pageKinds[entityId] = opened.kind;
      out.add(
        Operation.set(id: id, entity: opened.kind, entityId: entityId, field: opened.field, value: opened.value, ts: ts, scope: scope),
      );
    }
    if (legacyRows.isNotEmpty) {
      // A DEK-sealed `legacy_migrated` anywhere in the page closes the gate for all of it.
      final migrated = out.any(
        (o) =>
            o != null &&
            o.entity == 'preference' &&
            o.entityId.toLowerCase() == keyTrustId &&
            o.field == 'legacy_migrated' &&
            o.value == true,
      );
      for (final (i, w) in legacyRows) {
        out[i] = await _decodeLegacy(w, ring, legacyOpen && !migrated, report);
      }
    }
    for (final (i, access, scope) in pendingDeletes) {
      final d = out[i]!;
      final kind = pageKinds[d.entityId];
      if (kind != null) {
        if (policy.forgedAccess(kind, access) || (scope != null && policy.isPersonalOnly(kind))) {
          out[i] = null;
          report?.dropped++;
        } else {
          out[i] = Operation.delete(id: d.id, entity: kind, entityId: d.entityId, ts: d.ts);
        }
      }
    }
    return out.whereType<Operation>().toList();
  }
}

/// atlas-todo's key-trust state, a `preference` entity of its own (todo-core's `KEY_TRUST_ID`).
const keyTrustId = '00000000-0000-4000-8000-00000000e2ee';

extension on WireCodec {
  /// One protocol 6 row by the old envelope rules (client-core's `openLegacy`); null drops it.
  Future<Operation?> _decodeLegacy(Map w, Keyring ring, bool plaintextOk, DecodeReport? report) async {
    final ts = Hlc.fromJson(w['ts'] as Map);
    final id = w['id'] as String, entityId = w['entity_id'] as String, kind = w['entity'] as String;
    final trustState = entityId.toLowerCase() == keyTrustId;
    if (w['op'] == 'delete') {
      // No device deletes the key-trust state; a delete carries nothing the server could not forge.
      if (trustState) {
        report?.dropped++;
        return null;
      }
      return Operation.delete(id: id, entity: kind, entityId: entityId, ts: ts);
    }
    final field = w['field'] as String, value = w['value'];
    Operation set(Object? v) => Operation.set(id: id, entity: kind, entityId: entityId, field: field, value: v, ts: ts, legacy: true);
    if (!policy.legacyEncrypted(kind, field)) return set(value);
    final env = FieldEnvelope.tryParse(value);
    if (env == null) {
      // Plaintext in an encrypted field: an old client's, before the migration; else forged.
      if (!plaintextOk || trustState) {
        report?.dropped++;
        return null;
      }
      return set(value);
    }
    final at = WireLocation(entity: kind, entityId: entityId, field: field);
    if (env.version == 2) {
      if ((trustState || policy.isPersonalOnly(kind)) && env.kid != dekKeyId) {
        report?.dropped++;
        return null;
      }
      final candidates = env.kid == dekKeyId
          ? [ScopeKey(ring.dek, dekKeyId, const KeyScope.personal())]
          : [
              for (final (project, kid, key) in ring.projectKeys)
                if (kid == env.kid) ScopeKey(key, kid, KeyScope.project(project)),
            ];
      if (candidates.isEmpty) {
        report?.locked.add(Map<String, Object?>.from(w));
        return null;
      }
      for (final k in candidates) {
        try {
          return set(await decryptFieldV2(k.key, k.scope, at, env));
        } on Object {
          // Not bound to this key, scope and place.
        }
      }
      report?.dropped++;
      return null;
    } else if (env.version == 1 && !trustState) {
      // Version 1 binds nothing: the personal key, then each project key (when not personal-only).
      final keys = [
        ring.dek,
        if (!policy.isPersonalOnly(kind))
          for (final (_, _, k) in ring.projectKeys) k,
      ];
      for (final key in keys) {
        try {
          return set(await decryptFieldV1(key, env.payload));
        } on Object {
          // Not this key.
        }
      }
      // Kept for a key that arrives later (v1 has no kid).
      if (!policy.isPersonalOnly(kind)) {
        report?.locked.add(Map<String, Object?>.from(w));
      } else {
        report?.dropped++;
      }
      return null;
    }
    report?.dropped++;
    return null;
  }
}

class DecodeReport {
  int legacy = 0;
  int dropped = 0;
  final locked = <Map<String, Object?>>[];
}
