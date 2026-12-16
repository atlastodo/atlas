// The Atlas server's HTTP API (spec/sync.md SY-A-*), after client-core's api.ts: auth, the root
// key, and sync push/pull/snapshot. Requests carry `x-atlas-sync-protocol: 7`; a 401 on a
// non-credential route rotates the refresh token once and retries.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

const syncProtocol = 7;

class ApiError implements Exception {
  ApiError(this.status, this.message, [this.body]);
  final int status;
  final String message;
  final Object? body;

  /// The server's machine-readable code (`body.code`), if any.
  String? get code => body is Map ? (body as Map)['code'] as String? : null;

  @override
  String toString() => 'ApiError($status, $message)';
}

/// The server needs a newer client (HTTP 426).
class UpgradeRequired extends ApiError {
  UpgradeRequired(this.minProtocol, Object? body) : super(426, 'upgrade required', body);
  final int? minProtocol;
}

/// SY-A-14: `GET /discovery`, client-core's `ServerDiscovery`.
class ServerDiscovery {
  const ServerDiscovery({
    required this.legacy,
    this.version,
    required this.protocolVersion,
    this.minProtocolVersion,
    this.capabilities = const [],
    this.apps = const [],
  });

  /// True when the server predates `/discovery`; the other fields are then assumed.
  final bool legacy;
  final String? version;
  final int protocolVersion;
  final int? minProtocolVersion;
  final List<String> capabilities;

  /// The ids of the apps the instance offers.
  final List<String> apps;

  /// What a server without `/discovery` is taken to be: protocol 1, nothing more, todo only.
  static const legacyServer = ServerDiscovery(legacy: true, protocolVersion: 1, apps: ['todo']);

  /// Reads a `/discovery` body; anything that is not one (an HTML page, say) is a legacy server.
  static ServerDiscovery parse(Object? body) {
    if (body is! Map) return legacyServer;
    final p = body['protocol_version'];
    if (p is! int || p < 1) return legacyServer;
    final min = body['min_protocol_version'];
    return ServerDiscovery(
      legacy: false,
      version: body['version'] is String ? body['version'] as String : null,
      protocolVersion: p,
      minProtocolVersion: min is int ? min : null,
      capabilities: [
        for (final c in body['capabilities'] as List? ?? const [])
          if (c is String) c,
      ],
      apps: [
        for (final a in body['apps'] as List? ?? const [])
          if (a is Map && a['id'] is String && a['version'] is int) a['id'] as String,
      ],
    );
  }

  bool offers(String capability) => capabilities.contains(capability);

  /// Why this server cannot serve a client of [minProtocol] using [app], or null when it can.
  ServerIncompatibility? incompatibility({int minProtocol = syncProtocol, String app = 'todo'}) {
    if (protocolVersion < minProtocol) return ServerIncompatibility.tooOld;
    if (!apps.contains(app)) return ServerIncompatibility.appMissing;
    return null;
  }
}

enum ServerIncompatibility { tooOld, appMissing }

class NetworkError implements Exception {
  NetworkError(this.message);
  final String message;
  @override
  String toString() => 'NetworkError: $message';
}

const _credentialPaths = {
  '/auth/login',
  '/auth/signup',
  '/auth/refresh',
  '/auth/logout',
  '/auth/recover',
  '/auth/recovery-keys',
  '/auth/salt',
  '/auth/api-token/session',
  '/auth/account/cancel-deletion',
  '/auth/passkeys/login',
};

class AuthTokens {
  const AuthTokens(this.access, this.refresh);
  final String access;
  final String refresh;
}

class AtlasApi {
  AtlasApi(
    String baseUrl, {
    http.Client? client,
    this.timeout = const Duration(seconds: 30),
    this.onTokens,
    this.onAuthExpired,
    this.reauthenticate,
  }) : baseUrl = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl,
       _http = client ?? http.Client();

  final String baseUrl;
  final http.Client _http;
  final Duration timeout;

  /// Called with each rotated token pair, to persist it.
  final void Function(AuthTokens tokens)? onTokens;

  /// The refresh token was refused: the session is over.
  final void Function()? onAuthExpired;

  /// A new access token when the current one expired and there is no refresh token (an API-token
  /// session opens its session again), as client-core's `reauthenticate`.
  final Future<String> Function()? reauthenticate;

  bool get _canRenew => refreshToken != null || reauthenticate != null;

  String? accessToken;
  String? refreshToken;
  int _sessionGen = 0;
  int _rotateCount = 0;
  Future<void>? _refreshing;

  void setTokens(String? access, String? refresh) {
    _sessionGen++;
    accessToken = access;
    refreshToken = refresh;
  }

