import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_thought.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call_group.dart';
import 'package:monkeyssh/presentation/widgets/acp_trailing_corner.dart';
import 'package:monkeyssh/presentation/widgets/acp_user_prompt.dart';

import '../helpers/test_png.dart';

String _words(math.Random random, int count) => [
  for (var word = 0; word < count; word++)
    'abcdefghijklmnop'.substring(0, 2 + random.nextInt(9)),
].join(' ');

/// A made-up chat of [turns] prompts with what an agent does for each: tool
/// calls in runs, thoughts and replies, in rows of a few heights.
///
/// With [tall], some replies are many screens long, which the thread splits
/// into several rows, and some hold a picture, see [loadGeneratedPicture].
List<AcpTimelineEntry> generatedChat(
  math.Random random, {
  required int turns,
  bool tall = false,
}) {
  final entries = <AcpTimelineEntry>[];
  void reply(String markdown) => entries.add(
    AcpAssistantMessageEntry(id: 'reply-${entries.length}', markdown: markdown),
  );
  for (var turn = 0; turn < turns; turn++) {
    entries.add(
      AcpUserPromptEntry(
        id: 'prompt-$turn',
        parts: [
          AcpTextPart('Prompt $turn. ${_words(random, random.nextInt(40))}'),
        ],
      ),
    );
    for (var step = random.nextInt(4); step >= 0; step--) {
      for (var tools = random.nextInt(6); tools > 0; tools--) {
        final id = 'tool-${entries.length}';
        entries.add(
          AcpToolCallEntry(
            id: id,
            toolCall: AcpToolCall(
              id: id,
              title: 'Read ${_words(random, 2)}',
              kind: AcpToolKind.read,
              status: AcpToolStatus.completed,
            ),
          ),
        );
      }
      if (random.nextInt(3) == 0) {
        entries.add(
          AcpThoughtEntry(
            id: 'thought-${entries.length}',
            markdown: _words(random, 5 + random.nextInt(60)),
          ),
        );
      }
      reply(_words(random, 3 + random.nextInt(90)));
    }
    if (!tall) continue;
    if (random.nextInt(4) == 0) {
      reply(
        random.nextBool()
            ? [
                for (var item = 20 + random.nextInt(150); item > 0; item--)
                  '- ${_words(random, 1 + random.nextInt(12))}',
              ].join('\n')
            : '```dart\n${[for (var line = 20 + random.nextInt(300); line > 0; line--) _words(random, 1 + random.nextInt(5))].join('\n')}\n```',
      );
    }
    if (random.nextInt(4) == 0) {
      reply('![picture](/pictures/${entries.length}.png)');
    }
  }
  return entries;
}

/// The picture at [image] in a [generatedChat], after the time that takes.
/// None is as high as what stands there until then.
Future<Uint8List?> loadGeneratedPicture(AcpImageContent image) async {
  await Future<void>.delayed(const Duration(milliseconds: 150));
  return buildTestPng(100, 160 + image.uri.hashCode % 90);
}

/// The rows of the chat on screen from the top down, by their keys, and how
/// far down each starts.
Map<String, double> chatRowsOnScreen(WidgetTester tester) {
  Rect rectOf(Element element) {
    final box = element.renderObject! as RenderBox;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  final list = rectOf(
    find
        .descendant(
          of: find.byType(AcpMessageThread),
          matching: find.byType(CustomScrollView),
        )
        .evaluate()
        .single,
  );
  final rows = [
    for (final row in find.byType(AcpTrailingCornerOverflow).evaluate())
      ((row.widget.key! as ValueKey<String>).value, rectOf(row)),
  ]..sort((a, b) => a.$2.top.compareTo(b.$2.top));
  return {
    for (final (key, rect) in rows)
      if (rect.bottom > list.top + 0.5 && rect.top < list.bottom - 0.5)
        key: rect.top - list.top,
  };
}

/// How many rows of the chat [act] builds that were not there.
Future<int> countRowsBuilt(Future<void> Function() act) async {
  var built = 0;
  debugOnRebuildDirtyWidget = (element, builtOnce) {
    if (builtOnce) return;
    final widget = element.widget;
    if (widget is AcpToolCallGroupView ||
        widget is AcpThoughtView ||
        widget is AcpUserPromptView ||
        '${widget.runtimeType}' == '_AssistantMessage') {
      built++;
    }
  };
  try {
    await act();
  } finally {
    debugOnRebuildDirtyWidget = null;
  }
  return built;
}
