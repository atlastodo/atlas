// The field policy and scope engine against the core vectors (spec/sync.md SY-P-*).

import 'dart:convert';
import 'dart:io';

import 'package:atlas_client/crypto/field.dart';
import 'package:atlas_client/crypto/keys.dart';
import 'package:atlas_client/hlc.dart';
import 'package:atlas_client/policy.dart';
import 'package:atlas_client/wire.dart';
import 'package:test/test.dart';

import 'support/todo_app.dart';

Map<String, dynamic> vectors(String name) => jsonDecode(File('../../test-vectors/$name.json').readAsStringSync()) as Map<String, dynamic>;

void main() {
  group('field policy vectors', () {
    final v = vectors('field_policy_vectors');
    final policy = FieldPolicy([todoApp]);
    test('wire kind, public, encrypted and legacy-encrypted per field', () {
      for (final f in v['fields'] as List) {
        final kind = f['entity'] as String, field = f['field'] as String;
        final why = '$kind.$field';
        expect(policy.wireKindOf(kind), f['wire'], reason: why);
        expect(policy.isPublicField(kind, field), f['public'], reason: why);
        expect(policy.shouldEncrypt(kind, field), f['encrypted'], reason: why);
        expect(policy.legacyEncrypted(kind, field), f['legacy_encrypted'], reason: why);
      }
    });
    test('token policies are the strictest of their apps', () {
      for (final t in v['token_policies'] as List) {
        expect(tokenPolicyFor((t['apps'] as List).cast()).toJson(), t['policy']);
      }
    });
    test('real kinds from wire kinds', () {
      expect(policy.realKindOf('todo.project'), 'project');
      expect(policy.realKindOf('todo.sealed'), isNull);
      expect(policy.realKindOf('project_member'), 'project_member');
      expect(policy.isLegacyWireKind('task'), isTrue);
      expect(policy.isLegacyWireKind('todo.sealed'), isFalse);
    });
  });

  group('scope rule vectors', () {
    final v = vectors('scope_rule_vectors');
    final policy = FieldPolicy([AppDefinition.fromJson(v['definition'] as Map)]);
    final store = {for (final e in v['store'] as List) '${e['kind']}/${e['id']}': e['fields'] as Map};

    test('wire kinds and actor fields', () {
      for (final w in v['wire'] as List) {
        expect(policy.wireKindOf(w['kind'] as String), w['wire'], reason: '${w['kind']}');
      }
      for (final a in v['actor_fields'] as List) {
        expect(policy.actorFieldOf(a['kind'] as String), a['field'], reason: '${a['kind']}');
      }
      expect(policy.linkFields.toList()..sort(), v['link_fields']);
      for (final a in v['access'] as List) {
        expect(policy.contributes(a['kind'] as String), a['access'] == 'contribute', reason: '${a['kind']}');
      }
      for (final s in v['served'] as List) {
        expect(!policy.forgedAccess(s['kind'] as String, s['access']), s['kept'], reason: '$s');
      }
    });

    test('resolves each case', () {
      for (final c in v['cases'] as List) {
        final got = policy.resolveScope(
          c['kind'] as String,
          c['id'] as String,
          rawField: (k, id, f) => store['$k/$id']?[f],
          exists: (k, id) => store.containsKey('$k/$id'),
        );
        expect(got, c['expected'], reason: '${c['kind']} ${c['id']}');
      }
    });

    // Decision 0008: a contributing kind's ops are marked, and an op served as a contribution
    // opens only as a contributing kind.
    test('a contribution opens only as a contributing kind', () async {
      final codec = WireCodec(policy);
      final ring = Keyring(dek: generateKey())..addProjectKey('p1', 'k1', generateKey());
      final k = ScopeKey(ring.projectKey('p1', 'k1')!, 'k1', const KeyScope.project('p1'));
      const ts = Hlc(5, 0, 'node');
      final comment = await codec.encode(
        Operation.set(id: 'o1', entity: 'comment', entityId: 'c1', field: 'body', value: 'hi', ts: ts),
        k,
        ring,
      );
      final task = await codec.encode(
        Operation.set(id: 'o2', entity: 'task', entityId: 't1', field: 'title', value: 'mine now', ts: ts),
        k,
        ring,
      );
      expect([comment['access'], task.containsKey('access')], ['contribute', false]);
      expect((await codec.decode([comment, task], ring)).map((o) => o.entity), ['comment', 'task']);
      final report = DecodeReport();
      final ops = await codec.decode(
        [
          comment,
          {...task, 'access': 'contribute'},
        ],
        ring,
        report: report,
      );
      expect(
        [ops.map((o) => o.entity).toList(), report.dropped],
        [
          ['comment'],
          1,
        ],
      );
    });

    test('refuses invalid definitions', () {
      for (final i in v['invalid'] as List) {
        expect(() => FieldPolicy([AppDefinition.fromJson(i['definition'] as Map)]), throwsArgumentError, reason: i['why'] as String);
      }
    });

    test('the todo definition is valid', () => expect(FieldPolicy.new, returnsNormally));
  });
}
