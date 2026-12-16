// Personal API tokens (`atlas_pat_<base64url(id ‖ secret)>`), run by the Rust client core: the
// token's auth value and the wraps of the account keys it carries. After client-core's apiToken.ts.

import 'dart:typed_data';

import 'primitives.dart';

const apiTokenPrefix = 'atlas_pat_';

/// A token as made here: [token] is shown once; [id] is the server's id for it.
class ApiTokenParts {
  const ApiTokenParts(this.id, this.token);
  final String id;
  final String token;
}

class InvalidApiToken implements Exception {
  const InvalidApiToken();
  @override
  String toString() => 'not an Atlas API token';
}

ApiTokenParts generateApiToken() {
  final t = cryptoCall('generateApiToken', const {}) as Map;
  return ApiTokenParts(t['id'] as String, t['token'] as String);
}

String formatApiToken(ApiTokenParts p) => p.token;

ApiTokenParts parseApiToken(String token) {
  try {
    final t = cryptoCall('parseApiToken', {'token': token.trim()}) as Map;
    return ApiTokenParts(t['id'] as String, token.trim());
  } on CryptoFailure {
    throw const InvalidApiToken();
  }
}

({String auth, Uint8List wrapKey}) deriveApiTokenKeys(ApiTokenParts p) {
  final k = cryptoCall('deriveApiTokenKeys', {'token': p.token}) as Map;
  return (auth: k['auth'] as String, wrapKey: unb64(k['wrapKey']));
}

/// The account's DEK and X25519 private key wrapped for the token (`wrapped_dek`,
/// `wrapped_private_key`).
Future<Map<String, Object?>> wrapKeysForApiToken(
  ApiTokenParts p,
  String userId, {
  required List<int> dek,
  required List<int> privateKey,
}) async => (cryptoCall('wrapKeysForApiToken', {'token': p.token, 'userId': userId, 'dek': b64(dek), 'privateKey': b64(privateKey)}) as Map)
    .cast<String, Object?>();

Future<({Uint8List dek, Uint8List privateKey})> unwrapApiTokenKeys(ApiTokenParts p, String userId, Map wrapped) async {
  if (wrapped['wrapped_dek'] is! Map || wrapped['wrapped_private_key'] is! Map) {
    throw const CryptoFailure('this API token carries no todo key');
  }
  final k = cryptoCall('unwrapApiTokenKeys', {
    'token': p.token,
    'userId': userId,
    'wrapped_dek': wrapped['wrapped_dek'],
    'wrapped_private_key': wrapped['wrapped_private_key'],
  }) as Map;
  return (dek: unb64(k['dek']), privateKey: unb64(k['privateKey']));
}

Future<({Uint8List appKey, Uint8List privateKey})> unwrapApiTokenAppKeys(ApiTokenParts p, String userId, String app, Map wrapped) async {
  final k = cryptoCall('unwrapApiTokenAppKeys', {'token': p.token, 'userId': userId, 'app': app, 'wraps': wrapped}) as Map;
  return (appKey: unb64(k['appKey']), privateKey: unb64(k['privateKey']));
}
