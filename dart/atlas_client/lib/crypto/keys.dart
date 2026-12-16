// Key handling, run by the Rust client core: key wraps, project key ids, sealed keys (X25519),
// the signing identity, key deliveries and safety numbers. After client-core's envelope.ts,
// keyring.ts, asym.ts and identity.ts.

import 'dart:typed_data';

import 'bytes.dart';
import 'field.dart';
import 'pq.dart';
import 'primitives.dart';

Uint8List generateKey() => randomBytes(32);

Future<EncryptedPayload> wrapKey(List<int> target, List<int> wrappingKey) async =>
    EncryptedPayload.fromJson(cryptoCall('wrapKey', {'target': b64(target), 'wrappingKey': b64(wrappingKey)}) as Map);

Future<Uint8List> unwrapKey(EncryptedPayload wrapped, List<int> wrappingKey) async =>
    unb64(cryptoCall('unwrapKey', {'wrapped': wrapped.toJson(), 'wrappingKey': b64(wrappingKey)}));

/// A project key wrapped under the DEK, bound to its project (`{v: 2, iv, ct}`).
Future<Map<String, Object?>> wrapProjectKey(List<int> pek, List<int> dek, String projectId) async =>
    (cryptoCall('wrapProjectKey', {'pek': b64(pek), 'dek': b64(dek), 'projectId': projectId}) as Map).cast<String, Object?>();

/// Opens a bound wrap (`v: 2`) or an older client's unbound one.
Future<Uint8List> unwrapProjectKey(Map wrapped, List<int> dek, String projectId) async =>
    unb64(cryptoCall('unwrapProjectKey', {'wrapped': wrapped, 'dek': b64(dek), 'projectId': projectId}));

Future<Map<String, Object?>> wrapAttachmentKey(List<int> aek, List<int> key, String kid, KeyScope scope, String attachmentId) async =>
    (cryptoCall('wrapAttachmentKey', {
      'aek': b64(aek),
      'key': b64(key),
      'kid': kid,
      'scope': scope.label,
      'attachmentId': attachmentId,
    }) as Map).cast<String, Object?>();

Future<Uint8List> unwrapAttachmentKey(Map wrapped, List<int> key, KeyScope scope, String attachmentId) async =>
    unb64(cryptoCall('unwrapAttachmentKey', {'wrapped': wrapped, 'key': b64(key), 'scope': scope.label, 'attachmentId': attachmentId}));

/// The DEK's key id in field envelopes.
const dekKeyId = 'dek';

String projectKeyId(List<int> pek) => cryptoCall('projectKeyId', {'pek': b64(pek)}) as String;

class UserKeypair {
  const UserKeypair({required this.publicKey, required this.secretKey});
  final String publicKey; // hex
  final Uint8List secretKey;
}

Future<UserKeypair> generateUserKeypair() async {
  final k = cryptoCall('generateX25519Keypair', const {}) as Map;
  return UserKeypair(publicKey: k['publicKey'] as String, secretKey: unb64(k['secretKey']));
}

/// A key sealed to an X25519 public key: `{ephemeralPublicKey, encryptedKey}`.
class SealedKey {
  const SealedKey({required this.ephemeralPublicKey, required this.encryptedKey});
  final String ephemeralPublicKey; // hex
  final EncryptedPayload encryptedKey;

  factory SealedKey.fromJson(Map j) =>
      SealedKey(ephemeralPublicKey: j['ephemeralPublicKey'] as String, encryptedKey: EncryptedPayload.fromJson(j['encryptedKey'] as Map));
  Map<String, Object?> toJson() => {'ephemeralPublicKey': ephemeralPublicKey, 'encryptedKey': encryptedKey.toJson()};
}

Future<SealedKey> sealKey(List<int> target, String recipientPublicKeyHex) async =>
    SealedKey.fromJson(cryptoCall('sealKey', {'target': b64(target), 'recipientPublicKey': recipientPublicKeyHex}) as Map);

