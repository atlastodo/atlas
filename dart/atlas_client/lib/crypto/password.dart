// Password → master key → auth hash and MEK; BIP-39 recovery phrases; the account root key and its
// slots. After client-core's crypto/kdf.ts, bip39.ts and rootKey.ts.

import 'dart:typed_data';

import 'bytes.dart';
import 'js_json.dart';
import 'keys.dart';
import 'primitives.dart';

import 'package:atlas_core/atlas_core.dart';

// ─── Password KDF ────────────────────────────────────────────────────────────

const defaultPbkdf2Iterations = 600000;

/// An account's password KDF: version 1 is PBKDF2-HMAC-SHA256, version 2 Argon2id.
class PasswordKdf {
  const PasswordKdf.pbkdf2({this.iterations = defaultPbkdf2Iterations}) : version = 1, memoryKib = 0, parallelism = 0;
  const PasswordKdf.argon2id({required this.memoryKib, required this.iterations, required this.parallelism}) : version = 2;

  final int version;
  final int iterations;
  final int memoryKib;
  final int parallelism;

  static const legacy = PasswordKdf.pbkdf2();

  /// Argon2id, 64 MiB, 3 passes, 1 lane. Must match the server's `Kdf::CURRENT`.
  static const current = PasswordKdf.argon2id(memoryKib: 65536, iterations: 3, parallelism: 1);

  Map<String, Object?> toWire() => version == 1
      ? {
          'kdf_version': 1,
          'kdf_params': {'iterations': iterations},
        }
      : {
          'kdf_version': 2,
          'kdf_params': {'iterations': iterations, 'memory_kib': memoryKib, 'parallelism': parallelism},
        };

  @override
  bool operator ==(Object other) => other is PasswordKdf && jsStringify(other.toWire()) == jsStringify(toWire());
  @override
  int get hashCode => jsStringify(toWire()).hashCode;
}

class UnsupportedKdf implements Exception {
  const UnsupportedKdf(this.detail);
  final String detail;
  @override
  String toString() => 'unsupported password KDF: $detail';
}

/// Reads a server's `kdf_version` and `kdf_params`; null for a server predating them. Refuses
/// unknown versions and parameters out of bounds ([UnsupportedKdf]).
PasswordKdf? kdfFromWire(Object? version, Object? params) {
  final Object? k;
  try {
    k = coreCall('kdfFromWire', {'kdf_version': version, 'kdf_params': params});
  } on CoreError catch (e) {
    throw UnsupportedKdf(e.message.replaceFirst('unsupported password KDF: ', ''));
  }
  return k == null ? null : _kdfOf(k as Map);
}

PasswordKdf _kdfOf(Map wire) {
  final p = wire['kdf_params'] as Map;
  return wire['kdf_version'] == 1
      ? PasswordKdf.pbkdf2(iterations: p['iterations'] as int)
      : PasswordKdf.argon2id(memoryKib: p['memory_kib'] as int, iterations: p['iterations'] as int, parallelism: p['parallelism'] as int);
}

/// The KDF to derive an account's password with, from the server's salt answer: version 2 only.
/// Version 1 (PBKDF2), or no version at all, is refused ([UnsupportedKdf]) rather than answered
/// with a hash that is cheaper to brute-force: a hostile server could name it for any account.
PasswordKdf passwordKdfOf(Object? version, Object? params) {
  final kdf = kdfFromWire(version, params);
  if (kdf == null) throw const UnsupportedKdf('none named (a server from before per-account KDFs)');
  if (kdf.version != PasswordKdf.current.version) throw UnsupportedKdf('version ${kdf.version} (PBKDF2), an older and weaker one');
  return kdf;
}

String generateSalt() => bytesToHex(randomBytes(16));

class DerivedKeys {
  const DerivedKeys({required this.masterKey, required this.authHash, required this.mek});
  final Uint8List masterKey;
  final String authHash; // hex, sent to the server in place of the password
  final Uint8List mek; // the master encryption key: never leaves the device
}

/// The password's master key (PBKDF2 or Argon2id, as [kdf] says), then the auth hash and MEK.
Future<DerivedKeys> deriveAuthAndMek(String password, String saltHex, PasswordKdf kdf) async {
  final k = await cryptoCallSlow('deriveAuthAndMek', {'password': password, 'salt': saltHex, 'kdf': kdf.toWire()}) as Map;
  return DerivedKeys(masterKey: unb64(k['masterKey']), authHash: k['authHash'] as String, mek: unb64(k['mek']));
}

// ─── The recovery phrase ─────────────────────────────────────────────────────

