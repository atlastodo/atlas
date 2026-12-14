// What travels how (spec/sync.md SY-P-*): the bundled app manifests the server also compiles in,
// the app definitions registered with [registerApp], and the scope engine that finds the key a
// row is encrypted with.
// After client-core's fieldPolicy.ts and scope.ts (resolveScope).

/// One kind as a manifest declares it.
class KindManifest {
  const KindManifest(
    this.wire, {
    this.publicFields = const [],
    this.plaintextFields = const [],
    this.allPlaintext = false,
    this.legacyPlaintextFields = const [],
  });
  final String wire;
  final List<String> publicFields;
  final List<String> plaintextFields;
  final bool allPlaintext;
  final List<String> legacyPlaintextFields;
}

class TokenPolicy {
  const TokenPolicy({this.expiryRequired = false, this.maxLifetimeDays, this.writeByDefault = true, this.exclusive = false});
  final bool expiryRequired;
  final int? maxLifetimeDays;
  final bool writeByDefault;
  final bool exclusive;

  Map<String, Object?> toJson() => {
    'expiry_required': expiryRequired,
    'max_lifetime_days': maxLifetimeDays,
    'write_by_default': writeByDefault,
    'exclusive': exclusive,
  };
}

class AppManifest {
  const AppManifest(this.app, this.kinds, {this.tokens});
  final String app;
  final Map<String, KindManifest> kinds;
  final TokenPolicy? tokens;
}

/// manifests/*.json of atlastodo/atlas v0.1.21 (todo v2, journal v2, vault v3).
const bundledManifests = [
  AppManifest('todo', {
    'task': KindManifest('todo.sealed', legacyPlaintextFields: ['project_id', 'assignee_id']),
    'project': KindManifest('todo.project', publicFields: ['deleted_at', 'archived_at']),
    'section': KindManifest('todo.sealed', legacyPlaintextFields: ['project_id']),
    'label': KindManifest('todo.sealed'),
    'comment': KindManifest('todo.sealed', legacyPlaintextFields: ['task_id']),
    'preference': KindManifest('todo.sealed'),
    'saved_filter': KindManifest('todo.sealed'),
    'reminder': KindManifest('todo.sealed'),
    'project_member': KindManifest('project_member', allPlaintext: true),
    'activity': KindManifest('todo.sealed', legacyPlaintextFields: ['task_id', 'actor_id']),
    'focus_session': KindManifest('todo.sealed'),
    'habit': KindManifest('todo.sealed'),
    'habit_checkin': KindManifest('todo.sealed'),
    'attachment': KindManifest(
      'todo.sealed',
      publicFields: ['blob_sha', 'thumb_sha'],
      plaintextFields: ['blob_sha', 'thumb_sha'],
      legacyPlaintextFields: ['task_id', 'blob_sha', 'thumb_sha', 'wrapped_key', 'meta'],
    ),
  }),
  AppManifest('journal', {'journal.entry': KindManifest('journal.sealed'), 'journal.preference': KindManifest('journal.sealed')}),
  AppManifest('vault', {
    'vault.item': KindManifest('vault.sealed'),
    'vault.folder': KindManifest('vault.sealed'),
    'vault.preference': KindManifest('vault.sealed'),
  }, tokens: TokenPolicy(expiryRequired: true, maxLifetimeDays: 365, writeByDefault: false, exclusive: true)),
];

/// The strictest token policy of [apps]' manifests.
TokenPolicy tokenPolicyFor(Iterable<String> apps) {
  var p = const TokenPolicy();
  for (final app in apps) {
    final t = bundledManifests.where((m) => m.app == app).firstOrNull?.tokens;
    if (t == null) continue;
    final max = t.maxLifetimeDays == null
        ? p.maxLifetimeDays
        : (p.maxLifetimeDays == null
              ? t.maxLifetimeDays
              : (t.maxLifetimeDays! < p.maxLifetimeDays! ? t.maxLifetimeDays : p.maxLifetimeDays));
    p = TokenPolicy(
      expiryRequired: p.expiryRequired || t.expiryRequired,
      maxLifetimeDays: max,
      writeByDefault: p.writeByDefault && t.writeByDefault,
      exclusive: p.exclusive || t.exclusive,
    );
  }
  return p;
}

