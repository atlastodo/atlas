// The WebAssembly build of the core, loaded by web/index.html (`atlasCoreReady`, `atlasCore`).

import 'dart:js_interop';

@JS('atlasCoreReady')
external JSPromise<JSAny?>? get _ready;

@JS('atlasCore.call')
external JSString _call(JSString method, JSString args);

Future<void> ready() async {
  final p = _ready;
  if (p == null) throw StateError('web/index.html did not load the client core');
  await p.toDart;
}

String call(String method, String args) => _call(method.toJS, args.toJS).toDart;

Future<String> callSlow(String method, String args) async => call(method, args);
