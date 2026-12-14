// An API-token session of the account's own key, the building block of a headless client: it
// opens a session with a personal API token, unwraps the keys the token carries, pulls the account
// into memory (decrypting it on this machine: the server only ever sees ciphertext) and loads the
// shared projects' keys. After @atlastodo/sdk's session.ts.

import 'dart:typed_data';

import 'package:atlas_client/account.dart';
import 'package:atlas_client/api.dart';
import 'package:atlas_client/crypto/api_token.dart';
import 'package:atlas_client/crypto/keys.dart';
import 'package:atlas_client/engine.dart';
import 'package:atlas_client/sharing.dart';
import 'package:atlas_client/wire.dart';
import 'package:atlas_core/atlas_core.dart';
import 'package:http/http.dart' as http;

import 'memory_store.dart';

/// A session that could not do what was asked: a stable [code] and a message.
class AtlasError implements Exception {
  const AtlasError(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => 'AtlasError($code): $message';
}

class TokenSession {
  TokenSession._(this.api, this.store, this.engine, this.keyring, this.userId, {required this.canWrite});

  final AtlasApi api;
  final MemoryStore store;
  final SyncEngine engine;
  final Keyring keyring;
  final String userId;

  /// Whether the API token allows writes; read-only tokens skip trust writes during [connect].
  final bool canWrite;

  /// Opens a session on [serverUrl] (an `/api` suffix is fine too) with [token], an `atlas_pat_…`
  /// token from Settings → API tokens, and pulls the account. Throws [InvalidApiToken] for a
  /// malformed token, [ApiError] for a refused one.
  static Future<TokenSession> connect({required String serverUrl, required String token, http.Client? client}) async {
    await coreReady();
    final parts = parseApiToken(token);
    final auth = deriveApiTokenKeys(parts).auth;
    final baseUrl = serverUrl.replaceAll(RegExp(r'/+$'), '');
    late final AtlasApi api;
    api = AtlasApi(
      baseUrl,
      client: client,
      // Token sessions have no refresh token: an expired one is opened again.
      reauthenticate: () async => (await api.openApiTokenSession(parts.id, auth))['access_token'] as String,
    );
    try {
      final session = await api.openApiTokenSession(parts.id, auth);
      api.setTokens(session['access_token'] as String, null);
      final userId = session['user_id'] as String;
      final canWrite = session['write'] != false;
      final keys = await unwrapApiTokenKeys(parts, userId, session);
      final publicKey = session['public_key'] as String?;
      Uint8List? signingKey;
      final wrappedSigning = session['encrypted_signing_key'], signingPublic = session['signing_public_key'];
      if (wrappedSigning is Map && signingPublic is String) {
        try {
          signingKey = await unwrapSigningKey(wrappedSigning, keys.dek, signingPublic);
        } catch (_) {
          // Only needed to rotate or deliver project keys, which a token session never does.
        }
      }
      final account = AccountSession(
        server: baseUrl,
        userId: userId,
        email: '',
        displayName: '',
        // The token id is this client's device: its HLC node and its session's device id.
        deviceId: parts.id,
        accessToken: session['access_token'] as String,
        refreshToken: '',
        dek: keys.dek,
        privateKey: keys.privateKey,
        publicKey: publicKey,
        signingKey: signingKey,
      );
      final keyring = account.keyring();
      final store = MemoryStore();
      final engine = SyncEngine(
        host: store,
        api: api,
        keyring: keyring,
        state: SyncState(userId: userId, node: parts.id),
      );
      final sharing = SharingService(api: api, engine: engine, session: account, readOnly: !canWrite);
      engine.hydrateKeys = () async {
        final added = await sharing.hydrate();
        if (canWrite) sharing.recordBaseline();
        return added;
      };
      final s = TokenSession._(api, store, engine, keyring, userId, canWrite: canWrite);
      await s.syncOrThrow();
      return s;
    } catch (_) {
      if (client == null) api.close();
      rethrow;
    }
  }

  /// Closes the underlying HTTP client.
  void close() => api.close();

  /// One sync round; throws [AtlasError] when it did not complete.
  Future<void> syncOrThrow() async {
    await engine.sync();
    switch (engine.phase) {
      case SyncPhase.offline:
        throw AtlasError('offline', 'the server did not answer: ${engine.lastError}');
      case SyncPhase.error:
        throw AtlasError('sync_failed', '${engine.lastError}');
      case SyncPhase.idle || SyncPhase.syncing:
        return;
    }
  }

  /// Pushes pending writes; throws when any did not reach the server.
  Future<void> push() async {
    await syncOrThrow();
    final pending = engine.state.outbox.length;
    if (pending > 0) {
      throw AtlasError('not_pushed', '$pending change(s) did not reach the server (a shared project whose key is missing?)');
    }
  }

  /// The server cursor this session has pulled up to.
  int get cursor => engine.state.cursor;
}
