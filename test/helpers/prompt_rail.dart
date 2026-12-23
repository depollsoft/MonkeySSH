import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/acp_prompt_rail.dart';

/// The chat's strip of message dots, whether it shows or has faded out.
final promptRail = find.byKey(const ValueKey('acp-user-prompt-navigation'));

/// Whether the strip of message dots shows.
bool promptRailShows(WidgetTester tester) =>
    tester.widget<AnimatedOpacity>(promptRail).opacity == 1;

/// The strip's stops, and the one it marks as being read.
({int count, int current}) promptRailStops(WidgetTester tester) {
  final rail = tester.widget<AcpPromptRail>(find.byType(AcpPromptRail));
  return (count: rail.count, current: rail.current);
}

/// Puts a finger on the dot for [stop] and moves it far enough to take hold of
/// the strip, for a strip short enough to show every stop.
Future<TestGesture> holdPromptStop(WidgetTester tester, int stop) async {
  final rect = tester.getRect(promptRail);
  final count = promptRailStops(tester).count;
  const pitch = 8.0;
  final gesture = await tester.startGesture(
    Offset(rect.center.dx, rect.center.dy + (stop - (count - 1) / 2) * pitch),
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
