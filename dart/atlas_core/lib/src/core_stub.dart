Future<void> ready() async {}
String call(String method, String args) => throw UnsupportedError('no client core on this platform');

Future<String> callSlow(String method, String args) async => call(method, args);
