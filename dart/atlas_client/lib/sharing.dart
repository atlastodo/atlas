// SH: shared projects, after client-core's projectKeys.ts, rotation.ts, trust.ts and the mobile
// app's ShareDialog.tsx (Atlas, AGPL-3.0-only).
//
// A project's content is sealed under its own key (the PEK) once it is shared. The owner mints the
// key on first share, keeps a copy wrapped under their DEK, and delivers it to each member sealed
// to the member's published key (X-Wing when they have one) and signed by the owner (Ed25519, plus
// ML-DSA-65 once published). The server's rows, its canonical-key choice and members' public keys
// are not trusted on their own: the client acts on them only within what the user did, recorded in
// the key-trust state (accepted invites, minted keys, pinned identities), which syncs encrypted
// under the personal key. Removing a member rotates the key.

import 'dart:convert';
import 'dart:typed_data';

import 'api.dart';
import 'account.dart' show AccountSession;
import 'crypto/keys.dart';
import 'crypto/pq.dart';
import 'crypto/primitives.dart';
import 'engine.dart';
import 'wire.dart';

/// What the account trusts about key distribution (the `…e2ee` preference's fields).
class KeyTrust {
  KeyTrust._(this.fields);
  final Map<String, Object?> fields;

  factory KeyTrust.of(Map<String, Object?> fields) => KeyTrust._(fields);

  bool get initialized => fields['keys_initialized'] == true;
  bool accepted(String projectId) => fields['accepted:$projectId'] == true;
  String? minted(String projectId) => fields['minted:$projectId'] as String?;
  Iterable<MapEntry<String, String>> get mintedAll sync* {
    for (final e in fields.entries) {
      if (e.key.startsWith('minted:') && e.value is String) yield MapEntry(e.key.substring(7), e.value as String);
    }
  }

  String? pin(String projectId, String userId) => fields['pin:$projectId:$userId'] as String?;
  bool retired(String projectId, String keyId) => fields['retired:$projectId:$keyId'] == true;
  String? verified(String userId) {
    final v = fields['verified:$userId'];
    return v is String && v.isNotEmpty ? v : null;
  }

  /// The pinned identity of [userId]: X25519 and Ed25519 keys, hex.
  ({String publicKey, String? signingKey})? identity(String userId) {
    final v = fields['identity:$userId'];
    if (v is! String) return null;
    final parts = v.split(':');
    if (parts.length != 2 || !_hex64.hasMatch(parts[0])) return null;
    return (publicKey: parts[0], signingKey: parts[1].isEmpty ? null : parts[1]);
  }

  String? pqIdentity(String userId) {
    final v = fields['pq:$userId'];
    return v is String && _hex64.hasMatch(v) ? v : null;
  }
}

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

/// A member of a shared project, as the server lists them.
class Member {
  Member(this.raw);
  final Map raw;
  String get userId => raw['user_id'] as String;
  String get email => raw['email'] as String? ?? '';
  String get displayName => raw['display_name'] as String? ?? '';
  String get role => raw['role'] as String? ?? 'editor';
  String get state => raw['state'] as String? ?? 'active';
  bool get hasKey => raw['has_key'] == true;

  /// SH-10: the member's account is scheduled for deletion.
  bool get deletionScheduled => raw['deletion_scheduled'] == true;
  String get name => displayName.isNotEmpty ? displayName : email;
}

/// An invite to someone else's project, its preview opened when its key is.
class Invite {
  Invite(this.raw, this.name);
  final Map raw;
  final String? name;
  String get projectId => raw['project_id'] as String;
  String get role => raw['role'] as String? ?? 'editor';
  String get inviter {
    final i = raw['inviter'];
    if (i is! Map) return '';
    final n = i['display_name'] as String? ?? '';
    return n.isNotEmpty ? n : i['email'] as String? ?? '';
  }

  int get invitedAt => (raw['invited_at'] as num?)?.toInt() ?? 0;
}

