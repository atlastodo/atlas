// The binding itself: a call answers through the core, and a refusal arrives as a CoreError.

import 'package:atlas_core/atlas_core.dart';
import 'package:test/test.dart';

void main() {
  setUpAll(coreReady);

  test('answers a call', () {
    expect(coreCall('version'), containsPair('bridge', isA<int>()));
  });

  test('answers a call off the calling thread', () async {
    expect(await coreCallSlow('version'), coreCall('version'));
  });

  test('a refused call throws CoreError with its code', () {
    expect(() => coreCall('noSuchMethod'), throwsA(isA<CoreError>().having((e) => e.code, 'code', isNotEmpty)));
  });
}
