// TokenSession end to end against a running atlas-server (`devenv up`, http://127.0.0.1:8787;
// another with ATLAS_TEST_SERVER). Skipped when none answers, unless ATLAS_TEST_SERVER names one:
// then a server that does not answer fails it (CI starts one).

import 'dart:convert';
import 'dart:io';

import 'package:atlas_client/account.dart';
import 'package:atlas_client/api.dart';
import 'package:atlas_client/crypto/api_token.dart';
import 'package:atlas_client/crypto/bytes.dart';
import 'package:atlas_sdk/atlas_sdk.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

final server = Platform.environment['ATLAS_TEST_SERVER'] ?? 'http://127.0.0.1:8787';

Future<bool> serverUp() async {
  try {
    return (await http.get(Uri.parse('$server/health')).timeout(const Duration(seconds: 2))).statusCode == 200;
  } catch (_) {
    return false;
  }
}

/// A new account on [server] and a personal API token for it.
Future<String> newAccountToken() async {
  final api = AtlasApi(server);
  final s = (await signUp(api, email: 'sdk-${bytesToHex(randomBytes(4))}@example.test', password: 'correct horse battery staple')).session;
  api.setTokens(s.accessToken, s.refreshToken);
  final p = generateApiToken();
  await api.createApiToken({
    'id': p.id,
    'name': 'sdk test',
    'auth': deriveApiTokenKeys(p).auth,
    ...await wrapKeysForApiToken(p, s.userId, dek: s.dek, privateKey: s.privateKey),
  });
  return formatApiToken(p);
}

void main() async {
  final up = await serverUp();
  // The test app of scope_rule_vectors.json: kinds (`vector_note`) the client has no code for.
  final vectors = jsonDecode(File('../../test-vectors/scope_rule_vectors.json').readAsStringSync()) as Map;
  registerApp(AppDefinition.fromJson(vectors['definition'] as Map));

  test('refuses a malformed token before any request', () async {
    await expectLater(TokenSession.connect(serverUrl: server, token: 'atlas_pat_nope'), throwsA(isA<InvalidApiToken>()));
  });

  test('syncs a kind only an app definition names, sealed, to another device', () async {
    final token = await newAccountToken();
    final a = await TokenSession.connect(serverUrl: '$server/', token: token);
    final task = a.store.create('task', {'title': 'Plan'});
    final comment = a.store.create('comment', {'task_id': task});
    final note = a.store.create('vector_note', {'comment_id': comment, 'body': 'Remember the milk'});
    await a.push();

    final b = await TokenSession.connect(serverUrl: server, token: token);
    expect(b.store.get(note)?.kind, 'vector_note');
    expect(b.store.get(note)?.fields, containsPair('body', 'Remember the milk'));
    expect(b.store.get(note)?.fields, containsPair('comment_id', comment));
    expect(b.cursor, greaterThan(0));

    b.store.update(note, {'body': 'Remember the bread'});
    await b.push();
    await a.syncOrThrow();
    expect(a.store.get(note)?.fields['body'], 'Remember the bread');

    a.store.delete(task);
    await a.push();
    await b.syncOrThrow();
    expect(b.store.get(task), isNull);
  }, skip: up || Platform.environment.containsKey('ATLAS_TEST_SERVER') ? false : 'no atlas-server at $server');
}
