// Synchronous hashes, HMAC and HKDF (RFC 5869) over package:crypto. HKDF here matches noble's
// `hkdf(sha256, ikm, salt, info, len)`, where an absent salt is hash-length zeros.

import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;

Uint8List sha256(List<int> data) => Uint8List.fromList(c.sha256.convert(data).bytes);
Uint8List sha512(List<int> data) => Uint8List.fromList(c.sha512.convert(data).bytes);
Uint8List sha1(List<int> data) => Uint8List.fromList(c.sha1.convert(data).bytes);

Uint8List hmacSha256(List<int> key, List<int> data) => Uint8List.fromList(c.Hmac(c.sha256, key).convert(data).bytes);
Uint8List hmacSha512(List<int> key, List<int> data) => Uint8List.fromList(c.Hmac(c.sha512, key).convert(data).bytes);

/// HKDF-SHA256: extract with [salt] (zeros when null), expand with [info] to [length] bytes.
Uint8List hkdfSha256(List<int> ikm, {List<int>? salt, required List<int> info, int length = 32}) {
  final prk = hmacSha256(salt ?? Uint8List(32), ikm);
  final out = BytesBuilder();
  var t = Uint8List(0);
  for (var i = 1; out.length < length; i++) {
    t = hmacSha256(prk, [...t, ...info, i]);
    out.add(t);
  }
  return Uint8List.fromList(out.toBytes().sublist(0, length));
}
