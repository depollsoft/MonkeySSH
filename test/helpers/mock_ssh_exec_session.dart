import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:mocktail/mocktail.dart';

/// Models both graceful session close and forced underlying channel cleanup.
class MockSessionWithChannel extends Mock implements SSHSession {
  @override
  final channel = MockUnderlyingSshChannel();
}

/// Allows tests to assert CHANNEL_CLOSE cleanup independently of stdin EOF.
class MockUnderlyingSshChannel extends Mock implements SSHChannel {}

/// An exec channel whose command writes [output] and exits with [exitCode].
SSHSession execOutput(
  String output, {
  int exitCode = 0,
  Encoding encoding = utf8,
}) {
  final session = MockSessionWithChannel();
  when(() => session.stdout).thenAnswer(
    (_) => Stream.value(Uint8List.fromList(encoding.encode(output))),
  );
  when(() => session.stderr).thenAnswer((_) => const Stream.empty());
  when(() => session.done).thenAnswer((_) async {});
  when(() => session.exitCode).thenReturn(exitCode);
  when(session.close).thenReturn(null);
  return session;
}
