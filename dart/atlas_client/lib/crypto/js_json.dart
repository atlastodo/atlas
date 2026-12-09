// JSON text exactly as JavaScript's JSON.stringify writes it.
//
// The sync protocol hashes and authenticates JSON text (field tags, AES-GCM associated data, the
// sealed plaintext), so the Dart client must produce the very bytes the TypeScript and Rust clients
// do. Dart's jsonEncode differs on numbers (1.0 → "1.0", JS writes "1") and on lone surrogates.

/// [value] as JSON.stringify(value) would write it. Maps keep their insertion order, as JS objects
/// with non-numeric keys do.
String jsStringify(Object? value) {
  final out = StringBuffer();
  _write(out, value);
  return out.toString();
}

void _write(StringBuffer out, Object? v) {
  switch (v) {
    case null:
      out.write('null');
    case bool b:
      out.write(b ? 'true' : 'false');
    case int i:
      out.write(i);
    case double d:
      out.write(jsNumber(d));
    case String s:
      _string(out, s);
    case List l:
      out.write('[');
      for (var i = 0; i < l.length; i++) {
        if (i > 0) out.write(',');
        _write(out, l[i]);
      }
      out.write(']');
    case Map m:
      out.write('{');
      var first = true;
      for (final e in m.entries) {
        if (e.value is Function) continue;
        if (!first) out.write(',');
        first = false;
        _string(out, e.key.toString());
        out.write(':');
        _write(out, e.value);
      }
      out.write('}');
    default:
      throw ArgumentError('not JSON: ${v.runtimeType}');
  }
}

/// A number as JS's Number.prototype.toString writes it (NaN and infinities become null).
String jsNumber(num n) {
  if (n is int) return n.toString();
  final d = n as double;
  if (d.isNaN || d.isInfinite) return 'null';
  if (d == 0) return '0';
  if (d == d.truncateToDouble() && d.abs() < 1e21) {
    // Integral: JS prints the digits without ".0". Below 2^53 the int is exact.
    if (d.abs() <= 9007199254740992) return d.toInt().toString();
    return _expandExponent(d.toString());
  }
  final s = d.toString(); // shortest round-trip digits, like JS
  // Dart writes 1e-7 as "1e-7" like JS, and very large as "1.2e+21" like JS.
  return s;
}

/// Dart prints large integral doubles as "1.2345678901234568e+20"; JS as "123456789012345680000".
String _expandExponent(String s) {
  final m = RegExp(r'^(-?)(\d)(?:\.(\d+))?e\+(\d+)$').firstMatch(s);
  if (m == null) return s.endsWith('.0') ? s.substring(0, s.length - 2) : s;
  final digits = '${m[2]}${m[3] ?? ''}';
  final exp = int.parse(m[4]!);
  return '${m[1]}${digits.padRight(exp + 1, '0')}';
}

void _string(StringBuffer out, String s) {
  out.write('"');
  final units = s.codeUnits;
  for (var i = 0; i < units.length; i++) {
    final c = units[i];
    switch (c) {
      case 0x22:
        out.write(r'\"');
      case 0x5c:
        out.write(r'\\');
      case 0x08:
        out.write(r'\b');
      case 0x0c:
        out.write(r'\f');
      case 0x0a:
        out.write(r'\n');
      case 0x0d:
        out.write(r'\r');
      case 0x09:
        out.write(r'\t');
      default:
        if (c < 0x20) {
          out.write('\\u${c.toRadixString(16).padLeft(4, '0')}');
        } else if (c >= 0xd800 && c <= 0xdbff) {
          // A high surrogate: kept when a low one follows, escaped when alone (ES2019).
          if (i + 1 < units.length && units[i + 1] >= 0xdc00 && units[i + 1] <= 0xdfff) {
            out.writeCharCode(c);
            out.writeCharCode(units[++i]);
          } else {
            out.write('\\u${c.toRadixString(16)}');
          }
        } else if (c >= 0xdc00 && c <= 0xdfff) {
          out.write('\\u${c.toRadixString(16)}');
        } else {
          out.writeCharCode(c);
        }
    }
  }
  out.write('"');
}