  bool _shouldRetryAuth(ApiError e, [String? path]) =>
      e.status == 401 && e.code != 'api_token_expired' && _canRenew && (path == null || !_credentialPaths.contains(path.split('?').first));

  Future<bool> _renew(String? sentToken, int sentGen, int sentRotate) async {
    if (_sessionGen != sentGen) return false;
    // Another request already rotated the token while ours was in flight: skip double rotation.
    if (accessToken != null && (accessToken != sentToken || _rotateCount != sentRotate)) return true;
    await (_refreshing ??= _rotate(sentGen).whenComplete(() => _refreshing = null));
    return _sessionGen == sentGen && accessToken != null && (accessToken != sentToken || _rotateCount != sentRotate);
  }

  Future<Object?> _raw(String method, String path, [Object? body]) async {
    final headers = {
      'x-atlas-sync-protocol': '$syncProtocol',
      if (accessToken != null) 'authorization': 'Bearer $accessToken',
      if (body != null) 'content-type': 'application/json',
    };
    final req = http.Request(method, Uri.parse('$baseUrl$path'))..headers.addAll(headers);
    if (body != null) req.body = jsonEncode(body);
    final http.Response res;
    try {
      res = await http.Response.fromStream(await _http.send(req).timeout(timeout)).timeout(timeout);
    } on TimeoutException {
      throw NetworkError('Network request timed out after ${timeout.inMilliseconds}ms');
    } catch (e) {
      if (e is ApiError) rethrow;
      throw NetworkError('$e');
    }
    Object? data;
    if (res.body.isNotEmpty) {
      try {
        data = jsonDecode(res.body);
      } on FormatException {
        data = null;
      }
    }
    if (res.statusCode >= 400) {
      if (res.statusCode == 426) throw UpgradeRequired(data is Map ? data['min_protocol'] as int? : null, data);
      final msg = data is Map && data['error'] is String ? data['error'] as String : (res.reasonPhrase ?? 'HTTP ${res.statusCode}');
      throw ApiError(res.statusCode, msg, data);
    }
    return data;
  }

  Future<T> request<T>(String method, String path, [Object? body]) async {
    final sentToken = accessToken, sentGen = _sessionGen, sentRotate = _rotateCount;
    try {
      return await _raw(method, path, body) as T;
    } on ApiError catch (e) {
      if (_shouldRetryAuth(e, path) && await _renew(sentToken, sentGen, sentRotate)) {
        return await _raw(method, path, body) as T;
      }
      rethrow;
    }
  }

  Future<void> _rotate(int gen) async {
    final rt = refreshToken;
    if (rt == null) {
      try {
        final next = await reauthenticate!();
        if (_sessionGen != gen) return;
        accessToken = next;
        _rotateCount++;
      } on ApiError catch (e) {
        if (_sessionGen == gen && (e.status == 401 || e.status == 403)) {
          setTokens(null, null);
          onAuthExpired?.call();
        }
        rethrow;
      }
      return;
    }
    try {
      final auth = await _raw('POST', '/auth/refresh', {'refresh_token': rt}) as Map;
      if (_sessionGen != gen) return;
      accessToken = auth['access_token'] as String;
      refreshToken = auth['refresh_token'] as String;
      _rotateCount++;
      onTokens?.call(AuthTokens(accessToken!, refreshToken!));
    } on ApiError catch (e) {
      if (_sessionGen == gen && (e.status == 401 || e.status == 403)) {
        setTokens(null, null);
        onAuthExpired?.call();
      }
      rethrow;
    }
  }

  // ─── API tokens (SY-T-1) ────────────────────────────────────────────────────

  Future<List<Map>> listApiTokens() async => [for (final t in await request<List>('GET', '/auth/api-tokens')) t as Map];

  /// [payload] from `generateApiToken`, `deriveApiTokenKeys` and `wrapKeysForApiToken`.
  Future<Map> createApiToken(Map<String, Object?> payload) async => await request<Map>('POST', '/auth/api-tokens', payload);

  Future<void> revokeApiToken(String id) => request<Object?>('DELETE', '/auth/api-tokens/$id');

  /// A session from a token's id and auth value; no bearer needed.
  Future<Map> openApiTokenSession(String tokenId, String auth) async =>
      await request<Map>('POST', '/auth/api-token/session', {'token_id': tokenId, 'auth': auth});

  // ─── Attachment blobs (AT-2, AT-4) ──────────────────────────────────────────

