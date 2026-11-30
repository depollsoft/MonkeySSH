import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/zoomable_image_viewer.dart';

const _viewport = Size(400, 400);
const _content = Size(400, 200);

Future<GlobalKey<ZoomableImageViewerState>> _pumpViewer(
  WidgetTester tester,
) async {
  final key = GlobalKey<ZoomableImageViewerState>();
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox.fromSize(
          size: _viewport,
          child: ZoomableImageViewer(
            key: key,
            child: SizedBox.fromSize(size: _content),
          ),
        ),
      ),
    ),
  );
  // The viewer learns the content size after the first frame.
  await tester.pump();
  return key;
}

Future<void> _doubleTapAt(WidgetTester tester, Offset position) async {
  await tester.tapAt(position);
  await tester.pump(const Duration(milliseconds: 50));
  await tester.tapAt(position);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('double-tap zooms in on the tapped point and back out', (
    tester,
  ) async {
    final key = await _pumpViewer(tester);
    final state = key.currentState!;
    expect(state.scale, 1);

    await _doubleTapAt(tester, const Offset(100, 200));
    expect(state.scale, 2.5);
    // The tapped point stays under the finger: content x=100 maps to 100.
    expect(state.offset.dx, closeTo(100 - 100 * 2.5, 0.01));
    // 200 tall content scaled to 500 fills the 400 viewport vertically.
    expect(state.offset.dy, inInclusiveRange(400 - 300 * 2.5, -100 * 2.5));

    await _doubleTapAt(tester, const Offset(100, 200));
    expect(state.scale, 1);
    expect(state.offset, Offset.zero);
  });

  testWidgets('a screen reader activation toggles the zoom', (tester) async {
    final semantics = tester.ensureSemantics();
    final key = GlobalKey<ZoomableImageViewerState>();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(
            size: _viewport,
            child: ZoomableImageViewer(
              key: key,
              semanticLabel: 'photo.png',
              child: SizedBox.fromSize(size: _content),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final state = key.currentState!;
    final node = find.semantics.byLabel('photo.png');

    expect(
      tester.getSemantics(find.bySemanticsLabel('photo.png')),
      isSemantics(
        label: 'photo.png',
        isImage: true,
        hasTapAction: true,
        onTapHint: 'zoom in',
      ),
    );
    tester.semantics.tap(node);
    await tester.pumpAndSettle();
    expect(state.scale, 2.5);
    // Centered on the viewport, as there is no finger position.
    expect(state.offset.dx, closeTo(200 - 200 * 2.5, 0.01));
    expect(
      tester.getSemantics(find.bySemanticsLabel('photo.png')),
      isSemantics(label: 'photo.png', onTapHint: 'zoom out'),
    );

    tester.semantics.tap(node);
    await tester.pumpAndSettle();
    expect(state.scale, 1);
    expect(state.offset, Offset.zero);
    semantics.dispose();
  });

  testWidgets('a drag at fit scale resists and springs back to center', (
    tester,
  ) async {
    final key = await _pumpViewer(tester);
    final state = key.currentState!;

    final gesture = await tester.startGesture(const Offset(200, 200));
    await gesture.moveBy(const Offset(0, 20));
    await gesture.moveBy(const Offset(150, 150));
    await tester.pump();
    expect(state.offset.dx, greaterThan(0));
    expect(state.offset.dx, lessThan(150));
    expect(state.offset.dy, greaterThan(0));
    expect(state.offset.dy, lessThan(170));

    await gesture.up();
    await tester.pumpAndSettle();
    expect(state.scale, 1);
    expect(state.offset, Offset.zero);
  });

  testWidgets('a zoomed image springs back from past its edge', (tester) async {
    final key = await _pumpViewer(tester);
    final state = key.currentState!;
    await _doubleTapAt(tester, const Offset(0, 200));
    expect(state.scale, 2.5);
    expect(state.offset.dx, closeTo(0, 0.01));

    // Pull the left edge 200px into view.
    final gesture = await tester.startGesture(const Offset(200, 200));
    await gesture.moveBy(const Offset(20, 0));
    await gesture.moveBy(const Offset(180, 0));
    await tester.pump();
    expect(state.offset.dx, greaterThan(0));
    expect(state.offset.dx, lessThan(200));

    await gesture.up();
    await tester.pumpAndSettle();
    expect(state.offset.dx, closeTo(0, 0.01));
  });

  testWidgets('a fling near an edge keeps the finger speed up to the edge', (
    tester,
  ) async {
    final key = await _pumpViewer(tester);
    final state = key.currentState!;
    // Content x=380 stays under the tap: the right edge is 30px away.
    await _doubleTapAt(tester, const Offset(380, 200));
    const rightBound = 400 - 400 * 2.5;
    expect(state.offset.dx, closeTo(380 - 380 * 2.5, 0.01));

    // A short, fast flick that leaves a few pixels before the edge.
    await tester.flingFrom(const Offset(200, 200), const Offset(-40, 0), 3000);
    final released = state.offset.dx;
    expect(released, greaterThan(rightBound));
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    // At about 3000px/s the remaining gap closes within two frames instead
    // of easing in over half a second.
    expect(state.offset.dx, closeTo(rightBound, 0.01));
    await tester.pumpAndSettle();
    expect(state.offset.dx, closeTo(rightBound, 0.01));
  });

  testWidgets('a two-finger trackpad scroll pans the zoomed image', (
    tester,
  ) async {
    final key = await _pumpViewer(tester);
    final state = key.currentState!;
    await _doubleTapAt(tester, const Offset(200, 200));
    final before = state.offset;

    final trackpad = TestPointer(1, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(
      trackpad.panZoomStart(const Offset(200, 200)),
    );
    for (var dx = -10.0; dx >= -80; dx -= 10) {
      await tester.sendEventToBinding(
        trackpad.panZoomUpdate(const Offset(200, 200), pan: Offset(dx, 0)),
      );
    }
    await tester.pump();
    expect(state.scale, 2.5);
    expect(state.offset.dx, lessThan(before.dx - 40));
    expect(state.offset.dy, closeTo(before.dy, 0.01));
    await tester.sendEventToBinding(trackpad.panZoomEnd());
    await tester.pumpAndSettle();
    expect(state.scale, 2.5);
  });

  testWidgets('a fling while zoomed keeps moving and stops at the edge', (
    tester,
  ) async {
    final key = await _pumpViewer(tester);
    final state = key.currentState!;
    await _doubleTapAt(tester, const Offset(200, 200));
    final before = state.offset.dx;

    await tester.flingFrom(const Offset(200, 200), const Offset(-60, 0), 3000);
    await tester.pump();
    expect(state.isAnimating, isTrue);
    await tester.pumpAndSettle();
    expect(state.offset.dx, lessThan(before - 60));
    // Right edge of the 1000px-wide zoomed content meets the viewport.
    expect(state.offset.dx, greaterThanOrEqualTo(400 - 400 * 2.5 - 0.01));
  });

  testWidgets('pinching below fit size springs back to fit', (tester) async {
    final key = await _pumpViewer(tester);
    final state = key.currentState!;

    final a = await tester.startGesture(const Offset(100, 200));
    final b = await tester.startGesture(const Offset(300, 200), pointer: 2);
    await a.moveTo(const Offset(150, 200));
    await b.moveTo(const Offset(250, 200));
    await a.moveTo(const Offset(180, 200));
    await b.moveTo(const Offset(220, 200));
    await tester.pump();
    expect(state.scale, lessThan(1));
    expect(state.scale, greaterThanOrEqualTo(0.5));

    await a.up();
    await b.up();
    await tester.pumpAndSettle();
    expect(state.scale, 1);
    expect(state.offset, Offset.zero);
  });

  testWidgets('pinching past the max scale resists and settles at max', (
    tester,
  ) async {
    final key = await _pumpViewer(tester);
    final state = key.currentState!;

    final a = await tester.startGesture(const Offset(199, 200));
    final b = await tester.startGesture(const Offset(201, 200), pointer: 2);
    // Past the scale slop the gesture starts with a 21px span; pulling it to
    // 400px asks for about 19x.
    await a.moveTo(const Offset(180, 200));
    await a.moveTo(const Offset(0, 200));
    await b.moveTo(const Offset(400, 200));
    await tester.pump();
    expect(state.scale, greaterThan(8));
    expect(state.scale, lessThan(16));

    await a.up();
    await b.up();
    await tester.pumpAndSettle();
    expect(state.scale, 8);
  });

  testWidgets('a mouse wheel zooms around the pointer', (tester) async {
    final key = await _pumpViewer(tester);
    final state = key.currentState!;

    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(const Offset(200, 200)));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -200)));
    await tester.pump();
    expect(state.scale, greaterThan(2));

    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 2000)));
    await tester.pump();
    expect(state.scale, 1);
    expect(state.offset, Offset.zero);
  });
}
