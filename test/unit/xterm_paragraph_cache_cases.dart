import 'dart:ui' show Paragraph;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/src/ui/paragraph_cache.dart';

Paragraph _layout(ParagraphCache cache, String text, int key) => cache
    .performAndCacheLayout(text, const TextStyle(), TextScaler.noScaling, key);

/// Registers tests from xterm_paragraph_cache_test.dart.
void registerUnitXtermParagraphCacheTests() {
  group('xterm_paragraph_cache', () {
    test('clear releases native paragraphs and allows reuse', () {
      final cache = ParagraphCache(2);
      addTearDown(cache.clear);
      final first = _layout(cache, 'a', 1);
      final second = _layout(cache, 'b', 2);
      expect(first.debugDisposed, isFalse);
      expect(cache.getLayoutFromCache(1), same(first));

      cache.clear();
      expect(first.debugDisposed, isTrue);
      expect(second.debugDisposed, isTrue);
      expect(cache.length, 0);
      expect(cache.getLayoutFromCache(1), isNull);
      expect(cache.clear, returnsNormally);

      final replacement = _layout(cache, 'c', 1);
      expect(replacement.debugDisposed, isFalse);
      expect(cache.getLayoutFromCache(1), same(replacement));
    });

    test('replacing a key releases only its old paragraph', () {
      final cache = ParagraphCache(2);
      addTearDown(cache.clear);
      final old = _layout(cache, 'a', 1);
      final other = _layout(cache, 'b', 2);
      final replacement = _layout(cache, 'c', 1);

      expect(old.debugDisposed, isTrue);
      expect(other.debugDisposed, isFalse);
      expect(replacement.debugDisposed, isFalse);
      expect(cache.length, 2);
      expect(cache.getLayoutFromCache(1), same(replacement));
      expect(cache.getLayoutFromCache(2), same(other));
    });

    test('requires positive capacity so returned paragraphs stay owned', () {
      for (final size in [0, -1]) {
        expect(() => ParagraphCache(size), throwsArgumentError);
      }
    });

    test('replacement promotes the key and cache misses preserve recency', () {
      final cache = ParagraphCache(2);
      addTearDown(cache.clear);
      final old = _layout(cache, 'old', 1);
      final lru = _layout(cache, 'lru', 2);
      final replacement = _layout(cache, 'new', 1);
      expect(old.debugDisposed, isTrue);
      expect(lru.debugDisposed, isFalse);
      expect(cache.getLayoutFromCache(99), isNull);
      final newest = _layout(cache, 'newest', 3);
      expect(lru.debugDisposed, isTrue);
      expect(replacement.debugDisposed, isFalse);
      expect(newest.debugDisposed, isFalse);
      expect(cache.length, 2);
    });

    test('capacity-one churn disposes each evicted paragraph', () {
      final cache = ParagraphCache(1);
      addTearDown(cache.clear);
      var previous = _layout(cache, '0', 0);
      for (var key = 1; key <= 20; key++) {
        final next = _layout(cache, '$key', key);
        expect(previous.debugDisposed, isTrue);
        expect(next.debugDisposed, isFalse);
        expect(cache.length, 1);
        previous = next;
      }
      cache.clear();
      expect(previous.debugDisposed, isTrue);
    });

    test('cache hits still promote the least recently used entry', () {
      final cache = ParagraphCache(2);
      addTearDown(cache.clear);
      final first = _layout(cache, 'a', 1);
      final evicted = _layout(cache, 'b', 2);
      expect(cache.getLayoutFromCache(1), same(first));
      final third = _layout(cache, 'c', 3);
      expect(evicted.debugDisposed, isTrue);
      expect(first.debugDisposed, isFalse);
      expect(third.debugDisposed, isFalse);
      expect(cache.length, 2);
      expect(cache.getLayoutFromCache(2), isNull);
      expect(cache.getLayoutFromCache(1), same(first));
      expect(cache.getLayoutFromCache(3), same(third));
    });
  });
}
