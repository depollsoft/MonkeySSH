// ignore_for_file: public_member_api_docs

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/terminal_theme_service.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/screens/remote_text_editor_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_code_block.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown.dart';
import 'package:monkeyssh/presentation/widgets/acp_mcp_app_actions.dart';
import 'package:monkeyssh/presentation/widgets/acp_thought.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_chrome.dart';
import 'package:monkeyssh/presentation/widgets/connection_preview_snippet.dart';
import 'package:monkeyssh/presentation/widgets/cursor_block.dart';
import 'package:monkeyssh/presentation/widgets/syntax_highlight_controller.dart';
import 'package:monkeyssh/presentation/widgets/terminal_theme_picker.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_status_badge.dart';
import 'package:xterm/xterm.dart' hide TerminalThemes;

class _FakeBuildContext extends Fake implements BuildContext {}

class _WideNonAsciiController extends TextEditingController {
  _WideNonAsciiController({super.text});

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    // ignore: always_put_required_named_parameters_first
    required bool withComposing,
  }) {
    final spans = <InlineSpan>[];
    for (final unit in text.codeUnits) {
      final char = String.fromCharCode(unit);
      spans.add(
        TextSpan(
          text: char,
          style: unit > 0x7F ? style?.copyWith(letterSpacing: 12) : style,
        ),
      );
    }
    return TextSpan(style: style, children: spans);
  }
}

