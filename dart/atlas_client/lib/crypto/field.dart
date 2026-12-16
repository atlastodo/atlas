// Field-value encryption (spec/sync.md SY-E-*), after client-core's crypto/field.ts.
//
// Version 3 (sync protocol 7) is what clients write: the plaintext is `[kind, field, value]`, the
// wire carries an opaque tag instead of the field name, and the AES-GCM associated data binds the
// value to its envelope version, wire kind, entity id, wire field, key scope and key id. Version 2
// is read for rows written before protocol 7; version 1 (unpadded, no associated data) is read too.

import 'dart:typed_data';

import 'primitives.dart';

/// Whose key encrypts: the account's own (`personal`) or a project's.
class KeyScope {
  const KeyScope.personal() : projectId = null;
  const KeyScope.project(String this.projectId);
  final String? projectId;

  bool get isPersonal => projectId == null;
  String get label => projectId == null ? 'personal' : 'project:$projectId';

  static KeyScope parse(String label) =>
      label == 'personal' ? const KeyScope.personal() : KeyScope.project(label.substring('project:'.length));

  @override
  bool operator ==(Object other) => other is KeyScope && other.projectId == projectId;
  @override
  int get hashCode => projectId.hashCode;
  @override
  String toString() => label;
}

/// Where an envelope sits on the wire: the wire kind, the entity id and the wire field.
class WireLocation {
  const WireLocation({required this.entity, required this.entityId, required this.field});
  final String entity;
  final String entityId;
  final String field;
}

/// What a v3 envelope holds.
class SealedField {
  const SealedField({required this.kind, required this.field, required this.value});
  final String kind;
  final String field;
  final Object? value;
}

const fieldEnvelopeV2 = 2;
const fieldEnvelopeV3 = 3;
const fieldV2MinPadding = 32;

/// A v3 plaintext names the kind and field too, so its smallest bucket is 64 bytes.
const fieldV3MinPadding = 64;

/// The padded size for [n] bytes plus the one-byte marker: at least [min], then the next power of
/// two up to 1 KiB, then the next whole KiB.
/// The padded size of [n] plaintext bytes plus the pad marker: at least [min], powers of two to
/// 1 KiB, then whole KiB.
int paddedLength(int n, [int min = fieldV2MinPadding]) => cryptoCall('paddedLength', {'n': n, 'min': min}) as int;

class FieldEnvelope {
  const FieldEnvelope({required this.version, this.kid, required this.iv, required this.ct});
  final int version;
  final String? kid;
  final String iv;
  final String ct;

  EncryptedPayload get payload => EncryptedPayload(iv: iv, ct: ct);

  Map<String, Object?> toJson() => {'__enc': version, 'kid': ?kid, 'iv': iv, 'ct': ct};

  /// The envelope [v] holds, or null when it is not one (`isEncryptedEnvelope`).
  static FieldEnvelope? tryParse(Object? v) {
    if (v is! Map) return null;
    final iv = v['iv'], ct = v['ct'], enc = v['__enc'], kid = v['kid'];
    if (iv is! String || ct is! String) return null;
    if (enc == 1) return FieldEnvelope(version: 1, iv: iv, ct: ct);
    if ((enc == 2 || enc == 3) && kid is String) return FieldEnvelope(version: enc as int, kid: kid, iv: iv, ct: ct);
    return null;
  }
}

bool isEncryptedEnvelope(Object? v) => FieldEnvelope.tryParse(v) != null;

/// Seals `[kind, field, value]` for [at] under [key] of [scope] (version 3).
Map<String, Object?> _at(List<int> key, KeyScope scope, WireLocation at) => {
  'key': b64(key),
  'scope': scope.label,
  'entity': at.entity,
  'entityId': at.entityId,
  'field': at.field,
};

/// A version 3 envelope: the value with its kind and field, padded and bound to where it sits.
Future<FieldEnvelope> sealField(List<int> key, String kid, KeyScope scope, WireLocation at, SealedField sealed) async =>
    FieldEnvelope.tryParse(
      cryptoCall('sealField', {
        ..._at(key, scope, at),
        'kid': kid,
        'sealedKind': sealed.kind,
        'sealedField': sealed.field,
        'value': sealed.value,
      }),
    )!;

Future<SealedField> openSealedField(List<int> key, KeyScope scope, WireLocation at, FieldEnvelope env) async {
  if (env.version != 3 || env.kid == null) throw const CryptoFailure('not a v3 envelope');
  final f = cryptoCall('openSealedField', {..._at(key, scope, at), 'envelope': env.toJson()}) as Map;
  return SealedField(kind: f['kind'] as String, field: f['field'] as String, value: f['value']);
}

Future<FieldEnvelope> encryptFieldV2(List<int> key, String kid, KeyScope scope, WireLocation at, Object? value) async =>
    FieldEnvelope.tryParse(cryptoCall('encryptField', {..._at(key, scope, at), 'kid': kid, 'value': value}))!;

Future<Object?> decryptFieldV2(List<int> key, KeyScope scope, WireLocation at, FieldEnvelope env) async {
  if (env.version != 2 || env.kid == null) throw const CryptoFailure('not a v2 envelope');
  return cryptoCall('decryptField', {..._at(key, scope, at), 'envelope': env.toJson()});
}

Future<Object?> decryptFieldV1(List<int> key, EncryptedPayload payload) async =>
    cryptoCall('decryptJson', {'key': b64(key), 'payload': payload.toJson()});

/// The key field tags are made with, from a scope key.
Uint8List fieldTagKey(List<int> key) => unb64(cryptoCall('fieldTagKey', {'key': b64(key)}));

final _tagRe = RegExp(r'^[0-9a-f]{32}$');

/// The wire name of [field] of [kind] entity [entityId]: an HMAC under [tagKey], 32 hex digits.
String fieldTag(List<int> tagKey, String entityId, String kind, String field) =>
    cryptoCall('fieldTag', {'tagKey': b64(tagKey), 'entityId': entityId, 'kind': kind, 'field': field}) as String;

bool isFieldTag(String name) => _tagRe.hasMatch(name);
