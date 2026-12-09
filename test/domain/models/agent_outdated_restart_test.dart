import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_background_work.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_outdated_restart.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/terminal_progress.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';

AcpSessionState _nativeSession({
  String providerId = AcpBuiltinProviderIds.copilotCli,
  String providerLabel = 'Copilot CLI',
  String bridgeId = '0123456789abcdef0123456789abcdef',
  String acpSessionId = 'sess-1',
  AcpConnectionStatus status = AcpConnectionStatus.ready,
  bool attached = true,
  AcpPromptStatus promptStatus = AcpPromptStatus.idle,
  String? runningVersion = '0.0.410',
  bool loadSession = true,
  bool resumeSession = false,
  AcpBackgroundWork backgroundWork = AcpBackgroundWork.none,
  Map<String, AcpChildActivity> childStates = const {},
  Map<String, AcpLiveTool> liveTools = const {},
  List<AcpPendingPermission> pendingPermissions = const [],
  MonkeyMuxAcpTransportState? transportState,
}) {
  final now = DateTime.utc(2026, 12, 8);
  return AcpSessionState(
    key: AcpSessionKey.of(
      hostId: 1,
      providerId: providerId,
      bridgeId: bridgeId,
      acpSessionId: acpSessionId,
    ),
    providerLabel: providerLabel,
    cwd: '/work',
    status: status,
    attached: attached,
    createdAt: now,
    lastActivityAt: now,
    promptStatus: promptStatus,
    backgroundWork: backgroundWork,
    childStates: childStates,
    liveTools: liveTools,
    pendingPermissions: pendingPermissions,
    transportState: transportState,
    initialization: AcpInitializeResult(
      protocolVersion: 1,
      agentCapabilities: AcpAgentCapabilities(
        loadSession: loadSession,
        session: AcpSessionCapabilities(resume: resumeSession),
      ),
      agentInfo: AcpImplementation(name: 'copilot', version: runningVersion),
    ),
  );
}

TmuxWindow _terminalWindow({
  String id = '@1',
  int index = 0,
  int panePid = 4242,
  AgentLaunchTool? agentTool = AgentLaunchTool.claudeCode,
  String? currentCommand = 'claude',
  String? activeAgentSessionId = '11111111-1111-4111-8111-111111111111',
  AgentSessionConfidence? activeAgentSessionConfidence,
  String? agentVersion = '2.1.50',
  bool? agentResumable = true,
  String? flags,
  int? idleSeconds = 30,
  TerminalProgramStatus? programStatus,
  bool programStatusReporter = false,
  TerminalProgress? terminalProgress,
  String? nativeAcpBridgeId,
  String? nativeAcpProviderId,
}) => TmuxWindow(
  index: index,
  id: id,
  panePid: panePid,
  name: 'claude',
  isActive: true,
  currentCommand: currentCommand,
  agentTool: agentTool,
  activeAgentSessionId: activeAgentSessionId,
  activeAgentSessionConfidence: activeAgentSessionConfidence,
  agentVersion: agentVersion,
  agentResumable: agentResumable,
  flags: flags,
  idleSeconds: idleSeconds,
  programStatus: programStatus,
  programStatusReporter: programStatusReporter,
  terminalProgress: terminalProgress,
  nativeAcpBridgeId: nativeAcpBridgeId,
  nativeAcpProviderId: nativeAcpProviderId,
);

