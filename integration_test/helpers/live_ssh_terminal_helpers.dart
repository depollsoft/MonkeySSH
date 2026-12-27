// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/brand_error_state.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';
import 'package:xterm/xterm.dart';

/// Waits for the terminal, or fails at once with the error the screen shows.
Future<void> pumpUntilConnected(
  WidgetTester tester, {
  required String description,
}) async {
  await pumpUntil(
    tester,
    () {
      if (find.byType(BrandErrorState).evaluate().firstOrNull
          case final error?) {
        fail('$description: ${(error.widget as BrandErrorState).message}');
      }
      return find.byType(MonkeyTerminalView).evaluate().isNotEmpty;
    },
    description: description,
    timeout: const Duration(seconds: 60),
  );
  expect(find.textContaining('Failed to start shell'), findsNothing);
}

Terminal terminalFromView(WidgetTester tester) =>
    tester.widget<MonkeyTerminalView>(find.byType(MonkeyTerminalView)).terminal;

Future<void> pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  await pumpUntil(
    tester,
    () => finder.evaluate().isNotEmpty,
    description: 'finder $finder',
    timeout: timeout,
  );
}

Future<void> pumpUntil(
  WidgetTester tester,
  bool Function() predicate, {
  required String description,
  Duration timeout = const Duration(seconds: 30),
  Duration step = const Duration(milliseconds: 100),
}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(step);
    if (predicate()) {
      return;
    }
  }
  fail('Timed out waiting for $description');
}

Future<void> waitForTerminalText(
  WidgetTester tester,
  Terminal Function() terminal,
  String expected, {
  required String description,
  Duration timeout = const Duration(seconds: 20),
}) async {
  try {
    await pumpUntil(
      tester,
      () => _terminalBufferText(terminal()).contains(expected),
      description: description,
      timeout: timeout,
    );
  } on TestFailure {
    // Report the buffer as it was at the timeout, not when the wait began.
    fail(
      'Timed out waiting for $description\n${_terminalBufferText(terminal())}',
    );
  }
}

String _terminalBufferText(Terminal terminal) {
  final lines = <String>[];
  for (var index = 0; index < terminal.buffer.lines.length; index += 1) {
    lines.add(
      terminal.buffer.lines[index]
          .getText(0, terminal.buffer.viewWidth)
          .trimRight(),
    );
  }
  return lines.join('\n');
}