class ShareError implements Exception {
  const ShareError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// SH-6: what an invitee sees before accepting (name, icon, colour, kind), sealed under the
/// project key and bound to the project and key id.
Future<Map<String, Object?>> sealInvitePreview(List<int> pek, String kid, String projectId, Map<String, Object?> preview) async =>
    (cryptoCall('sealInvitePreview', {'pek': b64(pek), 'kid': kid, 'projectId': projectId, 'preview': preview}) as Map)
        .cast<String, Object?>();

Future<Map> openInvitePreview(List<int> pek, String projectId, Map sealed) async =>
    cryptoCall('openInvitePreview', {'pek': b64(pek), 'projectId': projectId, 'sealed': sealed}) as Map;

/// A sealed key row's seal (X25519 or X-Wing), or null for anything else.
Object? sealedOf(Object? encryptedPek) {
  var v = encryptedPek;
  if (v is String) {
    try {
      v = jsonDecode(v);
    } on FormatException {
      return null;
    }
  }
  if (PqSealedKey.isShape(v)) return PqSealedKey.fromJson(v as Map);
  if (v is Map && v['ephemeralPublicKey'] is String && v['encryptedKey'] is Map) return SealedKey.fromJson(v);
  return null;
}

class SharingService {
  SharingService({required this.api, required this.engine, required this.session, this.readOnly = false});
  final AtlasApi api;
  final SyncEngine engine;
  final AccountSession session;

  /// When true (e.g. a read-only API token), trust writes and key backfills are skipped.
  final bool readOnly;

  Keyring get keyring => engine.keyring;
  String get userId => session.userId;
  KeyTrust get trust => KeyTrust.of(engine.trustFields);

  void _writeTrust(String field, Object? value) {
    if (!readOnly) engine.writeTrust(field, value);
  }

  PqIdentity? _pq;
  Future<PqIdentity> _pqIdentity() async => _pq ??= await derivePqIdentity(session.dek);

  /// Why rows were refused in the last [hydrate], for tests and the sync details.
  final refused = <String>[];

  // ─── SH-1: opening the project keys ───────────────────────────────────────────────────────

  Future<Uint8List> _open(Object? encryptedPek, String projectId) async {
    final sealed = sealedOf(encryptedPek);
    final Uint8List pek;
    if (sealed is PqSealedKey) {
      pek = await unsealKeyPq(sealed, (await _pqIdentity()).kemSeed);
    } else if (sealed is SealedKey) {
      pek = await unsealKey(sealed, session.privateKey);
    } else if (encryptedPek is Map) {
      pek = await unwrapProjectKey(encryptedPek, session.dek, projectId);
    } else {
      throw const CryptoFailure('unrecognised project key shape');
    }
    if (pek.length != 32) throw CryptoFailure('project key is ${pek.length} bytes');
    return pek;
  }

  /// Checks [signer]'s identity against any existing pin; returns the resolved keys, `'changed'`
  /// when they differ from the pin, or null when missing/malformed. Persists a new/upgraded pin
  /// only when [persist] is true.
  Object? _observeIdentity(String signer, String? publicKey, String? signingKey, {bool persist = true}) {
    final pk = publicKey?.toLowerCase(), sk = signingKey?.toLowerCase();
    final validSk = sk != null && _hex64.hasMatch(sk) ? sk : null;
    final pinned = trust.identity(signer);
    if (pinned == null) {
      if (pk == null || !_hex64.hasMatch(pk)) return null;
      if (persist) _writeTrust('identity:$signer', '$pk:${validSk ?? ''}');
      return (publicKey: pk, signingKey: validSk);
    }
    if (pk != pinned.publicKey) return 'changed';
    if (pinned.signingKey != null) {
      return sk == pinned.signingKey ? (publicKey: pinned.publicKey, signingKey: pinned.signingKey) : 'changed';
    }
    if (validSk != null && persist) _writeTrust('identity:$signer', '$pk:$validSk');
    return (publicKey: pinned.publicKey, signingKey: validSk);
  }

