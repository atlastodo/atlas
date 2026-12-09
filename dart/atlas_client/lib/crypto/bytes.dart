// Byte helpers shared by the sync client: hex, base64 (standard and unpadded url-safe), UTF-8 and
// secure random bytes. After client-core's crypto/utils.ts.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

final _secure = Random.secure();

Uint8List randomBytes(int n) => Uint8List.fromList(List<int>.generate(n, (_) => _secure.nextInt(256)));

String bytesToHex(List<int> b) {
  final out = StringBuffer();
  for (final x in b) {
    out.write(x.toRadixString(16).padLeft(2, '0'));
  }
  return out.toString();
}

Uint8List hexToBytes(String hex) {
  if (hex.length.isOdd) throw const FormatException('odd-length hex');
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final v = int.tryParse(hex.substring(2 * i, 2 * i + 2), radix: 16);
    if (v == null) throw const FormatException('bad hex');
    out[i] = v;
  }
  return out;
}

Uint8List utf8Bytes(String s) => Uint8List.fromList(utf8.encode(s));
String utf8String(List<int> b) => utf8.decode(b);

String bytesToBase64(List<int> b) => base64.encode(b);
Uint8List base64ToBytes(String s) => base64.decode(s);

const _b64url = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';

/// Unpadded base64url, as WebAuthn JSON and API tokens carry binary.
String bytesToBase64Url(List<int> bytes) {
  final out = StringBuffer();
  for (var i = 0; i < bytes.length; i += 3) {
    final n = (bytes[i] << 16) | ((i + 1 < bytes.length ? bytes[i + 1] : 0) << 8) | (i + 2 < bytes.length ? bytes[i + 2] : 0);
    final chars = min(4, (((bytes.length - i) * 8) / 6).ceil());
    for (var c = 0; c < chars; c++) {
      out.write(_b64url[(n >> (18 - 6 * c)) & 63]);
    }
  }
  return out.toString();
}

/// Decodes unpadded base64url; null when [text] holds anything else.
Uint8List? base64UrlToBytes(String text) {
  final bytes = <int>[];
  var bits = 0, acc = 0;
  for (final ch in text.split('')) {
    final v = _b64url.indexOf(ch);
    if (v < 0) return null;
    acc = ((acc << 6) | v) & 0xffffff;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      bytes.add((acc >> bits) & 0xff);
    }
  }
  return Uint8List.fromList(bytes);
}

Uint8List concatBytes(List<List<int>> parts) {
  final out = BytesBuilder(copy: false);
  for (final p in parts) {
    out.add(p);
  }
  return out.toBytes();
}

bool bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}
