import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/src/utils/bounded_map.dart';

/// The same map on Dart's insertion-ordered one, which has to search for its
/// oldest entry.
class _SearchingMap {
  _SearchingMap(this.capacity);

  final int capacity;
  final entries = <int, String>{};

  String? touch(int key) {
    final value = entries.remove(key);
    if (value != null) {
      entries[key] = value;
    }
    return value;
  }

  String? put(int key, String value) {
    var dropped = entries.remove(key);
    if (entries.length == capacity) {
      dropped = entries.remove(entries.keys.first);
    }
    entries[key] = value;
    return dropped;
  }
}

void registerBoundedMapTests() {
  group('BoundedMap', () {
    for (final capacity in [1, 2, 3, 8, 50]) {
      test('drops the same entries as a searching map ($capacity)', () {
        final random = Random(capacity);
        final map = BoundedMap<int, String>(capacity);
        final expected = _SearchingMap(capacity);
        for (var step = 0; step < 5000; step++) {
          final key = random.nextInt(capacity * 2 + 1);
          switch (random.nextInt(20)) {
            case < 10:
              expect(map.put(key, '$step'), expected.put(key, '$step'));
            case < 15:
              expect(map.touch(key), expected.touch(key));
            case < 19:
              expect(map[key], expected.entries[key]);
            default:
              if (random.nextInt(20) == 0) {
                map.clear();
                expected.entries.clear();
              }
          }
          expect(map.length, expected.entries.length);
          expect(map.values, expected.entries.values);
        }
      });
    }

    test('needs room for at least one entry', () {
      for (final capacity in [0, -1]) {
        expect(() => BoundedMap<int, int>(capacity), throwsArgumentError);
      }
    });
  });
}
