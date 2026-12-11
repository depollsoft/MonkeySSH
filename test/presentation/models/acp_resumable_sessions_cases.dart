// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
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

    test('findLiveAcpSessionForProvider ranks preferred, ready, writable, and '
        'richer capability sessions first', () {
      final detached = fakeAcpSession(
        key: fakeAcpKey(
          providerId: 'codex',
          bridgeId: 'b-detached',
          acpSessionId: 'ses-detached',
        ),
        status: AcpConnectionStatus.detached,
      );
      final otherHost = fakeAcpSession(
        key: fakeAcpKey(
          hostId: 2,
          providerId: 'codex',
          bridgeId: 'b-host2',
          acpSessionId: 'ses-host2',
        ),
        capabilities: const AcpAgentCapabilities(
          session: AcpSessionCapabilities(
            list: true,
            archive: true,
            status: true,
          ),
        ),
      );
      final basicReady = fakeAcpSession(
        key: fakeAcpKey(
          providerId: 'codex',
          bridgeId: 'b-basic',
          acpSessionId: 'ses-basic',
        ),
        cwd: '/repo-a',
        lastActivityAt: DateTime.utc(2026, 12, 10, 12),
      );
      final richReady = fakeAcpSession(
        key: fakeAcpKey(
          providerId: 'codex',
          bridgeId: 'b-rich',
          acpSessionId: 'ses-rich',
        ),
        cwd: '/repo-b',
        capabilities: const AcpAgentCapabilities(
          session: AcpSessionCapabilities(
            list: true,
            archive: true,
            status: true,
          ),
        ),
        lastActivityAt: DateTime.utc(2026, 12, 10, 11),
      );
      final state = AcpSessionManagerState(
        sessions: [detached, otherHost, basicReady, richReady],
      );

      expect(
        findLiveAcpSessionForProvider(state, hostId: 1, providerId: 'claude'),
        isNull,
      );
      expect(
        findLiveAcpSessionForProvider(
          state,
          hostId: 1,
          providerId: 'codex',
        )?.key,
        richReady.key,
      );
      expect(
        findLiveAcpSessionForProvider(
          state,
          hostId: 1,
          providerId: 'codex',
          preferredKey: basicReady.key,
        )?.key,
        basicReady.key,
      );

      final repoA = fakeAcpSession(
        key: fakeAcpKey(
          providerId: 'codex',
          bridgeId: 'b-a',
          acpSessionId: 'ses-a',
        ),
        cwd: '/repo-a/',
        lastActivityAt: DateTime.utc(2026, 12, 10, 10),
      );
      final repoB = fakeAcpSession(
        key: fakeAcpKey(
          providerId: 'codex',
          bridgeId: 'b-b',
          acpSessionId: 'ses-b',
        ),
        cwd: '/repo-b',
        lastActivityAt: DateTime.utc(2026, 12, 10, 12),
      );
      expect(
        findLiveAcpSessionForProvider(
          AcpSessionManagerState(sessions: [repoA, repoB]),
          hostId: 1,
          providerId: 'codex',
          workingDirectory: '/repo-a',
        )?.key,
        repoA.key,
      );
    });

    test('AcpResumableSessionPickerConfig wires ACP listing, archive, status, '
        'backing-session protection, fallback, and enrichment', () async {
      final session = fakeAcpSession(
        key: key,
        cwd: '/repo',
        capabilities: const AcpAgentCapabilities(
          session: AcpSessionCapabilities(
            list: true,
            archive: true,
            status: true,
          ),
        ),
      );
      final manager = FakeAcpSessionManager(sessions: [session])
        ..storedSessions = const [
          AcpSessionInfo(
            sessionId: 'ses-1',
            cwd: '/repo',
            title: 'Active session',
            archived: false,
          ),
        ]
        ..sessionStatuses = {'ses-1': AcpSessionStatus.open};

      final archivedOnlyFlags = <bool>[];
      final seenBridgeIds = <String?>[];
      final seenArchivedIds = <Set<String>>[];
      final config = AcpResumableSessionPickerConfig.resolve(
        toolName: 'Codex',
        manager: manager,
        acpSession: session,
        workingDirectory: '/override',
        discoverFallback: (_) => Stream.value(fromFiles()),
        enrichResult:
            (
              result, {
              required archivedOnly,
              required archivedSessionIds,
              required acpBridgeId,
            }) {
              archivedOnlyFlags.add(archivedOnly);
              seenBridgeIds.add(acpBridgeId);
              seenArchivedIds.add(archivedSessionIds);
              return result;
            },
      );

      expect(config.supportsArchive, isTrue);
      expect(config.querySessionStatus, isNotNull);
      expect(config.loadSessionsWithArchiveFilter, isNotNull);
      expect(config.onArchiveSession, isNotNull);
      expect(config.onUnarchiveSession, isNotNull);
      expect(config.canArchiveSession, isNotNull);

      // Backing session cannot be archived through itself.
      final backingRow = ToolSessionInfo(
        toolName: 'Codex',
        sessionId: key.acpSessionId,
      );
      expect(config.canArchiveSession!(backingRow), isFalse);
      final refused = await config.onArchiveSession!(backingRow);
      expect(refused, isNotNull);
      expect(manager.archivedRemote, isEmpty);

      final activeResult = await config
          .loadSessionsWithArchiveFilter!(12, AcpSessionArchiveFilter.exclude)
          .single;
      expect(activeResult.sessions.single.sessionId, 'ses-1');
      expect(config.canArchiveSession!(activeResult.sessions.single), isTrue);
      expect(manager.storedSessionLists.single, (max: 12, cwd: '/override'));
      expect(
        manager.storedSessionArchiveFilters.single,
        AcpSessionArchiveFilter.exclude,
      );

      await config
          .loadSessionsWithArchiveFilter!(12, AcpSessionArchiveFilter.only)
          .single;
      expect(archivedOnlyFlags, [false, true]);
      expect(seenBridgeIds, [key.bridgeId, key.bridgeId]);

      expect(await config.querySessionStatus!('ses-1'), AcpSessionStatus.open);
      expect(
        await config.onArchiveSession!(activeResult.sessions.single),
        isNull,
      );
      expect(manager.archivedRemote, [(key.value, 'ses-1')]);

      // Empty Active listing falls back to SSH discovery while excluding
      // sessions archived in this sheet; Archived filter does not fall back.
      manager.storedSessions = const [];
      final fallbackResult = await config
          .loadSessionsWithArchiveFilter!(12, AcpSessionArchiveFilter.exclude)
          .single;
      expect(fallbackResult.sessions.single.sessionId, 'from-files');
      expect(seenArchivedIds.last, contains('ses-1'));

      final emptyArchived = await config
          .loadSessionsWithArchiveFilter!(12, AcpSessionArchiveFilter.only)
          .single;
      expect(emptyArchived.sessions, isEmpty);

      expect(
        await config.onUnarchiveSession!(activeResult.sessions.single),
        isNull,
      );
      expect(manager.unarchivedRemote, [(key.value, 'ses-1')]);
    });
  });
}