/// A fresh 24-word BIP-39 English phrase.
String generateRecoveryPhrase() => cryptoCall('generateRecoveryPhrase', const {}) as String;

/// Whether [phrase] is a valid BIP-39 English mnemonic (words and checksum).
bool validateRecoveryPhrase(String phrase) => cryptoCall('validateRecoveryPhrase', {'phrase': phrase}) == true;

class RecoveryKeys {
  const RecoveryKeys({required this.wrapKey, required this.auth, this.kemSeed, this.kemPublicKey});

  /// Wraps the recovery slot.
  final Uint8List wrapKey;

  /// The X25519 keypair recovery challenges are sealed to.
  final UserKeypair auth;

  /// The phrase's X-Wing seed and public key.
  final Uint8List? kemSeed;
  final String? kemPublicKey;
}

/// The keys [phrase] derives for an account's salt; throws [FormatException] for an invalid phrase.
Future<RecoveryKeys> deriveRecoveryKeys(String phrase, String saltHex) async {
  if (!validateRecoveryPhrase(phrase)) throw const FormatException('Invalid BIP-39 recovery phrase');
  final k = await cryptoCallSlow('deriveRecoveryKeys', {'phrase': phrase, 'salt': saltHex}) as Map;
  return RecoveryKeys(
    wrapKey: unb64(k['wrapKey']),
    auth: UserKeypair(publicKey: k['authPublicKey'] as String, secretKey: unb64(k['authSecretKey'])),
    kemSeed: unb64(k['kemSeed']),
    kemPublicKey: k['kemPublicKey'] as String,
  );
}

// ─── The root key and its slots ──────────────────────────────────────────────

const todoApp = 'todo';

String generateAccountId() => cryptoCall('generateAccountId', const {}) as String;

Map<String, Object?> _map(Object? v) => (v as Map).cast<String, Object?>();

Future<Map<String, Object?>> wrapRootKey(List<int> root, List<int> wrappingKey, String userId, String slot) async =>
    _map(cryptoCall('wrapRootKey', {'root': b64(root), 'wrappingKey': b64(wrappingKey), 'userId': userId, 'slot': slot}));

Future<Uint8List> unwrapRootKey(Map wrap, List<int> wrappingKey, String userId, String slot) async =>
    unb64(cryptoCall('unwrapRootKey', {'wrap': wrap, 'wrappingKey': b64(wrappingKey), 'userId': userId, 'slot': slot}));

Future<Map<String, Object?>> sealRootKey(List<int> root, String recoveryPublicKeyHex, String userId) async =>
    _map(cryptoCall('sealRootKey', {'root': b64(root), 'recoveryPublicKey': recoveryPublicKeyHex, 'userId': userId}));

Future<Uint8List> unsealRootKey(Map sealed, List<int> recoverySecretKey, String userId) async =>
    unb64(cryptoCall('unsealRootKey', {'sealed': sealed, 'recoverySecret': b64(recoverySecretKey), 'userId': userId}));

/// The recovery slot in any of its forms: sealed to the recovery X-Wing key, sealed to the X25519
/// key, or wrapped under the phrase's wrap key.
Future<Uint8List> openRecoverySlot(Map slot, RecoveryKeys recovery, String userId) async => unb64(
  cryptoCall('openRecoverySlot', {
    'slot': slot,
    'wrapKey': b64(recovery.wrapKey),
    'secretKey': b64(recovery.auth.secretKey),
    'kemSeed': ?(recovery.kemSeed == null ? null : b64(recovery.kemSeed!)),
    'userId': userId,
  }),
);

Future<Map<String, Object?>> wrapAppKey(List<int> appKey, List<int> root, String userId, String app) async =>
    _map(cryptoCall('wrapAppKey', {'appKey': b64(appKey), 'root': b64(root), 'userId': userId, 'app': app}));

Future<Uint8List> unwrapAppKey(Map wrap, List<int> root, String userId, String app) async =>
    unb64(cryptoCall('unwrapAppKey', {'wrap': wrap, 'root': b64(root), 'userId': userId, 'app': app}));

Future<Map<String, Object?>> wrapAppPrivateKey(List<int> privateKey, List<int> appKey, String userId, String app) async =>
    _map(cryptoCall('wrapAppPrivateKey', {'privateKey': b64(privateKey), 'appKey': b64(appKey), 'userId': userId, 'app': app}));

Future<Uint8List> unwrapAppPrivateKey(Map wrap, List<int> appKey, String userId, String app) async =>
    unb64(cryptoCall('unwrapAppPrivateKey', {'wrap': wrap, 'appKey': b64(appKey), 'userId': userId, 'app': app}));
