// HLC ordering and per-field LWW against the core conflict vectors (spec/sync.md SY-C-*).

import 'dart:convert';
import 'dart:io';

import 'package:atlas_client/hlc.dart';
import 'package:test/test.dart';

const n1 = '00000000-0000-0000-0000-0000000000a1';

void main() {
  final scenarios = (jsonDecode(File('../../test-vectors/conflict_vectors.json').readAsStringSync())['scenarios'] as List).cast<Map>();

  LwwEntity apply(List<Map> ops) {
    final e = LwwEntity();
    for (final op in ops) {
      final ts = Hlc.fromJson(op['ts'] as Map);
      op['delete'] == true ? e.delete(ts) : e.set(op['field'] as String, op['value'], ts);
    }
    return e;
  }

  for (final s in scenarios) {
    test('conflict vector ${s['name']}: same result in every order', () {
      final ops = (s['ops'] as List).cast<Map>();
      final expected = s['expected'] as Map;
      final orders = [
        ops,
        ops.reversed.toList(),
        [...ops, ...ops],
        [...ops.skip(1), ...ops.take(1)],
      ];
      for (final order in orders) {
        final e = apply(order);
        expect(e.deleted, expected['deleted']);
        expect(e.visible, expected['fields']);
      }
    });
  }

  test('successor beats exactly its predecessor', () {
    const ts = Hlc(10, 0, '00000000-0000-0000-0000-0000000000af');
    expect(successorHlc(ts), const Hlc(10, 0, '00000000-0000-0000-0000-0000000000b0'));
    expect(successorHlc(const Hlc(1, 2, 'ffffffff-ffff-ffff-ffff-ffffffffffff')), const Hlc(1, 3, '00000000-0000-0000-0000-000000000000'));
    // B17: carrying past maxHlcCounter advances wallMs and resets counter to 0.
    for (final c in [maxHlcCounter, maxHlcCounter + 1]) {
      final atLimit = Hlc(5, c, 'ffffffff-ffff-ffff-ffff-ffffffffffff');
      final next = successorHlc(atLimit);
      expect(next > atLimit, isTrue);
      expect(next, const Hlc(6, 0, '00000000-0000-0000-0000-000000000000'));
    }
    expect(() => successorHlc(const Hlc(1, 0, 'device')), throwsArgumentError);
  });

  test('the clock is monotonic, follows remote stamps and carries the counter', () {
    final c = HlcClock(n1);
    expect(c.now(100), const Hlc(100, 0, n1));
    expect(c.now(100), const Hlc(100, 1, n1));
    expect(c.now(50), const Hlc(100, 2, n1)); // the wall clock went back: still ahead
    expect(c.update(const Hlc(200, 5, 'z'), 150), const Hlc(200, 6, n1));
    expect(c.update(const Hlc(200, 9, 'z'), 150), const Hlc(200, 10, n1));
    expect(c.now(300), const Hlc(300, 0, n1));
    c.rewind(const Hlc(400, maxHlcCounter, 'x'));
    expect(c.now(0), const Hlc(401, 0, n1));
  });
}