// ─── App definitions and scopes ──────────────────────────────────────────────

class ScopeLink {
  const ScopeLink(this.field, [this.kind]);
  final String field;
  final String? kind; // null: the field holds a project id
}

/// A kind's scope: the share container itself ([self]), or links to follow, first set wins.
/// [contribute]: the kind's access class is `contribute` (members add their own entries, a
/// commenter included) rather than `edit` (decision 0008 in core's docs).
class KindDefinition {
  const KindDefinition({this.wire, this.self = false, this.links, this.actorField, this.contribute = false});
  final String? wire;
  final bool self;
  final List<ScopeLink>? links;
  final String? actorField;
  final bool contribute;

  /// From the JSON form (`{"scope": "self" | [{field, kind?}], "actor_field", "wire", "access"}`).
  factory KindDefinition.fromJson(Map j) {
    final s = j['scope'];
    for (final k in j.keys) {
      if (!const {'wire', 'scope', 'actor_field', 'access'}.contains(k)) throw ArgumentError('unknown key "$k"');
    }
    final access = j['access'];
    if (access != null && access != 'edit' && access != 'contribute') throw ArgumentError('access must be "edit" or "contribute"');
    if (s != null && s != 'self' && (s is! List || s.isEmpty)) throw ArgumentError('scope must be "self" or a list of links');
    final links = s is List
        ? [
            for (final l in s)
              if (l is Map && l['field'] is String && (l['field'] as String).isNotEmpty && l.keys.every((k) => k == 'field' || k == 'kind'))
                ScopeLink(l['field'] as String, l['kind'] as String?)
              else
                throw ArgumentError('bad link $l'),
          ]
        : null;
    final actor = j['actor_field'];
    if (actor != null && (actor is! String || actor.isEmpty)) throw ArgumentError('actor_field must be a field name');
    return KindDefinition(
      wire: j['wire'] as String?,
      self: s == 'self',
      links: links,
      actorField: actor as String?,
      contribute: access == 'contribute',
    );
  }
}

class AppDefinition {
  const AppDefinition(this.app, this.kinds);
  final String app;
  final Map<String, KindDefinition> kinds;

  factory AppDefinition.fromJson(Map j) => AppDefinition(j['app'] as String, {
    for (final e in (j['kinds'] as Map).entries) e.key as String: KindDefinition.fromJson(e.value as Map),
  });
}

/// The app definitions [FieldPolicy] joins by default, as client-core's `registerApp`: an app
/// registers its own before it syncs (Atlas Todo: its `todoDefinition`).
final _registered = <AppDefinition>[];

/// Registers [definition] (replacing an earlier one of the same app) for [FieldPolicy]'s default.
void registerApp(AppDefinition definition) {
  _registered
    ..removeWhere((d) => d.app == definition.app)
    ..add(definition);
}

/// The definitions [registerApp] holds.
List<AppDefinition> get registeredApps => List.unmodifiable(_registered);

/// Apps whose own kinds carry no `<app>.` prefix.
const unnamespacedApps = ['todo'];

class _Kind {
  _Kind(this.app, this.manifest, {this.self = false});
  final String app;
  final KindManifest manifest;
  bool self;
  List<ScopeLink>? links;
  String? actorField;
  bool contribute = false;
}