void main() {
  group('Styled preview painter lifecycle', () {
    testWidgets(
      'reuses a single MonkeyTerminalPainter across preview updates and disposes it on unmount',
      (tester) async {
        var created = 0;
        var disposed = 0;
        debugOnStyledPreviewPainterCreated = () => created++;
        debugOnStyledPreviewPainterDisposed = () => disposed++;
        addTearDown(() {
          debugOnStyledPreviewPainterCreated = null;
          debugOnStyledPreviewPainterDisposed = null;
        });

        final terminal = Terminal(maxLines: 100);
        Widget buildPreview(String output) {
          terminal.write(output);
          final snapshot = SshSession.buildTerminalPreviewSnapshot(terminal)!;
          return MaterialApp(
            home: Scaffold(
              body: ConnectionPreviewStack(
                entries: [
                  ConnectionPreviewStackEntry(
                    title: 'Connection #1',
                    body: 'output',
                    previewSnapshot: snapshot,
                    terminalTheme: TerminalThemes.monkeyDark,
                  ),
                ],
              ),
            ),
          );
        }

        await tester.pumpWidget(buildPreview('line 1\r\n'));
        expect(created, 1);
        expect(disposed, 0);

        for (var i = 2; i <= 8; i++) {
          await tester.pumpWidget(buildPreview('line $i\r\n'));
        }
        expect(created, 1);
        expect(disposed, 0);

        await tester.pumpWidget(const SizedBox.shrink());
        expect(disposed, 1);
      },
    );
  });

  group('Streaming code-block highlight throttling & LRU cache', () {
    testWidgets(
      'throttles highlight.parse during rapid streaming and highlights immediately when finished',
      (tester) async {
        clearAcpHighlightSpanCache();
        var parseCount = 0;
        debugOnAcpCodeBlockHighlightParse = () => parseCount++;
        addTearDown(() {
          debugOnAcpCodeBlockHighlightParse = null;
          clearAcpHighlightSpanCache();
        });

        Widget buildStreamingMarkdown(String code, {required bool streaming}) =>
            MaterialApp(
              home: Scaffold(
                body: AcpMarkdown(
                  data: '```dart\n$code\n```',
                  isStreaming: streaming,
                  onTapLink: (_, _, _) {},
                ),
              ),
            );

        await tester.pumpWidget(
          buildStreamingMarkdown('void main() {', streaming: true),
        );
        expect(parseCount, 1);

        // Rapidly stream 10 more chunks inside the 250ms throttle window.
        final buffer = StringBuffer('void main() {');
        for (var i = 0; i < 10; i++) {
          buffer.write('\n  final x$i = $i;');
          await tester.pumpWidget(
            buildStreamingMarkdown(buffer.toString(), streaming: true),
          );
          await tester.pump(const Duration(milliseconds: 10));
        }
        // Still only the initial parse ran within 100ms of streaming.
        expect(parseCount, 1);

        // Advancing fake time past the 250ms throttle triggers one trailing parse.
        await tester.pump(const Duration(milliseconds: 260));
        expect(parseCount, 2);

        // Ending streaming with unchanged text caches the completed result
        // without re-parsing.
        final finalCode = buffer.toString();
        await tester.pumpWidget(
          buildStreamingMarkdown(finalCode, streaming: false),
        );
        expect(parseCount, 2);

        // Mounting another code block with identical code hits the LRU cache.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(
          buildStreamingMarkdown(finalCode, streaming: false),
        );
        expect(parseCount, 2);

        // Streaming a new block across > 64 throttle ticks must not evict the
        // completed block cached above from the global LRU cache.
        for (var i = 0; i < 70; i++) {
          await tester.pumpWidget(
            buildStreamingMarkdown('final streamed = $i;', streaming: true),
          );
          await tester.pump(const Duration(milliseconds: 260));
        }
        final parsesBeforeCachedRemount = parseCount;
        await tester.pumpWidget(
          buildStreamingMarkdown(finalCode, streaming: false),
        );
        expect(parseCount, parsesBeforeCachedRemount);
      },
    );

    testWidgets(
      'restores highlighted spans when streaming ends with replacement text matching the last highlighted prefix',
      (tester) async {
        clearAcpHighlightSpanCache();
        var parseCount = 0;
        debugOnAcpCodeBlockHighlightParse = () => parseCount++;
        addTearDown(() {
          debugOnAcpCodeBlockHighlightParse = null;
          clearAcpHighlightSpanCache();
        });

        Widget buildBlock(String code, {required bool streaming}) =>
            MaterialApp(
              home: Scaffold(
                body: AcpCodeBlock(
                  code: code,
                  language: 'dart',
                  isStreaming: streaming,
                ),
              ),
            );

        const initialCode = 'const a = 1;';
        const throttledCode = 'const a = 1;\nconst b = 2;';

        // 1. Highlight A on initial streaming frame.
        await tester.pumpWidget(buildBlock(initialCode, streaming: true));
        expect(parseCount, 1);
        expect(find.text(initialCode, findRichText: true), findsOneWidget);

        // 2. Receive AB during the 250ms throttle cooldown.
        await tester.pumpWidget(buildBlock(throttledCode, streaming: true));
        await tester.pump(const Duration(milliseconds: 50));
        expect(parseCount, 1);
        expect(find.text(throttledCode, findRichText: true), findsOneWidget);

        // 3. Finish streaming with replacement text A: must restore A's spans
        //    without displaying stale AB and without re-parsing.
        await tester.pumpWidget(buildBlock(initialCode, streaming: false));
        expect(parseCount, 1);
        expect(find.text(initialCode, findRichText: true), findsOneWidget);
        expect(find.text(throttledCode, findRichText: true), findsNothing);
      },
    );
  });

  group('MediaQuery aspect isolation on keyboard viewInsets animation', () {
    testWidgets(
      'keeps CursorBlock, AcpToolElapsedLabel, and AcpThoughtView clean across viewInsets animations',
      (tester) async {
        final startedAt = DateTime(2026, 1, 1, 12);

        Widget buildHarness(double bottomInset) => MediaQuery(
          data: MediaQueryData(
            size: const Size(400, 800),
            viewInsets: EdgeInsets.only(bottom: bottomInset),
          ),
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  const CursorBlock(blink: false),
                  AcpToolElapsedLabel(
                    startedAt: startedAt,
                    completedAt: startedAt.add(const Duration(seconds: 2)),
                    active: false,
                  ),
                  const AcpThoughtView(
                    entry: AcpThoughtEntry(
                      id: 't1',
                      markdown: 'Checking state',
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        await tester.pumpWidget(buildHarness(0));
        await tester.pumpWidget(buildHarness(120));
        await tester.pumpWidget(buildHarness(280));
        expect(find.byType(CursorBlock), findsOneWidget);
        expect(find.byType(AcpToolElapsedLabel), findsOneWidget);
        expect(find.byType(AcpThoughtView), findsOneWidget);
      },
    );
  });

  group('Offstage TickerMode timer pause', () {
    testWidgets(
      'pauses CursorBlock, AcpToolElapsedLabel, and TmuxWindowStatusBadge timers when TickerMode is disabled',
      (tester) async {
        var now = DateTime(2026, 1, 1, 12);
        const window = TmuxWindow(
          index: 0,
          name: 'agent',
          isActive: true,
          idleSeconds: 1,
        );

        Widget buildTree({required bool tickersEnabled}) => MaterialApp(
          home: TickerMode(
            enabled: tickersEnabled,
            child: Scaffold(
              body: Column(
                children: [
                  const CursorBlock(),
                  AcpToolElapsedLabel(
                    startedAt: DateTime(2026, 1, 1, 12),
                    active: true,
                    now: () => now,
                  ),
                  const TmuxWindowStatusBadge(window: window),
                ],
              ),
            ),
          ),
        );

        now = DateTime(2026, 1, 1, 12);
        await tester.pumpWidget(buildTree(tickersEnabled: false));
        now = now.add(const Duration(seconds: 3));
        await tester.pump(const Duration(seconds: 2));
        // Elapsed label stayed at 0ms while TickerMode was disabled.
        expect(find.text('0ms'), findsOneWidget);

        // Re-enabling TickerMode restarts the timer and updates the label.
        await tester.pumpWidget(buildTree(tickersEnabled: true));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('3.0s'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });

  group('SyntaxHighlightController & RemoteTextEditorScreen smoothness', () {
    test('skips auto-detection when language is null', () {
      final controller = SyntaxHighlightController(
        theme: const {'keyword': TextStyle(color: Color(0xFFFF00FF))},
        text: 'void main() { print("hello"); }',
      );
      addTearDown(controller.dispose);

      final span = controller.buildTextSpan(
        context: _FakeBuildContext(),
        withComposing: false,
      );
      expect(span.toPlainText(), 'void main() { print("hello"); }');
      expect(span.children, isNull);
    });

    testWidgets(
      'throttles rapid edits above 8 KiB, refreshes after cooldown, and cancels pending timer on dispose',
      (tester) async {
        final largeBase = List.filled(400, 'const int value = 42;\n').join();
        expect(largeBase.length, greaterThan(8 * 1024));

        final controller = SyntaxHighlightController(
          theme: const {'keyword': TextStyle(color: Color(0xFFFF00FF))},
          language: 'dart',
          text: largeBase,
        );
        var listenerCalls = 0;
        controller.addListener(() => listenerCalls++);

        // Leading-edge build parses and returns highlighted children.
        final firstSpan = controller.buildTextSpan(
          context: _FakeBuildContext(),
          withComposing: false,
        );
        expect(firstSpan.children, isNotNull);

        // Rapid edit during the 120ms cooldown returns plain text without
        // re-parsing immediately.
        controller.text = '${largeBase}const int extra = 1;\n';
        final callsAfterEdit = listenerCalls;
        final throttledSpan = controller.buildTextSpan(
          context: _FakeBuildContext(),
          withComposing: false,
        );
        expect(throttledSpan.children, isNull);

        // Once the 120ms cooldown elapses, the controller notifies listeners
        // and the next buildTextSpan highlights the updated text.
        await tester.pump(const Duration(milliseconds: 130));
        expect(listenerCalls, callsAfterEdit + 1);
        final refreshedSpan = controller.buildTextSpan(
          context: _FakeBuildContext(),
          withComposing: false,
        );
        expect(refreshedSpan.children, isNotNull);

        // Queue another deferred highlight and dispose before it fires;
        // pending timer must be cancelled with no post-dispose notifications.
        controller.text = '${largeBase}const int extra = 2;\n';
        final callsBeforeDispose = listenerCalls;
        final pendingSpan = controller.buildTextSpan(
          context: _FakeBuildContext(),
          withComposing: false,
        );
        expect(pendingSpan.children, isNull);

        controller.dispose();
        await tester.pump(const Duration(milliseconds: 200));
        expect(listenerCalls, callsBeforeDispose);
      },
    );

    testWidgets(
      'RemoteTextEditorScreen recomputes unwrapped width on same-length wide-char edits',
      (tester) async {
        final horizontalController = ScrollController();
        final initial = '${'a' * 60}あ';
        final widerSameLength = '${'い' * 60}あ';
        expect(widerSameLength.length, initial.length);
        final controller = _WideNonAsciiController(text: initial);
        addTearDown(() {
          controller.dispose();
          horizontalController.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: RemoteTextEditorScreen(
              fileName: 'wide.txt',
              controller: controller,
              horizontalScrollController: horizontalController,
              onSave: (_) async {},
              fontFamily: 'monospace',
              initialFontSize: 14,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final initialMaxExtent = horizontalController.position.maxScrollExtent;

        controller.text = widerSameLength;
        await tester.pumpAndSettle();
        expect(
          horizontalController.position.maxScrollExtent,
          greaterThan(initialMaxExtent),
        );
      },
    );

    testWidgets(
      'RemoteTextEditorScreen updates caret status via ValueListenableBuilder on cursor moves',
      (tester) async {
        final controller = TextEditingController(
          text: 'first line\nsecond line with more characters\nthird line',
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: RemoteTextEditorScreen(
              fileName: 'example.dart',
              controller: controller,
              onSave: (_) async {},
              fontFamily: 'monospace',
              initialFontSize: 14,
            ),
          ),
        );
        expect(find.text('Line 1, Column 1'), findsOneWidget);

        controller.selection = const TextSelection.collapsed(offset: 18);
        await tester.pump();
        expect(find.text('Line 2, Column 8'), findsOneWidget);
      },
    );
  });

  group('FluttyTheme memoization & lazy TerminalThemePicker', () {
    test('memoizes FluttyTheme.light, dark, and fromTerminalTheme', () {
      final previous = FluttyTheme.debugUseSystemFonts;
      addTearDown(() => FluttyTheme.debugUseSystemFonts = previous);

      FluttyTheme.debugUseSystemFonts = true;
      final light1 = FluttyTheme.light;
      final light2 = FluttyTheme.light;
      final dark1 = FluttyTheme.dark;
      final dark2 = FluttyTheme.dark;
      final term1 = FluttyTheme.fromTerminalTheme(
        TerminalThemes.monkeyDark,
        brightness: Brightness.dark,
      );
      final term2 = FluttyTheme.fromTerminalTheme(
        TerminalThemes.monkeyDark,
        brightness: Brightness.dark,
      );
      expect(identical(light1, light2), isTrue);
      expect(identical(dark1, dark2), isTrue);
      expect(identical(term1, term2), isTrue);

      FluttyTheme.debugUseSystemFonts = false;
      final lightAfterToggle = FluttyTheme.light;
      expect(identical(light1, lightAfterToggle), isFalse);
    });

    testWidgets(
      'TerminalThemePicker uses lazy SliverGrid without shrinkWrap GridView',
      (tester) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              allTerminalThemesProvider.overrideWith(
                (_) async => TerminalThemes.all,
              ),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: TerminalThemePicker(
                  selectedThemeId: TerminalThemes.monkeyDark.id,
                  onThemeSelected: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(CustomScrollView), findsOneWidget);
        expect(find.byType(GridView), findsNothing);
      },
    );
  });

  group('AcpMcpAppActionsData value equality', () {
    test(
      'treats equal tear-offs as equal so InheritedWidget does not notify',
      () {
        Future<bool> openLink(Uri uri) async => true;
        final a = AcpMcpAppActionsData(openLink: openLink);
        final b = AcpMcpAppActionsData(openLink: openLink);
        expect(a, equals(b));
        expect(a.hashCode, equals(b.hashCode));
      },
    );
  });
}
