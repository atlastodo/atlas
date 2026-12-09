// A passkey's unlock slot, run by the Rust client core (client-core's crypto/passkey.ts): every
// passkey evaluates the same PRF input; the slot key is HKDF-SHA256 over the 32-byte PRF output,
// salted with the raw credential id. Pinned by test-vectors/passkey_vectors.json.

import 'dart:typed_data';

import 'bytes.dart';
import 'primitives.dart';

const passkeyPrfLabel = 'atlas-passkey-prf-v1';

/// The PRF input every passkey evaluates (32 bytes).
Uint8List passkeyPrfInput() => decodeBase64Url(passkeyPrfInputBase64Url());

/// The PRF input as WebAuthn JSON carries it (unpadded base64url).
String passkeyPrfInputBase64Url() => cryptoCall('passkeyPrfInput', const {}) as String;

/// A WebAuthn base64url field, padded or not; throws [FormatException] on anything else.
Uint8List decodeBase64Url(String text) {
  try {
    return unb64(cryptoCall('decodeBase64Url', {'text': text}));
  } on CryptoFailure {
    throw const FormatException('not base64url');
  }
}

/// A credential id as unpadded base64url, the form slots and the server use.
String normalizeCredentialId(String id) => bytesToBase64Url(decodeBase64Url(id));

/// The root key slot of a passkey.
String passkeySlot(String credentialId) => 'passkey:${normalizeCredentialId(credentialId)}';

/// The 32-byte key that wraps the root key in a passkey's slot.
Uint8List derivePasskeySlotKey(List<int> prfOutput, String credentialId) {
  if (prfOutput.length != 32) throw ArgumentError('a PRF output is 32 bytes');
  return unb64(cryptoCall('derivePasskeySlotKey', {'prfOutput': b64(prfOutput), 'credentialId': credentialId}));
}