  Future<http.Response> _blobRaw(String method, String path, [Uint8List? body]) async {
    final req = http.Request(method, Uri.parse('$baseUrl$path'))
      ..headers.addAll({
        'x-atlas-sync-protocol': '$syncProtocol',
        if (accessToken != null) 'authorization': 'Bearer $accessToken',
        if (body != null) 'content-type': 'application/octet-stream',
      });
    if (body != null) req.bodyBytes = body;
    final http.Response res;
    final blobTimeout = timeout * 4;
    try {
      res = await http.Response.fromStream(await _http.send(req).timeout(blobTimeout)).timeout(blobTimeout);
    } on TimeoutException {
      throw NetworkError('Blob request timed out');
    } catch (e) {
      throw NetworkError('$e');
    }
    if (res.statusCode >= 400) {
      Object? data;
      try {
        data = jsonDecode(res.body);
      } on FormatException {
        data = null;
      }
      if (res.statusCode == 426) throw UpgradeRequired(data is Map ? data['min_protocol'] as int? : null, data);
      final msg = data is Map && data['error'] is String ? data['error'] as String : (res.reasonPhrase ?? 'HTTP ${res.statusCode}');
      throw ApiError(res.statusCode, msg, data);
    }
    return res;
  }

  Future<http.Response> _blob(String method, String path, [Uint8List? body]) async {
    final sentToken = accessToken, sentGen = _sessionGen, sentRotate = _rotateCount;
    try {
      return await _blobRaw(method, path, body);
    } on ApiError catch (e) {
      if (_shouldRetryAuth(e) && await _renew(sentToken, sentGen, sentRotate)) {
        return _blobRaw(method, path, body);
      }
      rethrow;
    }
  }

  /// [sha] is the sha256 of the exact bytes (409 on a mismatch); true when newly stored.
  Future<bool> putBlob(String sha, Uint8List blob) async => (await _blob('PUT', '/attachments/blobs/$sha', blob)).statusCode == 201;

  /// 403 when no live attachment references it, 404 when it is gone.
  Future<Uint8List> getBlob(String sha) async => (await _blob('GET', '/attachments/blobs/$sha')).bodyBytes;

  /// The server's blob cap; null from a server too old to say.
  Future<int?> attachmentMaxBlobBytes() async {
    try {
      final j = await request<Map>('GET', '/attachments/config');
      return (j['max_blob_bytes'] as num?)?.toInt();
    } on ApiError {
      return null;
    }
  }

  // ─── Auth ──────────────────────────────────────────────────────────────────

  Future<Map> getSalt(String email) async => await request<Map>('GET', '/auth/salt?email=${Uri.encodeQueryComponent(email)}');
  Future<Map> signup(Map<String, Object?> body) async => await request<Map>('POST', '/auth/signup', body);
  Future<Map> login(String email, String authHash, {String? deviceName, String? installKey}) async => await request<Map>(
    'POST',
    '/auth/login',
    {'email': email, 'password': authHash, 'device_name': ?deviceName, 'install_key': ?installKey},
  );

  /// SY-A-12b: signs in to an account scheduled for deletion and cancels the deletion; answers as
  /// [login].
  Future<Map> cancelAccountDeletion(String email, String authHash, {String? deviceName, String? installKey}) async => await request<Map>(
    'POST',
    '/auth/account/cancel-deletion',
    {'email': email, 'password': authHash, 'device_name': ?deviceName, 'install_key': ?installKey},
  );

  /// SY-A-14: what the server is and offers (`GET /discovery`); a server without the route reads
  /// as [ServerDiscovery.legacyServer].
  Future<ServerDiscovery> discovery() async {
    try {
      return ServerDiscovery.parse(await request<Object?>('GET', '/discovery'));
    } on ApiError catch (e) {
      if (e.status == 404) return ServerDiscovery.legacyServer;
      rethrow;
    }
  }

  Future<void> logout() async {
    if (refreshToken == null) return;
    await request<Object?>('POST', '/auth/logout', {'refresh_token': refreshToken});
  }

  Future<Map> me() async => await request<Map>('GET', '/auth/me');
  Future<Map> getRecoveryKeys(String email) async =>
      await request<Map>('GET', '/auth/recovery-keys?email=${Uri.encodeQueryComponent(email)}');
  Future<void> recover(Map<String, Object?> body) => request<Object?>('POST', '/auth/recover', body);
  Future<void> changePassword(Map<String, Object?> body) => request<Object?>('POST', '/auth/change-password', body);
  Future<Map> getPqIdentity() async => await request<Map>('GET', '/auth/pq-identity');
  Future<void> putPqIdentity(String kemPublicKey, String pqSigningPublicKey, {String? currentPassword}) => request<Object?>(
    'PUT',
    '/auth/pq-identity',
    {'kem_public_key': kemPublicKey, 'pq_signing_public_key': pqSigningPublicKey, 'current_password': ?currentPassword},
  );
  Future<Map> getRootKey() async => await request<Map>('GET', '/auth/root-key');

