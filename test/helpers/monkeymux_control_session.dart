import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:mocktail/mocktail.dart';

import 'mocks.dart';

class _MockByteSink extends Mock implements StreamSink<Uint8List> {}

/// A control connection that reads from [stdout], ignores what is written to it
/// and never ends by itself.
SSHSession silentControlSession(StreamController<Uint8List> stdout) {
  final session = MockSSHSession();
  final stdin = _MockByteSink();
  when(stdin.close).thenAnswer((_) async {});
  when(() => session.stdout).thenAnswer((_) => stdout.stream);
  when(() => session.stderr).thenAnswer((_) => const Stream<Uint8List>.empty());
  when(() => session.done).thenAnswer((_) => Completer<void>().future);
  when(() => session.stdin).thenAnswer((_) => stdin);
  when(session.close).thenAnswer((_) {});
  when(() => session.write(any())).thenAnswer((_) {});
  return session;
}

/// Sends [frame] on [stdout] as one line of JSON.
void sendFrame(
  StreamController<Uint8List> stdout,
  Map<String, Object?> frame,
) => stdout.add(Uint8List.fromList(utf8.encode('${jsonEncode(frame)}\n')));
