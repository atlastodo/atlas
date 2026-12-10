// The sync client's crypto against this repository's test-vectors/, as client-core's
// envelope-vectors, kdf-vectors, recovery-vectors, rootKey and identity tests hold the TypeScript client to them. Spec: spec/sync.md SY-E-*.

import 'dart:convert';
import 'dart:io';

import 'package:atlas_client/crypto/bytes.dart';
import 'package:atlas_client/crypto/field.dart';
import 'package:atlas_client/crypto/js_json.dart';
import 'package:atlas_client/crypto/keys.dart';
import 'package:atlas_client/crypto/password.dart';
import 'package:atlas_client/crypto/primitives.dart';
import 'package:test/test.dart';

Map<String, dynamic> vectors(String name) => jsonDecode(File('../../test-vectors/$name.json').readAsStringSync()) as Map<String, dynamic>;

Matcher throwsCrypto = throwsA(isA<CryptoFailure>());

void main() {
  group('JSON.stringify compatibility', () {
    test('writes numbers, strings and nesting as JavaScript does', () {
      expect(
        jsStringify([1.0, 1.5, -0.0, 1e21, 1e-7, 123456789012345680000.0, 0.1, null, true]),
        '[1,1.5,0,1e+21,1e-7,123456789012345680000,0.1,null,true]',
      );
      expect(jsStringify({'a': 'é\n"\\\u0001/', 'b': <Object?>[]}), '{"a":"é\\n\\"\\\\\\u0001/","b":[]}');
      expect(jsStringify('\ud800x'), '"\\ud800x"');
      expect(jsStringify('😀'), '"😀"');
    });
  });

  group('envelope vectors', () {
    final v = vectors('envelope_vectors');

    test('pads to the size buckets', () {
      for (final p in v['padding'] as List) {
        expect(paddedLength(p['n'] as int), p['padded'], reason: 'n=${p['n']}');
      }
      for (final p in v['padding_v3'] as List) {
        expect(paddedLength(p['n'] as int, fieldV3MinPadding), p['padded'], reason: 'v3 n=${p['n']}');
      }
    });

    test('opens field v3 vectors only where they were written', () async {
      for (final f in v['field_v3'] as List) {
        final at = WireLocation(entity: f['entity'] as String, entityId: f['entity_id'] as String, field: f['field'] as String);
        final key = hexToBytes(f['key'] as String);
        final scope = KeyScope.parse(f['scope'] as String);
        final env = FieldEnvelope.tryParse(f['envelope'])!;
        final opened = await openSealedField(key, scope, at, env);
        expect(opened.kind, f['kind']);
        expect(opened.field, f['real_field']);
        expect(opened.value, f['value']);
        await expectLater(
          openSealedField(key, scope, WireLocation(entity: at.entity, entityId: at.entityId, field: '0' * 32), env),
          throwsCrypto,
        );
        final otherEntity = at.entity == 'todo.project' ? 'todo.sealed' : 'todo.project';
        await expectLater(
          openSealedField(key, scope, WireLocation(entity: otherEntity, entityId: at.entityId, field: at.field), env),
          throwsCrypto,
        );
        // Our own seal of the same value opens again (byte equality is the next test).
        final again = await sealField(key, env.kid!, scope, at, SealedField(kind: opened.kind, field: opened.field, value: opened.value));
        expect((await openSealedField(key, scope, at, again)).value, f['value']);
      }
    });

    test('our own v3 envelopes open where they were sealed, and only there', () async {
      for (final f in v['field_v3'] as List) {
        final key = hexToBytes(f['key'] as String);
        final scope = KeyScope.parse(f['scope'] as String);
        final at = WireLocation(entity: f['entity'] as String, entityId: f['entity_id'] as String, field: f['field'] as String);
        final env = await sealField(
          key,
          'k',
          scope,
          at,
          SealedField(kind: f['kind'] as String, field: f['real_field'] as String, value: f['value']),
        );
        final back = await openSealedField(key, scope, at, env);
        expect([back.kind, back.field, back.value], [f['kind'], f['real_field'], f['value']]);
        final elsewhere = WireLocation(entity: at.entity, entityId: at.entityId, field: '${at.field}x');
        await expectLater(openSealedField(key, scope, elsewhere, env), throwsA(isA<CryptoFailure>()));
      }
    });

    test('opens field v2 vectors only where they were written', () async {
      for (final f in v['field_v2'] as List) {
        final at = WireLocation(entity: f['entity'] as String, entityId: f['entity_id'] as String, field: f['field'] as String);
        final key = hexToBytes(f['key'] as String);
        final scope = KeyScope.parse(f['scope'] as String);
        final env = FieldEnvelope.tryParse(f['envelope'])!;
        expect(await decryptFieldV2(key, scope, at, env), f['value']);
        await expectLater(
          decryptFieldV2(key, scope, WireLocation(entity: at.entity, entityId: at.entityId, field: 'other'), env),
          throwsCrypto,
        );
      }
    });

    test('opens field v1 vectors', () async {
      for (final f in v['field_v1'] as List) {
        expect(await decryptFieldV1(hexToBytes(f['key'] as String), EncryptedPayload.fromJson(f['envelope'] as Map)), f['value']);
      }
    });

    test('derives field tags', () {
      final tags = <String>{};
      for (final f in v['field_tags'] as List) {
        final tagKey = fieldTagKey(hexToBytes(f['key'] as String));
        expect(bytesToHex(tagKey), f['tag_key']);
        final tag = fieldTag(tagKey, f['entity_id'] as String, f['kind'] as String, f['field'] as String);
        expect(tag, f['tag']);
        expect(isFieldTag(tag), isTrue);
        tags.add(tag);
      }
      expect(tags.length, (v['field_tags'] as List).length);
    });

    test('opens project key wraps and fingerprints the key', () async {
      final p = v['project_key'] as Map;
      final dek = hexToBytes(p['dek'] as String);
      expect(bytesToHex(await unwrapProjectKey(p['wrapped'] as Map, dek, p['project_id'] as String)), p['pek']);
      await expectLater(unwrapProjectKey(p['wrapped'] as Map, dek, 'another-project'), throwsCrypto);
      expect(bytesToHex(await unwrapKey(EncryptedPayload.fromJson(p['unbound'] as Map), dek)), p['pek']);
      expect(projectKeyId(hexToBytes(p['pek'] as String)), p['key_id']);
    });

    test('opens the wrapped signing key', () async {
      final s = v['signing_key'] as Map;
      final secret = await unwrapSigningKey(s['wrapped'] as Map, hexToBytes(s['dek'] as String), s['public_key'] as String);
      expect(bytesToHex(secret), s['secret_key']);
      expect(await signingPublicKey(secret), s['public_key']);
    });

    test('unseals the sealed key', () async {
      final s = v['sealed'] as Map;
      final secret = hexToBytes(s['recipient_secret_key'] as String);
      expect(bytesToHex(await x25519PublicKey(secret)), s['recipient_public_key']);
      expect(bytesToHex(await unsealKey(SealedKey.fromJson(s['sealed'] as Map), secret)), s['key']);
    });

    test('seals and unseals round trip', () async {
      final kp = await generateUserKeypair();
      final key = generateKey();
      expect(await unsealKey(await sealKey(key, kp.publicKey), kp.secretKey), key);
    });
  });

  group('identity vectors', () {
    final v = vectors('identity_vectors');
    test('signs the delivery bytes and verifies them', () async {
      final d = v['delivery'] as Map;
      final f = d['fields'] as Map;
      final msg = deliveryMessage(
        projectId: f['projectId'] as String,
        recipientId: f['recipientId'] as String,
        keyId: f['keyId'] as String,
        sealed: SealedKey.fromJson(f['sealed'] as Map),
      );
      expect(bytesToHex(msg), d['message']);
      final secret = hexToBytes(d['signing_secret_key'] as String);
      expect(await signingPublicKey(secret), d['signing_public_key']);
      expect(bytesToHex(await ed25519Sign(secret, msg)), d['signature']);
      expect(await ed25519Verify(hexToBytes(d['signing_public_key'] as String), hexToBytes(d['signature'] as String), msg), isTrue);
      expect(
        await ed25519Verify(hexToBytes(d['signing_public_key'] as String), hexToBytes(d['signature'] as String), [...msg, 0]),
        isFalse,
      );
    });

    test('computes the safety number from either side', () {
      final s = v['safety_number'] as Map;
      IdentityKeys side(Map m) =>
          IdentityKeys(userId: m['userId'] as String, publicKey: m['publicKey'] as String, signingKey: m['signingKey'] as String);
      expect(safetyNumber(side(s['a'] as Map), side(s['b'] as Map)), s['number']);
      expect(safetyNumber(side(s['b'] as Map), side(s['a'] as Map)), s['number']);
    });
  });

  group('password KDF vectors', () {
    final v = vectors('password_kdf_vectors');

    test('Argon2id matches the reference hashes', () async {
      for (final a in v['argon2id'] as List) {
        final hash = await argon2id(
          utf8Bytes(a['password'] as String),
          utf8Bytes(a['salt'] as String),
          memoryKib: a['memory_kib'] as int,
          iterations: a['iterations'] as int,
          parallelism: a['parallelism'] as int,
          length: (a['hash'] as String).length ~/ 2,
        );
        expect(bytesToHex(hash), a['hash'], reason: a['name'] as String);
      }
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('derives master key, auth hash and MEK for both versions', () async {
      for (final d in v['derivations'] as List) {
        final kdf = kdfFromWire(d['kdf_version'], d['kdf_params'])!;
        final keys = await deriveAuthAndMek(d['password'] as String, d['salt'] as String, kdf);
        expect(bytesToHex(keys.masterKey), d['master_key'], reason: d['name'] as String);
        expect(keys.authHash, d['auth_hash'], reason: d['name'] as String);
        expect(bytesToHex(keys.mek), d['mek'], reason: d['name'] as String);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('accepts only known, bounded KDF parameters', () {
      expect(kdfFromWire(null, null), isNull);
      expect(kdfFromWire(1, {'iterations': 600000}), PasswordKdf.legacy);
      expect(kdfFromWire(2, {'iterations': 3, 'memory_kib': 65536, 'parallelism': 1}), PasswordKdf.current);
      expect(() => kdfFromWire(1, {'iterations': 1000}), throwsA(isA<UnsupportedKdf>()));
      expect(() => kdfFromWire(2, {'iterations': 1, 'memory_kib': 65536, 'parallelism': 1}), throwsA(isA<UnsupportedKdf>()));
      expect(() => kdfFromWire(2, {'iterations': 3, 'memory_kib': 1024, 'parallelism': 1}), throwsA(isA<UnsupportedKdf>()));
      expect(() => kdfFromWire(3, {}), throwsA(isA<UnsupportedKdf>()));
      expect(() => kdfFromWire(null, {}), throwsA(isA<UnsupportedKdf>()));
    });

    test('a sign-in derives only with version 2: PBKDF2, or no KDF named, is refused', () {
      expect(passwordKdfOf(2, {'iterations': 3, 'memory_kib': 65536, 'parallelism': 1}), PasswordKdf.current);
      expect(() => passwordKdfOf(1, {'iterations': 600000}), throwsA(isA<UnsupportedKdf>()));
      expect(() => passwordKdfOf(null, null), throwsA(isA<UnsupportedKdf>()));
    });
  });

  group('recovery phrase vectors', () {
    final v = vectors('recovery_key_vectors');
    test('derives the wrap key and the auth keypair', () async {
      for (final r in v['vectors'] as List) {
        final keys = await deriveRecoveryKeys(r['phrase'] as String, r['salt'] as String);
        expect(bytesToHex(keys.wrapKey), r['wrap_key']);
        expect(bytesToHex(keys.auth.secretKey), r['auth_secret_key']);
        expect(keys.auth.publicKey, r['auth_public_key']);
        // Spacing and case do not matter.
        final messy = '  ${(r['phrase'] as String).toUpperCase().replaceAll(' ', '   ')} ';
        expect(bytesToHex((await deriveRecoveryKeys(messy, r['salt'] as String)).wrapKey), r['wrap_key']);
      }
    });
    test('rejects invalid phrases', () {
      for (final p in v['invalid'] as List) {
        expect(validateRecoveryPhrase(p as String), isFalse, reason: p);
      }
    });
    test('generates valid 24-word phrases', () {
      final p = generateRecoveryPhrase();
      expect(p.split(' '), hasLength(24));
      expect(validateRecoveryPhrase(p), isTrue);
    });
  });

  group('root key vectors', () {
    final r = (vectors('root_key_vectors')['vectors'] as List).first as Map;
    final user = r['user_id'] as String;
    List<int> h(String k) => hexToBytes(r[k] as String);

    test('opens each unlock slot only as itself', () async {
      expect(bytesToHex(await unwrapRootKey(r['password_slot'] as Map, h('mek'), user, 'password')), r['root_key']);
      expect(bytesToHex(await unwrapRootKey(r['recovery_slot'] as Map, h('recovery_wrap_key'), user, 'recovery')), r['root_key']);
      expect(bytesToHex(await unsealRootKey(r['sealed_recovery_slot'] as Map, h('recovery_secret_key'), user)), r['root_key']);
      expect(
        bytesToHex(await unwrapRootKey(r['passkey_slot'] as Map, h('passkey_wrap_key'), user, 'passkey:${r['passkey_credential']}')),
        r['root_key'],
      );
      await expectLater(unwrapRootKey(r['passkey_slot'] as Map, h('passkey_wrap_key'), user, 'passkey:cred-2'), throwsCrypto);
      await expectLater(unwrapRootKey(r['password_slot'] as Map, h('mek'), user, 'recovery'), throwsCrypto);
      await expectLater(
        unwrapRootKey(r['password_slot'] as Map, h('mek'), '01920000-0000-4000-8000-0000000000bb', 'password'),
        throwsCrypto,
      );
    });

    test('opens a recovery slot in either form', () async {
      final keys = RecoveryKeys(
        wrapKey: hexToBytes(r['recovery_wrap_key'] as String),
        auth: UserKeypair(publicKey: r['recovery_public_key'] as String, secretKey: hexToBytes(r['recovery_secret_key'] as String)),
      );
      expect(bytesToHex(await openRecoverySlot(r['recovery_slot'] as Map, keys, user)), r['root_key']);
      expect(bytesToHex(await openRecoverySlot(r['sealed_recovery_slot'] as Map, keys, user)), r['root_key']);
      expect(bytesToHex(await x25519PublicKey(keys.auth.secretKey)), r['recovery_public_key']);
    });

    test('opens app keys and the app identity', () async {
      final root = h('root_key');
      expect(bytesToHex(await unwrapAppKey(r['todo_app_key'] as Map, root, user, 'todo')), r['dek']);
      expect(bytesToHex(await unwrapAppPrivateKey(r['todo_private_key'] as Map, h('dek'), user, 'todo')), r['private_key']);
      expect(bytesToHex(await unwrapAppKey(r['notes_app_key'] as Map, root, user, 'notes')), r['notes_key']);
      await expectLater(unwrapAppKey(r['notes_app_key'] as Map, root, user, 'todo'), throwsCrypto);
    });

    test('our own wraps open again', () async {
      final root = generateKey(), mek = generateKey();
      final id = generateAccountId();
      expect(await unwrapRootKey(await wrapRootKey(root, mek, id, 'password'), mek, id, 'password'), root);
      final rk = await generateUserKeypair();
      expect(await unsealRootKey(await sealRootKey(root, rk.publicKey, id), rk.secretKey, id), root);
    });
  });
}
