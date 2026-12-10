// Signing up and signing in (spec/sync.md SY-A-*), after atlas-todo's AuthContext (signup, login,
// resolveLoginCredential) and client-core's rootKey.ts (openAccountKeys, buildSignupRoot).
//
// The password never leaves the device: it derives a master key with the account's salt and KDF;
// HKDF splits that into the auth hash the server checks and the MEK that unwraps the account's keys.

import 'dart:typed_data';

import 'package:meta/meta.dart' show visibleForTesting;

import 'api.dart';
import 'crypto/bytes.dart';
import 'crypto/keys.dart';
import 'crypto/password.dart';
import 'crypto/pq.dart';
import 'crypto/primitives.dart';
import 'wire.dart';
import 'passkeys.dart';

/// A signed-in account: who, its tokens, and the keys it opened. Persisted by [toJson] (keys
/// included, as atlas-todo keeps them in the session) so the app stays unlocked across launches.
class AccountSession {
  AccountSession({
    required this.server,
    required this.userId,
    required this.email,
    required this.displayName,
    required this.deviceId,
    required this.accessToken,
    required this.refreshToken,
    required this.dek,
    required this.privateKey,
    required this.publicKey,
    this.signingKey,
    this.hasRecoveryKey,
  });

  final String server;
  final String userId;
  final String email;
  String displayName;
  final String deviceId;
  String accessToken;
  String refreshToken;
  final Uint8List dek;
  final Uint8List privateKey;
  final String? publicKey;
  final Uint8List? signingKey;
  bool? hasRecoveryKey;

  Keyring keyring() => Keyring(dek: dek, privateKey: privateKey, publicKey: publicKey, signingKey: signingKey);

  Map<String, Object?> toJson() => {
    'server': server,
    'userId': userId,
    'email': email,
    'displayName': displayName,
    'deviceId': deviceId,
    'accessToken': accessToken,
    'refreshToken': refreshToken,
    'dek': bytesToHex(dek),
    'privateKey': bytesToHex(privateKey),
    'publicKey': publicKey,
    if (signingKey != null) 'signingKey': bytesToHex(signingKey!),
    'hasRecoveryKey': hasRecoveryKey,
  };

  static AccountSession fromJson(Map j) => AccountSession(
    server: j['server'] as String,
    userId: j['userId'] as String,
    email: j['email'] as String,
    displayName: j['displayName'] as String? ?? '',
    deviceId: j['deviceId'] as String,
    accessToken: j['accessToken'] as String,
    refreshToken: j['refreshToken'] as String,
    dek: hexToBytes(j['dek'] as String),
    privateKey: hexToBytes(j['privateKey'] as String),
    publicKey: j['publicKey'] as String?,
    signingKey: j['signingKey'] == null ? null : hexToBytes(j['signingKey'] as String),
    hasRecoveryKey: j['hasRecoveryKey'] as bool?,
  );
}

/// A sign-up's result: the session and the recovery phrase to show once.
class SignupResult {
  const SignupResult(this.session, this.recoveryPhrase);
  final AccountSession session;
  final String recoveryPhrase;
}

/// The account predates end-to-end encryption and cannot sign in any more.
class LegacyAccount implements Exception {
  const LegacyAccount();
  @override
  String toString() => 'This account predates encryption and cannot sign in.';
}

/// SY-A-12b: the account is scheduled for deletion; signing in with `restore: true` cancels it.
class AccountScheduledForDeletion implements Exception {
  const AccountScheduledForDeletion(this.daysRemaining);
  final int daysRemaining;
  @override
  String toString() => 'This account is scheduled for deletion in $daysRemaining days.';
}

/// The password does not open the account's keys.
class WrongPassword implements Exception {
  const WrongPassword();
}

String normalizeEmail(String email) => email.trim().toLowerCase();

