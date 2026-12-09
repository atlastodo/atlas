// SY-P: passkeys, after client-core's passkeys.ts (Atlas, AGPL-3.0-only). A passkey unlocks the
// account: its PRF output derives the key of its root key slot. The WebAuthn ceremony itself is the
// platform's (the browser's, Android's Credential Manager), behind [PasskeyAuthenticator]; options
// and responses travel as WebAuthn JSON.

import 'dart:typed_data';

import 'crypto/bytes.dart';
import 'crypto/passkey.dart';
import 'crypto/password.dart';

/// What a ceremony gave back: the credential as WebAuthn JSON and the PRF output, when there is one.
typedef PasskeyResult = ({Map<String, Object?> credential, Uint8List? prfOutput});

abstract class PasskeyAuthenticator {
  /// `navigator.credentials.create` with creation options as JSON.
  Future<PasskeyResult> create(Map options);

  /// `navigator.credentials.get` with request options as JSON.
  Future<PasskeyResult> get(Map options);
}

class PasskeyCancelled implements Exception {
  const PasskeyCancelled();
}

/// The passkey (or its authenticator) has no PRF: it cannot unlock the account's keys.
class PasskeyPrfUnsupported implements Exception {
  const PasskeyPrfUnsupported();
}

/// This device (or build) has no way to use passkeys.
class PasskeyUnavailable implements Exception {
  const PasskeyUnavailable();
}

/// No passkey on this device answers for this site.
class NoPasskey implements Exception {
  const NoPasskey();
}

/// The PRF output of `clientExtensionResults.prf.results.first`, when the response holds one.
Uint8List? prfOutputOf(Map credential) {
  final ext = credential['clientExtensionResults'];
  final first = ext is Map && ext['prf'] is Map && (ext['prf'] as Map)['results'] is Map
      ? ((ext['prf'] as Map)['results'] as Map)['first']
      : null;
  if (first is! String) return null;
  try {
    final b = decodeBase64Url(first);
    return b.length == 32 ? b : null;
  } on FormatException {
    return null;
  }
}

/// [credential] without its PRF output, which never leaves the device; a registration says PRF is on.
Map<String, Object?> withoutPrfOutput(Map credential, {required bool registration}) {
  final ext = {...?(credential['clientExtensionResults'] as Map?)}..remove('prf');
  return {
    ...credential.cast<String, Object?>(),
    'clientExtensionResults': {
      ...ext.cast<String, Object?>(),
      if (registration) 'prf': {'enabled': true},
    },
  };
}

/// A new credential's PRF output: from the creation when the authenticator gave one there, else
/// from one assertion with it.
Future<Uint8List> _prfOfNewCredential(PasskeyAuthenticator auth, Map options, PasskeyResult created) async {
  if (created.prfOutput != null) return created.prfOutput!;
  final ext = created.credential['clientExtensionResults'];
  final prf = ext is Map ? ext['prf'] : null;
  if (prf is Map && prf['enabled'] == false) throw const PasskeyPrfUnsupported();
  final extensions = options['extensions'];
  final prfIn = extensions is Map ? extensions['prf'] : null;
  final eval = prfIn is Map ? prfIn['eval'] : null;
  final first = eval is Map ? eval['first'] : null;
  if (first == null) throw const PasskeyPrfUnsupported();
  final response = created.credential['response'];
  final transports = response is Map ? response['transports'] : null;
  final got = await auth.get({
    'challenge': bytesToBase64Url(randomBytes(32)),
    'rpId': (options['rp'] as Map?)?['id'],
    'timeout': ?options['timeout'],
    'userVerification': 'required',
    'allowCredentials': [
      {'type': 'public-key', 'id': created.credential['rawId'], if (transports is List && transports.isNotEmpty) 'transports': transports},
    ],
    'extensions': {
      'prf': {
        'eval': {'first': first},
      },
    },
  });
  if (got.prfOutput == null) throw const PasskeyPrfUnsupported();
  return got.prfOutput!;
}

/// SY-P-1: a new passkey and [rootKey] wrapped under its slot.
Future<({Map<String, Object?> credential, Map<String, Object?> encryptedRootKey})> createPasskeySlot(
  PasskeyAuthenticator auth,
  Map options, {
  required Uint8List rootKey,
  required String userId,
}) async {
  final created = await auth.create(options);
  final prf = await _prfOfNewCredential(auth, options, created);
  final id = created.credential['rawId'] as String;
  final wrap = await wrapRootKey(rootKey, derivePasskeySlotKey(prf, id), userId, passkeySlot(id));
  return (credential: withoutPrfOutput(created.credential, registration: true), encryptedRootKey: wrap);
}

/// The root key in the slot a passkey sign-in handed back.
Future<Uint8List> openPasskeySlot(Map slot, Uint8List prfOutput, String userId) {
  final id = slot['credential_id'] as String;
  return unwrapRootKey(slot['encrypted_root_key'] as Map, derivePasskeySlotKey(prfOutput, id), userId, passkeySlot(id));
}