/// What the server sees of each field and which key encrypts each row: the manifests joined with
/// the registered app definitions.
class FieldPolicy {
  FieldPolicy([List<AppDefinition>? apps]) {
    final definitions = apps ?? registeredApps;
    for (final d in definitions) {
      final err = _definitionError(d, definitions);
      if (err != null) throw ArgumentError('app definition: $err');
    }
    for (final m in bundledManifests) {
      for (final e in m.kinds.entries) {
        _table[e.key] = _Kind(m.app, e.value, self: e.value.wire == '${m.app}.project');
      }
    }
    for (final d in definitions) {
      _definedApps.add(d.app);
      for (final e in d.kinds.entries) {
        final base = _table[e.key];
        final k = _table[e.key] = _Kind(
          d.app,
          base?.manifest ?? KindManifest(e.value.wire ?? '${d.app}.sealed'),
          self: base?.self ?? false,
        );
        if (e.value.self) k.self = true;
        if (e.value.links != null) k.links = e.value.links;
        k.actorField = e.value.actorField;
        k.contribute = e.value.contribute;
      }
    }
    final cycle = _cycle();
    if (cycle != null) throw ArgumentError('app definition: "$cycle" links in a cycle');
  }

  final _table = <String, _Kind>{};
  final _definedApps = <String>{};

  static String? _definitionError(AppDefinition def, List<AppDefinition> all) {
    final server = bundledManifests.where((m) => m.app == def.app).firstOrNull;
    if (server == null) return 'no bundled manifest for app "${def.app}"';
    final wires = server.kinds.values.map((k) => k.wire).toSet();
    final sealed = '${def.app}.sealed', project = '${def.app}.project';
    for (final e in def.kinds.entries) {
      final kind = e.key, d = e.value;
      final what = 'kind "$kind"';
      if (all.any((a) => a.app != def.app && a.kinds.containsKey(kind))) return '$what belongs to another app';
      final owner = bundledManifests.where((m) => m.kinds.containsKey(kind)).firstOrNull;
      if (owner != null && owner.app != def.app) return '$what belongs to app ${owner.app}';
      final unns = unnamespacedApps.contains(def.app);
      if (owner == null && !unns && !kind.startsWith('${def.app}.')) return '$what must be named "${def.app}.<kind>"';
      if (owner == null && unns && kind.contains('.')) return '$what: a dotted name is another app\'s namespace';
      final base = owner?.kinds[kind];
      final wire = d.wire ?? base?.wire ?? sealed;
      if (base != null ? wire != base.wire : (wire != sealed || !wires.contains(sealed))) return '$what cannot travel as "$wire"';
      if (d.contribute && (wire != sealed || !wires.contains(project))) {
        return '$what: only a kind travelling as "$sealed" in an app with share containers can be a contribution';
      }
      if (wire == project && d.links != null) return '$what: a "$project" kind is a share container';
      if (d.self && wire != project) return '$what: only a "$project" kind is a share container';
      if (d.links != null) {
        if (!wires.contains(project)) return '$what: app ${def.app} has no share containers';
        for (final l in d.links!) {
          final k = l.kind;
          if (k != null && !all.any((a) => a.kinds.containsKey(k)) && !bundledManifests.any((m) => m.kinds.containsKey(k))) {
            return '$what: links to unknown kind "$k"';
          }
        }
      }
    }
    return null;
  }

  String? _cycle() {
    bool walk(String kind, Set<String> path) {
      if (path.contains(kind)) return true;
      final links = _table[kind]?.links;
      if (links == null) return false;
      path.add(kind);
      final cyclic = links.any((l) => l.kind != null && walk(l.kind!, path));
      path.remove(kind);
      return cyclic;
    }

    for (final k in _table.keys) {
      if (walk(k, {})) return k;
    }
    return null;
  }

  Iterable<String> get knownKinds => _table.keys;

  /// The wire kind [kind] travels as; null for a kind no manifest or definition names.
  String? wireKindOf(String kind) => _table[kind]?.manifest.wire;

  String? actorFieldOf(String kind) => _table[kind]?.actorField;

  /// Whether [kind]'s access class is `contribute` (else `edit`).
  bool contributes(String kind) => _table[kind]?.contribute ?? false;

  /// Whether an op the server served as [served] (its `access`) cannot be one of [kind]: a
  /// member's contribution whose kind only editors write.
  bool forgedAccess(String kind, Object? served) => served == 'contribute' && !contributes(kind);