void main() {
  group('isAgentVersionOutdated', () {
    test('compares semver, prereleases, and Muse revisions accurately', () {
      expect(
        isAgentVersionOutdated(
          runningVersion: '2.1.50',
          installedVersion: '2.1.55',
        ),
        isTrue,
      );
      expect(
        isAgentVersionOutdated(
          runningVersion: 'v1.0.0-beta.1',
          installedVersion: '1.0.0',
        ),
        isTrue,
      );
      expect(
        isAgentVersionOutdated(
          runningVersion: '0.2.1-R10',
          installedVersion: '0.2.1-R12',
        ),
        isTrue,
      );
      expect(
        isAgentVersionOutdated(
          runningVersion: '2.1.55',
          installedVersion: '2.1.55',
        ),
        isFalse,
      );
      expect(
        isAgentVersionOutdated(
          runningVersion: '2.2.0',
          installedVersion: '2.1.55',
        ),
        isFalse,
      );
      expect(
        isAgentVersionOutdated(
          runningVersion: 'dev',
          installedVersion: '2.1.55',
        ),
        isFalse,
      );
    });
  });

  group('runtime definition lookup', () {
    test('maps built-in ACP providers to standalone or shared CLI runtime', () {
      expect(
        agentAcpRuntimeDefinitionForProviderId(
          AcpBuiltinProviderIds.claudeAgent,
        )?.id,
        'acp:claude',
      );
      expect(
        agentAcpRuntimeDefinitionForProviderId(AcpBuiltinProviderIds.codex)?.id,
        'acp:codex',
      );
      expect(
        agentAcpRuntimeDefinitionForProviderId(AcpBuiltinProviderIds.copilotCli)
            ?.id,
        'cli:copilot',
      );
      expect(
        agentAcpRuntimeDefinitionForProviderId(AcpBuiltinProviderIds.openCode)
            ?.id,
        'cli:opencode',
      );
      expect(
        agentAcpRuntimeDefinitionForProviderId(kAcpAnyAgentProviderId),
        isNull,
      );
      expect(agentAcpRuntimeDefinitionForProviderId('custom:my-agent'), isNull);
      expect(
        agentCliRuntimeDefinitionForTool(AgentLaunchTool.claudeCode)?.id,
        'cli:claude',
      );
    });
  });

  group('evaluateNativeAcpOutdatedRestart', () {
    test('offers restart when idle, resumable, and outdated', () {
      final offer = evaluateNativeAcpOutdatedRestart(
        session: _nativeSession(),
        installedVersion: '0.0.415',
      );
      expect(offer, isNotNull);
      expect(offer!.agentLabel, 'Copilot CLI');
      expect(offer.runningVersion, '0.0.410');
      expect(offer.installedVersion, '0.0.415');
    });

    test('also accepts session.resume capability without loadSession', () {
      final offer = evaluateNativeAcpOutdatedRestart(
        session: _nativeSession(loadSession: false, resumeSession: true),
        installedVersion: '0.0.415',
      );
      expect(offer, isNotNull);
    });

    test('returns null when busy, queued, pending, shared, or read-only', () {
      expect(
        evaluateNativeAcpOutdatedRestart(
          session: _nativeSession(promptStatus: AcpPromptStatus.streaming),
          installedVersion: '0.0.415',
        ),
        isNull,
      );
      expect(
        evaluateNativeAcpOutdatedRestart(
          session: _nativeSession(),
          installedVersion: '0.0.415',
          hasQueuedPrompts: true,
        ),
        isNull,
      );
      expect(
        evaluateNativeAcpOutdatedRestart(
          session: _nativeSession(),
          installedVersion: '0.0.415',
          bridgeShared: true,
        ),
        isNull,
      );
      expect(
        evaluateNativeAcpOutdatedRestart(
          session: _nativeSession(
            childStates: const {
              'child-1': (
                status: 'running',
                title: 'Search',
                description: null,
                canCancel: true,
                stopping: false,
              ),
            },
          ),
          installedVersion: '0.0.415',
        ),
        isNull,
      );
      expect(
        evaluateNativeAcpOutdatedRestart(
          session: _nativeSession(
            attached: false,
            transportState: MonkeyMuxAcpTransportState(
              status: MonkeyMuxAcpTransportStatus.heldElsewhere,
              bridgeId: '0123456789abcdef0123456789abcdef',
              lastDeliveredSequence: 1,
              writer: MonkeyMuxAcpRemoteWriter(
                lastActiveAt: DateTime.utc(2026, 12, 8),
                leaseLost: false,
                label: 'iPad',
              ),
            ),
          ),
          installedVersion: '0.0.415',
        ),
        isNull,
      );
      expect(
        evaluateNativeAcpOutdatedRestart(
          session: _nativeSession(loadSession: false),
          installedVersion: '0.0.415',
        ),
        isNull,
      );
      expect(
        evaluateNativeAcpOutdatedRestart(
          session: _nativeSession(acpSessionId: ''),
          installedVersion: '0.0.415',
        ),
        isNull,
      );
    });
  });

  group('evaluateTerminalWindowOutdatedRestart', () {
    test('offers restart when idle, resumable, and outdated', () {
      final offer = evaluateTerminalWindowOutdatedRestart(
        window: _terminalWindow(),
        installedVersion: '2.1.55',
      );
      expect(offer, isNotNull);
      expect(offer!.agentLabel, 'Claude Code');
      expect(offer.runningVersion, '2.1.50');
      expect(offer.installedVersion, '2.1.55');
    });

    test('uses OSC 7501 programStatus when present', () {
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: _terminalWindow(
            idleSeconds: 1,
            programStatusReporter: true,
            programStatus: const TerminalProgramStatus(
              state: TerminalProgramState.done,
            ),
          ),
          installedVersion: '2.1.55',
        ),
        isNotNull,
      );
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: _terminalWindow(
            idleSeconds: 60,
            programStatusReporter: true,
            programStatus: const TerminalProgramStatus(
              state: TerminalProgramState.working,
            ),
          ),
          installedVersion: '2.1.55',
        ),
        isNull,
      );
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: _terminalWindow(
            idleSeconds: 60,
            programStatusReporter: true,
            programStatus: const TerminalProgramStatus(
              state: TerminalProgramState.blocked,
              kind: TerminalProgramBlockedKind.permission,
            ),
          ),
          installedVersion: '2.1.55',
        ),
        isNull,
      );
    });

    test('returns null when programStatusReporter has no reported status', () {
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: _terminalWindow(idleSeconds: 60, programStatusReporter: true),
          installedVersion: '2.1.55',
        ),
        isNull,
      );
    });

    test(
      'respects authoritative agentResumable false even with session id',
      () {
        expect(
          evaluateTerminalWindowOutdatedRestart(
            window: _terminalWindow(agentResumable: false),
            installedVersion: '2.1.55',
          ),
          isNull,
        );
      },
    );

    test('rejects low-confidence plain-tmux session matches before offering restart', () {
      final lowConfidenceCodex = _terminalWindow(
        agentTool: AgentLaunchTool.codex,
        currentCommand: 'codex',
        agentVersion: null,
        agentResumable: null,
        activeAgentSessionConfidence: AgentSessionConfidence.low,
      );
      expect(isTerminalWindowResumableForRestart(lowConfidenceCodex), isFalse);
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: lowConfidenceCodex,
          installedVersion: '0.118.0',
          fallbackRunningVersion: '0.117.0',
        ),
        isNull,
      );

      for (final confidence in const [
        AgentSessionConfidence.medium,
        AgentSessionConfidence.high,
      ]) {
        final trustedCodex = lowConfidenceCodex.copyWith(
          activeAgentSessionConfidence: confidence,
        );
        expect(isTerminalWindowResumableForRestart(trustedCodex), isTrue);
        expect(
          evaluateTerminalWindowOutdatedRestart(
            window: trustedCodex,
            installedVersion: '0.118.0',
            fallbackRunningVersion: '0.117.0',
          ),
          isNotNull,
        );
      }
    });

    test('supports fallbackRunningVersion when server omits agentVersion', () {
      final offer = evaluateTerminalWindowOutdatedRestart(
        window: _terminalWindow(agentVersion: null, agentResumable: null),
        installedVersion: '2.1.55',
        fallbackRunningVersion: '2.1.50',
      );
      expect(offer, isNotNull);
      expect(offer!.runningVersion, '2.1.50');
    });

    test('returns null while active, alerted, showing progress, or native', () {
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: _terminalWindow(idleSeconds: 5),
          installedVersion: '2.1.55',
        ),
        isNull,
      );
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: _terminalWindow(flags: '#'),
          installedVersion: '2.1.55',
        ),
        isNull,
      );
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: _terminalWindow(
            terminalProgress: const TerminalProgress(
              state: TerminalProgressState.indeterminate,
            ),
          ),
          installedVersion: '2.1.55',
        ),
        isNull,
      );
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: _terminalWindow(
            nativeAcpBridgeId: '0123456789abcdef0123456789abcdef',
            nativeAcpProviderId: AcpBuiltinProviderIds.claudeAgent,
          ),
          installedVersion: '2.1.55',
        ),
        isNull,
      );
    });

    test('requires confirmed live-agent identity and rejects shell panes retaining agent names or metadata', () {
      const shellKeepingAgentIdentity = TmuxWindow(
        index: 0,
        id: '@1',
        panePid: 4242,
        name: 'claude',
        isActive: true,
        currentCommand: 'zsh',
        paneTitle: 'Claude Code',
        agentTool: AgentLaunchTool.claudeCode,
        activeAgentSessionId: '11111111-1111-4111-8111-111111111111',
        activeAgentSessionConfidence: AgentSessionConfidence.high,
        activeAgentProcessPid: 9100,
        agentVersion: '2.1.50',
        agentResumable: true,
        idleSeconds: 60,
      );
      expect(confirmedLiveTerminalAgentTool(shellKeepingAgentIdentity), isNull);
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: shellKeepingAgentIdentity,
          installedVersion: '2.1.55',
          fallbackRunningVersion: '2.1.50',
        ),
        isNull,
      );

      // Non-agent foreground commands and missing currentCommand also fail
      // closed even when sticky window labels/options remain.
      for (final command in ['vim', '-bash', 'pwsh.exe', null, '']) {
        final window = TmuxWindow(
          index: 0,
          id: '@1',
          panePid: 4242,
          name: 'claude',
          isActive: true,
          currentCommand: command,
          agentTool: AgentLaunchTool.claudeCode,
          activeAgentSessionId: '11111111-1111-4111-8111-111111111111',
          activeAgentProcessPid: 9100,
          agentVersion: '2.1.50',
          agentResumable: true,
          idleSeconds: 60,
        );
        expect(confirmedLiveTerminalAgentTool(window), isNull);
        expect(
          evaluateTerminalWindowOutdatedRestart(
            window: window,
            installedVersion: '2.1.55',
            fallbackRunningVersion: '2.1.50',
          ),
          isNull,
        );
      }

      // Generic runtimes (e.g. node/python3) require live process evidence
      // (process PID or server-confirmed version) rather than sticky labels.
      const unconfirmedNodeWindow = TmuxWindow(
        index: 0,
        id: '@1',
        panePid: 4242,
        name: 'copilot',
        isActive: true,
        currentCommand: 'node',
        agentTool: AgentLaunchTool.copilotCli,
        activeAgentSessionId: 'sess-1',
        idleSeconds: 60,
      );
      expect(confirmedLiveTerminalAgentTool(unconfirmedNodeWindow), isNull);
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: unconfirmedNodeWindow,
          installedVersion: '0.0.415',
          fallbackRunningVersion: '0.0.410',
        ),
        isNull,
      );

      final liveNodeWithPid = unconfirmedNodeWindow.copyWith(
        activeAgentProcessPid: 9200,
      );
      expect(
        confirmedLiveTerminalAgentTool(liveNodeWithPid),
        AgentLaunchTool.copilotCli,
      );
      expect(
        evaluateTerminalWindowOutdatedRestart(
          window: liveNodeWithPid,
          installedVersion: '0.0.415',
          fallbackRunningVersion: '0.0.410',
        ),
        isNotNull,
      );
    });
  });

  group('TerminalAgentVersionBaselineTracker', () {
    TmuxWindow plainWindow({
      String id = '@1',
      int panePid = 4242,
      String? name,
      AgentLaunchTool? agentTool = AgentLaunchTool.claudeCode,
      String? currentCommand = 'claude',
      String? activeAgentSessionId = '11111111-1111-4111-8111-111111111111',
      AgentSessionConfidence? activeAgentSessionConfidence,
      int? activeAgentProcessPid,
      String? agentVersion,
    }) => TmuxWindow(
      index: 0,
      id: id,
      panePid: panePid,
      name: name ?? currentCommand ?? 'zsh',
      isActive: true,
      currentCommand: currentCommand,
      agentTool: agentTool,
      activeAgentSessionId: activeAgentSessionId,
      activeAgentSessionConfidence: activeAgentSessionConfidence,
      activeAgentProcessPid: activeAgentProcessPid,
      agentVersion: agentVersion,
      idleSeconds: 30,
    );

    test('keeps baseline across upgrades and enriches missing process pid', () {
      final tracker = TerminalAgentVersionBaselineTracker();
      var installed = '2.1.50';

      final initial = plainWindow();
      tracker.syncWindows([initial], installedVersionForTool: (_) => installed);
      expect(tracker.baselineFor(initial), '2.1.50');

      // Metadata probe fills in the foreground agent PID after initial sync.
      final enriched = plainWindow(activeAgentProcessPid: 9100);
      tracker.syncWindows([
        enriched,
      ], installedVersionForTool: (_) => installed);
      expect(tracker.baselineFor(enriched), '2.1.50');

      // Installed version upgrades while the same agent process keeps running.
      installed = '2.1.55';
      tracker.syncWindows([
        enriched,
      ], installedVersionForTool: (_) => installed);
      expect(tracker.baselineFor(enriched), '2.1.50');
    });

    test('invalidates baseline when agent exits to shell or spawns new process pid', () {
      final tracker = TerminalAgentVersionBaselineTracker();
      var installed = '2.1.50';

      final running = plainWindow(activeAgentProcessPid: 9100);
      tracker.syncWindows([running], installedVersionForTool: (_) => installed);
      expect(tracker.baselineFor(running), '2.1.50');

      installed = '2.1.55';

      // Direct restart inside the same pane changes foreground process PID
      // without changing panePid.
      final relaunched = plainWindow(activeAgentProcessPid: 9555);
      expect(tracker.baselineFor(relaunched), isNull);
      tracker.syncWindows([
        relaunched,
      ], installedVersionForTool: (_) => installed);
      expect(tracker.baselineFor(relaunched), '2.1.55');

      // Exiting back to a shell drops the baseline immediately even when the
      // window retains the fixed agent name, launch metadata, and stale PID.
      final shellWithStickyName = plainWindow(
        name: 'claude',
        currentCommand: 'zsh',
        activeAgentSessionConfidence: AgentSessionConfidence.high,
        activeAgentProcessPid: 9555,
      );
      expect(tracker.baselineFor(shellWithStickyName), isNull);
      tracker.syncWindows([
        shellWithStickyName,
      ], installedVersionForTool: (_) => installed);
      expect(tracker.baselineFor(shellWithStickyName), isNull);
      // Returning to a live agent snapshot after the shell snapshot must not
      // resurrect the pre-exit baseline.
      expect(tracker.baselineFor(relaunched), isNull);

      // Relaunching after another upgrade seeds the latest version.
      installed = '2.1.60';
      final reopened = plainWindow(activeAgentProcessPid: 9900);
      tracker.syncWindows([
        reopened,
      ], installedVersionForTool: (_) => installed);
      expect(tracker.baselineFor(reopened), '2.1.60');
    });

    test('invalidates when session changes without pid, window closes, or server reports version', () {
      final tracker = TerminalAgentVersionBaselineTracker();
      var installed = '2.1.50';

      final first = plainWindow(activeAgentSessionId: 'sess-a');
      tracker.syncWindows([first], installedVersionForTool: (_) => installed);
      expect(tracker.baselineFor(first), '2.1.50');

      installed = '2.1.55';
      final differentSession = plainWindow(activeAgentSessionId: 'sess-b');
      expect(tracker.baselineFor(differentSession), isNull);
      tracker.syncWindows([
        differentSession,
      ], installedVersionForTool: (_) => installed);
      expect(tracker.baselineFor(differentSession), '2.1.55');

      // Closing the window prunes its entry.
      tracker.syncWindows(const [], installedVersionForTool: (_) => installed);
      expect(tracker.baselineFor(differentSession), isNull);

      // Authoritative agentVersion from MonkeyMux clears plain-tmux baseline.
      tracker.syncWindows([
        differentSession,
      ], installedVersionForTool: (_) => '2.1.50');
      final withServerVersion = plainWindow(
        activeAgentSessionId: 'sess-b',
        agentVersion: '2.1.50',
      );
      tracker.syncWindows([
        withServerVersion,
      ], installedVersionForTool: (_) => '2.1.55');
      expect(tracker.baselineFor(differentSession), isNull);
    });
  });

  group('resolveTerminalAgentLaunchProfile and profile-aware restart', () {
    test('extracts explicit profiles for Hermes and OpenClaw and withholds ambiguous launches', () {
      expect(
        resolveTerminalAgentLaunchProfile(AgentLaunchTool.claudeCode, null),
        (determinable: true, launchProfile: null),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          'hermes --profile work --resume 20250305_091523_a1b2',
        ),
        (determinable: true, launchProfile: 'work'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          'hermes -p work --resume 20250305_091523_a1b2',
        ),
        (determinable: true, launchProfile: 'work'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          'hermes --profile=work --resume 20250305_091523_a1b2',
        ),
        (determinable: true, launchProfile: 'work'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          '"hermes --profile \'work & team\' --resume 20250305_091523_a1b2"',
        ),
        (determinable: true, launchProfile: 'work & team'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          "cd '/srv/app' && /opt/homebrew/bin/hermes --profile default --resume sess-1",
        ),
        (determinable: true, launchProfile: 'default'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          r'"cd \"\$HOME/app\" && hermes --profile work --resume sess-1"',
        ),
        (determinable: true, launchProfile: 'work'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          r"hermes --profile '$TEAM' --resume sess-1",
        ),
        (determinable: true, launchProfile: r'$TEAM'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          r'''hermes --profile='$TEAM' --resume sess-1''',
        ),
        (determinable: true, launchProfile: r'$TEAM'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          r'hermes --profile "\$TEAM" --resume sess-1',
        ),
        (determinable: true, launchProfile: r'$TEAM'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          r'hermes --profile="\$TEAM" --resume sess-1',
        ),
        (determinable: true, launchProfile: r'$TEAM'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          r'hermes --profile \$TEAM --resume sess-1',
        ),
        (determinable: true, launchProfile: r'$TEAM'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          r'"hermes --profile \"\\\$TEAM\" --resume sess-1"',
        ),
        (determinable: true, launchProfile: r'$TEAM'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          r'''"hermes --profile '\$TEAM' --resume sess-1"''',
        ),
        (determinable: true, launchProfile: r'$TEAM'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          'hermes --resume sess-1',
        ),
        (determinable: false, launchProfile: null),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          'hermes --profile default --resume sess-1',
        ),
        (determinable: true, launchProfile: 'default'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          'hermes -p default --resume sess-1',
        ),
        (determinable: true, launchProfile: 'default'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.openclaw,
          'openclaw --profile ops tui --session main',
        ),
        (determinable: true, launchProfile: 'ops'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          'hermes --profile work\u00a0team --resume sess-1',
        ),
        (determinable: true, launchProfile: 'work\u00a0team'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          'hermes --profile=work\u00a0team --resume sess-1',
        ),
        (determinable: true, launchProfile: 'work\u00a0team'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          'hermes --profile work\u2003team --resume sess-1',
        ),
        (determinable: true, launchProfile: 'work\u2003team'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.openclaw,
          'openclaw --profile ops\u00a0team tui --session main',
        ),
        (determinable: true, launchProfile: 'ops\u00a0team'),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.openclaw,
          'openclaw tui --session main',
        ),
        (determinable: true, launchProfile: null),
      );

      for (final ambiguous in [
        null,
        '',
        '/bin/zsh',
        'hermes --resume sess-1',
        'hermes --profile work\u00a0',
        'hermes --profile work\u00a0 --resume sess-1',
        'hermes --profile \u00a0work --resume sess-1',
        'cd\u00a0/srv/app && hermes --profile work --resume sess-1',
        'cd /srv/app\n&& hermes --profile work --resume sess-1',
        'HERMES_HOME=/tmp/work hermes --resume sess-1',
        'HERMES_HOME=/tmp/work hermes --profile work --resume sess-1',
        'env HERMES_HOME=/tmp/work hermes --resume sess-1',
        'hermes --profile',
        'hermes --profile -r sess-1',
        'hermes --profile=../bad --resume sess-1',
        'hermes -pwork --resume sess-1',
        'hermes --profile work --profile personal --resume sess-1',
        'hermes --profile work -p personal --resume sess-1',
        'hermes --profile work --resume sess-1; echo done',
        'python3 /venv/bin/hermes --profile work --resume sess-1',
        r'hermes --profile "$TEAM" --resume sess-1',
        r'hermes --profile $TEAM --resume sess-1',
        r'hermes --profile "${TEAM}" --resume sess-1',
        r'hermes -p "$TEAM" --resume sess-1',
        r'hermes -p $TEAM --resume sess-1',
        r'hermes --profile=$TEAM --resume sess-1',
        r'hermes --profile="$TEAM" --resume sess-1',
        r'hermes --profile="${TEAM:-work}" --resume sess-1',
        r'hermes --profile=prefix-"$TEAM" --resume sess-1',
        r'hermes --profile "$(cat profile)" --resume sess-1',
        r'hermes --profile="$(cat profile)" --resume sess-1',
        'hermes --profile "`cat profile`" --resume sess-1',
        'hermes --profile="`cat profile`" --resume sess-1',
        r'"hermes --profile \"\$TEAM\" --resume sess-1"',
        r'"hermes --profile=\$TEAM --resume sess-1"',
        r'hermes $EXTRA_FLAGS --resume sess-1',
        r'hermes "$EXTRA_FLAG" --resume sess-1',
        'hermes --profile ~ --resume sess-1',
        'hermes --profile=~work --resume sess-1',
        'hermes --profile work* --resume sess-1',
        'hermes --profile {work,dev} --resume sess-1',
        r"hermes --profile $'work' --resume sess-1",
      ]) {
        expect(
          resolveTerminalAgentLaunchProfile(AgentLaunchTool.hermes, ambiguous),
          (determinable: false, launchProfile: null),
          reason: 'hermes paneStartCommand: $ambiguous',
        );
      }

      for (final ambiguous in [
        'openclaw --dev tui --session main',
        'openclaw --profile ops --profile prod tui --session main',
        r'openclaw --profile "$TEAM" tui --session main',
        r'openclaw --profile=$TEAM tui --session main',
        r'openclaw --profile="$TEAM" tui --session main',
      ]) {
        expect(
          resolveTerminalAgentLaunchProfile(
            AgentLaunchTool.openclaw,
            ambiguous,
          ),
          (determinable: false, launchProfile: null),
          reason: 'openclaw paneStartCommand: $ambiguous',
        );
      }
    });

    test('buildAgentResumeCommand preserves launchProfile before subcommands and YOLO flags', () {
      expect(
        buildAgentResumeCommand(
          AgentLaunchTool.hermes,
          'sess-1',
          launchProfile: 'work',
          startInYoloMode: true,
        ),
        "hermes --profile 'work' --yolo --resume 'sess-1'",
      );
      expect(
        buildAgentResumeCommand(
          AgentLaunchTool.openclaw,
          'main',
          launchProfile: 'ops',
        ),
        "openclaw --profile 'ops' tui --session 'main'",
      );
    });

    test('isTerminalWindowResumableForRestart withholds plain-tmux Hermes when profile cannot be determined', () {
      const explicitProfile = TmuxWindow(
        index: 0,
        id: '@10',
        panePid: 500,
        name: 'Hermes · work',
        isActive: true,
        currentCommand: 'hermes',
        paneStartCommand: 'hermes --profile work --resume sess-1',
        idleSeconds: 30,
      );
      expect(isTerminalWindowResumableForRestart(explicitProfile), isTrue);

      const explicitDefaultProfile = TmuxWindow(
        index: 0,
        id: '@13',
        panePid: 503,
        name: 'Hermes',
        isActive: true,
        currentCommand: 'hermes',
        paneStartCommand: 'hermes --profile default --resume sess-1',
        idleSeconds: 30,
      );
      expect(
        isTerminalWindowResumableForRestart(explicitDefaultProfile),
        isTrue,
      );

      // Omitting --profile on Hermes follows mutable active_profile, so
      // restart is withheld even when the pane directly ran `hermes --resume`.
      const implicitProfile = TmuxWindow(
        index: 0,
        id: '@14',
        panePid: 504,
        name: 'Hermes',
        isActive: true,
        currentCommand: 'hermes',
        paneStartCommand: 'hermes --resume sess-1',
        idleSeconds: 30,
      );
      expect(isTerminalWindowResumableForRestart(implicitProfile), isFalse);

      const shellLaunchedHermes = TmuxWindow(
        index: 1,
        id: '@11',
        panePid: 501,
        name: 'hermes',
        isActive: true,
        currentCommand: 'hermes',
        paneStartCommand: '/bin/zsh',
        agentTool: AgentLaunchTool.hermes,
        activeAgentSessionId: 'sess-1',
        idleSeconds: 30,
      );
      expect(isTerminalWindowResumableForRestart(shellLaunchedHermes), isFalse);

      const envHomeHermes = TmuxWindow(
        index: 2,
        id: '@12',
        panePid: 502,
        name: 'hermes',
        isActive: true,
        currentCommand: 'hermes',
        paneStartCommand: 'HERMES_HOME=/tmp/work hermes --resume sess-1',
        idleSeconds: 30,
      );
      expect(isTerminalWindowResumableForRestart(envHomeHermes), isFalse);
    });

    test('binds live launch profile to live process metadata across bootstrap respawns and shell transitions', () {
      const respawnedStartCommand =
          r'/bin/sh -c "s=\"\${SHELL:-/bin/sh}\"; [ -x \"\$s\" ] || s=/bin/sh; exec \"\$s\" -l"';

      expect(isTmuxRestartLoginShellCommand(respawnedStartCommand), isTrue);
      expect(
        isTmuxRestartLoginShellCommand(
          "/bin/sh -c '$tmuxRestartLoginShellBootstrap'",
        ),
        isTrue,
      );
      expect(isTmuxRestartLoginShellCommand('/bin/zsh'), isFalse);
      expect(
        isTmuxRestartLoginShellCommand('HERMES_HOME=/tmp hermes --resume s1'),
        isFalse,
      );

      const liveHermes = TmuxWindow(
        index: 0,
        id: '@5',
        panePid: 505,
        name: 'Hermes',
        isActive: true,
        currentCommand: 'hermes',
        paneStartCommand: respawnedStartCommand,
        agentTool: AgentLaunchTool.hermes,
        activeAgentSessionId: 'sess-1',
        activeAgentSessionConfidence: AgentSessionConfidence.medium,
        activeAgentProcessPid: 7001,
        activeAgentLaunchProfile: TmuxAgentLaunchProfile(
          tool: AgentLaunchTool.hermes,
          profile: 'work',
        ),
        idleSeconds: 30,
      );
      expect(isTerminalWindowResumableForRestart(liveHermes), isTrue);

      // Without a live activeAgentProcessPid, liveLaunchProfile is ignored.
      expect(
        isTerminalWindowResumableForRestart(
          const TmuxWindow(
            index: 0,
            id: '@5',
            panePid: 505,
            name: 'Hermes',
            isActive: true,
            currentCommand: 'hermes',
            paneStartCommand: respawnedStartCommand,
            agentTool: AgentLaunchTool.hermes,
            activeAgentSessionId: 'sess-1',
            activeAgentLaunchProfile: TmuxAgentLaunchProfile(
              tool: AgentLaunchTool.hermes,
              profile: 'work',
            ),
            idleSeconds: 30,
          ),
        ),
        isFalse,
      );

      // Implicit null profile for Hermes is rejected even when passed as a
      // live launch profile (Hermes follows mutable active_profile).
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          respawnedStartCommand,
          liveLaunchProfile: const TmuxAgentLaunchProfile(
            tool: AgentLaunchTool.hermes,
          ),
        ),
        (determinable: false, launchProfile: null),
      );
      expect(TmuxAgentLaunchProfile.tryParse('hermes/'), isNull);

      // OpenClaw has no mutable active_profile file, so its fixed default
      // profile parses and resolves when observed from a live process.
      expect(
        TmuxAgentLaunchProfile.tryParse('openclaw/'),
        const TmuxAgentLaunchProfile(tool: AgentLaunchTool.openclaw),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.openclaw,
          respawnedStartCommand,
          liveLaunchProfile: const TmuxAgentLaunchProfile(
            tool: AgentLaunchTool.openclaw,
          ),
        ),
        (determinable: true, launchProfile: null),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.openclaw,
          '/bin/zsh -l',
          liveLaunchProfile: const TmuxAgentLaunchProfile(
            tool: AgentLaunchTool.openclaw,
            profile: 'ops',
          ),
        ),
        (determinable: true, launchProfile: 'ops'),
      );

      // Non-shell wrappers (such as -c commands or env overrides) never fall
      // back to liveLaunchProfile.
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          '/bin/sh -c "HERMES_HOME=/tmp/work hermes --resume s1"',
          liveLaunchProfile: const TmuxAgentLaunchProfile(
            tool: AgentLaunchTool.hermes,
            profile: 'work',
          ),
        ),
        (determinable: false, launchProfile: null),
      );
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          'HERMES_HOME=/tmp/custom hermes --profile work --resume sess-1',
          liveLaunchProfile: const TmuxAgentLaunchProfile(
            tool: AgentLaunchTool.hermes,
            profile: 'work',
          ),
        ),
        (determinable: false, launchProfile: null),
      );

      // Explicit pane_start_command overrides any live profile.
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.hermes,
          'hermes --profile personal --resume sess-1',
          liveLaunchProfile: const TmuxAgentLaunchProfile(
            tool: AgentLaunchTool.hermes,
            profile: 'work',
          ),
        ),
        (determinable: true, launchProfile: 'personal'),
      );

      // Exiting Hermes to a shell clears both activeAgentProcessPid and
      // activeAgentLaunchProfile so a later Hermes launch in the same shell
      // cannot inherit the previous profile.
      final exitedToShell = applyTmuxWindowChangeEvent(
        const [liveHermes],
        const TmuxWindowSnapshotEvent(
          TmuxWindow(
            index: 0,
            id: '@5',
            panePid: 505,
            name: 'Hermes',
            isActive: true,
            currentCommand: 'zsh',
            paneStartCommand: respawnedStartCommand,
            agentTool: AgentLaunchTool.hermes,
            idleSeconds: 30,
          ),
        ),
      ).single;
      expect(exitedToShell.activeAgentProcessPid, isNull);
      expect(exitedToShell.activeAgentLaunchProfile, isNull);

      final relaunchedInSameShell = applyTmuxWindowChangeEvent(
        [exitedToShell],
        const TmuxWindowSnapshotEvent(
          TmuxWindow(
            index: 0,
            id: '@5',
            panePid: 505,
            name: 'Hermes',
            isActive: true,
            currentCommand: 'hermes',
            paneStartCommand: respawnedStartCommand,
            agentTool: AgentLaunchTool.hermes,
            idleSeconds: 30,
          ),
        ),
      ).single;
      expect(relaunchedInSameShell.activeAgentProcessPid, isNull);
      expect(relaunchedInSameShell.activeAgentLaunchProfile, isNull);
      expect(
        isTerminalWindowResumableForRestart(relaunchedInSameShell),
        isFalse,
      );

      // Stored profile for a different tool is rejected.
      expect(
        resolveTerminalAgentLaunchProfile(
          AgentLaunchTool.openclaw,
          respawnedStartCommand,
          liveLaunchProfile: const TmuxAgentLaunchProfile(
            tool: AgentLaunchTool.hermes,
            profile: 'work',
          ),
        ),
        (determinable: false, launchProfile: null),
      );
      expect(TmuxAgentLaunchProfile.tryParse(''), isNull);
      expect(TmuxAgentLaunchProfile.tryParse('hermes/ '), isNull);
      expect(TmuxAgentLaunchProfile.tryParse('hermes/-bad'), isNull);
      expect(TmuxAgentLaunchProfile.tryParse('hermes/a/b'), isNull);
      expect(TmuxAgentLaunchProfile.tryParse('claude/work'), isNull);
    });
  });

  group(
    'authoritative activeAgentProcessPid invalidation through snapshot merge',
    () {
      test('does not restore cleared activeAgentProcessPid on node panes with or without title', () {
        for (final title in <String?>[null, 'Existing Session Title']) {
          final before = TmuxWindow(
            index: 0,
            id: '@1',
            panePid: 400,
            name: 'claude',
            isActive: true,
            currentCommand: 'node',
            agentTool: AgentLaunchTool.claudeCode,
            activeAgentSessionId: 'sess-node-1',
            agentSessionTitle: title,
            activeAgentSessionConfidence: AgentSessionConfidence.high,
            activeAgentProcessPid: 9123,
            idleSeconds: 30,
          );
          expect(
            confirmedLiveTerminalAgentTool(before),
            AgentLaunchTool.claudeCode,
          );

          final cleared = before.copyWith(clearActiveAgentProcessPid: true);
          expect(cleared.activeAgentProcessPid, isNull);

          // Plain-tmux snapshot event from live metadata probe.
          final mergedSnapshot = applyTmuxWindowChangeEvent(
            [before],
            TmuxWindowSnapshotEvent(cleared, authoritativeAgentMetadata: true),
          );
          expect(mergedSnapshot.single.activeAgentProcessPid, isNull);
          expect(mergedSnapshot.single.activeAgentSessionId, 'sess-node-1');
          expect(mergedSnapshot.single.agentSessionTitle, title);
          expect(confirmedLiveTerminalAgentTool(mergedSnapshot.single), isNull);
          expect(
            evaluateTerminalWindowOutdatedRestart(
              window: mergedSnapshot.single,
              installedVersion: '2.1.60',
              fallbackRunningVersion: '2.1.50',
            ),
            isNull,
          );

          // MonkeyMux list event from live metadata probe.
          final mergedList = applyTmuxWindowChangeEvent([
            before,
          ], TmuxWindowListEvent([cleared], authoritativeAgentMetadata: true));
          expect(mergedList.single.activeAgentProcessPid, isNull);
          expect(confirmedLiveTerminalAgentTool(mergedList.single), isNull);

          // Non-authoritative raw snapshots still preserve PID while the agent
          // is alive.
          final mergedRaw = applyTmuxWindowChangeEvent([
            before,
          ], TmuxWindowSnapshotEvent(cleared));
          expect(mergedRaw.single.activeAgentProcessPid, 9123);
        }
      });
    },
  );
}
