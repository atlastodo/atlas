// Change listeners without Flutter: what the sync engine's observers subscribe to (a Flutter app
// forwards them to its own ChangeNotifier), and the log its failures go to.

import 'dart:developer' as developer;

/// `addListener`/`removeListener`/`notifyListeners`, as Flutter's ChangeNotifier offers them.
mixin Listeners {
  final _listeners = <void Function()>[];

  void addListener(void Function() listener) => _listeners.add(listener);

  void removeListener(void Function() listener) => _listeners.remove(listener);

  void notifyListeners() {
    for (final l in List.of(_listeners)) {
      l();
    }
  }
}

/// Where the client reports what it recovers from (a failed sync round). By default the
/// `dart:developer` log, which tools show and test output does not; a Flutter app may set it to
/// `debugPrint`.
void Function(String message) atlasLog = (message) => developer.log(message, name: 'atlas');
