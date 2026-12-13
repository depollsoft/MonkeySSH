// ignore_for_file: public_member_api_docs

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_worktree.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/agent_worktree_launcher.dart';
import 'package:monkeyssh/domain/services/agent_worktree_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/terminal/terminal_agent_worktree_launch.dart';

import '../support/fake_agent_worktree.dart';

class _MockSshClient extends Mock implements SSHClient {}

SshSession _session({String version = 'SSH-2.0-OpenSSH_9.6'}) {
  final client = _MockSshClient();
  when(() => client.remoteVersion).thenReturn(version);
  return SshSession(
    connectionId: 3,
    hostId: 5,
    client: client,
    config: const SshConnectionConfig(
      hostname: 'example.com',
      port: 22,
      username: 'dev',
    ),
  );
}

const _preset = AgentLaunchPreset(
  tool: AgentLaunchTool.codex,
  workingDirectory: '~/src/app/pkg',
  tmuxSessionName: 'agents',
  worktree: AgentWorktreeLaunchOptions(),
);

/// Registers tests from terminal_agent_worktree_launch_test.dart.
void registerWidgetTerminalAgentWorktreeLaunchTests() {
  group('terminal_agent_worktree_launch', () {
    late FakeAgentWorktreeService service;
    late MemoryAgentWorktreeRegistry registry;

    Future<TerminalAgentWorktreeLaunch?> prepare(
      WidgetTester tester, {
      AgentLaunchPreset preset = _preset,
      SshSession? session,
      Future<bool> Function()? sessionExists,
      ValueChanged<bool>? onCreatingWorktree,
    }) async {
      TerminalAgentWorktreeLaunch? launch;
      final launcher = AgentWorktreeLauncher(
        service: service,
        registry: registry,
        wait: (_) async {},
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            agentWorktreeLauncherProvider.overrideWithValue(launcher),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) => TextButton(
                  onPressed: () async {
                    launch = await prepareTerminalAgentWorktreeLaunch(
                      context: context,
                      ref: ref,
                      session: session ?? _session(),
                      preset: preset,
                      sessionExists: sessionExists,
                      onCreatingWorktree: onCreatingWorktree,
                    );
                  },
                  child: const Text('launch'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('launch'));
      await tester.pumpAndSettle();
      return launch;
    }

    setUp(() {
      service = FakeAgentWorktreeService(
        startDirectory: '/srv/app.worktrees/agent/pkg',
      );
      registry = MemoryAgentWorktreeRegistry();
    });

    testWidgets('presets without a worktree launch unchanged', (tester) async {
      const plain = AgentLaunchPreset(
        tool: AgentLaunchTool.codex,
        workingDirectory: '~/src/app',
      );

      final launch = await prepare(tester, preset: plain);

      expect(launch?.preset, same(plain));
      expect(launch?.worktree, isNull);
      expect(launch?.attachOnly, isFalse);
      expect(service.created, isEmpty);
    });

    testWidgets(
      'attaching to a running session reuses its windows and creates nothing',
      (tester) async {
        final launch = await prepare(tester, sessionExists: () async => true);

        expect(launch?.preset, same(_preset));
        expect(launch?.worktree, isNull);
        // If the session ends before the command runs, it must not be
        // created again in the shared checkout.
        expect(launch?.attachOnly, isTrue);
        expect(service.created, isEmpty);
      },
    );

    testWidgets('creates the worktree and launches the agent inside it', (
      tester,
    ) async {
      final launch = await prepare(tester, sessionExists: () async => false);

      expect(launch!.preset.workingDirectory, '/srv/app.worktrees/agent/pkg');
      expect(launch.attachOnly, isFalse);
      expect(launch.preset.launchesInNewWorktree, isFalse);
      expect(launch.preset.tmuxSessionName, 'agents');
      expect(service.created, hasLength(1));
      expect(registry.records, service.created);
    });

    testWidgets('says it is creating the worktree until git is done', (
      tester,
    ) async {
      final creating = <bool>[];

      await prepare(
        tester,
        sessionExists: () async => false,
        onCreatingWorktree: creating.add,
      );

      expect(creating.first, isTrue);
      expect(creating.last, isFalse);
      expect(service.created, hasLength(1));
    });

    testWidgets('clears the creating state when the worktree fails', (
      tester,
    ) async {
      service.addError = const AgentWorktreeException(
        AgentWorktreeErrorKind.addFailed,
      );
      final creating = <bool>[];

      await prepare(tester, onCreatingWorktree: creating.add);

      expect(creating.first, isTrue);
      expect(creating.last, isFalse);
      expect(find.textContaining('Agent not started:'), findsOneWidget);
    });

    testWidgets(
      'says nothing about a worktree when joining a running session',
      (tester) async {
        final creating = <bool>[];

        await prepare(
          tester,
          sessionExists: () async => true,
          onCreatingWorktree: creating.add,
        );

        expect(creating, isEmpty);
      },
    );

    testWidgets('the creating indicator names what is happening', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: Center(child: AgentWorktreeCreatingIndicator())),
        ),
      );

      expect(find.text('creating worktree…'), findsOneWidget);
      expect(find.bySemanticsLabel('Creating worktree'), findsOneWidget);
      semantics.dispose();
    });

    for (final (backend, target) in const [
      (RemoteMuxBackend.monkeyMux, 'workspace'),
      (null, 'session'), // Older presets with a name default to tmux.
    ]) {
      testWidgets('stops when it cannot tell whether the $target runs', (
        tester,
      ) async {
        final launch = await prepare(
          tester,
          preset: AgentLaunchPreset(
            tool: _preset.tool,
            workingDirectory: _preset.workingDirectory,
            tmuxSessionName: _preset.tmuxSessionName,
            worktree: _preset.worktree,
            remoteMuxBackend: backend,
          ),
          sessionExists: () async => throw StateError('probe failed'),
        );

        expect(launch, isNull);
        expect(service.created, isEmpty);
        expect(
          find.textContaining('could not check whether the $target is running'),
          findsOneWidget,
        );
      });
    }

    testWidgets('refuses a worktree preset without a session', (tester) async {
      final launch = await prepare(
        tester,
        preset: const AgentLaunchPreset(
          tool: AgentLaunchTool.codex,
          workingDirectory: '~/src/app',
          worktree: AgentWorktreeLaunchOptions(),
        ),
      );

      expect(launch, isNull);
      expect(service.created, isEmpty);
      expect(
        find.text('Agent not started: $agentWorktreeNeedsSessionMessage'),
        findsOneWidget,
      );
    });

    testWidgets('does not start the agent when the worktree fails', (
      tester,
    ) async {
      service.planError = const AgentWorktreeException(
        AgentWorktreeErrorKind.notRepository,
      );

      final launch = await prepare(tester);

      expect(launch, isNull);
      expect(
        find.text(
          'Agent not started: The repository folder is not a git repository.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('refuses Windows hosts with an explanation', (tester) async {
      final launch = await prepare(
        tester,
        session: _session(version: 'SSH-2.0-OpenSSH_for_Windows_9.5'),
      );

      expect(launch, isNull);
      expect(find.textContaining('macOS or Linux'), findsOneWidget);
      expect(service.created, isEmpty);
    });

    testWidgets('an abandoned launch rolls its worktree back once', (
      tester,
    ) async {
      final launch = await prepare(tester);

      launch!
        ..abandon()
        ..abandon()
        ..launched();
      await tester.pumpAndSettle();

      expect(service.removed, service.created);
      expect(registry.records, isEmpty);
    });

    testWidgets('a launch whose window runs in the worktree keeps it', (
      tester,
    ) async {
      final launch = await prepare(tester);

      launch!.launched(
        windowDirectories: () async => ['/srv/app.worktrees/agent/pkg'],
      );
      await tester.pumpAndSettle();

      expect(service.removed, isEmpty);
      expect(registry.records, hasLength(1));
    });
  });
}
