import 'dart:async';

import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import 'mocks.dart';
import 'test_fixtures.dart';

/// Connects to any host at once, over a client that stays open until closed.
class FakeSshService extends SshService {
  /// Creates the service over the given repositories.
  FakeSshService({
    required super.hostRepository,
    required super.keyRepository,
    required super.knownHostsRepository,
  });

  final Map<int, SshSession> _sessions = {};
  int _nextId = 1;

  @override
  Map<int, SshSession> get sessions => Map.unmodifiable(_sessions);

  @override
  Iterable<SshSession> get allSessions => _sessions.values;

  @override
  SshSession? getSession(int connectionId) => _sessions[connectionId];

  @override
  Future<SshConnectionResult> connectToHost(
    int hostId, {
    ConnectionProgressCallback? onProgress,
    bool useHostThemeOverrides = true,
    SshConnectionCancellationToken? cancellationToken,
  }) async {
    final connectionId = _nextId++;
    final client = MockSshClient();
    final done = Completer<void>();
    when(() => client.done).thenAnswer((_) => done.future);
    when(() => client.isClosed).thenReturn(false);
    when(client.close).thenAnswer((_) async {
      if (!done.isCompleted) done.complete();
    });
    when(client.disconnect).thenAnswer((_) async {
      if (!done.isCompleted) done.complete();
    });
    _sessions[connectionId] = testSshSession(
      client,
      connectionId: connectionId,
      hostId: hostId,
      hostname: 'host-$hostId.example.com',
    );
    return SshConnectionResult(success: true, connectionId: connectionId);
  }

  @override
  Future<void> disconnect(int connectionId) async {
    final session = _sessions.remove(connectionId);
    await session?.close();
  }

  @override
  Future<void> disconnectAll() async {
    final active = _sessions.values.toList(growable: false);
    _sessions.clear();
    for (final session in active) {
      await session.close();
    }
  }
}
