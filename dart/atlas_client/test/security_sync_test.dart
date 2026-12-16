import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:atlas_client/account.dart';
import 'package:atlas_client/api.dart';
import 'package:atlas_client/crypto/bytes.dart';
import 'package:atlas_client/crypto/field.dart';
import 'package:atlas_client/crypto/keys.dart';
import 'package:atlas_client/crypto/primitives.dart';
import 'package:atlas_client/engine.dart';
import 'package:atlas_client/entity.dart';
import 'package:atlas_client/hlc.dart';
import 'package:atlas_client/policy.dart';
import 'package:atlas_client/sharing.dart';
import 'package:atlas_client/wire.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'support/todo_app.dart';

class _MemHost implements SyncHost {
  Map<String, MappedEntity> data = {};
  int diffReads = 0;

  @override
  Map<String, MappedEntity> entities() {
    diffReads++;
    return {for (final e in data.entries) e.key: MappedEntity(e.value.kind, Map<String, Object?>.from(e.value.fields))};
  }

  @override
  Map<String, Object?> createDefaults(String kind) => const {};

  @override
  bool isMappable(String kind, Map<String, Object?> fields) => kind != 'project_member' && kind != 'preference';

  @override
  Map<String, MappedEntity> rebuild(List<MapEntry<String, MappedEntity>> merged) {
    data = {for (final e in merged) e.key: e.value};
    return entities();
  }

  @override
  Object? dataOf(Iterable<MapEntry<String, MappedEntity>> merged) => {
    for (final e in merged) e.key: {'kind': e.value.kind, 'fields': e.value.fields},
  };
}

