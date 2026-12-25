import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';
import 'package:xterm/xterm.dart';

void registerMonkeyTerminalViewSelectionTests() {
  group('monkey_terminal_view_selection', () {
    Future<MonkeyRenderTerminal> pumpTerminal(
      WidgetTester tester,
      Terminal terminal,
      TerminalController controller, {
      required bool useSystemSelection,
      double width = 640,
      bool resizeTerminalToViewport = false,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: width,
              height: 240,
              child: MonkeyTerminalView(
                terminal,
                controller: controller,
                resizeTerminalToViewport: resizeTerminalToViewport,
                hardwareKeyboardOnly: true,
                useSystemSelection: useSystemSelection,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return tester
          .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
          .renderTerminal;
    }

    void selectWord(MonkeyRenderTerminal render, CellOffset cell) {
      render.dispatchSelectionEvent(
        SelectWordSelectionEvent(
          globalPosition: render.localToGlobal(
            render.getOffset(cell) + render.cellSize.center(Offset.zero),
          ),
        ),
      );
    }

    testWidgets('copies spaces a TUI drew with cursor movement and erases', (
      tester,
    ) async {
      // TUIs and tmux skip or erase blank runs instead of writing spaces.
      final terminal = Terminal()
        ..resize(40, 3)
        ..write('\x1b[1;1H\$\x1b[1Cgit\x1b[1Cstatus')
        ..write('\x1b[2;3Hon_branch_main\x1b[2;5H\x1b[X\x1b[2;12H\x1b[X');
      final controller = TerminalController();
      addTearDown(controller.dispose);
      final render = await pumpTerminal(
        tester,
        terminal,
        controller,
        useSystemSelection: true,
      );

      render.dispatchSelectionEvent(const SelectAllSelectionEvent());
      await tester.pump();

      expect(
        render.getSelectedContent()?.plainText,
        '\$ git status\n  on branch main\n',
      );
    });

    testWidgets('double tap selects a word without system selection', (
      tester,
    ) async {
      final terminal = Terminal()
        ..resize(40, 3)
        ..write('git status --short');
      final controller = TerminalController();
      addTearDown(controller.dispose);
      final render = await pumpTerminal(
        tester,
        terminal,
        controller,
        useSystemSelection: false,
      );
      final status = render.localToGlobal(
        render.getOffset(const CellOffset(6, 0)) +
            render.cellSize.center(Offset.zero),
      );

      await tester.tapAt(status);
      await tester.pump(kDoubleTapMinTime);
      await tester.tapAt(status);
      await tester.pumpAndSettle();

      expect(terminal.buffer.getText(controller.selection), 'status');
    });

    for (final useSystemSelection in [true, false]) {
      for (final change in [
        'grid resize',
        'viewport resize',
        'scrollback eviction',
      ]) {
        testWidgets(
          '$change preserves selection, system selection: $useSystemSelection',
          (tester) async {
            final evict = change == 'scrollback eviction';
            final resizeTerminalToViewport = change == 'viewport resize';
            final terminal = Terminal(maxLines: evict ? 32 : 100)
              ..resize(evict ? 40 : 80, evict ? 4 : 6)
              ..write(
                evict
                    ? List.generate(
                        32,
                        (index) => index == 26 ? 'selected' : 'row $index',
                      ).join('\r\n')
                    : 'first\r\nsecond\r\nshort selected text\r\nlast',
              );
            final controller = TerminalController();
            addTearDown(controller.dispose);
            final render = await pumpTerminal(
              tester,
              terminal,
              controller,
              useSystemSelection: useSystemSelection,
              resizeTerminalToViewport: resizeTerminalToViewport,
            );
            final initialWidth = terminal.viewWidth;
            selectWord(
              render,
              evict ? const CellOffset(3, 26) : const CellOffset(10, 2),
            );
            await tester.pump();
            expect(render.getSelectedContent()?.plainText, 'selected');
            if (evict) {
              expect(terminal.buffer.lines.length, 32);
              terminal.write('\r\nnewest');
            } else if (resizeTerminalToViewport) {
              final resizedRender = await pumpTerminal(
                tester,
                terminal,
                controller,
                useSystemSelection: useSystemSelection,
                width: 320,
                resizeTerminalToViewport: true,
              );
              expect(resizedRender, same(render));
              expect(terminal.viewWidth, lessThan(initialWidth));
            } else {
              expect(controller.selection!.begin, const CellOffset(6, 2));
              expect(controller.selection!.end, const CellOffset(14, 2));
              // Direct grid resizing needs an explicit view notification.
              terminal
                ..resize(40, 6)
                ..notifyListeners();
            }
            await tester.pumpAndSettle();
            if (evict) expect(terminal.buffer.lines.length, 32);
            expect(
              controller.selection!.begin,
              evict ? const CellOffset(0, 25) : const CellOffset(6, 2),
            );
            expect(
              controller.selection!.end,
              evict ? const CellOffset(8, 25) : const CellOffset(14, 2),
            );
            expect(render.getSelectedContent()?.plainText, 'selected');
            expect(terminal.buffer.getText(controller.selection), 'selected');
          },
        );
      }
    }

    testWidgets(
      'pure input does not repaint or emit spurious selection notifications',
      (tester) async {
        final terminal = Terminal()
          ..resize(40, 4)
          ..write('hello world');
        final controller = TerminalController();
        addTearDown(controller.dispose);
        final render = await pumpTerminal(
          tester,
          terminal,
          controller,
          useSystemSelection: true,
        );

        selectWord(render, const CellOffset(1, 0));
        await tester.pumpAndSettle();

        var selectionNotifications = 0;
        render.addListener(() => selectionNotifications++);
        addTearDown(() {});
        final paintCountBefore = render.paintCount;

        terminal
          ..textInput('a')
          ..keyInput(TerminalKey.enter);
        await tester.pump();

        expect(render.paintCount, paintCountBefore);
        expect(selectionNotifications, 0);

        // Writing new text elsewhere on screen with unchanged selection offsets
        // must not force-notify SelectableRegion.
        terminal.write('\r\nsecond line');
        await tester.pump();
        expect(selectionNotifications, 0);
      },
    );

    testWidgets(
      'inlineUnderlinesListenable repaints render object without widget rebuild',
      (tester) async {
        final terminal = Terminal()
          ..resize(40, 4)
          ..write('lib/main.dart');
        final underlines = ValueNotifier<List<TerminalTextUnderline>>(const []);
        addTearDown(underlines.dispose);
        var buildCount = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  buildCount++;
                  return SizedBox(
                    width: 400,
                    height: 120,
                    child: MonkeyTerminalView(
                      terminal,
                      hardwareKeyboardOnly: true,
                      inlineUnderlinesListenable: underlines,
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final view = tester.widget<MonkeyTerminalView>(
          find.byType(MonkeyTerminalView),
        );
        final render = tester
            .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
            .renderTerminal;
        final buildsBefore = buildCount;
        final paintsBefore = render.paintCount;

        underlines.value = const [(row: 0, startColumn: 0, endColumn: 12)];
        await tester.pump();

        expect(buildCount, buildsBefore);
        expect(render.paintCount, greaterThan(paintsBefore));
        expect(view.inlineUnderlines, hasLength(1));
      },
    );
  });
}
