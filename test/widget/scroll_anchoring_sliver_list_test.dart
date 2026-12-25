// ignore_for_file: public_member_api_docs

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/scroll_anchoring_sliver_list.dart';

/// A row whose box heights its test changes, as an image does when it loads.
class _Row {
  _Row(this.height);

  double height;

  /// The width of each box.
  double width = 100;

  /// A second box beside the first, in the same line when both fit.
  double? beside;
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
                            // Centred in the line, as Markdown images are.
                            Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                for (final height in [
                                  rows[index].height,
                                  ?rows[index].beside,
                                ])
                                  ScrollAnchoredBox(
                                    child: LayoutBuilder(
                                      builder: (context, constraints) =>
                                          SizedBox(
                                            width: rows[index].width,
                                            height: constraints.maxWidth < 300
                                                ? height * 2
                                                : height,
                                          ),
                                    ),
                                  ),
                              ],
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

  testWidgets('a box growing beside a taller one moves nothing', (
    tester,
  ) async {
    rows[2].beside = 40;
    await pumpList(tester);
    controller.jumpTo(450);
    await tester.pump();
    final before = topOf(tester, 'Row 5');

    // The line stays as tall as the first box, so nothing after it moves.
    setRows(() => rows[2].beside = 90);
    await tester.pump();
    expect(topOf(tester, 'Row 5'), before);
    expect(controller.offset, 450);

    // Past the first box, the line grows by what the second box adds.
    setRows(() => rows[2].beside = 160);
    await tester.pump();
    expect(topOf(tester, 'Row 5'), before);
    expect(controller.offset, 450 + 60);
  });

  testWidgets('a box that moves above the edge in its line moves nothing', (
    tester,
  ) async {
    // Row 3's line is 200 px from 356; the short box is centred in it, from
    // 436, below the edge at 420.
    rows[3]
      ..height = 200
      ..beside = 40;
    await pumpList(tester);
    controller.jumpTo(420);
    await tester.pump();
    final before = topOf(tester, 'Row 4');

    // Grown to 120 px it is centred from 396, above the edge, but the line
    // keeps its height.
    setRows(() => rows[3].beside = 120);
    await tester.pump();

    expect(topOf(tester, 'Row 4'), before);
    expect(controller.offset, 420);
  });

  testWidgets('boxes that come to share a line keep the visible rows', (
    tester,
  ) async {
    // Two 200 px boxes take a line each in the 300 px row.
    rows[2]
      ..width = 200
      ..beside = 100;
    await pumpList(tester);
    controller.jumpTo(450);
    await tester.pump();
    final before = topOf(tester, 'Row 4');

    // Narrower, they fit on one line, and the row loses 100 px without
    // either box changing height.
    setRows(() => rows[2].width = 120);
    await tester.pump();

    expect(topOf(tester, 'Row 4'), before);
    expect(controller.offset, 350);
  });

  testWidgets('a large shrink above keeps the place past the cache area', (
    tester,
  ) async {
    rows[3].height = 1200;
    await pumpList(tester);
    controller.jumpTo(1400);
    await tester.pump();
    final before = topOf(tester, 'Row 4');

    // Row 4 moves 1100 px up, out past the cache area, before the list
    // corrects the offset.
    setRows(() => rows[3].height = 100);
    await tester.pump();

    expect(topOf(tester, 'Row 4'), before);
    expect(controller.offset, 300);
  });

  testWidgets('a large growth above keeps the place past the cache area', (
    tester,
  ) async {
    await pumpList(tester);
    controller.jumpTo(450);
    await tester.pump();
    final before = topOf(tester, 'Row 4');

    // Row 4 moves 1900 px down, past the area the list lays out.
    setRows(() => rows[3].height = 2000);
    await tester.pump();

    expect(topOf(tester, 'Row 4'), before);
    expect(controller.offset, 2350);
  });

  testWidgets('keeps the place inside the last paragraph of the list', (
    tester,
  ) async {
    // One row, wrapped like a transcript row in a stack with a positioned
    // highlight: a box above a long paragraph, and nothing after it.
    var boxHeight = 100.0;
    late StateSetter setBox;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 300,
            height: 400,
            child: StatefulBuilder(
              builder: (context, setState) {
                setBox = setState;
                return CustomScrollView(
                  controller: controller,
                  slivers: [
                    ScrollAnchoringSliverList(
                      delegate: SliverChildListDelegate([
                        Stack(
                          clipBehavior: Clip.none,
                          children: [
                            const Positioned(
                              left: -6,
                              right: -6,
                              top: -4,
                              bottom: -4,
                              child: SizedBox.shrink(),
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                ScrollAnchoredBox(
                                  child: SizedBox(height: boxHeight),
                                ),
                                Text(
                                  List.generate(
                                    80,
                                    (index) => 'line $index',
                                  ).join('\n'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ]),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
    // The paragraph runs from 100 to 1220; the edge falls inside it.
    controller.jumpTo(500);
    await tester.pump();
    final paragraph = find.textContaining('line 0');
    final before = tester.getTopLeft(paragraph).dy;

    setBox(() => boxHeight = 260);
    await tester.pump();

    expect(tester.getTopLeft(paragraph).dy, before);
    expect(controller.offset, 660);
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

  group('between two lists', () {
    const center = ValueKey('center');
    late double leadingHeight;
    late int earlierCount;

    /// Rows above and below offset zero. Those of the first ten below are as
    /// tall as [leadingHeight].
    Future<void> pumpLists(WidgetTester tester, {bool defers = false}) async {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 300,
              height: 400,
              child: StatefulBuilder(
                builder: (context, setState) {
                  setRows = setState;
                  return CustomScrollView(
                    controller: controller,
                    center: center,
                    slivers: [
                      ScrollAnchoringSliverList(
                        deferLayout: defers,
                        delegate: SliverChildBuilderDelegate(
                          (context, index) =>
                              SizedBox(height: 50, child: Text('Up $index')),
                          childCount: earlierCount,
                        ),
                      ),
                      ScrollAnchoringSliverList(
                        key: center,
                        delegate: SliverChildBuilderDelegate(
                          (context, index) => SizedBox(
                            height: index < 10 ? leadingHeight : 50,
                            child: Text('Down $index'),
                          ),
                          childCount: 60,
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
      leadingHeight = 50;
      earlierCount = 60;
    });

    testWidgets('one below the viewport moves nothing above it', (
      tester,
    ) async {
      await pumpLists(tester);
      // Far enough down for the first rows to go.
      controller.jumpTo(1200);
      await tester.pump();
      setRows(() => leadingHeight = 58);
      await tester.pump();

      controller.jumpTo(-1500);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(controller.offset, -1500);
      expect(topOf(tester, 'Up 29'), 0);
      expect(topOf(tester, 'Up 22'), 350);
    });

    testWidgets('one coming into view keeps the rows that stay', (
      tester,
    ) async {
      await pumpLists(tester);
      controller.jumpTo(1200);
      await tester.pump();
      setRows(() => leadingHeight = 58);
      await tester.pump();

      // More rows are laid out again than a viewport corrects one by one.
      controller.jumpTo(-100);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(topOf(tester, 'Down 0') - topOf(tester, 'Up 0'), 50);
      expect(topOf(tester, 'Down 1') - topOf(tester, 'Down 0'), 58);
    });

    testWidgets('a deferred one stands for all its rows', (tester) async {
      earlierCount = 10;
      await pumpLists(tester, defers: true);
      final before = controller.position.minScrollExtent;
      expect(before, lessThan(0));
      expect(find.text('Up 0', skipOffstage: false), findsNothing);
      setRows(() => earlierCount = 40);
      await tester.pump();
      expect(controller.position.minScrollExtent, before * 4);
    });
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

    // Row 2 grows in the same frame as a jump that leaves it above the cache
    // area, so the list lays it out and then drops it. Row 7 starts 98 px
    // into the viewport at offset 700.
    setRows(() => rows[2].height = 200);
    controller.jumpTo(700);
    await tester.pump();

    expect(find.text('Row 2'), findsNothing);
    expect(controller.offset, 800);
    expect(topOf(tester, 'Row 7'), 98);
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

  testWidgets(
    'a box growing below the viewport in a reverse sliver keeps the visible rows',
    (tester) async {
      final centerKey = GlobalKey();
      final reverseRows = List.generate(30, (_) => _Row(100));
      late StateSetter setReverseRows;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 300,
              height: 400,
              child: StatefulBuilder(
                builder: (context, setState) {
                  setReverseRows = setState;
                  return CustomScrollView(
                    controller: controller,
                    center: centerKey,
                    slivers: [
                      ScrollAnchoringSliverList(
                        delegate: SliverChildBuilderDelegate(
                          (context, index) => Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text('Earlier $index'),
                              ScrollAnchoredBox(
                                child: SizedBox(
                                  width: 100,
                                  height: reverseRows[index].height,
                                ),
                              ),
                            ],
                          ),
                          childCount: reverseRows.length,
                        ),
                      ),
                      SliverList(
                        key: centerKey,
                        delegate: SliverChildListDelegate(const [
                          SizedBox(height: 500, child: Text('Tail')),
                        ]),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      // Scroll up into the reverse sliver so Earlier 2 lies below the viewport
      // (in the reverse cache area) while Earlier 5 is visible.
      controller.jumpTo(-850);
      await tester.pump();
      final before = topOf(tester, 'Earlier 5');

      setReverseRows(() => reverseRows[2].height = 260);
      await tester.pump();

      expect(topOf(tester, 'Earlier 5'), before);
      expect(controller.offset, -850 - 160);
    },
  );
}
