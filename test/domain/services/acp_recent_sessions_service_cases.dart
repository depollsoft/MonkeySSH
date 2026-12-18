// ignore_for_file: public_member_api_docs

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/host_setup_checklist_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

class _FailingChecklist extends HostSetupChecklistStore {
  _FailingChecklist(super.settings);

  bool unavailable = true;
  int attempts = 0;

  @override
  Future<void> markDone(int hostId, Set<HostSetupStep> steps) async {
    attempts++;
    if (unavailable) throw StateError('Checklist storage unavailable');
    await super.markDone(hostId, steps);
  }
}

/// Registers tests from acp_recent_sessions_service_test.dart.
void registerDomainServicesAcpRecentSessionsServiceTests() {
  group('acp_recent_sessions_service', () {
    late AppDatabase database;
    late SettingsService settings;
    late AcpRecentSessionsService service;

    AcpRecentSessionRef ref(int hostId, String sessionId, {String? title}) =>
        AcpRecentSessionRef(
          hostId: hostId,
          providerId: 'copilot',
          bridgeId: 'bridge-$hostId',
          acpSessionId: sessionId,
          title: title,
          cwd: '/repo',
          createdAt: DateTime.utc(2024),
          lastActivityAt: DateTime.utc(2024, 1, 1, hostId),
        );

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      settings = SettingsService(database);
      service = AcpRecentSessionsService(settings, maxEntries: 3);
    });

    tearDown(() async {
      await database.close();
    });

    test('records references most-recent-first', () async {
      await service.record(ref(1, 's1'));
      await service.record(ref(2, 's2'));
      final list = await service.list();
      expect(list.map((r) => r.acpSessionId), ['s2', 's1']);
    });

    test('deduplicates by session key and updates in place', () async {
      await service.record(ref(1, 's1', title: 'first'));
      await service.record(ref(2, 's2'));
      await service.record(ref(1, 's1', title: 'updated'));
      final list = await service.list();
      expect(list.map((r) => r.acpSessionId), ['s1', 's2']);
      expect(list.first.title, 'updated');
    });

    test(
      'first-session milestones ignore title updates and additional chats',
      () async {
        final hosts = <int>[];
        final recents = AcpRecentSessionsService(
          settings,
          onFirstSession: (hostId) async => hosts.add(hostId),
        );
        addTearDown(recents.dispose);
        await recents.record(ref(1, 's1'));
        await recents.record(ref(1, 's1', title: 'updated'));
        await recents.record(ref(1, 's2'));
        await recents.record(ref(2, 's3'));
        expect(hosts, [1, 2]);
      },
    );

    test('an upgrade preserves prior sign-ins through updates, removal and eviction', () async {
      // The old service recorded chats without updating the checklist.
      await service.record(ref(1, 'old'));
      await service.record(ref(2, 'old'));
      final container = ProviderContainer(
        overrides: [settingsServiceProvider.overrideWithValue(settings)],
      );
      addTearDown(container.dispose);
      final store = container.read(hostSetupChecklistStoreProvider);
      await store.dismiss(1);
      await store.markDone(1, {HostSetupStep.agents});
      final upgraded = container.read(acpRecentSessionsServiceProvider);
      await upgraded.record(ref(1, 'new'));
      expect(
        (await store.load())[1]?.done,
        contains(HostSetupStep.agentSignIn),
      );
      await upgraded.remove(ref(1, 'old').key);
      await upgraded.remove(ref(1, 'new').key);
      for (var i = 0; i < AcpRecentSessionsService.defaultMaxEntries; i++) {
        await upgraded.record(ref(3, 'chat-$i'));
      }
      expect(
        (await upgraded.list()).every((entry) => entry.hostId == 3),
        isTrue,
      );
      final saved = await store.load();
      expect(saved[1]?.dismissed, isTrue);
      expect(saved[1]?.done, {HostSetupStep.agents, HostSetupStep.agentSignIn});
      expect(saved[2]?.done, {HostSetupStep.agentSignIn});
      expect(saved[3]?.done, {HostSetupStep.agentSignIn});
    });

    test(
      'a settings import resets remembered hosts without recreating recents',
      () async {
        final container = ProviderContainer(
          overrides: [settingsServiceProvider.overrideWithValue(settings)],
        );
        addTearDown(container.dispose);
        final recents = container.read(acpRecentSessionsServiceProvider);
        final store = container.read(hostSetupChecklistStoreProvider);
        await settings.preload();
        await recents.record(ref(1, 'before'));
        expect(
          (await store.load())[1]?.done,
          contains(HostSetupStep.agentSignIn),
        );

        // Import writes behind the active service's cache and invalidates its
        // generation. The same numeric host ID can now be a different host.
        final imported = SettingsService(database);
        await imported.delete(SettingKeys.hostSetupChecklist);
        await imported.delete(SettingKeys.acpRecentSessions);
        container.invalidate(settingsGenerationProvider);
        await container.pump();
        expect(container.read(acpRecentSessionsServiceProvider), same(recents));
        expect(await store.load(), isEmpty);
        await recents.record(ref(1, 'after'));
        expect(
          (await store.load())[1]?.done,
          contains(HostSetupStep.agentSignIn),
        );
        expect((await recents.list()).single.acpSessionId, 'after');
      },
    );

    test('checklist write failures do not lose recents or block deletion and can retry', () async {
      final store = _FailingChecklist(settings);
      final container = ProviderContainer(
        overrides: [
          settingsServiceProvider.overrideWithValue(settings),
          hostSetupChecklistStoreProvider.overrideWithValue(store),
        ],
      );
      addTearDown(container.dispose);
      final recents = container.read(acpRecentSessionsServiceProvider);
      final first = ref(1, 'first');
      await recents.record(first);
      expect((await recents.list()).single.key, first.key);
      await recents.remove(first.key);
      expect(await recents.list(), isEmpty);
      expect(store.attempts, 2);
      store.unavailable = false;
      await recents.record(ref(1, 'second'));
      expect(store.attempts, 3);
      expect(
        (await store.load())[1]?.done,
        contains(HostSetupStep.agentSignIn),
      );
      expect((await recents.list()).single.acpSessionId, 'second');
    });

    test('bounds the retained list', () async {
      for (var i = 1; i <= 5; i++) {
        await service.record(ref(i, 's$i'));
      }
      final list = await service.list();
      expect(list, hasLength(3));
      expect(list.map((r) => r.acpSessionId), ['s5', 's4', 's3']);
    });

    test('serializes overlapping mutations without dropping writes', () async {
      await Future.wait([
        service.record(ref(1, 's1')),
        service.record(ref(2, 's2')),
        service.record(ref(3, 's3')),
      ]);
      final list = await service.list();
      expect(list.map((r) => r.acpSessionId).toSet(), {'s1', 's2', 's3'});
    });

    test('remove deletes a single reference', () async {
      await service.record(ref(1, 's1'));
      await service.record(ref(2, 's2'));
      await service.remove(
        AcpSessionKey.of(
          hostId: 1,
          providerId: 'copilot',
          bridgeId: 'bridge-1',
          acpSessionId: 's1',
        ),
      );
      final list = await service.list();
      expect(list.map((r) => r.acpSessionId), ['s2']);
    });

    group('malformed storage', () {
      test('returns empty list for invalid JSON', () async {
        await settings.setString(SettingKeys.acpRecentSessions, '{bad');
        expect(await service.list(), isEmpty);
      });

      test('skips malformed entries but keeps valid ones', () async {
        await settings.setString(
          SettingKeys.acpRecentSessions,
          '[{"hostId":1},{"hostId":2,"providerId":"copilot",'
          '"bridgeId":"b","acpSessionId":"s",'
          '"createdAt":"2024-01-01T00:00:00Z"}]',
        );
        final list = await service.list();
        expect(list, hasLength(1));
        expect(list.single.hostId, 2);
      });
    });

    group('workspace choices', () {
      test('round-trips MCP server ids and additional directories', () async {
        await service.record(
          AcpRecentSessionRef(
            hostId: 1,
            providerId: 'copilot',
            bridgeId: 'bridge-1',
            acpSessionId: 's1',
            cwd: '/repo',
            mcpServerIds: const ['mcp-a', 'mcp-b', 'mcp-a', ''],
            additionalDirectories: const ['/shared', '/docs', '/shared'],
            createdAt: DateTime.utc(2024),
            lastActivityAt: DateTime.utc(2024),
          ),
        );
        final restored = (await service.list()).single;
        expect(restored.mcpServerIds, ['mcp-a', 'mcp-b']);
        expect(restored.additionalDirectories, ['/shared', '/docs']);
        expect(restored.workspace.mcpServerIds, ['mcp-a', 'mcp-b']);
        expect(restored.workspace.additionalDirectories, ['/shared', '/docs']);
      });

      test(
        'keeps an explicit empty server choice distinct from legacy',
        () async {
          await service.record(
            AcpRecentSessionRef(
              hostId: 1,
              providerId: 'copilot',
              bridgeId: 'bridge-1',
              acpSessionId: 's1',
              mcpServerIds: const <String>[],
              createdAt: DateTime.utc(2024),
              lastActivityAt: DateTime.utc(2024),
            ),
          );
          await service.record(ref(2, 's2'));
          final list = await service.list();
          final explicit = list.firstWhere((r) => r.acpSessionId == 's1');
          final legacy = list.firstWhere((r) => r.acpSessionId == 's2');
          expect(explicit.mcpServerIds, isEmpty);
          expect(legacy.mcpServerIds, isNull);
          expect(legacy.additionalDirectories, isEmpty);
        },
      );

      test('drops overlong directories instead of truncating them', () async {
        final overlong = '/${'a' * kAcpRecentCwdMaxCharacters}';
        await service.record(
          AcpRecentSessionRef(
            hostId: 1,
            providerId: 'copilot',
            bridgeId: 'bridge-1',
            acpSessionId: 's1',
            additionalDirectories: [overlong, '/ok'],
            createdAt: DateTime.utc(2024),
            lastActivityAt: DateTime.utc(2024),
          ),
        );
        expect((await service.list()).single.additionalDirectories, ['/ok']);
      });

      test('ignores malformed workspace fields on older entries', () async {
        await settings.setString(
          SettingKeys.acpRecentSessions,
          '[{"hostId":2,"providerId":"copilot","bridgeId":"b",'
          '"acpSessionId":"s","createdAt":"2024-01-01T00:00:00Z",'
          '"mcpServerIds":"oops","additionalDirectories":[1,"/x"]}]',
        );
        final restored = (await service.list()).single;
        expect(restored.mcpServerIds, isEmpty);
        expect(restored.additionalDirectories, ['/x']);
      });
    });

    group('last selected', () {
      test('persists and clears the last selected key', () async {
        final key = AcpSessionKey.of(
          hostId: 4,
          providerId: 'copilot',
          bridgeId: 'bridge-4',
          acpSessionId: 's4',
        );
        await service.setLastSelected(key);
        expect(await service.getLastSelected(), key);
        await service.setLastSelected(null);
        expect(await service.getLastSelected(), isNull);
      });

      test('returns null for malformed last-selected storage', () async {
        await settings.setString(
          SettingKeys.acpLastSelectedSession,
          'not json',
        );
        expect(await service.getLastSelected(), isNull);
      });
    });
  });
}