Future<SignupResult> signUp(
  AtlasApi api, {
  required String email,
  String? password,
  String displayName = '',
  String? invite,
  String? deviceName,

  /// The install key (docs/architecture.md, Accounts and sessions): this install's earlier
  /// sessions are signed out, so it stays one device.
  String? installKey,

  /// SY-P-4: instead of a password, a passkey (its slot holds the root key); [passkeyName] names it.
  PasskeyAuthenticator? passkey,
  String? passkeyName,
  @visibleForTesting PasswordKdf? kdfOverride,
  @visibleForTesting bool withRootKey = true,
}) async {
  email = normalizeEmail(email);
  final salt0 = await api.getSalt(email);
  final kdf = kdfOverride ?? kdfForNewCredential(salt0['kdf_version']);
  if ((password == null) == (passkey == null)) throw ArgumentError('a password or a passkey');
  final salt = generateSalt();
  final derived = password == null ? null : await deriveAuthAndMek(password, salt, kdf);
  final dek = generateKey();
  final identity = await generateUserKeypair();
  final signingSecret = randomBytes(32);
  final signingPublic = await signingPublicKey(signingSecret);
  final phrase = generateRecoveryPhrase();
  final recovery = await deriveRecoveryKeys(phrase, salt);
  final pq = await derivePqIdentity(dek);

  final userId = generateAccountId();
  final root = generateKey();
  Map<String, Object?>? passkeyPart;
  if (passkey != null) {
    final options = await api.passkeySignupOptions(userId: userId, email: email, displayName: displayName);
    final made = await createPasskeySlot(passkey, options, rootKey: root, userId: userId);
    passkeyPart = {
      'credential': made.credential,
      if (passkeyName != null && passkeyName.trim().isNotEmpty) 'name': passkeyName.trim(),
      'encrypted_root_key': made.encryptedRootKey,
    };
  }
  final body = <String, Object?>{
    'email': email,
    'password': ?derived?.authHash,
    'passkey': ?passkeyPart,
    'display_name': displayName,
    'invite': ?invite,
    'device_name': ?deviceName,
    'install_key': ?installKey,
    'salt': salt,
    'public_key': identity.publicKey,
    'recovery_public_key': recovery.auth.publicKey,
    if (derived != null) ...{
      'encrypted_dek': (await wrapKey(dek, derived.mek)).toJson(),
      'encrypted_private_key': (await wrapKey(identity.secretKey, derived.mek)).toJson(),
    },
    'recovery_encrypted_dek': (await wrapKey(dek, recovery.wrapKey)).toJson(),
    'recovery_encrypted_private_key': (await wrapKey(identity.secretKey, recovery.wrapKey)).toJson(),
    if (derived != null) ...kdf.toWire(),
    'signing_public_key': signingPublic,
    'encrypted_signing_key': await wrapSigningKey(signingSecret, dek),
    // SY-Q-1: the post-quantum keys, derived from the DEK and the phrase.
    'kem_public_key': pq.kemPublicKey,
    'pq_signing_public_key': pq.signingPublicKey,
    'recovery_kem_public_key': recovery.kemPublicKey,
    if (withRootKey) ...{
      'user_id': userId,
      if (derived != null) 'encrypted_root_key': await wrapRootKey(root, derived.mek, userId, 'password'),
      'recovery_encrypted_root_key': await wrapRootKey(root, recovery.wrapKey, userId, 'recovery'),
      'app_keys': [
        {
          'app': todoApp,
          'wrapped_key': await wrapAppKey(dek, root, userId, todoApp),
          'wrapped_private_key': await wrapAppPrivateKey(identity.secretKey, dek, userId, todoApp),
        },
      ],
    },
  };
  final auth = await api.signup(body);
  final session = _sessionOf(api, auth, dek: dek, privateKey: identity.secretKey, publicKey: identity.publicKey, signingKey: signingSecret);
  return SignupResult(session, phrase);
}

