// ignore_for_file: public_member_api_docs

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/scroll_anchoring_sliver_list.dart';

/// A row whose height its test changes, as an image does when it loads.
class _Row {
  _Row(this.height);

  double height;
}

void main() {
  late List<_Row> rows;
  late ScrollController controller;
  late StateSetter setRows;

  Future<void> pumpList(
    WidgetTester tester, {
    double width = 300,
    int count = 30,
    double height = 100,
  }) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            height: 400,
            child: StatefulBuilder(
              builder: (context, setState) {
                setRows = setState;
                return CustomScrollView(
                  controller: controller,
                  slivers: [
                    ScrollAnchoringSliverList(
                      delegate: SliverChildBuilderDelegate(
                        (context, index) => Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text('Row $index'),
                            ScrollAnchoredBox(
                              child: LayoutBuilder(
                                builder: (context, constraints) => SizedBox(
                                  height: constraints.maxWidth < 300
                                      ? rows[index].height * 2
                                      : rows[index].height,
                                ),
                              ),
                            ),
                          ],
                        ),
                        childCount: count,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  setUp(() {
    rows = List.generate(30, (_) => _Row(100));
    controller = ScrollController();
  });
  tearDown(() => controller.dispose());

  double topOf(WidgetTester tester, String text) =>
      tester.getTopLeft(find.text(text)).dy;

  testWidgets('a box growing above the viewport keeps the visible rows', (
    tester,
  ) async {
    await pumpList(tester);
    controller.jumpTo(450);
    await tester.pump();
    final before = topOf(tester, 'Row 5');

    setRows(() => rows[2].height = 260);
    await tester.pump();

    expect(topOf(tester, 'Row 5'), before);
    expect(controller.offset, 450 + 160);
  });

  testWidgets('a box straddling the top edge grows upward', (tester) async {
    await pumpList(tester);
    // Row 4 spans 456 to 570; its box starts at 470, above the edge.
    controller.jumpTo(500);
    await tester.pump();
    final before = topOf(tester, 'Row 5');

    setRows(() => rows[4].height = 40);
    await tester.pump();

    expect(topOf(tester, 'Row 5'), before);
  });

  testWidgets('a box growing in view moves the rows after it', (tester) async {
    await pumpList(tester);
    controller.jumpTo(450);
    await tester.pump();
    final before = topOf(tester, 'Row 6');

    setRows(() => rows[5].height = 160);
    await tester.pump();

    expect(topOf(tester, 'Row 6'), before + 60);
    expect(controller.offset, 450);
  });

  testWidgets('a resize from new constraints is left to the physics', (
    tester,
  ) async {
    await pumpList(tester);
    controller.jumpTo(450);
    await tester.pump();

    await pumpList(tester, width: 250);

    expect(controller.offset, 450);
  });

  testWidgets('keeps the place through a jump that drops the box', (
    tester,
  ) async {
    await pumpList(tester);
    controller.jumpTo(450);
    await tester.pump();

    // Row 4 grows in the same frame as a jump that leaves it far above the
    // cache area, so the list lays it out and then drops it.
    setRows(() => rows[4].height = 300);
    controller.jumpTo(2000);
    await tester.pump();

    expect(controller.offset, 2200);
    expect(find.text('Row 4'), findsNothing);
  });

  testWidgets('keeps the content under a dragging finger', (tester) async {
    await pumpList(tester);
    controller.jumpTo(450);
    await tester.pump();
    final gesture = await tester.startGesture(const Offset(150, 200));
    await gesture.moveBy(const Offset(0, -40));
    await tester.pump();
    await gesture.moveBy(const Offset(0, -30));
    await tester.pump();
    final dragged = topOf(tester, 'Row 6');

    setRows(() => rows[3].height = 400);
    await tester.pump();
    expect(topOf(tester, 'Row 6'), dragged);

    await gesture.moveBy(const Offset(0, -25));
    await tester.pump();
    expect(topOf(tester, 'Row 6'), dragged - 25);
    await gesture.up();
    await tester.pumpAndSettle();
  });
}
