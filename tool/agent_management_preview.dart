// Development-only native preview with deterministic agent states. No SSH runs.
// Opening a changelog reads the agent's real release notes from the web.
// flutter run --flavor private -t tool/agent_management_preview.dart -d <device>
// Use --dart-define=AGENT_PREVIEW_PRO=false to preview the locked state.

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/agent_runtime_info.dart';
import 'package:monkeyssh/domain/models/agent_usage.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/agent_management_screen.dart';

const _pro = bool.fromEnvironment('AGENT_PREVIEW_PRO', defaultValue: true);
const _access = MonetizationState(
  billingAvailability: MonetizationBillingAvailability.unavailable,
  entitlements: _pro
      ? MonetizationEntitlements.pro()
      : MonetizationEntitlements.free(),
  offers: [],
  debugUnlockAvailable: false,
  debugUnlocked: false,
);

void main() => runAgentManagementPreview();

/// Runs native UI fixtures without SSH requests or real account access.
void runAgentManagementPreview({
  bool claudeRateLimited = false,
  ThemeMode themeMode = ThemeMode.system,
}) {
  WidgetsFlutterBinding.ensureInitialized();

  runApp(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(
          AppDatabase.forTesting(NativeDatabase.memory()),
        ),
        monetizationServiceProvider.overrideWithValue(_PreviewBilling()),
        monetizationStateProvider.overrideWith((ref) => Stream.value(_access)),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: FluttyTheme.light,
        darkTheme: FluttyTheme.dark,
        themeMode: themeMode,
        home: AgentManagementScreen(
          session: _PreviewSession(),
          service: _PreviewManagement(claudeRateLimited: claudeRateLimited),
        ),
      ),
    ),
  );
}

class _PreviewBilling extends Fake implements MonetizationService {
  @override
  MonetizationState get currentState => _access;
  @override
  Future<bool> canUseFeature(MonetizationFeature feature) async => _pro;
}

class _PreviewSession extends Fake implements SshSession {
  @override
  int get hostId => 1;
}

class _PreviewManagement extends Fake implements AgentManagementService {
  _PreviewManagement({this.claudeRateLimited = false});
  final bool claudeRateLimited;
  final _runtimes = [
    for (final definition in agentRuntimeDefinitions) _sample(definition),
  ];

  static AgentRuntimeInfo _sample(AgentRuntimeDefinition definition) {
    final id = definition.id;
    final status = switch (id) {
      'cli:claude' || 'cli:codex' => AgentRuntimeStatus.updateAvailable,
      // Leaves a folded "not installed" group in the CLI section too.
      'cli:openclaw' || 'cli:muse' => AgentRuntimeStatus.notInstalled,
      _ when definition.kind == AgentRuntimeKind.cli =>
        AgentRuntimeStatus.installed,
      _ => AgentRuntimeStatus.notInstalled,
    };
    final installed = status != AgentRuntimeStatus.notInstalled;
    final version = switch (id) {
      'cli:claude' => '2.1.352',
      'cli:codex' => '0.177.4',
      'cli:copilot' => '1.0.129',
      'cli:opencode' => '2.6.7',
      _ => '1.4.0',
    };
    return AgentRuntimeInfo(
      definition: definition,
      status: status,
      installedVersion: installed ? version : null,
      latestVersion: status == AgentRuntimeStatus.updateAvailable
          ? (id == 'cli:claude' ? '2.1.358' : '0.180.0')
          : version,
      executablePath: installed
          ? '/opt/homebrew/bin/${definition.executableNames.first}'
          : null,
      detectionSource: installed ? 'Homebrew' : null,
      managedByPackageManager: installed,
      message: status == AgentRuntimeStatus.needsRepair
          ? 'Required setup scripts did not run.'
          : null,
    );
  }

  @override
  Future<Map<String, AgentUsage>> readUsage(
    SshSession session,
    List<AgentRuntimeInfo> runtimes, {
    bool forceRefresh = false,
    bool Function()? shouldContinue,
    void Function(Map<String, AgentUsage>)? onUpdate,
  }) async => {
    for (final runtime in runtimes)
      runtime.definition.id: _sampleUsage(runtime.definition.id),
  };

  bool _redeemed = false;
  String? _claimedClaude;
  final _start = DateTime.now();

