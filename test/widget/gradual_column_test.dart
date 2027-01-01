import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/gradual_column.dart';

const _first = GradualColumn.firstChildren;
const _perFrame = GradualColumn.childrenPerFrame;

/// Children that note in [builds] every time one of them is built.
List<Widget> _children(int count, List<int> builds) => [
  for (var i = 0; i < count; i++)
    Builder(
      builder: (_) {
        builds.add(i);
        return const SizedBox(width: 10, height: 10);
      },
    ),
];

/// A column as tall as its children, like one in a scroll view.
Widget _column(
  GradualColumnProgress progress,
  List<Widget> children, {
  Key? key,
}) => OverflowBox(
  alignment: Alignment.topLeft,
  minHeight: 0,
  maxHeight: double.infinity,
  child: GradualColumn(key: key, progress: progress, children: children),
);

double _height(WidgetTester tester) =>
    tester.getSize(find.byType(GradualColumn)).height;

void main() {
  group('GradualColumn', () {
    testWidgets('spreads its children over frames that it asks for itself', (
      tester,
    ) async {
      final progress = GradualColumnProgress();
      const count = _first + 2 * _perFrame + 5;
      final builds = <int>[];
      await tester.pumpWidget(_column(progress, _children(count, builds)));
      expect(builds, hasLength(_first));
      expect(progress.isComplete, isFalse);

      for (final expected in [
        _first + _perFrame,
        _first + 2 * _perFrame,
        count,
      ]) {
        expect(tester.binding.hasScheduledFrame, isTrue);
        await tester.pump();
        expect(builds, hasLength(expected));
        expect(_height(tester), expected * 10);
      }

      expect(progress.isComplete, isTrue);
      expect(tester.binding.hasScheduledFrame, isFalse);
      // In order, and none of them twice.
      expect(builds, [for (var i = 0; i < count; i++) i]);
    });

    testWidgets('builds a few children in one frame', (tester) async {
      final progress = GradualColumnProgress();
      await tester.pumpWidget(_column(progress, _children(_first, [])));

      expect(_height(tester), _first * 10);
      expect(progress.isComplete, isTrue);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('showAll lays out all the rest in the next frame', (
      tester,
    ) async {
      final progress = GradualColumnProgress();
      await tester.pumpWidget(_column(progress, _children(1000, [])));
      var shown = false;
      unawaited(progress.showAll().then((_) => shown = true));
      expect(shown, isFalse);

      await tester.pump();
      expect(shown, isTrue);
      expect(_height(tester), 10000);
    });

    testWidgets('showAll before the first frame waits for it', (tester) async {
      final progress = GradualColumnProgress();
      var shown = false;
      unawaited(progress.showAll().then((_) => shown = true));
      await tester.pump();
      expect(shown, isFalse);

      await tester.pumpWidget(_column(progress, _children(1000, [])));
      expect(shown, isTrue);
      expect(_height(tester), 10000);
    });

    testWidgets('built again, it has no fewer children than before', (
      tester,
    ) async {
      final progress = GradualColumnProgress();
      await tester.pumpWidget(
        _column(key: const ValueKey(1), progress, _children(1000, [])),
      );
      await tester.pump();
      final before = _height(tester);
      expect(before, (_first + _perFrame) * 10);

      await tester.pumpWidget(
        _column(key: const ValueKey(2), progress, _children(1000, [])),
      );
      expect(_height(tester), greaterThanOrEqualTo(before));

      await tester.pumpAndSettle();
      await tester.pumpWidget(
        _column(key: const ValueKey(3), progress, _children(2000, [])),
      );
      expect(_height(tester), 20000);
    });

    testWidgets('can go away before all children are there', (tester) async {
      final progress = GradualColumnProgress();
      await tester.pumpWidget(_column(progress, _children(1000, [])));
      var ended = false;
      unawaited(progress.showAll().then((_) => ended = true));
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(ended, isFalse);

      progress.dispose();
      await tester.pump();
      expect(ended, isTrue);
      expect(tester.takeException(), isNull);
    });
  });
}
