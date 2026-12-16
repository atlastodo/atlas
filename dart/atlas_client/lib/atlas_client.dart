/// The Atlas sync client: the server API ([AtlasApi]), accounts ([AccountSession]), the field
/// policy and wire codec, the sync engine ([SyncEngine], driven by the app's [SyncHost]) and
/// sharing. Crypto runs in the client core (package:atlas_core), loaded by the host app: it calls
/// [coreReady] before anything else. An app depends on this package alone (docs/releasing.md).
library;

export 'package:atlas_core/atlas_core.dart' show CoreError, coreReady;

export 'account.dart';
export 'api.dart';
export 'engine.dart';
export 'entity.dart';
export 'hlc.dart';
export 'listeners.dart';
export 'passkeys.dart';
export 'policy.dart';
export 'sharing.dart';
export 'wire.dart';
