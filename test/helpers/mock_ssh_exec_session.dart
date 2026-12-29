import 'dart:io';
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

/// A local [process] in the place of a remote one.
class ProcessExecSession extends MockSessionWithChannel {
  ProcessExecSession(this.process) {
    when(channel.destroy).thenAnswer((_) => close());
  }

  final Process process;

  @override
  Stream<Uint8List> get stdout => process.stdout.map(Uint8List.fromList);
  @override
  Stream<Uint8List> get stderr => process.stderr.map(Uint8List.fromList);
  @override
  Future<void> get done async {}
  @override
  void write(Uint8List data) => process.stdin.add(data);
  @override
  void close() => process.stdin.close().ignore();
}