http.Response _jsonRes(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

void main() {
  const node = '00000000-0000-4000-8000-000000000001';
  const userId = '00000000-0000-4000-8000-000000000010';
  final policy = FieldPolicy([
    AppDefinition('todo', {
      ...todoApp.kinds,
      'comment': const KindDefinition(links: [ScopeLink('task_id', 'task')], actorField: 'author_id', contribute: true),
    }),
  ]);

  group('C4 & M10: wire codec trust & personal-only invariants', () {
    test('blocks protocol-7 delete and project-key forgery of keyTrustId, and drops corrupted held-key ops', () async {
      final codec = WireCodec(policy);
      final dek = generateKey();
      final pek = generateKey();
      final kid = projectKeyId(pek);
      final ring = Keyring(dek: dek)..addProjectKey('p1', kid, pek);
      final projScope = ScopeKey(pek, kid, const KeyScope.project('p1'));
      final dekScope = ScopeKey(dek, dekKeyId, const KeyScope.personal());
      const ts = Hlc(10, 0, node);

      // Protocol-7 delete of keyTrustId (including uppercase UUID) must be dropped.
      final delTrust = {
        'id': 'o1',
        'entity': 'todo.sealed',
        'entity_id': keyTrustId.toUpperCase(),
        'scope': null,
        'op': 'delete',
        'ts': ts.toJson(),
      };
      // Project-key-sealed write to keyTrustId must be dropped.
      final forgedTrust = await codec.encode(
        Operation.set(id: 'o2', entity: 'preference', entityId: keyTrustId, field: 'accepted:p1', value: true, ts: ts),
        projScope,
        ring,
      );
      // Personal-only kind ('label') sealed under a project key must be dropped.
      final forgedPersonal = await codec.encode(
        Operation.set(id: 'o3', entity: 'label', entityId: 'l1', field: 'name', value: 'x', ts: ts),
        projScope,
        ring,
      );
      // Corrupted v3 ciphertext when we already hold (scope, kid) must be dropped, NOT kept in locked.
      final validTask = await codec.encode(
        Operation.set(id: 'o4', entity: 'task', entityId: 't1', field: 'title', value: 'ok', ts: ts),
        dekScope,
        ring,
      );
      final corruptedTask = {
        ...validTask,
        'id': 'o5',
        'value': {...(validTask['value'] as Map), 'ct': b64(Uint8List(32))},
      };
      // Valid DEK-sealed write to keyTrustId still opens.
      final realTrust = await codec.encode(
        Operation.set(id: 'o6', entity: 'preference', entityId: keyTrustId, field: 'keys_initialized', value: true, ts: ts),
        dekScope,
        ring,
      );
      // Op sealed under a missing project key IS kept in locked.
      final otherPek = generateKey();
      final otherKid = projectKeyId(otherPek);
      final otherRing = Keyring(dek: dek)..addProjectKey('p2', otherKid, otherPek);
      final missingKeyOp = await codec.encode(
        Operation.set(id: 'o7', entity: 'task', entityId: 't2', field: 'title', value: 'secret', ts: ts),
        ScopeKey(otherPek, otherKid, const KeyScope.project('p2')),
        otherRing,
      );

      final report = DecodeReport();
      final decoded = await codec.decode(
        [delTrust, forgedTrust, forgedPersonal, corruptedTask, realTrust, missingKeyOp],
        ring,
        report: report,
      );
      expect(decoded.map((o) => o.id).toList(), ['o6']);
      expect(report.dropped, 4);
      expect(report.locked.map((w) => w['id']).toList(), ['o7']);
    });
  });

  group('C7: kindless contribute deletes and public plaintext forgedAccess', () {
    test('drops same-page kindless contribute delete on non-contributing kind and forged public field', () async {
      final codec = WireCodec(policy);
      final dek = generateKey();
      final pek = generateKey();
      final kid = projectKeyId(pek);
      final ring = Keyring(dek: dek)..addProjectKey('p1', kid, pek);
      final projScope = ScopeKey(pek, kid, const KeyScope.project('p1'));

      final kindlessDel = {
        'id': 'd1',
        'entity': 'todo.sealed',
        'entity_id': 't1',
        'scope': 'p1',
        'op': 'delete',
        'access': 'contribute',
        'ts': const Hlc(20, 0, node).toJson(),
      };
      final taskSet = await codec.encode(
        Operation.set(id: 's1', entity: 'task', entityId: 't1', field: 'title', value: 'keep me', ts: const Hlc(10, 0, node)),
        projScope,
        ring,
      );
      final forgedBlobSha = {
        'id': 'b1',
        'entity': 'todo.sealed',
        'entity_id': 'a1',
        'scope': 'p1',
        'op': 'set',
        'field': 'blob_sha',
        'value': 'deadbeef',
        'access': 'contribute',
        'ts': const Hlc(15, 0, node).toJson(),
      };

      final report = DecodeReport();
      final ops = await codec.decode([kindlessDel, taskSet, forgedBlobSha], ring, report: report);
      expect(ops.map((o) => o.id).toList(), ['s1']);
      expect(report.dropped, 2);
    });

    test('enforces forgedAccess on cross-page kindless contribute delete once entity kind resolves', () async {
      final dek = generateKey();
      final pek = generateKey();
      final kid = projectKeyId(pek);
      final ring = Keyring(dek: dek)..addProjectKey('p1', kid, pek);
      final codec = WireCodec(policy);
      final projScope = ScopeKey(pek, kid, const KeyScope.project('p1'));

      final taskSet = await codec.encode(
        Operation.set(id: 's1', entity: 'task', entityId: 't1', field: 'title', value: 'alive', ts: const Hlc(10, 0, node)),
        projScope,
        ring,
      );
      final commentSet = await codec.encode(
        Operation.set(id: 's2', entity: 'comment', entityId: 'c1', field: 'body', value: 'gone', ts: const Hlc(10, 0, node)),
        projScope,
        ring,
      );
      var pullCall = 0;
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/pull') {
            pullCall++;
            if (pullCall == 1) {
              return _jsonRes({
                'cursor': 2,
                'operations': [
                  {
                    'id': 'd-task',
                    'entity': 'todo.sealed',
                    'entity_id': 't1',
                    'scope': 'p1',
                    'op': 'delete',
                    'access': 'contribute',
                    'ts': const Hlc(20, 0, node).toJson(),
                  },
                  {
                    'id': 'd-comment',
                    'entity': 'todo.sealed',
                    'entity_id': 'c1',
                    'scope': 'p1',
                    'op': 'delete',
                    'access': 'contribute',
                    'ts': const Hlc(20, 0, node).toJson(),
                  },
                ],
              });
            }
            if (pullCall == 2) {
              return _jsonRes({
                'cursor': 3,
                'operations': [taskSet, commentSet],
              });
            }
            return _jsonRes({'cursor': 3, 'operations': []});
          }
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );

      final state = SyncState(userId: userId, node: node)..cursor = 1;
      final engine = SyncEngine(host: _MemHost(), api: api, keyring: ring, state: state, policy: policy);
      await engine.sync();
      expect(engine.phase, SyncPhase.idle);
      // Forged contribute delete for 'task' was dropped -> task is alive.
      expect(state.entities['t1']?.lww.deleted, isFalse);
      expect(state.entities['t1']?.lww.visible['title'], 'alive');
      // Legitimate contribute delete for 'comment' was applied -> comment is deleted.
      expect(state.entities['c1']?.lww.deleted, isTrue);
    });
  });

  group('C5: initial sync pulls keyTrustId before hydrateKeys and revives locked ops', () {
    test('runs pull before hydrateKeys on cursor == 0 and revives locked ops without membership change', () async {
      final dek = generateKey();
      final pek = generateKey();
      final kid = projectKeyId(pek);
      final codec = WireCodec(policy);
      final dekScope = ScopeKey(dek, dekKeyId, const KeyScope.personal());
      final projScope = ScopeKey(pek, kid, const KeyScope.project('p1'));
      final fullRing = Keyring(dek: dek)..addProjectKey('p1', kid, pek);

      final trustOp = await codec.encode(
        Operation.set(
          id: 'o-trust',
          entity: 'preference',
          entityId: keyTrustId,
          field: 'keys_initialized',
          value: true,
          ts: const Hlc(1, 0, node),
        ),
        dekScope,
        fullRing,
      );
      final lockedTask = await codec.encode(
        Operation.set(id: 'o-task', entity: 'task', entityId: 't1', field: 'title', value: 'shared', ts: const Hlc(2, 0, node)),
        projScope,
        fullRing,
      );

      final events = <String>[];
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/snapshot') {
            events.add('snapshot');
            return _jsonRes({
              'cursor': 5,
              'operations': [trustOp, lockedTask],
            });
          }
          if (req.url.path == '/sync/pull') {
            events.add('pull');
            return _jsonRes({'cursor': 5, 'operations': []});
          }
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );

      final ring = Keyring(dek: dek);
      final state = SyncState(userId: userId, node: node);
      final host = _MemHost();
      final engine = SyncEngine(host: host, api: api, keyring: ring, state: state, policy: policy);
      bool? trustWasLoadedWhenHydrating;
      engine.hydrateKeys = () async {
        events.add('hydrate');
        trustWasLoadedWhenHydrating = engine.trustFields['keys_initialized'] == true;
        ring.addProjectKey('p1', kid, pek);
        return true;
      };

      await engine.sync();
      expect(engine.phase, SyncPhase.idle);
      expect(events, ['snapshot', 'pull', 'hydrate']);
      expect(trustWasLoadedWhenHydrating, isTrue);
      expect(engine.locked, 0);
      expect(state.entities['t1']?.lww.visible['title'], 'shared');
    });
  });

  group('C6 & B15: sharing delivery TOFU pinning and invite/accept ordering', () {
    test('invalid delivery signature does NOT persist identity or pq TOFU pins', () async {
      final recipientDek = generateKey();
      final recipientKp = await generateUserKeypair();
      final signerKp = await generateUserKeypair();
      final signerSigning = randomBytes(32);
      final signerSigningPub = await signingPublicKey(signerSigning);
      final pek = generateKey();
      final kid = projectKeyId(pek);
      final sealed = await sealKey(pek, recipientKp.publicKey);
      const signerId = '00000000-0000-4000-8000-000000000022';

      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/project-keys') {
            return _jsonRes({
              'keys': [
                {
                  'project_id': 'p1',
                  'key_id': kid,
                  'kind': 'sealed',
                  'encrypted_pek': sealed.toJson(),
                  'signed_by': signerId,
                  'signature': '00' * 64, // invalid Ed25519 signature
                  'signer_public_key': signerKp.publicKey,
                  'signer_signing_key': signerSigningPub,
                },
              ],
              'canonical': {'p1': kid},
            });
          }
          return _jsonRes({});
        }),
      );

      final ring = Keyring(dek: recipientDek, privateKey: recipientKp.secretKey, publicKey: recipientKp.publicKey);
      final state = SyncState(userId: userId, node: node)..cursor = 1;
      final engine = SyncEngine(host: _MemHost(), api: api, keyring: ring, state: state, policy: policy);
      engine.writeTrust('accepted:p1', true);
      final session = AccountSession(
        server: 'https://example.test',
        userId: userId,
        email: 'a@test',
        displayName: 'A',
        deviceId: node,
        accessToken: 't',
        refreshToken: 'r',
        dek: recipientDek,
        privateKey: recipientKp.secretKey,
        publicKey: recipientKp.publicKey,
      );
      final sharing = SharingService(api: api, engine: engine, session: session);
      await sharing.hydrate();

      expect(ring.projectKey('p1', kid), isNull);
      expect(engine.trustFields['identity:$signerId'], isNull);
      expect(engine.trustFields['pq:$signerId'], isNull);
      expect(engine.trustFields['pin:p1:$signerId'], isNull);
      expect(sharing.refused, isNotEmpty);
    });

    test('invite validates keys before creating server invite and accept writes trust only after API succeeds', () async {
      final dek = generateKey();
      final kp = await generateUserKeypair();
      var inviteCalled = false;
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/users/public-key') {
            return _jsonRes({'user_id': 'u2', 'public_key': kp.publicKey});
          }
          if (req.method == 'POST' && req.url.path == '/projects/p1/members') {
            inviteCalled = true;
            return _jsonRes({'user_id': 'u2', 'role': 'editor', 'state': 'pending'});
          }
          if (req.method == 'POST' && req.url.path == '/projects/p2/accept') {
            return _jsonRes({'error': 'invite_not_found'}, 404);
          }
          return _jsonRes({});
        }),
      );

      final ring = Keyring(dek: dek, privateKey: kp.secretKey, publicKey: kp.publicKey);
      final state = SyncState(userId: userId, node: node)..cursor = 1;
      final engine = SyncEngine(host: _MemHost(), api: api, keyring: ring, state: state, policy: policy);
      // Session without signingKey must fail before POST /projects/p1/members.
      final session = AccountSession(
        server: 'https://example.test',
        userId: userId,
        email: 'a@test',
        displayName: 'A',
        deviceId: node,
        accessToken: 't',
        refreshToken: 'r',
        dek: dek,
        privateKey: kp.secretKey,
        publicKey: kp.publicKey,
        signingKey: null,
      );
      final sharing = SharingService(api: api, engine: engine, session: session);
      await expectLater(sharing.invite('p1', 'b@test', 'editor'), throwsA(isA<ShareError>()));
      expect(inviteCalled, isFalse);

      await expectLater(sharing.accept('p2'), throwsA(isA<ApiError>()));
      expect(engine.trustFields['accepted:p2'], isNull);
    });
  });

  group('C11, B11, B12(1), B14: sync engine snapshot staging, scope unknown, and sync race', () {
    test('failed snapshot preserves local state & locked ops and skips push while resetPending', () async {
      final dek = generateKey();
      final ring = Keyring(dek: dek);
      final host = _MemHost()
        ..data = {
          'local-1': MappedEntity('task', {'title': 'unsynced'}),
        };
      var pushCalled = false;
      var snapshotCalls = 0;

      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/push') {
            pushCalled = true;
            return _jsonRes({'cursor': 10});
          }
          if (req.url.path == '/sync/snapshot') {
            snapshotCalls++;
            if (req.url.queryParameters['next'] == null) {
              return _jsonRes({'cursor': 10, 'operations': [], 'next': 'page-2'});
            }
            throw http.ClientException('connection reset');
          }
          return _jsonRes({'cursor': 10, 'operations': []});
        }),
      );

      final state = SyncState(userId: userId, node: node)
        ..cursor = 5
        ..resetPending = true;
      state.entities['existing'] = SyncedEntity('task')..lww.set('title', 'preserved', const Hlc(1, 0, node));
      state.locked.add({'id': 'locked-1', 'entity': 'todo.sealed'});

      // Verify resetPending persists across toJson/fromJson.
      final restored = SyncState.fromJson(state.toJson());
      expect(restored.resetPending, isTrue);

      final engine = SyncEngine(host: host, api: api, keyring: ring, state: restored, policy: policy);
      await engine.sync();

      expect(engine.phase, SyncPhase.offline);
      expect(pushCalled, isFalse);
      expect(snapshotCalls, 2);
      expect(restored.resetPending, isTrue);
      expect(restored.entities['existing']?.lww.visible['title'], 'preserved');
      expect(restored.locked, hasLength(1));
      expect(restored.cursor, 5);
    });

    test('B11: keyForEntity returns null when scope resolves to unknown', () {
      final dek = generateKey();
      final ring = Keyring(dek: dek);
      final state = SyncState(userId: userId, node: node);
      // Comment points at a task that does not exist locally yet -> resolveScope == 'unknown'.
      state.entities['c1'] = SyncedEntity('comment')..lww.set('task_id', 'missing-task', const Hlc(1, 0, node));
      final engine = SyncEngine(
        host: _MemHost(),
        api: AtlasApi('https://example.test', client: MockClient((_) async => _jsonRes({}))),
        keyring: ring,
        state: state,
        policy: policy,
      );
      expect(engine.keyForEntity('comment', 'c1'), isNull);
    });

    test('B12(1): kindless delete on journal.sealed does not store wire kind as real kind', () async {
      final dek = generateKey();
      final ring = Keyring(dek: dek);
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/pull') {
            return _jsonRes({
              'cursor': 2,
              'operations': [
                {
                  'id': 'jd1',
                  'entity': 'journal.sealed',
                  'entity_id': 'j1',
                  'scope': null,
                  'op': 'delete',
                  'ts': const Hlc(5, 0, node).toJson(),
                },
              ],
            });
          }
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );
      final state = SyncState(userId: userId, node: node)..cursor = 1;
      final engine = SyncEngine(host: _MemHost(), api: api, keyring: ring, state: state, policy: policy);
      await engine.sync();
      expect(state.entities['j1']?.kind, isNull);
      expect(state.entities['j1']?.lww.deleted, isTrue);
    });

    test('B14(1): resync does not throw when a follow-up sync is queued mid-round', () async {
      final dek = generateKey();
      final ring = Keyring(dek: dek);
      final firstSnapEntered = Completer<void>();
      final releaseFirstSnap = Completer<void>();
      var snaps = 0;

      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/snapshot') {
            snaps++;
            if (snaps == 1) {
              firstSnapEntered.complete();
              await releaseFirstSnap.future;
            }
            return _jsonRes({'cursor': 1, 'operations': []});
          }
          if (req.url.path == '/sync/pull') return _jsonRes({'cursor': 1, 'operations': []});
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );

      final state = SyncState(userId: userId, node: node);
      final engine = SyncEngine(host: _MemHost(), api: api, keyring: ring, state: state, policy: policy);

      final resyncFuture = engine.resync();
      await firstSnapEntered.future;
      // Queue a follow-up sync while resync's round is still running.
      final followUp = engine.sync();
      releaseFirstSnap.complete();

      // Must complete cleanly without StateError('sync did not finish').
      await resyncFuture;
      expect(engine.phase, SyncPhase.idle);
      await followUp;
      expect(engine.phase, SyncPhase.idle);
    });
  });

  group('B13: AtlasApi refresh races, exclusions, and blob 426', () {
    test('discards stale refresh result when logout/switch happens mid-refresh', () async {
      final refreshEntered = Completer<void>();
      final releaseRefresh = Completer<void>();
      var onTokensCalls = 0;

      final api = AtlasApi(
        'https://example.test',
        onTokens: (_) => onTokensCalls++,
        client: MockClient((req) async {
          if (req.url.path == '/auth/refresh') {
            refreshEntered.complete();
            await releaseRefresh.future;
            return _jsonRes({'access_token': 'stale-access', 'refresh_token': 'stale-refresh'});
          }
          return _jsonRes({'error': 'unauthorized'}, 401);
        }),
      )..setTokens('old-access', 'old-refresh');

      final pending = api.me();
      await refreshEntered.future;
      // User logs out (or switches account) while refresh is in flight.
      api.setTokens('new-account-access', 'new-account-refresh');
      releaseRefresh.complete();

      await expectLater(pending, throwsA(isA<ApiError>()));
      expect(api.accessToken, 'new-account-access');
      expect(api.refreshToken, 'new-account-refresh');
      expect(onTokensCalls, 0);
    });

    test('concurrent 401s perform only one refresh rotation', () async {
      var refreshCalls = 0;
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/auth/refresh') {
            refreshCalls++;
            await Future<void>.delayed(const Duration(milliseconds: 10));
            return _jsonRes({'access_token': 'fresh', 'refresh_token': 'fresh-r'});
          }
          if (req.headers['authorization'] == 'Bearer fresh') {
            return _jsonRes({'ok': true});
          }
          return _jsonRes({'error': 'expired'}, 401);
        }),
      )..setTokens('old', 'old-r');

      final results = await Future.wait([api.me(), api.me(), api.me()]);
      expect(results, hasLength(3));
      expect(refreshCalls, 1);
      expect(api.accessToken, 'fresh');
    });

    test('excludes cancel-deletion, passkeys/login, and api_token_expired from refresh retry', () async {
      var refreshCalls = 0;
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/auth/refresh') {
            refreshCalls++;
            return _jsonRes({'access_token': 'x', 'refresh_token': 'y'});
          }
          if (req.url.path == '/sync/pull') {
            return _jsonRes({'error': 'expired', 'code': 'api_token_expired'}, 401);
          }
          return _jsonRes({'error': 'unauthorized'}, 401);
        }),
      )..setTokens('a', 'r');

      await expectLater(api.cancelAccountDeletion('a@b', 'h'), throwsA(isA<ApiError>()));
      await expectLater(api.passkeyLogin({}), throwsA(isA<ApiError>()));
      await expectLater(api.pull(0), throwsA(isA<ApiError>()));
      expect(refreshCalls, 0);
    });

    test('reauthenticate 401 clears accessToken and calls onAuthExpired, and blob 426 throws UpgradeRequired', () async {
      var expired = false;
      final api = AtlasApi(
        'https://example.test',
        onAuthExpired: () => expired = true,
        reauthenticate: () async => throw ApiError(401, 'revoked'),
        client: MockClient((req) async {
          if (req.url.path.startsWith('/attachments/blobs/')) {
            return _jsonRes({'error': 'upgrade', 'min_protocol': 8}, 426);
          }
          return _jsonRes({'error': 'expired'}, 401);
        }),
      )..setTokens('tok', null);

      await expectLater(api.me(), throwsA(isA<ApiError>()));
      expect(api.accessToken, isNull);
      expect(expired, isTrue);

      await expectLater(api.getBlob('abc'), throwsA(isA<UpgradeRequired>().having((e) => e.minProtocol, 'minProtocol', 8)));
    });
  });

  group('Offline queueing, pull-before-push, tombstoned memberships, locked pruning & retired key delivery', () {
    test('SY-S-4: offline sync diffs local edits into outbox before network calls fail', () async {
      final dek = generateKey();
      final ring = Keyring(dek: dek);
      final host = _MemHost()
        ..data = {
          't1': MappedEntity('task', {'title': 'Offline task'}),
        };
      var now = 1000;
      final api = AtlasApi('https://example.test', client: MockClient((_) async => throw http.ClientException('offline')));
      final state = SyncState(userId: userId, node: node)..cursor = 1;
      final engine = SyncEngine(host: host, api: api, keyring: ring, state: state, policy: policy, clockMs: () => now)
        ..hydrateKeys = () async => throw NetworkError('offline');

      await engine.sync();
      expect(engine.phase, SyncPhase.offline);
      expect(engine.pending, 1);
      expect(state.outbox.single.ts.wallMs, 1000);
    });

    test('pull-before-push seals queued offline edit under remote shared project scope', () async {
      final dek = generateKey();
      final pek = generateKey();
      final kid = projectKeyId(pek);
      final ring = Keyring(dek: dek)
        ..addProjectKey('p1', kid, pek)
        ..setCanonical('p1', kid);
      final codec = WireCodec(policy);
      final projScope = ScopeKey(pek, kid, const KeyScope.project('p1'));

      final pushed = <Map<String, Object?>>[];
      final moveOp = await codec.encode(
        Operation.set(id: 'o-move', entity: 'task', entityId: 't1', field: 'project_id', value: 'p1', ts: const Hlc(20, 0, node)),
        projScope,
        ring,
      );
      final memberOps = [
        for (final f in {'project_id': 'p1', 'user_id': userId, 'state': 'active', 'role': 'owner'}.entries)
          {
            'id': 'm-${f.key}',
            'entity': 'project_member',
            'entity_id': 'pm-1',
            'scope': null,
            'op': 'set',
            'field': f.key,
            'value': f.value,
            'ts': const Hlc(15, 0, node).toJson(),
          },
      ];

      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/pull') {
            final since = int.parse(req.url.queryParameters['since'] ?? '0');
            return _jsonRes({
              'cursor': 2,
              'operations': since < 2 ? [...memberOps, moveOp] : <Object?>[],
            });
          }
          if (req.url.path == '/sync/push') {
            final body = jsonDecode(req.body) as Map;
            pushed.addAll((body['operations'] as List).cast<Map<String, Object?>>());
            return _jsonRes({'cursor': 3, 'applied': pushed.length});
          }
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );

      final host = _MemHost()
        ..data = {
          't1': MappedEntity('task', {'title': 'Task', 'notes': 'Offline note'}),
        };
      final state = SyncState(userId: userId, node: node)
        ..cursor = 1
        ..baseline = {
          't1': MappedEntity('task', {'title': 'Task', 'notes': ''}),
        };
      state.entities['t1'] = SyncedEntity('task')
        ..lww.set('title', 'Task', const Hlc(10, 0, node))
        ..lww.set('notes', '', const Hlc(10, 0, node));

      final engine = SyncEngine(host: host, api: api, keyring: ring, state: state, policy: policy, clockMs: () => 50);
      await engine.sync();

      expect(engine.phase, SyncPhase.idle);
      expect(pushed, hasLength(1));
      expect(pushed.single['scope'], 'p1');
    });

    test('SY-S-14: tombstoned project_member drops queued left-project ops and prunes locked ops', () async {
      final dek = generateKey();
      final ring = Keyring(dek: dek);
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/pull') {
            final since = int.parse(req.url.queryParameters['since'] ?? '0');
            return _jsonRes({
              'cursor': 2,
              'operations': since < 2
                  ? [
                      {
                        'id': 'del-pm',
                        'entity': 'project_member',
                        'entity_id': 'pm-1',
                        'scope': null,
                        'op': 'delete',
                        'ts': const Hlc(50, 0, node).toJson(),
                      },
                    ]
                  : <Object?>[],
            });
          }
          if (req.url.path == '/sync/snapshot') return _jsonRes({'cursor': 2, 'operations': <Object?>[]});
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );

      final host = _MemHost()
        ..data = {
          't1': MappedEntity('task', {'title': 'Queued offline', 'project_id': 'p1'}),
        };
      final state = SyncState(userId: userId, node: node)..cursor = 1;
      state.entities['pm-1'] = SyncedEntity('project_member')
        ..lww.set('project_id', 'p1', const Hlc(1, 0, node))
        ..lww.set('user_id', userId, const Hlc(1, 0, node))
        ..lww.set('state', 'active', const Hlc(1, 0, node));
      state.locked.add({
        'id': 'lk-1',
        'entity': 'todo.sealed',
        'entity_id': 't-other',
        'scope': 'p1',
        'op': 'set',
        'field': '00' * 16,
        'value': {'__enc': 3, 'kid': 'k1', 'iv': 'aa', 'ct': 'bb'},
        'ts': const Hlc(10, 0, node).toJson(),
      });

      final engine = SyncEngine(host: host, api: api, keyring: ring, state: state, policy: policy, clockMs: () => 100);
      await engine.sync();

      expect(engine.phase, SyncPhase.idle);
      expect(engine.pending, 0);
      expect(state.leftDiscarded, greaterThan(0));
      expect(state.rejected, isEmpty);
      expect(engine.locked, 0);
      expect(host.data.containsKey('t1'), isFalse);
    });

    test('invite delivers retired keys and deliverMissingKeys delivers only to pinned members', () async {
      final ownerDek = generateKey();
      final ownerKp = await generateUserKeypair();
      final ownerSigning = randomBytes(32);
      final guestKp = await generateUserKeypair();
      final unpinnedKp = await generateUserKeypair();
      final k1 = generateKey(), k1Id = projectKeyId(k1);
      final k2 = generateKey(), k2Id = projectKeyId(k2);
      final delivered = <(String, String)>[];

      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/users/public-key') {
            return _jsonRes({'user_id': 'guest', 'public_key': guestKp.publicKey});
          }
          if (req.url.path == '/project-keys') {
            return _jsonRes({
              'keys': <Object?>[],
              'canonical': {'p1': k2Id},
              'retired': {
                'p1': [k1Id],
              },
            });
          }
          if (req.method == 'POST' && req.url.path == '/projects/p1/members') {
            return _jsonRes({'user_id': 'guest', 'role': 'editor', 'state': 'pending'});
          }
          if (req.method == 'PUT' && req.url.path.startsWith('/projects/p1/member-keys/')) {
            final uid = req.url.pathSegments.last;
            final body = jsonDecode(req.body) as Map;
            delivered.add((uid, body['key_id'] as String));
            return _jsonRes({'ok': true});
          }
          if (req.url.path == '/project-keys/missing') {
            return _jsonRes([
              {'project_id': 'p1', 'user_id': 'guest', 'key_id': k1Id, 'public_key': guestKp.publicKey},
              {'project_id': 'p1', 'user_id': 'unpinned', 'key_id': k1Id, 'public_key': unpinnedKp.publicKey},
            ]);
          }
          if (req.url.path == '/sync/pull') return _jsonRes({'cursor': 1, 'operations': <Object?>[]});
          if (req.url.path == '/sync/push') return _jsonRes({'cursor': 1, 'applied': 0});
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );

      final ring = Keyring(dek: ownerDek, privateKey: ownerKp.secretKey, publicKey: ownerKp.publicKey, signingKey: ownerSigning)
        ..addProjectKey('p1', k1Id, k1)
        ..addProjectKey('p1', k2Id, k2)
        ..setCanonical('p1', k2Id);
      final state = SyncState(userId: userId, node: node)..cursor = 1;
      state.entities['pm-owner'] = SyncedEntity('project_member')
        ..lww.set('project_id', 'p1', const Hlc(1, 0, node))
        ..lww.set('user_id', userId, const Hlc(1, 0, node))
        ..lww.set('state', 'active', const Hlc(1, 0, node))
        ..lww.set('role', 'owner', const Hlc(1, 0, node));
      final engine = SyncEngine(host: _MemHost(), api: api, keyring: ring, state: state, policy: policy);
      engine.writeTrust('minted:p1', k2Id);
      final session = AccountSession(
        server: 'https://example.test',
        userId: userId,
        email: 'owner@test',
        displayName: 'Owner',
        deviceId: node,
        accessToken: 't',
        refreshToken: 'r',
        dek: ownerDek,
        privateKey: ownerKp.secretKey,
        publicKey: ownerKp.publicKey,
        signingKey: ownerSigning,
      );
      final sharing = SharingService(api: api, engine: engine, session: session);

      await sharing.invite('p1', 'guest@test', 'editor');
      expect(delivered, containsAll([('guest', k2Id), ('guest', k1Id)]));

      delivered.clear();
      final sent = await sharing.deliverMissingKeys();
      expect(sent, 1);
      expect(delivered, [('guest', k1Id)]);
    });

    test('SH-3: personal edit pulled while moving task to shared project is re-sealed under project key', () async {
      final dek = generateKey();
      final pek = generateKey();
      final kid = projectKeyId(pek);
      final ring = Keyring(dek: dek)
        ..addProjectKey('p1', kid, pek)
        ..setCanonical('p1', kid);
      final codec = WireCodec(policy);
      final personalEdit = await codec.encode(
        Operation.set(
          id: 'personal-est',
          entity: 'task',
          entityId: 't1',
          field: 'estimate_min',
          value: 90,
          ts: const Hlc(20, 0, 'other-dev'),
        ),
        ScopeKey(dek, dekKeyId, const KeyScope.personal()),
        ring,
      );
      final pushed = <Map<String, Object?>>[];
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/pull') {
            final since = int.parse(req.url.queryParameters['since'] ?? '0');
            return _jsonRes({
              'cursor': 2,
              'operations': since < 2 ? [personalEdit] : <Object?>[],
            });
          }
          if (req.url.path == '/sync/push') {
            final ops = (jsonDecode(req.body)['operations'] as List).cast<Map<String, Object?>>();
            pushed.addAll(ops);
            return _jsonRes({'cursor': 3, 'applied': ops.length});
          }
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );

      final host = _MemHost()
        ..data = {
          'p1': MappedEntity('project', {'name': 'Shared'}),
          't1': MappedEntity('task', {'title': 'Task', 'project_id': 'p1'}),
        };
      final state = SyncState(userId: userId, node: node)
        ..cursor = 1
        ..baseline = {
          'p1': MappedEntity('project', {'name': 'Shared'}),
          't1': MappedEntity('task', {'title': 'Task', 'project_id': null}),
        };
      state.entities['p1'] = SyncedEntity('project')..lww.set('name', 'Shared', const Hlc(5, 0, node));
      state.entities['pm-1'] = SyncedEntity('project_member')
        ..lww.set('project_id', 'p1', const Hlc(5, 0, node))
        ..lww.set('user_id', userId, const Hlc(5, 0, node))
        ..lww.set('role', 'owner', const Hlc(5, 0, node))
        ..lww.set('state', 'active', const Hlc(5, 0, node));
      state.entities['t1'] = SyncedEntity('task')
        ..lww.set('title', 'Task', const Hlc(10, 0, node))
        ..lww.set('project_id', null, const Hlc(10, 0, node));

      final engine = SyncEngine(host: host, api: api, keyring: ring, state: state, policy: policy, clockMs: () => 50);
      await engine.sync();

      expect(engine.phase, SyncPhase.idle);
      final decodedPushed = await codec.decode(pushed, ring);
      final estOp = decodedPushed.where((o) => o.entityId == 't1' && o.field == 'estimate_min').single;
      expect(estOp.value, 90);
      expect(estOp.scope, 'p1');
    });

    test('SY-S-14: 410 snapshot reset after removal drops queued task edit and comment instead of leaking to personal', () async {
      final dek = generateKey();
      final pek = generateKey();
      final kid = projectKeyId(pek);
      // After removal and restart, the keyring no longer holds p1's key.
      final ring = Keyring(dek: dek);
      final serverRing = Keyring(dek: dek)
        ..addProjectKey('p1', kid, pek)
        ..setCanonical('p1', kid);
      final codec = WireCodec(policy);
      final lockedTaskProj = await codec.encode(
        Operation.set(id: 'proj-link', entity: 'task', entityId: 't1', field: 'project_id', value: 'p1', ts: const Hlc(5, 0, node)),
        ScopeKey(pek, kid, const KeyScope.project('p1')),
        serverRing,
      );
      final pushed = <Map<String, Object?>>[];
      var snapshotCalls = 0;
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/pull') {
            final since = int.parse(req.url.queryParameters['since'] ?? '0');
            if (since < 10) return _jsonRes({'code': 'cursor_expired', 'error': 'cursor expired'}, 410);
            return _jsonRes({'cursor': 10, 'operations': <Object?>[]});
          }
          if (req.url.path == '/sync/snapshot') {
            snapshotCalls++;
            return _jsonRes({
              'cursor': 10,
              'operations': [
                lockedTaskProj,
                {
                  'id': 'del-t1',
                  'entity': 'todo.sealed',
                  'entity_id': 't1',
                  'scope': null,
                  'op': 'delete',
                  'ts': const Hlc(20, 0, 'srv').toJson(),
                },
                {
                  'id': 'pm-u',
                  'entity': 'project_member',
                  'entity_id': 'pm-1',
                  'scope': null,
                  'op': 'set',
                  'field': 'user_id',
                  'value': userId,
                  'ts': const Hlc(1, 0, 'srv').toJson(),
                },
                {
                  'id': 'pm-p',
                  'entity': 'project_member',
                  'entity_id': 'pm-1',
                  'scope': null,
                  'op': 'set',
                  'field': 'project_id',
                  'value': 'p1',
                  'ts': const Hlc(1, 0, 'srv').toJson(),
                },
                {
                  'id': 'pm-del',
                  'entity': 'project_member',
                  'entity_id': 'pm-1',
                  'scope': null,
                  'op': 'delete',
                  'ts': const Hlc(20, 0, 'srv').toJson(),
                },
              ],
            });
          }
          if (req.url.path == '/sync/push') {
            final ops = (jsonDecode(req.body)['operations'] as List).cast<Map<String, Object?>>();
            pushed.addAll(ops);
            return _jsonRes({'cursor': 11, 'applied': ops.length});
          }
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );

      final host = _MemHost()
        ..data = {
          't1': MappedEntity('task', {'title': 'Shared task', 'notes': 'Offline edit', 'project_id': 'p1'}),
          'c1': MappedEntity('comment', {'task_id': 't1', 'body': 'Offline comment'}),
        };
      final state = SyncState(userId: userId, node: node)
        ..cursor = 1
        ..baseline = {
          't1': MappedEntity('task', {'title': 'Shared task', 'notes': '', 'project_id': 'p1'}),
        };
      state.entities['pm-1'] = SyncedEntity('project_member')
        ..lww.set('project_id', 'p1', const Hlc(1, 0, 'srv'))
        ..lww.set('user_id', userId, const Hlc(1, 0, 'srv'))
        ..lww.set('state', 'active', const Hlc(1, 0, 'srv'));
      state.entities['t1'] = SyncedEntity('task')
        ..lww.set('title', 'Shared task', const Hlc(5, 0, node))
        ..lww.set('notes', '', const Hlc(5, 0, node))
        ..lww.set('project_id', 'p1', const Hlc(5, 0, node));

      final engine = SyncEngine(host: host, api: api, keyring: ring, state: state, policy: policy, clockMs: () => 50);
      await engine.sync();

      expect(engine.phase, SyncPhase.idle);
      expect(snapshotCalls, greaterThanOrEqualTo(2));
      expect(pushed, isEmpty);
      expect(state.leftDiscarded, greaterThan(0));
      expect(host.data.containsKey('c1'), isFalse);
      expect(host.data.containsKey('t1'), isFalse);
    });

    test('SY-S-13 / SY-S-14: rejected task move defers queued comment until undo snapshot drops it', () async {
      final dek = generateKey();
      final ring = Keyring(dek: dek);
      final pushedIds = <String>[];
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/pull') return _jsonRes({'cursor': 2, 'operations': <Object?>[]});
          if (req.url.path == '/sync/snapshot') {
            return _jsonRes({
              'cursor': 2,
              'operations': [
                {
                  'id': 'del-t1',
                  'entity': 'todo.sealed',
                  'entity_id': 't1',
                  'scope': null,
                  'op': 'delete',
                  'ts': const Hlc(20, 0, 'srv').toJson(),
                },
              ],
            });
          }
          if (req.url.path == '/sync/push') {
            final ops = (jsonDecode(req.body)['operations'] as List).cast<Map<String, Object?>>();
            if (ops.any((o) => o['entity_id'] == 't1')) {
              return _jsonRes({'error': 'this item was moved to a project you are not a member of'}, 403);
            }
            for (final o in ops) {
              pushedIds.add(o['entity_id'] as String);
            }
            return _jsonRes({'cursor': 3, 'applied': ops.length});
          }
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );

      final host = _MemHost()
        ..data = {
          't1': MappedEntity('task', {'title': 'Revoked task', 'project_id': null}),
          'c1': MappedEntity('comment', {'task_id': 't1', 'body': 'Offline comment'}),
        };
      final state = SyncState(userId: userId, node: node)..cursor = 2;
      state.entities['t1'] = SyncedEntity('task')
        ..lww.set('title', 'Revoked task', const Hlc(5, 0, node))
        ..lww.set('project_id', null, const Hlc(30, 0, node));
      state.entities['c1'] = SyncedEntity('comment')
        ..lww.set('task_id', 't1', const Hlc(25, 0, node))
        ..lww.set('body', 'Offline comment', const Hlc(25, 0, node));
      // Comment was queued BEFORE the task move (as happens when commenting then moving offline).
      state.outbox.addAll([
        Operation.set(id: 'op-c-link', entity: 'comment', entityId: 'c1', field: 'task_id', value: 't1', ts: const Hlc(25, 0, node)),
        Operation.set(
          id: 'op-c-body',
          entity: 'comment',
          entityId: 'c1',
          field: 'body',
          value: 'Offline comment',
          ts: const Hlc(25, 0, node),
        ),
        Operation.set(id: 'op-t-move', entity: 'task', entityId: 't1', field: 'project_id', value: null, ts: const Hlc(30, 0, node)),
      ]);
      state.baseline = {...host.data};

      final engine = SyncEngine(host: host, api: api, keyring: ring, state: state, policy: policy, clockMs: () => 50);
      await engine.sync();

      expect(engine.phase, SyncPhase.idle);
      expect(pushedIds, isNot(contains('c1')));
      expect(engine.pending, 0);
      expect(host.data.containsKey('c1'), isFalse);
      expect(host.data.containsKey('t1'), isFalse);
    });

    test('SY-S-13: a refused edit undone keeps the comment it held back and an edit made meanwhile, in one round', () async {
      final pek = generateKey();
      final kid = projectKeyId(pek);
      final ring = Keyring(dek: generateKey())
        ..addProjectKey('p1', kid, pek)
        ..setCanonical('p1', kid);
      const srvTs = Hlc(1, 0, 'srv');
      final codec = WireCodec(policy);
      final key = ScopeKey(pek, kid, const KeyScope.project('p1'));
      final serverOps = [
        for (final f in {'title': 'Plan', 'project_id': 'p1'}.entries)
          await codec.encode(
            Operation.set(id: 's-${f.key}', entity: 'task', entityId: 't1', field: f.key, value: f.value, ts: srvTs),
            key,
            ring,
          ),
        for (final f in {'project_id': 'p1', 'user_id': userId, 'role': 'commenter', 'state': 'active'}.entries)
          {
            'id': 'pm-${f.key}',
            'entity': 'project_member',
            'entity_id': 'pm-1',
            'scope': null,
            'op': 'set',
            'field': f.key,
            'value': f.value,
            'ts': srvTs.toJson(),
          },
      ];
      final host = _MemHost()
        ..data = {
          't1': MappedEntity('task', {'title': 'Refused title', 'project_id': 'p1'}),
          'c1': MappedEntity('comment', {'task_id': 't1', 'body': 'Still watching', 'author_id': userId}),
        };
      final pushed = <String>{};
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/pull') return _jsonRes({'cursor': 2, 'operations': <Object?>[]});
          if (req.url.path == '/sync/snapshot') {
            host.data['l1'] = MappedEntity('label', {'name': 'typed while it loaded'});
            return _jsonRes({'cursor': 2, 'operations': serverOps});
          }
          if (req.url.path == '/sync/push') {
            final ops = (jsonDecode(req.body)['operations'] as List).cast<Map<String, Object?>>();
            if (ops.any((o) => o['entity_id'] == 't1')) return _jsonRes({'error': 'requires editor role on this project'}, 403);
            pushed.addAll(ops.map((o) => o['entity_id'] as String));
            return _jsonRes({'cursor': 2, 'applied': ops.length});
          }
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );
      final state = SyncState(userId: userId, node: node)..cursor = 2;
      state.entities['t1'] = SyncedEntity('task')
        ..lww.set('title', 'Plan', srvTs)
        ..lww.set('project_id', 'p1', srvTs);
      state.entities['pm-1'] = SyncedEntity('project_member')
        ..lww.set('project_id', 'p1', srvTs)
        ..lww.set('user_id', userId, srvTs)
        ..lww.set('role', 'commenter', srvTs)
        ..lww.set('state', 'active', srvTs);
      state.baseline = {
        't1': MappedEntity('task', {'title': 'Plan', 'project_id': 'p1'}),
      };

      final engine = SyncEngine(host: host, api: api, keyring: ring, state: state, policy: policy, clockMs: () => 50);
      await engine.sync();

      expect(engine.phase, SyncPhase.idle);
      expect(engine.pending, 0);
      expect(pushed, {'c1', 'l1'});
      expect(host.data['t1']!.fields['title'], 'Plan');
      expect(host.data['c1']!.fields['body'], 'Still watching');
      expect(host.data['l1']!.fields['name'], 'typed while it loaded');
      expect(state.rejected.single.entityId, 't1');
    });

    test('SY-S-13: rejected new task drops its queued child activity instead of sticking in outbox', () async {
      final dek = generateKey();
      final pek = generateKey();
      final kid = projectKeyId(pek);
      final ring = Keyring(dek: dek)
        ..addProjectKey('p1', kid, pek)
        ..setCanonical('p1', kid);
      final api = AtlasApi(
        'https://example.test',
        client: MockClient((req) async {
          if (req.url.path == '/sync/pull') return _jsonRes({'cursor': 2, 'operations': <Object?>[]});
          if (req.url.path == '/sync/snapshot') return _jsonRes({'cursor': 2, 'operations': <Object?>[]});
          if (req.url.path == '/sync/push') {
            return _jsonRes({'error': 'requires editor role'}, 403);
          }
          if (req.url.path == '/sync/legacy/keys') return _jsonRes({'error': 'not found'}, 404);
          return _jsonRes({});
        }),
      );

      final host = _MemHost()
        ..data = {
          't-new': MappedEntity('task', {'title': 'Forbidden task', 'project_id': 'p1'}),
          'act-1': MappedEntity('activity', {'task_id': 't-new', 'kind': 'created', 'actor_id': userId}),
        };
      final state = SyncState(userId: userId, node: node)..cursor = 2;
      state.entities['pm-1'] = SyncedEntity('project_member')
        ..lww.set('project_id', 'p1', const Hlc(1, 0, 'srv'))
        ..lww.set('user_id', userId, const Hlc(1, 0, 'srv'))
        ..lww.set('role', 'commenter', const Hlc(1, 0, 'srv'))
        ..lww.set('state', 'active', const Hlc(1, 0, 'srv'));

      final engine = SyncEngine(host: host, api: api, keyring: ring, state: state, policy: policy, clockMs: () => 50);
      await engine.sync();

      expect(engine.phase, SyncPhase.idle);
      expect(engine.pending, 0);
      expect(state.leftDiscarded, 0);
      expect(state.rejected, isNotEmpty);
      expect(host.data.containsKey('t-new'), isFalse);
      expect(host.data.containsKey('act-1'), isFalse);
    });
  });
}
