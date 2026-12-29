import 'dart:ui';

import 'package:flutter/widgets.dart';
import 'package:xterm/src/utils/bounded_map.dart';

/// A cache of laid out [Paragraph]s. This is used to avoid laying out the same
/// text multiple times, which is expensive.
///
/// The cache owns its paragraphs. Callers must not retain them after [clear]
/// or eviction/replacement, or dispose them themselves.
class ParagraphCache {
  /// Creates an owning cache with a positive capacity.
  ParagraphCache(int maximumSize) : _cache = BoundedMap(maximumSize);

  // From least to most recently used.
  final BoundedMap<Object, Paragraph> _cache;

  /// Returns a [Paragraph] for the given [key]. [key] is the same as the
  /// key argument to [performAndCacheLayout].
  ///
  /// Keys are compared by equality, so a key must hold everything the layout
  /// depends on, such as a record of the cell's fields, never a hash of them:
  /// two cells whose hashes collide would share a glyph.
  Paragraph? getLayoutFromCache(Object key) {
    // Only track use once the cache is approaching capacity; below 75% full,
    // nothing can be evicted.
    return _cache.length < ((_cache.capacity * 3) >> 2)
        ? _cache[key]
        : _cache.touch(key);
  }

  /// Applies [style] and [textScaler] to [text] and lays it out to create
  /// a [Paragraph]. The [Paragraph] is cached and can be retrieved with the
  /// same [key] by calling [getLayoutFromCache].
  Paragraph performAndCacheLayout(
    String text,
    TextStyle style,
    TextScaler textScaler,
    Object key,
  ) {
    final builder = ParagraphBuilder(style.getParagraphStyle());
    builder.pushStyle(style.getTextStyle(textScaler: textScaler));
    builder.addText(text);

    final paragraph = builder.build();
    paragraph.layout(ParagraphConstraints(width: double.infinity));

    _cache.put(key, paragraph)?.dispose();
    return paragraph;
  }

  /// Releases all cached paragraphs. This should be called when the same text
  /// and style pair no longer produces the same layout, or the owner is disposed.
  void clear() {
    for (final paragraph in _cache.values) {
      paragraph.dispose();
    }
    _cache.clear();
  }

  /// Returns the number of [Paragraph]s in the cache.
  int get length {
    return _cache.length;
  }
}
