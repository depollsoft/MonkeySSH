// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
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

    test(
      'resume resolves names against the final discovery snapshot',
      () async {
        const first = ToolSessionInfo(
          toolName: 'Codex',
          sessionId: 'first',
          summary: 'Review',
        );
        const second = ToolSessionInfo(
          toolName: 'Codex',
          sessionId: 'second',
          summary: 'Review',
        );
        final config = AcpResumableSessionPickerConfig.resolve(
          toolName: 'Codex',
          discoverFallback: (_) async* {
            yield DiscoveredSessionsResult(sessions: const [first]);
            yield DiscoveredSessionsResult(sessions: const [first, second]);
          },
        );

        expect(await config.findResumeTargets('review'), [first, second]);
      },
    );

    test('resume matches the one-line titles shown by the picker', () async {
      final session = fakeAcpSession();
      final manager = FakeAcpSessionManager(sessions: [session])
        ..storedSessions = const [
          AcpSessionInfo(
            sessionId: 'a',
            cwd: '',
            title: 'Fix   discovery\nfor worktrees',
          ),
          AcpSessionInfo(
            sessionId: 'b',
            cwd: '',
            title: 'Fix discovery for worktrees',
          ),
        ];
      final config = AcpResumableSessionPickerConfig.resolve(
        toolName: 'Codex',
        manager: manager,
        acpSession: session,
      );

      final rows = await config.findResumeTargets(
        'Fix discovery for worktrees',
      );
      expect(rows.map((row) => row.sessionId), ['a', 'b']);
    });

    test('resume checks for duplicate names past the first page', () async {
      final session = fakeAcpSession();
      final manager = FakeAcpSessionManager(sessions: [session])
        ..storedSessions = [
          for (var i = 0; i <= 256; i++)
            AcpSessionInfo(
              sessionId: 's$i',
              cwd: '',
              title: i % 256 == 0 ? 'Review' : null,
            ),
        ];
      final config = AcpResumableSessionPickerConfig.resolve(
        toolName: 'Codex',
        manager: manager,
        acpSession: session,
      );

      final rows = await config.findResumeTargets('review');
      expect(rows.map((row) => row.sessionId), ['s0', 's256']);
    });

    test('partial discovery can confirm an ID but not a unique name', () async {
      const row = ToolSessionInfo(
        toolName: 'Codex',
        sessionId: 'exact-id',
        summary: 'Review',
      );
      final config = AcpResumableSessionPickerConfig.resolve(
        toolName: 'Codex',
        discoverFallback: (_) => Stream.value(
          DiscoveredSessionsResult(
            sessions: const [row],
            incompleteTools: const ['Codex'],
          ),
        ),
      );

      expect(await config.findResumeTargets('exact-id'), [row]);
      await expectLater(config.findResumeTargets('Review'), throwsStateError);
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
      final authoritativeArchiveFlags = <bool>[];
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
              required authoritativeArchiveFilter,
              required archivedSessionIds,
              required acpBridgeId,
            }) {
              archivedOnlyFlags.add(archivedOnly);
              authoritativeArchiveFlags.add(authoritativeArchiveFilter);
              seenBridgeIds.add(acpBridgeId);
              seenArchivedIds.add(archivedSessionIds);
              return result;
            },
      );

      expect(config.supportsArchive, isTrue);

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
      expect(authoritativeArchiveFlags, [true, false]);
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
      expect(authoritativeArchiveFlags.last, isFalse);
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

    test('pins archive and status callbacks to the originating bridge when it '
        'disconnects', () async {
      final primaryKey = fakeAcpKey(
        providerId: AcpBuiltinProviderIds.hermes,
        bridgeId: 'bridge-work',
        acpSessionId: 'ses-backing',
      );
      final sameBridgeSiblingKey = fakeAcpKey(
        providerId: AcpBuiltinProviderIds.hermes,
        bridgeId: 'bridge-work',
        acpSessionId: 'ses-sibling',
      );
      final otherBridgeKey = fakeAcpKey(
        providerId: AcpBuiltinProviderIds.hermes,
        bridgeId: 'bridge-default',
        acpSessionId: 'ses-other',
      );
      const fullCaps = AcpAgentCapabilities(
        session: AcpSessionCapabilities(
          list: true,
          archive: true,
          status: true,
        ),
      );
      final primary = fakeAcpSession(
        key: primaryKey,
        providerLabel: 'Hermes · work',
        capabilities: fullCaps,
      );
      final sibling = fakeAcpSession(
        key: sameBridgeSiblingKey,
        providerLabel: 'Hermes · work',
        capabilities: fullCaps,
      );
      final otherBridge = fakeAcpSession(
        key: otherBridgeKey,
        providerLabel: 'Hermes',
        capabilities: fullCaps,
      );
      final manager = FakeAcpSessionManager(sessions: [primary, otherBridge])
        ..storedSessions = const [
          AcpSessionInfo(
            sessionId: 'ses-target',
            cwd: '/repo',
            title: 'Work session',
            archived: false,
          ),
        ]
        ..sessionStatuses = {'ses-target': AcpSessionStatus.open};
      addTearDown(manager.dispose);

      final config = AcpResumableSessionPickerConfig.resolve(
        toolName: 'Hermes',
        manager: manager,
        acpSession: primary,
        discoverFallback: (_) => Stream.value(fromFiles()),
      );

      final listed = await config
          .loadSessionsWithArchiveFilter!(12, AcpSessionArchiveFilter.exclude)
          .single;
      // Null scope does not narrow to backing.cwd.
      expect(manager.storedSessionLists.single, (max: 12, cwd: null));
      final target = listed.sessions.single;
      expect(config.launchProfileForSession?.call(target), 'work');
      expect(
        config.launchProfileForSession?.call(
          const ToolSessionInfo(toolName: 'Hermes', sessionId: 'from-files'),
        ),
        isNull,
      );

      // Sibling on the same bridge can take over when the initial session detaches.
      manager.emit(AcpSessionManagerState(sessions: [sibling, otherBridge]));
      expect(config.canArchiveSession!(target), isTrue);
      expect(
        await config.querySessionStatus!(target.sessionId),
        AcpSessionStatus.open,
      );

      // Once the originating bridge disconnects completely, mutations must NOT
      // route to another bridge on the same host and provider.
      manager.emit(AcpSessionManagerState(sessions: [otherBridge]));
      expect(config.canArchiveSession!(target), isFalse);
      expect(await config.querySessionStatus!(target.sessionId), isNull);
      final archiveErr = await config.onArchiveSession!(target);
      expect(archiveErr?.kind, AcpSessionErrorKind.transport);
      final unarchiveErr = await config.onUnarchiveSession!(target);
      expect(unarchiveErr?.kind, AcpSessionErrorKind.transport);
      expect(manager.archivedRemote, isEmpty);
      expect(manager.unarchivedRemote, isEmpty);
    });

    test('infers archived state for Archived-only rows and lets fresh ACP '
        'Active responses clear stale cached archive exclusions', () async {
      final session = fakeAcpSession(
        key: key,
        cwd: '/repo',
        capabilities: const AcpAgentCapabilities(
          session: AcpSessionCapabilities(list: true, archive: true),
        ),
      );
      final manager = FakeAcpSessionManager(sessions: [session])
        // Omitted `archived` flag on an Archived-only response.
        ..storedSessions = const [
          AcpSessionInfo(
            sessionId: 'ses-restored',
            cwd: '/repo',
            title: 'Was archived',
          ),
        ];
      addTearDown(manager.dispose);

      final config = AcpResumableSessionPickerConfig.resolve(
        toolName: 'Codex',
        manager: manager,
        acpSession: session,
        workingDirectory: '/repo',
        discoverFallback: (_) => Stream.value(
          DiscoveredSessionsResult(
            sessions: const [
              ToolSessionInfo(toolName: 'Codex', sessionId: 'ses-restored'),
              ToolSessionInfo(toolName: 'Codex', sessionId: 'ses-disk'),
            ],
            attemptedTools: const ['Codex'],
          ),
        ),
      );

      final archivedOnly = await config
          .loadSessionsWithArchiveFilter!(12, AcpSessionArchiveFilter.only)
          .single;
      expect(archivedOnly.sessions.single.sessionId, 'ses-restored');
      expect(archivedOnly.sessions.single.archived, isTrue);

      // SSH fallback rows do not clear the cached archived exclusion.
      manager.storedSessions = const [];
      final fallback = await config
          .loadSessionsWithArchiveFilter!(12, AcpSessionArchiveFilter.exclude)
          .single;
      expect([for (final s in fallback.sessions) s.sessionId], ['ses-disk']);

      // Another client restores ses-restored; a fresh ACP Active listing must
      // surface it and clear the stale cached exclusion.
      manager.storedSessions = const [
        AcpSessionInfo(
          sessionId: 'ses-restored',
          cwd: '/repo',
          title: 'Restored elsewhere',
          archived: false,
        ),
      ];
      final restoredActive = await config
          .loadSessionsWithArchiveFilter!(12, AcpSessionArchiveFilter.exclude)
          .single;
      expect(
        [for (final s in restoredActive.sessions) s.sessionId],
        ['ses-restored'],
      );
      expect(restoredActive.sessions.single.archived, isFalse);
    });

    test('mergeLiveAcpSessionsIntoDiscoveredResult surfaces live ACP tools '
        'and clears prior discovery failure for that tool', () {
      final liveSession = fakeAcpSession(
        key: fakeAcpKey(
          hostId: 7,
          providerId: AcpBuiltinProviderIds.codex,
          bridgeId: 'b-1',
          acpSessionId: 'ses-live',
        ),
        cwd: '/repo',
        title: 'Live Codex work',
      );
      final merged = mergeLiveAcpSessionsIntoDiscoveredResult(
        DiscoveredSessionsResult(
          sessions: const <ToolSessionInfo>[],
          failedTools: const <String>['Codex'],
          attemptedTools: const <String>['Codex'],
        ),
        AcpSessionManagerState(sessions: [liveSession]),
        hostId: 7,
      );
      expect(merged.sessions.single.sessionId, 'ses-live');
      expect(merged.sessions.single.toolName, 'Codex');
      expect(merged.failedTools, isEmpty);
      expect(merged.attemptedTools, contains('Codex'));
    });
  });
}