Future<AccountSession> signIn(
  AtlasApi api, {
  required String email,
  required String password,
  String? deviceName,
  String? installKey,
  bool restore = false,
}) async {
  email = normalizeEmail(email);
  final saltRes = await api.getSalt(email);
  if (saltRes['is_e2ee'] == false) throw const LegacyAccount();
  final kdf = kdfFromWire(saltRes['kdf_version'], saltRes['kdf_params']) ?? PasswordKdf.legacy;
  final salt = saltRes['salt'] as String?;
  if (salt == null) throw StateError('the server sent no salt for this account');
  final derived = await deriveAuthAndMek(password, salt, kdf);
  final Map auth;
  try {
    auth = restore
        ? await api.cancelAccountDeletion(email, derived.authHash, deviceName: deviceName, installKey: installKey)
        : await api.login(email, derived.authHash, deviceName: deviceName, installKey: installKey);
  } on ApiError catch (e) {
    final body = e.body;
    if (e.status == 403 && body is Map && body['error'] == 'account_scheduled_deletion') {
      throw AccountScheduledForDeletion((body['days_remaining'] as num?)?.toInt() ?? 0);
    }
    rethrow;
  }
  if (auth['encrypted_dek'] == null || auth['encrypted_private_key'] == null) throw const LegacyAccount();
  final keys = await openAccountKeys(auth, derived.mek);
  Uint8List? signing;
  final sk = auth['encrypted_signing_key'], spk = auth['signing_public_key'];
  if (sk is Map && spk is String) {
    try {
      signing = await unwrapSigningKey(sk, keys.dek, spk);
    } on CryptoFailure {
      signing = null;
    }
  }
  final session = _sessionOf(
    api,
    auth,
    dek: keys.dek,
    privateKey: keys.privateKey,
    publicKey: auth['public_key'] as String?,
    signingKey: signing,
  );
  await ensurePqIdentity(api, auth, keys.dek, currentPassword: derived.authHash);
  // SY-A-9: bring an older account up to date. Best effort: it works as it is meanwhile, and the
  // next sign-in tries again.
  try {
    await ensureRootKey(
      api,
      userId: session.userId,
      authHash: derived.authHash,
      mek: derived.mek,
      dek: keys.dek,
      privateKey: keys.privateKey,
    );
  } on Object {
    // Offline, or a server predating root keys.
  }
  if (!kdf.isCurrent) {
    try {
      await changePassword(api, session, current: password, next: password, kdfUpgrade: true);
    } on Object {
      // The old KDF keeps working; the next sign-in retries.
    }
  }
  return session;
}

/// SY-A-9: an account from before root keys gets one (under the password, sealed to the recovery
/// X-Wing key when the account has one, with the DEK as the todo app key); one whose recovery slot
/// is empty gets the root sealed into it. Another device migrating first wins.
Future<void> ensureRootKey(
  AtlasApi api, {
  required String userId,
  required String authHash,
  required Uint8List mek,
  required Uint8List dek,
  required Uint8List privateKey,
}) async {
  final Map st;
  try {
    st = await api.getRootKey();
  } on ApiError catch (e) {
    if (e.status == 404) return; // a server predating root keys
    rethrow;
  }
  final rpk = st['recovery_public_key'], rkpk = st['recovery_kem_public_key'];
  final hasRecoveryKeys = rpk is String && rkpk is String;
  if (st['has_root_key'] == false) {
    final root = generateKey();
    final body = <String, Object?>{
      'current_password': authHash,
      'encrypted_root_key': await wrapRootKey(root, mek, userId, 'password'),
      'app_keys': [
        {
          'app': todoApp,
          'wrapped_key': await wrapAppKey(dek, root, userId, todoApp),
          'wrapped_private_key': await wrapAppPrivateKey(privateKey, dek, userId, todoApp),
        },
      ],
      // Sealed only with X-Wing; without the post-quantum recovery key the slot waits for the phrase.
      if (hasRecoveryKeys) ...{
        'recovery_encrypted_root_key': await sealRootKeyPq(root, rkpk, userId),
        'recovery_public_key': rpk,
        'recovery_kem_public_key': rkpk,
      },
    };
    try {
      await api.migrateRootKey(body);
    } on ApiError catch (e) {
      if (e.code == 'root_key_exists') return; // another device migrated first: its root is the account's
      // atlas-server 0.1.22 caps a wrap at 1 KiB, which an X-Wing seal (~2.3 KiB) exceeds: migrate
      // without the recovery slot, which then waits for the phrase.
      if (e.status != 400 || !e.message.contains('recovery_encrypted_root_key')) rethrow;
      body
        ..remove('recovery_encrypted_root_key')
        ..remove('recovery_public_key')
        ..remove('recovery_kem_public_key');
      try {
        await api.migrateRootKey(body);
      } on ApiError catch (e2) {
        if (e2.code != 'root_key_exists') rethrow;
      }
    }
    return;
  }
  final slot = st['encrypted_root_key'];
  if (st['has_root_key'] == true && st['has_recovery_root_key'] == false && hasRecoveryKeys && slot is Map) {
    final root = await unwrapRootKey(slot, mek, userId, 'password');
    try {
      await api.putRecoveryRootKey({
        'current_password': authHash,
        'recovery_public_key': rpk,
        'recovery_kem_public_key': rkpk,
        'recovery_encrypted_root_key': await sealRootKeyPq(root, rkpk, userId),
      });
    } on ApiError catch (e) {
      // Already filled, or a server refusing the X-Wing seal's size (see above): nothing to do.
      if (e.code != 'key_already_stored' && !(e.status == 400 && e.message.contains('recovery_encrypted_root_key'))) rethrow;
    }
  }
}

