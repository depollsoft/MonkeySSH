/// Staged new-session flow for launching an ACP coding-agent session.
///
/// Walks the user through: choose a saved host → connect/reuse SSH → choose a
/// built-in provider or an approved custom agent → choose a working directory
/// → start a new session or reconnect a recent one. It handles helper-install
/// confirmation, missing/auth-required providers (the agent's advertised
/// sign-in methods, with a safe Open Terminal escape hatch), and the free-tier
/// concurrency choice.
///
/// When the host's agent preset asks for it, a new session starts in a fresh
/// git worktree (rolled back if the launch fails) and sends the preset's
/// initial prompt exactly once; resuming a recent session does neither.
///
/// No prompts, transcripts, paths, or command text are ever logged.
library;

import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/notification_navigation.dart';
import '../../app/router.dart';
import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../domain/models/acp_authentication.dart';
import '../../domain/models/acp_content.dart';
import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_recent_session.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/acp_session_workspace.dart';
import '../../domain/models/agent_launch_preset.dart';
import '../../domain/models/monetization.dart';
import '../../domain/models/remote_multiplexer.dart';
import '../../domain/services/acp_agent_config_store.dart';
import '../../domain/services/acp_bridge_connector.dart'
    show AcpWindowOrigin, acpWindowOrigin;
import '../../domain/services/acp_custom_provider_host_service.dart';
import '../../domain/services/acp_launch_profile_service.dart';
import '../../domain/services/acp_provider_service.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/acp_session_status_lookup.dart';
import '../../domain/services/agent_launch_preset_service.dart';
import '../../domain/services/agent_worktree_launcher.dart';
import '../../domain/services/agent_worktree_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/hidden_agent_tools.dart';
import '../../domain/services/host_cli_launch_preferences_service.dart';
import '../../domain/services/monkeymux_acp_bridge_service.dart';
import '../../domain/services/monkeymux_installer_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/ssh_service.dart';
import '../providers/entity_list_providers.dart';
import 'acp_auth_method_sheet.dart';
import 'acp_connection_support.dart';
import 'acp_custom_agent_launch.dart';
import 'acp_launch_routes.dart';
import 'acp_new_session_options_section.dart';
import 'acp_session_presentation.dart';
import 'acp_session_status_badge.dart';
import 'acp_session_workspace_section.dart';
import 'agent_tool_icon.dart';
import 'premium_access.dart';

export '../../domain/models/acp_provider.dart'
    show acpProviderIdForAgentLaunchTool;

/// Opens the staged new-session sheet, returning the launched session key when
/// a session starts (so the caller can open its chat), or `null` otherwise.
/// A terminal supplies [connectionId] to keep the launch on its workspace.
Future<AcpNativeLaunch?> showAcpNewSessionSheet(
  BuildContext context, {
  int? initialHostId,
  int? connectionId,
  String? initialProviderId,
  String? initialWorkingDirectory,
  bool lockHost = false,
  bool lockProvider = false,
  bool allowPresetPrompt = true,
  ShareRouteRegistration? registerShareRoute,
  bool Function()? isShareCurrent,
}) => showAcpLaunchSheet<AcpNativeLaunch>(
  context,
  register: registerShareRoute,
  builder: (context) => _NewSessionSheet(
    initialHostId: initialHostId,
    connectionId: connectionId,
    initialProviderId: initialProviderId,
    initialWorkingDirectory: initialWorkingDirectory,
    lockHost: lockHost,
    lockProvider: lockProvider,
    allowPresetPrompt: allowPresetPrompt,
    isShareCurrent: isShareCurrent,
  ),
);

/// A native session started from the sheet, whose chat opens at once.
///
/// The sheet closes as soon as the session is tracked, while its agent may
/// still be setting it up: its chat queues what is sent meanwhile, and shows
/// a failed setup itself.
@immutable
final class AcpNativeLaunch {
  /// Creates a started launch.
  const AcpNativeLaunch({required this.key, required this.outcome});

  /// Key to open the session's chat under now. A new session still being
  /// set up has no id yet; its chat follows it to the key it gets.
  final AcpSessionKey key;

  /// The launch's result once its setup has finished, or `null` when it
  /// ended without one.
  final Future<AcpSessionLaunchResult?> outcome;
}

/// Defaults resolved for the ACP start-or-resume sheet.
@immutable
final class AcpSessionLaunchDefaults {
  /// Creates resolved launch defaults.
  const AcpSessionLaunchDefaults({
    required this.hostId,
    required this.providerId,
    required this.cwd,
  });

  /// Initially selected saved host.
  final int? hostId;

  /// Initially selected ACP provider.
  final String? providerId;

  /// Initially selected remote working directory.
  final String cwd;
}