  @override
  Future<AgentResetOutcome> consumeUsageReset(
    SshSession session,
    String usageId,
    String key,
  ) async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    if (usageId == 'claude') {
      _claimedClaude = key;
    } else {
      _redeemed = true;
    }
    return AgentResetOutcome.reset;
  }

  AgentUsage _sampleUsage(String id) {
    final now = DateTime.now();
    final reset = now.add(const Duration(hours: 2));
    if (id == 'cli:claude' && claudeRateLimited) {
      return AgentUsage(
        status: AgentUsageStatus.rateLimited,
        checkedAt: now,
        retryAt: now.add(const Duration(minutes: 15)),
      );
    }
    if (id == 'cli:antigravity') {
      return AgentUsage(status: AgentUsageStatus.needsRunning, checkedAt: now);
    }
    return AgentUsage(
      status: AgentUsageStatus.available,
      checkedAt: now,
      resetCredits: id == 'cli:codex' ? (_redeemed ? 1 : 2) : null,
      resetKey: id == 'cli:codex' && !_redeemed ? 'preview' : null,
      resetExpiresAt: id == 'cli:codex' && !_redeemed
          ? now.add(const Duration(days: 6))
          : null,
      claudeResetsByAccount: {
        if (id == 'cli:claude')
          'Claude': [
            if (_claimedClaude != 'fable')
              ClaudeResetGrant(
                kind: ClaudeResetKind.fable,
                count: 1,
                clears: const {'fable', 'session'},
                key: 'fable',
                expiresAt: _start.add(const Duration(days: 2)),
              ),
            if (_claimedClaude != 'weekly')
              ClaudeResetGrant(
                kind: ClaudeResetKind.weekly,
                count: 1,
                clears: const {'weekly'},
                key: 'weekly',
                expiresAt: _start.add(const Duration(days: 12)),
              ),
            ClaudeResetGrant(
              kind: ClaudeResetKind.session,
              count: _claimedClaude == 'session' ? 1 : 2,
              clears: const {'session'},
              key: 'session',
              expiresAt: _start.add(const Duration(days: 5)),
            ),
            if (_claimedClaude != 'full')
              ClaudeResetGrant(
                kind: ClaudeResetKind.full,
                count: 1,
                clears: const {'session', 'weekly'},
                key: 'full',
                expiresAt: _start.add(const Duration(days: 20)),
              ),
          ],
      },
      resetCreditsByAccount: id == 'cli:opencode'
          ? const {'OpenAI': 1}
          : const {},
      notices: id == 'cli:opencode'
          ? const [
              AgentUsageNotice(
                provider: 'Anthropic',
                status: AgentUsageStatus.signInRequired,
              ),
            ]
          : const [],
      windows: switch (id) {
        'cli:cursor' => [
          AgentUsageWindow(
            label: 'Account access',
            restricted: true,
            resetsAt: reset,
          ),
        ],
        'cli:hermes' => const [
          AgentUsageWindow(
            label: 'Nous · Purchased balance',
            remaining: 12.34,
            unit: 'USD',
          ),
        ],
        'cli:grok' => [
          AgentUsageWindow(
            label: 'Included credits',
            usedPercent: 28,
            resetsAt: reset,
          ),
        ],
        'cli:copilot' => [
          AgentUsageWindow(
            label: 'Premium requests',
            usedPercent: 42,
            resetsAt: reset,
          ),
        ],
        _ => [
          AgentUsageWindow(
            label: id == 'cli:opencode' ? 'OpenAI · 5 hours' : '5 hours',
            usedPercent: id == 'cli:codex'
                ? (_redeemed ? 0 : 100)
                : id == 'cli:claude' &&
                      const {
                        'session',
                        'fable',
                        'full',
                      }.contains(_claimedClaude)
                ? 0
                : 42,
            resetsAt: reset,
          ),
          AgentUsageWindow(
            label: id == 'cli:opencode' ? 'OpenAI · Weekly' : 'Weekly',
            usedPercent:
                id == 'cli:codex' && _redeemed ||
                    id == 'cli:claude' &&
                        const {'weekly', 'full'}.contains(_claimedClaude)
                ? 0
                : id == 'cli:claude' && _claimedClaude == 'fable'
                ? 18
                : 28,
            resetsAt: now.add(const Duration(days: 3)),
          ),
          if (id == 'cli:claude')
            AgentUsageWindow(
              label: 'Weekly · Fable',
              usedPercent: _claimedClaude == 'fable'
                  ? 0
                  : const bool.fromEnvironment('PREVIEW_FABLE_RESET')
                  ? 100
                  : 15,
              resetsAt: now.add(const Duration(days: 3)),
            ),
        ],
      },
    );
  }

  // Always open cold so the preview shows the discovery sequence.
  @override
  ({List<AgentRuntimeInfo> runtimes, Map<String, AgentUsage> usage})?
  cachedState(SshSession session) => null;

  @override
  Future<List<AgentRuntimeInfo>> refreshAll(
    SshSession session, {
    void Function(List<AgentRuntimeInfo>)? onDiscovered,
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 650));
    return List.of(_runtimes);
  }

  @override
  Future<AgentRuntimeInfo> inspect(
    SshSession session,
    AgentRuntimeDefinition definition, {
    SshExecPriority priority = SshExecPriority.normal,
    bool preferVersionCommand = false,
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 650));
    return _runtimes.firstWhere(
      (runtime) => runtime.definition.id == definition.id,
    );
  }

  @override
  Future<AgentRuntimeActionResult> installOrUpdate(
    SshSession session,
    AgentRuntimeDefinition definition, {
    required bool update,
    AgentRuntimeInfo? current,
    ValueChanged<String>? onOutput,
  }) async {
    onOutput?.call('Checking installation…\n');
    await Future<void>.delayed(const Duration(seconds: 2));
    onOutput?.call('Installing package…\n');
    await Future<void>.delayed(const Duration(seconds: 2));
    final index = _runtimes.indexWhere(
      (runtime) => runtime.definition.id == definition.id,
    );
    _runtimes[index] = AgentRuntimeInfo(
      definition: definition,
      status: AgentRuntimeStatus.installed,
      installedVersion: current?.latestVersion ?? '1.4.0',
      latestVersion: current?.latestVersion ?? '1.4.0',
      executablePath:
          current?.executablePath ??
          '/opt/homebrew/bin/${definition.executableNames.first}',
      detectionSource: 'Homebrew',
      managedByPackageManager: true,
    );
    return const AgentRuntimeActionResult(
      succeeded: true,
      output: 'Package installed.',
    );
  }
}