  // ─── SH: sharing ────────────────────────────────────────────────────────────────────────────

  /// The account's public keys by email (404 when there is none).
  Future<Map> userPublicKey(String email) async => await request<Map>('GET', '/users/public-key?email=${Uri.encodeQueryComponent(email)}');

  /// This account's project key rows, plus the canonical and retired key ids per project.
  Future<Map> listProjectKeys() async => await request<Map>('GET', '/project-keys');

  /// Stores this account's own wrapped copy of a project key.
  Future<void> putProjectKey(String projectId, Map<String, Object?> encryptedPek, String keyId) =>
      request<Object?>('PUT', '/projects/$projectId/keys', {'encrypted_pek': encryptedPek, 'key_id': keyId});

  /// Delivers a project key sealed to a member, signed by this account.
  Future<void> putMemberProjectKey(String projectId, String memberId, Map<String, Object?> sealed, String keyId, String signature) =>
      request<Object?>('PUT', '/projects/$projectId/member-keys/$memberId', {
        'encrypted_pek': sealed,
        'key_id': keyId,
        'signature': signature,
      });

  Future<List<Map>> listMembers(String projectId) async => [
    for (final m in (await request<List>('GET', '/projects/$projectId/members'))) m as Map,
  ];

  /// Invites an existing account (owner only); 409 `already_member`.
  Future<Map> inviteMember(String projectId, String email, String role, {Map<String, Object?>? preview}) async =>
      await request<Map>('POST', '/projects/$projectId/members', {'email': email, 'role': role, 'preview': ?preview});

  Future<List<Map>> listInvites() async {
    final r = await request<Object?>('GET', '/invites');
    final list = r is Map ? r['invites'] : r;
    return [for (final i in (list as List? ?? const [])) i as Map];
  }

  Future<void> acceptInvite(String projectId) => request<Object?>('POST', '/projects/$projectId/accept');
  Future<void> declineInvite(String projectId) => request<Object?>('POST', '/projects/$projectId/decline');

  /// SH-10: an active member takes over a project whose owners are all scheduled for deletion.
  Future<Map> claimOwnership(String projectId) async => await request<Map>('POST', '/projects/$projectId/claim-ownership');
  Future<void> updateMemberRole(String projectId, String userId, String role) =>
      request<Object?>('PATCH', '/projects/$projectId/members/$userId', {'role': role});

  /// Removes a member (or, for oneself, leaves); the owners then rotate the key.
  Future<void> removeMember(String projectId, String userId) => request<Object?>('DELETE', '/projects/$projectId/members/$userId');

  /// Projects this account owns whose key must be rotated (`{project_id, request}`).
  Future<List<Map>> listKeyRotations() async => [for (final r in (await request<List>('GET', '/project-keys/rotations'))) r as Map];

  /// Active/pending members of projects this account owns who lack a wrapped copy of a canonical
  /// or retired project key (`{project_id, user_id, key_id, public_key, kem_public_key, pq_signing_public_key}`).
  Future<List<Map>> listMissingProjectKeys() async => [for (final m in (await request<List>('GET', '/project-keys/missing'))) m as Map];

  /// 409 `rotation_not_pending` when another owner rotated first.
  Future<void> completeKeyRotation(String projectId, String keyId, int request_) =>
      request<Object?>('POST', '/projects/$projectId/key-rotation', {'key_id': keyId, 'request': request_});

  // ─── SY-P: passkeys ─────────────────────────────────────────────────────────────────────────

  /// WebAuthn creation options for a passkey sign-up, for the account id the sign-up will use.
  Future<Map> passkeySignupOptions({required String userId, required String email, String displayName = ''}) async =>
      (await request<Map>('POST', '/auth/passkeys/signup/options', {
            'user_id': userId,
            'email': email,
            'display_name': displayName,
          }))['options']
          as Map;

  /// WebAuthn request options to confirm it is the owner with a passkey.
  Future<Map> passkeyReauthOptions() async => (await request<Map>('POST', '/auth/passkeys/reauth/options'))['options'] as Map;

  /// A single-use, five-minute `reauth_token` (in place of the password), and the passkey's slot.
  Future<Map> passkeyReauth(Map credential) async => await request<Map>('POST', '/auth/passkeys/reauth', {'credential': credential});

  /// Makes the account passkey-only; 409 `last_unlock_method` without a passkey.
  Future<void> removePassword(Map<String, Object?> proof) => request<Object?>('DELETE', '/auth/password', proof);

