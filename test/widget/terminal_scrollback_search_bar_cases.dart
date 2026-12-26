import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';
import 'package:monkeyssh/presentation/widgets/terminal_scrollback_search.dart';
import 'package:monkeyssh/presentation/widgets/terminal_scrollback_search_bar.dart';
import 'package:xterm/xterm.dart';

import '../helpers/tooltip_finder.dart';

const _field = ValueKey<String>('terminal-search-field');
const _status = ValueKey<String>('terminal-search-status');

String? _statusText(WidgetTester tester) {
  final finder = find.byKey(_status);
  return finder.evaluate().isEmpty ? null : tester.widget<Text>(finder).data;
}

Future<void> _settle(WidgetTester tester) async {
  // Debounce, slices and the result each take a turn of the event loop.
  for (var turn = 0; turn < 10; turn++) {
    await tester.pump(Duration.zero);
  }
}

TerminalScrollbackSearchController _controller(Terminal terminal) =>
    TerminalScrollbackSearchController(
      terminal: terminal,
      typingDebounce: Duration.zero,
    );

/// Registers tests from terminal_scrollback_search_bar_test.dart.
void registerWidgetTerminalScrollbackSearchBarTests() {
  group('terminal_scrollback_search_bar', () {
    group('TerminalScrollbackSearchBar', () {
      late Terminal terminal;
      late TerminalScrollbackSearchController search;
      late List<int> revealed;
      late int closes;

      setUp(() {
        terminal = Terminal()
          ..resize(30, 6)
          ..write('alpha one\r\nbeta\r\nAlpha two\r\nalpha three');
        search = _controller(terminal);
        revealed = <int>[];
        closes = 0;
      });

      tearDown(() => search.dispose());

      Future<void> pumpBar(WidgetTester tester, {ThemeData? theme}) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme ?? FluttyTheme.dark,
            home: Scaffold(
              body: Column(
                children: [
                  const Expanded(child: SizedBox.expand()),
                  TerminalScrollbackSearchBar(
                    controller: search,
                    onClose: () => closes++,
                    onRevealRow: revealed.add,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
      }

      testWidgets('counts matches and steps with buttons and keys', (
        tester,
      ) async {
        await pumpBar(tester);
        expect(_statusText(tester), isNull);
        expect(find.text('Find in scrollback'), findsOneWidget);

        await tester.enterText(find.byKey(_field), 'alpha');
        await _settle(tester);
        expect(_statusText(tester), '3/3');
        expect(revealed, [3]);

        await tester.tap(findTooltip('Previous match'));
        await tester.pump();
        expect(_statusText(tester), '2/3');
        await tester.tap(findTooltip('Next match'));
        await tester.pump();
        await tester.tap(findTooltip('Next match'));
        await tester.pump();
        expect(_statusText(tester), '1/3');
        expect(revealed, [3, 2, 3, 0]);

        // Enter steps up (older), Shift+Enter steps down (newer).
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(_statusText(tester), '3/3');
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pump();
        expect(_statusText(tester), '1/3');

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        expect(closes, 1);
        await tester.tap(findTooltip('Close find'));
        expect(closes, 2);
      });

      testWidgets('takes keyboard toolbar input while its field has focus', (
        tester,
      ) async {
        final input = search.fieldInput;
        expect(input.hasFocus, isFalse);
        var focusChanges = 0;
        void countFocusChange() => focusChanges++;
        input.addListener(countFocusChange);
        addTearDown(() => input.removeListener(countFocusChange));
        await pumpBar(tester);
        expect(input.hasFocus, isTrue);
        expect(focusChanges, 1);
        final field = tester.widget<TextField>(find.byKey(_field));
        final text = field.controller!;

        input.insertText('alpha');
        await _settle(tester);
        expect(text.text, 'alpha');
        expect(_statusText(tester), '3/3');

        // Left, Right, Home and End move the caret; text goes in at it.
        input
          ..sendSpecialKey(TerminalKey.home)
          ..insertText('[')
          ..sendSpecialKey(TerminalKey.end)
          ..sendSpecialKey(TerminalKey.arrowLeft)
          ..insertText('_')
          ..sendSpecialKey(TerminalKey.arrowRight)
          ..insertText(']');
        expect(text.text, '[alph_a]');
        text.selection = const TextSelection(baseOffset: 1, extentOffset: 8);
        input.pasteText('al\r\npha');
        await _settle(tester);
        expect(text.text, '[alpha');
        expect(_statusText(tester), '0');
        input
          ..sendSpecialKey(TerminalKey.home)
          ..sendSpecialKey(TerminalKey.arrowRight);
        expect(text.selection, const TextSelection.collapsed(offset: 1));
        text.value = TextEditingValue.empty;
        input.insertText('alpha');
        await _settle(tester);
        expect(_statusText(tester), '3/3');

        // Enter and Up step to older matches, Down to newer; Tab does nothing.
        input.sendSpecialKey(TerminalKey.enter);
        await tester.pump();
        expect(_statusText(tester), '2/3');
        input.sendSpecialKey(TerminalKey.arrowUp);
        await tester.pump();
        expect(_statusText(tester), '1/3');
        input
          ..sendSpecialKey(TerminalKey.arrowDown)
          ..sendSpecialKey(TerminalKey.tab);
        await tester.pump();
        expect(_statusText(tester), '2/3');
        expect(text.text, 'alpha');
        expect(field.focusNode!.hasFocus, isTrue);

        input.sendSpecialKey(TerminalKey.escape);
        expect(closes, 1);

        field.focusNode!.unfocus();
        await tester.pump();
        expect(input.hasFocus, isFalse);
        expect(focusChanges, 2);

        // A bar that left the tree takes no more input.
        await tester.pumpWidget(const SizedBox.shrink());
        expect(input.hasFocus, isFalse);
        input.insertText('ignored');
        expect(search.query, 'alpha');
      });

      for (final scale in [1.0, 1.5, 2.0, 3.1]) {
        testWidgets('fits its text at ${scale}x text size', (tester) async {
          search
            ..setCaseSensitive(value: true)
            ..setRegex(value: true);
          final media = MediaQueryData(
            size: const Size(390, 600),
            textScaler: TextScaler.linear(scale),
          );
          await tester.pumpWidget(
            MaterialApp(
              theme: FluttyTheme.dark,
              home: MediaQuery(
                data: media,
                child: Scaffold(
                  body: Column(
                    children: [
                      const Expanded(child: SizedBox.expand()),
                      TerminalScrollbackSearchBar(
                        controller: search,
                        onClose: () {},
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));

          // The query line fits its field, and the bar is as tall as the
          // terminal is told it is.
          final editable = tester.allRenderObjects
              .whereType<RenderEditable>()
              .single;
          expect(
            editable.size.height,
            greaterThanOrEqualTo(editable.preferredLineHeight),
          );
          final barHeight = tester
              .getSize(
                find.byKey(const ValueKey<String>('terminal-search-bar')),
              )
              .height;
          expect(barHeight, terminalSearchBarObscuredHeight(media));
          if (scale == 1.0) {
            expect(barHeight, 60.0);
          }
          // The options badge shows both labels in full.
          final badge = tester.renderObject<RenderParagraph>(find.text('Aa.*'));
          expect(
            badge.size.width,
            greaterThanOrEqualTo(badge.getMaxIntrinsicWidth(double.infinity)),
          );
          expect(tester.takeException(), isNull);
        });
      }

      testWidgets('hands toolbar input over to a new search', (tester) async {
        Widget bar(TerminalScrollbackSearchController controller) =>
            MaterialApp(
              theme: FluttyTheme.dark,
              home: Scaffold(
                body: Column(
                  children: [
                    const Expanded(child: SizedBox.expand()),
                    TerminalScrollbackSearchBar(
                      controller: controller,
                      onClose: () {},
                    ),
                  ],
                ),
              ),
            );
        await tester.pumpWidget(bar(search));
        await tester.pump();
        expect(search.fieldInput.hasFocus, isTrue);

        final next = _controller(terminal);
        addTearDown(next.dispose);
        await tester.pumpWidget(bar(next));
        await tester.pump();
        expect(search.fieldInput.hasFocus, isFalse);
        expect(next.fieldInput.hasFocus, isTrue);
        next.fieldInput.insertText('beta');
        await _settle(tester);
        expect(next.query, 'beta');
        expect(_statusText(tester), '1/1');
        expect(search.query, isEmpty);
        expect(tester.takeException(), isNull);
      });

      testWidgets('a capped count gives the total only', (tester) async {
        search.dispose();
        search = TerminalScrollbackSearchController(
          terminal: terminal,
          typingDebounce: Duration.zero,
          maxMatches: 2,
        );
        await pumpBar(tester);
        await tester.enterText(find.byKey(_field), 'alpha');
        await _settle(tester);
        expect(search.isCapped, isTrue);
        expect(_statusText(tester), '2+');
        expect(
          describeTerminalSearchStatusForSemantics(search),
          'More than 2 matches',
        );

        // Stepping still works, and the count does not pretend to know where
        // the match is among all of them.
        await tester.tap(findTooltip('Previous match'));
        await tester.pump();
        expect(search.currentIndex, 0);
        expect(_statusText(tester), '2+');
      });

      testWidgets('disables stepping without matches and says so', (
        tester,
      ) async {
        await pumpBar(tester);
        await tester.enterText(find.byKey(_field), 'gamma');
        await _settle(tester);

        expect(_statusText(tester), '0');
        expect(
          tester
              .widget<IconButton>(
                find.byKey(const ValueKey<String>('terminal-search-next')),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester.getSemantics(find.byKey(_status)),
          matchesSemantics(label: 'No matches', isLiveRegion: true),
        );
      });

      testWidgets('the options menu toggles match case and shows a badge', (
        tester,
      ) async {
        await pumpBar(tester);
        await tester.enterText(find.byKey(_field), 'alpha');
        await _settle(tester);
        expect(_statusText(tester), '3/3');

        await tester.tap(findTooltip('Search options'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Match case'));
        await tester.pumpAndSettle();
        await _settle(tester);

        expect(search.caseSensitive, isTrue);
        expect(find.text('Aa'), findsOneWidget);
        expect(_statusText(tester), '2/2');
      });

      testWidgets('takes focus even when another field had it', (tester) async {
        final other = FocusNode();
        addTearDown(other.dispose);
        var open = false;
        late StateSetter setOuterState;
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  setOuterState = setState;
                  return Column(
                    children: [
                      Expanded(child: TextField(focusNode: other)),
                      if (open)
                        TerminalScrollbackSearchBar(
                          controller: search,
                          onClose: () {},
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
        other.requestFocus();
        await tester.pump();
        expect(other.hasFocus, isTrue);

        setOuterState(() => open = true);
        await tester.pump();
        await tester.pump();

        expect(other.hasFocus, isFalse);
        // Text from the platform goes to the find field, not the other one.
        tester.testTextInput.enterText('alpha');
        await _settle(tester);
        expect(_statusText(tester), '3/3');

        // Asking again brings focus back after it moved away.
        other.requestFocus();
        await tester.pump();
        search.requestFocus();
        await tester.pump();
        await tester.pump();
        expect(other.hasFocus, isFalse);
      });

      testWidgets('takes focus only when find opens, not when shown again', (
        tester,
      ) async {
        final other = FocusNode();
        addTearDown(other.dispose);
        var shown = true;
        late StateSetter setOuterState;
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  setOuterState = setState;
                  return Column(
                    children: [
                      Expanded(child: TextField(focusNode: other)),
                      if (shown)
                        TerminalScrollbackSearchBar(
                          controller: search,
                          onClose: () {},
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump();
        expect(other.hasFocus, isFalse);

        // Hidden behind a native chat, then shown again with the terminal
        // (here the other field) focused.
        setOuterState(() => shown = false);
        await tester.pump();
        other.requestFocus();
        await tester.pump();
        setOuterState(() => shown = true);
        await tester.pump();
        await tester.pump();

        expect(other.hasFocus, isTrue);
      });

      testWidgets('the keyboard Search key steps and keeps the keyboard up', (
        tester,
      ) async {
        await pumpBar(tester);
        await tester.enterText(find.byKey(_field), 'alpha');
        await _settle(tester);
        expect(_statusText(tester), '3/3');

        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pump();

        expect(_statusText(tester), '2/3');
        expect(
          tester.widget<TextField>(find.byKey(_field)).focusNode!.hasFocus,
          isTrue,
        );
      });

      testWidgets('the options menu gives focus back to the field', (
        tester,
      ) async {
        await pumpBar(tester);
        await tester.enterText(find.byKey(_field), 'alpha');
        await _settle(tester);

        await tester.tap(findTooltip('Search options'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Match case'));
        await tester.pumpAndSettle();
        await _settle(tester);

        expect(search.caseSensitive, isTrue);
        expect(
          tester.widget<TextField>(find.byKey(_field)).focusNode!.hasFocus,
          isTrue,
        );
      });

      testWidgets('reports an invalid regular expression in text', (
        tester,
      ) async {
        await pumpBar(tester);
        search
          ..setRegex(value: true)
          ..setQuery('(');
        await _settle(tester);

        expect(find.text('.*'), findsOneWidget);
        expect(_statusText(tester), 'invalid');
        expect(find.byIcon(Icons.error_outline_rounded), findsOneWidget);
      });

      testWidgets('says when only the alternate screen is searched', (
        tester,
      ) async {
        terminal.write('\x1b[?1049h\x1b[Halpha on screen');
        await pumpBar(tester);
        await tester.enterText(find.byKey(_field), 'alpha');
        await _settle(tester);

        expect(find.text('Find on screen'), findsOneWidget);
        expect(_statusText(tester), '1/1');
      });

      for (final (name, theme) in [
        ('dark', FluttyTheme.dark),
        ('light', FluttyTheme.light),
      ]) {
        testWidgets('meets tap target and contrast guidelines ($name)', (
          tester,
        ) async {
          final semantics = tester.ensureSemantics();
          await pumpBar(tester, theme: theme);
          await tester.enterText(find.byKey(_field), 'alpha');
          await _settle(tester);

          await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
          await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
          await expectLater(tester, meetsGuideline(textContrastGuideline));
          semantics.dispose();
        });
      }
    });

    group('MonkeyTerminalView search hits', () {
      testWidgets('paint and repaint when the search changes', (tester) async {
        final terminal = Terminal()
          ..resize(40, 6)
          ..write('needle one\r\nhay\r\nneedle two');
        final search = _controller(terminal);
        addTearDown(search.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 200,
                child: MonkeyTerminalView(
                  terminal,
                  resizeTerminalToViewport: false,
                  hardwareKeyboardOnly: true,
                  searchHits: search,
                ),
              ),
            ),
          ),
        );
        search.setQuery('needle');
        await _settle(tester);
        expect(search.matchCount, 2);

        final render = tester
            .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
            .renderTerminal;
        final paints = render.paintCount;
        search.showPrevious();
        await tester.pump();
        expect(render.paintCount, greaterThan(paints));
        expect(tester.takeException(), isNull);
      });
    });

    group('find bar clearance', () {
      test('leaves out space the terminal view already keeps free', () {
        const media = MediaQueryData(padding: EdgeInsets.only(bottom: 34));
        expect(terminalSearchBarObscuredHeight(media), 94);
        expect(terminalSearchBarObscuredHeight(media, reservedBottom: 44), 50);
        expect(terminalSearchBarObscuredHeight(media, reservedBottom: 200), 0);
      });

      testWidgets(
        'wheel scrolling on the alternate screen still reaches the program',
        (tester) async {
          final out = <String>[];
          final terminal = Terminal()..onOutput = out.add;
          final controller = ScrollController();
          addTearDown(controller.dispose);
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SizedBox(
                  width: 400,
                  height: 300,
                  child: MonkeyTerminalView(
                    terminal,
                    scrollController: controller,
                    hardwareKeyboardOnly: true,
                    bottomScrollClearance: 60,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          terminal.write('\x1b[?1049h');
          for (var row = 0; row < 40; row++) {
            terminal.write('tui row $row\r\n');
          }
          await tester.pump();
          await tester.pump();
          final before = controller.offset;
          final pointer = TestPointer(1, PointerDeviceKind.mouse);
          final center = tester.getCenter(find.byType(MonkeyTerminalView));
          await tester.sendEventToBinding(pointer.hover(center));
          await tester.sendEventToBinding(pointer.scroll(const Offset(0, -40)));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          expect(controller.offset, before);
          expect(out, isNotEmpty);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      );

      testWidgets('the alternate screen gets none, so a full-screen program keeps its top '
          'rows in view', (tester) async {
        final terminal = Terminal();
        final controller = ScrollController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 300,
                child: MonkeyTerminalView(
                  terminal,
                  scrollController: controller,
                  hardwareKeyboardOnly: true,
                  bottomScrollClearance: 60,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        // A fresh main screen has no scrollback, so it has as many rows as
        // the alternate screen: the switch below keeps the row count.
        final rows = terminal.buffer.lines.length;
        expect(controller.position.maxScrollExtent, greaterThan(40));
        expect(controller.offset, controller.position.maxScrollExtent);

        terminal.write('\x1b[?1049h\x1b[Htop row of the program');
        await tester.pump();
        expect(terminal.buffer.lines.length, rows);
        expect(controller.position.maxScrollExtent, 0);
        // It stays there: iOS scroll physics must not spring back down from
        // the main screen's offset.
        for (var frame = 0; frame < 5; frame++) {
          expect(controller.offset, 0);
          await tester.pump(const Duration(milliseconds: 16));
        }

        terminal.write('\x1b[?1049l');
        await tester.pump();
        expect(controller.position.maxScrollExtent, greaterThan(40));
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
    });

    group('TerminalScrollbackSearchOverlay', () {
      testWidgets('scrolls the terminal to an off-screen match', (
        tester,
      ) async {
        final terminal = Terminal()..resize(40, 10);
        for (var row = 0; row < 200; row++) {
          terminal.write(row == 4 ? 'needle\r\n' : 'line $row\r\n');
        }
        final search = _controller(terminal);
        addTearDown(search.dispose);
        final scrollController = ScrollController();
        addTearDown(scrollController.dispose);
        final viewKey = GlobalKey<MonkeyTerminalViewState>();

        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 300,
                child: TerminalScrollbackSearchOverlay(
                  search: search,
                  scrollController: scrollController,
                  lineHeight: () =>
                      viewKey.currentState?.renderTerminal.lineHeight ?? 0,
                  onClose: () {},
                  child: MonkeyTerminalView(
                    terminal,
                    key: viewKey,
                    scrollController: scrollController,
                    resizeTerminalToViewport: false,
                    hardwareKeyboardOnly: true,
                    searchHits: search,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final bottom = scrollController.position.maxScrollExtent;
        expect(scrollController.offset, bottom);

        await tester.enterText(find.byKey(_field), 'needle');
        await _settle(tester);
        await tester.pumpAndSettle();

        final lineHeight = viewKey.currentState!.renderTerminal.lineHeight;
        expect(search.currentMatchRow, 4);
        expect(scrollController.offset, lessThanOrEqualTo(4 * lineHeight));
        expect(scrollController.offset, lessThan(bottom));
      });

      for (final bottomPadding in [0.0, 34.0]) {
        testWidgets(
          'scrolls a match in the last row above the bar, padding=$bottomPadding',
          (tester) async {
            final terminal = Terminal()..resize(40, 10);
            for (var row = 0; row < 60; row++) {
              terminal.write('line $row\r\n');
            }
            terminal.write('the needle is here');
            final search = _controller(terminal);
            addTearDown(search.dispose);
            final scrollController = ScrollController();
            addTearDown(scrollController.dispose);
            final viewKey = GlobalKey<MonkeyTerminalViewState>();
            final media = const MediaQueryData(size: Size(400, 300))
                .copyWith(padding: EdgeInsets.only(bottom: bottomPadding));
            final clearance = terminalSearchBarObscuredHeight(media);

            await tester.pumpWidget(
              MaterialApp(
                theme: FluttyTheme.dark,
                home: MediaQuery(
                  data: media,
                  child: Scaffold(
                    body: SizedBox(
                      width: 400,
                      height: 300,
                      child: TerminalScrollbackSearchOverlay(
                        search: search,
                        scrollController: scrollController,
                        lineHeight: () =>
                            viewKey.currentState?.renderTerminal.lineHeight ??
                            0,
                        onClose: () {},
                        child: MonkeyTerminalView(
                          terminal,
                          key: viewKey,
                          scrollController: scrollController,
                          resizeTerminalToViewport: false,
                          hardwareKeyboardOnly: true,
                          searchHits: search,
                          bottomScrollClearance: clearance,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();

            await tester.enterText(find.byKey(_field), 'needle');
            await _settle(tester);
            await tester.pumpAndSettle();

            final lineHeight = viewKey.currentState!.renderTerminal.lineHeight;
            final row = search.currentMatchRow!;
            final position = scrollController.position;
            final rowBottom = (row + 1) * lineHeight;
            expect(
              rowBottom,
              lessThanOrEqualTo(
                position.pixels + position.viewportDimension - clearance,
              ),
            );
          },
        );
      }

      testWidgets('shows only the child without a search', (tester) async {
        final scrollController = ScrollController();
        addTearDown(scrollController.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: TerminalScrollbackSearchOverlay(
              search: null,
              scrollController: scrollController,
              lineHeight: () => 10,
              onClose: () {},
              child: const Text('terminal'),
            ),
          ),
        );
        expect(find.text('terminal'), findsOneWidget);
        expect(find.byType(TerminalScrollbackSearchBar), findsNothing);
      });
    });
  });
}