  /// Checks [user]'s post-quantum keys against any existing pin; returns `'changed'` when they
  /// differ from the pin. Persists a new pin only when [persist] is true.
  Object? _observePq(String user, String? kem, String? sig, {bool persist = true}) {
    final k = kem?.toLowerCase(), s = sig?.toLowerCase();
    final fp = isXwingPublicKey(k) && isMlDsa65PublicKey(s) ? pqFingerprint(k!, s!) : null;
    final pinned = trust.pqIdentity(user);
    if (pinned == null) {
      if (fp == null) return null;
      if (persist) _writeTrust('pq:$user', fp);
      return (kem: k!, sig: s!);
    }
    if (fp != pinned) return 'changed';
    return (kem: k!, sig: s!);
  }

  Future<String> _checkDelivery(Map row, String keyId) async {
    final sig = row['signature'] as String?;
    if (sig == null) return 'unsigned';
    final signer = row['signed_by'] as String?;
    if (signer == null || signer == userId || row['key_id'] != keyId) return 'bad';
    final sealed = sealedOf(row['encrypted_pek']);
    if (sealed == null) return 'bad';
    // C6: check key consistency WITHOUT persisting TOFU pins until the signature verifies.
    final id = _observeIdentity(signer, row['signer_public_key'] as String?, row['signer_signing_key'] as String?, persist: false);
    if (id == 'changed') return 'changed';
    if (id is! ({String publicKey, String? signingKey}) || id.signingKey == null) return 'bad';
    final pq = _observePq(signer, row['signer_kem_public_key'] as String?, row['signer_pq_signing_key'] as String?, persist: false);
    if (pq == 'changed') return 'changed';
    final ok = await verifyDeliveryFrom(
      signingKey: id.signingKey!,
      pqSigningKey: pq is ({String kem, String sig}) ? pq.sig : null,
      signature: sig,
      projectId: row['project_id'] as String,
      recipientId: userId,
      keyId: keyId,
      sealed: sealed,
    );
    if (!ok) return 'bad';
    _observeIdentity(signer, row['signer_public_key'] as String?, row['signer_signing_key'] as String?, persist: true);
    _observePq(signer, row['signer_kem_public_key'] as String?, row['signer_pq_signing_key'] as String?, persist: true);
    final pid = row['project_id'] as String;
    if (trust.minted(pid) == null && trust.pin(pid, signer) == null) {
      _writeTrust('pin:$pid:$signer', id.publicKey);
    }
    return 'ok';
  }

