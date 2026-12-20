// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_provider_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/models/acp_resumable_sessions.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/widgets/acp_new_session_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_session_workspace_section.dart';
import 'package:monkeyssh/presentation/widgets/ai_session_picker.dart';

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';
import '../support/memory_settings_service.dart';

void main() {
  group('AcpResumableSessionPickerConfig archive filter', () {
    final key = fakeAcpKey();
    final session = fakeAcpSession(
      key: key,
      cwd: '/repo',
      capabilities: const AcpAgentCapabilities(
        session: AcpSessionCapabilities(list: true, archive: true),
      ),
    );

    test(
      'maps archived flag onto ToolSessionInfo and forwards archive filter',
      () async {
        final manager = FakeAcpSessionManager(sessions: [session])
          ..storedSessions = const [
            AcpSessionInfo(
              sessionId: 'active-1',
              cwd: '/repo',
              title: 'Active work',
              archived: false,
            ),
            AcpSessionInfo(
              sessionId: 'archived-1',
              cwd: '/repo',
              title: 'Old work',
              archived: true,
            ),
            AcpSessionInfo(sessionId: 'unspecified-1', cwd: '/repo'),
          ];
        addTearDown(manager.dispose);

        final config = AcpResumableSessionPickerConfig.resolve(
          toolName: 'Claude Code',
          manager: manager,
          acpSession: session,
          workingDirectory: '/repo',
        );
        final result = await config
            .loadSessionsWithArchiveFilter!(10, AcpSessionArchiveFilter.include)
            .single;

        expect(manager.storedSessionArchiveFilters, [
          AcpSessionArchiveFilter.include,
        ]);
        final byId = {for (final s in result.sessions) s.sessionId: s};
        expect(byId['active-1']!.archived, isFalse);
        expect(byId['archived-1']!.archived, isTrue);
        expect(byId['unspecified-1']!.archived, isFalse);
      },
    );

    test(
      'falls back to filesystem discovery on exclude, but never on include or '
      'only',
      () async {
        final manager = FakeAcpSessionManager(sessions: [session])
          ..storedSessions = const [];
        addTearDown(manager.dispose);

        for (final filter in const [
          AcpSessionArchiveFilter.only,
          AcpSessionArchiveFilter.include,
        ]) {
          var fellBack = false;
          final config = AcpResumableSessionPickerConfig.resolve(
            toolName: 'Claude Code',
            manager: manager,
            acpSession: session,
            discoverFallback: (_) {
              fellBack = true;
              return Stream.value(
                DiscoveredSessionsResult(
                  sessions: const [
                    ToolSessionInfo(
                      toolName: 'Claude Code',
                      sessionId: 'disk-only',
                    ),
                  ],
                  attemptedTools: const ['Claude Code'],
                ),
              );
            },
          );
          final result =
              await config.loadSessionsWithArchiveFilter!(10, filter).single;

          expect(fellBack, isFalse, reason: 'filter=$filter');
          expect(result.sessions, isEmpty);
        }

        // Active (exclude) filter still falls back when session/list is empty.
        var excludeFellBack = false;
        final excludeConfig = AcpResumableSessionPickerConfig.resolve(
          toolName: 'Claude Code',
          manager: manager,
          acpSession: session,
          discoverFallback: (_) {
            excludeFellBack = true;
            return Stream.value(
              DiscoveredSessionsResult(
                sessions: const [
                  ToolSessionInfo(
                    toolName: 'Claude Code',
                    sessionId: 'disk-only',
                  ),
                ],
                attemptedTools: const ['Claude Code'],
              ),
            );
          },
        );
        final excludeResult = await excludeConfig
            .loadSessionsWithArchiveFilter!(10, AcpSessionArchiveFilter.exclude)
            .single;

        expect(excludeFellBack, isTrue);
        expect(excludeResult.sessions.single.sessionId, 'disk-only');
      },
    );
  });

  group('AiSessionPickerSheet archive controls', () {
    Widget wrapSheet(Widget sheet) => MaterialApp(home: Scaffold(body: sheet));

    testWidgets(
      'hides filter, badge, and archive actions when supportsArchive is false',
      (tester) async {
        await tester.pumpWidget(
          wrapSheet(
            AiSessionPickerSheet(
              toolName: 'Claude Code',
              loadSessions: (_) => Stream.value(
                DiscoveredSessionsResult(
                  sessions: const [
                    ToolSessionInfo(
                      toolName: 'Claude Code',
                      sessionId: 's-1',
                      summary: 'Regular session',
                      archived: true,
                    ),
                  ],
                  attemptedTools: const ['Claude Code'],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(
            const ValueKey<String>('ai-session-picker-archive-filter'),
          ),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('ai-session-archived-badge-s-1')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('ai-session-archive-action-s-1')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'switches Active/All/Archived filters, toggles archive state, and '
      'surfaces errors cleanly',
      (tester) async {
        final archivedIds = <String>{'s-archived'};
        final filtersRequested = <AcpSessionArchiveFilter>[];
        final archiveCalls = <String>[];
        final unarchiveCalls = <String>[];
        AcpSessionError? nextArchiveError;

        List<ToolSessionInfo> sessionsFor(AcpSessionArchiveFilter filter) {
          final all = [
            ToolSessionInfo(
              toolName: 'Claude Code',
              sessionId: 's-current',
              summary: 'Current open session',
              archived: archivedIds.contains('s-current'),
            ),
            ToolSessionInfo(
              toolName: 'Claude Code',
              sessionId: 's-active',
              summary: 'Active session',
              archived: archivedIds.contains('s-active'),
            ),
            ToolSessionInfo(
              toolName: 'Claude Code',
              sessionId: 's-archived',
              summary: 'Archived session',
              archived: archivedIds.contains('s-archived'),
            ),
          ];
          return switch (filter) {
            AcpSessionArchiveFilter.exclude => [
              for (final s in all)
                if (!s.archived) s,
            ],
            AcpSessionArchiveFilter.include => all,
            AcpSessionArchiveFilter.only => [
              for (final s in all)
                if (s.archived) s,
            ],
          };
        }

        await tester.pumpWidget(
          wrapSheet(
            AiSessionPickerSheet(
              toolName: 'Claude Code',
              currentSessionId: 's-current',
              supportsArchive: true,
              loadSessions: (_) => const Stream.empty(),
              loadSessionsWithArchiveFilter: (_, filter) {
                filtersRequested.add(filter);
                return Stream.value(
                  DiscoveredSessionsResult(
                    sessions: sessionsFor(filter),
                    attemptedTools: const ['Claude Code'],
                  ),
                );
              },
              onArchiveSession: (session) async {
                archiveCalls.add(session.sessionId);
                if (nextArchiveError != null) {
                  final err = nextArchiveError;
                  nextArchiveError = null;
                  return err;
                }
                archivedIds.add(session.sessionId);
                return null;
              },
              onUnarchiveSession: (session) async {
                unarchiveCalls.add(session.sessionId);
                archivedIds.remove(session.sessionId);
                return null;
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Defaults to Active (exclude).
        expect(filtersRequested, [AcpSessionArchiveFilter.exclude]);
        expect(find.text('Active session'), findsOneWidget);
        expect(find.text('Archived session'), findsNothing);
        // Current session does not get an inline archive button.
        expect(
          find.byKey(
            const ValueKey<String>('ai-session-archive-action-s-current'),
          ),
          findsNothing,
        );
        expect(findTooltip('Archive session'), findsOneWidget);

        // Archive failure surfaces error notice without closing the sheet.
        nextArchiveError = const AcpSessionError(
          kind: AcpSessionErrorKind.protocol,
          message: 'This session is no longer available.',
        );
        await tester.tap(
          find.byKey(
            const ValueKey<String>('ai-session-archive-action-s-active'),
          ),
        );
        await tester.pumpAndSettle();
        expect(archiveCalls, ['s-active']);
        expect(
          find.text('This session is no longer available.'),
          findsOneWidget,
        );

        // Dismiss error, then archive succeeds and refreshes the Active list.
        await tester.tap(findTooltip('Dismiss error'));
        await tester.pumpAndSettle();
        expect(find.text('This session is no longer available.'), findsNothing);

        await tester.tap(
          find.byKey(
            const ValueKey<String>('ai-session-archive-action-s-active'),
          ),
        );
        await tester.pumpAndSettle();
        expect(archiveCalls, ['s-active', 's-active']);
        expect(find.text('Active session'), findsNothing);

        // Switch to All -> shows Archived badge for archived sessions.
        await tester.tap(find.text('All'));
        await tester.pumpAndSettle();
        expect(filtersRequested.last, AcpSessionArchiveFilter.include);
        expect(
          find.byKey(
            const ValueKey<String>('ai-session-archived-badge-s-archived'),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(
            const ValueKey<String>('ai-session-archived-badge-s-active'),
          ),
          findsOneWidget,
        );

        // Switch to Archived and unarchive s-archived.
        await tester.tap(
          find.descendant(
            of: find.byKey(
              const ValueKey<String>('ai-session-picker-archive-filter'),
            ),
            matching: find.text('Archived'),
          ),
        );
        await tester.pumpAndSettle();
        expect(filtersRequested.last, AcpSessionArchiveFilter.only);
        expect(find.text('Archived session'), findsOneWidget);

        await tester.tap(
          find.byKey(
            const ValueKey<String>('ai-session-archive-action-s-archived'),
          ),
        );
        await tester.pumpAndSettle();
        expect(unarchiveCalls, ['s-archived']);
        expect(find.text('Archived session'), findsNothing);
      },
    );

    testWidgets(
      'disables row selection and long-press during archive mutation and '
      'post-success refresh, and guards archive taps during row shift',
      (tester) async {
        final archiveGate = Completer<AcpSessionError?>();
        final refreshController = StreamController<DiscoveredSessionsResult>();
        addTearDown(() => unawaited(refreshController.close()));
        var loadCount = 0;
        final archiveCalls = <String>[];
        final longPressed = <String>[];
        ToolSessionInfo? picked;

        final initialRows = [
          const ToolSessionInfo(
            toolName: 'Claude Code',
            sessionId: 's-1',
            summary: 'First session',
          ),
          const ToolSessionInfo(
            toolName: 'Claude Code',
            sessionId: 's-2',
            summary: 'Second session',
          ),
        ];

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async {
                    picked = await showModalBottomSheet<ToolSessionInfo>(
                      context: context,
                      isScrollControlled: true,
                      builder: (_) => AiSessionPickerSheet(
                        toolName: 'Claude Code',
                        supportsArchive: true,
                        loadSessions: (_) => const Stream.empty(),
                        loadSessionsWithArchiveFilter: (_, _) {
                          loadCount++;
                          if (loadCount == 1) {
                            return Stream.value(
                              DiscoveredSessionsResult(
                                sessions: initialRows,
                                attemptedTools: const ['Claude Code'],
                              ),
                            );
                          }
                          if (loadCount == 2) {
                            return refreshController.stream;
                          }
                          return Stream.value(
                            DiscoveredSessionsResult(
                              sessions: const <ToolSessionInfo>[],
                              attemptedTools: const ['Claude Code'],
                            ),
                          );
                        },
                        onArchiveSession: (session) {
                          archiveCalls.add(session.sessionId);
                          return archiveGate.future;
                        },
                        onSessionLongPress: (session) =>
                            longPressed.add(session.sessionId),
                      ),
                    );
                  },
                  child: const Text('Open picker'),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Open picker'));
        await tester.pumpAndSettle();

        // Start archiving s-1; RPC stays pending.
        await tester.tap(
          find.byKey(const ValueKey<String>('ai-session-archive-action-s-1')),
        );
        await tester.pump();
        expect(archiveCalls, ['s-1']);

        // Tapping and long-pressing s-1 while pending must be ignored.
        await tester.tap(find.text('First session'));
        await tester.pump();
        await tester.longPress(find.text('First session'));
        await tester.pump();
        expect(picked, isNull);
        expect(longPressed, isEmpty);
        expect(find.text('First session'), findsOneWidget);

        // RPC completes -> s-1 is pruned immediately under Active filter and
        // s-2 shifts up under the shift guard so an immediate archive tap on
        // s-2 is ignored.
        archiveGate.complete(null);
        await tester.pump();
        expect(find.text('First session'), findsNothing);
        expect(find.text('Second session'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('ai-session-archive-action-s-2')),
        );
        await tester.pump();
        expect(archiveCalls, ['s-1']);

        // Complete the follow-up refresh stream and wait for the shift guard.
        refreshController.add(
          DiscoveredSessionsResult(
            sessions: [initialRows[1]],
            attemptedTools: const ['Claude Code'],
          ),
        );
        await refreshController.close();
        await tester.pump();

        // Once the shift guard expires, archiving s-2 works normally.
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(
          find.byKey(const ValueKey<String>('ai-session-archive-action-s-2')),
        );
        await tester.pump();
        expect(archiveCalls, ['s-1', 's-2']);
      },
    );

    testWidgets('updates row optimistically in All view when follow-up refresh fails '
        'and clears cached open status for archived rows', (tester) async {
      final archiveGate = Completer<AcpSessionError?>();
      final refreshController = StreamController<DiscoveredSessionsResult>();
      addTearDown(() => unawaited(refreshController.close()));
      var allLoadCount = 0;
      ToolSessionInfo? picked;

      const row = ToolSessionInfo(
        toolName: 'Claude Code',
        sessionId: 's-open',
        summary: 'Open session',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  picked = await showModalBottomSheet<ToolSessionInfo>(
                    context: context,
                    isScrollControlled: true,
                    builder: (_) => AiSessionPickerSheet(
                      toolName: 'Claude Code',
                      supportsArchive: true,
                      querySessionStatus: (_) async => AcpSessionStatus.open,
                      loadSessions: (_) => const Stream.empty(),
                      loadSessionsWithArchiveFilter: (_, filter) {
                        if (filter != AcpSessionArchiveFilter.include) {
                          return Stream.value(
                            DiscoveredSessionsResult(
                              sessions: const [row],
                              attemptedTools: const ['Claude Code'],
                            ),
                          );
                        }
                        allLoadCount++;
                        if (allLoadCount == 1) {
                          return Stream.value(
                            DiscoveredSessionsResult(
                              sessions: const [row],
                              attemptedTools: const ['Claude Code'],
                            ),
                          );
                        }
                        return refreshController.stream;
                      },
                      onArchiveSession: (_) => archiveGate.future,
                      onUnarchiveSession: (_) async => null,
                    ),
                  );
                },
                child: const Text('Open picker'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Open picker'));
      await tester.pumpAndSettle();

      // Switch to All view; s-open shows open status before archiving.
      final semantics = tester.ensureSemantics();
      await tester.tap(find.text('All'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('ai-session-archived-badge-s-open')),
        findsNothing,
      );
      expect(
        find.bySemanticsLabel(RegExp('Open session.*open')),
        findsOneWidget,
      );

      // Start archiving; RPC completes while refresh stays pending.
      await tester.tap(
        find.byKey(const ValueKey<String>('ai-session-archive-action-s-open')),
      );
      await tester.pump();
      archiveGate.complete(null);
      await tester.pump();

      // Row immediately reflects archived: true (badge shown) and remains
      // non-interactive until refresh settles.
      expect(
        find.byKey(const ValueKey<String>('ai-session-archived-badge-s-open')),
        findsOneWidget,
      );
      await tester.tap(find.text('Open session'));
      await tester.pump();
      expect(picked, isNull);

      // Follow-up refresh errors -> row retains confirmed archived: true
      // state, clears cached open status, and returns archived: true if picked.
      refreshController.addError(StateError('network lost'));
      await refreshController.close();
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('ai-session-archived-badge-s-open')),
        findsOneWidget,
      );
      expect(find.bySemanticsLabel(RegExp('Open session.*open')), findsNothing);
      expect(findTooltip('Unarchive session'), findsOneWidget);
      await tester.tap(find.text('Open session'));
      await tester.pumpAndSettle();
      expect(picked?.archived, isTrue);
      semantics.dispose();
    });

    testWidgets(
      'rapid archive filter switching ignores stale loads across async cancel',
      (tester) async {
        final cancelGate = Completer<void>();
        final controllers =
            <
              AcpSessionArchiveFilter,
              StreamController<DiscoveredSessionsResult>
            >{};
        final requestedFilters = <AcpSessionArchiveFilter>[];

        Stream<DiscoveredSessionsResult> loadFor(
          int _,
          AcpSessionArchiveFilter filter,
        ) {
          requestedFilters.add(filter);
          final streamController = StreamController<DiscoveredSessionsResult>(
            onCancel: filter == AcpSessionArchiveFilter.exclude
                ? () => cancelGate.future
                : null,
          );
          addTearDown(() => unawaited(streamController.close()));
          controllers[filter] = streamController;
          return streamController.stream;
        }

        await tester.pumpWidget(
          wrapSheet(
            AiSessionPickerSheet(
              toolName: 'Claude Code',
              supportsArchive: true,
              loadSessions: (_) => const Stream.empty(),
              loadSessionsWithArchiveFilter: loadFor,
            ),
          ),
        );
        await tester.pump();
        expect(requestedFilters, [AcpSessionArchiveFilter.exclude]);

        // Rapidly switch Active -> All -> Archived while the first cancel is
        // still awaiting.
        final filterFinder = find.byKey(
          const ValueKey<String>('ai-session-picker-archive-filter'),
        );
        await tester.tap(
          find.descendant(of: filterFinder, matching: find.text('All')),
        );
        await tester.pump();
        await tester.tap(
          find.descendant(of: filterFinder, matching: find.text('Archived')),
        );
        await tester.pump();

        // Release the stalled cancel from the initial Active load.
        cancelGate.complete();
        await tester.pump();

        // The stale All load must not have subscribed; only Archived runs now.
        expect(requestedFilters, [
          AcpSessionArchiveFilter.exclude,
          AcpSessionArchiveFilter.only,
        ]);

        // Emit the final Archived result and verify it renders cleanly.
        final archivedController = controllers[AcpSessionArchiveFilter.only]!
          ..add(
            DiscoveredSessionsResult(
              sessions: const [
                ToolSessionInfo(
                  toolName: 'Claude Code',
                  sessionId: 'arch-1',
                  summary: 'Final archived item',
                  archived: true,
                ),
              ],
              attemptedTools: const ['Claude Code'],
            ),
          );
        unawaited(archivedController.close());
        await tester.pumpAndSettle();

        expect(find.text('Final archived item'), findsOneWidget);
      },
    );
  });

  group('AcpSessionWorkspaceSection systemPromptMode', () {
    Widget wrapSection(Widget child) => MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: child,
        ),
      ),
    );

    testWidgets(
      'hides Append/Replace selector when agent does not support override',
      (tester) async {
        final controller = AcpSessionWorkspaceController(
          loadServers: () async => const [],
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          wrapSection(AcpSessionWorkspaceSection(controller: controller)),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('acp-workspace-system-prompt-mode')),
          findsNothing,
        );
        expect(controller.systemPromptMode, AcpSystemPromptMode.append);
        expect(controller.options.systemPromptMode, isNull);
      },
    );

    testWidgets('shows Append/Replace selector when override is supported, restores '
        'saved mode, and forwards Replace mode', (tester) async {
      final controller = AcpSessionWorkspaceController(
        loadServers: () async => const [],
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        wrapSection(
          AcpSessionWorkspaceSection(
            controller: controller,
            supportsSystemPromptOverride: true,
            loadInstructionsEntry: () async => const AcpWorkspaceInstructions(
              text: 'Always reply in haiku.',
              mode: AcpSystemPromptMode.override,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('acp-workspace-system-prompt-mode')),
        findsOneWidget,
      );
      expect(controller.systemPromptMode, AcpSystemPromptMode.append);
      expect(
        find.byKey(const ValueKey('acp-workspace-system-prompt-override-note')),
        findsNothing,
      );

      // Load saved instructions entry -> restores both text and override mode.
      await tester.tap(findTooltip('Load saved instructions'));
      await tester.pumpAndSettle();
      expect(controller.instructions.text, 'Always reply in haiku.');
      expect(controller.systemPromptMode, AcpSystemPromptMode.override);
      expect(
        find.byKey(const ValueKey('acp-workspace-system-prompt-override-note')),
        findsOneWidget,
      );

      // Switching mode on loaded instructions marks them edited so the new
      // mode is persisted on launch.
      await tester.tap(find.text('Append'));
      await tester.pumpAndSettle();
      expect(controller.options.instructions, 'Always reply in haiku.');
      expect(controller.options.systemPromptMode, AcpSystemPromptMode.append);

      await tester.tap(find.text('Replace'));
      await tester.pumpAndSettle();
      expect(controller.options.instructions, 'Always reply in haiku.');
      expect(controller.options.systemPromptMode, AcpSystemPromptMode.override);
    });

    testWidgets(
      'loading empty saved instructions resets Replace mode visually to Append',
      (tester) async {
        final controller = AcpSessionWorkspaceController(
          loadServers: () async => const [],
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          wrapSection(
            AcpSessionWorkspaceSection(
              controller: controller,
              supportsSystemPromptOverride: true,
              loadInstructionsEntry: () async => null,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Select Replace before loading.
        await tester.tap(find.text('Replace'));
        await tester.pumpAndSettle();
        expect(controller.systemPromptMode, AcpSystemPromptMode.override);
        expect(
          find.byKey(
            const ValueKey('acp-workspace-system-prompt-override-note'),
          ),
          findsOneWidget,
        );

        // Load returns null -> resets to Append and notifies listeners so the
        // selector and override note update visually.
        await tester.tap(findTooltip('Load saved instructions'));
        await tester.pumpAndSettle();

        expect(controller.systemPromptMode, AcpSystemPromptMode.append);
        expect(controller.options.instructions, isNull);
        expect(
          find.byKey(
            const ValueKey('acp-workspace-system-prompt-override-note'),
          ),
          findsNothing,
        );
        expect(
          find.text('No instructions saved for this folder.'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'AcpNewSessionSheet gates Replace selector on agent capability and '
      'forwards systemPromptMode on start',
      (tester) async {
        final key = fakeAcpKey();
        const overrideCapabilities = AcpAgentCapabilities(
          session: AcpSessionCapabilities(
            systemPrompt: true,
            systemPromptOverride: true,
          ),
        );
        final manager = _WorkspaceInstructionsFakeManager(
          sessions: [
            fakeAcpSession(key: key, capabilities: overrideCapabilities),
          ],
          savedEntry: const AcpWorkspaceInstructions(text: 'Saved prompt'),
        )..startNewSessionResult = AcpSessionLaunchStarted(key);
        addTearDown(manager.dispose);

        final ssh = MockSshService();
        when(() => ssh.allSessions).thenReturn(const <SshSession>[]);
        when(() => ssh.getSessionsForHost(1)).thenReturn(const <SshSession>[]);
        when(() => ssh.getSession(1)).thenReturn(null);

        final launchPrefs = MockHostCliLaunchPreferencesService();
        when(() => launchPrefs.getPreferencesForHost(any()))
            .thenAnswer((_) async => const HostCliLaunchPreferences());

        final presetService = MockAgentLaunchPresetService();
        when(presetService.getAllPresets).thenAnswer((_) async => const {});

        final host = testHost(
          label: 'devbox',
          hostname: 'devbox.local',
          username: 'dev',
          remoteMuxBackend: 'monkeymux',
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              allHostsProvider.overrideWith((_) => Stream.value([host])),
              acpProvidersProvider.overrideWith(
                (_) => Stream.value(<AcpProvider>[
                  acpBuiltinProviders.firstWhere(
                    (p) => p.id == AcpBuiltinProviderIds.copilotCli,
                  ),
                ]),
              ),
              acpSessionManagerProvider.overrideWithValue(manager),
              settingsServiceProvider.overrideWithValue(
                MemorySettingsService(),
              ),
              sshServiceProvider.overrideWithValue(ssh),
              activeSessionsProvider.overrideWith(_FakeActiveSessions.new),
              hostCliLaunchPreferencesServiceProvider.overrideWithValue(
                launchPrefs,
              ),
              agentLaunchPresetServiceProvider.overrideWithValue(presetService),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => showAcpNewSessionSheet(
                      context,
                      initialHostId: 1,
                      initialProviderId: AcpBuiltinProviderIds.copilotCli,
                      initialWorkingDirectory: '/repo',
                    ),
                    child: const Text('Open sheet'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Open sheet'));
        await tester.pumpAndSettle();

        // Override mode selector is visible because the live session advertises
        // systemPromptOverride: true.
        final modeSelector = find.byKey(
          const ValueKey('acp-workspace-system-prompt-mode'),
        );
        await tester.ensureVisible(modeSelector);
        await tester.pumpAndSettle();
        expect(modeSelector, findsOneWidget);

        // Load saved instructions entry and switch from Append to Replace.
        await tester.tap(findTooltip('Load saved instructions'));
        await tester.pumpAndSettle();
        expect(manager.loadedInstructionPaths, [(1, '/repo')]);

        await tester.tap(find.text('Replace'));
        await tester.pumpAndSettle();

        await tester.tap(find.widgetWithText(FilledButton, 'Start session'));
        await tester.pumpAndSettle();

        final launchedWorkspace = manager.startWorkspaces.single!;
        expect(launchedWorkspace.instructions, 'Saved prompt');
        expect(
          launchedWorkspace.systemPromptMode,
          AcpSystemPromptMode.override,
        );
      },
    );

    testWidgets(
      'changing Append/Replace during an in-flight load ignores the stale '
      'saved entry and tracks explicit mode on untouched text',
      (tester) async {
        final loadGate = Completer<AcpWorkspaceInstructions?>();
        final controller = AcpSessionWorkspaceController(
          loadServers: () async => const [],
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          wrapSection(
            AcpSessionWorkspaceSection(
              controller: controller,
              supportsSystemPromptOverride: true,
              loadInstructionsEntry: () => loadGate.future,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Start loading saved instructions, then switch to Replace while the
        // host load is still awaiting.
        await tester.tap(findTooltip('Load saved instructions'));
        await tester.pump();
        await tester.tap(find.text('Replace'));
        await tester.pumpAndSettle();

        expect(controller.systemPromptMode, AcpSystemPromptMode.override);
        expect(controller.options.instructions, isNull);
        expect(
          controller.options.systemPromptMode,
          AcpSystemPromptMode.override,
        );

        // Stale load completes with append mode -> must not overwrite Replace.
        loadGate.complete(
          const AcpWorkspaceInstructions(text: 'Stale saved text'),
        );
        await tester.pumpAndSettle();

        expect(controller.systemPromptMode, AcpSystemPromptMode.override);
        expect(controller.instructions.text, isEmpty);
        expect(
          controller.options.systemPromptMode,
          AcpSystemPromptMode.override,
        );
      },
    );

    testWidgets(
      'AcpNewSessionSheet syncs Append/Replace selector with saved override '
      'mode and lets untouched text switch explicitly to Append',
      (tester) async {
        final key = fakeAcpKey();
        const overrideCapabilities = AcpAgentCapabilities(
          session: AcpSessionCapabilities(
            systemPrompt: true,
            systemPromptOverride: true,
          ),
        );
        final manager = _WorkspaceInstructionsFakeManager(
          sessions: [
            fakeAcpSession(key: key, capabilities: overrideCapabilities),
          ],
          savedEntry: const AcpWorkspaceInstructions(
            text: 'Saved override prompt',
            mode: AcpSystemPromptMode.override,
          ),
        )..startNewSessionResult = AcpSessionLaunchStarted(key);
        addTearDown(manager.dispose);

        final ssh = MockSshService();
        when(() => ssh.allSessions).thenReturn(const <SshSession>[]);
        when(() => ssh.getSessionsForHost(1)).thenReturn(const <SshSession>[]);
        when(() => ssh.getSession(1)).thenReturn(null);

        final launchPrefs = MockHostCliLaunchPreferencesService();
        when(() => launchPrefs.getPreferencesForHost(any()))
            .thenAnswer((_) async => const HostCliLaunchPreferences());

        final presetService = MockAgentLaunchPresetService();
        when(presetService.getAllPresets).thenAnswer((_) async => const {});

        final host = testHost(
          label: 'devbox',
          hostname: 'devbox.local',
          username: 'dev',
          remoteMuxBackend: 'monkeymux',
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              allHostsProvider.overrideWith((_) => Stream.value([host])),
              acpProvidersProvider.overrideWith(
                (_) => Stream.value(<AcpProvider>[
                  acpBuiltinProviders.firstWhere(
                    (p) => p.id == AcpBuiltinProviderIds.copilotCli,
                  ),
                ]),
              ),
              acpSessionManagerProvider.overrideWithValue(manager),
              settingsServiceProvider.overrideWithValue(
                MemorySettingsService(),
              ),
              sshServiceProvider.overrideWithValue(ssh),
              activeSessionsProvider.overrideWith(_FakeActiveSessions.new),
              hostCliLaunchPreferencesServiceProvider.overrideWithValue(
                launchPrefs,
              ),
              agentLaunchPresetServiceProvider.overrideWithValue(presetService),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => showAcpNewSessionSheet(
                      context,
                      initialHostId: 1,
                      initialProviderId: AcpBuiltinProviderIds.copilotCli,
                      initialWorkingDirectory: '/repo',
                    ),
                    child: const Text('Open sheet'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Open sheet'));
        await tester.pumpAndSettle();

        // Selector automatically reflects the saved Replace mode without
        // tapping Load saved instructions.
        final overrideNote = find.byKey(
          const ValueKey('acp-workspace-system-prompt-override-note'),
        );
        await tester.ensureVisible(overrideNote);
        await tester.pumpAndSettle();
        expect(overrideNote, findsOneWidget);

        // Switching to Append without editing text explicitly sends Append.
        await tester.tap(find.text('Append'));
        await tester.pumpAndSettle();
        expect(overrideNote, findsNothing);

        await tester.tap(find.widgetWithText(FilledButton, 'Start session'));
        await tester.pumpAndSettle();

        final launchedWorkspace = manager.startWorkspaces.single!;
        expect(launchedWorkspace.instructions, isNull);
        expect(launchedWorkspace.systemPromptMode, AcpSystemPromptMode.append);
      },
    );

    testWidgets(
      'AcpNewSessionSheet resolves ~ saved override mode and shows inherited '
      'state when ~ cannot be resolved',
      (tester) async {
        final key = fakeAcpKey();
        const overrideCapabilities = AcpAgentCapabilities(
          session: AcpSessionCapabilities(
            systemPrompt: true,
            systemPromptOverride: true,
          ),
        );

        Future<void> pumpSheetWithManager(
          _WorkspaceInstructionsFakeManager manager,
        ) async {
          final ssh = MockSshService();
          when(() => ssh.allSessions).thenReturn(const <SshSession>[]);
          when(() => ssh.getSessionsForHost(1))
              .thenReturn(const <SshSession>[]);
          when(() => ssh.getSession(1)).thenReturn(null);

          final launchPrefs = MockHostCliLaunchPreferencesService();
          when(() => launchPrefs.getPreferencesForHost(any()))
              .thenAnswer((_) async => const HostCliLaunchPreferences());

          final presetService = MockAgentLaunchPresetService();
          when(presetService.getAllPresets).thenAnswer((_) async => const {});

          final host = testHost(
            label: 'devbox',
            hostname: 'devbox.local',
            username: 'dev',
            remoteMuxBackend: 'monkeymux',
          );

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                allHostsProvider.overrideWith((_) => Stream.value([host])),
                acpProvidersProvider.overrideWith(
                  (_) => Stream.value(<AcpProvider>[
                    acpBuiltinProviders.firstWhere(
                      (p) => p.id == AcpBuiltinProviderIds.copilotCli,
                    ),
                  ]),
                ),
                acpSessionManagerProvider.overrideWithValue(manager),
                settingsServiceProvider.overrideWithValue(
                  MemorySettingsService(),
                ),
                sshServiceProvider.overrideWithValue(ssh),
                activeSessionsProvider.overrideWith(_FakeActiveSessions.new),
                hostCliLaunchPreferencesServiceProvider.overrideWithValue(
                  launchPrefs,
                ),
                agentLaunchPresetServiceProvider.overrideWithValue(
                  presetService,
                ),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: Builder(
                    builder: (context) => TextButton(
                      onPressed: () => showAcpNewSessionSheet(
                        context,
                        initialHostId: 1,
                        initialProviderId: AcpBuiltinProviderIds.copilotCli,
                        initialWorkingDirectory: '~',
                      ),
                      child: const Text('Open sheet'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Open sheet'));
          await tester.pumpAndSettle();
        }

        // Case 1: ~ resolves to saved Replace instructions -> shows Replace.
        final resolvedManager = _WorkspaceInstructionsFakeManager(
          sessions: [
            fakeAcpSession(key: key, capabilities: overrideCapabilities),
          ],
          savedEntry: const AcpWorkspaceInstructions(
            text: 'Home override prompt',
            mode: AcpSystemPromptMode.override,
          ),
        );
        addTearDown(resolvedManager.dispose);
        await pumpSheetWithManager(resolvedManager);

        expect(resolvedManager.loadedInstructionPaths, [(1, '~')]);
        final overrideNote = find.byKey(
          const ValueKey('acp-workspace-system-prompt-override-note'),
        );
        await tester.ensureVisible(overrideNote);
        await tester.pumpAndSettle();
        expect(overrideNote, findsOneWidget);
        Navigator.of(tester.element(find.byType(AcpSessionWorkspaceSection)))
            .pop();
        await tester.pumpAndSettle();

        // Case 2: ~ fails to resolve -> selector shows unresolved/inherited
        // state rather than falsely claiming Append.
        final failedManager = _WorkspaceInstructionsFakeManager(
          sessions: [
            fakeAcpSession(key: key, capabilities: overrideCapabilities),
          ],
          failLoad: true,
        );
        addTearDown(failedManager.dispose);
        await pumpSheetWithManager(failedManager);

        final inheritedNote = find.byKey(
          const ValueKey('acp-workspace-system-prompt-inherited-note'),
        );
        await tester.ensureVisible(inheritedNote);
        await tester.pumpAndSettle();
        expect(inheritedNote, findsOneWidget);
        final segmented = tester.widget<SegmentedButton<AcpSystemPromptMode>>(
          find.byKey(const ValueKey('acp-workspace-system-prompt-mode')),
        );
        expect(segmented.selected, isEmpty);

        // Typing instructions switches the selector to Append and clears the
        // inherited note immediately.
        final instructionsField = find.byKey(
          const ValueKey('acp-workspace-instructions'),
        );
        await tester.ensureVisible(instructionsField);
        await tester.enterText(instructionsField, 'Always run tests.');
        await tester.pumpAndSettle();
        expect(inheritedNote, findsNothing);
        final updatedSegmented = tester
            .widget<SegmentedButton<AcpSystemPromptMode>>(
              find.byKey(const ValueKey('acp-workspace-system-prompt-mode')),
            );
        expect(updatedSegmented.selected, {AcpSystemPromptMode.append});
      },
    );
  });
}

class _FakeActiveSessions extends ActiveSessionsNotifier {
  @override
  Map<int, SshConnectionState> build() => <int, SshConnectionState>{};

  @override
  Future<SshConnectionResult> connect(
    int hostId, {
    SshConnectionCancellationToken? cancellationToken,
    bool forceNew = false,
    bool useHostThemeOverrides = true,
  }) async => const SshConnectionResult(success: true, connectionId: 1);
}

class _WorkspaceInstructionsFakeManager extends FakeAcpSessionManager {
  _WorkspaceInstructionsFakeManager({
    super.sessions,
    this.savedEntry,
    this.failLoad = false,
  });

  final AcpWorkspaceInstructions? savedEntry;
  final bool failLoad;
  final List<(int, String)> loadedInstructionPaths = [];

  @override
  Future<AcpWorkspaceInstructions?> loadWorkspaceInstructionsEntry(
    int hostId,
    String cwd,
  ) async {
    loadedInstructionPaths.add((hostId, cwd));
    if (failLoad) throw StateError('host offline');
    return savedEntry;
  }

  @override
  Future<AcpWorkspaceInstructions?> peekSavedWorkspaceInstructionsEntry(
    int hostId,
    String cwd,
  ) async => cwd.startsWith('/') ? savedEntry : null;
}
