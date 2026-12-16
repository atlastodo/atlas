// docs/releasing.md: an app depends on atlas_client alone, so it carries what a host needs of
// atlas_core.

import 'package:atlas_client/atlas_client.dart' as client;
import 'package:test/test.dart';

void main() {
  test('re-exports the core start-up and its error', () async {
    await client.coreReady();
    expect(const client.CoreError('crypto', 'x').code, 'crypto');
  });
}
