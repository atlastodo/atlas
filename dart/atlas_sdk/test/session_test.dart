// TokenSession end to end against a running atlas-server (`devenv up`, http://127.0.0.1:8787;
// another with ATLAS_TEST_SERVER). Skipped when none answers, unless ATLAS_TEST_SERVER names one:
// then a server that does not answer fails it (CI starts one).

import 'dart:convert';
import 'dart:io';

import 'package:atlas_client/account.dart';
import 'package:atlas_client/api.dart';
import 'package:atlas_client/crypto/api_token.dart';
import 'package:atlas_client/crypto/bytes.dart';
import 'package:atlas_client/crypto/keys.dart';
import 'package:atlas_sdk/atlas_sdk.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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

  test('read-only API token connects without trust writes and supports close()', () async {
    final parts = generateApiToken();
    final dek = generateKey();
    final kp = await generateUserKeypair();
    const uid = '00000000-0000-4000-8000-000000000099';
    final wraps = await wrapKeysForApiToken(parts, uid, dek: dek, privateKey: kp.secretKey);
    var pushed = false;
    final mock = MockClient((req) async {
      if (req.url.path == '/auth/api-token/session') {
        return http.Response(
          jsonEncode({'access_token': 'tok', 'user_id': uid, 'write': false, 'public_key': kp.publicKey, ...wraps}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (req.url.path == '/sync/push') {
        pushed = true;
        return http.Response(jsonEncode({'error': 'read only', 'code': 'api_token_read_only'}), 403);
      }
      if (req.url.path == '/sync/snapshot') {
        return http.Response(jsonEncode({'cursor': 1, 'operations': []}), 200);
      }
      if (req.url.path == '/sync/pull') {
        return http.Response(jsonEncode({'cursor': 1, 'operations': []}), 200);
      }
      if (req.url.path == '/project-keys') {
        return http.Response(jsonEncode({'keys': [], 'canonical': {}}), 200);
      }
      if (req.url.path == '/sync/legacy/keys') {
        return http.Response(jsonEncode({'error': 'not found'}), 404);
      }
      return http.Response('{}', 200);
    });

    final s = await TokenSession.connect(serverUrl: 'https://example.test', token: formatApiToken(parts), client: mock);
    expect(s.canWrite, isFalse);
    expect(pushed, isFalse);
    expect(s.engine.state.outbox, isEmpty);
    s.close();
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
