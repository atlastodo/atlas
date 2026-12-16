// The post-quantum crypto (spec/sync.md SY-Q), run by the Rust client core, against the core
// repo's pq_vectors.json: the identity, the seals, the recovery slot, hybrid delivery signatures
// and version 2 safety numbers. (The core asserts X-Wing and ML-DSA-65 themselves.)

import 'dart:convert';
import 'dart:io';

import 'package:atlas_client/crypto/bytes.dart';
import 'package:atlas_client/crypto/keys.dart';
import 'package:atlas_client/crypto/password.dart';
import 'package:atlas_client/crypto/pq.dart';
import 'package:atlas_client/crypto/primitives.dart';
import 'package:test/test.dart';

final v = jsonDecode(File('../../test-vectors/pq_vectors.json').readAsStringSync()) as Map<String, dynamic>;
Map<String, dynamic> sec(String k) => v[k] as Map<String, dynamic>;
List<int> h(Map m, String k) => hexToBytes(m[k] as String);

void main() {
  test('identity and recovery keys', () async {
    final id = sec('identity');
    final pq = await derivePqIdentity(h(id, 'app_key'));
    expect(bytesToHex(pq.kemSeed), id['kem_seed']);
    expect(pq.kemPublicKey, id['kem_public_key']);
    expect(pq.signingPublicKey, id['pq_signing_public_key']);
    expect(pqFingerprint(pq.kemPublicKey, pq.signingPublicKey), id['fingerprint']);
    expect(isXwingPublicKey(pq.kemPublicKey), isTrue);
    expect(isMlDsa65PublicKey(pq.signingPublicKey), isTrue);

    final r = sec('recovery');
    final keys = await deriveRecoveryKeys(r['phrase'] as String, r['salt'] as String);
    expect(bytesToHex(keys.kemSeed!), r['kem_seed']);
    expect(keys.kemPublicKey, r['kem_public_key']);
  });

  test('X-Wing public keys and ML-DSA-65 verification', () async {
    final x = sec('xwing');
    expect(await xwingPublicKey(h(x, 'seed')), x['public_key']);
    final m = sec('mldsa65');
    final pk = m['public_key'] as String;
    expect(mlDsa65Verify(pk, h(m, 'signature'), h(m, 'message')), isTrue);
    expect(mlDsa65Verify(pk, h(m, 'signature'), utf8.encode('another')), isFalse);
    final bad = h(m, 'signature')..[100] ^= 1;
    expect(mlDsa65Verify(pk, bad, h(m, 'message')), isFalse);
  });

  test('sealKeyPq', () async {
    final s = sec('seal');
    final x = sec('xwing');
    final sealed = await sealKeyPq(h(s, 'key'), x['public_key'] as String, randomness: h(s, 'encapsulation_randomness'), iv: h(s, 'iv'));
    expect(sealed.toJson(), s['sealed']);
    expect(PqSealedKey.isShape(s['sealed']), isTrue);
    expect(bytesToHex(await unsealKeyPq(PqSealedKey.fromJson(s['sealed'] as Map), h(s, 'recipient_seed'))), s['key']);
    expect(() => unsealKeyPq(sealed, List.filled(32, 7)), throwsA(isA<CryptoFailure>()));
  });

  test('the root sealed to the recovery X-Wing key, and every slot form opens', () async {
    final s = sec('root_seal');
    final r = sec('recovery');
    final keys = await deriveRecoveryKeys(r['phrase'] as String, r['salt'] as String);
    final user = s['user_id'] as String;
    final wrap = await sealRootKeyPq(
      h(s, 'root_key'),
      keys.kemPublicKey!,
      user,
      randomness: h(s, 'encapsulation_randomness'),
      iv: h(s, 'iv'),
    );
    expect(wrap, s['wrap']);
    expect(bytesToHex(await unsealRootKeyPq(wrap, keys.kemSeed!, user)), s['root_key']);
    expect(() => unsealRootKeyPq(wrap, keys.kemSeed!, '0190a6f0-0000-7000-8000-00000000b002'), throwsA(isA<CryptoFailure>()));
    // As the server sends them: padded with stand-ins.
    final padded = {...wrap, 'epk': 'ab' * 32};
    expect(bytesToHex(await openRecoverySlot(padded, keys, user)), s['root_key']);
    final phraseForm = await wrapRootKey(h(s, 'root_key'), keys.wrapKey, user, 'recovery');
    final standIn = {...phraseForm, 'epk': 'ab' * 32, 'kem': 'xwing', 'enc': 'cd' * xwingCiphertextBytes};
    expect(bytesToHex(await openRecoverySlot(standIn, keys, user)), s['root_key']);
  });

  test('hybrid delivery signature', () async {
    final d = sec('delivery');
    final f = d['fields'] as Map;
    final sealed = PqSealedKey.fromJson(sec('seal')['sealed'] as Map);
    Uint8ListLike msg(String recipient, int version) => deliveryMessage(
      projectId: f['projectId'] as String,
      recipientId: recipient,
      keyId: f['keyId'] as String,
      sealed: sealed,
      version: version,
    );
    final message = msg(f['recipientId'] as String, 2);
    expect(bytesToHex(message), d['message']);
    expect(() => msg(f['recipientId'] as String, 1), throwsA(isA<CryptoFailure>()));
    final pq = await derivePqIdentity(h(sec('identity'), 'app_key'));
    expect(
      await signDeliveryHybrid(
        h(d, 'signing_secret_key'),
        pq,
        projectId: f['projectId'] as String,
        recipientId: f['recipientId'] as String,
        keyId: f['keyId'] as String,
        sealed: sealed,
        deterministic: true,
      ),
      d['signature'],
    );
    // Hedged signatures differ and both verify.
    Future<String> hedged() => signDeliveryHybrid(
      h(d, 'signing_secret_key'),
      pq,
      projectId: f['projectId'] as String,
      recipientId: f['recipientId'] as String,
      keyId: f['keyId'] as String,
      sealed: sealed,
    );
    final h1 = await hedged(), h2 = await hedged();
    expect(h1, isNot(h2));
    Future<bool> verify(String sig, {String? recipient, String? pqKey}) => verifyDeliveryFrom(
      signingKey: d['signing_public_key'] as String,
      pqSigningKey: pqKey ?? pq.signingPublicKey,
      signature: sig,
      projectId: f['projectId'] as String,
      recipientId: recipient ?? f['recipientId'] as String,
      keyId: f['keyId'] as String,
      sealed: sealed,
    );
    final sig = d['signature'] as String;
    expect(await verify(sig), isTrue);
    expect(await verify(h1) && await verify(h2), isTrue);
    expect(await verify(sig.substring(0, 128)), isFalse, reason: 'Ed25519 alone does not count once the ML-DSA key is known');
    expect(await verify(sig, recipient: '0190a6f0-0000-7000-8000-0000000000e2'), isFalse);
    final other = await derivePqIdentity(List.filled(32, 9));
    expect(await verify(sig, pqKey: other.signingPublicKey), isFalse);
  });

  test('version 2 safety numbers', () {
    final n = sec('safety_number');
    IdentityKeys side(Map m) => IdentityKeys(
      userId: m['userId'] as String,
      publicKey: m['publicKey'] as String,
      signingKey: m['signingKey'] as String,
      pqFingerprint: m['pqFingerprint'] as String?,
    );
    final a = side(n['a'] as Map), b = side(n['b'] as Map);
    expect(safetyNumber(a, b), n['number']);
    expect(safetyNumber(b, a), n['number']);
  });
}

typedef Uint8ListLike = List<int>;