Future<Uint8List> unsealKey(SealedKey sealed, List<int> recipientSecretKey) async =>
    unb64(cryptoCall('unsealKey', {'sealed': sealed.toJson(), 'secretKey': b64(recipientSecretKey)}));

Future<String> signingPublicKey(List<int> secretKey) async => cryptoCall('signingPublicKey', {'secretKey': b64(secretKey)}) as String;

Future<Map<String, Object?>> wrapSigningKey(List<int> secretKey, List<int> dek) async =>
    (cryptoCall('wrapSigningKey', {'secretKey': b64(secretKey), 'dek': b64(dek)}) as Map).cast<String, Object?>();

/// Opens a stored signing key published as [publicKey]; throws unless it is that key's secret half.
Future<Uint8List> unwrapSigningKey(Map wrapped, List<int> dek, String publicKey) async =>
    unb64(cryptoCall('unwrapSigningKey', {'wrapped': wrapped, 'dek': b64(dek), 'publicKey': publicKey}));

Object _sealedJson(Object sealed) => switch (sealed) {
  PqSealedKey() => sealed.toJson(),
  SealedKey() => sealed.toJson(),
  _ => throw ArgumentError('not a sealed key'),
};

/// The bytes a delivery signature covers: version 1 (X25519 only) or 2 (hybrid, names the seal).
Uint8List deliveryMessage({
  required String projectId,
  required String recipientId,
  required String keyId,
  required Object sealed,
  int version = 1,
}) => unb64(
  cryptoCall('deliveryMessage', {
    'projectId': projectId,
    'recipientId': recipientId,
    'keyId': keyId,
    'sealed': _sealedJson(sealed),
    'version': version,
  }),
);

/// A hybrid delivery signature (hex): Ed25519 then ML-DSA-65 of [pq], both over the version 2
/// message. [deterministic] only for the vectors.
Future<String> signDeliveryHybrid(
  List<int> signingSecret,
  PqIdentity pq, {
  required String projectId,
  required String recipientId,
  required String keyId,
  required Object sealed,
  bool deterministic = false,
}) async => cryptoCall('signDeliveryHybrid', {
  'secretKey': b64(signingSecret),
  'appKey': b64(pq.appKey),
  'projectId': projectId,
  'recipientId': recipientId,
  'keyId': keyId,
  'sealed': _sealedJson(sealed),
  'deterministic': deterministic,
}) as String;

/// Whether [signature] is a valid delivery signature by [signingKey] (and [pqSigningKey], which
/// makes it hybrid-only once the signer published one). Never throws.
Future<bool> verifyDeliveryFrom({
  required String signingKey,
  String? pqSigningKey,
  required String signature,
  required String projectId,
  required String recipientId,
  required String keyId,
  required Object sealed,
}) async {
  try {
    return cryptoCall('verifyDeliveryFrom', {
          'signingKey': signingKey,
          'pqSigningKey': pqSigningKey,
          'signature': signature,
          'projectId': projectId,
          'recipientId': recipientId,
          'keyId': keyId,
          'sealed': _sealedJson(sealed),
        }) ==
        true;
  } on Object {
    return false;
  }
}

class IdentityKeys {
  const IdentityKeys({required this.userId, required this.publicKey, required this.signingKey, this.pqFingerprint});
  final String userId;
  final String publicKey; // X25519, hex
  final String signingKey; // Ed25519, hex

  /// [pqFingerprint] of the account's post-quantum keys, when it has them (version 2).
  final String? pqFingerprint;

  Map<String, Object?> toJson() => {'userId': userId, 'publicKey': publicKey, 'signingKey': signingKey, 'pqFingerprint': pqFingerprint};
}

/// The 60-digit safety number two accounts compare, the same from either side.
String safetyNumber(IdentityKeys a, IdentityKeys b) => cryptoCall('safetyNumber', {'a': a.toJson(), 'b': b.toJson()}) as String;
