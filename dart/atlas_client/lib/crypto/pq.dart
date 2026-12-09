// The post-quantum halves of the account's public-key crypto, run by the Rust client core: X-Wing
// (ML-KEM-768 + X25519) seals and ML-DSA-65 co-signatures. After client-core's crypto/pq.ts.
// The account's keys derive from its app key (the DEK), the recovery X-Wing key from the phrase.

import 'dart:typed_data';

import 'primitives.dart';

const xwingPublicKeyBytes = 1216;
const xwingCiphertextBytes = 1120;
const mlDsa65PublicKeyBytes = 1952;
const hybridSignatureBytes = 64 + 3309;

/// A key sealed to an X-Wing public key: `{kem: "xwing", encapsulated, encryptedKey}`.
class PqSealedKey {
  const PqSealedKey({required this.encapsulated, required this.encryptedKey});
  final String encapsulated; // hex
  final EncryptedPayload encryptedKey;

  static bool isShape(Object? j) =>
      j is Map &&
      j['kem'] == 'xwing' &&
      j['encapsulated'] is String &&
      (j['encapsulated'] as String).length == xwingCiphertextBytes * 2 &&
      j['encryptedKey'] is Map;

  factory PqSealedKey.fromJson(Map j) =>
      PqSealedKey(encapsulated: j['encapsulated'] as String, encryptedKey: EncryptedPayload.fromJson(j['encryptedKey'] as Map));
  Map<String, Object?> toJson() => {'kem': 'xwing', 'encapsulated': encapsulated, 'encryptedKey': encryptedKey.toJson()};
}

/// [randomness] (64 bytes) and [iv] only to reproduce a vector.
Future<PqSealedKey> sealKeyPq(List<int> target, String recipientKemPublicKey, {List<int>? randomness, List<int>? iv}) async =>
    PqSealedKey.fromJson(
      cryptoCall('sealKeyPq', {
        'target': b64(target),
        'recipientKemPublicKey': recipientKemPublicKey,
        'randomness': ?(randomness == null ? null : b64(randomness)),
        'iv': ?(iv == null ? null : b64(iv)),
      }) as Map,
    );

Future<Uint8List> unsealKeyPq(PqSealedKey sealed, List<int> kemSeed) async =>
    unb64(cryptoCall('unsealKeyPq', {'sealed': sealed.toJson(), 'kemSeed': b64(kemSeed)}));

Future<String> xwingPublicKey(List<int> seed) async => cryptoCall('xwingPublicKey', {'seed': b64(seed)}) as String;

/// The account's post-quantum identity, derived from its app key: the X-Wing seed and public key,
/// and the ML-DSA-65 public key (the core signs with [appKey]).
class PqIdentity {
  const PqIdentity({required this.appKey, required this.kemSeed, required this.kemPublicKey, required this.signingPublicKey});
  final Uint8List appKey;
  final Uint8List kemSeed;
  final String kemPublicKey;
  final String signingPublicKey;
}

Future<PqIdentity> derivePqIdentity(List<int> appKey) async {
  if (appKey.length != 32) throw const CryptoFailure('an app key is 32 bytes');
  final id = cryptoCall('derivePqIdentity', {'appKey': b64(appKey)}) as Map;
  return PqIdentity(
    appKey: Uint8List.fromList(appKey),
    kemSeed: unb64(id['kemSeed']),
    kemPublicKey: id['kemPublicKey'] as String,
    signingPublicKey: id['signingPublicKey'] as String,
  );
}

/// The recovery X-Wing seed, from the phrase's BIP-39 seed and the account salt.
Uint8List deriveRecoveryKemSeed(List<int> phraseSeed, List<int> salt) =>
    unb64(cryptoCall('deriveRecoveryKemSeed', {'phraseSeed': b64(phraseSeed), 'salt': b64(salt)}));

bool isXwingPublicKey(Object? hex) => hex is String && cryptoCall('isXwingPublicKey', {'hex': hex}) == true;
bool isMlDsa65PublicKey(Object? hex) => hex is String && cryptoCall('isMlDsa65PublicKey', {'hex': hex}) == true;

/// SHA-256 over the domain, the X-Wing key and the ML-DSA key: what pins and safety numbers cover.
String pqFingerprint(String kemPublicKey, String signingPublicKey) =>
    cryptoCall('pqFingerprint', {'kemPublicKey': kemPublicKey, 'signingPublicKey': signingPublicKey}) as String;

/// Never throws: false for anything that is not a valid signature.
bool mlDsa65Verify(String publicKeyHex, List<int> signature, List<int> message) {
  try {
    return cryptoCall('mlDsaVerify', {'publicKey': publicKeyHex, 'signature': _hex(signature), 'message': b64(message)}) == true;
  } on Object {
    return false;
  }
}

String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// The root key sealed to the recovery X-Wing key (`{v: 1, iv, ct, kem: "xwing", enc}`).
Future<Map<String, Object?>> sealRootKeyPq(
  List<int> root,
  String recoveryKemPublicKey,
  String userId, {
  List<int>? randomness,
  List<int>? iv,
}) async => (cryptoCall('sealRootKeyPq', {
  'root': b64(root),
  'recoveryKemPublicKey': recoveryKemPublicKey,
  'userId': userId,
  'randomness': ?(randomness == null ? null : b64(randomness)),
  'iv': ?(iv == null ? null : b64(iv)),
}) as Map).cast<String, Object?>();

Future<Uint8List> unsealRootKeyPq(Map sealed, List<int> recoveryKemSeed, String userId) async =>
    unb64(cryptoCall('unsealRootKeyPq', {'sealed': sealed, 'recoveryKemSeed': b64(recoveryKemSeed), 'userId': userId}));