/// SY-A-11: a new recovery phrase, registered for the signed-in account and returned to be shown
/// once; the old phrase stops working. [password] proves the account holder.
Future<String> replaceRecoveryPhrase(AtlasApi api, AccountSession session, OwnerProof proof) async {
  final salt = (await api.getSalt(session.email))['salt'] as String;
  final phrase = generateRecoveryPhrase();
  final recovery = await deriveRecoveryKeys(phrase, salt);
  final root = proof.root;
  await api.replaceRecoveryKey({
    ...proof.fields,
    'recovery_public_key': recovery.auth.publicKey,
    'recovery_kem_public_key': recovery.kemPublicKey,
    'recovery_encrypted_dek': (await wrapKey(session.dek, recovery.wrapKey)).toJson(),
    'recovery_encrypted_private_key': (await wrapKey(session.privateKey, recovery.wrapKey)).toJson(),
    if (root != null) 'recovery_encrypted_root_key': await wrapRootKey(root, recovery.wrapKey, session.userId, 'recovery'),
  });
  return phrase;
}

/// SY-A-12: schedules the account and its data for deletion (signing back in within 30 days
/// cancels). [proof] confirms the account holder.
Future<void> deleteAccount(AtlasApi api, AccountSession session, OwnerProof proof) async {
  final f = proof.fields;
  await api.deleteAccount({'password': ?f['current_password'], 'reauth_token': ?f['reauth_token']});
}

/// SY-P-5: proof that it is the account holder, for the routes that ask (`current_password` or a
/// passkey's `reauth_token`), with the root key when the proof opened it.
class OwnerProof {
  const OwnerProof(this.fields, this.root);
  final Map<String, Object?> fields;
  final Uint8List? root;
}

/// The password's proof; throws [WrongPassword] when it does not open the root key.
Future<OwnerProof> proveWithPassword(AtlasApi api, AccountSession session, String password) async {
  final saltRes = await api.getSalt(session.email);
  final salt = saltRes['salt'];
  if (salt is! String) throw const WrongPassword(); // a passkey-only account has no password
  final kdf = kdfFromWire(saltRes['kdf_version'], saltRes['kdf_params']) ?? PasswordKdf.legacy;
  final d = await deriveAuthAndMek(password, salt, kdf);
  Uint8List? root;
  try {
    final slot = (await api.getRootKey())['encrypted_root_key'];
    if (slot is Map) root = await unwrapRootKey(slot, d.mek, session.userId, 'password');
  } on CryptoFailure {
    throw const WrongPassword();
  } on ApiError catch (e) {
    if (e.status != 404) rethrow;
  }
  return OwnerProof({'current_password': d.authHash}, root);
}