  /// WebAuthn creation options for adding a passkey to the signed-in account.
  Future<Map> passkeyRegisterOptions() async => (await request<Map>('POST', '/auth/passkeys/register/options'))['options'] as Map;

  /// Finishes adding a passkey; [proof] is `current_password` (the auth hash) or `reauth_token`.
  Future<Map> registerPasskey(Map<String, Object?> payload) async => await request<Map>('POST', '/auth/passkeys', payload);

  Future<List<Map>> listPasskeys() async {
    final r = await request<Object?>('GET', '/auth/passkeys');
    final list = r is Map ? r['passkeys'] : r;
    return [for (final p in (list as List? ?? const [])) p as Map];
  }

  Future<void> renamePasskey(String id, String name) => request<Object?>('PATCH', '/auth/passkeys/$id', {'name': name});

  /// 409 `last_unlock_method` for the last passkey of an account without a password.
  Future<void> removePasskey(String id, Map<String, Object?> proof) => request<Object?>('DELETE', '/auth/passkeys/$id', proof);

  /// WebAuthn request options for a passkey sign-in: discoverable, or naming [email]'s passkeys.
  Future<Map> passkeyLoginOptions([String? email]) async =>
      (await request<Map>('POST', '/auth/passkeys/login/options', {'email': ?email}))['options'] as Map;

  /// A session, plus `passkey` (the root key under its slot).
  Future<Map> passkeyLogin(Map credential, {String? deviceName, String? installKey}) async => await request<Map>(
    'POST',
    '/auth/passkeys/login',
    {'credential': credential, 'device_name': ?deviceName, 'install_key': ?installKey},
  );
  Future<void> migrateRootKey(Map<String, Object?> body) => request<Object?>('POST', '/auth/root-key', body);

  /// SY-A-10: the account's signed-in devices (a list; older servers wrapped it in `sessions`).
  Future<List> sessions() async {
    final r = await request<Object?>('GET', '/auth/sessions');
    return r is List ? r : (r is Map ? r['sessions'] as List? ?? const [] : const []);
  }

  /// The current device is refused (use [logout]).
  Future<void> revokeSession(String deviceId) => request<Object?>('DELETE', '/auth/sessions/$deviceId');
  Future<void> renameSession(String deviceId, String name) => request<Object?>('PATCH', '/auth/sessions/$deviceId', {'name': name});
  Future<void> putRecoveryRootKey(Map<String, Object?> body) => request<Object?>('PUT', '/auth/root-key/recovery', body);
  Future<void> replaceRecoveryKey(Map<String, Object?> body) => request<Object?>('POST', '/auth/recovery-key/replace', body);
  Future<void> revokeOtherSessions() => request<Object?>('POST', '/auth/sessions/revoke-others');
  Future<void> deleteAccount(Map<String, Object?> proof) => request<Object?>('DELETE', '/auth/account', proof);

  // ─── Sync ──────────────────────────────────────────────────────────────────

  /// Pushes wire ops; the server answers its new cursor and how many it applied.
  Future<Map> push(List<Map<String, Object?>> operations) async => await request<Map>('POST', '/sync/push', {'operations': operations});
  Future<Map> pull(int since) async => await request<Map>('GET', '/sync/pull?since=$since');

  /// SY-L-2: the protocol 6 entities this partition still holds, a page at a time.
  Future<Map> legacyKeys({String? next}) async =>
      await request<Map>('GET', '/sync/legacy/keys${next == null ? '' : '?next=${Uri.encodeQueryComponent(next)}'}');

  /// Drops re-encoded protocol 6 entities; answers how many the partition still held.
  Future<int> dropLegacy(List<Map<String, String>> keys) async =>
      ((await request<Map>('POST', '/sync/legacy/drop', {'entities': keys}))['dropped'] as num?)?.toInt() ?? 0;

  /// One page of the account's current state; `next` (absent on the last page) asks for the next.
  Future<Map> snapshot({String? next, int limit = 500}) async =>
      await request<Map>('GET', '/sync/snapshot?limit=$limit${next == null ? '' : '&next=${Uri.encodeQueryComponent(next)}'}');

  /// The URL of the realtime socket, with a single-use ticket.
  Future<Uri> wsUrl(int since) async {
    final ticket = (await request<Map>('POST', '/sync/ws-ticket'))['ticket'] as String;
    final base = Uri.parse(baseUrl);
    return base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      path: '${base.path}/sync/ws',
      queryParameters: {'ticket': ticket, 'since': '$since', 'protocol': '$syncProtocol'},
    );
  }

  void close() => _http.close();
}
