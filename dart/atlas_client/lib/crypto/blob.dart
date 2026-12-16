// The attachment blob format, run by the Rust client core (client-core's crypto/blob.ts): a file
// sealed under its own key (AEK) in fixed-size chunks, each bound to its place and to whether it
// is the last. Older clients' single AES-GCM message is still read, never written.

import 'dart:typed_data';

import 'primitives.dart';

/// Verification failed (address, chunk, truncation or plain-sha mismatch): never trust the bytes.
class BlobIntegrityError implements Exception {
  const BlobIntegrityError(this.message);
  final String message;
  @override
  String toString() => 'BlobIntegrityError: $message';
}

const blobHeaderLength = 8 + 1 + 4 + 8;
const blobChunkSize = 64 * 1024;
const blobTagLength = 16;

int sealedBlobSize(int plainSize, [int chunkSize = blobChunkSize]) =>
    cryptoCall('sealedBlobSize', {'plainSize': plainSize, 'chunkSize': chunkSize}) as int;

int maxPlainSize(int blobSize, [int chunkSize = blobChunkSize]) =>
    cryptoCall('maxPlainSize', {'blobSize': blobSize, 'chunkSize': chunkSize}) as int;

void _checkKey(List<int> aek) {
  if (aek.length != 32) throw ArgumentError('AES-256 key must be 32 bytes, got ${aek.length}');
}

/// [plain] sealed under [aek]. [noncePrefix] and [chunkSize] only to reproduce a vector.
Future<Uint8List> sealBlob(List<int> aek, List<int> plain, {List<int>? noncePrefix, int chunkSize = blobChunkSize}) async {
  _checkKey(aek);
  return unb64(
    await cryptoCallSlow('sealBlob', {
      'aek': b64(aek),
      'data': b64(plain),
      'noncePrefix': ?(noncePrefix == null ? null : b64(noncePrefix)),
      'chunkSize': chunkSize,
    }),
  );
}

/// The plaintext of [blob]; throws [BlobIntegrityError] on any tamper, reorder, truncation or wrong
/// key, and when it does not hash to [expectedPlainSha].
Future<Uint8List> openBlob(List<int> aek, List<int> blob, {String? expectedPlainSha}) async {
  _checkKey(aek);
  try {
    return unb64(await cryptoCallSlow('openBlob', {'aek': b64(aek), 'blob': b64(blob), 'expectedPlainSha': expectedPlainSha}));
  } on CryptoFailure catch (e) {
    throw BlobIntegrityError(e.message.replaceFirst('blob integrity: ', ''));
  }
}