/// A passkey's proof (a single-use, five-minute `reauth_token`); its PRF opens the root key.
Future<OwnerProof> proveWithPasskey(AtlasApi api, AccountSession session, PasskeyAuthenticator authenticator) async {
  final got = await authenticator.get(await api.passkeyReauthOptions());
  final res = await api.passkeyReauth(withoutPrfOutput(got.credential, registration: false));
  Uint8List? root;
  final slot = res['passkey'];
  if (got.prfOutput != null && slot is Map) {
    try {
      root = await openPasskeySlot(slot, got.prfOutput!, session.userId);
    } on Object {
      // A stale wrap: the proof still stands.
    }
  }
  return OwnerProof({'reauth_token': res['reauth_token']}, root);
}

/// SY-P-5: makes the account passkey-only; 409 `last_unlock_method` without a passkey.
Future<void> removePassword(AtlasApi api, OwnerProof proof) => api.removePassword(proof.fields);

/// What [ensurePqIdentity] found.
enum PqIdentityState { published, created, mismatch, unsupported }

/// SY-Q-2: makes sure the server publishes this account's post-quantum keys (derived from the
/// DEK, so every device agrees). A sign-in is the proof the first upload needs. Never throws: an
/// older server without the route is [PqIdentityState.unsupported], and a server holding other
/// keys is [PqIdentityState.mismatch] (nothing is signed with them).
Future<PqIdentityState> ensurePqIdentity(AtlasApi api, Map auth, Uint8List dek, {String? currentPassword}) async {
  try {
    final mine = await derivePqIdentity(dek);
    PqIdentityState? settle(Object? kem, Object? sig) {
      if (kem == null && sig == null) return null;
      return kem == mine.kemPublicKey && sig == mine.signingPublicKey ? PqIdentityState.published : PqIdentityState.mismatch;
    }

    final known = settle(auth['kem_public_key'], auth['pq_signing_public_key']);
    if (known != null) return known;
    try {
      await api.putPqIdentity(mine.kemPublicKey, mine.signingPublicKey, currentPassword: currentPassword);
      return PqIdentityState.created;
    } on ApiError catch (e) {
      if (e.status == 404 || e.status == 405) return PqIdentityState.unsupported;
      if (e.status == 409) {
        final stored = await api.getPqIdentity();
        return settle(stored['kem_public_key'], stored['pq_signing_public_key']) ?? PqIdentityState.mismatch;
      }
      return PqIdentityState.unsupported;
    }
  } on Object {
    return PqIdentityState.unsupported;
  }
}

/// The account's DEK and private key: through the root key's password slot when it opens, else
/// the legacy MEK wraps every account still has. Throws [WrongPassword] when neither opens.
Future<({Uint8List dek, Uint8List privateKey})> openAccountKeys(Map auth, Uint8List mek) async {
  final userId = (auth['user'] as Map)['id'] as String;
  final slot = auth['encrypted_root_key'];
  if (slot is Map) {
    try {
      final root = await unwrapRootKey(slot, mek, userId, 'password');
      final row = (auth['app_keys'] as List? ?? const []).cast<Map>().where((r) => r['app'] == todoApp).firstOrNull;
      if (row != null) {
        final dek = await unwrapAppKey(row['wrapped_key'] as Map, root, userId, todoApp);
        final wp = row['wrapped_private_key'];
        final pk = wp is Map
            ? await unwrapAppPrivateKey(wp, dek, userId, todoApp)
            : await unwrapKey(EncryptedPayload.fromJson(auth['encrypted_private_key'] as Map), mek);
        return (dek: dek, privateKey: pk);
      }
    } on CryptoFailure {
      // A stale or damaged root slot: the legacy wraps hold the same keys.
    }
  }
  try {
    return (
      dek: await unwrapKey(EncryptedPayload.fromJson(auth['encrypted_dek'] as Map), mek),
      privateKey: await unwrapKey(EncryptedPayload.fromJson(auth['encrypted_private_key'] as Map), mek),
    );
  } on CryptoFailure {
    throw const WrongPassword();
  }
}