/// Resolves launch defaults from explicit inputs, active/recent sessions, and
/// the host's saved agent/MonkeyMux configuration.
AcpSessionLaunchDefaults resolveAcpSessionLaunchDefaults({
  required List<Host> hosts,
  required List<AcpProvider> providers,
  required List<AcpRecentSessionRef> recents,
  required Set<int> activeHostIds,
  required Map<int, AgentLaunchPreset> presets,
  AcpSessionKey? lastSelected,
  int? initialHostId,
  int? connectionId,
  String? initialProviderId,
  String? initialWorkingDirectory,
}) {
  Host? hostForId(int? id) =>
      id == null ? null : hosts.where((host) => host.id == id).firstOrNull;

  final lastSelectedHost = hostForId(lastSelected?.hostId);
  final activeHosts = hosts
      .where((host) => activeHostIds.contains(host.id))
      .toList(growable: false);
  final configuredHost = hosts.firstWhereOrNull((host) {
    if (presets.containsKey(host.id)) {
      return true;
    }
    return RemoteMuxBackendPresentation.fromStorageValue(
          host.remoteMuxBackend,
        ) ==
        RemoteMuxBackend.monkeyMux;
  });
  final recentHost = recents
      .map((recent) => hostForId(recent.hostId))
      .whereType<Host>()
      .firstOrNull;
  final host =
      hostForId(initialHostId) ??
      (lastSelectedHost != null && activeHostIds.contains(lastSelectedHost.id)
          ? lastSelectedHost
          : null) ??
      (activeHosts.length == 1 ? activeHosts.single : null) ??
      lastSelectedHost ??
      activeHosts.firstOrNull ??
      configuredHost ??
      recentHost ??
      hosts.firstOrNull;

  final availableProviderIds = providers.map((provider) => provider.id).toSet();
  final preset = host == null ? null : presets[host.id];
  final matchingRecents = host == null
      ? const <AcpRecentSessionRef>[]
      : recents.where((recent) => recent.hostId == host.id).toList();
  final recentProviderId = matchingRecents
      .map((recent) => recent.providerId)
      .firstWhereOrNull(availableProviderIds.contains);
  final lastSelectedProviderId =
      host != null &&
          lastSelected?.hostId == host.id &&
          availableProviderIds.contains(lastSelected?.providerId)
      ? lastSelected!.providerId
      : null;
  final providerId =
      (availableProviderIds.contains(initialProviderId)
          ? initialProviderId
          : null) ??
      (preset == null
          ? null
          : acpProviderIdForAgentLaunchTool(preset.tool, providers)) ??
      lastSelectedProviderId ??
      recentProviderId ??
      providers.firstWhereOrNull((provider) => !provider.isDeprecated)?.id ??
      providers.firstOrNull?.id;

  String? nonEmpty(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  final matchingRecent = matchingRecents.firstWhereOrNull(
    (recent) => recent.providerId == providerId,
  );
  final cwd =
      nonEmpty(initialWorkingDirectory) ??
      nonEmpty(preset?.workingDirectory) ??
      nonEmpty(host?.tmuxWorkingDirectory) ??
      nonEmpty(matchingRecent?.cwd) ??
      '~';
  return AcpSessionLaunchDefaults(
    hostId: host?.id,
    providerId: providerId,
    cwd: cwd,
  );
}

class _NewSessionSheet extends ConsumerStatefulWidget {
  const _NewSessionSheet({
    this.initialHostId,
    this.connectionId,
    this.initialProviderId,
    this.initialWorkingDirectory,
    this.lockHost = false,
    this.lockProvider = false,
    this.allowPresetPrompt = true,
    this.isShareCurrent,
  });

  final int? initialHostId;
  final int? connectionId;
  final String? initialProviderId;
  final String? initialWorkingDirectory;
  final bool lockHost;
  final bool lockProvider;
  final bool allowPresetPrompt;
  final bool Function()? isShareCurrent;

  @override
  ConsumerState<_NewSessionSheet> createState() => _NewSessionSheetState();
}

class _NewSessionSheetState extends ConsumerState<_NewSessionSheet> {
  /// The "Start a new session" row among the recent sessions.
  static const Object _newSessionChoice = Object();

  late final bool _fromShare;
  ModalRoute<Object?>? _launchRoute;

  // A nested auth or concurrency choice may cover the form. A pop, lock or
  // expiry ends its authority even while an awaited launch still owns it.
  bool _shareActive() =>
      mounted &&
      (_launchRoute?.isActive ?? true) &&
      (widget.isShareCurrent?.call() ?? true);

  bool Function()? get _stillWanted => _fromShare ? _shareActive : null;
  int? _hostId;
  AcpWindowOrigin? _origin;
  String? _providerId;
  final TextEditingController _cwd = TextEditingController();
  bool _cwdEdited = false;
  AcpRecentSessionRef? _selectedRecent;
  AcpSessionInfo? _selectedAgentSession;
  var _busy = false;
  var _loadingDefaults = true;
  var _defaultsScheduled = false;
  var _hostDefaultsGeneration = 0;
  var _presets = const <int, AgentLaunchPreset>{};
  var _useWorktree = true;
  var _sendInitialPrompt = true;
  var _initialPromptSent = false;
  AgentWorktreeLaunch? _pendingWorktree;
  String? _error;
  var _authChooserShown = false;
  // The chat has the launch from here, so this sheet no longer handles how
  // it ends.
  var _handedOff = false;
  var _providerCommandRequested = false;
  ({
    int hostId,
    String providerId,
    AcpLaunchCommand? override,
    AcpLaunchProfile? profile,
  })?
  _lastResolvedLaunch;
  late final Future<List<AcpRecentSessionRef>> _recents;
  late final AcpSessionWorkspaceController _workspace;
  (int, String)? _lastSyncedModeTarget;
  int _savedModeSyncGeneration = 0;
  bool _lastSupportsSystemPromptOverride = false;
  bool _savedModeSyncScheduled = false;

  /// Settings each agent would start a new session with, read at most once
  /// per host and provider while the sheet is open.
  final _sessionOptions = <(int, String), AcpNewSessionOptionsController>{};

  /// Recent sessions shown here, by key value, for [_recentStatus].
  final _recentRefs = <String, AcpRecentSessionRef>{};

  /// Which recent sessions their agent holds open, asked once per sheet.
  late final _recentStatus = AcpSessionStatusLookup((keyValue) {
    final recent = _recentRefs[keyValue];
    if (recent == null) return Future<AcpSessionStatus?>.value();
    return ref
        .read(acpSessionManagerProvider)
        .sessionStatus(
          hostId: recent.hostId,
          bridgeId: recent.bridgeId,
          acpSessionId: recent.acpSessionId,
        );
  });

  bool _showAllProviders = false;

  @override
  void initState() {
    super.initState();
    _fromShare = AcpLaunchScope.maybeOf(context) != null;
    _hostId = widget.initialHostId;
    if (widget.connectionId case final id?) {
      final session = ref.read(sshServiceProvider).getSession(id);
      if (session != null) _origin = acpWindowOrigin(session);
    }
    _providerId = widget.initialProviderId;
    final initialWorkingDirectory = widget.initialWorkingDirectory?.trim();
    if (initialWorkingDirectory != null && initialWorkingDirectory.isNotEmpty) {
      _cwd.text = initialWorkingDirectory;
      _cwdEdited = true;
    }
    _recents = ref.read(acpSessionManagerProvider).loadRecentSessions();
    _recents.ignore();
    _workspace = AcpSessionWorkspaceController(
      loadServers: ref.read(acpSessionManagerProvider).loadMcpServers,
    );
    unawaited(_workspace.refresh());
  }

  @override
  void dispose() {
    // A start still in flight owns its worktree and settles it from the
    // launch result, even after the sheet is swiped away, so the worktree is
    // never removed under a session that goes on to start.
    _cwd.dispose();
    _workspace.dispose();
    _recentStatus.dispose();
    for (final options in _sessionOptions.values) {
      options.dispose();
    }
    super.dispose();
  }

  /// The selected agent's new-session settings, asked for the first time
  /// they are needed. `null` while resuming, since they only apply to a new
  /// session.
  AcpNewSessionOptionsController? _selectedSessionOptions() {
    final hostId = _hostId;
    final providerId = _providerId;
    if (hostId == null || providerId == null || _loadingDefaults || _resuming) {
      return null;
    }
    return _sessionOptions.putIfAbsent((hostId, providerId), () {
      final preset = _selectedPreset;
      final typed = _cwd.text.trim();
      final cwd = _providerStartsInHome
          ? '~'
          : (_startsInWorktree
                    ? preset?.worktree?.resolveRepositoryPath(
                        preset.workingDirectory,
                      )
                    : null) ??
                (typed.isEmpty ? '~' : typed);
      final manager = ref.read(acpSessionManagerProvider);
      final configStore = ref.read(acpAgentConfigStoreProvider);
      final launchPrefs = ref.read(hostCliLaunchPreferencesServiceProvider);
      return AcpNewSessionOptionsController(
        () => manager.newSessionOptions(
          hostId: hostId,
          providerId: providerId,
          cwd: cwd,
        ),
        loadSaved: () async =>
            (await configStore.read(hostId, providerId)).configOptions,
        loadSavedPermissionOptionIds: () async =>
            (await configStore.read(hostId, providerId)).permissionOptionIds,
        skipSavedPermissions: () async =>
            (await launchPrefs.getPreferencesForHost(hostId)).startInYoloMode,
      )..start();
    });
  }

  String get _instructionsTargetCwd {
    final selected =
        _selectedAgentSession?.cwd ??
        _selectedRecent?.cwd ??
        (_providerStartsInHome ? '~' : _cwd.text.trim());
    return selected.isEmpty ? '~' : selected;
  }

  void _scheduleSavedSystemPromptModeSync({
    required bool supportsSystemPromptOverride,
  }) {
    final hostId = _hostId;
    if (!supportsSystemPromptOverride || hostId == null || _startsInWorktree) {
      _lastSyncedModeTarget = null;
      _savedModeSyncGeneration++;
      return;
    }
    final target = (hostId, _instructionsTargetCwd);
    if (_lastSyncedModeTarget == target) return;
    if (_savedModeSyncScheduled) return;
    _savedModeSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _savedModeSyncScheduled = false;
      if (!mounted) return;
      _syncSavedSystemPromptMode(
        supportsSystemPromptOverride: _lastSupportsSystemPromptOverride,
      );
    });
  }

  void _syncSavedSystemPromptMode({
    required bool supportsSystemPromptOverride,
  }) {
    final hostId = _hostId;
    if (!supportsSystemPromptOverride || hostId == null || _startsInWorktree) {
      _lastSyncedModeTarget = null;
      _savedModeSyncGeneration++;
      return;
    }
    final target = (hostId, _instructionsTargetCwd);
    if (_lastSyncedModeTarget == target) return;
    _lastSyncedModeTarget = target;
    final generation = ++_savedModeSyncGeneration;
    final revision = _workspace.instructionsRevision;
    final manager = ref.read(acpSessionManagerProvider);
    final isLocalAbsolute = manager.canPeekWorkspaceInstructionsLocally(
      target.$1,
      target.$2,
    );
    if (!isLocalAbsolute) {
      _workspace.markSavedSystemPromptModeUnknown(expectedRevision: revision);
    }
    unawaited(() async {
      AcpWorkspaceInstructions? saved;
      var resolved = false;
      if (isLocalAbsolute) {
        saved = await manager.peekSavedWorkspaceInstructionsEntry(
          target.$1,
          target.$2,
        );
        resolved = true;
      } else {
        try {
          saved = await manager.loadWorkspaceInstructionsEntry(
            target.$1,
            target.$2,
          );
          resolved = true;
        } on Object {
          resolved = false;
        }
      }
      if (!mounted || generation != _savedModeSyncGeneration) return;
      if (resolved) {
        _workspace.applySavedSystemPromptMode(
          saved?.mode,
          expectedRevision: revision,
        );
      } else {
        _workspace.markSavedSystemPromptModeUnknown(expectedRevision: revision);
      }
    }());
  }

  /// The workspace for a new session, with the settings picked here.
  AcpSessionWorkspaceOptions _newSessionWorkspace(
    int hostId,
    String providerId,
  ) {
    final options = _workspace.options;
    final optionsController = _sessionOptions[(hostId, providerId)];
    final picks =
        optionsController?.initialConfigOptions ?? const <String, Object>{};
    if (picks.isEmpty) return options;
    return AcpSessionWorkspaceOptions(
      instructions: options.instructions,
      systemPromptMode: options.systemPromptMode,
      mcpServerIds: options.mcpServerIds,
      additionalDirectories: options.additionalDirectories,
      initialConfigOptions: picks,
      initialConfigModelOptionIds:
          optionsController?.modelOptionIds ?? const <String>{},
    );
  }

  AgentLaunchPreset? get _selectedPreset =>
      _hostId == null ? null : _presets[_hostId];

  /// Whether a session is being resumed rather than started: a recent one,
  /// or one a custom agent listed.
  bool get _resuming =>
      _selectedRecent != null || _selectedAgentSession != null;

  /// Whether the selected custom agent always starts in the home folder, so
  /// a worktree would never be its working directory.
  bool get _providerStartsInHome =>
      _customProvider(_providerId)?.cwdPolicy ==
      AcpCustomProviderCwdPolicy.homeDirectory;

  /// Whether starting now creates a worktree from the host's preset.
  bool get _startsInWorktree =>
      _useWorktree &&
      !_resuming &&
      !_providerStartsInHome &&
      !_hostKnownWindows &&
      (_selectedPreset?.launchesInNewWorktree ?? false);

  /// Whether a live connection has shown the selected host runs Windows,
  /// where worktree launches are not supported, so the switch starts off
  /// instead of failing the first start.
  bool get _hostKnownWindows {
    final hostId = _hostId;
    return hostId != null &&
        ref
            .read(sshServiceProvider)
            .getSessionsForHost(hostId)
            .any((session) => session.remoteIsWindows);
  }

  /// The preset prompt a new session sends once, if any.
  String? get _initialPrompt {
    if (!widget.allowPresetPrompt) return null;
    final prompt = _selectedPreset?.initialPrompt?.trim();
    return _sendInitialPrompt &&
            !_resuming &&
            prompt != null &&
            prompt.isNotEmpty
        ? prompt
        : null;
  }

  void _abandonPendingWorktree() {
    _pendingWorktree?.abandon();
    _pendingWorktree = null;
  }

  /// Creates the launch's worktree, or reuses the one an earlier attempt of
  /// the same start made (a sign-in or concurrency retry).
  Future<String?> _launchWorktreeDirectory(
    int hostId,
    String providerId,
    SshSession? session,
  ) async {
    final pending = _pendingWorktree;
    if (pending != null && pending.record.hostId == hostId) {
      return pending.record.startDirectory;
    }
    _abandonPendingWorktree();
    final preset = _presets[hostId];
    if (preset == null || session == null) {
      setState(() => _error = 'Could not create the worktree on this host.');
      return null;
    }
    try {
      final launch = await ref
          .read(agentWorktreeLauncherProvider)
          .begin(
            SshAgentWorktreeShell(session, stillWanted: _stillWanted),
            hostId: hostId,
            preset: preset,
            windowsHost: session.remoteIsWindows,
            tool: agentLaunchToolForBuiltinAcpProviderId(providerId),
          );
      if (!mounted) {
        launch.abandon();
        return null;
      }
      _pendingWorktree = launch;
      return launch.record.startDirectory;
    } on AgentWorktreeException catch (error) {
      if (mounted) {
        setState(
          () => _error = error.kind == AgentWorktreeErrorKind.unsupportedHost
              ? '${error.message} Turn off “Start in a new git worktree” to '
                    'start in the working directory.'
              : 'Could not create the worktree. ${error.message}',
        );
      }
      return null;
    }
  }

  /// Settles a launch that started [key]: keeps its worktree and sends the
  /// preset's initial prompt, once.
  ///
  /// Runs whether or not the sheet is still open, so [manager] and [prompt]
  /// are read before the launch. A prompt failure is logged and never turns
  /// a started session into a reported failure.
  void _settleStarted(
    AcpSessionKey key, {
    required AcpSessionManager manager,
    required String? prompt,
  }) {
    _pendingWorktree?.launched();
    _pendingWorktree = null;
    if (prompt == null || _initialPromptSent) {
      return;
    }
    _initialPromptSent = true;
    Future<void>.sync(() => manager.prompt(key, [AcpTextContent(prompt)]))
        .then<void>(
          (_) {},
          onError: (Object error) {
            DiagnosticsLogService.instance.warning(
              'acp.launch',
              'initial_prompt_failed',
              fields: {'errorType': error.runtimeType},
            );
          },
        )
        .ignore();
    DiagnosticsLogService.instance.info(
      'acp.launch',
      'initial_prompt_sent',
      fields: {'hostId': key.hostId},
    );
  }

  List<AcpProvider> _visibleProviders(
    List<AcpProvider> providers,
    Set<AgentLaunchTool> hidden,
  ) => [
    for (final provider in providers)
      if (!hidden.contains(agentLaunchToolForBuiltinAcpProviderId(provider.id)))
        provider,
  ];

  void _scheduleDefaults(List<Host> hosts, List<AcpProvider> providers) {
    if (_defaultsScheduled) {
      return;
    }
    _defaultsScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_loadDefaults(hosts, providers));
      }
    });
  }

  Future<void> _loadDefaults(
    List<Host> hosts,
    List<AcpProvider> providers,
  ) async {
    var recents = const <AcpRecentSessionRef>[];
    AcpSessionKey? lastSelected;
    var presets = const <int, AgentLaunchPreset>{};
    var activeHostIds = const <int>{};
    try {
      final manager = ref.read(acpSessionManagerProvider);
      final presetService = ref.read(agentLaunchPresetServiceProvider);
      recents = await _recents;
      lastSelected = await manager.loadLastSelected();
      presets = await presetService.getAllPresets();
      activeHostIds = ref
          .read(sshServiceProvider)
          .allSessions
          .map((session) => session.hostId)
          .toSet();
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'acp.launch',
        'defaults_failed',
        fields: {'errorType': error.runtimeType},
      );
      recents = const [];
      lastSelected = null;
      presets = const {};
      activeHostIds = const {};
    }
    AcpSessionLaunchDefaults resolve(List<AcpProvider> available) =>
        resolveAcpSessionLaunchDefaults(
          hosts: hosts,
          providers: available,
          recents: recents,
          activeHostIds: activeHostIds,
          presets: presets,
          lastSelected: lastSelected,
          initialHostId: widget.initialHostId,
          initialProviderId: widget.initialProviderId,
          initialWorkingDirectory: widget.initialWorkingDirectory,
        );
    // Host selection can itself depend on the last chat or a saved preset.
    // Once known, resolve provider preferences only among its visible tools.
    var defaults = resolve(providers);
    if (!mounted) return;
    if (defaults.hostId case final hostId?) {
      final hidden = await ref.read(hiddenAgentToolsProvider(hostId).future);
      if (hidden.isNotEmpty) {
        defaults = resolve(_visibleProviders(providers, hidden));
      }
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _presets = presets;
      _hostId = widget.lockHost ? widget.initialHostId : defaults.hostId;
      _providerId = widget.lockProvider
          ? widget.initialProviderId
          : defaults.providerId;
      if (!_cwdEdited) {
        _cwd.text = defaults.cwd;
      }
      _loadingDefaults = false;
    });
  }

  Future<void> _selectHost(
    int? hostId,
    List<Host> hosts,
    List<AcpProvider> providers,
  ) async {
    final generation = ++_hostDefaultsGeneration;
    setState(() {
      _hostId = hostId;
      _cwdEdited = false;
      _selectedRecent = null;
      _selectedAgentSession = null;
      _loadingDefaults = hostId != null;
    });
    _workspace
      ..clearRecent()
      ..resetInstructions();
    _lastSyncedModeTarget = null;
    final host = hosts.where((candidate) => candidate.id == hostId).firstOrNull;
    if (host == null) {
      setState(() => _loadingDefaults = false);
      return;
    }
    try {
      final hidden = await ref.read(hiddenAgentToolsProvider(host.id).future);
      final defaults = resolveAcpSessionLaunchDefaults(
        hosts: [host],
        providers: _visibleProviders(providers, hidden),
        recents: await _recents,
        activeHostIds: const {},
        presets: _presets,
        initialHostId: host.id,
      );
      if (!mounted ||
          generation != _hostDefaultsGeneration ||
          _hostId != host.id) {
        return;
      }
      setState(() {
        _providerId = defaults.providerId;
        if (!_cwdEdited) {
          _cwd.text = defaults.cwd;
        }
        _loadingDefaults = false;
      });
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'acp.launch',
        'host_defaults_failed',
        fields: {'hostId': host.id, 'errorType': error.runtimeType},
      );
      if (mounted &&
          generation == _hostDefaultsGeneration &&
          _hostId == host.id) {
        final configuredCwd = host.tmuxWorkingDirectory?.trim();
        setState(() {
          if (!_cwdEdited) {
            _cwd.text = configuredCwd != null && configuredCwd.isNotEmpty
                ? configuredCwd
                : '~';
          }
          _loadingDefaults = false;
        });
      }
    }
  }

  Future<bool> _confirmInstall(MonkeyMuxInstallRequest request) => mounted
      ? confirmAcpMonkeyMuxInstall(context, request, stillWanted: _stillWanted)
      : Future.value(false);

  Future<void> _openHostTerminal() async {
    final hostId = _hostId;
    if (hostId == null || !mounted) return;
    if (_fromShare &&
        (!_shareActive() || ModalRoute.isCurrentOf(context) != true)) {
      return;
    }
    final router = GoRouter.of(context);
    Navigator.of(context).pop();
    router.go(buildTmuxAlertHomeLocation());
    unawaited(
      router.push<void>(
        '/terminal/$hostId',
        extra: _fromShare ? incomingShareLaunch : null,
      ),
    );
  }

  String _providerDisplayLabel(String providerId) {
    final providers = ref.read(acpProvidersProvider).asData?.value;
    final matched = providers?.where((p) => p.id == providerId).firstOrNull;
    if (matched != null) return matched.label;
    return acpBuiltinProviderForId(providerId)?.label ?? 'this agent';
  }

  Future<void> _openTerminalForAuth(
    String providerId, {
    AcpSessionErrorKind? errorKind,
    AcpSessionKey? failedKey,
  }) async {
    final hostId = _hostId;
    if (hostId == null) {
      return;
    }
    final cwd = _cwd.text.trim().isEmpty ? '~' : _cwd.text.trim();
    final signedIn = await runAcpProviderTerminalSignIn(
      context,
      ref,
      hostId: hostId,
      providerId: providerId,
      providerLabel: _providerDisplayLabel(providerId),
      workingDirectory: cwd,
      errorKind: errorKind,
    );
    if (!mounted) return;
    if (signedIn == null) {
      await _openHostTerminal();
      return;
    }
    if (signedIn) {
      if (failedKey != null && _selectedRecent != null) {
        await ref
            .read(acpSessionManagerProvider)
            .stopUnusedBridge(failedKey, stillWanted: _stillWanted);
        if (!mounted) return;
      }
      await _start(afterSignIn: true);
      return;
    }
    setState(() {
      _busy = false;
      _error = errorKind == AcpSessionErrorKind.keychainLocked
          ? 'Keychain unlock didn’t finish. Start the session to try again.'
          : 'Sign-in didn’t finish. Start the session to try again.';
    });
  }

  Future<AcpAuthenticationChoice?> _chooseAuthentication(
    AcpAuthenticationRequest request,
  ) {
    if (_fromShare && !_shareActive()) {
      return Future<AcpAuthenticationChoice?>.value();
    }
    _authChooserShown = true;
    // The sheet closes once the session is tracked; an agent that asks to
    // sign in later is answered over whatever is on screen.
    final host = mounted ? context : appNavigatorKey.currentContext;
    if (host == null) return Future<AcpAuthenticationChoice?>.value();
    return acpAuthenticationChooser(
      host,
      // Once the chat has the launch, nothing here acts on the provider's
      // own sign-in command; the chat's failure view offers it instead.
      offerProviderCommand:
          !_handedOff && acpTerminalAuthCommandFor(request.providerId) != null,
      onProviderCommand: () => _providerCommandRequested = true,
    )(request);
  }

  int? _connectionFor(int hostId) =>
      hostId == widget.initialHostId ? widget.connectionId : null;

  bool _checkConnection(int hostId) {
    final id = _connectionFor(hostId);
    if (id == null) return true;
    final session = ref.read(sshServiceProvider).getSession(id);
    if (session != null &&
        session.hostId == hostId &&
        !session.isClosing &&
        acpWindowOrigin(session) == _origin) {
      return true;
    }
    setState(() => _error = 'Reopen the sheet from the active workspace.');
    return false;
  }

  Future<SshConnectionResult> _ensureConnection(int hostId) async {
    if (_connectionFor(hostId) case final id?) {
      if (!_checkConnection(hostId)) {
        return SshConnectionResult(success: false, error: _error);
      }
      return SshConnectionResult(
        success: true,
        connectionId: id,
        reusedConnection: true,
      );
    }
    final knownHost = ref
        .read(allHostsProvider)
        .asData
        ?.value
        .where((host) => host.id == hostId)
        .firstOrNull;
    return ensureAcpHostConnection(context, ref, hostId, knownHost: knownHost);
  }

  Future<AcpSessionLaunchResult?> _launch({
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    bool reuseResolvedLaunch = false,
    ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    final hostId = _hostId;
    final providerId = _providerId;
    if (hostId == null || providerId == null || _stillWanted?.call() == false) {
      return null;
    }
    final manager = ref.read(acpSessionManagerProvider);
    final cwd = _cwd.text.trim().isEmpty ? '~' : _cwd.text.trim();
    final launchPreferences = await ref
        .read(hostCliLaunchPreferencesServiceProvider)
        .getPreferencesForHost(hostId);
    if (!mounted || _stillWanted?.call() == false) return null;

    final connection = await _ensureConnection(hostId);
    if (!mounted || _stillWanted?.call() == false) {
      return null;
    }
    if (!connection.success) {
      setState(
        () => _error =
            connection.error ?? 'Could not establish the SSH connection.',
      );
      return null;
    }

    AcpLaunchCommand? launchCommandOverride;
    AcpLaunchProfile? selectedProfile;
    final sshSession = connection.connectionId == null
        ? null
        : ref.read(sshServiceProvider).getSession(connection.connectionId!);
    final builtinProvider = acpBuiltinProviders
        .where((provider) => provider.id == providerId)
        .firstOrNull;
    final reusable = _lastResolvedLaunch;
    if (reuseResolvedLaunch &&
        reusable != null &&
        reusable.hostId == hostId &&
        reusable.providerId == providerId) {
      // Retrying after a terminal sign-in relaunches the exact program the
      // login just ran, without asking for the profile or adapter again.
      launchCommandOverride = reusable.override;
      selectedProfile = reusable.profile;
    } else if (sshSession != null && builtinProvider != null) {
      final launch = await resolveAcpRemoteProviderLaunch(
        context: context,
        session: sshSession,
        monkeyMux: ref.read(monkeyMuxServiceProvider),
        provider: builtinProvider,
        // Opening the terminal needs no sign-in command; without Pro it is
        // the only way on from a missing adapter.
        canUseTerminalCli: true,
        requireAgentManagementAccess: () => requireMonetizationFeatureAccess(
          context: context,
          ref: ref,
          feature: MonetizationFeature.agentManagement,
        ),
        startInYoloMode: launchPreferences.startInYoloMode,
        onProfileSelected: (profile) => selectedProfile = profile,
      );
      if (!mounted || launch == null || _stillWanted?.call() == false) {
        return null;
      }
      if (launch.terminal) {
        await _openHostTerminal();
        return null;
      }
      launchCommandOverride = launch.override;
    }
    final customProvider = _customProvider(providerId);
    // Reattaching to a recent session usually finds its agent still running,
    // which needs nothing from the host environment; the session switcher
    // and notifications reattach without the check too.
    final reattaching =
        _selectedRecent != null && _selectedAgentSession == null;
    if (customProvider != null && sshSession != null) {
      final problem = reattaching
          ? null
          : await checkAcpCustomAgentEnvironment(
              ref,
              sshSession,
              customProvider,
            );
      if (!mounted || _stillWanted?.call() == false) return null;
      final windowsProblem = sshSession.remoteIsWindows
          ? acpWindowsCustomLaunchProblem(
              label: customProvider.label,
              argv: customProvider.launchCommand.argv,
              providerId: customProvider.id,
            )
          : null;
      if (problem != null || windowsProblem != null) {
        setState(() => _error = problem ?? windowsProblem);
        return null;
      }
    }
    _lastResolvedLaunch = (
      hostId: hostId,
      providerId: providerId,
      override: launchCommandOverride,
      profile: selectedProfile,
    );

    // The folder field is hidden for a home-folder agent, so never fall back
    // to what it held.
    final fallbackCwd =
        customProvider?.cwdPolicy == AcpCustomProviderCwdPolicy.homeDirectory
        ? '~'
        : cwd;
    final agentSession = _selectedAgentSession;
    if (!_checkConnection(hostId)) return null;
    final connectionId = _connectionFor(hostId);
    if (customProvider != null && agentSession != null) {
      final sessionCwd = agentSession.cwd.trim();
      return manager.resumeProviderSession(
        connectionId: connectionId,
        stillWanted: _stillWanted,
        hostId: hostId,
        providerId: providerId,
        acpSessionId: agentSession.sessionId,
        cwd: sessionCwd.isEmpty ? fallbackCwd : sessionCwd,
        confirmInstall: _confirmInstall,
        chooseAuthentication: _chooseAuthentication,
        autoApprovePermissions: launchPreferences.startInYoloMode,
        replace: replace,
        // Re-send the roots the agent reported for this session alongside
        // the ones chosen here.
        workspace: _withListedDirectories(_workspace.options, agentSession),
        unarchiveFirst: agentSession.archived ?? false,
        onSessionPublished: onSessionPublished,
      );
    }

    final recent = _selectedRecent;
    var launchCwd = cwd;
    if (recent == null && _startsInWorktree) {
      final worktreeDirectory = await _launchWorktreeDirectory(
        hostId,
        providerId,
        sshSession,
      );
      if (!mounted ||
          worktreeDirectory == null ||
          _stillWanted?.call() == false) {
        return null;
      }
      if (!_checkConnection(hostId)) return null;
      launchCwd = worktreeDirectory;
    }
    final providerLabelOverride = formatAcpProfileProviderLabel(
      builtinProvider?.label,
      selectedProfile,
    );
    if (recent != null) {
      return manager.reconnectSession(
        connectionId: _connectionFor(recent.hostId),
        stillWanted: _stillWanted,
        hostId: recent.hostId,
        providerId: recent.providerId,
        bridgeId: recent.bridgeId,
        acpSessionId: recent.acpSessionId,
        cwd: recent.cwd ?? fallbackCwd,
        confirmInstall: _confirmInstall,
        chooseAuthentication: _chooseAuthentication,
        launchCommandOverride: launchCommandOverride,
        providerLabelOverride: providerLabelOverride,
        autoApprovePermissions: launchPreferences.startInYoloMode,
        replace: replace,
        workspace: _workspace.options,
        onSessionPublished: onSessionPublished,
      );
    }
    return manager.startNewSession(
      connectionId: connectionId,
      stillWanted: _stillWanted,
      hostId: hostId,
      providerId: providerId,
      cwd: launchCwd,
      confirmInstall: _confirmInstall,
      chooseAuthentication: _chooseAuthentication,
      launchCommandOverride: launchCommandOverride,
      providerLabelOverride: providerLabelOverride,
      autoApprovePermissions: launchPreferences.startInYoloMode,
      replace: replace,
      workspace: _newSessionWorkspace(hostId, providerId),
      onSessionPublished: onSessionPublished,
    );
  }

  static AcpSessionWorkspaceOptions _withListedDirectories(
    AcpSessionWorkspaceOptions options,
    AcpSessionInfo session,
  ) => AcpSessionWorkspaceOptions(
    instructions: options.instructions,
    systemPromptMode: options.systemPromptMode,
    mcpServerIds: options.mcpServerIds,
    additionalDirectories: <String>{
      ...options.additionalDirectories,
      ...session.additionalDirectories,
    }.toList(growable: false),
  );

  /// The approved custom agent with [providerId], when one is selected.
  AcpCustomProviderDefinition? _customProvider(String? providerId) => ref
      .read(acpProvidersProvider)
      .asData
      ?.value
      .whereType<AcpCustomProviderDefinition>()
      .firstWhereOrNull((provider) => provider.id == providerId);

  Future<AcpCustomAgentSessionListing?> _listAgentSessions(
    String definitionId,
  ) async {
    final hostId = _hostId;
    if (hostId == null) return null;
    if (_fromShare) {
      _launchRoute ??= ModalRoute.of(context);
      if (!_shareActive()) return null;
    }
    // Listing starts the agent, so act on the stored definition, not the
    // copy this sheet was built with.
    final definition = await ref
        .read(acpCustomProviderLookupProvider)
        .getCustomProvider(definitionId);
    if (!mounted || _stillWanted?.call() == false) return null;
    if (definition == null || !definition.isCommandApproved) {
      return const AcpCustomAgentSessionListing(
        AcpCustomAgentSessionListStatus.notApproved,
      );
    }
    final connection = await _ensureConnection(hostId);
    final connectionId = connection.connectionId;
    if (!mounted ||
        !connection.success ||
        connectionId == null ||
        _stillWanted?.call() == false) {
      return null;
    }
    final session = ref.read(sshServiceProvider).getSession(connectionId);
    if (session == null) return null;
    return ref
        .read(acpCustomProviderHostServiceProvider)
        .listSessions(session, definition, stillWanted: _stillWanted);
  }

  Future<void> _start({bool afterSignIn = false}) async {
    if (_fromShare) {
      _launchRoute ??= ModalRoute.of(context);
      if (!_shareActive()) return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    _authChooserShown = false;
    _providerCommandRequested = false;
    final manager = ref.read(acpSessionManagerProvider);
    final prompt = _initialPrompt;
    final outcome = Completer<AcpSessionLaunchResult?>();
    _handedOff = false;
    // The chat opens as soon as the session is tracked, as from anywhere
    // else: the sheet closes, the first prompt waits in the session's queue,
    // and the chat shows how its setup ends.
    void handOff(AcpSessionKey key) {
      if (_handedOff) return;
      _handedOff = true;
      _settleStarted(key, manager: manager, prompt: prompt);
      if (mounted) {
        final result = AcpNativeLaunch(key: key, outcome: outcome.future);
        AcpLaunchScope.complete(context, result);
      }
    }

    Future<AcpSessionLaunchResult?> launchAndSettle({
      List<AcpSessionKey> replace = const <AcpSessionKey>[],
      bool reuseResolvedLaunch = false,
    }) async {
      final result = await _launch(
        replace: replace,
        reuseResolvedLaunch: reuseResolvedLaunch,
        // The share picker cannot enter a provisional chat. Keep its form
        // alive to handle sign-in until setup returns a named session.
        onSessionPublished: _fromShare ? null : handOff,
      );
      if (result case AcpSessionLaunchStarted(:final key)) {
        _settleStarted(key, manager: manager, prompt: prompt);
      }
      return result;
    }

    try {
      final result = await runAcpLaunchWithConcurrencyResolution(
        context,
        ref,
        isCurrent: _stillWanted,
        launch: (replace) => launchAndSettle(
          replace: replace,
          reuseResolvedLaunch: replace.isEmpty && afterSignIn,
        ),
      );
      outcome.complete(result);
      // Its chat has it from here.
      if (_handedOff || !mounted || _stillWanted?.call() == false) {
        return;
      }
      switch (result) {
        case AcpSessionLaunchStarted(:final key):
          // Already running, so it was never set up here.
          AcpLaunchScope.complete(
            context,
            AcpNativeLaunch(key: key, outcome: outcome.future),
          );
        case AcpSessionLaunchFailed(
          :final key,
          :final error,
          terminalAuthentication: final terminalSignIn?,
        ):
          final signedIn = await runAcpTerminalSignIn(
            context,
            ref,
            terminalSignIn,
          );
          if (!mounted) return;
          if (signedIn) {
            // The login is out-of-band: start over with a fresh bridge so the
            // agent is reconnected and reinitialized. A failed resume leaves
            // the recent session's agent running with its old credentials,
            // so stop it and let the retry resume into a new one.
            if (key != null && _selectedRecent != null) {
              await ref
                  .read(acpSessionManagerProvider)
                  .stopUnusedBridge(key, stillWanted: _stillWanted);
              if (!mounted) return;
            }
            await _start(afterSignIn: true);
            return;
          }
          setState(() {
            _busy = false;
            _error = error.kind.requiresAuthentication
                ? 'Sign-in didn’t finish. Start the session to try again.'
                : error.message;
          });
        case AcpSessionLaunchFailed(:final key, :final error):
          await _handleFailure(error, failedKey: key);
          if (mounted && _busy) {
            setState(() => _busy = false);
          }
        case AcpSessionLaunchBlocked():
        case null:
          setState(() => _busy = false);
      }
    } on Object {
      if (!outcome.isCompleted) outcome.complete(null);
      if (mounted && !_handedOff) {
        setState(() {
          _busy = false;
          _error = 'Could not start the session. Try again.';
        });
      }
    } finally {
      // An inactive app may resume with this sheet still mounted. The
      // invalidated operation must not leave it busy or block Back.
      if (_fromShare && mounted && _busy && !_shareActive()) {
        setState(() => _busy = false);
      }
      // A started launch has already settled its worktree. Anything else
      // leaves no worktree behind, and a later start creates a fresh one.
      _abandonPendingWorktree();
    }
  }

  Future<void> _handleFailure(
    AcpSessionError error, {
    AcpSessionKey? failedKey,
  }) async {
    final providerId = _providerId;
    switch (error.kind) {
      case AcpSessionErrorKind.keychainLocked:
        if (providerId != null) {
          await _showAuthRequired(
            providerId,
            keychainLocked: true,
            failedKey: failedKey,
          );
        }
      case AcpSessionErrorKind.authenticationRequired:
        if (providerId != null && _providerCommandRequested) {
          await _openTerminalForAuth(
            providerId,
            errorKind: error.kind,
            failedKey: failedKey,
          );
        } else if (_authChooserShown) {
          // The agent's own methods were offered; don't stack a second prompt.
          setState(
            () => _error = 'Sign in to the agent to start this session.',
          );
        } else if (providerId != null) {
          await _showAuthRequired(
            providerId,
            keychainLocked: false,
            failedKey: failedKey,
          );
        }
      default:
        setState(() => _error = error.message);
    }
  }

  Future<void> _showAuthRequired(
    String providerId, {
    required bool keychainLocked,
    AcpSessionKey? failedKey,
  }) async {
    final errorKind = keychainLocked
        ? AcpSessionErrorKind.keychainLocked
        : AcpSessionErrorKind.authenticationRequired;
    final hasCommand =
        acpTerminalAuthCommandFor(providerId, errorKind: errorKind) != null;
    final confirmed = await showAcpLaunchDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          keychainLocked ? 'Unlock Mac keychain' : 'Sign in required',
        ),
        content: Text(
          keychainLocked
              ? hasCommand
                    ? 'This agent’s credentials are in the locked Mac login '
                          'keychain. Run the unlock command in a terminal and '
                          'enter the Mac password there. MonkeySSH never '
                          'reads or stores the password.'
                    : 'This agent’s credentials are in the locked Mac login '
                          'keychain. Open a terminal and enter the Mac '
                          'password there, then start the session again. '
                          'MonkeySSH never reads or stores the password.'
              : hasCommand
              ? 'This agent needs you to sign in first. Complete its sign-in '
                    'flow in an interactive terminal, then this session will '
                    'start automatically. MonkeySSH never stores third-party '
                    'credentials.'
              : 'This agent needs you to sign in first. Open a terminal to '
                    'complete its sign-in flow, then start the session again. '
                    'MonkeySSH never stores third-party credentials.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(
              !hasCommand
                  ? 'Open Terminal'
                  : keychainLocked
                  ? 'Unlock keychain'
                  : 'Sign in in terminal',
            ),
          ),
        ],
      ),
    );
    if ((confirmed ?? false) && mounted) {
      await _openTerminalForAuth(
        providerId,
        errorKind: errorKind,
        failedKey: failedKey,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final hostsAsync = ref.watch(allHostsProvider);
    final providersAsync = ref.watch(acpProvidersProvider);
    final hosts = hostsAsync.asData?.value;
    final providers = providersAsync.asData?.value;
    if (hosts != null && providers != null) {
      _scheduleDefaults(hosts, providers);
    } else if (!_defaultsScheduled &&
        !hostsAsync.isLoading &&
        !providersAsync.isLoading) {
      _scheduleDefaults(
        hosts ?? const <Host>[],
        providers ?? const <AcpProvider>[],
      );
    }
    final hostId = _hostId;
    final hidden = hostId == null
        ? null
        : ref.watch(hiddenAgentToolsProvider(hostId)).asData?.value;
    final visibleProviders = providersAsync.whenData(
      (all) => hidden == null
          ? const <AcpProvider>[]
          : _visibleProviders(all, hidden),
    );
    final selectedHidden =
        hidden == null ||
        (_providerId != null &&
            hidden.contains(
              agentLaunchToolForBuiltinAcpProviderId(_providerId!),
            ));
    final controlsDisabled = _busy || _loadingDefaults;
    final lockedHostUnavailable =
        widget.lockHost &&
        (hosts == null ||
            !hosts.any((host) => host.id == widget.initialHostId));
    final lockedProviderUnavailable =
        widget.lockProvider &&
        (providers == null ||
            !providers.any(
              (provider) => provider.id == widget.initialProviderId,
            ));
    final lockedContextUnavailable =
        lockedHostUnavailable || lockedProviderUnavailable;
    final selectedCustom = providers
        ?.whereType<AcpCustomProviderDefinition>()
        .firstWhereOrNull((provider) => provider.id == _providerId);
    final sessionOptions = selectedHidden ? null : _selectedSessionOptions();
    final supportsSystemPromptOverride =
        _hostId != null &&
        _providerId != null &&
        ref.watch(
          acpSessionManagerStateProvider.select((stateAsync) {
            final sessions = stateAsync.asData?.value.sessions;
            if (sessions == null) return false;
            return sessions.any(
              (session) =>
                  session.key.hostId == _hostId &&
                  session.key.providerId == _providerId &&
                  session.isLive &&
                  session.capabilities.session.systemPromptOverride,
            );
          }),
        );
    _lastSupportsSystemPromptOverride = supportsSystemPromptOverride;
    _scheduleSavedSystemPromptModeSync(
      supportsSystemPromptOverride: supportsSystemPromptOverride,
    );

    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return PopScope(
      // Block dismissal (back gesture / predictive pop) while a launch is in
      // flight so an in-progress connect/start can't be interrupted or leave
      // the sheet updating state after it is gone.
      canPop: !_busy,
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(
                  FluttyTheme.spacingLg,
                  0,
                  FluttyTheme.spacingLg,
                  FluttyTheme.spacingMd,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'new agent session',
                      style: FluttyTheme.displayMono(
                        fontSize: 18,
                        color: colorScheme.onSurface,
                      ),
                    ),
                    if (_loadingDefaults) ...[
                      const SizedBox(height: FluttyTheme.spacingSm),
                      const LinearProgressIndicator(),
                    ],
                    const SizedBox(height: FluttyTheme.spacingMd),
                    _sectionLabel(context, 'Host'),
                    hostsAsync.when(
                      data: (hosts) {
                        if (hosts.isEmpty) {
                          return const Padding(
                            padding: EdgeInsets.symmetric(
                              vertical: FluttyTheme.spacingSm,
                            ),
                            child: Text('Add a host first to launch an agent.'),
                          );
                        }
                        if (widget.lockHost) {
                          final host = hosts.firstWhereOrNull(
                            (candidate) => candidate.id == _hostId,
                          );
                          return InputDecorator(
                            decoration: const InputDecoration(
                              prefixIcon: Icon(Icons.dns_outlined),
                            ),
                            child: Text(
                              host?.label ?? 'Current MonkeyMux host',
                              style: FluttyTheme.monoStyle.copyWith(
                                fontSize: 14,
                                color: colorScheme.onSurface,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          );
                        }
                        final items = <DropdownMenuItem<int>>[
                          for (final host in hosts)
                            DropdownMenuItem<int>(
                              value: host.id,
                              child: Text(
                                host.label,
                                style: FluttyTheme.monoStyle.copyWith(
                                  fontSize: 14,
                                  color: colorScheme.onSurface,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ];
                        return DropdownButtonFormField<int>(
                          initialValue: _hostId,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            hintText: 'Choose a host',
                          ),
                          items: items,
                          // The closed field lays out an IndexedStack with
                          // one child per host. Its width is fixed, so only
                          // the selected label needs to be measured.
                          selectedItemBuilder: (context) => [
                            for (final item in items)
                              if (item.value == _hostId)
                                item
                              else
                                const SizedBox.shrink(),
                          ],
                          onChanged: controlsDisabled
                              ? null
                              : (value) => unawaited(
                                  _selectHost(
                                    value,
                                    hosts,
                                    providers ?? const <AcpProvider>[],
                                  ),
                                ),
                        );
                      },
                      loading: () => const Padding(
                        padding: EdgeInsets.all(FluttyTheme.spacingMd),
                        child: LinearProgressIndicator(),
                      ),
                      error: (_, _) => Row(
                        children: [
                          const Expanded(child: Text('Could not load hosts.')),
                          TextButton(
                            onPressed: () => ref.invalidate(allHostsProvider),
                            child: const Text('Retry'),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: FluttyTheme.spacingMd),
                    _sectionLabel(context, 'Provider'),
                    visibleProviders.when(
                      data: (providers) => widget.lockProvider
                          ? _buildLockedProvider(providers)
                          : _buildProviderPicker(providers),
                      loading: () => const Padding(
                        padding: EdgeInsets.all(FluttyTheme.spacingMd),
                        child: LinearProgressIndicator(),
                      ),
                      error: (_, _) => Row(
                        children: [
                          const Expanded(
                            child: Text('Could not load providers.'),
                          ),
                          TextButton(
                            onPressed: () =>
                                ref.invalidate(acpProvidersProvider),
                            child: const Text('Retry'),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: FluttyTheme.spacingMd),
                    ..._buildWorkingDirectory(
                      context,
                      disabled: controlsDisabled,
                    ),
                    _buildPresetOptions(context, disabled: controlsDisabled),
                    AcpSessionWorkspaceSection(
                      controller: _workspace,
                      supportsSystemPromptOverride:
                          supportsSystemPromptOverride,
                      loadInstructionsEntry:
                          _hostId == null || _startsInWorktree
                          ? null
                          : () => ref
                                .read(acpSessionManagerProvider)
                                .loadWorkspaceInstructionsEntry(
                                  _hostId!,
                                  _instructionsTargetCwd,
                                ),
                      enabled: !controlsDisabled,
                    ),
                    if (sessionOptions != null)
                      AcpNewSessionOptionsSection(
                        key: ValueKey(
                          'acp-new-session-options-$_hostId-$_providerId',
                        ),
                        controller: sessionOptions,
                        enabled: !controlsDisabled,
                      ),
                    if (!selectedHidden) _buildRecentSessions(),
                    if (selectedCustom != null && _hostId != null)
                      AcpCustomAgentSessions(
                        key: ValueKey(
                          'custom-agent-sessions-${selectedCustom.id}',
                        ),
                        definition: selectedCustom,
                        hostId: _hostId!,
                        enabled: !controlsDisabled,
                        selected: _selectedAgentSession,
                        onSelected: (session) {
                          setState(() {
                            _selectedAgentSession = session;
                            if (session != null) _selectedRecent = null;
                          });
                          _workspace.resetInstructions();
                          _lastSyncedModeTarget = null;
                          if (session != null) _workspace.clearRecent();
                        },
                        loadSessions: () =>
                            _listAgentSessions(selectedCustom.id),
                      ),
                  ],
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: colorScheme.outlineVariant),
                ),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    FluttyTheme.spacingLg,
                    FluttyTheme.spacingSm,
                    FluttyTheme.spacingLg,
                    FluttyTheme.spacingMd,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_error != null) ...[
                        Row(
                          children: [
                            Icon(
                              Icons.error_outline,
                              size: 18,
                              color: colorScheme.error,
                            ),
                            const SizedBox(width: FluttyTheme.spacingSm),
                            Expanded(
                              child: Text(
                                _error!,
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(color: colorScheme.error),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: FluttyTheme.spacingSm),
                      ],
                      FilledButton.icon(
                        onPressed:
                            (controlsDisabled ||
                                lockedContextUnavailable ||
                                selectedHidden ||
                                _hostId == null ||
                                _providerId == null)
                            ? null
                            : _start,
                        icon: _busy
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.play_arrow_rounded),
                        label: Text(
                          _selectedRecent != null ||
                                  _selectedAgentSession != null
                              ? 'Resume session'
                              : 'Start session',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The working directory field, or, while the start creates a worktree,
  /// the repository the worktree is made from: the agent's folder is not
  /// known until then. A home-folder custom agent shows the folder it will
  /// use instead.
  List<Widget> _buildWorkingDirectory(
    BuildContext context, {
    required bool disabled,
  }) {
    if (_providerStartsInHome) {
      return [
        _sectionLabel(context, 'Working directory'),
        _buildHomeFolderRow(),
      ];
    }
    final preset = _selectedPreset;
    final repository = _startsInWorktree
        ? preset?.worktree?.resolveRepositoryPath(preset.workingDirectory)
        : null;
    if (repository == null) {
      return [
        _sectionLabel(context, 'Working directory'),
        TextField(
          key: const Key('acp-new-session-cwd-field'),
          controller: _cwd,
          enabled: !disabled,
          autocorrect: false,
          enableSuggestions: false,
          style: FluttyTheme.monoStyle,
          onChanged: (_) {
            _cwdEdited = true;
            _workspace.resetInstructions();
            _lastSyncedModeTarget = null;
            _syncSavedSystemPromptMode(
              supportsSystemPromptOverride: _lastSupportsSystemPromptOverride,
            );
          },
          decoration: const InputDecoration(hintText: '~'),
        ),
      ];
    }
    return [
      _sectionLabel(context, 'Repository'),
      // Read-only: the preset sets it. The resting field look keeps it in
      // the system, and the lock says it cannot be typed into.
      InputDecorator(
        key: const Key('acp-new-session-worktree-repository'),
        decoration: const InputDecoration(
          suffixIcon: Icon(Icons.lock_outline, size: 18),
        ),
        child: Text(
          repository,
          style: FluttyTheme.monoStyle.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ];
  }

  /// Worktree and initial-prompt switches from the host's agent preset,
  /// shown only when starting a new session.
  Widget _buildPresetOptions(BuildContext context, {required bool disabled}) {
    final preset = _selectedPreset;
    if (preset == null || _resuming) {
      return const SizedBox.shrink();
    }
    final worktree = preset.worktree;
    final prompt = widget.allowPresetPrompt
        ? preset.initialPrompt?.trim() ?? ''
        : '';
    if (worktree == null && prompt.isEmpty) {
      return const SizedBox.shrink();
    }
    final windowsHost = worktree != null && _hostKnownWindows;
    final startsInHome = worktree != null && _providerStartsInHome;
    final worktreeUnavailable = windowsHost || startsInHome;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: FluttyTheme.spacingMd),
        _sectionLabel(context, 'Host preset'),
        if (worktree != null)
          SwitchListTile(
            key: const Key('acp-new-session-worktree-switch'),
            contentPadding: EdgeInsets.zero,
            secondary: const Icon(Icons.account_tree_outlined),
            title: const Text('Start in a new git worktree'),
            // The repository shows in the field above while this is on.
            subtitle: Text(
              windowsHost
                  ? 'Worktree launches need a macOS or Linux host.'
                  : startsInHome
                  ? 'This agent always starts in your home folder.'
                  : 'A new branch from ${worktree.effectiveBaseRef}, in its '
                        'own folder.',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            value: _useWorktree && !worktreeUnavailable,
            onChanged: disabled || worktreeUnavailable
                ? null
                : (value) {
                    setState(() => _useWorktree = value);
                    _workspace.resetInstructions();
                    _lastSyncedModeTarget = null;
                  },
          ),
        if (prompt.isNotEmpty)
          SwitchListTile(
            key: const Key('acp-new-session-initial-prompt-switch'),
            contentPadding: EdgeInsets.zero,
            secondary: const Icon(Icons.chat_bubble_outline),
            title: const Text('Send the preset prompt'),
            subtitle: Text(
              prompt,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            value: _sendInitialPrompt,
            onChanged: disabled
                ? null
                : (value) => setState(() => _sendInitialPrompt = value),
          ),
      ],
    );
  }

  Widget _buildLockedProvider(List<AcpProvider> providers) {
    final provider = providers.firstWhereOrNull(
      (candidate) => candidate.id == _providerId,
    );
    return InputDecorator(
      decoration: const InputDecoration(
        prefixIcon: Icon(Icons.smart_toy_outlined),
      ),
      child: Text(
        provider?.label ?? 'Agent provider unavailable',
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  static const _primaryProviderCount = 4;

  Widget _buildProviderPicker(List<AcpProvider> providers) {
    final selectable = [
      for (final provider in providers)
        if (!provider.isDeprecated || provider.id == _providerId) provider,
    ];
    if (selectable.isEmpty && _hostId != null && !_loadingDefaults) {
      return const Text(
        'No agents available. Check Agent Management on this host.',
      );
    }
    final selectedProvider = selectable.firstWhereOrNull(
      (provider) => provider.id == _providerId,
    );
    final visible = <AcpProvider>[];
    final overflow = <AcpProvider>[];
    for (var i = 0; i < selectable.length; i++) {
      final provider = selectable[i];
      if (_showAllProviders ||
          i < _primaryProviderCount ||
          provider.id == _providerId ||
          provider.isCustom) {
        visible.add(provider);
      } else {
        overflow.add(provider);
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: FluttyTheme.spacingSm,
          runSpacing: FluttyTheme.spacingSm,
          children: [
            for (final provider in visible)
              _ProviderChip(
                key: ValueKey('provider-${provider.id}'),
                provider: provider,
                selected: provider.id == _providerId,
                onSelected: (_busy || _loadingDefaults)
                    ? null
                    : () {
                        setState(() {
                          _providerId = provider.id;
                          _selectedRecent = null;
                          _selectedAgentSession = null;
                        });
                        _workspace
                          ..clearRecent()
                          ..resetInstructions();
                        _lastSyncedModeTarget = null;
                      },
              ),
          ],
        ),
        if (selectedProvider?.deprecationNotice case final notice?)
          Padding(
            padding: const EdgeInsets.only(top: FluttyTheme.spacingXs),
            child: Text(
              notice,
              key: const ValueKey('acp-provider-deprecation-notice'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        if (overflow.isNotEmpty ||
            (_showAllProviders && selectable.length > _primaryProviderCount))
          Padding(
            padding: const EdgeInsets.only(top: FluttyTheme.spacingXs),
            child: TextButton.icon(
              key: const ValueKey('acp-toggle-more-providers'),
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                minimumSize: const Size(44, 36),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () =>
                  setState(() => _showAllProviders = !_showAllProviders),
              icon: Icon(
                _showAllProviders
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                size: 18,
              ),
              label: Text(
                _showAllProviders
                    ? 'Show fewer providers'
                    : 'More providers (${overflow.length})',
              ),
            ),
          ),
      ],
    );
  }

  /// The folder a home-folder agent will use: home for a new session, the
  /// session's own folder for a resume, as [_launch] passes them.
  Widget _buildHomeFolderRow() {
    final agentSession = _selectedAgentSession;
    final recent = _selectedRecent;
    final resumeFolder = agentSession != null
        ? agentSession.cwd.trim()
        : recent?.cwd?.trim();
    final resuming = agentSession != null || recent != null;
    return InputDecorator(
      key: const ValueKey('custom-agent-home-folder'),
      decoration: InputDecoration(
        helperText: resuming
            ? 'Resumes in the session’s own folder.'
            : 'New sessions start in your home folder.',
      ),
      child: Text(
        resumeFolder == null || resumeFolder.isEmpty ? '~' : resumeFolder,
        style: FluttyTheme.monoStyle,
      ),
    );
  }

  Widget _buildRecentSessions() {
    final hostId = _hostId;
    final providerId = _providerId;
    if (hostId == null || providerId == null) {
      return const SizedBox.shrink();
    }
    return FutureBuilder<List<AcpRecentSessionRef>>(
      future: _recents,
      builder: (context, snapshot) {
        final recents = (snapshot.data ?? const <AcpRecentSessionRef>[])
            .where((r) => r.hostId == hostId && r.providerId == providerId)
            .toList(growable: false);
        if (recents.isEmpty) {
          return const SizedBox.shrink();
        }
        for (final recent in recents) {
          _recentRefs[recent.key.value] = recent;
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: FluttyTheme.spacingMd),
            _sectionLabel(context, 'Resume a recent session'),
            // While one of a custom agent's listed sessions is chosen, no row
            // here is selected: "Start a new session" would contradict it.
            RadioGroup<Object?>(
              groupValue:
                  _selectedRecent ??
                  (_selectedAgentSession == null ? _newSessionChoice : null),
              onChanged: (value) {
                if (_busy) {
                  return;
                }
                final recent = value is AcpRecentSessionRef ? value : null;
                setState(() {
                  _selectedRecent = recent;
                  _selectedAgentSession = null;
                });
                // A resumed session re-sends its own MCP servers and
                // directories; starting fresh restores the defaults.
                if (recent == null) {
                  _workspace.clearRecent();
                } else {
                  _workspace.applyRecent(recent.workspace);
                }
                _lastSyncedModeTarget = null;
              },
              child: Column(
                children: [
                  const RadioListTile<Object?>(
                    key: ValueKey('recent-session-new'),
                    value: _newSessionChoice,
                    title: Text('Start a new session'),
                    contentPadding: EdgeInsets.zero,
                  ),
                  for (final recent in recents)
                    AcpSessionStatusRequest(
                      key: ValueKey('recent-session-${recent.key.value}'),
                      lookup: _recentStatus,
                      sessionId: recent.key.value,
                      builder: (context, open) => RadioListTile<Object?>(
                        value: recent,
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          recent.title?.trim().isNotEmpty ?? false
                              ? recent.title!
                              : 'Resume ${acpCwdSummary(recent.cwd)}',
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: AcpSessionOpenPrefixed(
                          open: open,
                          style: FluttyTheme.monoStyle,
                          child: Text(
                            'last active '
                            '${acpRelativeTime(recent.lastActivityAt)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: FluttyTheme.monoStyle,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _sectionLabel(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.only(bottom: FluttyTheme.spacingXs),
    child: Text(text, style: Theme.of(context).textTheme.labelLarge),
  );
}

class _ProviderChip extends StatelessWidget {
  const _ProviderChip({
    required this.provider,
    required this.selected,
    required this.onSelected,
    super.key,
  });

  final AcpProvider provider;
  final bool selected;
  final VoidCallback? onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final selectedInk =
        theme.chipTheme.secondaryLabelStyle?.color ?? scheme.onPrimary;
    final iconColor = selected ? selectedInk : scheme.onSurfaceVariant;
    return InputChip(
      label: Text(provider.label),
      selected: selected,
      showCheckmark: false,
      onSelected: onSelected == null ? null : (_) => onSelected!(),
      avatar: AgentToolIcon(
        toolName: provider.isCustom ? null : provider.label,
        size: 18,
        color: iconColor,
        fallbackIcon: provider.isCustom
            ? Icons.terminal
            : Icons.smart_toy_outlined,
      ),
    );
  }
}
