// ignore_for_file: public_member_api_docs

import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';

/// The height [paragraph]'s font asks for one line when nothing overrides it.
double _naturalLineHeight(RenderParagraph paragraph) {
  final style = paragraph.text.style!;
  final painter = TextPainter(
    text: TextSpan(
      text: 'g',
      style: TextStyle(
        fontFamily: style.fontFamily,
        fontFamilyFallback: style.fontFamilyFallback,
        fontSize: style.fontSize,
        fontWeight: style.fontWeight,
      ),
    ),
    textDirection: TextDirection.ltr,
    textScaler: paragraph.textScaler,
  )..layout();
  addTearDown(painter.dispose);
  return painter.height;
}

void main() {
  // The test font's glyphs fill exactly one em, so only the real font shows a
  // line box that is shorter than its glyphs.
  setUpAll(() async {
    final loader = FontLoader('JetBrains Mono')
      ..addFont(
        File('assets/fonts/JetBrainsMono.ttf')
            .readAsBytes()
            .then(ByteData.sublistView),
      );
    await loader.load();
  });

  testWidgets('tool call header lines are tall enough for descenders', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: FluttyTheme.dark,
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: AcpToolCallView(
              toolCall: AcpToolCall(
                id: '1',
                // Long enough to be ellipsized: a paragraph clips to its box
                // only when it overflows.
                title: "gh pr checks 1053 --repo 'github.com/example/project'",
                status: AcpToolStatus.completed,
                rawInput:
                    'command: gh pr checks 1053 --watch --interval 20 --repo x',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final paragraphs = [
      tester.renderObject<RenderParagraph>(find.textContaining('gh pr').first),
      tester.renderObject<RenderParagraph>(find.textContaining('command: gh')),
    ];
    for (final paragraph in paragraphs) {
      expect(paragraph.didExceedMaxLines, isTrue);
      expect(
        paragraph.size.height,
        greaterThanOrEqualTo(_naturalLineHeight(paragraph) - 0.01),
      );
    }
    // The taller lines still fit the collapsed row.
    expect(tester.getSize(find.byType(AcpToolCallView)).height, 44);
  });
}