AccountSession _sessionOf(
  AtlasApi api,
  Map auth, {
  required Uint8List dek,
  required Uint8List privateKey,
  String? publicKey,
  Uint8List? signingKey,
}) {
  final user = auth['user'] as Map;
  api.setTokens(auth['access_token'] as String, auth['refresh_token'] as String);
  return AccountSession(
    server: api.baseUrl,
    userId: user['id'] as String,
    email: user['email'] as String,
    displayName: user['display_name'] as String? ?? '',
    deviceId: auth['device_id'] as String,
    accessToken: auth['access_token'] as String,
    refreshToken: auth['refresh_token'] as String,
    dek: dek,
    privateKey: privateKey,
    publicKey: publicKey,
    signingKey: signingKey,
    hasRecoveryKey: user['has_recovery_key'] as bool?,
  );
}

/// The phrase does not open this account's recovery data: a typo, another account's phrase, or the
/// server's stand-in for an unknown address (indistinguishable by design).
class RecoveryPhraseMismatch implements Exception {
  const RecoveryPhraseMismatch();
  @override
  String toString() => 'The recovery phrase does not match this account.';
}

/// SY-A-6: regains an account with its recovery phrase and sets a new password, then signs in.
/// Throws [RecoveryPhraseMismatch] before anything is sent when the phrase opens nothing.
Future<AccountSession> recoverAccount(
  AtlasApi api, {
  required String email,
  required String phrase,
  required String newPassword,
  String? deviceName,
  String? installKey,
}) async {
  email = normalizeEmail(email);
  if (!validateRecoveryPhrase(phrase)) throw const RecoveryPhraseMismatch();
  final newKdf = kdfForNewCredential((await api.getSalt(email))['kdf_version']);
  final rec = await api.getRecoveryKeys(email);
  final challenge = rec['challenge'];
  if (challenge is! Map) throw StateError('the server sent no recovery challenge');
  final salt = rec['salt'], rDek = rec['recovery_encrypted_dek'], rPk = rec['recovery_encrypted_private_key'];
  if (salt is! String || rDek is! Map || rPk is! Map) throw const RecoveryPhraseMismatch();

  final RecoveryKeys keys;
  final Uint8List dek, privateKey, nonce;
  try {
    keys = await deriveRecoveryKeys(phrase, salt);
    dek = await unwrapKey(EncryptedPayload.fromJson(rDek), keys.wrapKey);
    privateKey = await unwrapKey(EncryptedPayload.fromJson(rPk), keys.wrapKey);
    // Version 3 seals the challenge to the phrase's X-Wing key (SY-Q-3); version 2 to the
    // phrase's X25519 key; version 1 to the account's.
    final sealed = challenge['sealed'] as Map;
    if (rec['recovery_key_version'] == 3) {
      if (!PqSealedKey.isShape(sealed)) throw const CryptoFailure('not an X-Wing challenge');
      nonce = await unsealKeyPq(PqSealedKey.fromJson(sealed), keys.kemSeed!);
    } else {
      final answering = rec['recovery_key_version'] == 2 ? keys.auth.secretKey : privateKey;
      nonce = await unsealKey(SealedKey.fromJson(sealed), answering);
    }
  } on CryptoFailure {
    throw const RecoveryPhraseMismatch();
  }
  final next = await deriveAuthAndMek(newPassword, salt, newKdf);
  final body = <String, Object?>{
    'email': email,
    'challenge_token': challenge['token'],
    'challenge_response': bytesToHex(nonce),
    'new_auth_hash': next.authHash,
    'encrypted_dek': (await wrapKey(dek, next.mek)).toJson(),
    'encrypted_private_key': (await wrapKey(privateKey, next.mek)).toJson(),
    ...newKdf.toWire(),
    // Registers the phrase's X-Wing key for an account that predates it.
    'recovery_kem_public_key': keys.kemPublicKey,
    ...await _recoveredRoot(rec, keys, next.mek, dek, privateKey),
  };
  await api.recover(body);
  return signIn(api, email: email, password: newPassword, deviceName: deviceName, installKey: installKey);
}

