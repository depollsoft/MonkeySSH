import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_diff.dart';
import 'package:monkeyssh/presentation/widgets/acp_live_terminal_pane.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';
import 'package:monkeyssh/presentation/widgets/markdown_document_view.dart';

/// Forty headings, paragraphs and lists.
final _markdown = [
  for (var i = 0; i < 40; i++)
    '## Part $i\n\nSome **bold** words of part $i.\n\n- one\n- two',
].join('\n\n');

final _output = [for (var i = 0; i < 60; i++) 'line $i of the output']
    .join('\n');

final _diff = [
  '@@ -1,40 +1,40 @@',
  for (var i = 0; i < 40; i++)
    '${i.isEven ? '+' : '-'}final value$i = compute(${'argument, ' * 20});',
].join('\n');

Widget _tool(
  AcpToolPresentation presentation, {
  AcpToolStatus status = AcpToolStatus.completed,
  String? output,
}) => ListView(
  children: [
    AcpToolCallView(
      toolCall: AcpToolCall(
        id: 'tool',
        title: 'Tool',
        status: status,
        presentation: presentation,
        rawOutput: output,
      ),
      initiallyExpanded: true,
    ),
  ],
);

Future<void> _show(WidgetTester tester, Widget child) => tester.pumpWidget(
  MaterialApp(
    theme: FluttyTheme.dark,
    home: Scaffold(body: child),
  ),
);

/// How many texts inside [scrollable] are painted when it scrolls to [offset].
Future<int> _textsPainted(
  WidgetTester tester,
  ScrollableState scrollable,
  double offset,
) async {
  final view = scrollable.context.findRenderObject();
  var count = 0;
  debugOnProfilePaint = (object) {
    if (object is! RenderParagraph && object is! RenderEditable) return;
    RenderObject? ancestor = object;
    while (ancestor != null && ancestor != view) {
      ancestor = ancestor.parent;
    }
    if (ancestor != null) count++;
  };
  try {
    scrollable.position.jumpTo(offset);
    await tester.pump();
  } finally {
    debugOnProfilePaint = null;
  }
  return count;
}

void main() {
  setUp(() => FluttyTheme.debugUseSystemFonts = true);
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  // Text that sits in a plain scroll view is painted again, all of it, on every
  // scroll step unless it has a layer of its own.
  final views = <String, (Widget, String, Axis)>{
    'a Markdown file': (
      MarkdownDocumentView(
        data: _markdown,
        documentPath: '/home/demo/README.md',
        onOpenLink: (_) {},
      ),
      'of part 0',
      Axis.vertical,
    ),
    'the output of a running command': (
      AcpLiveTerminalPane(command: 'make', stdout: _output, running: true),
      'line 0 of',
      Axis.vertical,
    ),
    'a diff with long lines': (
      ListView(
        children: [
          AcpDiffView(
            diff: AcpDiff(path: 'lib/demo.dart', unifiedDiff: _diff),
          ),
        ],
      ),
      'value0',
      Axis.horizontal,
    ),
    'a fetched page': (
      _tool(
        AcpFetchToolPresentation(
          url: 'https://example.com',
          host: 'example.com',
          content: _markdown,
          isMarkdown: true,
        ),
      ),
      'of part 0',
      Axis.vertical,
    ),
    'Markdown that a tool returned': (
      _tool(
        AcpStructuredToolPresentation(
          outputText: _markdown,
          outputIsMarkdown: true,
        ),
      ),
      'of part 0',
      Axis.vertical,
    ),
    'Markdown from a tool that failed': (
      _tool(
        const AcpReadToolPresentation(filePath: '/home/demo/notes.md'),
        status: AcpToolStatus.failed,
        output: _markdown,
      ),
      'of part 0',
      Axis.vertical,
    ),
  };
  for (final MapEntry(key: name, value: (view, text, axis)) in views.entries) {
    testWidgets('scrolling $name paints none of its text again', (
      tester,
    ) async {
      await _show(tester, view);
      // A Markdown file gets its last blocks some frames after the first ones.
      for (var frame = 0; frame < 10; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final scrollable = Scrollable.of(
        tester.element(find.textContaining(text, findRichText: true).first),
        axis: axis,
      );
      expect(scrollable.position.maxScrollExtent, greaterThan(200));

      final painted = [
        for (var step = 1; step <= 4; step++)
          await _textsPainted(tester, scrollable, step * 40),
      ];

      expect(painted, everyElement(0));
      await tester.pumpWidget(const SizedBox());
    });
  }
}
