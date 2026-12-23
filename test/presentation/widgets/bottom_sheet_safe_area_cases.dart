import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Matches the opening of each call that puts up a modal bottom sheet.
final _sheetCall = RegExp(
  r'\b(?:showModalBottomSheet|ModalBottomSheetRoute)(?:<[^;(]*>)?\(',
);

/// The source of the call that starts at [start], up to its closing bracket.
String _callAt(String source, int start) {
  var depth = 0;
  for (var i = source.indexOf('(', start); i < source.length; i++) {
    if (source[i] == '(') depth++;
    if (source[i] == ')' && --depth == 0) return source.substring(start, i + 1);
  }
  return source.substring(start);
}

void registerPresentationWidgetsBottomSheetSafeAreaTests() {
  // A sheet is at most 640 wide and centred, so on a wide window it stops
  // short of an inset at the side, such as iPhone Duo's vertical bar. Without
  // useSafeArea its content still pads by that inset, and it stands in a
  // different place from a sheet that sets it.
  test('every modal bottom sheet keeps to the safe area', () {
    var calls = 0;
    final missing = <String>[];
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      final source = file.readAsStringSync();
      for (final match in _sheetCall.allMatches(source)) {
        calls++;
        if (_callAt(source, match.start).contains('useSafeArea: true')) {
          continue;
        }
        final line = '\n'.allMatches(source.substring(0, match.start)).length;
        missing.add('${file.path}:${line + 1}');
      }
    }
    expect(calls, greaterThan(40));
    expect(missing, isEmpty, reason: 'Pass useSafeArea: true to these sheets.');
  });
}