/// The root key part of a recovery (client-core's `recoveredRoot`): keep the root the recovery
/// slot holds only if it opens the todo key to the very DEK the phrase recovered (anyone can seal
/// a slot to the recovery public key); otherwise a new root over the same DEK.
Future<Map<String, Object?>> _recoveredRoot(Map rec, RecoveryKeys keys, Uint8List newMek, Uint8List dek, Uint8List privateKey) async {
  final userId = rec['user_id'];
  if (userId is! String) return const {};
  Uint8List? root;
  final slot = rec['recovery_encrypted_root_key'], todoKey = rec['todo_app_key'];
  if (slot is Map && todoKey is Map) {
    try {
      final candidate = await openRecoverySlot(slot, keys, userId);
      if (bytesEqual(await unwrapAppKey(todoKey, candidate, userId, todoApp), dek)) root = candidate;
    } on CryptoFailure {
      // The server's stand-in, or another account's: a new root.
    }
  }
  final kept = root != null;
  root ??= generateKey();
  return {
    'encrypted_root_key': await wrapRootKey(root, newMek, userId, 'password'),
    'recovery_encrypted_root_key': await wrapRootKey(root, keys.wrapKey, userId, 'recovery'),
    if (!kept)
      'app_keys': [
        {
          'app': todoApp,
          'wrapped_key': await wrapAppKey(dek, root, userId, todoApp),
          'wrapped_private_key': await wrapAppPrivateKey(privateKey, dek, userId, todoApp),
        },
      ],
  };
}

/// DT-2: whether [password] is the signed-in account's: it must open the account's root key slot
/// (AES-GCM refuses any other key). Throws [StateError] when the account has no slot to check.
Future<bool> verifyPassword(AtlasApi api, AccountSession session, String password) async =>
    checkPassword(await passwordCheck(api, session), session, password);

/// What checks the account password without the server (docs/architecture.md, Login and the
/// password KDF): the salt, the KDF and the password-wrapped root key slot. JSON, for the app to
/// keep. Throws [StateError] for an account with no root key slot.
Future<Map<String, Object?>> passwordCheck(AtlasApi api, AccountSession session) async {
  final saltRes = await api.getSalt(session.email);
  Object? slot;
  try {
    slot = (await api.getRootKey())['encrypted_root_key'];
  } on ApiError catch (e) {
    if (e.status != 404) rethrow;
  }
  if (slot is! Map) throw StateError('this account has no key slot to check the password against');
  return {'salt': saltRes['salt'], 'kdf_version': saltRes['kdf_version'], 'kdf_params': saltRes['kdf_params'], 'slot': slot};
}

/// Whether [password] opens the root key slot in [check] (from [passwordCheck]); no server.
Future<bool> checkPassword(Map<String, Object?> check, AccountSession session, String password) async {
  final kdf = kdfFromWire(check['kdf_version'], check['kdf_params']) ?? PasswordKdf.legacy;
  final d = await deriveAuthAndMek(password, check['salt'] as String, kdf);
  try {
    await unwrapRootKey(check['slot'] as Map, d.mek, session.userId, 'password');
    return true;
  } on CryptoFailure {
    return false;
  }
}

