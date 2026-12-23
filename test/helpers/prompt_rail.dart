import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_prompt_rail.dart';

/// The chat's strip of message dots, whether it shows or has faded out.
final promptRail = find.byKey(const ValueKey('acp-user-prompt-navigation'));

bool _promptRailInSight(WidgetTester tester) =>
    tester.widget<AnimatedOpacity>(promptRail).opacity == 1;

bool _promptRailProminent(WidgetTester tester) =>
    tester.widget<AcpPromptRail>(find.byType(AcpPromptRail)).prominent;

/// Whether the strip of message dots shows in full.
bool promptRailShows(WidgetTester tester) =>
    _promptRailInSight(tester) && _promptRailProminent(tester);

/// Whether the strip of message dots rests in its own room: faded, not gone.
bool promptRailRests(WidgetTester tester) =>
    _promptRailInSight(tester) && !_promptRailProminent(tester);

/// How many messages the strip stands for, and the one it marks as being read,
/// which is [count] at the newest end of the chat.
({int count, int current}) promptRailStops(WidgetTester tester) {
  final rail = tester.widget<AcpPromptRail>(find.byType(AcpPromptRail));
  return (count: rail.count, current: rail.current);
}

/// Whether the chat keeps the strip up as the way back to the latest.
bool chatOffersLatest(WidgetTester tester) => tester
    .widget<AcpMessageThread>(find.byType(AcpMessageThread))
    .awayFromLatest;

/// Where a tap on the strip's line lands.
Offset latestLine(WidgetTester tester) =>
    tester.getRect(promptRail).bottomCenter - const Offset(0, 18);

/// Puts a finger on the dot for [stop] and moves it far enough to take hold of
/// the strip, for a strip short enough to show every stop.
Future<TestGesture> holdPromptStop(WidgetTester tester, int stop) async {
  const topPadding = 10.0;
  const pitch = 8.0;
  final gesture = await tester.startGesture(
    tester.getRect(promptRail).topCenter +
        Offset(0, topPadding + (stop + 0.5) * pitch),
  );
  // Past the touch slop and back, so the strip keeps the drag from the chat.
  await gesture.moveBy(const Offset(0, 20));
  await gesture.moveBy(const Offset(0, -20));
  await tester.pump();
  return gesture;
}

/// Jumps to [stop] by letting go of the strip there.
Future<void> jumpToPromptStop(WidgetTester tester, int stop) async {
  final gesture = await holdPromptStop(tester, stop);
  await gesture.up();
}

/// Jumps to the start of the chat by dragging up past the strip's end.
Future<void> jumpToChatStart(WidgetTester tester) async {
  final gesture = await tester.startGesture(tester.getCenter(promptRail));
  await gesture.moveBy(const Offset(0, -20));
  await gesture.moveBy(const Offset(0, -2000));
  await tester.pump();
  await gesture.up();
}
