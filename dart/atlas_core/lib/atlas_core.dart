// The Rust client core (atlas-bridge in ~/atlas, built by tool/build_core.sh): one JSON call
// surface, through dart:ffi on Android and desktop and through WebAssembly on the web.

import 'dart:convert';

import 'src/core_stub.dart' if (dart.library.ffi) 'src/core_io.dart' if (dart.library.js_interop) 'src/core_web.dart' as impl;

/// A call the core refused: a stable [code] (`crypto`, `bad_args`, …) and a message.
class CoreError implements Exception {
  const CoreError(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => 'CoreError($code): $message';
}

/// Waits until the core can answer (the web loads its WebAssembly first); call before [coreCall].
Future<void> coreReady() => impl.ready();

/// [coreCall] off the UI thread where the platform has threads (Argon2id takes ~100 ms).
Future<Object?> coreCallSlow(String method, [Map<String, Object?> args = const {}]) async {
  final out = jsonDecode(await impl.callSlow(method, jsonEncode(args))) as Map;
  if (out.containsKey('err')) {
    final e = out['err'] as Map;
    throw CoreError(e['code'] as String? ?? 'error', e['message'] as String? ?? '');
  }
  return out['ok'];
}

/// Runs [method] in the core with [args] (JSON values; bytes as base64) and returns its result.
/// Throws [CoreError].
Object? coreCall(String method, [Map<String, Object?> args = const {}]) {
  final out = jsonDecode(impl.call(method, jsonEncode(args))) as Map;
  if (out.containsKey('err')) {
    final e = out['err'] as Map;
    throw CoreError(e['code'] as String? ?? 'error', e['message'] as String? ?? '');
  }
  return out['ok'];
}
