// fake_async is supplied by flutter_test; dependency manifests are outside this job.
// ignore: depend_on_referenced_packages
// ignore_for_file: implementation_imports, public_member_api_docs

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_gesture_detector.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';
import 'package:monkeyssh/presentation/widgets/terminal_wheel_scroll_calibrator.dart';
import 'package:xterm/xterm.dart';

int _countOccurrences(String text, String pattern) {
  var count = 0;
  var start = 0;

  while (true) {
    final index = text.indexOf(pattern, start);
    if (index == -1) {
      return count;
    }
    count += 1;
    start = index + pattern.length;
  }
}

void _renderAdaptiveScrollRows(Terminal terminal, int firstRow) {
  final output = StringBuffer('\x1b[H\x1b[2J');
  for (var row = 0; row < terminal.viewHeight; row++) {
    output.write('adaptive row ${firstRow + row}');
    if (row + 1 < terminal.viewHeight) {
      output.write('\r\n');
    }
  }
  terminal.write(output.toString());
}

class _RecordingScrollBehavior extends ScrollBehavior {
  const _RecordingScrollBehavior(this.ballisticVelocities);

  final List<double> ballisticVelocities;

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      _RecordingScrollPhysics(ballisticVelocities.add);
}

class _RecordingScrollPhysics extends ScrollPhysics {
  const _RecordingScrollPhysics(this.recordVelocity, {super.parent});

  final ValueChanged<double> recordVelocity;

  @override
  _RecordingScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      _RecordingScrollPhysics(recordVelocity, parent: buildParent(ancestor));

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    recordVelocity(velocity);
    return super.createBallisticSimulation(position, velocity);
  }
}

Future<void> _pumpTerminal(
  WidgetTester tester,
  MonkeyTerminalView view, {
  double height = 200,
}) => tester.pumpWidget(
  MaterialApp(
    home: SizedBox(width: 300, height: height, child: view),
  ),
);

MonkeyTerminalViewState _terminalState(WidgetTester tester) =>
    tester.state(find.byType(MonkeyTerminalView));

MonkeyTerminalGestureDetector _gestureDetector(WidgetTester tester) =>
    tester.widget(find.byType(MonkeyTerminalGestureDetector));

/// Pans [dy] on a trackpad from the middle of the terminal.
Future<void> _panTrackpad(WidgetTester tester, double dy) async {
  final center = tester.getCenter(find.byType(MonkeyTerminalView));
  final gesture = await tester.createGesture(kind: PointerDeviceKind.trackpad);
  await gesture.panZoomStart(center);
  await tester.pump();
  await gesture.panZoomUpdate(center + Offset(0, dy), pan: Offset(0, dy));
  await tester.pump();
  await gesture.panZoomEnd();
}

extension on MonkeyTerminalGestureDetector {
  void startTouch(Offset position) => onTouchScrollStart!(
    DragStartDetails(kind: PointerDeviceKind.touch, localPosition: position),
  );

  /// Moves the touch to [position], reporting [dy] since the last update.
  void moveTouch(Offset position, {required double dy}) => onTouchScrollUpdate!(
    DragUpdateDetails(
      kind: PointerDeviceKind.touch,
      globalPosition: position,
      localPosition: position,
      delta: Offset(0, dy),
    ),
  );
}

