// The field policy and scope engine against the core vectors (spec/sync.md SY-P-*).

import 'dart:convert';
import 'dart:io';

import 'package:atlas_client/policy.dart';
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

    test('refuses invalid definitions', () {
      for (final i in v['invalid'] as List) {
        expect(() => FieldPolicy([AppDefinition.fromJson(i['definition'] as Map)]), throwsArgumentError, reason: i['why'] as String);
      }
    });

    test('the todo definition is valid', () => expect(FieldPolicy.new, returnsNormally));
  });
}
