// Passkey slots against this repository's test-vectors/passkey_vectors.json, as the Rust client
// is held to them.

import 'dart:convert';
import 'dart:io';

import 'package:atlas_client/crypto/bytes.dart';
import 'package:atlas_client/crypto/password.dart';
import 'package:atlas_client/crypto/passkey.dart';
import 'package:test/test.dart';

void main() {
  final v = jsonDecode(File('../../test-vectors/passkey_vectors.json').readAsStringSync()) as Map;

  test('the PRF input, slot names and slot keys match the vectors', () async {
    expect(passkeyPrfInputBase64Url(), v['prf_input']);
    for (final c in (v['vectors'] as List).cast<Map>()) {
      final id = c['credential_id'] as String;
      expect(passkeySlot(id), c['slot'], reason: c['name'] as String);
      final key = derivePasskeySlotKey(hexToBytes(c['prf_output'] as String), id);
      expect(bytesToHex(key), c['slot_key'], reason: c['name'] as String);
      final root = await unwrapRootKey(c['passkey_slot'] as Map, key, c['user_id'] as String, c['slot'] as String);
      expect(bytesToHex(root), c['root_key']);
    }
    expect(normalizeCredentialId('Y3JlZC0xLWlkLWJ5dGVz=='), 'Y3JlZC0xLWlkLWJ5dGVz');
  });
}