void registerMonkeyTerminalViewTouchScrollTests() {
  group('monkey_terminal_view_touch_scroll', () {
    group('terminal wheel row displacement', () {
      const before = <String>[
        'header',
        'row one',
        'row two',
        'row three',
        'row four',
        'row five',
        'footer',
      ];

      test('detects one-row application scrolling', () {
        expect(
          resolveTerminalWheelRowsPerEvent(
            before: before,
            after: const <String>[
              'header',
              'row two',
              'row three',
              'row four',
              'row five',
              'row six',
              'footer',
            ],
          ),
          1,
        );
      });

      // A Hermes TUI with HERMES_TUI_SCROLL_SPEED raised moves that many
      // rows for one report, up to its cap of 20.
      for (final rows in const <int>[7, 20]) {
        test('detects $rows-row application scrolling', () {
          final lines = <String>[for (var row = 0; row < 60; row++) 'row $row'];
          expect(
            resolveTerminalWheelRowsPerEvent(
              before: <String>['header', ...lines.take(24), 'footer'],
              after: <String>['header', ...lines.skip(rows).take(24), 'footer'],
            ),
            rows,
          );
        });
      }

      test('does not attribute more than 20 rows to one report', () {
        final lines = <String>[for (var row = 0; row < 60; row++) 'row $row'];
        expect(
          resolveTerminalWheelRowsPerEvent(
            before: <String>['header', ...lines.take(30), 'footer'],
            after: <String>['header', ...lines.skip(21).take(30), 'footer'],
          ),
          isNull,
        );
      });

      test('does not infer a distance from an unrelated redraw', () {
        expect(
          resolveTerminalWheelRowsPerEvent(
            before: before,
            after: const <String>[
              'header',
              'alpha',
              'beta',
              'gamma',
              'delta',
              'epsilon',
              'footer',
            ],
          ),
          isNull,
        );
      });

      test('settles a canceled mouse probe until the next gesture', () {
        final calibrator = TerminalWheelScrollCalibrator();
        addTearDown(calibrator.dispose);
        expect(calibrator.begin(before: before, onSettled: (_, _) {}), isTrue);

        calibrator.cancelPending();

        expect(calibrator.needsMeasurement, isFalse);
        calibrator.reset();
        expect(calibrator.needsMeasurement, isTrue);
      });

      test('quarantines output that arrives after a timeout', () {
        fakeAsync((async) {
          final calibrator = TerminalWheelScrollCalibrator();

          expect(
            calibrator.begin(before: before, onSettled: (_, _) {}),
            isTrue,
          );

          async.elapse(const Duration(milliseconds: 301));
          expect(calibrator.observingTerminalOutput, isTrue);
          expect(calibrator.needsMeasurement, isFalse);

          calibrator.beginGesture();
          expect(calibrator.needsMeasurement, isFalse);
          calibrator.terminalChanged(const <String>[
            'header',
            'row seven',
            'row eight',
            'row nine',
            'row ten',
            'row eleven',
            'footer',
          ]);
          async.elapse(const Duration(milliseconds: 61));

          expect(calibrator.rowsPerEvent, 1);
          expect(calibrator.observingTerminalOutput, isFalse);
          expect(calibrator.needsMeasurement, isFalse);
          calibrator.beginGesture();
          expect(calibrator.needsMeasurement, isTrue);

          calibrator.dispose();
        });
      });

      test('no-output quarantine expiry keeps fallback settled', () {
        fakeAsync((async) {
          final calibrator = TerminalWheelScrollCalibrator();

          expect(
            calibrator.begin(before: before, onSettled: (_, _) {}),
            isTrue,
          );

          async.elapse(const Duration(milliseconds: 301));
          expect(calibrator.observingTerminalOutput, isTrue);
          async.elapse(const Duration(milliseconds: 901));

          expect(calibrator.observingTerminalOutput, isFalse);
          expect(calibrator.needsMeasurement, isFalse);
          calibrator.beginGesture();
          expect(calibrator.needsMeasurement, isTrue);

          calibrator.dispose();
        });
      });

      test('keeps observing after an unrelated redraw', () {
        fakeAsync((async) {
          final calibrator = TerminalWheelScrollCalibrator();

          ({int previous, int current})? settled;
          expect(
            calibrator.begin(
              before: before,
              onSettled: (previous, current) {
                settled = (previous: previous, current: current);
              },
            ),
            isTrue,
          );

          calibrator.terminalChanged(const <String>[
            'header',
            'alpha',
            'beta',
            'gamma',
            'delta',
            'epsilon',
            'footer',
          ]);
          async.elapse(const Duration(milliseconds: 61));

          expect(settled, isNull);
          expect(calibrator.waitingForResponse, isTrue);

          calibrator.terminalChanged(const <String>[
            'header',
            'row four',
            'row five',
            'row six',
            'row seven',
            'row eight',
            'footer',
          ]);
          async.elapse(const Duration(milliseconds: 61));

          expect(settled, (previous: 1, current: 3));
          expect(calibrator.waitingForResponse, isFalse);
          calibrator.beginGesture();
          expect(calibrator.needsMeasurement, isFalse);

          calibrator.dispose();
        });
      });

      test('uses a late response when the hard timeout settles', () {
        fakeAsync((async) {
          final calibrator = TerminalWheelScrollCalibrator();

          ({int previous, int current})? settled;
          expect(
            calibrator.begin(
              before: before,
              onSettled: (previous, current) {
                settled = (previous: previous, current: current);
              },
            ),
            isTrue,
          );

          async.elapse(const Duration(milliseconds: 250));
          calibrator.terminalChanged(const <String>[
            'header',
            'row four',
            'row five',
            'row six',
            'row seven',
            'row eight',
            'footer',
          ]);
          async.elapse(const Duration(milliseconds: 51));

          expect(settled, (previous: 1, current: 3));
          expect(calibrator.waitingForResponse, isFalse);
          calibrator.beginGesture();
          expect(calibrator.needsMeasurement, isFalse);

          calibrator.reset();
          expect(calibrator.rowsPerEvent, 3);
          expect(calibrator.needsMeasurement, isTrue);

          calibrator.reset(forgetEstimate: true);
          expect(calibrator.rowsPerEvent, 1);

          calibrator.dispose();
        });
      });
    });

    testWidgets('touch cadence adapts to application wheel row granularity', (
      tester,
    ) async {
      for (final rowsPerWheelEvent in <int>[1, 3]) {
        final terminal = Terminal()
          ..resize(40, 10)
          ..useAltBuffer()
          ..setMouseMode(MouseMode.upDownScroll)
          ..setMouseReportMode(MouseReportMode.sgr);

        await _pumpTerminal(
          tester,
          MonkeyTerminalView(
            terminal,
            autoResize: false,
            hardwareKeyboardOnly: true,
            touchScrollToTerminal: true,
          ),
        );
        await tester.pump();
        _renderAdaptiveScrollRows(terminal, 0);
        await tester.pump();

        final output = <String>[];
        terminal.onOutput = (data) {
          output.add(data);
          if (output.length == 1) {
            scheduleMicrotask(
              () => _renderAdaptiveScrollRows(terminal, rowsPerWheelEvent),
            );
          }
        };

        final terminalState = _terminalState(tester);
        final lineHeight = terminalState.renderTerminal.lineHeight;
        final detector = _gestureDetector(tester)
          ..startTouch(const Offset(150, 100))
          ..moveTouch(Offset(150, 100 - lineHeight * 3), dy: -lineHeight * 3);
        expect(output, hasLength(1));

        detector
          ..startTouch(Offset(150, 100 - lineHeight * 3))
          ..moveTouch(Offset(150, 100 - lineHeight * 6), dy: -lineHeight * 3);
        expect(output, hasLength(1));

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        await tester.pumpAndSettle();

        expect(
          _countOccurrences(output.join(), '\x1b[<65;'),
          6 ~/ rowsPerWheelEvent,
        );

        detector
          ..startTouch(Offset(150, 100 - lineHeight * 6))
          ..moveTouch(Offset(150, 100 - lineHeight * 12), dy: -lineHeight * 6);

        // Once measured, a later gesture emits without another response probe.
        // Every responder starts with one report; only persistent queued movement
        // increases the frame budget.
        final reportsBeforeGesture = 6 ~/ rowsPerWheelEvent;
        final reportsInGesture = 6 ~/ rowsPerWheelEvent;
        expect(
          _countOccurrences(output.join(), '\x1b[<65;'),
          reportsBeforeGesture + 1,
        );
        await tester.pumpAndSettle();
        expect(
          _countOccurrences(output.join(), '\x1b[<65;'),
          reportsBeforeGesture + reportsInGesture,
        );

        final reportsAfterLearnedGesture = 12 ~/ rowsPerWheelEvent;
        terminal.write('\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l');
        await tester.pump();
        terminal.write('\x1b[?1000h\x1b[?1006h');
        await tester.pump();
        detector
          ..startTouch(Offset(150, 100 - lineHeight * 12))
          ..moveTouch(Offset(150, 100 - lineHeight * 15), dy: -lineHeight * 3);
        expect(
          _countOccurrences(output.join(), '\x1b[<65;'),
          reportsAfterLearnedGesture + 1,
        );

        // If the transport re-probe receives no measurable redraw, keep the
        // previous safe gain instead of falling back to a fast one-row estimate.
        await tester.pump(const Duration(milliseconds: 301));
        await tester.pumpAndSettle();
        expect(
          _countOccurrences(output.join(), '\x1b[<65;'),
          reportsAfterLearnedGesture + 3 ~/ rowsPerWheelEvent,
        );
        detector.onTouchScrollCancel!();
      }
    });

    testWidgets('cancel keeps an emitted calibration probe in flight', (
      tester,
    ) async {
      final terminal = Terminal()
        ..resize(40, 10)
        ..useAltBuffer()
        ..setMouseMode(MouseMode.upDownScroll)
        ..setMouseReportMode(MouseReportMode.sgr);

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          autoResize: false,
          hardwareKeyboardOnly: true,
          touchScrollToTerminal: true,
        ),
      );
      _renderAdaptiveScrollRows(terminal, 0);
      await tester.pump();

      final output = <String>[];
      terminal.onOutput = output.add;
      final state = _terminalState(tester);
      final lineHeight = state.renderTerminal.lineHeight;
      final detector = _gestureDetector(tester);

      void startAndDrag(double rows) {
        detector
          ..startTouch(const Offset(150, 100))
          ..moveTouch(
            Offset(150, 100 - lineHeight * rows),
            dy: -lineHeight * rows,
          );
      }

      startAndDrag(1);
      expect(_countOccurrences(output.join(), '\x1b[<65;'), 1);
      detector.onTouchScrollCancel!();

      startAndDrag(1);
      expect(_countOccurrences(output.join(), '\x1b[<65;'), 1);

      _renderAdaptiveScrollRows(terminal, 3);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      detector.moveTouch(
        Offset(150, 100 - lineHeight * 5),
        dy: -lineHeight * 4,
      );
      expect(_countOccurrences(output.join(), '\x1b[<65;'), 2);
      detector.onTouchScrollCancel!();
    });

    testWidgets('calibrated sub-step distance accumulates across gestures', (
      tester,
    ) async {
      final terminal = Terminal()
        ..resize(40, 10)
        ..useAltBuffer()
        ..setMouseMode(MouseMode.upDownScroll)
        ..setMouseReportMode(MouseReportMode.sgr);

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          autoResize: false,
          hardwareKeyboardOnly: true,
          touchScrollToTerminal: true,
        ),
      );
      _renderAdaptiveScrollRows(terminal, 0);
      await tester.pump();

      final output = <String>[];
      terminal.onOutput = (data) {
        output.add(data);
        if (_countOccurrences(output.join(), '\x1b[<65;') == 1) {
          scheduleMicrotask(() => _renderAdaptiveScrollRows(terminal, 3));
        }
      };
      final state = _terminalState(tester);
      final lineHeight = state.renderTerminal.lineHeight;
      final detector = _gestureDetector(tester);

      void dragOneRow() {
        detector
          ..startTouch(const Offset(150, 100))
          ..moveTouch(Offset(150, 100 - lineHeight), dy: -lineHeight)
          ..onTouchScrollEnd!(DragEndDetails(primaryVelocity: 0));
      }

      dragOneRow();
      expect(_countOccurrences(output.join(), '\x1b[<65;'), 1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      for (var gesture = 0; gesture < 5; gesture++) {
        dragOneRow();
      }

      expect(_countOccurrences(output.join(), '\x1b[<65;'), 2);
      detector.onTouchScrollCancel!();
    });

    testWidgets('wheel calibration timeout drains queued touch distance', (
      tester,
    ) async {
      final terminal = Terminal()
        ..resize(40, 10)
        ..useAltBuffer()
        ..setMouseMode(MouseMode.upDownScroll)
        ..setMouseReportMode(MouseReportMode.sgr);

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          autoResize: false,
          hardwareKeyboardOnly: true,
          touchScrollToTerminal: true,
        ),
      );
      _renderAdaptiveScrollRows(terminal, 0);
      await tester.pump();

      final output = <String>[];
      terminal.onOutput = output.add;
      final terminalState = _terminalState(tester);
      final lineHeight = terminalState.renderTerminal.lineHeight;
      final detector = _gestureDetector(tester)
        ..startTouch(const Offset(150, 100))
        ..moveTouch(Offset(150, 100 - lineHeight * 3), dy: -lineHeight * 3);

      expect(output, hasLength(1));
      await tester.pump(const Duration(milliseconds: 301));
      await tester.pumpAndSettle();
      expect(_countOccurrences(output.join(), '\x1b[<65;'), 3);
      detector.onTouchScrollCancel!();
    });

    testWidgets('touch scroll falls back to arrow keys in alt buffer', (
      tester,
    ) async {
      final terminal = Terminal()..useAltBuffer();
      final output = <String>[];
      terminal.onOutput = output.add;

      final expectedOutput = <String>[];
      Terminal()
        ..onOutput = expectedOutput.add
        ..keyInput(TerminalKey.arrowDown);
      final expectedArrowDown = expectedOutput.join();

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          hardwareKeyboardOnly: true,
          touchScrollToTerminal: true,
        ),
      );

      await tester.drag(find.byType(MonkeyTerminalView), const Offset(0, -120));
      await tester.pump();

      expect(output.join(), contains(expectedArrowDown));
    });

    testWidgets('touch scroll sends wheel input for mouse-reporting apps', (
      tester,
    ) async {
      final terminal = Terminal()
        ..setMouseMode(MouseMode.upDownScroll)
        ..setMouseReportMode(MouseReportMode.sgr);
      final output = <String>[];
      terminal.onOutput = output.add;

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          hardwareKeyboardOnly: true,
          touchScrollToTerminal: true,
        ),
      );

      await tester.drag(find.byType(MonkeyTerminalView), const Offset(0, -120));
      await tester.pump();

      expect(output.join(), contains('\u001b[<65;'));
      expect(output.join(), isNot(contains('\u001b[B')));
    });

    testWidgets(
      'forced touch scroll sends SGR wheel before mouse mode is known',
      (tester) async {
        final terminal = Terminal();
        final output = <String>[];
        terminal.onOutput = output.add;

        final arrowOutput = <String>[];
        Terminal()
          ..onOutput = arrowOutput.add
          ..keyInput(TerminalKey.arrowDown);

        await _pumpTerminal(
          tester,
          MonkeyTerminalView(
            terminal,
            hardwareKeyboardOnly: true,
            touchScrollToTerminal: true,
            simulateScroll: false,
            forceSgrTouchScroll: true,
          ),
        );

        await tester.drag(
          find.byType(MonkeyTerminalView),
          const Offset(0, -120),
        );
        await tester.pump();

        expect(output.join(), contains('\u001b[<65;'));
        expect(output.join(), isNot(contains(arrowOutput.join())));
      },
    );

    testWidgets('forced SGR touch scroll emits one event per dragged row', (
      tester,
    ) async {
      final terminal = Terminal();
      final output = <String>[];
      terminal.onOutput = output.add;

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          hardwareKeyboardOnly: true,
          touchScrollToTerminal: true,
          simulateScroll: false,
          forceSgrTouchScroll: true,
        ),
      );

      final terminalState = _terminalState(tester);
      final lineHeight = terminalState.renderTerminal.lineHeight;
      expect(lineHeight, greaterThan(0));

      final detector = _gestureDetector(tester)
        ..startTouch(const Offset(150, 100))
        ..moveTouch(
          Offset(150, 100 - lineHeight * 0.75),
          dy: -lineHeight * 0.75,
        );
      await tester.pump();

      expect(output, isEmpty);

      detector.moveTouch(Offset(150, 100 - lineHeight), dy: -lineHeight * 0.25);
      await tester.pump();

      expect(output, hasLength(1));
      expect(_countOccurrences(output.single, '\u001b[<65;'), 1);
      // Touch reports pad the column with a zero so the MonkeyMux Pi
      // extension can exempt them from Pi's wheel acceleration.
      expect(
        output.single,
        matches(RegExp(r'^\x1b\[<65;0[1-9]\d*;[1-9]\d*M$')),
      );
    });

    testWidgets(
      'reported wheel scrolling increases batching only for persistent backlog',
      (tester) async {
        final terminal = Terminal();
        final output = <String>[];
        terminal.onOutput = output.add;

        await _pumpTerminal(
          tester,
          MonkeyTerminalView(
            terminal,
            hardwareKeyboardOnly: true,
            touchScrollToTerminal: true,
            simulateScroll: false,
            forceSgrTouchScroll: true,
          ),
        );

        final state = _terminalState(tester);
        final detector = _gestureDetector(tester);
        final lineHeight = state.renderTerminal.lineHeight;
        detector
          ..startTouch(const Offset(150, 100))
          ..moveTouch(Offset(150, 100 - lineHeight * 10), dy: -lineHeight * 10)
          ..moveTouch(const Offset(150, 180), dy: lineHeight * 4);

        // Start linewise, then increase the budget only while the backlog
        // survives across frames. Direction order remains exact.
        expect(output, hasLength(1));
        expect(_countOccurrences(output.single, '\u001b[<65;'), 1);
        await tester.pump();
        expect(output, hasLength(2));
        expect(_countOccurrences(output[1], '\u001b[<65;'), 2);
        await tester.pump();
        expect(output, hasLength(3));
        expect(_countOccurrences(output[2], '\u001b[<65;'), 3);
        await tester.pump();
        expect(output, hasLength(4));
        expect(_countOccurrences(output[3], '\u001b[<65;'), 4);
        await tester.pump();
        expect(output, hasLength(5));
        expect(_countOccurrences(output[4], '\u001b[<64;'), 4);
        final joined = output.join();
        expect(_countOccurrences(joined, '\u001b[<65;'), 10);
        expect(_countOccurrences(joined, '\u001b[<64;'), 4);
        final down = RegExp(r'\x1b\[<65;\d+;(\d+)M').firstMatch(joined);
        final up = RegExp(r'\x1b\[<64;\d+;(\d+)M').firstMatch(joined);
        expect(down, isNotNull);
        expect(up, isNotNull);
        expect(down!.group(1), isNot(up!.group(1)));
      },
    );

    testWidgets(
      'mouse reporting and arrow fallback use the same touch scroll steps',
      (tester) async {
        final expectedOutput = <String>[];
        Terminal()
          ..onOutput = expectedOutput.add
          ..keyInput(TerminalKey.arrowDown);
        final expectedArrowDown = expectedOutput.join();

        final arrowTerminal = Terminal()..useAltBuffer();
        final arrowOutput = <String>[];
        arrowTerminal.onOutput = arrowOutput.add;

        await _pumpTerminal(
          tester,
          MonkeyTerminalView(
            arrowTerminal,
            hardwareKeyboardOnly: true,
            touchScrollToTerminal: true,
          ),
        );

        _gestureDetector(tester)
          ..startTouch(const Offset(150, 100))
          ..moveTouch(const Offset(150, 10), dy: -240);
        await tester.pump();

        final arrowCount = _countOccurrences(
          arrowOutput.join(),
          expectedArrowDown,
        );
        expect(arrowCount, greaterThan(0));

        final wheelTerminal = Terminal()
          ..useAltBuffer()
          ..setMouseMode(MouseMode.upDownScroll)
          ..setMouseReportMode(MouseReportMode.sgr);
        final wheelOutput = <String>[];
        wheelTerminal.onOutput = wheelOutput.add;

        await _pumpTerminal(
          tester,
          MonkeyTerminalView(
            wheelTerminal,
            hardwareKeyboardOnly: true,
            touchScrollToTerminal: true,
          ),
        );

        _gestureDetector(tester)
          ..startTouch(const Offset(150, 100))
          ..moveTouch(const Offset(150, 10), dy: -240);
        await tester.pump();
        await tester.pumpAndSettle();

        final wheelCount = _countOccurrences(wheelOutput.join(), '\u001b[<65;');
        expect(wheelCount, greaterThan(0));
        expect(wheelCount, arrowCount);
      },
    );

    testWidgets('direct terminal scrollback follows touch drags at 1x', (
      tester,
    ) async {
      final terminal = Terminal(maxLines: 200)
        ..write(List.filled(100, 'line\r\n').join());
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          scrollController: scrollController,
          hardwareKeyboardOnly: true,
        ),
      );
      await tester.pump();

      expect(scrollController.offset, greaterThan(100));
      final gesture = await tester.createGesture();
      await gesture.down(tester.getCenter(find.byType(MonkeyTerminalView)));
      await gesture.moveBy(const Offset(0, 20));
      await tester.pump();

      final offsetAfterDragStart = scrollController.offset;
      await gesture.moveBy(const Offset(0, 20));
      await tester.pump();

      expect(offsetAfterDragStart - scrollController.offset, closeTo(20, 0.01));
      await gesture.up();
    });

    testWidgets('direct touch fling preserves platform velocity', (
      tester,
    ) async {
      final terminal = Terminal(maxLines: 200)
        ..write(List.filled(100, 'line\r\n').join());
      final scrollController = ScrollController();
      final ballisticVelocities = <double>[];
      addTearDown(scrollController.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: ScrollConfiguration(
            behavior: _RecordingScrollBehavior(ballisticVelocities),
            child: SizedBox(
              width: 300,
              height: 200,
              child: MonkeyTerminalView(
                terminal,
                scrollController: scrollController,
                hardwareKeyboardOnly: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.fling(
        find.byType(MonkeyTerminalView),
        const Offset(0, 80),
        1000,
      );
      await tester.pump();

      expect(ballisticVelocities, isNotEmpty);
      expect(
        ballisticVelocities.any(
          (velocity) => velocity.abs() >= 800 && velocity.abs() <= 1200,
        ),
        isTrue,
      );
    });

    testWidgets('touch down holds an active direct scrollback fling', (
      tester,
    ) async {
      final terminal = Terminal(maxLines: 300)
        ..write(List.filled(200, 'line\r\n').join());
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          scrollController: scrollController,
          hardwareKeyboardOnly: true,
        ),
      );
      await tester.pump();

      await tester.fling(
        find.byType(MonkeyTerminalView),
        const Offset(0, 120),
        3000,
      );
      await tester.pump(const Duration(milliseconds: 16));

      final gesture = await tester.createGesture();
      await gesture.down(tester.getCenter(find.byType(MonkeyTerminalView)));
      await tester.pump();
      final heldOffset = scrollController.offset;
      await tester.pump(const Duration(milliseconds: 250));

      expect(scrollController.offset, closeTo(heldOffset, 0.01));
      await gesture.up();
    });

    testWidgets('alt buffer assigns touch to a dedicated recognizer', (
      tester,
    ) async {
      final terminal = Terminal()..useAltBuffer();
      await _pumpTerminal(
        tester,
        MonkeyTerminalView(terminal, hardwareKeyboardOnly: true),
      );

      final scrollables = find.byType(Scrollable);
      expect(scrollables, findsNWidgets(2));
      for (final element in scrollables.evaluate()) {
        final behavior = ScrollConfiguration.of(element);
        expect(behavior.dragDevices, isNot(contains(PointerDeviceKind.touch)));
        expect(behavior.dragDevices, contains(PointerDeviceKind.trackpad));
      }

      final gestureDetector = _gestureDetector(tester);
      expect(gestureDetector.touchScrollVelocityTrackerBuilder, isNotNull);
      final terminalContext = tester.element(find.byType(MonkeyTerminalView));
      final inheritedBehavior = ScrollConfiguration.of(terminalContext);
      expect(
        gestureDetector.touchScrollMultitouchDragStrategy,
        inheritedBehavior.getMultitouchDragStrategy(terminalContext),
      );
    });

    testWidgets('canceling direct touch scroll releases its drag activity', (
      tester,
    ) async {
      final terminal = Terminal(maxLines: 200)
        ..write(List.filled(100, 'line\r\n').join());
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          scrollController: scrollController,
          hardwareKeyboardOnly: true,
        ),
      );
      await tester.pump();

      final detector = _gestureDetector(tester);
      detector.onTouchScrollStart!(
        DragStartDetails(
          globalPosition: const Offset(150, 100),
          localPosition: const Offset(150, 100),
          kind: PointerDeviceKind.touch,
        ),
      );
      detector.onTouchScrollUpdate!(
        DragUpdateDetails(
          globalPosition: const Offset(150, 120),
          localPosition: const Offset(150, 120),
          delta: const Offset(0, 20),
          primaryDelta: 20,
          kind: PointerDeviceKind.touch,
        ),
      );
      await tester.pump();
      final offsetAfterUpdate = scrollController.offset;

      detector.onTouchScrollCancel!();
      detector.onTouchScrollUpdate!(
        DragUpdateDetails(
          globalPosition: const Offset(150, 140),
          localPosition: const Offset(150, 140),
          delta: const Offset(0, 20),
          primaryDelta: 20,
          kind: PointerDeviceKind.touch,
        ),
      );
      await tester.pump();

      expect(scrollController.offset, offsetAfterUpdate);
    });

    testWidgets('direct terminal scrollback keeps trackpad drags at 1x', (
      tester,
    ) async {
      final terminal = Terminal(maxLines: 200)
        ..write(List.filled(100, 'line\r\n').join());
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          scrollController: scrollController,
          hardwareKeyboardOnly: true,
        ),
      );
      await tester.pump();

      final center = tester.getCenter(find.byType(MonkeyTerminalView));
      final gesture = await tester.createGesture(
        kind: PointerDeviceKind.trackpad,
      );
      await gesture.panZoomStart(center);
      await gesture.panZoomUpdate(
        center + const Offset(0, 20),
        pan: const Offset(0, 20),
      );
      await tester.pump();

      final offsetAfterFirstUpdate = scrollController.offset;
      await gesture.panZoomUpdate(
        center + const Offset(0, 40),
        pan: const Offset(0, 40),
      );
      await tester.pump();

      expect(
        offsetAfterFirstUpdate - scrollController.offset,
        closeTo(20, 0.01),
      );
      await gesture.panZoomEnd();
    });

    testWidgets('direct terminal scrollback keeps mouse wheels at 1x', (
      tester,
    ) async {
      final terminal = Terminal(maxLines: 200)
        ..write(List.filled(100, 'line\r\n').join());
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          scrollController: scrollController,
          hardwareKeyboardOnly: true,
        ),
      );
      await tester.pump();

      final offsetBeforeWheel = scrollController.offset;
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(find.byType(MonkeyTerminalView)),
          scrollDelta: const Offset(0, -20),
        ),
      );
      await tester.pump();

      expect(offsetBeforeWheel - scrollController.offset, closeTo(20, 0.01));
    });

    testWidgets('direct scrollback leaves ambient physics to Scrollable', (
      tester,
    ) async {
      await _pumpTerminal(
        tester,
        MonkeyTerminalView(Terminal(), hardwareKeyboardOnly: true),
      );

      final scrollable = tester.widget<Scrollable>(find.byType(Scrollable));
      expect(scrollable.physics, isNull);
    });

    testWidgets(
      'resetWheelScrollCalibration forgets prior window cadence without remounting',
      (tester) async {
        final terminal = Terminal()
          ..useAltBuffer()
          ..setMouseMode(MouseMode.upDownScrollMove)
          ..setMouseReportMode(MouseReportMode.sgr);
        var topRow = 40;
        var rowsPerWheel = 1;
        var wheelCount = 0;
        terminal.onOutput = (data) {
          final upMatches = RegExp(r'\x1b\[<64;').allMatches(data).length;
          if (upMatches == 0) {
            return;
          }
          wheelCount += upMatches;
          topRow -= upMatches * rowsPerWheel;
          _renderAdaptiveScrollRows(terminal, topRow);
        };

        await _pumpTerminal(
          tester,
          MonkeyTerminalView(
            terminal,
            hardwareKeyboardOnly: true,
            touchScrollToTerminal: true,
            simulateScroll: false,
            forceSgrTouchScroll: true,
          ),
          height: 240,
        );
        _renderAdaptiveScrollRows(terminal, topRow);
        await tester.pump();

        final state = _terminalState(tester);
        final lineHeight = state.renderTerminal.lineHeight;
        final detector = _gestureDetector(tester);

        Future<void> dragUpRows(int rows) async {
          detector
            ..startTouch(const Offset(150, 100))
            ..moveTouch(
              Offset(150, 100 + lineHeight * rows),
              dy: lineHeight * rows,
            );
          await tester.pump(const Duration(milliseconds: 80));
          await tester.pumpAndSettle();
        }

        // Window 1 moves one row per wheel report.
        await dragUpRows(5);
        expect(wheelCount, 5);

        // Switching mux windows keeps the same Terminal and mouse mode while
        // switching to a three-row responder. Resetting calibration must drop
        // the prior one-row estimate and re-measure three rows per event.
        rowsPerWheel = 3;
        wheelCount = 0;
        state.resetWheelScrollCalibration(forgetEstimate: true);
        expect(state.mounted, isTrue);

        await dragUpRows(9);
        expect(wheelCount, 3);

        // Switching back to a non-responding window must fall back to one row
        // per event rather than retaining the previous window's three-row step.
        rowsPerWheel = 0;
        wheelCount = 0;
        state.resetWheelScrollCalibration(forgetEstimate: true);

        await dragUpRows(1);
        expect(wheelCount, 1);
        await tester.pump(const Duration(milliseconds: 350));

        // After the timeout fallback, another one-row drag still uses one row
        // per event instead of waiting for three rows.
        wheelCount = 0;
        await dragUpRows(1);
        expect(wheelCount, 1);
        await tester.pump(const Duration(milliseconds: 1000));
      },
    );

    testWidgets(
      'touch and trackpad calibrate independently when alternating on one view',
      (tester) async {
        final touchReport = RegExp(r'\x1b\[<64;0\d+;\d+M');
        final pointerReport = RegExp(r'\x1b\[<64;[1-9]\d*;\d+M');

        Future<void> verifyOrder({required bool trackpadFirst}) async {
          final terminal = Terminal()
            ..useAltBuffer()
            ..setMouseMode(MouseMode.upDownScrollMove)
            ..setMouseReportMode(MouseReportMode.sgr);
          var topRow = 80;
          var touchCount = 0;
          var pointerCount = 0;
          terminal.onOutput = (data) {
            final touchMatches = touchReport.allMatches(data).length;
            final pointerMatches = pointerReport.allMatches(data).length;
            if (touchMatches == 0 && pointerMatches == 0) {
              return;
            }
            touchCount += touchMatches;
            pointerCount += pointerMatches;
            // Mirrors Copilot CLI behind MonkeyMux: touch-marked reports step
            // one row while unmarked trackpad/mouse wheel reports step three.
            topRow -= touchMatches + pointerMatches * 3;
            _renderAdaptiveScrollRows(terminal, topRow);
          };

          await _pumpTerminal(
            tester,
            MonkeyTerminalView(
              terminal,
              hardwareKeyboardOnly: true,
              simulateScroll: false,
            ),
            height: 240,
          );
          _renderAdaptiveScrollRows(terminal, topRow);
          await tester.pump();

          final state = _terminalState(tester);
          final lineHeight = state.renderTerminal.lineHeight;
          final center = tester.getCenter(find.byType(MonkeyTerminalView));
          final detector = _gestureDetector(tester);

          Future<void> trackpadPanUpRows(int rows) async {
            await _panTrackpad(tester, lineHeight * rows);
            await tester.pump(const Duration(milliseconds: 80));
            await tester.pumpAndSettle();
            await tester.pump(const Duration(milliseconds: 80));
          }

          Future<void> touchDragUpRows(int rows) async {
            detector
              ..startTouch(center)
              ..moveTouch(
                center + Offset(0, lineHeight * rows),
                dy: lineHeight * rows,
              );
            await tester.pump(const Duration(milliseconds: 80));
            await tester.pumpAndSettle();
            await tester.pump(const Duration(milliseconds: 80));
          }

          if (trackpadFirst) {
            await trackpadPanUpRows(9);
            expect(pointerCount, 3);
            expect(touchCount, 0);

            // Switching directly to touch without resetting must still move
            // nine rows at one row per touch report.
            await touchDragUpRows(9);
            expect(touchCount, 9);
            expect(pointerCount, 3);
          } else {
            await touchDragUpRows(9);
            expect(touchCount, 9);
            expect(pointerCount, 0);

            // Switching directly to trackpad without resetting must calibrate
            // to three rows per report instead of emitting nine reports.
            await trackpadPanUpRows(9);
            expect(pointerCount, 3);
            expect(touchCount, 9);
          }
        }

        await verifyOrder(trackpadFirst: true);
        await verifyOrder(trackpadFirst: false);
      },
    );

    testWidgets(
      'switching between touch and trackpad before calibration settles ignores coalesced redraw',
      (tester) async {
        final touchReport = RegExp(r'\x1b\[<64;0\d+;\d+M');
        final pointerReport = RegExp(r'\x1b\[<64;[1-9]\d*;\d+M');

        Future<void> verifyOverlap({
          required bool touchFirst,
          bool preCalibratePointer = false,
        }) async {
          final terminal = Terminal()
            ..useAltBuffer()
            ..setMouseMode(MouseMode.upDownScrollMove)
            ..setMouseReportMode(MouseReportMode.sgr);
          var topRow = 120;
          var deferResponses = false;
          var pendingRows = 0;
          var touchCount = 0;
          var pointerCount = 0;
          terminal.onOutput = (data) {
            final touchMatches = touchReport.allMatches(data).length;
            final pointerMatches = pointerReport.allMatches(data).length;
            if (touchMatches == 0 && pointerMatches == 0) {
              return;
            }
            touchCount += touchMatches;
            pointerCount += pointerMatches;
            final deltaRows = touchMatches + pointerMatches * 3;
            if (deferResponses) {
              pendingRows += deltaRows;
            } else {
              topRow -= deltaRows;
              _renderAdaptiveScrollRows(terminal, topRow);
            }
          };

          await _pumpTerminal(
            tester,
            MonkeyTerminalView(
              terminal,
              hardwareKeyboardOnly: true,
              simulateScroll: false,
            ),
            height: 240,
          );
          _renderAdaptiveScrollRows(terminal, topRow);
          await tester.pump();

          final state = _terminalState(tester);
          final lineHeight = state.renderTerminal.lineHeight;
          final center = tester.getCenter(find.byType(MonkeyTerminalView));
          final detector = _gestureDetector(tester);

          Future<void> sendTrackpadPan(int rows) async {
            await _panTrackpad(tester, lineHeight * rows);
            await tester.pump();
          }

          Future<void> sendTouchDrag(int rows) async {
            detector
              ..startTouch(center)
              ..moveTouch(
                center + Offset(0, lineHeight * rows),
                dy: lineHeight * rows,
              );
            await tester.pump();
          }

          if (preCalibratePointer) {
            await sendTrackpadPan(6);
            await tester.pump(const Duration(milliseconds: 80));
            await tester.pumpAndSettle();
            await tester.pump(const Duration(milliseconds: 80));
            expect(pointerCount, 2);
            expect(touchCount, 0);
            pointerCount = 0;
          }

          // Hold SSH redraws so both input methods put a report on the wire
          // before a single coalesced four-row redraw arrives.
          deferResponses = true;
          if (touchFirst) {
            await sendTouchDrag(4);
            expect(touchCount, 1);
            expect(pointerCount, 0);

            await sendTrackpadPan(preCalibratePointer ? 3 : 1);
            expect(pointerCount, 1);
          } else {
            await sendTrackpadPan(4);
            expect(pointerCount, 1);
            expect(touchCount, 0);

            await sendTouchDrag(1);
            expect(touchCount, 1);
          }
          expect(pendingRows, 4);

          // Deliver the coalesced four-row redraw and let quarantine settle.
          // Neither calibrator may persist four rows per report, and aborted
          // remainder from the first gesture must not drain.
          topRow -= pendingRows;
          pendingRows = 0;
          _renderAdaptiveScrollRows(terminal, topRow);
          await tester.pump(const Duration(milliseconds: 100));
          await tester.pumpAndSettle();
          expect(touchCount, 1);
          expect(pointerCount, 1);

          // Subsequent clean gestures calibrate to their own true step sizes.
          deferResponses = false;
          touchCount = 0;
          pointerCount = 0;

          await sendTouchDrag(9);
          await tester.pump(const Duration(milliseconds: 80));
          await tester.pumpAndSettle();
          await tester.pump(const Duration(milliseconds: 80));
          expect(touchCount, 9);
          expect(pointerCount, 0);

          await sendTrackpadPan(9);
          await tester.pump(const Duration(milliseconds: 80));
          await tester.pumpAndSettle();
          await tester.pump(const Duration(milliseconds: 80));
          expect(pointerCount, 3);
          expect(touchCount, 9);
        }

        await verifyOverlap(touchFirst: true);
        await verifyOverlap(touchFirst: false);
        await verifyOverlap(touchFirst: true, preCalibratePointer: true);
      },
    );

    testWidgets(
      'resetWheelScrollCalibration clears pending trackpad scroll distance without remounting',
      (tester) async {
        final terminal = Terminal()
          ..useAltBuffer()
          ..setMouseMode(MouseMode.upDownScrollMove)
          ..setMouseReportMode(MouseReportMode.sgr);
        final output = <String>[];
        terminal.onOutput = output.add;

        await _pumpTerminal(
          tester,
          MonkeyTerminalView(
            terminal,
            hardwareKeyboardOnly: true,
            simulateScroll: false,
          ),
          height: 240,
        );
        _renderAdaptiveScrollRows(terminal, 60);
        await tester.pump();

        final state = _terminalState(tester);
        final lineHeight = state.renderTerminal.lineHeight;

        // Start a multi-row trackpad pan so the first probe is emitted and the
        // remaining distance waits for calibration to settle.
        await _panTrackpad(tester, lineHeight * 4);
        await tester.pump();
        expect(output, hasLength(1));

        // Switch windows while the probe is still pending. The leftover
        // multi-row distance must not drain into the new window.
        output.clear();
        state.resetWheelScrollCalibration(forgetEstimate: true);
        expect(state.mounted, isTrue);

        await _panTrackpad(tester, lineHeight * 0.5);
        await tester.pump(const Duration(milliseconds: 350));

        expect(output, isEmpty);
      },
    );

    testWidgets('scroll reset clears pending touch scroll distance', (
      tester,
    ) async {
      final terminal = Terminal()..useAltBuffer();
      final output = <String>[];
      terminal.onOutput = output.add;

      Future<void> pumpTerminal(int scrollResetGeneration) => _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          hardwareKeyboardOnly: true,
          touchScrollToTerminal: true,
          scrollResetGeneration: scrollResetGeneration,
        ),
      );

      await pumpTerminal(0);
      var terminalState = _terminalState(tester);
      final lineHeight = terminalState.renderTerminal.lineHeight;
      expect(lineHeight, greaterThan(0));
      final partialDelta = lineHeight * 0.75;

      _gestureDetector(tester)
        ..startTouch(const Offset(150, 100))
        ..moveTouch(Offset(150, 100 - partialDelta), dy: -partialDelta);
      await tester.pump();

      expect(output, isEmpty);

      await pumpTerminal(1);
      terminalState = _terminalState(tester);
      expect(terminalState.renderTerminal.lineHeight, lineHeight);

      _gestureDetector(tester)
        ..startTouch(const Offset(150, 100))
        ..moveTouch(Offset(150, 100 - partialDelta), dy: -partialDelta);
      await tester.pump();

      expect(output, isEmpty);
    });

    testWidgets('scroll reset clears pending trackpad scroll distance', (
      tester,
    ) async {
      final terminal = Terminal()
        ..useAltBuffer()
        ..setMouseMode(MouseMode.upDownScroll)
        ..setMouseReportMode(MouseReportMode.sgr);
      final output = <String>[];
      terminal.onOutput = output.add;

      Future<void> pumpTerminal(int scrollResetGeneration) => _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          hardwareKeyboardOnly: true,
          simulateScroll: false,
          scrollResetGeneration: scrollResetGeneration,
        ),
      );

      await pumpTerminal(0);
      final terminalState = _terminalState(tester);
      final lineHeight = terminalState.renderTerminal.lineHeight;
      expect(lineHeight, greaterThan(0));
      final partialDelta = lineHeight * 0.75;

      await _panTrackpad(tester, -partialDelta);
      await tester.pump();

      expect(output, isEmpty);

      await pumpTerminal(1);

      await _panTrackpad(tester, -partialDelta);
      await tester.pump();

      expect(output, isEmpty);
    });

    testWidgets('touch scroll keeps moving with inertia after lift-off', (
      tester,
    ) async {
      final terminal = Terminal()..useAltBuffer();
      final output = <String>[];
      terminal.onOutput = output.add;

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          hardwareKeyboardOnly: true,
          touchScrollToTerminal: true,
        ),
      );

      final detector = _gestureDetector(tester)
        ..startTouch(const Offset(150, 100))
        ..moveTouch(const Offset(150, 40), dy: -60)
        ..moveTouch(const Offset(150, 10), dy: -60);

      final beforeLiftOutputCount = output.length;
      expect(beforeLiftOutputCount, greaterThan(0));

      detector.onTouchScrollEnd!(
        DragEndDetails(
          primaryVelocity: -2000,
          velocity: const Velocity(pixelsPerSecond: Offset(0, -2000)),
        ),
      );
      await tester.pump();

      final afterLiftOutputCount = output.length;
      await tester.pump(const Duration(milliseconds: 200));

      expect(output.length, greaterThan(afterLiftOutputCount));
    });

    testWidgets('double taps invoke the terminal view callback', (
      tester,
    ) async {
      final terminal = Terminal();
      var doubleTapDowns = 0;

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          hardwareKeyboardOnly: true,
          onDoubleTapDown: (tapDetails, cellOffset) => doubleTapDowns += 1,
        ),
      );

      final terminalFinder = find.byType(MonkeyTerminalView);
      final tapPosition = tester.getCenter(terminalFinder);
      await tester.tapAt(tapPosition);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(tapPosition);
      await tester.pump();

      expect(doubleTapDowns, 1);
    });

    testWidgets('desktop text insertion can be blocked by review callback', (
      tester,
    ) async {
      final output = <String>[];
      final terminal = Terminal()..onOutput = output.add;

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(terminal, onInsertText: (_) async => false),
      );

      tester
          .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
          .requestKeyboard();
      await tester.pump();

      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'echo done',
          selection: TextSelection.collapsed(offset: 9),
        ),
      );
      await tester.pump();

      expect(output, isEmpty);
    });

    testWidgets('paste intent can be rerouted through reviewed callback', (
      tester,
    ) async {
      final terminal = Terminal()..write('selected text');
      final controller = TerminalController();
      final pendingReview = Completer<void>();
      final output = <String>[];
      terminal.onOutput = output.add;
      var pasteCalls = 0;

      await _pumpTerminal(
        tester,
        MonkeyTerminalView(
          terminal,
          controller: controller,
          hardwareKeyboardOnly: true,
          onPasteText: () async {
            pasteCalls += 1;
            if (pasteCalls == 2) {
              await pendingReview.future;
            }
          },
        ),
      );

      controller.setSelection(
        terminal.buffer.createAnchor(0, 0),
        terminal.buffer.createAnchor(8, 0),
      );
      expect(terminal.buffer.getText(controller.selection), 'selected');

      final actionsWidget = tester
          .widgetList<Actions>(find.byType(Actions))
          .firstWhere((widget) => widget.actions.containsKey(PasteTextIntent));
      final pasteAction = actionsWidget.actions[PasteTextIntent];
      expect(pasteAction, isA<CallbackAction<PasteTextIntent>>());
      final context = tester.element(find.byWidget(actionsWidget.child));
      Actions.invoke(
        context,
        const PasteTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();

      expect(pasteCalls, 1);
      expect(output, isEmpty);
      expect(terminal.buffer.getText(controller.selection), 'selected');

      final pendingPaste = Actions.invoke(
        context,
        const PasteTextIntent(SelectionChangedCause.keyboard),
      ) as Future<Object?>?;
      expect(pasteCalls, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      pendingReview.complete();
      await pendingPaste;
      expect(tester.takeException(), isNull);
      expect(output, isEmpty);
    });
  });
}
