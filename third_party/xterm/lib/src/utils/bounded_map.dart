import 'dart:collection';

/// A map that keeps at most [capacity] entries and drops the oldest one to make
/// room, in constant time.
///
/// `map.remove(map.keys.first)` on Dart's default map does the same job, but
/// not in constant time: a removed entry stays in the map's storage until the
/// map next reorganises itself, and `keys.first` walks over all of them. A full
/// map that drops its oldest entry on each insertion therefore walks over
/// thousands of dead entries every time.
class BoundedMap<K extends Object, V extends Object> {
  /// Creates an empty map that keeps up to [capacity] entries.
  BoundedMap(this.capacity) {
    if (capacity <= 0) {
      throw ArgumentError.value(capacity, 'capacity', 'must be positive');
    }
  }

  /// The most entries kept.
  final int capacity;

  // The entries are also linked to each other, from oldest to newest.
  final _entries = HashMap<K, _Entry<K, V>>();
  _Entry<K, V>? _oldest;
  _Entry<K, V>? _newest;

  /// How many entries are kept.
  int get length => _entries.length;

  /// The value kept for [key]. Reading it does not make the entry newer.
  V? operator [](K key) => _entries[key]?.value;

  /// The value kept for [key], whose entry becomes the newest.
  V? touch(K key) {
    final entry = _entries[key];
    if (entry == null) {
      return null;
    }
    if (!identical(entry, _newest)) {
      _unlink(entry);
      _append(entry);
    }
    return entry.value;
  }

  /// Keeps [value] for [key] as the newest entry.
  ///
  /// Returns the value that had to go for it, if any: the previous one for
  /// [key], or the one of the oldest entry when the map was full.
  V? put(K key, V value) {
    var entry = _entries[key];
    if (entry == null && _entries.length < capacity) {
      entry = _entries[key] = _Entry(key, value);
      _append(entry);
      return null;
    }
    if (entry == null) {
      entry = _oldest!;
      _entries.remove(entry.key);
      entry.key = key;
      _entries[key] = entry;
    }
    final dropped = entry.value;
    entry.value = value;
    _unlink(entry);
    _append(entry);
    return dropped;
  }

  /// The values kept, from oldest to newest.
  Iterable<V> get values sync* {
    for (var entry = _oldest; entry != null; entry = entry.newer) {
      yield entry.value;
    }
  }

  /// Drops every entry.
  void clear() {
    _entries.clear();
    _oldest = null;
    _newest = null;
  }

  void _append(_Entry<K, V> entry) {
    final newest = _newest;
    entry
      ..older = newest
      ..newer = null;
    if (newest == null) {
      _oldest = entry;
    } else {
      newest.newer = entry;
    }
    _newest = entry;
  }

  void _unlink(_Entry<K, V> entry) {
    final older = entry.older;
    final newer = entry.newer;
    if (older == null) {
      _oldest = newer;
    } else {
      older.newer = newer;
    }
    if (newer == null) {
      _newest = older;
    } else {
      newer.older = older;
    }
  }
}

class _Entry<K, V> {
  _Entry(this.key, this.value);

  K key;
  V value;
  _Entry<K, V>? older;
  _Entry<K, V>? newer;
}