  /// The scope links of [kind] (null: personal, or the share container itself).
  List<ScopeLink>? scopeLinksOf(String kind) => _table[kind]?.links;

  /// Fields any scope rule links through.
  Set<String> get linkFields => {for (final k in _table.values) ...?k.links?.map((l) => l.field)};

  /// Whether [field] keeps its name on the wire (instead of an opaque tag).
  bool isPublicField(String kind, String field) {
    final k = _table[kind]?.manifest;
    return k != null && (k.allPlaintext || k.publicFields.contains(field));
  }

  bool shouldEncrypt(String kind, String field) {
    final k = _table[kind]?.manifest;
    if (k == null) return true;
    return !k.allPlaintext && !k.plaintextFields.contains(field);
  }

  /// Whether sync protocol 6 encrypted [field] (reading older rows needs it).
  bool legacyEncrypted(String kind, String field) {
    final k = _table[kind]?.manifest;
    if (k == null) return true;
    return !k.allPlaintext && !k.legacyPlaintextFields.contains(field);
  }

  /// Whether [name] is a protocol 6 wire kind (a real kind name that now travels as another).
  bool isLegacyWireKind(String name) {
    final spec = bundledManifests.where((m) => m.kinds.containsKey(name)).firstOrNull?.kinds[name];
    return spec != null && spec.wire != name;
  }

  /// Whether [name] is a current sealed wire kind (not legacy, not server-authored).
  bool isSealedWireKind(String name) => name != 'project_member' && !isLegacyWireKind(name) && kindsOfWire(name).isNotEmpty;

  /// Whether [kind] can only ever live in the personal scope (never sealed under a project key).
  /// False for an unregistered shareable app's non-preference kinds so a client without an app
  /// definition does not drop shared content it cannot classify.
  bool isPersonalOnly(String kind) {
    if (kind == 'preference') return true;
    final k = _table[kind];
    if (k == null || k.self || k.links != null) return false;
    final hasProjects =
        bundledManifests.where((m) => m.app == k.app).firstOrNull?.kinds.values.any((m) => m.wire == '${k.app}.project') ?? false;
    return !hasProjects || _definedApps.contains(k.app);
  }

  List<String> kindsOfWire(String wire) => [
    for (final e in _table.entries)
      if (e.value.manifest.wire == wire) e.key,
  ];

  /// The real kind a row of [wire] is, when that alone or its [publicField] says.
  String? realKindOf(String wire, [String? publicField]) {
    final kinds = kindsOfWire(wire);
    if (kinds.length == 1) return kinds.first;
    if (publicField == null) return null;
    final naming = kinds.where((k) => isPublicField(k, publicField)).toList();
    return naming.length == 1 ? naming.first : null;
  }

  /// The scope label of entity [id] of [kind]: `personal`, `project:<id>` or `unknown` (a link
  /// points at something this device has not seen, so the key cannot be chosen yet).
  /// [rawField] reads a field's current value; [exists] says whether an entity is known.
  String resolveScope(
    String kind,
    String id, {
    required Object? Function(String kind, String id, String field) rawField,
    required bool Function(String kind, String id) exists,
  }) {
    String? link(String k, String eid, String field) {
      final v = rawField(k, eid, field);
      return v is String && v.isNotEmpty ? v : null;
    }

    String resolve(String k, String eid, int depth) {
      final spec = _table[k];
      if (spec != null && spec.self) return 'project:$eid';
      final links = spec?.links;
      if (links == null) return 'personal';
      if (depth > 16) return 'unknown';
      for (final l in links) {
        final target = link(k, eid, l.field);
        if (target == null) continue;
        if (l.kind == null) return 'project:$target';
        return resolve(l.kind!, target, depth + 1);
      }
      return exists(k, eid) ? 'personal' : 'unknown';
    }

    return resolve(kind, id, 0);
  }
}