/// SY-A-7: a new password (and the current KDF) for the signed-in account. The keys stay; only
/// their password wraps change. Throws [ApiError] 401/403 for a wrong current password.
Future<void> changePassword(
  AtlasApi api,
  AccountSession session, {
  required String current,
  required String next,
  bool kdfUpgrade = false,
}) async {
  final saltRes = await api.getSalt(session.email);
  final salt = saltRes['salt'] as String;
  final kdf = kdfFromWire(saltRes['kdf_version'], saltRes['kdf_params']) ?? PasswordKdf.legacy;
  final newKdf = kdfForNewCredential(saltRes['kdf_version']);
  final cur = await deriveAuthAndMek(current, salt, kdf);
  final nxt = await deriveAuthAndMek(next, salt, newKdf);
  Uint8List? root;
  try {
    final slot = (await api.getRootKey())['encrypted_root_key'];
    if (slot is Map) root = await unwrapRootKey(slot, cur.mek, session.userId, 'password');
  } on CryptoFailure {
    root = null; // a slot this password does not open: the server drops it, the next sign-in re-creates it
  } on ApiError catch (e) {
    if (e.status != 404) rethrow;
  }
  await api.changePassword({
    'current_password': cur.authHash,
    'new_password': nxt.authHash,
    'encrypted_dek': (await wrapKey(session.dek, nxt.mek)).toJson(),
    'encrypted_private_key': (await wrapKey(session.privateKey, nxt.mek)).toJson(),
    ...newKdf.toWire(),
    if (kdfUpgrade) 'kdf_upgrade': true,
    if (root != null) 'encrypted_root_key': await wrapRootKey(root, nxt.mek, session.userId, 'password'),
  });
}

/// SY-P-1: adds a passkey that unlocks the account: [password] proves it is the owner and opens the
/// root key, which the passkey's slot then wraps. Returns the server's view of the passkey.
Future<Map> addPasskey(AtlasApi api, AccountSession session, PasskeyAuthenticator authenticator, OwnerProof proof, {String? name}) async {
  final root = proof.root;
  if (root == null) throw StateError('this account has no root key yet');
  final options = await api.passkeyRegisterOptions();
  final made = await createPasskeySlot(authenticator, options, rootKey: root, userId: session.userId);
  return api.registerPasskey({
    'credential': made.credential,
    'encrypted_root_key': made.encryptedRootKey,
    if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
    ...proof.fields,
  });
}

/// SY-P-2: signs in with a passkey (discoverable, or one of [email]'s): the passkey's PRF output
/// opens the root key its slot holds, and the root key the todo app key.
Future<AccountSession> signInWithPasskey(
  AtlasApi api,
  PasskeyAuthenticator authenticator, {
  String? email,
  String? deviceName,
  String? installKey,
}) async {
  final options = await api.passkeyLoginOptions(email == null || email.trim().isEmpty ? null : normalizeEmail(email));
  final got = await authenticator.get(options);
  final prf = got.prfOutput;
  if (prf == null) throw const PasskeyPrfUnsupported();
  final auth = await api.passkeyLogin(
    withoutPrfOutput(got.credential, registration: false),
    deviceName: deviceName,
    installKey: installKey,
  );
  final slot = auth['passkey'];
  if (slot is! Map) throw StateError('the sign-in carried no passkey slot');
  final userId = (auth['user'] as Map)['id'] as String;
  final root = await openPasskeySlot(slot, prf, userId);
  final row = (auth['app_keys'] as List? ?? const []).cast<Map>().where((r) => r['app'] == todoApp).firstOrNull;
  if (row == null) throw StateError('the account has no $todoApp app key');
  final dek = await unwrapAppKey(row['wrapped_key'] as Map, root, userId, todoApp);
  final wp = row['wrapped_private_key'];
  if (wp is! Map) throw StateError('the $todoApp app key holds no identity');
  final pk = await unwrapAppPrivateKey(wp, dek, userId, todoApp);
  Uint8List? signing;
  final sk = auth['encrypted_signing_key'], spk = auth['signing_public_key'];
  if (sk is Map && spk is String) {
    try {
      signing = await unwrapSigningKey(sk, dek, spk);
    } on CryptoFailure {
      signing = null;
    }
  }
  return _sessionOf(api, auth, dek: dek, privateKey: pk, publicKey: auth['public_key'] as String?, signingKey: signing);
}

/// SY-P-3: removes a passkey; [proof] confirms the owner.
Future<void> removePasskey(AtlasApi api, String id, OwnerProof proof) => api.removePasskey(id, proof.fields);
