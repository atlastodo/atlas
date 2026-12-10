// API tokens (decision: tokens open the keys without the password) against this repository's
// test-vectors/api_token_vectors.json, as the Rust client is held to them.

import 'dart:convert';
import 'dart:io';

import 'package:atlas_client/crypto/api_token.dart';
import 'package:atlas_client/crypto/bytes.dart';
import 'package:atlas_client/crypto/primitives.dart';
import 'package:test/test.dart';

void main() {
  final v = ((jsonDecode(File('../../test-vectors/api_token_vectors.json').readAsStringSync()) as Map)['vectors'] as List).first as Map;
  final parts = parseApiToken(v['token'] as String);
  final user = v['user_id'] as String;

  test('formats, parses and derives as the core does', () {
    expect(formatApiToken(parts), v['token']);
    final back = parseApiToken('  ${v['token']}\n');
    expect(back.id, parts.id);
    expect(back.token, v['token']);
    final k = deriveApiTokenKeys(parts);
    expect(k.auth, v['auth']);
    expect(bytesToHex(k.wrapKey), v['wrap_key']);
    for (final bad in ['', 'atlas_pat_', 'atlas_pat_AAAA', 'pat_${(v['token'] as String).substring(10)}', '${v['token']}!']) {
      expect(() => parseApiToken(bad), throwsA(isA<InvalidApiToken>()), reason: bad);
    }
  });

  test('opens the core’s wraps, refuses them for another account or token, and round-trips its own', () async {
    final keys = await unwrapApiTokenKeys(parts, user, v);
    expect(bytesToHex(keys.dek), v['dek']);
    expect(bytesToHex(keys.privateKey), v['private_key']);
    for (final app in ['journal', 'vault']) {
      final a = (v['app_keys'] as Map)[app] as Map;
      final got = await unwrapApiTokenAppKeys(parts, user, app, a);
      expect(bytesToHex(got.appKey), a['app_key']);
      expect(bytesToHex(got.privateKey), a['app_private_key']);
    }
    await expectLater(unwrapApiTokenKeys(parts, '01920000-0000-7000-8000-000000000002', v), throwsA(isA<CryptoFailure>()));
    final other = generateApiToken();
    await expectLater(unwrapApiTokenKeys(other, user, v), throwsA(isA<CryptoFailure>()));
    await expectLater(unwrapApiTokenKeys(parts, user, const {}), throwsA(isA<CryptoFailure>()));

    final fresh = generateApiToken();
    expect(fresh.id, matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
    expect(parseApiToken(formatApiToken(fresh)).id, fresh.id);
    final w = await wrapKeysForApiToken(
      fresh,
      user,
      dek: hexToBytes(v['dek'] as String),
      privateKey: hexToBytes(v['private_key'] as String),
    );
    final opened = await unwrapApiTokenKeys(fresh, user.toUpperCase(), w);
    expect(bytesToHex(opened.dek), v['dek']);
  });
}
