// Hybrid logical clock and per-field last-writer-wins (spec/sync.md SY-C-*), in lock-step with
// client-core's hlc.ts and the server's hlc.rs: timestamps compare by (wallMs, counter, node).

/// A hybrid logical clock timestamp; [node] is the writing device's id (a uuid).
class Hlc implements Comparable<Hlc> {
  const Hlc(this.wallMs, this.counter, this.node);
  final int wallMs;
  final int counter;
  final String node;

  factory Hlc.fromJson(Map j) => Hlc((j['wall_ms'] ?? j['wallMs']) as int, j['counter'] as int, j['node'] as String);
  Map<String, Object?> toJson() => {'wall_ms': wallMs, 'counter': counter, 'node': node};

  @override
  int compareTo(Hlc o) {
    if (wallMs != o.wallMs) return wallMs.compareTo(o.wallMs);
    if (counter != o.counter) return counter.compareTo(o.counter);
    return node.compareTo(o.node);
  }

  bool operator >(Hlc o) => compareTo(o) > 0;
  bool operator <(Hlc o) => compareTo(o) < 0;

  @override
  bool operator ==(Object other) => other is Hlc && compareTo(other) == 0;
  @override
  int get hashCode => Object.hash(wallMs, counter, node);
  @override
  String toString() => 'Hlc($wallMs, $counter, $node)';
}

/// The largest counter a clock emits; one more carries into the next millisecond.
const maxHlcCounter = 0xffff;

class HlcClock {
  HlcClock(this.node) : _last = Hlc(0, 0, node);
  final String node;
  Hlc _last;

  Hlc get current => _last;

  /// The next stamp for a local write at [physicalMs].
  Hlc now(int physicalMs) {
    final wall = physicalMs > _last.wallMs ? physicalMs : _last.wallMs;
    return _emit(wall, wall == _last.wallMs ? _last.counter + 1 : 0);
  }

  /// Advances past a [remote] stamp seen at [physicalMs].
  Hlc update(Hlc remote, int physicalMs) {
    var wall = physicalMs > _last.wallMs ? physicalMs : _last.wallMs;
    if (remote.wallMs > wall) wall = remote.wallMs;
    final int counter;
    if (wall == _last.wallMs && wall == remote.wallMs) {
      counter = (_last.counter > remote.counter ? _last.counter : remote.counter) + 1;
    } else if (wall == _last.wallMs) {
      counter = _last.counter + 1;
    } else if (wall == remote.wallMs) {
      counter = remote.counter + 1;
    } else {
      counter = 0;
    }
    return _emit(wall, counter);
  }

  /// Sets the last stamp, backwards too (only for a clock found running fast).
  void rewind(Hlc to) => _last = Hlc(to.wallMs, to.counter, node);

  Hlc _emit(int wall, int counter) => _last = counter > maxHlcCounter ? Hlc(wall + 1, 0, node) : Hlc(wall, counter, node);
}

const _minUuid = '00000000-0000-0000-0000-000000000000';
final _uuidRe = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', caseSensitive: false);

/// The smallest stamp above [ts]: a repair at it beats exactly the value it repairs, loses to every
/// later edit, and is the same on every device.
Hlc successorHlc(Hlc ts) {
  if (!_uuidRe.hasMatch(ts.node)) throw ArgumentError('HLC node is not a uuid: ${ts.node}');
  final d = ts.node.toLowerCase().replaceAll('-', '').split('');
  for (var i = d.length - 1; i >= 0; i--) {
    final v = int.parse(d[i], radix: 16);
    if (v < 15) {
      d[i] = (v + 1).toRadixString(16);
      final h = d.join();
      return Hlc(
        ts.wallMs,
        ts.counter,
        '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}',
      );
    }
    d[i] = '0';
  }
  return ts.counter >= maxHlcCounter ? Hlc(ts.wallMs + 1, 0, _minUuid) : Hlc(ts.wallMs, ts.counter + 1, _minUuid);
}

/// One field's winning value and its stamp.
class FieldValue {
  const FieldValue(this.value, this.ts);
  final Object? value;
  final Hlc ts;
}

/// An entity's merged state: per field the value with the greatest stamp, and the latest delete.
/// Applying the same ops in any order, any number of times, gives the same state.
class LwwEntity {
  final fields = <String, FieldValue>{};
  Hlc? deletedAt;

  /// Applies a set; true when it won.
  bool set(String field, Object? value, Hlc ts) {
    final cur = fields[field];
    if (cur != null && !(ts > cur.ts)) return false;
    fields[field] = FieldValue(value, ts);
    return true;
  }

  /// Applies a delete tombstone; true when it is the latest.
  bool delete(Hlc ts) {
    if (deletedAt != null && !(ts > deletedAt!)) return false;
    deletedAt = ts;
    return true;
  }

  /// A field is visible when written after the latest delete (or there is none).
  Map<String, Object?> get visible => {
    for (final e in fields.entries)
      if (deletedAt == null || e.value.ts > deletedAt!) e.key: e.value.value,
  };

  bool get deleted => deletedAt != null && visible.isEmpty;
}
