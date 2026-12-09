// An entity as the app sees it, and JSON equality the way the wire sees it: what the sync engine
// and an app's [SyncHost] trade.

import 'dart:convert';

/// One entity as the app sees it: its kind and fields (no `id`).
class MappedEntity {
  const MappedEntity(this.kind, this.fields);
  final String kind;
  final Map<String, Object?> fields;
}

/// Equality of JSON values the way the wire sees them (1 and 1.0 are the same number).
bool jsonEqual(Object? a, Object? b) {
  if (a is num && b is num) return a == b;
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!jsonEqual(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final k in a.keys) {
      if (!b.containsKey(k) || !jsonEqual(a[k], b[k])) return false;
    }
    return true;
  }
  return a == b;
}

/// A canonical text form, to compare documents cheaply.
String canonical(Object? v) => jsonEncode(v);
