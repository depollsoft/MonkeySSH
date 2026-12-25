import 'package:flutter_test/flutter_test.dart' as flutter_test;

/// Registers every [count]th test of a long suite, starting at [index].
///
/// `flutter test` runs a file on one core, so CI finishes a long suite sooner
/// when several entry points each run a slice of it. In the function that
/// registers the tests, shadow the global functions with [test] and
/// [testWidgets] of a slice. Every index below [count] needs an entry point,
/// which `test/scripts/ci_changes_test.py` checks.
class TestSlice {
  /// Creates the slice [index] of [count].
  TestSlice(this.index, {required this.count})
    : assert(index >= 0 && index < count, 'index must be below count');

  /// Which slice to register, from 0.
  final int index;

  /// How many slices share the suite.
  final int count;

  int _seen = 0;

  bool get _included => _seen++ % count == index;

  /// Registers the test if it belongs to this slice.
  void test(String description, dynamic Function() body) {
    if (_included) flutter_test.test(description, body);
  }

  /// Registers the widget test if it belongs to this slice.
  void testWidgets(
    String description,
    flutter_test.WidgetTesterCallback callback, {
    flutter_test.TestVariant<Object?> variant =
        const flutter_test.DefaultTestVariant(),
  }) {
    if (_included) {
      flutter_test.testWidgets(description, callback, variant: variant);
    }
  }
}
