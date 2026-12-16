/// A headless Atlas client: [TokenSession.connect] with a personal API token (`atlas_pat_…`), read
/// and write entities through [TokenSession.store], then [TokenSession.push]. Register the app's
/// definition (`registerApp` from package:atlas_client) before connecting.
library;

export 'package:atlas_client/crypto/api_token.dart' show InvalidApiToken;
export 'package:atlas_client/entity.dart' show MappedEntity;
export 'package:atlas_client/policy.dart' show AppDefinition, KindDefinition, ScopeLink, registerApp;

export 'src/memory_store.dart';
export 'src/session.dart';
