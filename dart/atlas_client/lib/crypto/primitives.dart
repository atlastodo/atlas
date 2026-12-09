// The primitives the app still calls directly, run by the Rust client core (atlas-bridge):
// AES-256-GCM, X25519 and Ed25519 public keys, Ed25519 signatures and Argon2id.

import 'dart:typed_data';

import 'package:atlas_core/atlas_core.dart';

import 'bytes.dart';

/// An AES-GCM ciphertext as the protocol stores it: base64 IV and base64 ciphertext-plus-tag.
class EncryptedPayload {
  const EncryptedPayload({required this.iv, required this.ct});
  final String iv;
  final String ct;

  factory EncryptedPayload.fromJson(Map j) => EncryptedPayload(iv: j['iv'] as String, ct: j['ct'] as String);
  Map<String, Object?> toJson() => {'iv': iv, 'ct': ct};
}

class CryptoFailure implements Exception {
  const CryptoFailure(this.message);
  final String message;
  @override
  String toString() => 'CryptoFailure: $message';
}

/// Runs [method] in the core: a refused call is a [CryptoFailure].
Object? cryptoCall(String method, Map<String, Object?> args) {
  try {
    return coreCall(method, args);
  } on CoreError catch (e) {
    throw CryptoFailure(e.message);
  }
}

/// [cryptoCall] off the UI thread (the password KDFs).
Future<Object?> cryptoCallSlow(String method, Map<String, Object?> args) async {
  try {
    return await coreCallSlow(method, args);
  } on CoreError catch (e) {
    throw CryptoFailure(e.message);
  }
}

/// Bytes in the core's form (standard base64).
String b64(List<int> bytes) => bytesToBase64(bytes);

/// The core's base64 back to bytes.
Uint8List unb64(Object? v) => base64ToBytes(v as String);

/// AES-256-GCM with a fresh 12-byte IV ([iv] only to reproduce a vector). [aad] is authenticated,
/// not encrypted: decryption fails unless the same bytes are given.
Future<EncryptedPayload> encryptAesGcm(List<int> key, List<int> plaintext, {List<int> aad = const [], List<int>? iv}) async =>
    EncryptedPayload.fromJson(
      cryptoCall('encryptAesGcm', {'key': b64(key), 'data': b64(plaintext), 'aad': b64(aad), 'iv': ?(iv == null ? null : b64(iv))}) as Map,
    );

/// Throws [CryptoFailure] when the key, the associated data or the ciphertext is wrong.
Future<Uint8List> decryptAesGcm(List<int> key, EncryptedPayload payload, {List<int> aad = const []}) async =>
    unb64(cryptoCall('decryptAesGcm', {'key': b64(key), 'payload': payload.toJson(), 'aad': b64(aad)}));

Future<Uint8List> x25519PublicKey(List<int> secretKey) async =>
    hexToBytes(cryptoCall('x25519PublicKey', {'secretKey': b64(secretKey)}) as String);

Future<Uint8List> ed25519PublicKey(List<int> secretKey) async =>
    hexToBytes(cryptoCall('signingPublicKey', {'secretKey': b64(secretKey)}) as String);

Future<Uint8List> ed25519Sign(List<int> secretKey, List<int> message) async =>
    hexToBytes(cryptoCall('ed25519Sign', {'secretKey': b64(secretKey), 'message': b64(message)}) as String);

Future<bool> ed25519Verify(List<int> publicKey, List<int> signature, List<int> message) async =>
    cryptoCall('ed25519Verify', {'publicKey': bytesToHex(publicKey), 'signature': bytesToHex(signature), 'message': b64(message)}) == true;

/// Argon2id (RFC 9106, version 0x13, no secret or associated data). [memoryKib] is in KiB.
Future<Uint8List> argon2id(
  List<int> password,
  List<int> salt, {
  required int memoryKib,
  required int iterations,
  required int parallelism,
  int length = 32,
}) async => unb64(
  await cryptoCallSlow('argon2id', {
    'password': b64(password),
    'salt': b64(salt),
    'memoryKib': memoryKib,
    'iterations': iterations,
    'parallelism': parallelism,
    'length': length,
  }),
);