  /// SH-1: fetches the account's project key rows and opens what it trusts: its own wrapped copies,
  /// and deliveries for projects whose invite it accepted (or, for its own projects, from a
  /// co-owner it pinned), signed by a pinned identity. Stores its own copy of each opened delivery
  /// and picks each project's canonical key. True when a key was added or the choice changed.
  Future<bool> hydrate() async {
    refused.clear();
    final Map response;
    try {
      response = await api.listProjectKeys();
    } on ApiError catch (e) {
      if (e.status == 404) return false;
      rethrow;
    }
    var changed = false;
    final serverRetired = <String, Set<String>>{
      for (final e in ((response['retired'] as Map?) ?? const {}).entries) e.key as String: {...(e.value as List).cast<String>()},
    };
    bool retiredHere(String p, String k) => (serverRetired[p]?.contains(k) ?? false) || trust.retired(p, k);
    bool takesSealed(String p, String? signer) =>
        trust.minted(p) != null ? signer != null && trust.pin(p, signer) != null : trust.accepted(p) || !trust.initialized;

    final rows = [...((response['keys'] as List?) ?? const []).cast<Map>()];
    final stored = <String>{
      for (final r in rows)
        if (r['kind'] == 'wrapped' && r['key_id'] != '' && r['encrypted_pek'] is Map && (r['encrypted_pek'] as Map)['v'] == 2)
          '${r['project_id']}/${r['key_id']}',
    };
    // Own copies first: a delivery of a key already held is no news.
    rows.sort((a, b) => (sealedOf(a['encrypted_pek']) != null ? 1 : 0) - (sealedOf(b['encrypted_pek']) != null ? 1 : 0));
    final backfill = <String, (String, String, Uint8List)>{};
    for (final row in rows) {
      final pid = row['project_id'] as String;
      final isSealed = sealedOf(row['encrypted_pek']) != null;
      if (isSealed && !takesSealed(pid, row['signed_by'] as String?)) {
        refused.add('$pid: ${trust.minted(pid) != null ? 'not from a co-owner' : 'invite not accepted'}');
        continue;
      }
      final Uint8List pek;
      try {
        pek = await _open(row['encrypted_pek'], pid);
      } on Object {
        refused.add('$pid: does not open');
        continue;
      }
      final keyId = projectKeyId(pek);
      if (isSealed) {
        final verdict = await _checkDelivery(row, keyId);
        if (verdict == 'unsigned') {
          if (keyring.projectKey(pid, keyId) == null) refused.add('$pid: unsigned delivery');
          continue;
        }
        if (verdict != 'ok') {
          refused.add('$pid: ${verdict == 'changed' ? "the signer's keys changed" : 'bad signature'}');
          continue;
        }
      }
      if (keyring.projectKey(pid, keyId) == null) {
        keyring.addProjectKey(pid, keyId, pek);
        changed = true;
      }
      if (!stored.contains('$pid/$keyId')) backfill['$pid/$keyId'] = (pid, keyId, pek);
    }

    void choose(String p, String k) {
      if (keyring.canonicalKeyId(p) == k) return;
      keyring.setCanonical(p, k);
      changed = true;
    }

    final canonical = ((response['canonical'] as Map?) ?? const {}).cast<String, String>();
    for (final m in trust.mintedAll.toList()) {
      final next = canonical[m.key];
      if (retiredHere(m.key, m.value) &&
          next != null &&
          next != m.value &&
          !retiredHere(m.key, next) &&
          keyring.projectKey(m.key, next) != null) {
        choose(m.key, next);
        _writeTrust('minted:${m.key}', next);
        _writeTrust('retired:${m.key}:${m.value}', true);
      } else if (keyring.projectKey(m.key, m.value) != null) {
        choose(m.key, m.value);
      }
    }
    for (final e in canonical.entries) {
      if (trust.minted(e.key) != null) continue;
      if (!trust.accepted(e.key) && trust.initialized) continue;
      if (trust.retired(e.key, e.value)) continue;
      choose(e.key, e.value);
      if (keyring.projectKey(e.key, e.value) != null) {
        for (final old in serverRetired[e.key] ?? const <String>{}) {
          if (old != e.value && keyring.projectKey(e.key, old) != null) _writeTrust('retired:${e.key}:$old', true);
        }
      }
    }
    if (!readOnly) {
      for (final b in backfill.values) {
        try {
          await api.putProjectKey(b.$1, await wrapProjectKey(b.$3, session.dek, b.$1), b.$2);
        } on Object {
          // Tried again at the next hydrate.
        }
      }
    }
    return changed;
  }

  /// SH-2: once per account, after its state was first pulled: the keys it already holds are its
  /// own (minted) where it owns the project, else accepted; from then on only what the user does
  /// adds trust.
  void recordBaseline() {
    if (readOnly || trust.initialized || engine.state.cursor == 0) return;
    for (final (pid, _, _) in keyring.projectKeys.toList()) {
      final keyId = keyring.canonicalKeyId(pid);
      if (keyId == null || trust.minted(pid) != null || trust.accepted(pid)) continue;
      final mine = engine.state.entities.values
          .where((e) => e.kind == 'project_member' && e.lww.visible['project_id'] == pid && e.lww.visible['user_id'] == userId)
          .firstOrNull
          ?.lww
          .visible;
      if (mine == null || mine['role'] == 'owner' && mine['state'] == 'active') {
        engine.writeTrust('minted:$pid', keyId);
      } else {
        engine.writeTrust('accepted:$pid', true);
      }
    }
    engine.writeTrust('keys_initialized', true);
  }

  // ─── SH-4: sharing a project ──────────────────────────────────────────────────────────────

  /// The project's canonical key. Only a project not shared yet may mint one (a second key would
  /// split the members); the minted key is recorded so another device never mints its own.
  Future<({Uint8List pek, String keyId})> canonicalKey(String projectId, {required bool firstShare}) async {
    await hydrate();
    final k = keyring.canonicalProjectKey(projectId);
    if (k != null && keyring.canonicalKeyId(projectId) != null) return (pek: k.key, keyId: k.keyId);
    final minted = trust.minted(projectId);
    final stored = minted == null ? null : keyring.projectKey(projectId, minted);
    if (minted != null && stored != null) {
      keyring.setCanonical(projectId, minted);
      return (pek: stored, keyId: minted);
    }
    if (!firstShare) throw const ShareError('This project’s key is not on this device yet.');
    final pek = generateKey();
    final keyId = projectKeyId(pek);
    await api.putProjectKey(projectId, await wrapProjectKey(pek, session.dek, projectId), keyId);
    keyring.addProjectKey(projectId, keyId, pek);
    keyring.setCanonical(projectId, keyId);
    engine.writeTrust('minted:$projectId', keyId);
    engine.writeTrust('keys_initialized', true);
    return (pek: pek, keyId: keyId);
  }

  /// Validates signing capability, recipient public key, and any existing pins without writing trust.
  ({String pk, String? kem, Uint8List signing}) _validateDelivery(String projectId, String? memberId, Map published) {
    final signing = session.signingKey;
    if (signing == null) throw const ShareError('This device has no signing key.');
    final pk = (published['public_key'] as String?)?.toLowerCase();
    if (pk == null || !_hex64.hasMatch(pk)) throw const ShareError('That account has no encryption key yet.');
    String? kem;
    if (memberId != null) {
      final pinned = trust.pin(projectId, memberId);
      if (pinned != null && pinned != pk) throw const ShareError('That person’s keys changed. Check their safety number.');
      final existingId = trust.identity(memberId);
      if (existingId != null && existingId.publicKey != pk) {
        throw const ShareError('That person’s keys changed. Check their safety number.');
      }
      final publishedSk = (published['signing_public_key'] as String?)?.toLowerCase();
      if (existingId?.signingKey != null && publishedSk != null && publishedSk != existingId!.signingKey) {
        throw const ShareError('That person’s keys changed. Check their safety number.');
      }
      final pq = _observePq(
        memberId,
        published['kem_public_key'] as String?,
        published['pq_signing_public_key'] as String?,
        persist: false,
      );
      if (pq == 'changed') throw const ShareError('That person’s keys changed. Check their safety number.');
      kem = pq is ({String kem, String sig}) ? pq.kem : null;
    }
    return (pk: pk, kem: kem, signing: signing);
  }

  /// Seals [key] to [member] (their pinned key; X-Wing when they published one), signs and stores it.
  Future<void> _deliver(String projectId, String memberId, Map published, ({Uint8List pek, String keyId}) key) async {
    final checked = _validateDelivery(projectId, memberId, published);
    final Object sealed = checked.kem != null ? await sealKeyPq(key.pek, checked.kem!) : await sealKey(key.pek, checked.pk);
    final me = await _pqIdentity();
    final signature = await signDeliveryHybrid(
      checked.signing,
      me,
      projectId: projectId,
      recipientId: memberId,
      keyId: key.keyId,
      sealed: sealed,
    );
    final json = sealed is PqSealedKey ? sealed.toJson() : (sealed as SealedKey).toJson();
    await api.putMemberProjectKey(projectId, memberId, json, key.keyId, signature);
    if (trust.pin(projectId, memberId) == null) _writeTrust('pin:$projectId:$memberId', checked.pk);
    _observePq(memberId, published['kem_public_key'] as String?, published['pq_signing_public_key'] as String?, persist: true);
  }

  /// SH-4: invites [email] to [projectId] as [role] (editor or commenter). The first invite mints
  /// the project key and moves the project's content under it.
  Future<Member> invite(String projectId, String email, String role, {Map<String, Object?> preview = const {}}) async {
    final addr = email.trim().toLowerCase();
    final Map published;
    try {
      published = await api.userPublicKey(addr);
    } on ApiError catch (e) {
      if (e.status == 404) throw const ShareError('No account with that email on this server.');
      rethrow;
    }
    // B15: validate signing key, recipient key and existing pins before creating the server invite.
    _validateDelivery(projectId, published['user_id'] as String?, published);
    final firstShare = !engine.isShared(projectId);
    final key = await canonicalKey(projectId, firstShare: firstShare);
    final member = Member(
      await api.inviteMember(projectId, addr, role, preview: await sealInvitePreview(key.pek, key.keyId, projectId, preview)),
    );
    await _deliver(projectId, member.userId, published, key);
    // Deliver retired keys too so the new member can open pre-rotation project content.
    for (final (pid, kid, pek) in keyring.projectKeys.toList()) {
      if (pid != projectId || kid == key.keyId) continue;
      try {
        await _deliver(projectId, member.userId, published, (pek: pek, keyId: kid));
      } on Object {
        // Retried by deliverMissingKeys() on a later round.
      }
    }
    // The membership rows arrive with the next pull; then the project counts as shared and its
    // content is re-written under the project key.
    await engine.sync();
    if (firstShare) {
      if (engine.phase != SyncPhase.idle) {
        throw ShareError('Sync failed after inviting member: ${engine.lastError ?? engine.phase.name}');
      }
      engine.rescopeProject(projectId);
      await engine.sync();
    }
    return member;
  }

  /// SH-10: takes over [projectId] when every active owner's account is scheduled for deletion.
  Future<void> claimOwnership(String projectId) async {
    await api.claimOwnership(projectId);
    await engine.sync();
  }

  Future<List<Member>> members(String projectId) async => [for (final m in await api.listMembers(projectId)) Member(m)];

  /// Delivers the key again to a member who has none (their delivery failed or their keys were new).
  Future<void> redeliver(String projectId, Member member) async {
    final key = await canonicalKey(projectId, firstShare: false);
    await _deliver(projectId, member.userId, await api.userPublicKey(member.email), key);
  }

  Future<void> setRole(String projectId, String userId, String role) => api.updateMemberRole(projectId, userId, role);

  /// SH-5: removes a member, or leaves when it is oneself; an owner then rotates the key.
  Future<void> remove(String projectId, String memberId) async {
    await api.removeMember(projectId, memberId);
    if (memberId != userId) await rotate(projectId: projectId, removed: [memberId]);
    await engine.sync();
  }

  /// Delivers any canonical or retired project keys this owner holds to pinned members the server
  /// reports are missing them (`GET /project-keys/missing`). Returns how many keys were delivered.
  Future<int> deliverMissingKeys() async {
    if (readOnly || session.signingKey == null) return 0;
    final List<Map> missing;
    try {
      missing = await api.listMissingProjectKeys();
    } on ApiError catch (e) {
      if (e.status == 404) return 0;
      rethrow;
    }
    var sent = 0;
    for (final row in missing) {
      final pid = row['project_id'] as String?;
      final uid = row['user_id'] as String?;
      final kid = row['key_id'] as String?;
      if (pid == null || uid == null || kid == null || uid == userId) continue;
      final pek = keyring.projectKey(pid, kid);
      if (pek == null) continue;
      final pinned = trust.pin(pid, uid);
      if (pinned == null) continue;
      try {
        await _deliver(pid, uid, {...row, 'public_key': pinned}, (pek: pek, keyId: kid));
        sent++;
      } on Object {
        // Key mismatch or transient failure: retried on a later round.
      }
    }
    return sent;
  }

  /// SH-5: the rotations the server asks of this owner: a new key, delivered to every remaining
  /// member whose key is pinned, then made canonical; the old keys retire (still read, never
  /// written). Returns the projects rotated.
  Future<List<String>> rotate({String? projectId, List<String> removed = const []}) async {
    final done = <String>[];
    final signing = session.signingKey;
    if (signing == null) return done;
    final List<Map> rotations;
    try {
      rotations = await api.listKeyRotations();
    } on ApiError catch (e) {
      if (e.status == 404) return done;
      rethrow;
    }
    for (final r in rotations) {
      final pid = r['project_id'] as String;
      if (projectId != null && pid != projectId) continue;
      final pek = generateKey();
      final keyId = projectKeyId(pek);
      await api.putProjectKey(pid, await wrapProjectKey(pek, session.dek, pid), keyId);
      keyring.addProjectKey(pid, keyId, pek);
      for (final m in await api.listMembers(pid)) {
        final id = m['user_id'] as String;
        if (id == userId || removed.contains(id)) continue;
        final pinned = trust.pin(pid, id);
        if (pinned == null) continue;
        try {
          await _deliver(pid, id, {...m, 'public_key': pinned}, (pek: pek, keyId: keyId));
        } on Object {
          // That member asks again later (has_key stays false).
        }
      }
      try {
        await api.completeKeyRotation(pid, keyId, (r['request'] as num).toInt());
      } on ApiError catch (e) {
        if (e.code == 'rotation_not_pending') continue;
        rethrow;
      }
      for (final (p, old, _) in keyring.projectKeys.toList()) {
        if (p == pid && old != keyId) engine.writeTrust('retired:$pid:$old', true);
      }
      keyring.setCanonical(pid, keyId);
      if (trust.minted(pid) != null) engine.writeTrust('minted:$pid', keyId);
      done.add(pid);
    }
    return done;
  }

  // ─── SH-6: invites ────────────────────────────────────────────────────────────────────────

  /// Pending invites to other people's projects, with the project's name where its sealed key and
  /// preview open (the key is not trusted for anything else until accepted).
  Future<List<Invite>> invites() async {
    final out = <Invite>[];
    for (final i in await api.listInvites()) {
      String? name;
      final sealed = i['sealed_key'], preview = i['preview'];
      if (sealed is Map && preview is Map) {
        try {
          final pek = await _open(sealed['encrypted_pek'], i['project_id'] as String);
          name = (await openInvitePreview(pek, i['project_id'] as String, preview))['name'] as String?;
        } on Object {
          name = null;
        }
      }
      out.add(Invite(i, name));
    }
    return out;
  }

  /// SH-6: accepts; the key the inviter delivered is trusted from now on, and the project arrives
  /// with the next sync.
  Future<void> accept(String projectId) async {
    if (trust.minted(projectId) != null) throw const ShareError('That is your own project.');
    await api.acceptInvite(projectId);
    engine.writeTrust('accepted:$projectId', true);
    await engine.sync();
  }

  Future<void> decline(String projectId) => api.declineInvite(projectId);

  // ─── SH-7: safety numbers ─────────────────────────────────────────────────────────────────

  /// The safety number this account and [member] can compare out of band; null when either has no
  /// signing key yet.
  Future<String?> safetyNumberWith(Map member) async {
    final mySigning = session.signingKey;
    final pk = session.publicKey;
    final theirSigning = member['signing_public_key'] as String?;
    final theirPk = member['public_key'] as String?;
    if (mySigning == null || pk == null || theirSigning == null || theirPk == null) return null;
    final me = await _pqIdentity();
    final kem = member['kem_public_key'] as String?, psig = member['pq_signing_public_key'] as String?;
    return safetyNumber(
      IdentityKeys(
        userId: userId,
        publicKey: pk,
        signingKey: await signingPublicKey(mySigning),
        pqFingerprint: pqFingerprint(me.kemPublicKey, me.signingPublicKey),
      ),
      IdentityKeys(
        userId: member['user_id'] as String,
        publicKey: theirPk,
        signingKey: theirSigning,
        pqFingerprint: isXwingPublicKey(kem) && isMlDsa65PublicKey(psig) ? pqFingerprint(kem!, psig!) : null,
      ),
    );
  }

  /// Records that the user compared [number] with [memberId].
  void markVerified(String memberId, String? number) => engine.writeTrust('verified:$memberId', number);
}
