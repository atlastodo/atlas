// dart:ffi to libatlas_bridge: bundled with the app on Android (jniLibs) and Linux (lib/), and
// from native/linux-x64 in this repository for `flutter test` (ATLAS_BRIDGE_LIB overrides).

import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

typedef _CallC = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _Free = void Function(Pointer<Utf8>);

DynamicLibrary _open() {
  final env = Platform.environment['ATLAS_BRIDGE_LIB'];
  if (env != null && env.isNotEmpty) return DynamicLibrary.open(env);
  if (Platform.isAndroid) return DynamicLibrary.open('libatlas_bridge.so');
  if (Platform.isMacOS || Platform.isIOS) return DynamicLibrary.process();
  final name = Platform.isWindows ? 'atlas_bridge.dll' : 'libatlas_bridge.so';
  final exe = File(Platform.resolvedExecutable).parent.path;
  for (final p in ['$exe/lib/$name', 'native/linux-x64/$name', '${Directory.current.path}/native/linux-x64/$name']) {
    if (File(p).existsSync()) return DynamicLibrary.open(p);
  }
  return DynamicLibrary.open(name);
}

final _lib = _open();
final _call = _lib.lookupFunction<_CallC, _CallC>('atlas_bridge_call');
final _free = _lib.lookupFunction<_FreeC, _Free>('atlas_bridge_free');

Future<void> ready() async {}

String call(String method, String args) {
  final m = method.toNativeUtf8();
  Pointer<Utf8>? a;
  try {
    a = args.toNativeUtf8();
    final out = _call(m, a);
    try {
      return out.toDartString();
    } finally {
      _free(out);
    }
  } finally {
    malloc.free(m);
    if (a != null) malloc.free(a);
  }
}

Future<String> callSlow(String method, String args) => Isolate.run(() => call(method, args));
