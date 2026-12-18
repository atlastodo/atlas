// SyncEngine.transferring (docs/architecture.md, Client sync round ordering): true only in a round
// that moves data, never in one that only checks.

import 'dart:convert';

import 'package:atlas_client/api.dart';
import 'package:atlas_client/crypto/keys.dart';
import 'package:atlas_client/engine.dart';
import 'package:atlas_client/entity.dart';
import 'package:atlas_client/policy.dart';
import 'package:atlas_client/wire.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'support/todo_app.dart';

class _Host implements SyncHost {
  Map<String, MappedEntity> data = {};

  @override
  Map<String, MappedEntity> entities() => {
    for (final e in data.entries) e.key: MappedEntity(e.value.kind, Map<String, Object?>.from(e.value.fields)),
  };

  @override
  Map<String, Object?> createDefaults(String kind) => const {};

  @override
  bool isMappable(String kind, Map<String, Object?> fields) => kind == 'task';

  @override
  Map<String, MappedEntity> rebuild(List<MapEntry<String, MappedEntity>> merged) {
    data = {for (final e in merged) e.key: e.value};
    return entities();
  }

  @override
  Object? dataOf(Iterable<MapEntry<String, MappedEntity>> merged) => null;
}

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

void main() {
  const userId = '00000000-0000-4000-8000-000000000010';
  final policy = FieldPolicy([todoApp]);
  final dek = generateKey();
  // The server's op log; the cursor is its length.
  final log = <Object?>[];
  final api = AtlasApi(
    'https://example.test',
    client: MockClient((req) async {
      switch (req.url.path) {
        case '/sync/push':
          log.addAll((jsonDecode(req.body) as Map)['operations'] as List);
          return _json({});
        case '/sync/pull':
          final since = int.parse(req.url.queryParameters['since']!);
          return _json({'cursor': log.length, 'operations': log.sublist(since)});
        case '/sync/snapshot':
          return _json({'cursor': log.length, 'operations': log});
      }
      return _json({'error': 'not found'}, 404);
    }),
  );

  (SyncEngine, _Host, List<bool>) device(String node) {
    final host = _Host();
    final engine = SyncEngine(
      host: host,
      api: api,
      keyring: Keyring(dek: dek),
      state: SyncState(userId: userId, node: node),
      policy: policy,
    );
    final seen = <bool>[];
    engine.addListener(() => seen.add(engine.transferring));
    return (engine, host, seen);
  }

  test('transferring is true only in rounds that send ops or receive changes', () async {
    final (a, hostA, seenA) = device('00000000-0000-4000-8000-00000000000a');
    final (b, _, seenB) = device('00000000-0000-4000-8000-00000000000b');

    // Nothing to send, nothing new: a check.
    await a.sync();
    await b.sync();
    expect(seenA, isNot(contains(true)));
    expect(seenB, isNot(contains(true)));

    // An edit goes out.
    hostA.data['t1'] = MappedEntity('task', {'title': 'Milk', 'project_id': null});
    seenA.clear();
    await a.sync();
    expect(a.phase, SyncPhase.idle, reason: '${a.lastError}');
    expect(seenA, contains(true));
    expect(a.transferring, isFalse);

    // Its own op coming back on the next pull changes nothing here.
    seenA.clear();
    await a.sync();
    expect(seenA, isNot(contains(true)));

    // The other device receives it, once.
    seenB.clear();
    await b.sync();
    expect(b.phase, SyncPhase.idle, reason: '${b.lastError}');
    expect(seenB, contains(true));
    expect(b.transferring, isFalse);
    seenB.clear();
    await b.sync();
    expect(seenB, isNot(contains(true)));
  });
}
