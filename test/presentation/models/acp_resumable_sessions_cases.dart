// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/presentation/models/acp_resumable_sessions.dart';

import '../../support/fake_acp_session_manager.dart';

void registerAcpResumableSessionsTests() {
  group('acp_resumable_sessions', () {
    final key = fakeAcpKey();
    DiscoveredSessionsResult fromFiles() => DiscoveredSessionsResult(
      sessions: [
        const ToolSessionInfo(toolName: 'Codex', sessionId: 'from-files'),
      ],
      attemptedTools: const ['Codex'],
    );

    test('lists the agent\'s own sessions newest first', () async {
      final manager = FakeAcpSessionManager()
        ..storedSessions = const [
          AcpSessionInfo(sessionId: 'undated', cwd: ''),
          AcpSessionInfo(
            sessionId: 'old',
            cwd: '/repo',
            title: ' Old ',
            updatedAt: '2026-11-01T10:00:00Z',
          ),
          AcpSessionInfo(
            sessionId: 'new',
            cwd: '/repo',
            title: '',
            updatedAt: 1795000000,
            additionalDirectories: ['/shared'],
          ),
        ];
      var fellBack = false;

      final result = await loadResumableAcpSessions(
        manager: manager,
        key: key,
        toolName: 'Codex',
        max: 20,
        cwd: '/repo',
        fallback: () {
          fellBack = true;
          return Stream.value(fromFiles());
        },
      ).single;

      expect(fellBack, isFalse);
      expect(manager.storedSessionLists.single, (max: 20, cwd: '/repo'));
      expect(
        [for (final s in result.sessions) s.sessionId],
        ['new', 'old', 'undated'],
      );
      final newest = result.sessions.first;
      expect(newest.toolName, 'Codex');
      expect(newest.summary, isNull);
      expect(newest.workingDirectory, '/repo');
      expect(newest.additionalDirectories, ['/shared']);
      expect(
        newest.lastActive,
        DateTime.fromMillisecondsSinceEpoch(1795000000000),
      );
      expect(result.sessions[1].summary, 'Old');
      expect(result.sessions.last.workingDirectory, isNull);
      expect(result.attemptedTools, {'Codex'});
    });

    test('reads session files when the agent does not list sessions', () async {
      final manager = FakeAcpSessionManager();
      final result = await loadResumableAcpSessions(
        manager: manager,
        key: key,
        toolName: 'Codex',
        max: 20,
        fallback: () => Stream.value(fromFiles()),
      ).single;
      expect(result.sessions.single.sessionId, 'from-files');
    });

    test('reads session files when the agent lists none', () async {
      final manager = FakeAcpSessionManager()..storedSessions = const [];
      final result = await loadResumableAcpSessions(
        manager: manager,
        key: key,
        toolName: 'Codex',
        max: 20,
        fallback: () => Stream.value(fromFiles()),
      ).single;
      expect(result.sessions.single.sessionId, 'from-files');
    });

    test('without session files, an empty list stays empty and a failure is '
        'reported', () async {
      final empty = FakeAcpSessionManager()..storedSessions = const [];
      final result = await loadResumableAcpSessions(
        manager: empty,
        key: key,
        toolName: 'My agent',
        max: 20,
      ).single;
      expect(result.sessions, isEmpty);
      expect(result.attemptedTools, {'My agent'});

      await expectLater(
        loadResumableAcpSessions(
          manager: FakeAcpSessionManager(),
          key: key,
          toolName: 'My agent',
          max: 20,
        ).drain<void>(),
        throwsA(anything),
      );
    });
  });
}
