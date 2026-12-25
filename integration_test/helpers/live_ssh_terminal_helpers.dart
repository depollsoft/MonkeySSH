// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';
import 'package:xterm/xterm.dart';

/// The development machine, as the device under test reaches it.
String get deviceReachableHost => Platform.isAndroid ? '10.0.2.2' : '127.0.0.1';

Future<SSHClient> connectSshClient({
  required String host,
  required int port,
  required String username,
  required String privateKeyBase64,
}) async {
  final socket = await SSHSocket.connect(host, port);
  return SSHClient(
    socket,
    username: username,
    onVerifyHostKey: (_, _) => true,
    identities: SSHKeyPair.fromPem(utf8.decode(base64Decode(privateKeyBase64))),
  );
}

/// The stdout of [session], or its stderr when stdout is empty.
Future<String> drainSshSession(SSHSession session) async {
  final stdout = StringBuffer();
  final stderr = StringBuffer();
  final stdoutFuture = session.stdout
      .cast<List<int>>()
      .transform(utf8.decoder)
      .forEach(stdout.write);
  final stderrFuture = session.stderr
      .cast<List<int>>()
      .transform(utf8.decoder)
      .forEach(stderr.write);
  await Future.wait<void>([stdoutFuture, stderrFuture, session.done]);
  return stdout.toString().isNotEmpty ? stdout.toString() : stderr.toString();
}

Future<void> pumpUntilConnected(
  WidgetTester tester, {
  required String description,
}) async {
  await pumpUntil(
    tester,
    () => find.text('Connecting...').evaluate().isEmpty,
    description: description,
    timeout: const Duration(seconds: 60),
  );
  expect(find.textContaining('Failed to start shell'), findsNothing);
  expect(find.textContaining('Connection failed'), findsNothing);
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
