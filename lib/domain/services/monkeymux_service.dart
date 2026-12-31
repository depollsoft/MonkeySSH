import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/agent_catalog.dart';
import '../models/agent_launch_preset.dart';
import '../models/monkeymux_acp_bridge.dart';
import '../models/remote_multiplexer.dart';
import '../models/terminal_backend.dart';
import '../models/terminal_chat_bridge.dart';
import '../models/terminal_program_status.dart';
import '../models/terminal_progress.dart';
import '../models/terminal_theme.dart';
import '../models/tmux_state.dart';
import '../models/window_linked_artifact.dart';
import 'diagnostics_log_service.dart';
import 'monkeymux_installer_service.dart';
import 'monkeymux_window_layout.dart';
import 'remote_file_service.dart' show shellEscapePosix;
import 'remote_multiplexer_service.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'tmux_service.dart';
import 'user_engagement.dart';
import 'windows_remote_powershell.dart';

part 'monkeymux_service_acp_stream.dart';
part 'monkeymux_service_demo.dart';

typedef _MonkeyMuxAgentSessionMetadata = ({
  AgentLaunchTool tool,
  String sessionId,
  int? processPid,
  String? title,
  AgentSessionConfidence confidence,
  TmuxAgentLaunchProfile? launchProfile,
});

const _oneShotControlResponseTimeout = Duration(seconds: 10);
const _oneShotRunCommandResponseTimeout = Duration(seconds: 25);
const _monkeyMuxSessionStdinCloseTimeout = Duration(milliseconds: 250);

/// Last-resort deadline for a shared window-list query.
///
/// The in-flight request is handed to every later caller, so a query that never
/// settles would pin the window switcher on a spinner for the rest of the
/// connection instead of retrying.
const _windowListWatchdogTimeout = Duration(seconds: 30);

/// Deadline for opening the shared control channel.
///
/// An SSH channel open carries no deadline of its own, so a wedged open would
/// otherwise leave every later command awaiting the same dead start attempt.
/// Capability advertised by MonkeyMux servers whose `run_command` handler
/// accepts `stdin`, `timeoutMs`, and `keepPartialOutput`.
const monkeyMuxRunCommandOptionsCapability = 'run-command-options-v1';

/// Capability advertised by MonkeyMux servers whose `run_command` handler
/// accepts `streamOutput` and `stdoutOnly` and emits incremental
/// `command_chunk` frames before the final `command_output` reply.
const monkeyMuxRunCommandStreamCapability = 'run-command-stream-v1';

/// Capability advertised by MonkeyMux servers whose Windows `run_command`
/// handler passes raw `cmd.exe` command lines without escaping double quotes.
const monkeyMuxRunCommandWindowsRawCmdCapability =
    'run-command-windows-raw-cmd-v1';

/// Capability advertised by MonkeyMux servers that support workspace
/// orchestrator MCP tools and live `set_orchestrator_mcp` control updates.
const monkeyMuxOrchestratorMcpCapability = 'orchestrator-mcp-v1';

/// Minimum MonkeyMux helper version that accepts `--orchestrator-mcp on|off`
/// and `set-orchestrator-mcp on|off`.
const _monkeyMuxMinOrchestratorMcpVersion = (0, 1, 300);

(int, int, int)? _parseMonkeyMuxSemver(String? version) {
  final trimmed = version?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (!_monkeyMuxHelperVersionPattern.hasMatch(trimmed)) return null;
  final parts = trimmed.split('.');
  if (parts.length < 3) return null;
  final major = int.tryParse(parts[0]);
  final minor = int.tryParse(parts[1]);
  final patch = int.tryParse(parts[2].split(RegExp('[^0-9]')).first);
  if (major == null || minor == null || patch == null) return null;
  return (major, minor, patch);
}

int _compareMonkeyMuxSemver((int, int, int) a, (int, int, int) b) {
  if (a.$1 != b.$1) return a.$1.compareTo(b.$1);
  if (a.$2 != b.$2) return a.$2.compareTo(b.$2);
  return a.$3.compareTo(b.$3);
}

/// Whether a MonkeyMux helper reporting [version] supports the
/// `--orchestrator-mcp` CLI flag and `set-orchestrator-mcp` subcommand.
bool monkeyMuxVersionSupportsOrchestratorMcp(String? version) {
  final parsed = _parseMonkeyMuxSemver(version);
  if (parsed == null) return false;
  return _compareMonkeyMuxSemver(parsed, _monkeyMuxMinOrchestratorMcpVersion) >=
      0;
}

/// The boolean remains false for older peers when a preference read fails.
typedef MonkeyMuxOrchestratorPolicy = ({bool? enabled, bool unverified});

String _orchestratorMode(bool enabled, bool unverified, String? version) {
  if (!unverified) return enabled ? 'on' : 'off';
  final parsed = _parseMonkeyMuxSemver(version);
  return parsed != null && _compareMonkeyMuxSemver(parsed, (0, 1, 322)) >= 0
      ? 'unverified'
      : 'off';
}

/// Capability advertised by MonkeyMux servers that support atomic in-place
/// terminal window restarts (`restart_window`) and in-place ACP bridge
/// replacement (`replaceBridgeId` on `start_acp_bridge`).
const monkeyMuxWindowRestartCapability = 'window-restart';

/// Capability advertised by MonkeyMux servers that support atomic in-place
/// terminal-to-native-chat promotion (`promote_window_to_acp`) and native-chat
/// demotion (`demote_acp_window_to_terminal`) preserving the `@N` window ID.
const monkeyMuxWindowPromoteDemoteCapability = 'window-promote-demote-v1';

/// Capability advertised by MonkeyMux servers that support agent-reported
/// linked artifacts (`report_artifact` / `remove_artifact`) on windows.
const monkeyMuxWindowArtifactsCapability = 'window-artifacts-v1';

/// Maximum per-command timeout accepted by MonkeyMux `run_command`.
const monkeyMuxMaxRunCommandTimeout = Duration(seconds: 120);

const _controlChannelOpenTimeout = Duration(seconds: 20);

var _controlRequestSequence = 0;

/// Returns a process-unique id for a MonkeyMux control request.
///
/// Raw microsecond timestamps are not unique: two commands created in the same
/// microsecond collided in the pending-request map, so the overwritten request
/// never received a response and stalled its caller forever.
String _nextControlRequestId() =>
    '${DateTime.now().microsecondsSinceEpoch}-${_controlRequestSequence++}';

/// MonkeyMux-backed implementation of [RemoteMultiplexerService].
final monkeyMuxServiceProvider = Provider<MonkeyMuxService>((ref) {
  final titleViewers = ref.watch(windowTitleViewersProvider);
  final service = MonkeyMuxService(
    installer: ref.watch(monkeyMuxInstallerServiceProvider),
    titleViewers: titleViewers,
  );
  final shown = Listenable.merge([
    UserEngagementMonitor.instance.level,
    titleViewers,
  ])..addListener(service.syncWhatIsShown);
  ref.onDispose(() => shown.removeListener(service.syncWhatIsShown));
  return service;
});

/// Emits window lifecycle updates for native chats and notifications.
final monkeyMuxSessionWindowStatesProvider =
    Provider<Stream<MonkeyMuxSessionWindowState>>((ref) {
      final ssh = ref.watch(sshServiceProvider);
      final tracker = MonkeyMuxWindowTracker(
        isListed: (hostId, bridgeId) =>
            MonkeyMuxService.cachedWindowForAcpBridge(
              ssh
                  .getSessionsForHost(hostId)
                  .map((session) => session.connectionId),
              bridgeId,
              includePrevious: true,
            ) !=
            null,
      );
      final sessions = ref.watch(activeSessionsProvider.notifier);
      ref
        ..onDispose(sessions.addLifecycleListener(tracker.handleSessionEvent))
        ..onDispose(tracker.dispose);
      return tracker.states;
    });

/// Reconciles missed closes once for all listeners. The terminal needs to
/// dismiss the same chat the lifecycle service releases, even if the close
/// happened while this device was disconnected.
class MonkeyMuxWindowTracker {
  /// [isListed] checks the host's other connections before inferring a close.
  MonkeyMuxWindowTracker({
    required bool Function(int hostId, String bridgeId) isListed,
    Stream<MonkeyMuxSessionWindowState>? source,
  }) : _isListed = isListed {
    _subscription = (source ?? MonkeyMuxService._sessionWindowStates.stream)
        .listen(_onState);
  }

  final bool Function(int hostId, String bridgeId) _isListed;
  late final StreamSubscription<MonkeyMuxSessionWindowState> _subscription;
  final _updates = StreamController<MonkeyMuxSessionWindowState>.broadcast(
    sync: true,
  );

  // The connection cache goes away on disconnect. Keep only bridge
  // identities across that gap, by host and workspace.
  final _windowBridges = <(int, String), Map<String, String>>{};
  // Each missing bridge can have several witnesses. A new list supersedes
  // only that connection's report. Keep the daemon ID for close routing.
  final _omissions = <(int, String, String), Map<int, String?>>{};
  final _revisions = <(int, String, String), (int?, int?)>{};

  // Connection-local layout filtering cannot order two observers of the
  // same server. Compare structural revisions first, then state within one
  // layout, just as MonkeyMuxWindowLayoutController does.
  bool _acceptList(MonkeyMuxSessionWindowState list) {
    final server = list.serverId;
    final order = list.orderRevision;
    final revision = list.stateRevision;
    if (server == null || (order == null && revision == null)) return true;
    final key = (list.hostId, list.sessionName, server);
    final (lastOrder, lastState) = _revisions[key] ?? (null, null);
    final changedOrder =
        order != null && lastOrder != null && order != lastOrder;
    if (changedOrder
        ? order < lastOrder
        : revision != null && lastState != null && revision < lastState) {
      return false;
    }
    _revisions[key] = (
      order ?? lastOrder,
      revision ?? (changedOrder ? null : lastState),
    );
    return true;
  }

  /// Includes explicit closes and those inferred from complete window lists.
  Stream<MonkeyMuxSessionWindowState> get states => _updates.stream;

  void _onState(MonkeyMuxSessionWindowState state) {
    if (state.bridgeOwners != null && !_acceptList(state)) return;
    final workspace = (state.hostId, state.sessionName);
    final known = _windowBridges.putIfAbsent(
      workspace,
      () => <String, String>{},
    );
    final retained = state.bridgeOwners;
    final closed = <String>{};
    if (retained == null) {
      // A confirmed close command or window_removed is authoritative.
      closed.addAll(state.closedBridgeIds);
      for (final MapEntry(key: id, value: owner) in known.entries) {
        // A device on Home may still track the chat by its former ID.
        if (state.closedBridgeIds.contains(owner)) closed.add(id);
      }
    } else {
      // A list only proves that this connection lost the window ID.
      // Check its bridge against other connections and restored windows,
      // even if this tracker missed the list that first included it.
      for (final id in state.closedBridgeIds) {
        known.putIfAbsent(id, () => id);
      }
      final presentOwners = <String>{};
      for (final MapEntry(key: id, value: owner) in retained.entries) {
        final key = (state.hostId, state.sessionName, id);
        final previous = known[id];
        if (previous == null) {
          known[id] = owner;
        } else if (previous != owner && retained[previous] == owner) {
          // A new restoration supersedes earlier omissions of this chat.
          // Follow the lineage forward only. Repeated or stale lists must
          // not erase a later omission reported by a different connection.
          known[id] = owner;
          _omissions.remove(key);
        }
        // A peer that still sees a previous bridge cannot confirm the
        // disappearance of the chat that replaced it.
        presentOwners.add(known[id]!);
      }
      for (final MapEntry(key: id, value: owner) in known.entries) {
        final key = (state.hostId, state.sessionName, id);
        if (presentOwners.contains(owner)) {
          final reporters = _omissions[key];
          if (reporters == null) continue;
          // A current versioned list supersedes earlier omissions from
          // every connection to this daemon, even if they remain cached.
          reporters.removeWhere(
            (connection, server) =>
                connection == state.connectionId ||
                (server != null &&
                    server == state.serverId &&
                    (state.orderRevision != null ||
                        state.stateRevision != null)),
          );
          if (reporters.isEmpty) _omissions.remove(key);
        } else if (!_isListed(state.hostId, id)) {
          closed.add(id);
        } else if (state.connectionId case final connection?) {
          // A stale connection still lists this bridge. Keep the omission
          // in case that peer disconnects without refreshing its list.
          (_omissions[key] ??= {})[connection] = state.serverId;
        }
      }
    }
    for (final id in closed) {
      known.remove(id);
      _omissions.remove((state.hostId, state.sessionName, id));
    }
    if (known.isEmpty) _windowBridges.remove(workspace);
    if (setEquals(closed, state.closedBridgeIds)) {
      if (!state.repeatedList) _updates.add(state);
      return;
    }
    _updates.add(
      MonkeyMuxSessionWindowState(
        hostId: state.hostId,
        sessionName: state.sessionName,
        connectionId: state.connectionId,
        serverId: state.serverId,
        orderRevision: state.orderRevision,
        stateRevision: state.stateRevision,
        liveWindowIds: state.liveWindowIds,
        bridgeOwners: retained,
        closedWindowIds: state.closedWindowIds,
        closedBridgeIds: closed,
        maxTimestamp: state.maxTimestamp,
      ),
    );
  }

  /// Rechecks deferred closes after a connection leaves.
  void handleSessionEvent(ActiveSessionLifecycleEvent event) {
    if (event is ActiveSessionsClearedEvent) _omissions.clear();
    if (event is! ActiveSessionDisconnectedEvent) return;
    for (final entry in _omissions.entries.toList()) {
      final (hostId, workspace, bridgeId) = entry.key;
      if (hostId != event.hostId) continue;
      final reporters = entry.value..remove(event.connectionId);
      if (reporters.isEmpty) {
        // A disconnect alone never proves that the window closed.
        _omissions.remove(entry.key);
        continue;
      }
      if (_isListed(hostId, bridgeId)) continue;
      _omissions.remove(entry.key);
      final known = _windowBridges[(hostId, workspace)]!..remove(bridgeId);
      if (known.isEmpty) _windowBridges.remove((hostId, workspace));
      final source = reporters.entries.first;
      _updates.add(
        MonkeyMuxSessionWindowState(
          hostId: hostId,
          sessionName: workspace,
          connectionId: source.key,
          serverId: source.value,
          closedBridgeIds: {bridgeId},
        ),
      );
    }
  }

  /// Stops watching the host's window lists.
  void dispose() {
    unawaited(_subscription.cancel());
    unawaited(_updates.close());
  }
}

/// Confirmed windows and closes observed on a MonkeyMux session.
@immutable
class MonkeyMuxSessionWindowState {
  /// Creates a session window state update.
  const MonkeyMuxSessionWindowState({
    required this.hostId,
    required this.sessionName,
    this.connectionId,
    this.serverId,
    this.orderRevision,
    this.stateRevision,
    this.liveWindowIds,
    this.bridgeOwners,
    this.repeatedList = false,
    this.closedWindowIds = const <String>{},
    this.closedBridgeIds = const <String>{},
    this.maxTimestamp,
  });

  /// The saved host owning the MonkeyMux session.
  final int hostId;

  /// The MonkeyMux session name.
  final String sessionName;

  /// Local source connection, absent for notification-only updates.
  final int? connectionId;

  /// Daemon that reported the change, if known to the source connection.
  final String? serverId;

  /// Structural revision of this complete list within [serverId].
  final int? orderRevision;

  /// Revision including non-structural changes within [serverId].
  final int? stateRevision;

  /// When non-null, the complete authoritative set of open window ids in this
  /// session. Any notification for another window of this session is stale.
  final Set<String>? liveWindowIds;

  /// Each native bridge ID and its current owner in a complete window list.
  /// A restored window owns both its current and previous bridge IDs.
  /// Null for individual close events.
  final Map<String, String>? bridgeOwners;

  /// An unchanged list on this connection can still confirm an omission
  /// since another connection reported a new or restored chat.
  final bool repeatedList;

  /// Specific window ids observed closing.
  final Set<String> closedWindowIds;

  /// Native ACP bridge ids of windows observed closing.
  final Set<String> closedBridgeIds;

  /// When set (from a remote `clear` push), only notifications emitted at or
  /// before this host timestamp are cleared, so a newer push for a recreated
  /// session's window id is never removed.
  final DateTime? maxTimestamp;

  /// Whether [windowId] in ([hostId], [sessionName]) is closed according to
  /// this update.
  bool isWindowClosed(String windowId) =>
      closedWindowIds.contains(windowId) ||
      (liveWindowIds != null && !liveWindowIds!.contains(windowId));
}

/// How the helper should handle an already-running MonkeyMux server on attach.
enum MonkeyMuxServerUpdatePolicy {
  /// Keep the current server and suppress terminal prompts.
  never('never'),

  /// Update without a terminal prompt.
  always('always'),

  /// Reload without a terminal prompt, even when the version matches.
  force('force');

  const MonkeyMuxServerUpdatePolicy(this.cliValue);

  /// CLI flag value passed to the MonkeyMux helper.
  final String cliValue;
}

/// Outcome of a push notification control operation.
@immutable
class MonkeyMuxPushControlResult {
  /// Creates a result.
  const MonkeyMuxPushControlResult({
    required this.ok,
    this.unsupported = false,
    this.result,
    this.events,
    this.testTarget,
    this.heartbeatSeconds,
  });

  /// Whether the helper accepted the operation.
  final bool ok;

  /// Whether the helper predates push support.
  final bool unsupported;

  /// The `push_test` outcome, such as `sent`.
  final String? result;

  /// On `push_registered`, the event categories the helper will send. Null
  /// from a helper that ignores them (before 0.1.233) and sends everything.
  final List<String>? events;

  /// Digest of the exact registration checked, absent on legacy helpers.
  final String? testTarget;

  /// On `push_presence`, the heartbeat the helper now expects. Null from a
  /// helper that needs a report at least every 45 seconds.
  final int? heartbeatSeconds;
}

/// Version metadata for an already-running MonkeyMux server.
@immutable
class MonkeyMuxServerStatus {
  /// Creates a running server status snapshot.
  const MonkeyMuxServerStatus({
    required this.version,
    required this.capabilities,
    this.serverId,
    this.nativeAcpWindowCount = 0,
    this.unrestoredWindowCount = 0,
    this.installation,
  });

  /// Already-installed helper whose binary version matches the running server.
  ///
  /// Available on the pre-install probe so a deferred update can reuse it.
  final MonkeyMuxInstallation? installation;

  /// Whether a reusable helper matches the version reported by the server.
  bool get hasMatchingInstallation {
    final installedVersion = installation?.version.trim();
    return installedVersion != null &&
        installedVersion.isNotEmpty &&
        installedVersion == version?.trim();
  }

  /// Running helper version reported by the server.
  final String? version;

  /// Unique identifier for the current daemon process incarnation.
  final String? serverId;

  /// Capability strings reported by the server.
  final Set<String> capabilities;

  /// Number of live native ACP windows reported by the initial window list.
  final int nativeAcpWindowCount;

  /// Number of saved windows that Restore could not bring back. The helper
  /// keeps them for the next Restore.
  final int unrestoredWindowCount;

  /// Whether replacing this server would interrupt a native agent session.
  bool get hasNativeAcpWindows => nativeAcpWindowCount > 0;

  /// Whether the server can be shut down through the control channel.
  bool get supportsShutdown => capabilities.contains('shutdown');

  /// Whether control input can preserve explicit bracketed-paste semantics.
  bool get supportsBracketedPasteControlInput =>
      capabilities.contains('inject-input-bracketed-paste');

  /// Whether the server takes `client_visibility`, which drives its windows'
  /// visibility reports (DEC private mode 2033).
  bool get supportsClientVisibility =>
      capabilities.contains('client-visibility');

  /// Whether the server sends output in batches: `client_visibility` takes how
  /// long terminal output may wait (`paceMs`), and `acp_stream_pace` the same
  /// for native chats.
  bool get supportsOutputPace => capabilities.contains('output-pace-v1');

  /// Whether chat views and push attendance are independent of the terminal.
  bool get supportsChatViews => capabilities.contains('view-acp-window');

  /// Whether native chats can attach over the workspace control connection.
  bool get supportsAcpStreams =>
      capabilities.contains(monkeyMuxAcpStreamCapability);

  /// Whether `run_command` accepts `stdin`, `timeoutMs`, and `keepPartialOutput`.
  bool get supportsRunCommandOptions =>
      capabilities.contains(monkeyMuxRunCommandOptionsCapability);

  /// Whether `run_command` supports incremental `command_chunk` streaming.
  bool get supportsRunCommandStream =>
      capabilities.contains(monkeyMuxRunCommandStreamCapability);

  /// Whether Windows `run_command` preserves double quotes in `cmd.exe` commands.
  bool get supportsWindowsRawRunCommand =>
      capabilities.contains(monkeyMuxRunCommandWindowsRawCmdCapability);

  /// Whether this server supports MonkeyMux workspace orchestrator MCP control.
  bool get supportsOrchestratorMcp =>
      capabilities.contains(monkeyMuxOrchestratorMcpCapability);

  /// Whether the server supports atomic in-place window restarts and ACP
  /// bridge replacements.
  bool get supportsWindowRestart =>
      capabilities.contains(monkeyMuxWindowRestartCapability);

  /// Whether the server supports atomic in-place terminal <-> native ACP
  /// promote and demote.
  bool get supportsWindowPromoteDemote =>
      capabilities.contains(monkeyMuxWindowPromoteDemoteCapability);

  /// Whether the server supports `pin_window`, `move_window`, and structural
  /// `orderRevision` tracking.
  bool get supportsWindowLayout =>
      capabilities.contains(monkeyMuxWindowLayoutCapability);

  /// Whether this server differs from the app-bundled helper version.
  bool needsUpdate(String bundledVersion) {
    final runningVersion = version?.trim();
    return runningVersion == null ||
        runningVersion.isEmpty ||
        runningVersion != bundledVersion.trim();
  }
}

final _signedMacArchive = RegExp(
  r'^(/(?:.*/)?\.monkeyssh/bin/monkeymux)/signed-(\d+\.\d+\.\d+)-[a-f0-9]{64}'
  r'/(darwin-(?:arm64|amd64))/monkeymux$',
);

// Prefer current, whose path stays the same across updates, but only while it
// holds the selected build. It is a copy of the archive, not a link to it.
// Hold the install-root lock across exec (-e). Starting with 0.1.312 the
// helper validates the inherited descriptor and selected archive, then
// closes the descriptor as soon as it has pinned itself. Older builds would
// hold the lock for the lifetime of the terminal, so launch those directly.
const _macAttachScript =
    r'pin=$1; current=$2; shift 2; exe=$pin; '
    'unset MONKEYMUX_ATTACH_LOCK; '
    'if zmodload zsh/system 2>/dev/null && '
    r'zsystem flock -r -e -f lockfd -t 2 "${pin:h:h:h}" 2>/dev/null; then '
    r'if [[ -f $current && ! -L $current ]] && '
    r'/usr/bin/cmp -s "$current" "$pin"; then '
    r'export MONKEYMUX_ATTACH_LOCK="$lockfd:${pin:h:h:t}"; exe=$current; '
    r'else zsystem flock -u "$lockfd" || exit 126; fi; fi; '
    r'[[ -f $pin && ! -L $pin ]] || exit 126; '
    r'exec "$exe" "$@"';

String _posixAttachExecutable(String path) {
  final match = _signedMacArchive.firstMatch(path);
  final version = _parseMonkeyMuxSemver(match?[2]);
  if (match == null ||
      version == null ||
      _compareMonkeyMuxSemver(version, (0, 1, 312)) < 0) {
    return shellEscapePosix(path);
  }
  final current = '${match[1]}/current/${match[3]}/monkeymux';
  return '/bin/zsh -fc ${shellEscapePosix(_macAttachScript)} monkeymux '
      '${shellEscapePosix(path)} ${shellEscapePosix(current)}';
}

/// Display metadata for a saved terminal window.
typedef MonkeyMuxRecoveryWindow = ({
  String name,
  bool active,
  AgentLaunchTool? tool,
});

/// A preview of the window names in their saved order. Paths, agent session
/// IDs and commands stay on the host.
typedef MonkeyMuxRecoveryOffer = ({
  String token,
  int windows,
  int agents,
  int nativeChats,
  List<MonkeyMuxRecoveryWindow> preview,
});

MonkeyMuxRecoveryOffer? _parseRecoveryOffer(String line) {
  if (!line.startsWith('{')) return null;
  try {
    final decoded = jsonDecode(line);
    if (decoded
        case {
          'token': final String token,
          'windows': final int count,
          'agents': final int agents,
          'preview': final List<Object?> rows,
        }
        when _recoveryToken.hasMatch(token) &&
            count > 0 &&
            agents >= 0 &&
            agents <= count &&
            rows.length == count) {
      final nativeChats = decoded['nativeChats'] ?? 0;
      if (nativeChats is! int ||
          nativeChats < 0 ||
          nativeChats + agents > count) {
        return null;
      }
      final preview = <MonkeyMuxRecoveryWindow>[];
      for (final row in rows) {
        if (row case {
          'name': final String name,
          'active': final bool active,
          'tool': final String tool,
        }) {
          preview.add((
            name: name,
            active: active,
            tool: _agentToolFromMonkeyMuxMetadata(tool),
          ));
        } else {
          return null;
        }
      }
      return (
        token: token,
        windows: count,
        agents: agents,
        nativeChats: nativeChats,
        preview: preview,
      );
    }
  } on FormatException {
    // A login banner can precede the helper's JSON.
  }
  return null;
}

/// A decision applies only to the snapshot the user saw.
typedef MonkeyMuxRecoveryChoice = ({String token, bool restore});

final _recoveryToken = RegExp(r'^[a-f0-9]{24}$');

/// Builds the foreground attach command for an installed MonkeyMux helper.
String buildMonkeyMuxAttachCommand({
  required String executablePath,
  required String sessionName,
  String? clientId,
  String? workingDirectory,
  String? launchCommand,
  String? windowName,
  String? terminalThemeReports,
  String? terminalCapabilityReports,
  int? terminalColumns,
  int? terminalRows,
  MonkeyMuxServerUpdatePolicy? serverUpdatePolicy,
  bool startInYoloMode = false,
  bool? orchestratorMcp,
  bool orchestratorUnverified = false,
  String? helperVersion,
  bool clipViewport = false,
  bool existingOnly = false,
  MonkeyMuxRecoveryChoice? recovery,
  bool windows = false,
}) {
  if (recovery != null &&
      (existingOnly || !_recoveryToken.hasMatch(recovery.token))) {
    throw const FormatException('Invalid MonkeyMux recovery choice');
  }
  final themeHint = terminalThemeReports?.trim();
  final capabilityHint = terminalCapabilityReports?.trim();
  final parts = <String>[
    'attach',
    '--quiet',
    if (clientId != null && clientId.trim().isNotEmpty) ...[
      '--client-id',
      _monkeyMuxQuoteArg(clientId.trim(), windows: windows),
    ],
    if (clipViewport) '--clip-viewport',
    if (existingOnly) '--existing',
    if (recovery != null) ...[
      '--recovery',
      "${recovery.restore ? 'restore' : 'fresh'}-${recovery.token}",
    ],
    if (terminalColumns != null && terminalColumns > 0)
      '--width $terminalColumns',
    if (terminalRows != null && terminalRows > 0) '--height $terminalRows',
    if (serverUpdatePolicy != null) ...[
      '--update-policy',
      serverUpdatePolicy.cliValue,
    ],
    if (startInYoloMode) '--restore-yolo',
    if (orchestratorMcp != null) ...[
      '--orchestrator-mcp',
      _orchestratorMode(orchestratorMcp, orchestratorUnverified, helperVersion),
    ],
    if (themeHint != null && themeHint.isNotEmpty) ...[
      '--theme-hint-base64',
      base64Encode(utf8.encode(themeHint)),
    ],
    if (capabilityHint != null && capabilityHint.isNotEmpty) ...[
      '--capability-hint-base64',
      base64Encode(utf8.encode(capabilityHint)),
    ],
    if (workingDirectory != null && workingDirectory.trim().isNotEmpty) ...[
      '--cwd',
      _monkeyMuxQuoteArg(workingDirectory.trim(), windows: windows),
    ],
    if (windowName != null && windowName.trim().isNotEmpty) ...[
      '--name',
      _monkeyMuxQuoteArg(windowName.trim(), windows: windows),
    ],
    if (launchCommand != null && launchCommand.trim().isNotEmpty) ...[
      '--command',
      _monkeyMuxQuoteArg(launchCommand.trim(), windows: windows),
    ],
    _monkeyMuxWorkspaceArg(sessionName, windows: windows),
  ];
  return _helperCommand(
    executablePath,
    parts.join(' '),
    windows: windows,
    attach: true,
  );
}

/// Outcome of a retained-image recovery request.
@immutable
class MonkeyMuxImageReplayResult {
  /// Creates an image recovery outcome.
  MonkeyMuxImageReplayResult({
    required Set<int> served,
    required this.retryableFailure,
  }) : served = Set<int>.unmodifiable(served);

  /// Image IDs whose retained transmissions reached the attach client.
  final Set<int> served;

  /// Whether unserved IDs may be retried after a transient transport or
  /// availability gap.
  ///
  /// A server can acknowledge `request_images` but return no IDs when the
  /// active-window switch or a multipart transmission is still settling.
  /// Treating that first empty acknowledgment as final permanently suppresses
  /// repair for the rest of the window visit.
  final bool retryableFailure;

  /// Returns requested IDs that remain eligible for a bounded retry.
  Set<int> retryableUnserved(Iterable<int> requested) {
    if (!retryableFailure) {
      return const <int>{};
    }
    return requested.where((id) => !served.contains(id)).toSet();
  }
}

/// Builds the recovery outcome for one acknowledged replay response.
///
/// Exposed for tests so the service-level contract around acknowledged empty
/// and partially served batches cannot regress independently of the widget
/// retry tests.
@visibleForTesting
MonkeyMuxImageReplayResult resolveMonkeyMuxImageReplayBatchForTesting({
  required Set<int> requested,
  required Set<int> alreadyServed,
  required bool acknowledged,
  required Iterable<String> responseImageIds,
}) {
  final pending = requested.difference(alreadyServed);
  final batch = responseImageIds
      .map(int.tryParse)
      .whereType<int>()
      .where(pending.contains)
      .toSet();
  final served = {...alreadyServed, ...batch};
  return MonkeyMuxImageReplayResult(
    served: served,
    retryableFailure: acknowledged && requested.difference(served).isNotEmpty,
  );
}

/// Whether [error] is how closing a session's last MonkeyMux window can
/// fail after it succeeded: the session ends, and its control channel closes
/// before the close is answered.
bool isExpectedMonkeyMuxFinalCloseError(Object error) {
  if (error is! MonkeyMuxInstallException) {
    return false;
  }
  final message = error.message.toLowerCase();
  return message.contains('control channel closed') ||
      message.contains('control channel unavailable') ||
      message.contains('closed without a response');
}

/// Event emitted when a workspace MonkeyMux control channel completes its hello
/// handshake with `acp-stream-v1`.
typedef MonkeyMuxControlChannelReadyEvent = ({
  int hostId,
  int connectionId,
  String sessionName,
});

/// Controls a remote MonkeyMux session through its JSON backchannel.
class MonkeyMuxService
    implements RemoteMultiplexerService, RemoteMultiplexerWindowLayoutService {
  /// Creates a MonkeyMux service.
  const MonkeyMuxService({
    required MonkeyMuxInstallerService installer,
    ConnectionViewers? titleViewers,
    Duration agentSessionMetadataPeriodicRefreshInterval = const Duration(
      seconds: 10,
    ),
    @visibleForTesting Duration? controlResponseTimeout,
    @visibleForTesting Duration? lowPriorityControlResponseTimeout,
    @visibleForTesting
    Duration clientVisibilityRetryDelay = const Duration(seconds: 2),
    @visibleForTesting
    Duration attachProbeConfirmationValidity = const Duration(seconds: 10),
    bool Function() isAppBackgrounded = _appIsBackgrounded,
  }) : _installer = installer,
       _titleViewers = titleViewers,
       _agentSessionMetadataPeriodicRefreshInterval =
           agentSessionMetadataPeriodicRefreshInterval,
       _controlResponseTimeout = controlResponseTimeout,
       _lowPriorityControlResponseTimeout = lowPriorityControlResponseTimeout,
       _clientVisibilityRetryDelay = clientVisibilityRetryDelay,
       _attachProbeConfirmationValidity = attachProbeConfirmationValidity,
       _isAppBackgrounded = isAppBackgrounded;

  final MonkeyMuxInstallerService _installer;

  /// See [windowTitleViewersProvider]. Without it all titles count as shown.
  final ConnectionViewers? _titleViewers;
  final Duration _agentSessionMetadataPeriodicRefreshInterval;

  /// How long a watcher's "no attach" answer stays trusted after a fresh
  /// connection agreed with it. The helper can be replaced at any time after
  /// that check, so the check has to be repeated while probes keep failing.
  final Duration _attachProbeConfirmationValidity;

  /// Reports whether the app is backgrounded, which pauses periodic probes.
  final bool Function() _isAppBackgrounded;

  /// Overrides the per-command control-response timeout in tests. When null,
  /// production timeouts based on the command type are used.
  final Duration? _controlResponseTimeout;

  /// Overrides [_controlResponseTimeout] for low-priority commands in tests,
  /// so a test can time out a probe without racing the deadline of the
  /// normal-priority requests it answers.
  final Duration? _lowPriorityControlResponseTimeout;

  /// How long a failed client_visibility send waits before it is retried.
  final Duration _clientVisibilityRetryDelay;

  static final _states = <_MonkeyMuxWatchKey, _MonkeyMuxSessionState>{};
  static final _sessionWindowStates =
      StreamController<MonkeyMuxSessionWindowState>.broadcast();
  static final _controlChannelReady =
      StreamController<MonkeyMuxControlChannelReadyEvent>.broadcast();
  static const _agentSessionMetadataFreshTtl = Duration(seconds: 5);

  /// Broadcasts live/closed window state updates for MonkeyMux sessions.
  static Stream<MonkeyMuxSessionWindowState> get sessionWindowStates =>
      _sessionWindowStates.stream.where((state) => !state.repeatedList);

  /// Fires when a workspace control channel completes its hello handshake with
  /// `acp-stream-v1`, allowing reconnecting ACP transports to retry immediately
  /// instead of waiting out their backoff timer.
  static Stream<MonkeyMuxControlChannelReadyEvent> get controlChannelReady =>
      _controlChannelReady.stream;

  /// Increments only when the linked artifacts attached to any cached window
  /// change, letting standalone chat screens stay reactive without rebuilding
  /// on routine terminal output or title updates.
  static final ValueNotifier<int> windowArtifactsRevision = ValueNotifier<int>(
    0,
  );

  static bool _sameWindowArtifacts(
    List<TmuxWindow>? before,
    List<TmuxWindow>? after,
  ) {
    final beforeList = before ?? const <TmuxWindow>[];
    final afterList = after ?? const <TmuxWindow>[];
    final beforeByKey = <String, TmuxWindow>{
      for (final w in beforeList)
        if (w.linkedArtifacts.isNotEmpty) w.stableKey: w,
    };
    final afterByKey = <String, TmuxWindow>{
      for (final w in afterList)
        if (w.linkedArtifacts.isNotEmpty) w.stableKey: w,
    };
    if (beforeByKey.length != afterByKey.length) return false;
    for (final entry in beforeByKey.entries) {
      final afterWindow = afterByKey[entry.key];
      if (afterWindow == null) return false;
      final beforeWindow = entry.value;
      if (beforeWindow.nativeAcpBridgeId != afterWindow.nativeAcpBridgeId ||
          beforeWindow.nativeAcpSessionId != afterWindow.nativeAcpSessionId ||
          !listEquals(
            beforeWindow.nativeAcpPreviousBridgeIds,
            afterWindow.nativeAcpPreviousBridgeIds,
          ) ||
          !listEquals(
            beforeWindow.linkedArtifacts,
            afterWindow.linkedArtifacts,
          )) {
        return false;
      }
    }
    return true;
  }

  static void _notifyArtifactsChangedIfNeeded(
    List<TmuxWindow>? before,
    List<TmuxWindow>? after,
  ) {
    if (!_sameWindowArtifacts(before, after)) {
      windowArtifactsRevision.value++;
    }
  }

  /// Returns whether [window] owns the native ACP conversation identified by
  /// [bridgeId] and optional [acpSessionId].
  ///
  /// Forked ACP sessions share a bridge ID, so when [acpSessionId] is non-empty
  /// the window must also match that session ID before exposing or mutating its
  /// linked artifacts.
  static bool windowOwnsAcpSession(
    TmuxWindow window, {
    required String bridgeId,
    String? acpSessionId,
    bool includePrevious = false,
  }) {
    final matchesBridge =
        window.nativeAcpBridgeId == bridgeId ||
        (includePrevious &&
            window.nativeAcpPreviousBridgeIds.contains(bridgeId));
    if (!matchesBridge) return false;
    final expectedSession = acpSessionId?.trim() ?? '';
    if (expectedSession.isEmpty) return true;
    final windowSession = window.nativeAcpSessionId?.trim() ?? '';
    return windowSession.isNotEmpty && windowSession == expectedSession;
  }

  /// Returns the cached MonkeyMux window and its linked artifacts for
  /// [bridgeId] (and optional [acpSessionId]) on any of [connectionIds], or
  /// `null` when no owning window is cached.
  static ({
    int connectionId,
    String sessionName,
    String windowId,
    String? acpSessionId,
    List<WindowLinkedArtifact> artifacts,
  })?
  cachedArtifactsForAcpBridge(
    Iterable<int> connectionIds,
    String bridgeId, {
    String? acpSessionId,
    bool includePrevious = false,
  }) {
    final allowed = connectionIds.toSet();
    if (allowed.isEmpty || bridgeId.isEmpty) return null;
    for (final MapEntry(:key, :value) in _states.entries) {
      if (!allowed.contains(key.connectionId)) continue;
      final windows = value.windows;
      if (windows == null) continue;
      for (final window in windows) {
        if (windowOwnsAcpSession(
          window,
          bridgeId: bridgeId,
          acpSessionId: acpSessionId,
          includePrevious: includePrevious,
        )) {
          final id = window.id?.trim();
          if (id != null && id.isNotEmpty) {
            return (
              connectionId: key.connectionId,
              sessionName: key.sessionName,
              windowId: id,
              acpSessionId: window.nativeAcpSessionId?.trim(),
              artifacts: window.linkedArtifacts,
            );
          }
        }
      }
    }
    return null;
  }

  /// Returns the cached MonkeyMux `(sessionName, windowId)` that owns
  /// [bridgeId] on any of [connectionIds], or null when not cached.
  /// [includePrevious] also recognizes a restored window's prior bridges.
  static ({String sessionName, String windowId})? cachedWindowForAcpBridge(
    Iterable<int> connectionIds,
    String bridgeId, {
    bool includePrevious = false,
  }) {
    final allowed = connectionIds.toSet();
    if (allowed.isEmpty || bridgeId.isEmpty) return null;
    for (final MapEntry(:key, :value) in _states.entries) {
      if (!allowed.contains(key.connectionId)) continue;
      final windows = value.windows;
      if (windows == null) continue;
      for (final window in windows) {
        if (window.nativeAcpBridgeId == bridgeId ||
            (includePrevious &&
                window.nativeAcpPreviousBridgeIds.contains(bridgeId))) {
          final id = window.id?.trim();
          if (id != null && id.isNotEmpty) {
            return (sessionName: key.sessionName, windowId: id);
          }
        }
      }
    }
    return null;
  }

  static _MonkeyMuxSessionState _stateFor(_MonkeyMuxWatchKey key) =>
      _states.putIfAbsent(key, _MonkeyMuxSessionState.new);

  @override
  Future<String?> detectedVersion(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) async {
    if (isAppReviewDemoSession(session)) {
      return null;
    }
    final cachedVersion = _stateFor(
      _MonkeyMuxWatchKey(session.connectionId, sessionName),
    ).serverStatus?.version?.trim();
    if (cachedVersion != null && cachedVersion.isNotEmpty) {
      return cachedVersion;
    }
    try {
      final installation = await _installer.ensureInstalled(session);
      final status = await runningServerStatus(
        session,
        installation,
        sessionName,
        priority: SshExecPriority.low,
      );
      final version = status?.version?.trim();
      return version == null || version.isEmpty ? null : version;
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.status',
        'version_unavailable',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      return null;
    }
  }

  /// Reconnects one workspace's stable watcher stream after the public
  /// MonkeyMux socket moves to a replacement helper. Other session names and
  /// the uploaded-helper cache remain untouched.
  Future<void> resetServerRuntime(int connectionId, String sessionName) async {
    final key = _MonkeyMuxWatchKey(connectionId, sessionName);
    DiagnosticsLogService.instance.info(
      'monkeymux.cache',
      'server_runtime_reset',
      fields: {'connectionId': connectionId},
    );
    final state = _states[key];
    if (state == null) return;
    state.runtimeToken = null;
    final observer = state.observer;
    if (observer == null || observer.isDisposed) {
      state.resetServerRuntime();
      return;
    }
    await observer.recycleForServerReplacement(state.resetServerRuntime);
  }

  /// Clears MonkeyMux caches and watchers for a connection.
  Future<void> clearCache(int connectionId) async {
    DiagnosticsLogService.instance.info(
      'monkeymux.cache',
      'clear',
      fields: {'connectionId': connectionId},
    );
    _installer.clearCache(connectionId);
    final states = <_MonkeyMuxSessionState>[];
    _states.removeWhere((key, state) {
      if (key.connectionId != connectionId) return false;
      states.add(state);
      return true;
    });
    for (final state in states) {
      await state.dispose();
    }
  }

  @override
  Future<List<TmuxWindow>> listWindows(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) {
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    if (isAppReviewDemoSession(session)) {
      final state = _appReviewDemoMuxState(key);
      final windows = state.windows;
      _replaceCachedWindows(key, windows);
      if (state.consumeInitialRender()) {
        _renderAppReviewDemoWindow(session, state.activeWindow);
      }
      return Future<List<TmuxWindow>>.value(windows);
    }
    final existingRequest = _states[key]?.windowListRequest;
    if (existingRequest != null) {
      return existingRequest;
    }
    return _startWindowListRequest(session, sessionName, key);
  }

  /// The daemon that supplied the current window list. Window ids can be
  /// reused when a workspace is recreated under the same name.
  String? windowServerId(SshSession session, String sessionName) =>
      _states[_MonkeyMuxWatchKey(session.connectionId, sessionName)]
          ?.layoutController
          .activeServerId;

  /// Returns the latest server-confirmed window list and its monotonic update
  /// version for [sessionName], or `null` before any confirmed list arrives.
  ({int version, List<TmuxWindow> windows})? confirmedWindowSnapshot(
    SshSession session,
    String sessionName,
  ) {
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    final state = _states[key];
    final confirmed = state?.layoutController.confirmedWindows;
    if (state == null || confirmed == null) {
      return null;
    }
    return (version: state.confirmedWindowListVersion, windows: confirmed);
  }

  /// Whether the helper finds no server for [sessionName]. Asks over a new
  /// channel, because the shared one only closes when its server ends. Any
  /// other failure says nothing about the workspace.
  Future<bool> isWorkspaceMissing(
    SshSession session,
    String sessionName,
  ) async {
    if (isAppReviewDemoSession(session)) return false;
    try {
      await _runControlCommand(session, sessionName, {
        'type': 'list_windows',
        'cached': true,
      }, forceOneShot: true);
      return false;
    } on MonkeyMuxSessionMissingException {
      return true;
    } on Object {
      return false;
    }
  }

  /// Fetches a new window snapshot without reusing an older in-flight request.
  ///
  /// If another list request is running, this waits for it to finish and then
  /// starts a second query so callers receive state captured after they asked
  /// for a refresh.
  Future<List<TmuxWindow>> refreshWindows(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) async {
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    if (isAppReviewDemoSession(session)) {
      return listWindows(session, sessionName, extraFlags: extraFlags);
    }
    final existingRequest = _states[key]?.windowListRequest;
    if (existingRequest != null) {
      final requestSettled = Completer<void>();
      existingRequest.whenComplete(requestSettled.complete).ignore();
      await requestSettled.future;
    }
    return _startWindowListRequest(session, sessionName, key);
  }

  Future<List<TmuxWindow>> _startWindowListRequest(
    SshSession session,
    String sessionName,
    _MonkeyMuxWatchKey key,
  ) {
    final request = _listWindows(session, sessionName, key).timeout(
      _controlResponseTimeout == null
          ? _windowListWatchdogTimeout
          : _controlResponseTimeout * 3,
      onTimeout: () {
        DiagnosticsLogService.instance.warning(
          'monkeymux.watch',
          'window_list_watchdog',
          fields: {'connectionId': session.connectionId},
        );
        throw TimeoutException('MonkeyMux window list timed out.');
      },
    );
    final state = _stateFor(key)..windowListRequest = request;
    request.whenComplete(() {
      if (identical(state.windowListRequest, request)) {
        state.windowListRequest = null;
      }
    }).ignore();
    return request;
  }

  Future<List<TmuxWindow>> _listWindows(
    SshSession session,
    String sessionName,
    _MonkeyMuxWatchKey key,
  ) async {
    final state = _stateFor(key);
    final runtimeToken = state.runtimeToken ??= Object();
    final observer = state.observer;
    final response = await _runControlCommand(session, sessionName, {
      'type': 'list_windows',
      // Without this the helper first runs `ps` and `lsof` for every window,
      // which a paste would wait for. The observer's channel stays open, so it
      // receives what the helper's refresh finds after the reply.
      if (observer?.isControlChannelReady ?? false) 'cached': true,
    });
    if (!identical(_states[key]?.runtimeToken, runtimeToken)) {
      return response.windows;
    }
    if (!response.alreadyReconciled) {
      final result = _applyConfirmedWindowList(
        key,
        response.windows,
        hostId: session.hostId,
        serverId: response.serverId,
        connectionEpoch: response.connectionEpoch,
        orderRevision: response.orderRevision,
        stateRevision: response.stateRevision,
        appliedRequestId: response.appliedRequestId,
      );
      if (result.accepted) {
        _scheduleAgentMetadataRefresh(
          session,
          sessionName,
          key,
          state.layoutController.confirmedWindows ?? response.windows,
        );
        final displayed = result.displayed;
        if (result.changed && displayed != null) {
          state.observer?.emitProjectedWindowList(
            displayed,
            orderRevision: response.orderRevision,
            appliedRequestId: response.appliedRequestId,
            allowEmpty: true,
          );
        }
      }
    }
    return state.windows ?? response.windows;
  }

  @override
  Stream<TmuxWindowChangeEvent> watchWindowChanges(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) {
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    if (isAppReviewDemoSession(session)) {
      final state = _appReviewDemoMuxState(key);
      scheduleMicrotask(state.emitWindowList);
      return state.stream;
    }
    final observer = _resolveObserver(session, sessionName, key);
    final cachedWindows = _states[key]?.windows;
    if (cachedWindows != null) {
      _scheduleAgentMetadataRefresh(session, sessionName, key, cachedWindows);
    }
    DiagnosticsLogService.instance.info(
      'monkeymux.watch',
      'watch_requested',
      fields: {
        'connectionId': session.connectionId,
        'observerCount': _states.values
            .where((state) => state.observer != null)
            .length,
      },
    );
    return observer.stream;
  }

  /// Observes confirmed program status on the shared control channel without
  /// requesting process discovery. The channel sends a list when it connects.
  Stream<TmuxWindowChangeEvent> watchWindowStatusChanges(
    SshSession session,
    String sessionName,
  ) {
    if (isAppReviewDemoSession(session)) {
      return watchWindowChanges(session, sessionName);
    }
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    return _resolveObserver(session, sessionName, key).statusChanges;
  }

  /// Returns the live observer for [key], replacing a disposed one.
  ///
  /// Disposal finishes asynchronously, so a disposed observer keeps its map
  /// entry for a moment. Reusing it would hand the caller a closed stream and a
  /// control channel that can never run another command.
  _MonkeyMuxWindowChangeObserver _resolveObserver(
    SshSession session,
    String sessionName,
    _MonkeyMuxWatchKey key,
  ) {
    final state = _stateFor(key);
    final existing = state.observer;
    if (existing != null && !existing.isDisposed) {
      return existing;
    }
    state.layoutController.onWindows = () =>
        _syncClientVisibility(session, sessionName, state);
    late final _MonkeyMuxWindowChangeObserver observer;
    observer = _MonkeyMuxWindowChangeObserver(
      session: session,
      sessionName: sessionName,
      installer: _installer,
      allocateConnectionEpoch: state.nextConnectionEpoch,
      onWindowList:
          (
            windows, {
            serverId,
            connectionEpoch,
            orderRevision,
            stateRevision,
            appliedRequestId,
          }) {
            final result = _applyConfirmedWindowList(
              key,
              windows,
              hostId: session.hostId,
              serverId: serverId,
              connectionEpoch: connectionEpoch,
              orderRevision: orderRevision,
              stateRevision: stateRevision,
              appliedRequestId: appliedRequestId,
            );
            if (!result.accepted) return null;
            observer.confirmStatusWindows(
              state.layoutController.confirmedWindows ?? windows,
            );
            _scheduleAgentMetadataRefresh(
              session,
              sessionName,
              key,
              state.layoutController.confirmedWindows ?? windows,
            );
            return result.displayed ?? windows;
          },
      onSolicitedWindowList:
          (
            windows, {
            serverId,
            connectionEpoch,
            orderRevision,
            stateRevision,
            appliedRequestId,
          }) {
            final result = _applyConfirmedWindowList(
              key,
              windows,
              hostId: session.hostId,
              serverId: serverId,
              connectionEpoch: connectionEpoch,
              orderRevision: orderRevision,
              stateRevision: stateRevision,
              appliedRequestId: appliedRequestId,
            );
            if (!result.accepted) return null;
            observer.confirmStatusWindows(
              state.layoutController.confirmedWindows ?? windows,
            );
            _scheduleAgentMetadataRefresh(
              session,
              sessionName,
              key,
              state.layoutController.confirmedWindows ?? windows,
            );
            return result.changed ? result.displayed : null;
          },
      onMetadataWatchChanged: () {
        if (observer.statusOnly) {
          state.cancelAgentMetadataPeriodicRefresh();
        } else if (state.windows case final windows?) {
          _scheduleAgentMetadataRefresh(session, sessionName, key, windows);
        }
      },
      onWindowRemoved: (windowId, serverId) {
        String? bridgeId;
        final cached = state.windows;
        if (cached != null) {
          for (final candidate in cached) {
            if (candidate.id == windowId) {
              bridgeId = candidate.nativeAcpBridgeId;
              break;
            }
          }
        }
        _emitWindowClosed(
          session,
          sessionName,
          serverId: serverId,
          windowId: windowId,
          bridgeId: bridgeId,
        );
      },
      onServerStatus: (status, {connectionEpoch}) {
        if (!state.layoutController.acceptServerIncarnation(
          serverId: status.serverId,
          connectionEpoch: connectionEpoch,
        )) {
          return;
        }
        final hasServerId = status.serverId?.trim().isNotEmpty ?? false;
        if (!hasServerId) {
          state.layoutController.resetForNewIncarnation(
            connectionEpoch: connectionEpoch,
          );
        }
        state
          ..serverStatus = status
          ..activityReadRecent = false;
        // Each control connection says hello once. The server behind it may
        // not have heard this client's visibility, or may hold an old one: the
        // observer outlives reconnections and server replacements.
        _syncClientVisibility(session, sessionName, state);
        if (status.supportsAcpStreams) {
          _controlChannelReady.add((
            hostId: session.hostId,
            connectionId: session.connectionId,
            sessionName: sessionName,
          ));
        }
      },
      onWindowSnapshot:
          (
            window, {
            serverId,
            connectionEpoch,
            orderRevision,
            stateRevision,
            isAdd = false,
          }) {
            final cachedWindows = state.layoutController.confirmedWindows;
            final forceAgentMetadataRefresh =
                shouldForceAgentSessionMetadataRefreshForSnapshot(
                  cachedWindows ?? const <TmuxWindow>[],
                  window,
                );
            final result = state.layoutController.applyWindowSnapshot(
              window,
              serverId: serverId,
              connectionEpoch: connectionEpoch,
              orderRevision: orderRevision,
              stateRevision: stateRevision,
              isAdd: isAdd,
            );
            if (result.needsReload) {
              unawaited(
                refreshWindows(session, sessionName).catchError(
                  (Object _) => state.windows ?? const <TmuxWindow>[],
                ),
              );
            }
            if (!result.accepted) {
              return (
                emitList: false,
                windows: null,
                emitSnapshot: false,
                orderRevision: null,
              );
            }
            state.readActivity([window]);
            final windows = state.layoutController.confirmedWindows;
            _notifyArtifactsChangedIfNeeded(cachedWindows, windows);
            if (windows != null) {
              observer.updateStatusWindows(windows);
              final panePids = _monkeyMuxAgentPanePids(windows);
              final alreadyProbedSamePanes =
                  !forceAgentMetadataRefresh &&
                  state.agentMetadataRefreshedAt != null &&
                  state.agentMetadataLastPanePids != null &&
                  panePids.isNotEmpty &&
                  panePids.every(state.agentMetadataLastPanePids!.contains);
              if (!alreadyProbedSamePanes) {
                _scheduleAgentMetadataRefresh(
                  session,
                  sessionName,
                  key,
                  windows,
                  force: forceAgentMetadataRefresh,
                );
              }
            }
            if (result.useListEvent) {
              return (
                emitList: result.displayed != null,
                windows: result.displayed,
                emitSnapshot: false,
                orderRevision: state.layoutController.confirmedOrderRevision,
              );
            }
            return (
              emitList: false,
              windows: null,
              emitSnapshot: true,
              orderRevision: orderRevision,
            );
          },
      onPreviewedChanged: () =>
          _syncClientVisibility(session, sessionName, state),
      onDispose: () {
        // A newer observer may already own this key, and dropping its entry
        // would orphan a live control channel.
        if (!identical(_states[key]?.observer, observer)) return;
        state
          ..observer = null
          ..serverStatus = null
          ..cancelAgentMetadataPeriodicRefresh();
      },
      controlResponseTimeoutOverride: _controlResponseTimeout,
      lowPriorityControlResponseTimeoutOverride:
          _lowPriorityControlResponseTimeout,
    );
    state.observer = observer;
    return observer;
  }

  @override
  Future<TmuxPaneContext?> currentPaneContext(
    SshSession session,
    String sessionName, {
    SshExecPriority priority = SshExecPriority.normal,
    String? extraFlags,
  }) async {
    if (isAppReviewDemoSession(session)) {
      final active = _appReviewDemoMuxState(
        _MonkeyMuxWatchKey(session.connectionId, sessionName),
      ).activeWindow;
      return TmuxPaneContext(
        currentPath: active.currentPath,
        currentCommand: active.currentCommand,
        worktreePath: active.worktreePath,
        worktreePaths: active.worktreePaths,
      );
    }
    final response = await _runControlCommand(session, sessionName, {
      'type': 'query_active_context',
    }, priority: priority);
    return TmuxPaneContext(
      currentPath: trimmedOrNull(response.currentPath),
      currentCommand: trimmedOrNull(response.currentCommand),
      worktreePath: _nonBlankPath(response.worktreePath),
      worktreePaths: response.worktreePaths,
    );
  }

  @override
  Future<String?> currentPanePath(
    SshSession session,
    String sessionName, {
    SshExecPriority priority = SshExecPriority.normal,
    String? extraFlags,
  }) async => (await currentPaneContext(
    session,
    sessionName,
    priority: priority,
    extraFlags: extraFlags,
  ))?.currentPath;

  /// Removes a linked artifact from [windowId] in [sessionName] across all
  /// attached clients.
  Future<bool> removeWindowArtifact(
    SshSession session,
    String sessionName, {
    required String windowId,
    required WindowLinkedArtifact artifact,
    String? agentSessionId,
  }) async {
    final trimmedId = windowId.trim();
    if (trimmedId.isEmpty) return false;
    if (isAppReviewDemoSession(session)) return false;
    final effectiveSessionId = (agentSessionId ?? artifact.sessionId)?.trim();
    final Map<String, Object?> payload;
    if (artifact.isLocalFile) {
      final normalizedPath = normalizeSafeRemoteArtifactPath(
        artifact.path ?? '',
      );
      if (normalizedPath == null) return false;
      payload = {
        'type': 'remove_artifact',
        'windowId': trimmedId,
        'artifactPath': normalizedPath,
        if (effectiveSessionId != null && effectiveSessionId.isNotEmpty)
          'agentSessionId': effectiveSessionId,
      };
    } else {
      final normalizedUrl = normalizeSafeHttpsArtifactUrl(artifact.url ?? '');
      if (normalizedUrl == null) return false;
      payload = {
        'type': 'remove_artifact',
        'windowId': trimmedId,
        'artifactUrl': normalizedUrl,
        if (effectiveSessionId != null && effectiveSessionId.isNotEmpty)
          'agentSessionId': effectiveSessionId,
      };
    }
    final response = await _runControlCommand(session, sessionName, payload);
    DiagnosticsLogService.instance.info(
      'monkeymux.artifacts',
      'remove_completed',
      fields: {
        'connectionId': session.connectionId,
        'kind': artifact.kind.wireValue,
        'removed': response.status == 'ok',
      },
    );
    return response.status == 'ok';
  }

  /// Reports (or restores, e.g. for Undo) a linked artifact on [windowId] in
  /// [sessionName].
  Future<bool> reportWindowArtifact(
    SshSession session,
    String sessionName, {
    required String windowId,
    required WindowLinkedArtifact artifact,
    String? agentSessionId,
  }) async {
    final trimmedId = windowId.trim();
    if (trimmedId.isEmpty) return false;
    if (isAppReviewDemoSession(session)) return false;
    final effectiveSessionId = (agentSessionId ?? artifact.sessionId)?.trim();
    final response = await _runControlCommand(session, sessionName, {
      'type': 'report_artifact',
      'windowId': trimmedId,
      if (effectiveSessionId != null && effectiveSessionId.isNotEmpty)
        'agentSessionId': effectiveSessionId,
      'artifact': artifact.toJson(),
    });
    DiagnosticsLogService.instance.info(
      'monkeymux.artifacts',
      'report_completed',
      fields: {
        'connectionId': session.connectionId,
        'kind': artifact.kind.wireValue,
        'applied': response.status == 'ok',
      },
    );
    return response.status == 'ok';
  }

  @override
  Future<void> createWindow(
    SshSession session,
    String sessionName, {
    String? command,
    String? name,
    String? workingDirectory,
    String? extraFlags,
  }) async {
    if (isAppReviewDemoSession(session)) {
      final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
      final state = _appReviewDemoMuxState(key);
      final window = state.createWindow(
        command: command,
        name: name,
        workingDirectory: workingDirectory,
      );
      _replaceCachedWindows(key, state.windows);
      _renderAppReviewDemoWindow(session, window);
      return;
    }
    await _runControlCommand(session, sessionName, {
      'type': 'create_window',
      'clientId': session.monkeyMuxClientId,
      if (command != null && command.trim().isNotEmpty)
        'command': command.trim(),
      'restoreCommand': ?buildAgentRestoreCommand(command),
      if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
      if (workingDirectory != null && workingDirectory.trim().isNotEmpty)
        'cwd': workingDirectory.trim(),
    });
  }

  /// Creates a temporary shell window in [sessionName] and returns its
  /// snapshot so callers can close it once a legacy operation finishes.
  Future<TmuxWindow?> createTemporaryWindow(
    SshSession session,
    String sessionName, {
    String? workingDirectory,
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    if (isAppReviewDemoSession(session)) {
      return null;
    }
    final response = await _runControlCommand(
      session,
      sessionName,
      {
        'type': 'create_window',
        'clientId': session.monkeyMuxClientId,
        if (workingDirectory != null && workingDirectory.trim().isNotEmpty)
          'cwd': workingDirectory.trim(),
      },
      priority: priority,
      useWorkspaceChannel: true,
    );
    return response.window;
  }

  /// Whether the active server explicitly supports bracketed control input.
  bool supportsBracketedPasteControlInput(
    SshSession session,
    String sessionName,
  ) =>
      _states[_MonkeyMuxWatchKey(session.connectionId, sessionName)]
          ?.serverStatus
          ?.supportsBracketedPasteControlInput ??
      false;

  /// Atomically writes [data] to a MonkeyMux window through the framed control
  /// channel.
  ///
  /// Unlike the raw attach stream, a control request cannot split a bracketed-
  /// paste marker across network reads and lose its paste semantics. Returns
  /// false only for the in-process App Review demo, whose terminal input must
  /// continue through the simulated shell.
  Future<bool> injectInput(
    SshSession session,
    String sessionName,
    String data, {
    String? windowId,
    bool bracketedPaste = false,
  }) async {
    if (data.isEmpty) {
      return true;
    }
    if (isAppReviewDemoSession(session)) {
      return false;
    }
    await _runControlCommand(session, sessionName, {
      'type': 'inject_input',
      'clientId': session.monkeyMuxClientId,
      if (windowId != null && windowId.trim().isNotEmpty)
        'windowId': windowId.trim(),
      'data': data,
      if (bracketedPaste) 'bracketedPaste': true,
    });
    return true;
  }

  @override
  Future<void> selectWindow(
    SshSession session,
    String sessionName,
    int windowIndex, {
    String? windowId,
    String? extraFlags,
    Map<int, int>? clientImageSignatures,
    bool suppressReplay = false,
  }) async {
    if (isAppReviewDemoSession(session)) {
      final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
      final state = _appReviewDemoMuxState(key);
      final window = state.selectWindow(windowIndex, windowId: windowId);
      _replaceCachedWindows(key, state.windows);
      _renderAppReviewDemoWindow(session, window);
      return;
    }
    await _runControlCommand(session, sessionName, {
      'type': 'select_window',
      'clientId': session.monkeyMuxClientId,
      if (windowId != null && windowId.trim().isNotEmpty)
        'windowId': windowId.trim()
      else
        'windowIndex': windowIndex,
      if (suppressReplay) 'suppressReplay': true,
      if (clientImageSignatures != null && clientImageSignatures.isNotEmpty)
        'haveImageSignatures': {
          for (final entry in clientImageSignatures.entries)
            entry.key.toString(): entry.value,
        },
    });
  }

  /// Clears a native window's alert without changing terminal focus. Older
  /// servers have no independent acknowledgement, so leave their alert alone.
  Future<void> viewAcpWindow(
    SshSession session,
    String sessionName,
    String bridgeId,
  ) async {
    final state =
        _states[_MonkeyMuxWatchKey(session.connectionId, sessionName)];
    if (state == null || !(state.serverStatus?.supportsChatViews ?? false)) {
      return;
    }
    final window = state.windows
        ?.where((w) => w.nativeAcpBridgeId == bridgeId)
        .firstOrNull;
    if (window != null &&
        !window.hasAlert &&
        window.pendingNotifications.isEmpty) {
      return;
    }
    // Alert acknowledgement is advisory. A slow control connection must
    // never hold up a chat that already has a live bridge.
    unawaited(
      _runControlCommand(session, sessionName, {
        'type': 'view_acp_window',
        'bridgeId': bridgeId,
      }).then<void>(
        (_) {},
        onError: (Object _) {
          // A subsequent alert snapshot or foreground transition can retry.
        },
      ),
    );
  }

  /// Asks the server to replay whichever window is active, as selecting it
  /// would, without naming it.
  ///
  /// For a terminal that missed output (it was hidden behind a native chat).
  /// The server resolves the window when it builds the replay, so a switch it
  /// processed first is the window replayed, which a window id taken from the
  /// app's possibly stale window list could undo. Returns false when the
  /// server is older than the `replay_active_window` command.
  Future<bool> replayActiveWindow(
    SshSession session,
    String sessionName, {
    Map<int, int>? clientImageSignatures,
  }) async {
    if (isAppReviewDemoSession(session)) {
      return false;
    }
    try {
      await _runControlCommand(session, sessionName, {
        'type': 'replay_active_window',
        'clientId': session.monkeyMuxClientId,
        if (clientImageSignatures != null && clientImageSignatures.isNotEmpty)
          'haveImageSignatures': {
            for (final entry in clientImageSignatures.entries)
              entry.key.toString(): entry.value,
          },
      });
    } on _MonkeyMuxControlCommandException {
      return false;
    }
    return true;
  }

  /// Asks the server to replay specific retained Kitty image transmissions the
  /// client is missing for the active window.
  ///
  /// After a window switch or reconnect, the bounded image replay can omit
  /// images the foreground app still shows (it draws placeholder cells that
  /// reference them but never re-transmits the bytes). The client detects those
  /// unresolved ids and calls this so the server replays exactly them from its
  /// per-window retained cache. Best-effort: a failure (e.g. an older server
  /// without this command) is logged and swallowed so image gaps never break
  /// the session.
  Future<MonkeyMuxImageReplayResult> requestImages(
    SshSession session,
    String sessionName,
    Iterable<int> imageIds,
  ) async {
    final requestedIds = {
      for (final id in imageIds)
        if (id > 0) id,
    };
    if (isAppReviewDemoSession(session)) {
      return MonkeyMuxImageReplayResult(
        served: requestedIds,
        retryableFailure: false,
      );
    }
    if (requestedIds.isEmpty) {
      return MonkeyMuxImageReplayResult(
        served: const <int>{},
        retryableFailure: false,
      );
    }
    final pending = {for (final id in requestedIds) id.toString()};
    final served = <int>{};
    try {
      while (pending.isNotEmpty) {
        final response = await _runControlCommand(session, sessionName, {
          'type': 'request_images',
          'clientId': session.monkeyMuxClientId,
          'imageIds': pending.toList(growable: false),
        }, priority: SshExecPriority.low);
        final outcome = resolveMonkeyMuxImageReplayBatchForTesting(
          requested: requestedIds,
          alreadyServed: served,
          acknowledged: response.imagesAcknowledged,
          responseImageIds: response.imageIds,
        );
        if (!response.imagesAcknowledged) {
          return outcome;
        }
        final batch = outcome.served
            .where((id) => !served.contains(id))
            .map((id) => id.toString())
            .toSet();
        if (batch.isEmpty) {
          return outcome;
        }
        pending.removeAll(batch);
        served.addAll(outcome.served);
      }
    } on _MonkeyMuxControlCommandException catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.graphics',
        'request_images_unsupported',
        fields: {
          'connectionId': session.connectionId,
          'count': requestedIds.length,
          'served': served.length,
          'errorType': error.runtimeType.toString(),
        },
      );
      return MonkeyMuxImageReplayResult(
        served: served,
        retryableFailure: false,
      );
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.graphics',
        'request_images_failed',
        fields: {
          'connectionId': session.connectionId,
          'count': requestedIds.length,
          'served': served.length,
          'errorType': error.runtimeType.toString(),
        },
      );
      return MonkeyMuxImageReplayResult(served: served, retryableFailure: true);
    }
    return MonkeyMuxImageReplayResult(
      served: served,
      retryableFailure: pending.isNotEmpty,
    );
  }

  @override
  Future<void> killWindow(
    SshSession session,
    String sessionName,
    int windowIndex, {
    String? windowId,
    String? extraFlags,
  }) async {
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    if (isAppReviewDemoSession(session)) {
      final state = _appReviewDemoMuxState(key);
      final closed = state.killWindow(windowIndex, windowId: windowId);
      _replaceCachedWindows(key, state.windows);
      if (closed != null) {
        _emitWindowClosed(
          session,
          sessionName,
          windowId: closed.id,
          bridgeId: closed.nativeAcpBridgeId,
        );
        _renderAppReviewDemoWindow(session, state.activeWindow);
      }
      return;
    }
    final trimmedWindowId = windowId?.trim();
    TmuxWindow? targetWindow;
    final cachedWindows = _states[key]?.windows;
    if (cachedWindows != null) {
      for (final candidate in cachedWindows) {
        if (trimmedWindowId != null && trimmedWindowId.isNotEmpty) {
          if (candidate.id == trimmedWindowId) {
            targetWindow = candidate;
            break;
          }
        } else if (candidate.index == windowIndex) {
          targetWindow = candidate;
          break;
        }
      }
    }
    final resolvedWindowId =
        (trimmedWindowId != null && trimmedWindowId.isNotEmpty)
        ? trimmedWindowId
        : targetWindow?.id;
    final resolvedBridgeId = targetWindow?.nativeAcpBridgeId;
    final response = await _runControlCommand(session, sessionName, {
      'type': 'close_window',
      'clientId': session.monkeyMuxClientId,
      if (trimmedWindowId != null && trimmedWindowId.isNotEmpty)
        'windowId': trimmedWindowId
      else
        'windowIndex': windowIndex,
    });
    _emitWindowClosed(
      session,
      sessionName,
      serverId: response.serverId,
      windowId: resolvedWindowId,
      bridgeId: resolvedBridgeId,
    );
  }

  @override
  ValueListenable<bool>? windowLayoutSupportListenable(
    SshSession session,
    String sessionName,
  ) {
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    final state = _stateFor(key);
    if (isAppReviewDemoSession(session)) {
      _appReviewDemoMuxState(key);
      if (!state.windowLayoutSupported.value) {
        state.windowLayoutSupported.value = true;
      }
    }
    return state.windowLayoutSupported;
  }

  @override
  Future<void> pinWindow(
    SshSession session,
    String sessionName, {
    required String windowId,
    required bool pinned,
  }) {
    final trimmedId = windowId.trim();
    if (trimmedId.isEmpty) {
      return Future<void>.error(
        const MonkeyMuxWindowLayoutException('Window was closed.'),
      );
    }
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    if (isAppReviewDemoSession(session)) {
      final demo = _appReviewDemoMuxState(key)
        ..pinWindow(windowId: trimmedId, pinned: pinned);
      _replaceCachedWindows(key, demo.windows);
      return Future<void>.value();
    }
    return _enqueueLayoutMutation(
      session,
      sessionName,
      key,
      MonkeyMuxPinWindowIntent(
        requestId: _nextControlRequestId(),
        windowId: trimmedId,
        pinned: pinned,
      ),
    );
  }

  @override
  Future<void> moveWindow(
    SshSession session,
    String sessionName, {
    required String windowId,
    required bool expectedPinned,
    required String? beforeWindowId,
  }) {
    final trimmedId = windowId.trim();
    final trimmedAnchor = beforeWindowId?.trim();
    if (trimmedId.isEmpty ||
        (beforeWindowId != null && trimmedAnchor!.isEmpty)) {
      return Future<void>.error(
        const MonkeyMuxWindowLayoutException('Destination window closed.'),
      );
    }
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    if (isAppReviewDemoSession(session)) {
      final demo = _appReviewDemoMuxState(key)
        ..moveWindow(
          windowId: trimmedId,
          expectedPinned: expectedPinned,
          beforeWindowId: trimmedAnchor,
        );
      _replaceCachedWindows(key, demo.windows);
      return Future<void>.value();
    }
    return _enqueueLayoutMutation(
      session,
      sessionName,
      key,
      MonkeyMuxMoveWindowIntent(
        requestId: _nextControlRequestId(),
        windowId: trimmedId,
        expectedPinned: expectedPinned,
        beforeWindowId: trimmedAnchor,
      ),
    );
  }

  Future<void> _enqueueLayoutMutation(
    SshSession session,
    String sessionName,
    _MonkeyMuxWatchKey key,
    MonkeyMuxLayoutIntent intent,
  ) {
    final state = _stateFor(key);
    final runtimeToken = state.runtimeToken ??= Object();
    final optimistic = state.layoutController.enqueueIntent(intent);
    final displayed = optimistic.displayed;
    if (optimistic.changed && displayed != null) {
      state.observer?.emitProjectedWindowList(
        displayed,
        orderRevision: state.layoutController.confirmedOrderRevision,
      );
    }
    final mutation = _QueuedMonkeyMuxLayoutMutation(
      intent: intent,
      runtimeToken: runtimeToken,
    );
    state.layoutMutationQueue.addLast(mutation);
    if (!state.drainingLayoutMutations) {
      unawaited(_drainLayoutMutations(session, sessionName, key));
    }
    return mutation.completer.future;
  }

  Future<void> _drainLayoutMutations(
    SshSession session,
    String sessionName,
    _MonkeyMuxWatchKey key,
  ) async {
    final state = _states[key];
    if (state == null || state.drainingLayoutMutations) {
      return;
    }
    state.drainingLayoutMutations = true;
    try {
      while (state.layoutMutationQueue.isNotEmpty) {
        final mutation = state.layoutMutationQueue.removeFirst();
        if (!identical(_states[key]?.runtimeToken, mutation.runtimeToken)) {
          if (!mutation.completer.isCompleted) {
            mutation.completer.completeError(
              const MonkeyMuxWindowLayoutException(
                'Could not confirm window order. Refreshing…',
                isTransportError: true,
              ),
            );
          }
          continue;
        }
        final intent = mutation.intent;
        final command = switch (intent) {
          MonkeyMuxPinWindowIntent(:final windowId, :final pinned) =>
            <String, Object?>{
              'type': 'pin_window',
              'windowId': windowId,
              'pinned': pinned,
            },
          MonkeyMuxMoveWindowIntent(
            :final windowId,
            :final expectedPinned,
            :final beforeWindowId,
          ) =>
            <String, Object?>{
              'type': 'move_window',
              'windowId': windowId,
              'pinned': expectedPinned,
              'beforeWindowId': beforeWindowId,
            },
        };
        try {
          final response = await _runControlCommand(
            session,
            sessionName,
            command,
            requestId: intent.requestId,
          );
          if (!identical(_states[key]?.runtimeToken, mutation.runtimeToken)) {
            if (!mutation.completer.isCompleted) {
              mutation.completer.complete();
            }
            continue;
          }
          final settled = state.layoutController.settleIntentSuccess(
            intent.requestId,
            response.windows,
            serverId: response.serverId,
            connectionEpoch: response.connectionEpoch,
            orderRevision: response.orderRevision,
            stateRevision: response.stateRevision,
          );
          final displayed = settled.displayed;
          if (settled.changed && displayed != null) {
            state.observer?.emitProjectedWindowList(
              displayed,
              orderRevision: state.layoutController.confirmedOrderRevision,
            );
          }
          if (!mutation.completer.isCompleted) {
            mutation.completer.complete();
          }
        } on _MonkeyMuxControlCommandException catch (error, stackTrace) {
          if (identical(_states[key]?.runtimeToken, mutation.runtimeToken)) {
            final rolledBack = state.layoutController
                .settleIntentDefinitiveError(intent.requestId);
            final displayed = rolledBack.displayed;
            if (rolledBack.changed && displayed != null) {
              state.observer?.emitProjectedWindowList(
                displayed,
                orderRevision: state.layoutController.confirmedOrderRevision,
              );
            }
          }
          if (!mutation.completer.isCompleted) {
            mutation.completer.completeError(
              MonkeyMuxWindowLayoutException(
                formatMonkeyMuxLayoutError(error, isServerError: true),
              ),
              stackTrace,
            );
          }
        } on Object catch (error, stackTrace) {
          final layoutError = MonkeyMuxWindowLayoutException(
            formatMonkeyMuxLayoutError(error, isServerError: false),
            isTransportError: true,
          );
          if (!mutation.completer.isCompleted) {
            mutation.completer.completeError(layoutError, stackTrace);
          }
          if (identical(_states[key]?.runtimeToken, mutation.runtimeToken)) {
            // Outcome on the server is unknown: fail any queued edits that
            // depended on this projection and resync from the daemon.
            while (state.layoutMutationQueue.isNotEmpty) {
              final queued = state.layoutMutationQueue.removeFirst();
              if (!queued.completer.isCompleted) {
                queued.completer.completeError(layoutError, stackTrace);
              }
            }
            final reset = state.layoutController.settleUnknownTransportError();
            final displayed = reset.displayed;
            if (reset.changed && displayed != null) {
              state.observer?.emitProjectedWindowList(
                displayed,
                orderRevision: state.layoutController.confirmedOrderRevision,
              );
            }
            unawaited(
              refreshWindows(
                session,
                sessionName,
              ).catchError((Object _) => state.windows ?? const <TmuxWindow>[]),
            );
          }
          break;
        }
      }
    } finally {
      state.drainingLayoutMutations = false;
      if (state.layoutMutationQueue.isNotEmpty &&
          identical(_states[key], state)) {
        unawaited(_drainLayoutMutations(session, sessionName, key));
      }
    }
  }

  @override
  bool isExecChannelCoolingDown(SshSession session) => false;

  /// Whether commands for [sessionName] can be sent over an already-open
  /// MonkeyMux control channel.
  ///
  /// When this is true, high-frequency resize updates do not open a new SSH exec
  /// channel per event and can follow pinch-zoom in real time. When false, the
  /// UI should throttle resize syncs to avoid flooding the SSH connection with
  /// one-shot exec channels.
  bool hasLiveControlChannel(SshSession session, String sessionName) =>
      isAppReviewDemoSession(session) ||
      (_states[_MonkeyMuxWatchKey(session.connectionId, sessionName)]
              ?.observer
              ?.isControlChannelReady ??
          false);

  /// Tells the server whether this app's view of the attached terminal is
  /// hidden (the app is in the background, or another screen or session
  /// covers the terminal), so the windows' visibility reports (DEC private
  /// mode 2033) follow what the user can see.
  ///
  /// The state is kept on the session ([SshSession.terminalViewHidden]) and
  /// sent over the live control channel, now or once it connects, to servers
  /// that support it. It is sent again on every new control connection, even
  /// after a cache clear, and after a failed or timed-out send.
  void setClientHidden(
    SshSession session,
    String sessionName, {
    required bool hidden,
  }) {
    if (isAppReviewDemoSession(session)) {
      return;
    }
    session.terminalViewHidden = hidden;
    _syncClientVisibility(
      session,
      sessionName,
      _stateFor(_MonkeyMuxWatchKey(session.connectionId, sessionName)),
    );
  }

  /// Sends [SshSession.terminalViewHidden] unless the latest send on the
  /// current control connection carried the same state and has not failed.
  ///
  /// The server applies a connection's sends in order, so it ends at the
  /// latest one unless that one failed. Only the latest send counts: an older
  /// one acknowledged or timing out late says nothing about the server's
  /// state. A failed or timed-out latest send leaves the state unknown, so the
  /// current one is sent again.
  void _syncClientVisibility(
    SshSession session,
    String sessionName,
    _MonkeyMuxSessionState state,
  ) {
    final observer = state.observer;
    final connection = observer?.controlConnection;
    if (observer == null ||
        observer.isDisposed ||
        connection == null ||
        !(state.serverStatus?.supportsClientVisibility ?? false)) {
      return;
    }
    final hidden = session.terminalViewHidden;
    final paused = hidden && session.terminalParsingPaused;
    final engagement = UserEngagementMonitor.instance.level.value;
    final supportsPace = state.serverStatus?.supportsOutputPace ?? false;
    // Output behind a native chat is dropped, so it needs no pace of its own.
    final pace = supportsPace
        ? terminalOutputPace(
            paused ? UserEngagement.away : engagement,
            hidden: hidden,
            previewed: session.previewed.value,
          )
        : Duration.zero;
    final titlesHidden =
        supportsPace &&
        !(_titleViewers?.contains(session.connectionId) ?? true);
    // Nothing on screen shows any of the workspace.
    final away =
        supportsPace &&
        (engagement == UserEngagement.away ||
            hidden && titlesHidden && !session.previewed.value);
    final titleHiddenWindowId =
        titlesHidden && !away && !session.previewed.value
        ? _activeWindowWithHiddenTitle(state)
        : null;
    final latest = state.clientVisibilityLatest;
    if (latest != null &&
        identical(latest.connection, connection) &&
        latest.hidden == hidden &&
        latest.paused == paused &&
        latest.pace == pace &&
        latest.away == away &&
        latest.titlesHidden == titlesHidden &&
        latest.titleHiddenWindowId == titleHiddenWindowId &&
        !state.clientVisibilityLatestFailed) {
      return;
    }
    final send = (
      connection: connection,
      hidden: hidden,
      paused: paused,
      pace: pace,
      away: away,
      titlesHidden: titlesHidden,
      titleHiddenWindowId: titleHiddenWindowId,
      serial: ++state.clientVisibilitySerial,
    );
    state
      ..clientVisibilityLatest = send
      ..clientVisibilityLatestFailed = false
      ..cancelClientVisibilityRetry();
    bool isLatest() => state.clientVisibilityLatest?.serial == send.serial;

    unawaited(
      observer
          .runCommand({
            'type': 'client_visibility',
            'clientId': session.monkeyMuxClientId,
            if (hidden) 'hidden': true,
            if (paused) 'parsingPaused': true,
            if (pace > Duration.zero) 'paceMs': pace.inMilliseconds,
            if (away) 'away': true,
            if (titlesHidden) 'titlesHidden': true,
            'titleHiddenWindowId': ?titleHiddenWindowId,
          }, priority: SshExecPriority.low)
          .then<void>(
            (_) {
              if (isLatest()) {
                state.clientVisibilityFailures = 0;
              }
            },
            onError: (Object error) {
              if (!isLatest()) {
                return;
              }
              state.clientVisibilityLatestFailed = true;
              DiagnosticsLogService.instance.debug(
                'monkeymux.visibility',
                'send_failed',
                fields: {
                  'connectionId': session.connectionId,
                  'hidden': hidden,
                  'failures': state.clientVisibilityFailures + 1,
                  'errorType': error.runtimeType.toString(),
                },
              );
              // A dropped channel resends on its next hello; a failure on a
              // live one retries a few times. Any later change sends at once.
              if (++state.clientVisibilityFailures <=
                  _clientVisibilityMaxRetries) {
                state.clientVisibilityRetry = Timer(
                  _clientVisibilityRetryDelay,
                  () {
                    state.clientVisibilityRetry = null;
                    _syncClientVisibility(session, sessionName, state);
                  },
                );
              }
            },
          ),
    );
  }

  static const _clientVisibilityMaxRetries = 3;

  /// The active window if the collapsed window bar does not follow the title
  /// its program sets, so that no part of the screen does.
  ///
  /// The server then sends that title, and the window's activity with it, only
  /// every five seconds. A window looks idle after 15 seconds, and a working
  /// agent must never do so, or it could be restarted. So the title is hidden
  /// only while its activity reads as recent (`activityReadRecent`), which bounds
  /// how far the host's clock can be behind this device's.
  static String? _activeWindowWithHiddenTitle(_MonkeyMuxSessionState state) {
    final windows = state.windows;
    if (windows == null || !state.activityReadRecent) return null;
    final active = activeTmuxWindow(windows);
    return active != null && active.handleIgnoresPaneTitle ? active.id : null;
  }

  /// Tells every connected server what is on screen now.
  void syncWhatIsShown() {
    for (final MapEntry(:key, value: state) in _states.entries.toList()) {
      final session = state.observer?.session;
      if (session != null) {
        _syncClientVisibility(session, key.sessionName, state);
      }
      state.observer?.syncAcpStreamPace();
    }
  }

  /// Makes this app terminal the active MonkeyMux client and applies its size.
  Future<bool> focusClient(
    SshSession session,
    String sessionName, {
    required int columns,
    required int rows,
    int? cellWidth,
    int? cellHeight,
  }) async {
    if (isAppReviewDemoSession(session)) {
      return false;
    }
    try {
      final response = await _runControlCommand(session, sessionName, {
        'type': 'focus_client',
        'clientId': session.monkeyMuxClientId,
        'width': columns,
        'height': rows,
        if (cellWidth != null &&
            cellWidth > 0 &&
            cellHeight != null &&
            cellHeight > 0) ...{
          'cellWidth': cellWidth,
          'cellHeight': cellHeight,
        },
        'redraw': true,
      });
      return response.focusChanged;
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.focus',
        'claim_failed',
        fields: {
          'connectionId': session.connectionId,
          'columns': columns,
          'rows': rows,
          'errorType': error.runtimeType.toString(),
        },
      );
      return false;
    }
  }

  /// Reads the version and attach ownership from the same fresh connection.
  /// The cached version and watcher can still belong to the outgoing helper
  /// while it hosts native agent sessions.
  Future<({String? version, bool hasForegroundClient})> probeServerReplacement(
    SshSession session,
    String sessionName,
  ) async {
    if (isAppReviewDemoSession(session)) {
      return (version: null, hasForegroundClient: true);
    }
    final response = await _runControlCommand(session, sessionName, {
      'type': 'query_attach_state',
      'clientId': session.monkeyMuxClientId,
    }, forceOneShot: true);
    return (
      version: response.version,
      hasForegroundClient: response.hasForegroundClient,
    );
  }

  @override
  Future<bool> hasForegroundClientOrThrow(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) async {
    if (isAppReviewDemoSession(session)) {
      return true;
    }
    final request = <String, Object?>{
      'type': 'query_attach_state',
      'clientId': session.monkeyMuxClientId,
    };
    final response = await _runControlCommand(session, sessionName, request);
    if (response.hasForegroundClient) {
      _states[_MonkeyMuxWatchKey(session.connectionId, sessionName)]
          ?.clearAttachProbeConfirmation();
      return true;
    }
    return _confirmDetachedOnCurrentServer(session, sessionName, request);
  }

  /// Checks a watcher's "no attach" answer against the public socket.
  ///
  /// A helper that was replaced while it hosts native agent sessions keeps
  /// running and keeps answering the watcher that connected to it, but the
  /// terminal attaches to its replacement. Recovery from the replacement is
  /// driven by the terminal screen, which the user can leave before it runs,
  /// so a watcher can be left on the outgoing helper, reporting no attach for
  /// as long as the connection lives. A fresh connection tells the two servers
  /// apart and moves the watcher over. An agreeing answer is trusted only
  /// briefly, because the replacement can happen after it.
  ///
  /// A failed fresh connection throws: the watcher's answer is then unverified
  /// and must not count as a detach.
  Future<bool> _confirmDetachedOnCurrentServer(
    SshSession session,
    String sessionName,
    Map<String, Object?> request,
  ) async {
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    final state = _states[key];
    final watcher = state?.observer;
    final connection = watcher?.controlConnection;
    if (state == null ||
        watcher == null ||
        watcher.isDisposed ||
        connection == null) {
      return false;
    }
    final confirmedAt = state.attachProbeConfirmedAt;
    if (identical(state.attachProbeConfirmedConnection, connection) &&
        confirmedAt != null &&
        DateTime.now().difference(confirmedAt) <
            _attachProbeConfirmationValidity) {
      return false;
    }
    final watcherStatus = watcher.connectionStatus;
    final installation = await _installer.ensureInstalled(session);
    final command = _buildMonkeyMuxControlCommand(installation, sessionName);
    final fresh = await session.runQueuedExec(
      () => _runOneShotControlCommand(session, command, {
        'id': _nextControlRequestId(),
        ...request,
      }),
    );
    if (!identical(_states[key], state) ||
        !identical(state.observer, watcher) ||
        !identical(watcher.controlConnection, connection)) {
      return fresh.hasForegroundClient;
    }
    if (_isSameMonkeyMuxServer(watcherStatus, fresh)) {
      state
        ..attachProbeConfirmedConnection = connection
        ..attachProbeConfirmedAt = DateTime.now();
      return fresh.hasForegroundClient;
    }
    DiagnosticsLogService.instance.warning(
      'monkeymux.watch',
      'stale_server_watcher',
      fields: {
        'connectionId': session.connectionId,
        'hasForegroundClient': fresh.hasForegroundClient,
      },
    );
    await resetServerRuntime(session.connectionId, sessionName);
    return fresh.hasForegroundClient;
  }

  /// Whether a watcher's hello and a fresh reply name the same server. Helpers
  /// without server IDs are told apart by version; with neither, the two are
  /// taken to be the same so the watcher is not recycled on a guess.
  static bool _isSameMonkeyMuxServer(
    MonkeyMuxServerStatus? watcher,
    _MonkeyMuxControlResponse fresh,
  ) {
    String? clean(String? value) {
      final trimmed = value?.trim();
      return trimmed == null || trimmed.isEmpty ? null : trimmed;
    }

    final watcherId = clean(watcher?.serverId);
    final freshId = clean(fresh.serverId);
    if (watcherId != null && freshId != null) return watcherId == freshId;
    final watcherVersion = clean(watcher?.version);
    final freshVersion = clean(fresh.version);
    if (watcherVersion != null && freshVersion != null) {
      return watcherVersion == freshVersion;
    }
    return true;
  }

  @override
  Future<String?> foregroundSessionNameOrThrow(
    SshSession session, {
    String? extraFlags,
  }) async => null;

  @override
  Future<void> refreshTerminalTheme(
    SshSession session,
    String sessionName,
    TerminalThemeData theme, {
    String? extraFlags,
    bool forceForegroundRedraw = false,
  }) async {
    if (isAppReviewDemoSession(session)) {
      return;
    }
    await _runControlCommand(session, sessionName, {
      'type': 'theme_changed',
      'data': buildTerminalThemeHintReports(theme),
      if (forceForegroundRedraw) 'redraw': true,
    }, priority: SshExecPriority.low);
  }

  /// Resizes the active MonkeyMux PTY to match the visible terminal.
  Future<void> resizeTerminal(
    SshSession session,
    String sessionName, {
    required int columns,
    required int rows,
    int? cellWidth,
    int? cellHeight,
    bool redraw = false,
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    if (isAppReviewDemoSession(session)) {
      return;
    }
    await _runControlCommand(session, sessionName, {
      'type': 'resize',
      'clientId': session.monkeyMuxClientId,
      'width': columns,
      'height': rows,
      if (cellWidth != null &&
          cellWidth > 0 &&
          cellHeight != null &&
          cellHeight > 0) ...{
        'cellWidth': cellWidth,
        'cellHeight': cellHeight,
      },
      if (redraw) 'redraw': true,
    }, priority: priority);
  }

  @override
  bool get clientCommandsUseControlChannel => true;

  /// The named MonkeyMux workspace attached to this connection, if any.
  static String? workspaceName(SshSession session) {
    if (session.remoteMuxBackend != RemoteMuxBackend.monkeyMux) return null;
    final name = session.remoteMuxSessionName?.trim();
    return name == null || name.isEmpty ? null : name;
  }

  /// The control connection that can carry this chat. During shell startup
  /// the navigator may already be watching a workspace. Only use a live
  /// channel that listed this exact bridge on this session, without claiming
  /// that the terminal has attached to that workspace.
  static String? acpStreamWorkspaceName(SshSession session, String bridgeId) {
    final attached = workspaceName(session);
    if (attached != null) return attached;
    for (final state in _states.values) {
      final observer = state.observer;
      if (observer == null ||
          !identical(observer.session, session) ||
          !observer.isControlChannelReady ||
          !(observer.connectionStatus?.supportsAcpStreams ?? false)) {
        continue;
      }
      final windows = observer._statusWindows;
      if (windows != null &&
          windows.any((w) => w.nativeAcpBridgeId == bridgeId)) {
        return observer.sessionName;
      }
    }
    return null;
  }

  /// The connection among [sessions], all to one host, that should carry
  /// native chat traffic, or `null` when there are none.
  ///
  /// Any workspace server on the host can relay any of its bridges, while a
  /// connection without one needs an SSH channel per chat and runs out after
  /// two. One whose helper install awaits approval cannot reach a bridge.
  static SshSession? nativeChatSession(
    Iterable<SshSession> sessions, {
    String? bridgeId,
  }) {
    int rank(SshSession session) {
      final id = session.connectionId;
      final helperReady = MonkeyMuxInstallerService.helperReady(id);
      if (session.isClosing || helperReady == false) return -1;
      final workspace = bridgeId == null
          ? workspaceName(session)
          : acpStreamWorkspaceName(session, bridgeId);
      final observer = workspace == null
          ? null
          : _states[_MonkeyMuxWatchKey(id, workspace)]?.observer;
      final relays =
          observer != null &&
          observer.isControlChannelReady &&
          (observer.connectionStatus?.supportsAcpStreams ?? false);
      return (relays ? 4 : 0) +
          (workspace != null ? 2 : 0) +
          (helperReady ?? false ? 1 : 0);
    }

    SshSession? best;
    var bestRank = 0;
    for (final session in sessions) {
      final sessionRank = rank(session);
      if (best == null || sessionRank > bestRank) {
        best = session;
        bestRank = sessionRank;
      }
    }
    return best;
  }

  /// Whether native chats on [session] attach over its workspace control
  /// connection, as far as its server has said yet. Each other chat needs an
  /// SSH channel of its own.
  bool relaysAcpStreams(SshSession session) {
    final workspace = workspaceName(session);
    if (workspace == null) return false;
    return _states[_MonkeyMuxWatchKey(session.connectionId, workspace)]
            ?.serverStatus
            ?.supportsAcpStreams ??
        false;
  }

  /// Opens [bridgeId] over [session]'s workspace control connection.
  ///
  /// Returns `null` when no attached or watching workspace can relay this
  /// bridge, so the caller attaches over SSH instead.
  ///
  /// The decision uses the hello of the control connection the stream will
  /// travel on. Other connections can reach a different server: an upgrade
  /// keeps the outgoing helper alive as a native bridge host, and a channel
  /// opened before the upgrade stays connected to it. When that channel's
  /// server is older than [installedVersion] it reconnects once, which reaches
  /// whichever helper now owns the workspace socket.
  Future<MonkeyMuxAcpStream?> openAcpStream(
    SshSession session,
    String bridgeId, {
    String? installedVersion,
  }) async {
    final workspace = acpStreamWorkspaceName(session, bridgeId);
    if (workspace == null || isAppReviewDemoSession(session)) return null;
    final key = _MonkeyMuxWatchKey(session.connectionId, workspace);
    final state = _stateFor(key);
    var observer = _resolveObserver(session, workspace, key);
    var status = await observer.ensureConnectionStatus();
    if (!(status?.supportsAcpStreams ?? false)) {
      final pending = state.outgoingHelperRecycle;
      final version = status?.version?.trim();
      final installed = installedVersion?.trim();
      if (pending != null) {
        await pending;
      } else if (version != null &&
          version.isNotEmpty &&
          installed != null &&
          installed.isNotEmpty &&
          version != installed &&
          version != state.outgoingHelperVersion) {
        // Remember the version left behind so a server that really is older
        // (an update the user declined) is not reconnected on every attach.
        state.outgoingHelperVersion = version;
        final recycle = resetServerRuntime(session.connectionId, workspace);
        state.outgoingHelperRecycle = recycle;
        try {
          await recycle;
        } finally {
          if (identical(state.outgoingHelperRecycle, recycle)) {
            state.outgoingHelperRecycle = null;
          }
        }
      } else {
        return null;
      }
      observer = _resolveObserver(session, workspace, key);
      status = await observer.ensureConnectionStatus();
      if (!(status?.supportsAcpStreams ?? false)) return null;
    }
    return observer.openAcpStream(
      bridgeId,
      paced: status?.supportsOutputPace ?? false,
    );
  }

  /// Whether [session]'s workspace server supports `run_command` options
  /// (`stdin`, `timeoutMs`, and `keepPartialOutput`).
  Future<bool> supportsRunCommandOptions(
    SshSession session,
    String sessionName,
  ) async {
    if (isAppReviewDemoSession(session)) return false;
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    final observer = _resolveObserver(session, sessionName, key);
    final status = await observer.ensureConnectionStatus();
    return status?.supportsRunCommandOptions ?? false;
  }

  /// Whether [session]'s workspace server supports `run_command` streaming
  /// (`command_chunk` frames and `stdoutOnly`).
  Future<bool> supportsRunCommandStream(
    SshSession session,
    String sessionName,
  ) async {
    if (isAppReviewDemoSession(session)) return false;
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    final observer = _resolveObserver(session, sessionName, key);
    final status = await observer.ensureConnectionStatus();
    return status?.supportsRunCommandStream ?? false;
  }

  /// Whether [session]'s workspace server preserves double quotes in Windows
  /// `cmd.exe` commands passed to `run_command`.
  Future<bool> supportsWindowsRawRunCommand(
    SshSession session,
    String sessionName,
  ) async {
    if (isAppReviewDemoSession(session)) return false;
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    final observer = _resolveObserver(session, sessionName, key);
    final status = await observer.ensureConnectionStatus();
    return status?.supportsWindowsRawRunCommand ?? false;
  }

  /// Runs a short-lived command through the MonkeyMux control client.
  ///
  /// When the server advertises [monkeyMuxRunCommandOptionsCapability],
  /// [stdin], [timeout] (up to [monkeyMuxMaxRunCommandTimeout]), and
  /// [keepPartialOutputOnTimeout] are forwarded to the remote `run_command`
  /// handler.
  @override
  Future<TerminalClientCommandResult> runClientCommand(
    SshSession session,
    String sessionName,
    String command, {
    SshExecPriority priority = SshExecPriority.normal,
    String? stdin,
    bool Function()? cancelled,
    Duration? timeout,
    bool keepPartialOutputOnTimeout = false,
  }) async {
    if (isAppReviewDemoSession(session)) {
      return TerminalClientCommandResult(
        output: 'demo command completed: $command\n',
        exitCode: 0,
      );
    }
    final response = await _runControlCommand(
      session,
      sessionName,
      <String, Object?>{
        'type': 'run_command',
        'command': command,
        if (stdin != null && stdin.isNotEmpty) 'stdin': stdin,
        if (timeout != null && timeout > Duration.zero)
          'timeoutMs': timeout.inMilliseconds,
        if (keepPartialOutputOnTimeout) 'keepPartialOutput': true,
      },
      priority: priority,
      useWorkspaceChannel: true,
      cancelled: cancelled,
    );
    return TerminalClientCommandResult(
      output: response.data ?? '',
      // The server omits a zero exit code (`omitempty`), so a reply without
      // one is a success unless the command timed out.
      exitCode: response.timedOut ? null : (response.exitCode ?? 0),
      timedOut: response.timedOut,
    );
  }

  /// Runs a command through the MonkeyMux control client with incremental
  /// `command_chunk` streaming (requires [monkeyMuxRunCommandStreamCapability]).
  Future<TerminalClientCommandResult> runStreamingClientCommand(
    SshSession session,
    String sessionName,
    String command, {
    SshExecPriority priority = SshExecPriority.normal,
    String? stdin,
    Duration? timeout,
    bool keepPartialOutputOnTimeout = false,
    bool stdoutOnly = false,
    ValueChanged<String>? onStdoutChunk,
    ValueChanged<String>? onStderrChunk,
  }) async {
    if (isAppReviewDemoSession(session)) {
      final output = 'demo command completed: $command\n';
      onStdoutChunk?.call(output);
      return TerminalClientCommandResult(output: output, exitCode: 0);
    }
    final streamedOutput = StringBuffer();
    void handleChunk(String stream, String data) {
      if (data.isEmpty) return;
      if (stream == 'stderr') {
        if (!stdoutOnly) streamedOutput.write(data);
        onStderrChunk?.call(data);
      } else {
        streamedOutput.write(data);
        onStdoutChunk?.call(data);
      }
    }

    final response = await _runControlCommand(
      session,
      sessionName,
      <String, Object?>{
        'type': 'run_command',
        'command': command,
        if (stdin != null && stdin.isNotEmpty) 'stdin': stdin,
        if (timeout != null && timeout > Duration.zero)
          'timeoutMs': timeout.inMilliseconds,
        if (keepPartialOutputOnTimeout) 'keepPartialOutput': true,
        'streamOutput': true,
        if (stdoutOnly) 'stdoutOnly': true,
      },
      priority: priority,
      useWorkspaceChannel: true,
      onChunk: handleChunk,
    );
    final buffered = response.data ?? '';
    if (buffered.isNotEmpty) {
      streamedOutput.write(buffered);
      onStdoutChunk?.call(buffered);
    }
    return TerminalClientCommandResult(
      output: streamedOutput.toString(),
      exitCode: response.timedOut ? null : (response.exitCode ?? 0),
      timedOut: response.timedOut,
    );
  }

  /// Whether the running MonkeyMux server for [sessionName] advertises atomic
  /// in-place window restarts and ACP bridge replacement.
  bool supportsWindowRestart(SshSession session, String sessionName) =>
      _states[_MonkeyMuxWatchKey(session.connectionId, sessionName)]
          ?.serverStatus
          ?.supportsWindowRestart ??
      false;

  /// Whether the running MonkeyMux server for [sessionName] advertises atomic
  /// in-place terminal <-> native ACP promote and demote.
  bool supportsWindowPromoteDemote(SshSession session, String sessionName) =>
      _states[_MonkeyMuxWatchKey(session.connectionId, sessionName)]
          ?.serverStatus
          ?.supportsWindowPromoteDemote ??
      false;

  /// Gracefully stops a live CLI agent running in [windowId] and adopts its
  /// verified exact session identity into a persistent native ACP bridge in
  /// place, preserving `@N`, order, pin state, and `cwd`.
  Future<MonkeyMuxWindowPromoteResult> promoteWindowToAcp(
    SshSession session,
    String sessionName, {
    required String windowId,
    required String providerId,
    required String provider,
    required String command,
    String? cwd,
    bool nativeAcpDefaultStore = false,
    bool? orchestratorMcp,
    bool unverified = false,
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    if (isAppReviewDemoSession(session)) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.unsupportedVersion,
        'Open in Native Chat is not available in demo mode.',
      );
    }
    final normalizedWindowId = windowId.trim();
    if (normalizedWindowId.isEmpty) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.invalidLaunch,
        'Missing target window identifier.',
      );
    }
    if (workspaceName(session) != sessionName) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'Promoting a terminal window requires an active MonkeyMux workspace.',
      );
    }
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    final observer = _resolveObserver(session, sessionName, key);
    final status = await observer.ensureConnectionStatus();
    if (observer.isDisposed ||
        !observer.isControlChannelReady ||
        !identical(_states[key]?.observer, observer) ||
        workspaceName(session) != sessionName) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'Promoting a terminal window requires an active MonkeyMux workspace.',
      );
    }
    if (!(status?.supportsWindowPromoteDemote ?? false)) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.unsupportedVersion,
        'Update the MonkeyMux helper on this host to switch sessions in place.',
      );
    }
    final trimmedCwd = cwd?.trim();
    final response = await observer.runCommand({
      'type': 'promote_window_to_acp',
      if (nativeAcpDefaultStore) 'nativeAcpDefaultStore': true,
      'windowId': normalizedWindowId,
      'providerId': providerId,
      'provider': provider,
      'command': command,
      if (trimmedCwd != null && trimmedCwd.isNotEmpty) 'cwd': trimmedCwd,
      'orchestratorMcp': ?(unverified ? false : orchestratorMcp),
      if (unverified) 'orchestratorMcpUnverified': true,
    }, priority: priority);
    final rawData = response.data?.trim();
    String? bridgeId;
    String? promotedWindowId;
    if (rawData != null && rawData.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawData);
        if (decoded is Map<String, Object?>) {
          bridgeId = (decoded['bridgeId'] as String?)?.trim();
          promotedWindowId = (decoded['windowId'] as String?)?.trim();
        }
      } on FormatException {
        bridgeId = null;
      }
    }
    bridgeId ??= response.window?.nativeAcpBridgeId?.trim();
    promotedWindowId ??= response.window?.id?.trim() ?? normalizedWindowId;
    final agentTool = response.agentTool?.trim() ?? '';
    final agentSessionId = response.agentSessionId?.trim() ?? '';
    if (bridgeId == null ||
        !isValidMonkeyMuxAcpBridgeId(bridgeId) ||
        agentTool.isEmpty ||
        agentSessionId.isEmpty) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperProcess,
        'MonkeyMux did not return a valid promoted ACP bridge.',
      );
    }
    return MonkeyMuxWindowPromoteResult(
      bridgeId: bridgeId,
      windowId: promotedWindowId,
      agentTool: agentTool,
      agentSessionId: agentSessionId,
      window: response.window,
    );
  }

  /// Stops an active native ACP chat window and relaunches its backing CLI
  /// resumed to the exact session ID in place, preserving `@N`, order, pin
  /// state, and `cwd`.
  Future<TmuxWindow?> demoteAcpWindowToTerminal(
    SshSession session,
    String sessionName, {
    required String windowId,
    String? agentTool,
    String? agentSessionId,
    bool startInYoloMode = false,
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    if (isAppReviewDemoSession(session)) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.unsupportedVersion,
        'Drop to Terminal is not available in demo mode.',
      );
    }
    final normalizedWindowId = windowId.trim();
    if (normalizedWindowId.isEmpty) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.invalidLaunch,
        'Missing target window identifier.',
      );
    }
    if (workspaceName(session) != sessionName) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'Dropping to a terminal requires an active MonkeyMux workspace.',
      );
    }
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    final observer = _resolveObserver(session, sessionName, key);
    final status = await observer.ensureConnectionStatus();
    if (observer.isDisposed ||
        !observer.isControlChannelReady ||
        !identical(_states[key]?.observer, observer) ||
        workspaceName(session) != sessionName) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'Dropping to a terminal requires an active MonkeyMux workspace.',
      );
    }
    if (!(status?.supportsWindowPromoteDemote ?? false)) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.unsupportedVersion,
        'Update the MonkeyMux helper on this host to drop to a terminal.',
      );
    }
    final trimmedTool = agentTool?.trim();
    final trimmedSessionId = agentSessionId?.trim();
    final response = await observer.runCommand({
      'type': 'demote_acp_window_to_terminal',
      'windowId': normalizedWindowId,
      if (trimmedTool != null && trimmedTool.isNotEmpty)
        'agentTool': trimmedTool,
      if (trimmedSessionId != null && trimmedSessionId.isNotEmpty)
        'agentSessionId': trimmedSessionId,
      if (startInYoloMode) 'startInYoloMode': true,
    }, priority: priority);
    return response.window;
  }

  /// Restarts a resumable terminal window in place so it launches the
  /// currently installed version of its agent and resumes its session.
  Future<TmuxWindow?> restartWindow(
    SshSession session,
    String sessionName, {
    int? windowIndex,
    String? windowId,
    bool startInYoloMode = false,
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    if (isAppReviewDemoSession(session)) {
      return null;
    }
    final normalizedWindowId = windowId?.trim();
    final hasWindowId =
        normalizedWindowId != null && normalizedWindowId.isNotEmpty;
    final resolvedWindowIndex = hasWindowId ? null : windowIndex;
    final response = await _runControlCommand(
      session,
      sessionName,
      {
        'type': 'restart_window',
        if (hasWindowId) 'windowId': normalizedWindowId,
        'windowIndex': ?resolvedWindowIndex,
        if (startInYoloMode) 'startInYoloMode': true,
      },
      priority: priority,
      useWorkspaceChannel: true,
    );
    return response.window;
  }

  /// Starts an ACP bridge directly inside the existing MonkeyMux server.
  ///
  /// This preserves the server's inherited login/security environment without
  /// spawning a second detached helper process.
  ///
  /// When [replaceBridgeId] is provided, verifies that the active workspace
  /// control channel is attached and advertises `window-restart-v1` before
  /// requesting in-place replacement. [replacementPolicy] resolves the
  /// current host setting once the control channel is ready.
  ///
  /// [resumeSessionId] names the session the agent is started to load, so
  /// the server can answer with the bridge that already runs it.
  Future<TerminalClientCommandResult> startAcpBridge(
    SshSession session,
    String sessionName, {
    required String providerId,
    required String provider,
    required String command,
    required String cwd,
    bool nativeAcpDefaultStore = false,
    bool? orchestratorMcp,
    bool unverified = false,
    Future<MonkeyMuxOrchestratorPolicy> Function()? replacementPolicy,
    String? replaceBridgeId,
    String? resumeSessionId,
    bool Function()? cancelled,
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    if (isAppReviewDemoSession(session)) {
      if (replaceBridgeId != null) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.unsupportedVersion,
          'In-place ACP bridge replacement is not available in demo mode.',
        );
      }
      return const TerminalClientCommandResult(
        output: '{"version":1,"type":"started","bridgeId":"00000000000000000000000000000000"}',
        exitCode: 0,
      );
    }
    if (replaceBridgeId != null) {
      final normalizedReplaceBridgeId = replaceBridgeId.trim();
      if (!isValidMonkeyMuxAcpBridgeId(normalizedReplaceBridgeId)) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidBridgeId,
          'The ACP bridge identifier is invalid.',
        );
      }
      if (workspaceName(session) != sessionName) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
          'In-place ACP bridge replacement requires an active MonkeyMux '
          'workspace.',
        );
      }
      final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
      final observer = _resolveObserver(session, sessionName, key);
      final status = await observer.ensureConnectionStatus();
      // A live revoke can be queued during the initial ping. Read the
      // replacement policy after it and check the same channel is still live.
      final policy = replacementPolicy == null
          ? (enabled: orchestratorMcp, unverified: unverified)
          : await replacementPolicy();
      if (observer.isDisposed ||
          !observer.isControlChannelReady ||
          !identical(observer._connectionStatus, status) ||
          !identical(_states[key]?.observer, observer) ||
          workspaceName(session) != sessionName) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
          'In-place ACP bridge replacement requires an active MonkeyMux '
          'workspace.',
        );
      }
      if (!(status?.supportsWindowRestart ?? false)) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.unsupportedVersion,
          'The active MonkeyMux server does not support in-place ACP bridge '
          'replacement.',
        );
      }
      final _MonkeyMuxControlResponse response;
      try {
        response = await observer.runCommand(
          {
            'type': 'start_acp_bridge',
            if (nativeAcpDefaultStore) 'nativeAcpDefaultStore': true,
            // This device shows the bridge directly. Leave the shared terminal
            // selected for the other attached clients.
            'background': true,
            'providerId': providerId,
            'provider': provider,
            'command': command,
            'cwd': cwd,
            'orchestratorMcp': ?(policy.unverified ? false : policy.enabled),
            if (policy.unverified) 'orchestratorMcpUnverified': true,
            'replaceBridgeId': normalizedReplaceBridgeId,
            'resumeSessionId': ?resumeSessionId,
          },
          priority: priority,
          cancelled: cancelled,
        );
      } on _MonkeyMuxControlCommandException catch (error) {
        throw monkeyMuxAcpStartRefused(error.message);
      }
      return TerminalClientCommandResult(
        output: response.data ?? '',
        // The server omits a zero exit code (`omitempty`), so a reply without
        // one is a success, not an unknown status.
        exitCode: response.exitCode ?? 0,
      );
    }
    final _MonkeyMuxControlResponse response;
    try {
      response = await _runControlCommand(
        session,
        sessionName,
        {
          'type': 'start_acp_bridge',
          if (nativeAcpDefaultStore) 'nativeAcpDefaultStore': true,
          // This device shows the bridge directly. Leave the shared terminal
          // selected for the other attached clients.
          'background': true,
          'providerId': providerId,
          'provider': provider,
          'command': command,
          'cwd': cwd,
          'orchestratorMcp': ?(unverified ? false : orchestratorMcp),
          if (unverified) 'orchestratorMcpUnverified': true,
          'resumeSessionId': ?resumeSessionId,
        },
        priority: priority,
        useWorkspaceChannel: true,
        cancelled: cancelled,
      );
    } on _MonkeyMuxControlCommandException catch (error) {
      // The server answered, and said why not. Anything else here is the
      // helper or the connection failing.
      throw monkeyMuxAcpStartRefused(error.message);
    }
    return TerminalClientCommandResult(
      output: response.data ?? '',
      // The server omits a zero exit code (`omitempty`), so a reply without
      // one is a success, not an unknown status.
      exitCode: response.exitCode ?? 0,
    );
  }

  /// Updates whether [sessionName] exposes MonkeyMux workspace orchestrator
  /// MCP tools to agents on this host.
  ///
  /// Returns `true` when the remote server accepted the update, or `false` on
  /// App Review demo sessions and older helpers that do not advertise
  /// [monkeyMuxOrchestratorMcpCapability].
  Future<bool> setOrchestratorMcp(
    SshSession session,
    String sessionName, {
    required bool enabled,
    bool unverified = false,
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    if (isAppReviewDemoSession(session)) return false;
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    final status = _states[key]?.serverStatus;
    if (status != null && !status.supportsOrchestratorMcp) return false;
    try {
      await _runControlCommand(session, sessionName, {
        'type': 'set_orchestrator_mcp',
        'orchestratorMcp': enabled && !unverified,
        if (unverified) 'orchestratorMcpUnverified': true,
      }, priority: priority);
      return true;
    } on _MonkeyMuxControlCommandException catch (error) {
      if (error.message.startsWith('unsupported command')) return false;
      rethrow;
    }
  }

  /// Updates the host-wide MonkeyMux workspace orchestrator policy over an
  /// open SSH connection even without an attached MonkeyMux terminal
  /// workspace (for example after detaching to the login shell or opening a
  /// native ACP chat directly).
  ///
  /// Only uses an already-installed compatible MonkeyMux helper without
  /// triggering an upload (including older compatible helpers when the bundled
  /// payload has not been uploaded yet after an app update), and returns
  /// `false` when no compatible MonkeyMux helper is installed.
  Future<bool> setHostOrchestratorMcp(
    SshSession session, {
    required bool enabled,
    bool unverified = false,
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    if (isAppReviewDemoSession(session)) return false;
    MonkeyMuxInstallation? installation;
    try {
      final ensured = await _installer.ensureInstalled(
        session,
        priority: priority,
      );
      if (monkeyMuxVersionSupportsOrchestratorMcp(ensured.version)) {
        installation = ensured;
      }
    } on MonkeyMuxInstallException {
      installation = null;
    }
    installation ??= await _findInstalledOrchestratorHelper(
      session,
      priority: priority,
    );
    if (installation == null) {
      return false;
    }
    final command = _helperCommand(
      installation.executablePath,
      'set-orchestrator-mcp ${_orchestratorMode(enabled, unverified, installation.version)}',
      windows: installation.isWindows,
    );
    final exitCode = await session.runQueuedExec(() async {
      final channel = await openSshExec(
        session.execute(command),
        const Duration(seconds: 5),
      );
      final stdoutSub = channel.stdout.listen((_) {}, onError: (_) {});
      final stderrSub = channel.stderr.listen((_) {}, onError: (_) {});
      try {
        await channel.done.timeout(_oneShotControlResponseTimeout);
      } finally {
        unawaited(stdoutSub.cancel());
        unawaited(stderrSub.cancel());
        await _closeMonkeyMuxExecSession(
          channel,
          ownerSession: session,
          operation: 'set_orchestrator_mcp',
        );
      }
      return channel.exitCode;
    }, priority: priority);
    if (exitCode != 0) {
      throw MonkeyMuxInstallException(
        'MonkeyMux failed to update orchestrator policy (exit ${exitCode ?? 'unknown'}).',
      );
    }
    return true;
  }

  /// Discovers and validates the newest already-installed MonkeyMux helper
  /// binary that supports `set-orchestrator-mcp`, without requiring the
  /// currently bundled payload to be installed.
  Future<MonkeyMuxInstallation?> _findInstalledOrchestratorHelper(
    SshSession session, {
    required SshExecPriority priority,
  }) async {
    const helperMarker = '__monkeymux_orch_helper__:';
    final isWindows = session.remoteIsWindows;
    final command = isWindows
        ? buildWindowsPowerShellCommand(
            powerShellUtf8OutputScript(
              r"$root=Join-Path $env:USERPROFILE '.monkeyssh\bin\monkeymux'; "
              r'if(Test-Path -LiteralPath $root){ '
              r'$ri=Get-Item -LiteralPath $root -Force; '
              r'if(-not ($ri.Attributes -band [IO.FileAttributes]::ReparsePoint)){ '
              r'$dirs=Get-ChildItem -LiteralPath $root -Directory -Force | '
              r'Where-Object{-not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)}; '
              r'foreach($v in $dirs){ '
              r'$plats=Get-ChildItem -LiteralPath $v.FullName -Directory -Force | '
              r'Where-Object{-not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)}; '
              r'foreach($p in $plats){ '
              r'$bins=@(); '
              r"$d=Join-Path $p.FullName 'monkeymux.exe'; "
              r'if(Test-Path -LiteralPath $d -PathType Leaf){$bins+=Get-Item -LiteralPath $d -Force} '
              r'$shas=Get-ChildItem -LiteralPath $p.FullName -Directory -Force | '
              r'Where-Object{-not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)}; '
              r'foreach($s in $shas){ '
              r"$n=Join-Path $s.FullName 'monkeymux.exe'; "
              r'if(Test-Path -LiteralPath $n -PathType Leaf){$bins+=Get-Item -LiteralPath $n -Force} '
              '} '
              r'foreach($b in $bins){ '
              r'if($b.Attributes -band [IO.FileAttributes]::ReparsePoint){continue} '
              r'$ver=(& $b.FullName version 2>$null | Select-Object -First 1); '
              r'if($ver){$vt=$ver.ToString().Trim(); '
              r'if($vt){[void]$__flOut.Append("__monkeymux_orch_helper__:$vt`t$($b.FullName)`n")}} '
              '} } } } }',
            ),
          )
        : r'root="$HOME/.monkeyssh/bin/monkeymux"; '
              r'[ -d "$root" ] && [ ! -L "$root" ] || exit 0; '
              r'for helper in "$root"/*/*/monkeymux; do '
              r'plat=${helper%/*}; verdir=${plat%/*}; '
              r'[ -f "$helper" ] && [ -x "$helper" ] && [ ! -L "$helper" ] '
              r'&& [ ! -L "$plat" ] && [ ! -L "$verdir" ] || continue; '
              '$monkeyMuxCheckDiscoveredMacHelper'
              r'ver=$("$helper" version 2>/dev/null | head -n 1); '
              r'[ -n "$ver" ] || continue; '
              r'''printf '__monkeymux_orch_helper__:%s\t%s\n' "$ver" "$helper"; '''
              'done';
    try {
      return await session.runQueuedExec(() {
        ((int, int, int), MonkeyMuxInstallation)? best;
        return _readHelperLines<MonkeyMuxInstallation>(
          session,
          command,
          operation: 'orchestrator_helper_discovery',
          onLine: (line) {
            final parsed = _parseDiscoveredOrchestratorHelperLine(
              line,
              marker: helperMarker,
              isWindows: isWindows,
            );
            if (parsed != null &&
                (best == null ||
                    _compareMonkeyMuxSemver(parsed.$1, best!.$1) > 0)) {
              best = parsed;
            }
            return const (done: false, value: null);
          },
          onIncomplete: () => best?.$2,
        );
      }, priority: priority);
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.status',
        'installed_orchestrator_helper_unavailable',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      return null;
    }
  }

  static ((int, int, int), MonkeyMuxInstallation)?
  _parseDiscoveredOrchestratorHelperLine(
    String line, {
    required String marker,
    required bool isWindows,
  }) {
    if (!line.startsWith(marker)) return null;
    final payload = line.substring(marker.length);
    final tabIndex = payload.indexOf('\t');
    if (tabIndex <= 0) return null;
    final version = payload.substring(0, tabIndex).trim();
    final semver = _parseMonkeyMuxSemver(version);
    if (semver == null ||
        _compareMonkeyMuxSemver(semver, _monkeyMuxMinOrchestratorMcpVersion) <
            0) {
      return null;
    }
    final executablePath = payload.substring(tabIndex + 1).replaceAll('\r', '');
    if (executablePath.isEmpty ||
        executablePath.contains('\x00') ||
        executablePath.contains('\n')) {
      return null;
    }
    if (!isWindows) {
      if (!executablePath.startsWith('/')) return null;
      final parts = executablePath.split('/');
      if (parts.length < 6 ||
          parts.contains('..') ||
          parts.last != 'monkeymux' ||
          parts[parts.length - 4] != 'monkeymux' ||
          parts[parts.length - 5] != 'bin' ||
          parts[parts.length - 6] != '.monkeyssh') {
        return null;
      }
      final platform = parts[parts.length - 2];
      if (platform.isEmpty || platform == '.') return null;
      return (
        semver,
        MonkeyMuxInstallation(
          executablePath: executablePath,
          platform: platform,
          version: version,
        ),
      );
    }
    if (!RegExp(r'^[A-Za-z]:\\').hasMatch(executablePath)) return null;
    final parts = executablePath.split(r'\');
    if (parts.length < 6 ||
        parts.contains('..') ||
        parts.last.toLowerCase() != 'monkeymux.exe') {
      return null;
    }
    String? platform;
    if (parts.length >= 7 &&
        parts[parts.length - 5].toLowerCase() == 'monkeymux' &&
        parts[parts.length - 6].toLowerCase() == 'bin' &&
        parts[parts.length - 7].toLowerCase() == '.monkeyssh') {
      platform = parts[parts.length - 3];
    } else if (parts[parts.length - 4].toLowerCase() == 'monkeymux' &&
        parts[parts.length - 5].toLowerCase() == 'bin' &&
        parts[parts.length - 6].toLowerCase() == '.monkeyssh') {
      platform = parts[parts.length - 2];
    }
    if (platform == null || !platform.toLowerCase().startsWith('windows-')) {
      return null;
    }
    return (
      semver,
      MonkeyMuxInstallation(
        executablePath: executablePath,
        platform: platform,
        version: version,
      ),
    );
  }

  /// Sends a push notification control operation (`push_register`,
  /// `push_unregister`, `push_presence` or `push_test_targeted`; see
  /// docs/push-notifications.md).
  Future<MonkeyMuxPushControlResult> runPushControl(
    SshSession session,
    String sessionName,
    Map<String, Object?> command, {
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    if (isAppReviewDemoSession(session)) {
      return const MonkeyMuxPushControlResult(ok: false, unsupported: true);
    }
    // Older servers assign every foreground report to their active terminal.
    // An idle report lets that terminal's pushes through. The app still
    // suppresses a foreground push for the exact chat it shows.
    var payload = command;
    if (command case {
      'type': 'push_presence',
      'push': final Map<String, Object?> report,
    }) {
      final status =
          _states[_MonkeyMuxWatchKey(session.connectionId, sessionName)]
              ?.serverStatus;
      if (!(status?.supportsChatViews ?? false)) {
        if (report['foreground'] == true && report['bridgeId'] != null) {
          payload = {
            ...command,
            'push': {'deviceId': report['deviceId'], 'foreground': false},
          };
        } else if (report['local'] == true && session.terminalParsingPaused) {
          // A legacy server does not forward the covered terminal's alerts
          // to the bar. Keep coverage for any live bridges only.
          payload = {
            ...command,
            'push': {...report, 'alerts': false, 'notices': false},
          };
        }
      }
    }
    final _MonkeyMuxControlResponse response;
    try {
      response = await _runControlCommand(
        session,
        sessionName,
        payload,
        priority: priority,
      );
    } on _MonkeyMuxControlCommandException catch (error) {
      // The helper answered with an error. One too old for push does not
      // know the command; one older than the registration file refuses a
      // file a newer MonkeyMux wrote. Neither can take part until it is
      // updated. An unregister either refused still fails: another session
      // on the machine may run a newer helper that holds the registration,
      // so it stays pending for an updated session to remove.
      final message = error.message;
      return MonkeyMuxPushControlResult(
        ok: false,
        unsupported:
            command['type'] != 'push_unregister' &&
            (message.startsWith('unsupported command') ||
                message.contains('written by a newer MonkeyMux')),
      );
    }
    return MonkeyMuxPushControlResult(
      ok: true,
      result: response.pushResult,
      events: response.pushEvents,
      heartbeatSeconds: response.pushHeartbeatSeconds,
      testTarget: switch ((command['type'], response.type, response.status)) {
        ('push_register', 'push_registered', 'ok') ||
        (
          'push_test_targeted',
          'push_test_result',
          'ok',
        ) => response.pushTestTarget,
        _ => null,
      },
    );
  }

  /// Returns metadata for an already-running MonkeyMux server, if any.
  Future<MonkeyMuxServerStatus?> runningServerStatus(
    SshSession session,
    MonkeyMuxInstallation installation,
    String sessionName, {
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    final controlCommand = _buildMonkeyMuxControlCommand(
      installation,
      sessionName,
    );
    try {
      final status = await session.runQueuedExec(
        () => _readRunningServerStatus(session, controlCommand),
        priority: priority,
      );
      if (status != null) {
        _stateFor(_MonkeyMuxWatchKey(session.connectionId, sessionName))
                .serverStatus =
            status;
      }
      return status;
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.status',
        'unavailable',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      return null;
    }
  }

  /// Checks for saved windows after the live-server probe found no session.
  Future<MonkeyMuxRecoveryOffer?> recoveryOffer(
    SshSession session,
    MonkeyMuxInstallation installation,
    String sessionName,
  ) async {
    final version = _parseMonkeyMuxSemver(installation.version);
    if (version == null || _compareMonkeyMuxSemver(version, (0, 1, 316)) < 0) {
      return null;
    }
    final windows = installation.isWindows;
    final command = _helperCommand(
      installation.executablePath,
      'recovery-info ${_monkeyMuxQuoteArg(sessionName, windows: windows)}',
      windows: windows,
    );
    // Only an explicit null means it is safe to start fresh. A banner,
    // malformed output, or a lost channel says nothing about saved windows.
    return session.runQueuedExec(
      () => _readHelperLines<MonkeyMuxRecoveryOffer>(
        session,
        command,
        operation: 'recovery_info',
        onLine: (line) {
          final offer = _parseRecoveryOffer(line);
          return (done: offer != null || line == 'null', value: offer);
        },
        onIncomplete: () => throw const MonkeyMuxInstallException(
          'Could not check for saved MonkeyMux windows.',
        ),
      ),
    );
  }

  /// Returns the version the installed helper binary reports for itself.
  ///
  /// [MonkeyMuxInstallation.version] is only the packaging label taken from the
  /// bundled manifest, while `attach` decides whether to restart a running
  /// server by comparing it against the version compiled into the binary. The
  /// binary's own answer is therefore the authority on whether an update would
  /// actually happen. Returns null when the probe fails.
  Future<String?> installedHelperVersion(
    SshSession session,
    MonkeyMuxInstallation installation, {
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    final command = _helperCommand(
      installation.executablePath,
      'version',
      windows: installation.isWindows,
    );
    try {
      final version = await session.runQueuedExec(
        () => _readHelperOutput(session, command),
        priority: priority,
      );
      DiagnosticsLogService.instance.debug(
        'monkeymux.status',
        'helper_version_probed',
        fields: {
          'connectionId': session.connectionId,
          'matchesManifest': version == installation.version.trim(),
        },
      );
      return version;
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.status',
        'helper_version_unavailable',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      return null;
    }
  }

  /// Returns running server status using any already-installed helper version.
  Future<MonkeyMuxServerStatus?> runningServerStatusFromInstalledHelpers(
    SshSession session,
    String sessionName, {
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    if (session.remoteIsWindows) {
      // This best-effort pre-install probe relies on a POSIX shell glob loop
      // that Windows shells cannot evaluate. Skip it; the version-specific
      // status probe (runningServerStatus) runs after install with the correct
      // Windows quoting, and `attach` still negotiates version mismatches.
      return null;
    }
    final command =
        r'for helper in "$HOME"/.monkeyssh/bin/monkeymux/*/*/monkeymux; do '
        r'[ -x "$helper" ] || continue; '
        '$monkeyMuxCheckDiscoveredMacHelper'
        r'"$helper" control --json '
        '${_monkeyMuxWorkspaceArg(sessionName, windows: false)}'
        ' 2>/dev/null && exit 0; done; exit 1';
    try {
      final status = await session.runQueuedExec(
        () => _readRunningServerStatus(session, command),
        priority: priority,
      );
      if (status == null) {
        return null;
      }
      // Any old helper can dial the workspace socket. Its hello reports the
      // server's version, not the client's, so do not reuse the first helper
      // in glob order. Match the binary's version, not its packaging directory.
      final installation = await _findInstalledHelperForVersion(
        session,
        status.version,
        priority: priority,
      );
      final discoveredStatus = MonkeyMuxServerStatus(
        version: status.version,
        capabilities: status.capabilities,
        nativeAcpWindowCount: status.nativeAcpWindowCount,
        unrestoredWindowCount: status.unrestoredWindowCount,
        installation: installation,
      );
      _stateFor(_MonkeyMuxWatchKey(session.connectionId, sessionName))
              .serverStatus =
          discoveredStatus;
      return discoveredStatus;
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.status',
        'installed_helper_unavailable',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      return null;
    }
  }

  Future<MonkeyMuxInstallation?> _findInstalledHelperForVersion(
    SshSession session,
    String? version, {
    required SshExecPriority priority,
  }) async {
    final runningVersion = version?.trim();
    if (runningVersion == null || runningVersion.isEmpty) {
      return null;
    }
    const helperMarker = '__monkeymux_helper__:';
    final command =
        r'for helper in "$HOME"/.monkeyssh/bin/monkeymux/*/*/monkeymux; do '
        r'[ -x "$helper" ] || continue; '
        '$monkeyMuxCheckDiscoveredMacHelper'
        r'[ "$("$helper" version 2>/dev/null)" = '
        '${shellEscapePosix(runningVersion)} ] || continue; '
        r'''printf '__monkeymux_helper__:%s\n' "$helper"; '''
        'exit 0; done; exit 1';
    try {
      final executablePath = await session.runQueuedExec(
        () => _readHelperOutput(session, command, outputMarker: helperMarker),
        priority: priority,
      );
      if (executablePath == null) {
        return null;
      }
      final parts = executablePath.split('/');
      if (!executablePath.startsWith('/') ||
          parts.length < 4 ||
          parts.last != 'monkeymux') {
        return null;
      }
      return MonkeyMuxInstallation(
        executablePath: executablePath,
        platform: parts[parts.length - 2],
        version: runningVersion,
      );
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.status',
        'matching_helper_unavailable',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      return null;
    }
  }

  Future<_MonkeyMuxControlResponse> _runControlCommand(
    SshSession session,
    String sessionName,
    Map<String, Object?> command, {
    String? requestId,
    SshExecPriority priority = SshExecPriority.normal,
    bool forceOneShot = false,
    bool Function()? cancelled,
    bool useWorkspaceChannel = false,
    void Function(String stream, String data)? onChunk,
  }) async {
    final key = _MonkeyMuxWatchKey(session.connectionId, sessionName);
    final observer =
        useWorkspaceChannel && workspaceName(session) == sessionName
        ? _resolveObserver(session, sessionName, key)
        : _states[key]?.observer;
    if (!forceOneShot && observer != null && !observer.isDisposed) {
      return observer.runCommand(
        command,
        requestId: requestId,
        priority: priority,
        onChunk: onChunk,
        cancelled: cancelled,
      );
    }
    final installation = await _installer.ensureInstalled(
      session,
      priority: priority,
    );
    final activeObserver = _states[key]?.observer;
    if (!forceOneShot && activeObserver != null && !activeObserver.isDisposed) {
      return activeObserver.runCommand(
        command,
        requestId: requestId,
        priority: priority,
        onChunk: onChunk,
        cancelled: cancelled,
      );
    }
    final controlCommand = _buildMonkeyMuxControlCommand(
      installation,
      sessionName,
    );
    final commandId = requestId ?? _nextControlRequestId();
    final request = <String, Object?>{'id': commandId, ...command};
    _MonkeyMuxWindowChangeObserver? delegatedObserver;
    final response = await session.runQueuedExec<_MonkeyMuxControlResponse?>(
      () {
        final currentObserver = _states[key]?.observer;
        if (!forceOneShot &&
            currentObserver != null &&
            !currentObserver.isDisposed) {
          delegatedObserver = currentObserver;
          return Future<_MonkeyMuxControlResponse?>.value();
        }
        final state = _stateFor(key);
        final connectionEpoch = state.nextConnectionEpoch();
        return _runOneShotControlCommand(
          session,
          controlCommand,
          request,
          connectionEpoch: connectionEpoch,
          onServerStatus: (status) {
            final currentState = _stateFor(key);
            if (!currentState.layoutController.acceptServerIncarnation(
              serverId: status.serverId,
              connectionEpoch: connectionEpoch,
            )) {
              return;
            }
            currentState.serverStatus = status;
          },
          onChunk: onChunk,
          cancelled: cancelled,
        );
      },
      priority: priority,
    );
    final delegated = delegatedObserver;
    if (delegated != null) {
      return delegated.runCommand(
        command,
        requestId: requestId,
        priority: priority,
        onChunk: onChunk,
        cancelled: cancelled,
      );
    }
    return response!;
  }

  Future<Map<int, _MonkeyMuxAgentSessionMetadata>?> _loadAgentMetadata(
    SshSession session,
    String sessionName,
    _MonkeyMuxWatchKey key,
    Set<int> panePids,
  ) async {
    if (panePids.isEmpty) {
      return null;
    }

    try {
      DiagnosticsLogService.instance.debug(
        'monkeymux.agent',
        'active_session_metadata_start',
        fields: {
          'connectionId': session.connectionId,
          'paneCount': panePids.length,
        },
      );
      final response = await _runControlCommand(session, sessionName, {
        'type': 'run_command',
        'command': buildAgentActiveSessionMetadataCommand(panePids),
      }, priority: SshExecPriority.low);
      final exitCode = response.exitCode ?? 0;
      if (exitCode != 0) {
        DiagnosticsLogService.instance.debug(
          'monkeymux.agent',
          'active_session_metadata_failed',
          fields: {'connectionId': session.connectionId, 'exitCode': exitCode},
        );
        return null;
      }
      final metadataByPanePid = parseAgentActiveSessionMetadataOutput(
        response.data ?? '',
        panePids,
      );
      _stateFor(key).agentMetadataRefreshedAt = DateTime.now();
      DiagnosticsLogService.instance.info(
        'monkeymux.agent',
        'active_session_metadata_complete',
        fields: {
          'connectionId': session.connectionId,
          'paneCount': panePids.length,
          'matchCount': metadataByPanePid.length,
        },
      );
      return metadataByPanePid;
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'monkeymux.agent',
        'active_session_metadata_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      return null;
    }
  }

  void _scheduleAgentMetadataRefresh(
    SshSession session,
    String sessionName,
    _MonkeyMuxWatchKey key,
    List<TmuxWindow> windows, {
    bool force = false,
    bool bypassFreshTtl = false,
  }) {
    final observer = _states[key]?.observer;
    if (observer?.statusOnly ?? false) return;
    final panePids = _monkeyMuxAgentPanePids(windows);
    // The probe is a POSIX shell script; a Windows helper runs `run_command`
    // through cmd or PowerShell, where it can only fail.
    if (panePids.isEmpty || (observer?.runsOnWindows ?? false)) {
      _states[key]?.cancelAgentMetadataPeriodicRefresh();
      return;
    }
    final state = _stateFor(key);
    if (observer != null) {
      if (!observer.isControlChannelReady) {
        return;
      }
      _ensureAgentMetadataPeriodicRefresh(session, sessionName, key);
    }
    if (state.agentMetadataRequest != null) {
      final activePanePids =
          state.agentMetadataRequestPanePids ?? const <int>{};
      final hasNewPanePids = panePids.any(
        (panePid) => !activePanePids.contains(panePid),
      );
      if (force || hasNewPanePids) {
        state
          ..agentMetadataPendingWindows = windows
          ..agentMetadataPendingForced = true;
      }
      return;
    }
    final lastRefresh = state.agentMetadataRefreshedAt;
    if (!force &&
        !bypassFreshTtl &&
        lastRefresh != null &&
        DateTime.now().difference(lastRefresh) <
            _agentSessionMetadataFreshTtl) {
      return;
    }
    if (force) {
      state.agentMetadataUnchangedCount = 0;
    }
    state.agentMetadataRequestPanePids = panePids;
    late final Future<void> request;
    request = _loadAgentMetadata(session, sessionName, key, panePids).then((
      metadataByPanePid,
    ) {
      if (!identical(state.agentMetadataRequest, request)) {
        return;
      }
      if (metadataByPanePid == null) {
        return;
      }
      state.agentMetadataLastPanePids = Set<int>.of(panePids);
      var changed = false;
      final enrichment = state.layoutController.applyMetadataEnrichment((
        confirmed,
      ) {
        final result = _applyMonkeyMuxAgentSessionMetadata(
          confirmed,
          metadataByPanePid,
          refreshedPanePids: panePids,
        );
        changed = result.changed;
        return result.windows;
      });
      if (!changed) {
        if (state.agentMetadataUnchangedCount < 3) {
          state.agentMetadataUnchangedCount += 1;
        }
        return;
      }
      state.agentMetadataUnchangedCount = 0;
      final displayed = enrichment.displayed;
      if (displayed != null && displayed.isNotEmpty) {
        state.observer?.emitProjectedWindowList(
          displayed,
          orderRevision: state.layoutController.confirmedOrderRevision,
          authoritativeAgentMetadata: true,
        );
      }
    });
    state.agentMetadataRequest = request;
    request.whenComplete(() {
      if (!identical(state.agentMetadataRequest, request)) {
        return;
      }
      final pendingWindows = state.agentMetadataPendingWindows;
      final pendingForced = state.agentMetadataPendingForced;
      state
        ..agentMetadataRequest = null
        ..agentMetadataRequestPanePids = null
        ..agentMetadataPendingWindows = null
        ..agentMetadataPendingForced = false;
      if (pendingWindows != null && pendingWindows.isNotEmpty) {
        _scheduleAgentMetadataRefresh(
          session,
          sessionName,
          key,
          pendingWindows,
          force: pendingForced,
        );
      }
    }).ignore();
  }

  void _ensureAgentMetadataPeriodicRefresh(
    SshSession session,
    String sessionName,
    _MonkeyMuxWatchKey key,
  ) {
    if (_agentSessionMetadataPeriodicRefreshInterval <= Duration.zero) {
      return;
    }
    final state = _stateFor(key)
      ..agentMetadataPeriodicContext = (
        session: session,
        sessionName: sessionName,
      );
    var delay = _agentSessionMetadataPeriodicRefreshInterval;
    if (delay >= const Duration(seconds: 5) &&
        state.agentMetadataUnchangedCount > 0) {
      final multiplier = 1 << state.agentMetadataUnchangedCount;
      const maxDelay = Duration(seconds: 60);
      final backedOff = Duration(
        milliseconds: delay.inMilliseconds * multiplier,
      );
      delay = backedOff > maxDelay ? maxDelay : backedOff;
    }
    if (state.agentMetadataPeriodicTimer?.interval == delay) return;
    state.agentMetadataPeriodicTimer?.cancel();
    state.agentMetadataPeriodicTimer = EngagementTimer(
      interval: delay,
      onTick: () {
        final context = state.agentMetadataPeriodicContext;
        final observer = state.observer;
        final windows = state.windows;
        if (!identical(_states[key], state) ||
            context == null ||
            observer == null ||
            observer.statusOnly ||
            windows == null ||
            _monkeyMuxAgentPanePids(windows).isEmpty) {
          state.cancelAgentMetadataPeriodicRefresh();
          return;
        }
        if (!_isAppBackgrounded() && _agentsWereActive(state, windows)) {
          _scheduleAgentMetadataRefresh(
            context.session,
            context.sessionName,
            key,
            windows,
            bypassFreshTtl: true,
          );
        }
      },
    );
  }

  // Compare host activity stamps, but measure silence on the local clock.
  // Older helpers without timestamps still need periodic probes.
  bool _agentsWereActive(
    _MonkeyMuxSessionState state,
    List<TmuxWindow> windows,
  ) {
    final activity = {
      for (final window in windows)
        if (window.foregroundAgentTool != null)
          (window.panePid, window.lastActivityEpochSeconds),
    };
    final now = clock.now();
    final since = state.agentActivityAt;
    if (since == null || !setEquals(activity, state.agentActivity)) {
      state
        ..agentActivity = activity
        ..agentActivityAt = now;
      return true;
    }
    return activity.any((window) => window.$2 == null) ||
        now.difference(since).abs() <= const Duration(minutes: 2);
  }

  static ({bool accepted, bool changed, List<TmuxWindow>? displayed})
  _applyConfirmedWindowList(
    _MonkeyMuxWatchKey key,
    List<TmuxWindow> windows, {
    int? hostId,
    String? serverId,
    int? connectionEpoch,
    int? orderRevision,
    int? stateRevision,
    String? appliedRequestId,
  }) {
    final state = _stateFor(key);
    final previousConfirmed = state.layoutController.confirmedWindows;
    final result = state.layoutController.applyConfirmedWindowList(
      windows,
      serverId: serverId,
      connectionEpoch: connectionEpoch,
      orderRevision: orderRevision,
      stateRevision: stateRevision,
      appliedRequestId: appliedRequestId,
    );
    if (!result.accepted) {
      return result;
    }
    _notifyArtifactsChangedIfNeeded(
      previousConfirmed,
      state.layoutController.confirmedWindows ?? windows,
    );
    state
      ..confirmedWindowListVersion += 1
      ..readActivity(windows);
    if (hostId == null) {
      return result;
    }
    final confirmedWindows = state.layoutController.confirmedWindows ?? windows;
    final allHaveIds = confirmedWindows.every(
      (window) => window.id != null && window.id!.trim().isNotEmpty,
    );
    if (!allHaveIds) return result;
    final liveIds = <String>{};
    final bridgeOwners = <String, String>{};
    for (final window in confirmedWindows) {
      liveIds.add(window.id!.trim());
      if (window.nativeAcpBridgeId case final id?) {
        bridgeOwners[id] = id;
        for (final previous in window.nativeAcpPreviousBridgeIds) {
          bridgeOwners[previous] = id;
        }
      }
    }
    final closedIds = <String>{};
    final closedBridges = <String>{};
    if (previousConfirmed != null) {
      for (final previous in previousConfirmed) {
        final previousId = previous.id?.trim();
        if (previousId != null &&
            previousId.isNotEmpty &&
            !liveIds.contains(previousId)) {
          closedIds.add(previousId);
          final bridgeId = previous.nativeAcpBridgeId?.trim();
          if (bridgeId != null &&
              bridgeId.isNotEmpty &&
              !bridgeOwners.containsKey(bridgeId)) {
            closedBridges.add(bridgeId);
          }
        }
      }
    }
    final liveChanged =
        previousConfirmed == null ||
        !setEquals(state.lastReportedLiveWindowIds, liveIds) ||
        !mapEquals(state.lastReportedBridgeOwners, bridgeOwners);
    state
      ..lastReportedLiveWindowIds = liveIds
      ..lastReportedBridgeOwners = bridgeOwners;
    // The tracker reconciles every accepted list across connections before
    // suppressing repeats for downstream listeners.
    if (!_sessionWindowStates.isClosed) {
      _sessionWindowStates.add(
        MonkeyMuxSessionWindowState(
          hostId: hostId,
          sessionName: key.sessionName,
          connectionId: key.connectionId,
          serverId: state.layoutController.activeServerId,
          orderRevision: orderRevision,
          stateRevision: stateRevision,
          liveWindowIds: liveIds,
          bridgeOwners: bridgeOwners,
          repeatedList: !liveChanged && closedIds.isEmpty,
          closedWindowIds: closedIds,
          closedBridgeIds: closedBridges,
        ),
      );
    }
    return result;
  }

  static void _emitWindowClosed(
    SshSession session,
    String sessionName, {
    String? serverId,
    String? windowId,
    String? bridgeId,
  }) {
    final trimmedWindow = windowId?.trim();
    final trimmedBridge = bridgeId?.trim();
    final hasWindow = trimmedWindow != null && trimmedWindow.isNotEmpty;
    final hasBridge = trimmedBridge != null && trimmedBridge.isNotEmpty;
    if ((!hasWindow && !hasBridge) || _sessionWindowStates.isClosed) return;
    _sessionWindowStates.add(
      MonkeyMuxSessionWindowState(
        hostId: session.hostId,
        sessionName: sessionName,
        connectionId: session.connectionId,
        serverId: serverId,
        closedWindowIds: hasWindow ? {trimmedWindow} : const <String>{},
        closedBridgeIds: hasBridge ? {trimmedBridge} : const <String>{},
      ),
    );
  }

  static void _replaceCachedWindows(
    _MonkeyMuxWatchKey key,
    List<TmuxWindow> windows,
  ) {
    final state = _stateFor(key);
    final previous = state.windows;
    state.layoutController.replaceUnversioned(windows);
    state.confirmedWindowListVersion++;
    _notifyArtifactsChangedIfNeeded(previous, state.windows);
  }
}

class _QueuedMonkeyMuxLayoutMutation {
  _QueuedMonkeyMuxLayoutMutation({
    required this.intent,
    required this.runtimeToken,
  });

  final MonkeyMuxLayoutIntent intent;
  final Object runtimeToken;
  final completer = Completer<void>();
}

/// Everything the service tracks for one (connection, session) pair, so a
/// cache clear or server replacement resets a single object instead of a
/// dozen parallel maps.
class _MonkeyMuxSessionState {
  _MonkeyMuxWindowChangeObserver? observer;

  /// The latest client_visibility send, whether it is still in flight or
  /// acknowledged, and whether it failed (leaving the server's state unknown).
  ({
    Object connection,
    bool hidden,
    bool paused,
    Duration pace,
    bool away,
    bool titlesHidden,
    String? titleHiddenWindowId,
    int serial,
  })?
  clientVisibilityLatest;
  bool clientVisibilityLatestFailed = false;
  int clientVisibilitySerial = 0;

  /// Whether the active window's activity, as the current control connection
  /// reported it, reads as recent by this device's clock.
  bool activityReadRecent = false;

  /// Takes note of the activity in [received], which must come from the server.
  /// Windows cached from an earlier connection say nothing about its clock now.
  ///
  /// The clock can also go back later. While a title is hidden, an update can
  /// be five seconds old if the agent paused, so one that reads as up to seven
  /// is still fine. With a clock that far behind, the activity gets at most 13
  /// seconds old before the next update, which leaves two for the network.
  void readActivity(Iterable<TmuxWindow> received) {
    for (final window in received) {
      final age = window.idleSeconds;
      if (!window.isActive || age == null) continue;
      final recent = age <= (activityReadRecent ? 7 : 5);
      if (recent != activityReadRecent) {
        activityReadRecent = recent;
        layoutController.onWindows?.call();
      }
      return;
    }
  }

  /// Consecutive failed sends, and the timer that retries the last one.
  int clientVisibilityFailures = 0;
  Timer? clientVisibilityRetry;

  void cancelClientVisibilityRetry() {
    clientVisibilityRetry?.cancel();
    clientVisibilityRetry = null;
  }

  final layoutController = MonkeyMuxWindowLayoutController();
  int confirmedWindowListVersion = 0;
  final windowLayoutSupported = ValueNotifier<bool>(false);
  final layoutMutationQueue = Queue<_QueuedMonkeyMuxLayoutMutation>();
  bool drainingLayoutMutations = false;
  int _connectionEpochCounter = 0;

  int nextConnectionEpoch() => ++_connectionEpochCounter;

  List<TmuxWindow>? get windows => layoutController.displayedWindows;

  Set<String>? lastReportedLiveWindowIds;
  Map<String, String>? lastReportedBridgeOwners;
  MonkeyMuxServerStatus? _serverStatus;
  MonkeyMuxServerStatus? get serverStatus => _serverStatus;
  set serverStatus(MonkeyMuxServerStatus? value) {
    _serverStatus = value;
    final nextSupported =
        appReviewDemo != null || (value?.supportsWindowLayout ?? false);
    if (windowLayoutSupported.value != nextSupported) {
      windowLayoutSupported.value = nextSupported;
    }
  }

  // A reconnect away from an outgoing helper, and the version it left.
  Future<void>? outgoingHelperRecycle;
  String? outgoingHelperVersion;

  /// The watcher connection whose "no attach" answer a fresh connection has
  /// confirmed came from the server that owns the public socket, and when.
  Object? attachProbeConfirmedConnection;
  DateTime? attachProbeConfirmedAt;

  void clearAttachProbeConfirmation() {
    attachProbeConfirmedConnection = null;
    attachProbeConfirmedAt = null;
  }

  Future<List<TmuxWindow>>? windowListRequest;
  Future<void>? agentMetadataRequest;
  Set<int>? agentMetadataRequestPanePids;
  Set<int>? agentMetadataLastPanePids;
  int agentMetadataUnchangedCount = 0;
  List<TmuxWindow>? agentMetadataPendingWindows;
  bool agentMetadataPendingForced = false;
  DateTime? agentMetadataRefreshedAt;
  EngagementTimer? agentMetadataPeriodicTimer;
  Set<(int?, int?)> agentActivity = const {};
  DateTime? agentActivityAt;
  ({SshSession session, String sessionName})? agentMetadataPeriodicContext;
  Object? runtimeToken;
  _AppReviewDemoMonkeyMuxState? appReviewDemo;

  void cancelAgentMetadataPeriodicRefresh() {
    agentMetadataPeriodicTimer?.cancel();
    agentMetadataPeriodicTimer = null;
    agentMetadataPeriodicContext = null;
    agentActivity = const {};
    agentActivityAt = null;
  }

  void _failLayoutMutationQueue() {
    while (layoutMutationQueue.isNotEmpty) {
      final queued = layoutMutationQueue.removeFirst();
      if (!queued.completer.isCompleted) {
        queued.completer.completeError(
          const MonkeyMuxWindowLayoutException(
            'Could not confirm window order. Refreshing…',
            isTransportError: true,
          ),
        );
      }
    }
  }

  /// Forgets everything learned from the current server. The observer, the
  /// runtime token and the demo state outlive a server replacement.
  void resetServerRuntime() {
    cancelAgentMetadataPeriodicRefresh();
    _failLayoutMutationQueue();
    final previousWindows = windows;
    layoutController.resetAll();
    MonkeyMuxService._notifyArtifactsChangedIfNeeded(previousWindows, null);
    windowListRequest?.ignore();
    agentMetadataRequest?.ignore();
    agentMetadataLastPanePids = null;
    agentMetadataUnchangedCount = 0;
    lastReportedLiveWindowIds = null;
    lastReportedBridgeOwners = null;
    clearAttachProbeConfirmation();
    serverStatus = null;
    windowListRequest = null;
    agentMetadataRequest = null;
    agentMetadataRequestPanePids = null;
    agentMetadataPendingWindows = null;
    agentMetadataPendingForced = false;
    agentMetadataRefreshedAt = null;
  }

  Future<void> dispose() async {
    cancelClientVisibilityRetry();
    appReviewDemo?.dispose();
    appReviewDemo = null;
    runtimeToken = null;
    resetServerRuntime();
    final observer = this.observer;
    this.observer = null;
    await observer?.dispose();
  }
}

({List<TmuxWindow> windows, bool changed}) _applyMonkeyMuxAgentSessionMetadata(
  List<TmuxWindow> windows,
  Map<int, _MonkeyMuxAgentSessionMetadata> metadataByPanePid, {
  Set<int>? refreshedPanePids,
}) {
  var changed = false;
  final enriched = windows
      .map((window) {
        final panePid = window.panePid;
        final canCarryLiveProcessPid = window.canCarryLiveAgentProcessPid;
        final metadata = panePid == null ? null : metadataByPanePid[panePid];
        if (metadata == null || metadata.tool != window.foregroundAgentTool) {
          final clearStaleProcessPid =
              window.activeAgentProcessPid != null &&
              (!canCarryLiveProcessPid ||
                  metadata != null ||
                  (panePid != null &&
                      refreshedPanePids != null &&
                      refreshedPanePids.contains(panePid)));
          if (clearStaleProcessPid) {
            changed = true;
            return window.copyWith(clearActiveAgentProcessPid: true);
          }
          return window;
        }
        final effectiveProcessPid = canCarryLiveProcessPid
            ? metadata.processPid
            : null;
        // The server bound this pane to an exact session file; a ps/lsof or
        // cwd guess from the probe must not displace that identity.
        if (window.activeAgentSessionConfidence ==
                AgentSessionConfidence.high &&
            metadata.confidence != AgentSessionConfidence.high) {
          if (!canCarryLiveProcessPid && window.activeAgentProcessPid != null) {
            changed = true;
            return window.copyWith(clearActiveAgentProcessPid: true);
          }
          return window;
        }
        if (window.activeAgentSessionId == metadata.sessionId &&
            window.agentSessionTitle == metadata.title &&
            window.activeAgentSessionConfidence == metadata.confidence &&
            window.activeAgentProcessPid == effectiveProcessPid) {
          return window;
        }
        changed = true;
        return window
            .copyWith(clearActiveAgentSessionMetadata: true)
            .copyWith(
              activeAgentSessionId: metadata.sessionId,
              agentSessionTitle: metadata.title,
              activeAgentSessionConfidence: metadata.confidence,
              activeAgentProcessPid: effectiveProcessPid,
            );
      })
      .toList(growable: false);
  return (windows: changed ? enriched : windows, changed: changed);
}

/// The installed helper could not dial the named workspace.
class MonkeyMuxSessionMissingException extends MonkeyMuxInstallException {
  /// No remote text is included in this error.
  const MonkeyMuxSessionMissingException()
    : super('MonkeyMux session is not running.');
}

// The helper exits before its JSON handshake when no workspace is listening.
// Drain all stderr, keeping only a bounded prefix for this one diagnostic.
// A bare EOF or an SSH failure is inconclusive and must remain retryable.
Future<bool> _reportsMissingWorkspace(SSHSession exec) async {
  try {
    final prefix = <int>[];
    await for (final chunk in exec.stderr) {
      prefix.addAll(chunk.take(1024 - prefix.length));
    }
    final message = utf8.decode(prefix, allowMalformed: true).trim();
    // Helpers before 0.1.313 said "session".
    return RegExp(
      '^monkeymux: monkeymux (workspace|session) ".*" is not running; '
      r'attach before opening control$',
      dotAll: true,
    ).hasMatch(message);
  } on Object {
    return false;
  }
}

Future<_MonkeyMuxControlResponse> _runOneShotControlCommand(
  SshSession session,
  String command,
  Map<String, Object?> request, {
  int? connectionEpoch,
  bool Function()? cancelled,
  ValueChanged<MonkeyMuxServerStatus>? onServerStatus,
  void Function(String stream, String data)? onChunk,
}) async {
  final execSession = await openSshExec(
    session.execute(command),
    _controlChannelOpenTimeout,
  );
  final lines = StreamIterator(
    execSession.stdout
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter()),
  );
  try {
    final missingWorkspace = request['type'] == 'list_windows'
        ? _reportsMissingWorkspace(execSession)
        : null;
    if (missingWorkspace == null) execSession.stderr.drain<void>().ignore();
    final requestId = request['id'] as String?;
    String? helloServerId;
    String? helloVersion;
    if (cancelled?.call() == true) {
      throw const MonkeyMuxInstallException('Agent launch cancelled.');
    }
    execSession.write(utf8.encode('${jsonEncode(request)}\n'));
    return await (() async {
      while (await lines.moveNext()) {
        final line = lines.current;
        final response = _MonkeyMuxControlResponse.tryParse(line);
        if (response == null) {
          continue;
        }
        if (response.type == 'hello') {
          helloServerId = response.serverId;
          helloVersion = response.version;
          onServerStatus?.call(
            MonkeyMuxServerStatus(
              version: response.version,
              capabilities: response.capabilities.toSet(),
              serverId: response.serverId,
            ),
          );
          continue;
        }
        if (response.id != requestId) {
          continue;
        }
        if (response.type == 'command_chunk') {
          onChunk?.call(response.stream ?? 'stdout', response.data ?? '');
          continue;
        }
        if (response.isError) {
          throw _MonkeyMuxControlCommandException(
            response.error ?? 'MonkeyMux failed.',
          );
        }
        return response.copyWithTransport(
          serverId: response.serverId ?? helloServerId,
          version: response.version ?? helloVersion,
          connectionEpoch: connectionEpoch,
        );
      }
      if (helloServerId == null &&
          missingWorkspace != null &&
          await missingWorkspace) {
        throw const MonkeyMuxSessionMissingException();
      }
      throw const MonkeyMuxInstallException(
        'MonkeyMux control command closed without a response.',
      );
    })().timeout(_oneShotResponseTimeout(request));
  } finally {
    lines.cancel().ignore();
    await _closeMonkeyMuxExecSession(
      execSession,
      ownerSession: session,
      operation: 'one_shot_control',
    );
  }
}

// These operations run outside the helper's control reader. Give them the
// longer deadline and let other traffic establish that the channel is live.
const _asyncControlCommands = {
  'run_command',
  'create_window',
  'start_acp_bridge',
  'restart_window',
  'promote_window_to_acp',
  'demote_acp_window_to_terminal',
};

// The helper serializes these edits behind a pending create_window. Outside
// a launch they still use the ordinary control deadline.
const _windowEdits = {
  'select_window',
  'close_window',
  'kill_window',
  'rename_window',
  'set_window_worktree',
  'inject_input',
  'replay_active_window',
  'pin_window',
  'move_window',
  'report_artifact',
  'remove_artifact',
};

Duration _oneShotResponseTimeout(Map<String, Object?> request) {
  if (request['type'] == 'run_command') {
    final timeoutMs = request['timeoutMs'];
    if (timeoutMs is int && timeoutMs > 0) {
      final clampedMs = timeoutMs.clamp(
        1,
        monkeyMuxMaxRunCommandTimeout.inMilliseconds,
      );
      // Allow transport headroom beyond the server-side command deadline so a
      // timed-out command can still return its reply (or partial output).
      final requested =
          Duration(milliseconds: clampedMs) + const Duration(seconds: 5);
      return requested > _oneShotRunCommandResponseTimeout
          ? requested
          : _oneShotRunCommandResponseTimeout;
    }
    return _oneShotRunCommandResponseTimeout;
  }
  return _asyncControlCommands.contains(request['type']) ||
          request['type'] == 'push_test' ||
          request['type'] == 'push_test_targeted'
      ? _oneShotRunCommandResponseTimeout
      : _oneShotControlResponseTimeout;
}

Future<T?> _readHelperLines<T>(
  SshSession session,
  String command, {
  required String operation,
  required ({bool done, T? value}) Function(String line) onLine,
  T? Function()? onIncomplete,
}) async {
  final execSession = await openSshExec(
    session.execute(command),
    const Duration(seconds: 5),
  );
  final lines = StreamIterator(
    execSession.stdout
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter()),
  );
  try {
    execSession.stderr.drain<void>().ignore();
    return await (() async {
      while (await lines.moveNext()) {
        final step = onLine(lines.current);
        if (step.done) return step.value;
      }
      return onIncomplete?.call();
    })().timeout(const Duration(seconds: 5));
  } on TimeoutException {
    return onIncomplete?.call();
  } finally {
    lines.cancel().ignore();
    await _closeMonkeyMuxExecSession(
      execSession,
      ownerSession: session,
      operation: operation,
    );
  }
}

Future<MonkeyMuxServerStatus?> _readRunningServerStatus(
  SshSession session,
  String command,
) {
  MonkeyMuxServerStatus? status;
  return _readHelperLines<MonkeyMuxServerStatus>(
    session,
    command,
    operation: 'server_status',
    onLine: (line) {
      final response = _MonkeyMuxControlResponse.tryParse(line);
      if (response == null) return (done: false, value: null);
      if (response.type == 'hello') {
        final helloStatus = MonkeyMuxServerStatus(
          version: response.version,
          capabilities: response.capabilities.toSet(),
          serverId: response.serverId,
          unrestoredWindowCount: response.unrestoredWindowCount,
        );
        status = helloStatus;
        // Helpers without native ACP window support cannot own an in-process
        // bridge, so their hello is already a complete update-safety answer.
        if (!helloStatus.capabilities.contains('acp-window-v1')) {
          return (done: true, value: status);
        }
        return (done: false, value: null);
      }
      final currentStatus = status;
      if (response.type == 'window_list' && currentStatus != null) {
        return (
          done: true,
          value: MonkeyMuxServerStatus(
            version: currentStatus.version,
            capabilities: currentStatus.capabilities,
            serverId: currentStatus.serverId,
            unrestoredWindowCount: currentStatus.unrestoredWindowCount,
            nativeAcpWindowCount: response.windows
                .where(
                  (window) => window.nativeAcpBridgeId?.isNotEmpty ?? false,
                )
                .length,
          ),
        );
      }
      return (done: false, value: null);
    },
    // A transitional helper may advertise ACP support but omit its initial
    // window list. Keep the version answer without claiming an unsafe update
    // is blocked; the helper's own replacement guard remains authoritative.
    onIncomplete: () => status,
  );
}

/// Matches the `major.minor.patch` line `monkeymux version` prints, allowing an
/// optional pre-release or build suffix.
final _monkeyMuxHelperVersionPattern = RegExp(
  r'^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$',
);

Future<String?> _readHelperOutput(
  SshSession session,
  String command, {
  String? outputMarker,
}) => _readHelperLines<String>(
  session,
  command,
  operation: outputMarker == null ? 'helper_version' : 'helper_selection',
  onLine: (line) {
    if (outputMarker != null) {
      return line.startsWith(outputMarker)
          ? (done: true, value: line.substring(outputMarker.length))
          : (done: false, value: null);
    }
    // Login shells can print profile/banner text on stdout before the command
    // output. Treating that as the version would make the comparison
    // unparsable and silently suppress a legitimate update, so only accept
    // lines that actually look like a version and otherwise fall through to
    // the null result, which keeps the bundled manifest label as the answer.
    final version = line.trim();
    return _monkeyMuxHelperVersionPattern.hasMatch(version)
        ? (done: true, value: version)
        : (done: false, value: null);
  },
);

Future<void> _closeMonkeyMuxExecSession(
  SSHSession execSession, {
  required SshSession ownerSession,
  required String operation,
}) => _closeMonkeyMuxSession(
  execSession,
  connectionId: ownerSession.connectionId,
  category: 'monkeymux.control',
  operation: operation,
);

Future<void> _closeMonkeyMuxSession(
  SSHSession session, {
  required int connectionId,
  required String category,
  required String operation,
}) async {
  try {
    await session.stdin.close().timeout(_monkeyMuxSessionStdinCloseTimeout);
  } on TimeoutException {
    DiagnosticsLogService.instance.warning(
      category,
      'stdin_close_timed_out',
      fields: {'connectionId': connectionId, 'operation': operation},
    );
  } on Object catch (error) {
    DiagnosticsLogService.instance.warning(
      category,
      'stdin_close_failed',
      fields: {
        'connectionId': connectionId,
        'operation': operation,
        'errorType': error.runtimeType,
      },
    );
  }

  _closeSshSessionBestEffort(
    session,
    connectionId: connectionId,
    category: category,
    operation: operation,
  );
}

class _MonkeyMuxControlCommandException extends MonkeyMuxInstallException {
  const _MonkeyMuxControlCommandException(super.message);
}

void _closeSshSessionBestEffort(
  SSHSession session, {
  required int connectionId,
  required String category,
  required String operation,
}) {
  void logFailure(Object error) {
    DiagnosticsLogService.instance.warning(
      category,
      'session_close_failed',
      fields: {
        'connectionId': connectionId,
        'operation': operation,
        'errorType': error.runtimeType,
      },
    );
  }

  runZonedGuarded(session.close, (error, _) => logFailure(error));
}

class _MonkeyMuxWindowChangeObserver {
  _MonkeyMuxWindowChangeObserver({
    required this.session,
    required this.sessionName,
    required this.installer,
    required this.allocateConnectionEpoch,
    required this.onWindowList,
    required this.onSolicitedWindowList,
    required this.onWindowRemoved,
    required this.onMetadataWatchChanged,
    required this.onServerStatus,
    required this.onWindowSnapshot,
    required this.onPreviewedChanged,
    required this.onDispose,
    this.controlResponseTimeoutOverride,
    this.lowPriorityControlResponseTimeoutOverride,
  }) : _controller = StreamController<TmuxWindowChangeEvent>.broadcast() {
    session.previewed.addListener(onPreviewedChanged);
    _controller
      ..onListen = () {
        _startWatching();
        if (_statusListeners.isNotEmpty) onMetadataWatchChanged();
      }
      ..onCancel = () {
        if (statusOnly) onMetadataWatchChanged();
        _stopWatchingIfIdle();
      };
  }

  // Status-only clients share the control channel but never trigger SSH
  // metadata probes. An old observer's cache is not evidence of a live block.
  final _statusListeners = <MultiStreamController<TmuxWindowChangeEvent>>{};
  List<TmuxWindow>? _statusWindows;
  bool get statusOnly =>
      _statusListeners.isNotEmpty && !_controller.hasListener;
  bool get _hasListeners =>
      _controller.hasListener || _statusListeners.isNotEmpty;

  Stream<TmuxWindowChangeEvent> get statusChanges => Stream.multi((listener) {
    if (_disposed) {
      listener.close();
      return;
    }
    _statusListeners.add(listener);
    listener.onCancel = () {
      _statusListeners.remove(listener);
      _stopWatchingIfIdle();
    };
    if (_statusWindows case final windows?) {
      listener.add(TmuxWindowListEvent(windows));
    }
    _startWatching();
  });

  void _startWatching() {
    _disposeWhenAcpStreamsEnd = false;
    unawaited(_ensureStarted());
  }

  void _stopWatchingIfIdle() {
    if (_hasListeners || _disposed) return;
    // Native chats still using the channel release it when the last closes.
    if (_acpStreams.isEmpty) {
      unawaited(dispose());
    } else {
      _disposeWhenAcpStreamsEnd = true;
    }
  }

  void confirmStatusWindows(List<TmuxWindow>? windows) {
    _statusWindows = windows;
    final event = windows == null
        ? const TmuxWindowReloadEvent()
        : TmuxWindowListEvent(windows);
    for (final listener in _statusListeners) {
      listener.add(event);
    }
  }

  void updateStatusWindows(List<TmuxWindow> windows) {
    // A single snapshot cannot vouch for windows left from an earlier channel.
    if (_statusWindows != null) confirmStatusWindows(windows);
  }

  final SshSession session;
  final String sessionName;
  final MonkeyMuxInstallerService installer;
  final int Function() allocateConnectionEpoch;
  final List<TmuxWindow>? Function(
    List<TmuxWindow> windows, {
    String? serverId,
    int? connectionEpoch,
    int? orderRevision,
    int? stateRevision,
    String? appliedRequestId,
  })
  onWindowList;
  final List<TmuxWindow>? Function(
    List<TmuxWindow> windows, {
    String? serverId,
    int? connectionEpoch,
    int? orderRevision,
    int? stateRevision,
    String? appliedRequestId,
  })
  onSolicitedWindowList;
  final void Function(String windowId, String? serverId) onWindowRemoved;
  final VoidCallback onMetadataWatchChanged;
  final void Function(MonkeyMuxServerStatus status, {int? connectionEpoch})
  onServerStatus;
  final ({
    bool emitList,
    List<TmuxWindow>? windows,
    bool emitSnapshot,
    int? orderRevision,
  })
  Function(
    TmuxWindow window, {
    String? serverId,
    int? connectionEpoch,
    int? orderRevision,
    int? stateRevision,
    bool isAdd,
  })
  onWindowSnapshot;
  final VoidCallback onPreviewedChanged;
  final VoidCallback onDispose;

  /// Overrides the per-command control-response timeout in tests. When null,
  /// production timeouts based on the command type are used.
  final Duration? controlResponseTimeoutOverride;

  /// Overrides [controlResponseTimeoutOverride] for low-priority commands in
  /// tests.
  final Duration? lowPriorityControlResponseTimeoutOverride;
  final StreamController<TmuxWindowChangeEvent> _controller;
  final _normalCommandQueue = Queue<_MonkeyMuxControlRequest>();
  final _lowCommandQueue = Queue<_MonkeyMuxControlRequest>();
  final _pendingCommands = <String, _MonkeyMuxControlRequest>{};

  // The helper can still be draining its window queue after a caller times
  // out. Keep only request IDs until the replies arrive or the channel ends.
  final _unansweredWindowOps = <String>{};
  final _acpStreams = <String, _MonkeyMuxAcpControlStream>{};
  var _pacesAcpStreams = false;
  ({SSHSession connection, Duration pace})? _acpStreamPace;
  var _nextAcpStreamId = 0;
  // The current control connection's own hello. The service-wide status can
  // come from another connection that reached a different server.
  MonkeyMuxServerStatus? _connectionStatus;
  int? _connectionEpoch;
  var _disposeWhenAcpStreamsEnd = false;
  var _endingAcpStreams = false;

  SSHSession? _controlSession;
  Timer? _reconnectTimer;
  // Cancelled in _cleanup().
  // ignore: cancel_subscriptions
  StreamSubscription<Uint8List>? _stdoutSubscription;
  // Cancelled in _cleanup().
  // ignore: cancel_subscriptions
  StreamSubscription<void>? _doneSubscription;
  Future<void>? _startFuture;
  Future<void>? _disposeFuture;
  MonkeyMuxInstallation? _installation;
  bool _disposed = false;
  int _reconnectAttempts = 0;
  DateTime? _controlOpenedAt;

  /// How long a control session must last before its loss is a new problem. A
  /// helper that starts and exits at once keeps backing off.
  static const _stableControlSession = Duration(seconds: 10);
  int _startGeneration = 0;
  DateTime? _lastLineAt;

  Stream<TmuxWindowChangeEvent> get stream => _controller.stream;

  /// Deadline for negotiating the control channel, scaled down under the test
  /// override so recovery after a wedged open stays observable.
  Duration get _channelOpenTimeout {
    final override = controlResponseTimeoutOverride;
    return override == null ? _controlChannelOpenTimeout : override * 2;
  }

  /// Whether the helper this observer attached to is the Windows build.
  bool get runsOnWindows => _installation?.isWindows ?? false;

  bool get isControlChannelReady =>
      !_disposed && !_controller.isClosed && _controlSession != null;

  /// The current control connection; a reconnection replaces it.
  Object? get controlConnection => _controlSession;

  /// The hello of the current control connection, if it has arrived.
  MonkeyMuxServerStatus? get connectionStatus => _connectionStatus;

  /// Whether this observer has been torn down and can no longer run commands.
  bool get isDisposed => _disposed;

  /// Reconnects the remote watch process after a helper socket takeover while
  /// keeping this broadcast stream alive for every existing UI consumer.
  Future<void> recycleForServerReplacement(VoidCallback afterCleanup) async {
    if (_disposed) {
      afterCleanup();
      return;
    }
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _abandonStartAttempt();
    _failPending(
      const MonkeyMuxInstallException('MonkeyMux server was replaced.'),
      StackTrace.current,
    );
    await _cleanup();
    afterCleanup();
    if (_disposed) return;
    _reconnectAttempts = 0;
    if (_hasListeners) {
      await _ensureStarted();
    }
  }

  void emitProjectedWindowList(
    List<TmuxWindow> windows, {
    int? orderRevision,
    String? appliedRequestId,
    bool allowEmpty = false,
    bool authoritativeAgentMetadata = false,
  }) {
    if (_disposed || _controller.isClosed || (!allowEmpty && windows.isEmpty)) {
      return;
    }
    _controller.add(
      TmuxWindowListEvent(
        windows,
        orderRevision: orderRevision,
        appliedRequestId: appliedRequestId,
        authoritativeAgentMetadata: authoritativeAgentMetadata,
      ),
    );
  }

  Duration _responseTimeoutFor(_MonkeyMuxControlRequest request) =>
      (request.priority == SshExecPriority.low
          ? lowPriorityControlResponseTimeoutOverride
          : null) ??
      controlResponseTimeoutOverride ??
      (request.queuedBehindLaunch
          ? _oneShotRunCommandResponseTimeout
          : _oneShotResponseTimeout(request.payload));

  Future<_MonkeyMuxControlResponse> runCommand(
    Map<String, Object?> command, {
    bool Function()? cancelled,
    String? requestId,
    SshExecPriority priority = SshExecPriority.normal,
    void Function(String stream, String data)? onChunk,
    void Function(SSHSession controlSession)? onSent,
  }) async {
    if (_disposed) {
      throw const MonkeyMuxInstallException(
        'MonkeyMux control channel unavailable.',
      );
    }
    final request = _MonkeyMuxControlRequest(
      command,
      cancelled: cancelled,
      requestId: requestId,
      priority: priority,
      onChunk: onChunk,
    )..onSent = onSent;
    // Arm a deadline before the channel is negotiated so a wedged install or
    // dropped queue entry cannot leave the caller awaiting forever. While the
    // control session is still opening, let `openSshExec` own the
    // `_channelOpenTimeout` deadline so helper preparation does not cut into
    // the SSH open budget and two equal timers cannot race; once written in
    // [_drainCommands], this resets to the response deadline.
    final responseTimeout = _responseTimeoutFor(request);
    final initialTimeout = _controlSession == null
        ? _channelOpenTimeout + responseTimeout
        : responseTimeout;
    request.scheduleTimeout(
      initialTimeout,
      () => _handleRequestTimeout(request),
    );
    switch (priority) {
      case SshExecPriority.normal:
        _normalCommandQueue.add(request);
      case SshExecPriority.low:
        _lowCommandQueue.add(request);
    }
    unawaited(_flushQueuedCommands(request));
    return request.future;
  }

  Future<void> _flushQueuedCommands(_MonkeyMuxControlRequest request) async {
    await _ensureStarted();
    if (request.isCompleted) return;
    if (_disposed || _controlSession == null) {
      _failPending(
        const MonkeyMuxInstallException(
          'MonkeyMux control channel unavailable.',
        ),
        StackTrace.current,
      );
      return;
    }
    _drainCommands();
  }

  Future<void> _ensureStarted() {
    if (_disposed || _controlSession != null) return Future<void>.value();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final existingStart = _startFuture;
    if (existingStart != null) return existingStart;
    final start = _start(++_startGeneration);
    _startFuture = start;
    unawaited(
      start.whenComplete(() {
        if (identical(_startFuture, start)) {
          _startFuture = null;
        }
      }),
    );
    return start;
  }

  /// Drops the in-flight start attempt so the next command opens a new channel.
  ///
  /// Bumping the generation makes the abandoned attempt discard whatever it
  /// eventually produces, so a channel that opens late is closed instead of
  /// being installed over a newer one.
  void _abandonStartAttempt() {
    if (_startFuture == null) return;
    _startGeneration += 1;
    _startFuture = null;
  }

  Future<void> _start(int generation) async {
    try {
      final installation = _installation ??= await installer.ensureInstalled(
        session,
      );
      if (_disposed || generation != _startGeneration) return;
      final command = _buildMonkeyMuxControlCommand(installation, sessionName);
      final connectionEpoch = allocateConnectionEpoch();
      final controlSession = await openSshExec(
        session.execute(command),
        _channelOpenTimeout,
      );
      if (_disposed || generation != _startGeneration) {
        await closeAbandonedSshExec(controlSession, grace: Duration.zero);
        return;
      }
      _controlSession = controlSession;
      _connectionEpoch = connectionEpoch;
      controlSession.stderr.drain<void>().ignore();
      final lines = _ControlLineSplitter(_handleLineBytes);
      _stdoutSubscription = controlSession.stdout.listen(
        lines.add,
        onError: _handleError,
      );
      _doneSubscription = controlSession.done.asStream().listen(
        (_) => _handleClosed(),
        onError: _handleError,
      );
      _controlOpenedAt = clock.now();
      _drainCommands();
      DiagnosticsLogService.instance.info(
        'monkeymux.watch',
        'started',
        fields: {'connectionId': session.connectionId},
      );
    } on Object catch (error, stackTrace) {
      if (generation != _startGeneration) return;
      _handleError(error, stackTrace);
    }
  }

  /// The current control connection's hello, connecting first if needed.
  Future<MonkeyMuxServerStatus?> ensureConnectionStatus() async {
    if (!isControlChannelReady || _connectionStatus == null) {
      // Every control connection starts with the server's hello, so any reply
      // means its capabilities are known.
      await runCommand(const {'type': 'ping'});
    }
    return _connectionStatus;
  }

  /// Opens a relayed bridge stream on the current control connection.
  ///
  /// Returns once the server has been asked, so that the first input, the
  /// bridge's hello, does not wait a round trip for the answer: the server
  /// keeps input for a bridge it is still dialing. A stream that did not open
  /// ends with an error in its output.
  Future<MonkeyMuxAcpStream> openAcpStream(
    String bridgeId, {
    bool paced = false,
  }) async {
    _pacesAcpStreams = paced;
    // Registered before the request goes out: output can follow the reply in
    // the same read.
    final stream = _MonkeyMuxAcpControlStream(this, 'a${++_nextAcpStreamId}');
    _acpStreams[stream.id] = stream;
    final sent = Completer<void>();
    final answered = runCommand(
      {'type': 'acp_stream_open', 'stream': stream.id, 'bridgeId': bridgeId},
      onSent: (controlSession) {
        stream._bind(controlSession);
        sent.complete();
      },
    );
    unawaited(
      answered.then<void>(
        (_) => stream._openAnswered(),
        onError: (Object error) => stream._openAnswered(error: error),
      ),
    );
    // Fails here only when the request never went out.
    await Future.any([sent.future, answered]);
    if (stream._ended) {
      throw const MonkeyMuxInstallException(
        'MonkeyMux control channel closed.',
      );
    }
    syncAcpStreamPace();
    return stream;
  }

  /// Tells the server how long chat updates may wait, when that changed for
  /// this control connection.
  void syncAcpStreamPace() {
    final controlSession = _controlSession;
    if (_disposed ||
        !_pacesAcpStreams ||
        _acpStreams.isEmpty ||
        controlSession == null) {
      return;
    }
    final pace = chatOutputPace(UserEngagementMonitor.instance.level.value);
    final latest = _acpStreamPace;
    if (identical(latest?.connection, controlSession)
        ? latest?.pace == pace
        : pace == Duration.zero) {
      return;
    }
    _acpStreamPace = (connection: controlSession, pace: pace);
    try {
      controlSession.write(
        utf8.encode(
          '${jsonEncode({'type': 'acp_stream_pace', if (pace > Duration.zero) 'paceMs': pace.inMilliseconds})}\n',
        ),
      );
    } on Object {
      // A failed write ends the control channel, and its streams with it.
    }
  }

  void _removeAcpStream(_MonkeyMuxAcpControlStream stream) {
    if (!identical(_acpStreams[stream.id], stream)) return;
    _acpStreams.remove(stream.id);
    // Streams ended by a lost control connection reconnect through this same
    // observer, so only a chat that closed for good may release it.
    if (_acpStreams.isEmpty &&
        _disposeWhenAcpStreamsEnd &&
        !_endingAcpStreams) {
      scheduleMicrotask(() {
        // Disposal fails queued and in-flight commands, such as a bridge
        // list sent over this channel. With any left, it stays like an
        // observer created just to run commands.
        if (_acpStreams.isEmpty &&
            _disposeWhenAcpStreamsEnd &&
            !_hasListeners &&
            _pendingCommands.isEmpty &&
            _normalCommandQueue.isEmpty &&
            _lowCommandQueue.isEmpty) {
          unawaited(dispose());
        }
      });
    }
  }

  /// Ends every stream of a control connection that is going away.
  void _endAcpStreams() {
    _endingAcpStreams = true;
    try {
      for (final stream in _acpStreams.values.toList()) {
        stream._end();
      }
    } finally {
      _endingAcpStreams = false;
    }
  }

  void _drainCommands() {
    final controlSession = _controlSession;
    if (controlSession == null) return;
    while (_normalCommandQueue.isNotEmpty || _lowCommandQueue.isNotEmpty) {
      final request = _normalCommandQueue.isNotEmpty
          ? _normalCommandQueue.removeFirst()
          : _lowCommandQueue.removeFirst();
      // A picker may have expired while this shared channel was opening.
      // Fail only its request and leave the remaining queue intact.
      if (request.cancelled?.call() == true) {
        request.completeError(
          const MonkeyMuxInstallException('Agent launch cancelled.'),
          StackTrace.current,
        );
        continue;
      }
      final type = request.payload['type'];
      request.queuedBehindLaunch =
          _windowEdits.contains(type) && _unansweredWindowOps.isNotEmpty;
      if (type == 'create_window' || request.queuedBehindLaunch) {
        _unansweredWindowOps.add(request.id);
      }
      _pendingCommands[request.id] = request;
      request.rescheduleTimeout(
        _responseTimeoutFor(request),
        () => _handleRequestTimeout(request),
      );
      try {
        controlSession.write(utf8.encode('${jsonEncode(request.payload)}\n'));
      } on Object catch (error, stackTrace) {
        _pendingCommands.remove(request.id);
        request.completeError(error, stackTrace);
        // Recycling the channel also fails everything still queued behind this
        // command, so there is nothing left to drain.
        _handleError(error, stackTrace);
        return;
      }
      request.onSent?.call(controlSession);
    }
  }

  void _handleRequestTimeout(_MonkeyMuxControlRequest request) {
    if (request.isCompleted) return;
    final sent = _pendingCommands.containsKey(request.id);
    final armedAt = request.armedAt;
    final lastLineAt = _lastLineAt;
    final channelSilent =
        armedAt == null || lastLineAt == null || lastLineAt.isBefore(armedAt);
    // A synchronous normal-priority stall, an unsent request, or a channel
    // that stayed silent for the whole deadline still warrants a reconnect.
    final requestType = request.payload['type'];
    final isAsyncServerCommand =
        request.queuedBehindLaunch ||
        _asyncControlCommands.contains(requestType);
    final recycle =
        (!isAsyncServerCommand && request.priority == SshExecPriority.normal) ||
        !sent ||
        channelSilent;
    DiagnosticsLogService.instance.warning(
      'monkeymux.watch',
      'request_timeout',
      fields: {
        'connectionId': session.connectionId,
        'sent': sent,
        'disposed': _disposed,
        'windowLaunch': requestType == 'create_window',
        'queuedBehindLaunch': request.queuedBehindLaunch,
        'channelSilent': channelSilent,
        'recycle': recycle,
      },
    );
    final error = TimeoutException('MonkeyMux control command timed out.');
    final stackTrace = StackTrace.current;
    if (recycle && !_disposed) {
      _handleError(error, stackTrace);
    } else {
      _pendingCommands.remove(request.id);
    }
    // Nothing else completes a request that is still queued or that outlived
    // its observer, so always settle it here.
    request.completeError(error, stackTrace);
  }

  /// Takes one control line. A line of bridge output for a stream that hands
  /// its output over undecoded goes there as it is: decoding it is most of
  /// what the line costs, and that stream's reader does it elsewhere.
  void _handleLineBytes(Uint8List line) {
    if (_disposed) return;
    final tail = _acpStreamDataTail(line);
    if (tail != null) {
      final stream = _acpStreams[tail.stream];
      if (stream != null && stream._takeRawLine(line, tail.credit)) {
        _lastLineAt = DateTime.now();
        return;
      }
    }
    final text = utf8.decode(line, allowMalformed: true);
    _handleLine(text);
  }

  void _handleLine(String line) {
    if (_disposed) return;
    _lastLineAt = DateTime.now();
    final response = _MonkeyMuxControlResponse.tryParse(line);
    if (response == null) return;
    if (response.type == 'command_chunk') {
      final pendingCommand = _pendingCommands[response.id];
      if (pendingCommand != null) {
        pendingCommand.onChunk?.call(
          response.stream ?? 'stdout',
          response.data ?? '',
        );
      }
      return;
    }
    if (response.id != null) _unansweredWindowOps.remove(response.id);
    final pendingCommand = _pendingCommands.remove(response.id);
    if (pendingCommand != null) {
      if (response.isError) {
        pendingCommand.completeError(
          _MonkeyMuxControlCommandException(
            response.error ?? 'MonkeyMux failed.',
          ),
          StackTrace.current,
        );
      } else {
        final effectiveServerId =
            response.serverId ?? _connectionStatus?.serverId;
        final isSolicitedWindowList =
            pendingCommand.payload['type'] == 'list_windows' &&
            response.type == 'window_list';
        if (isSolicitedWindowList) {
          // Reconcile solicited window lists synchronously on receipt so a
          // later unsolicited frame in the same SSH chunk (for example
          // `active_window_changed`) is applied after it rather than overwritten
          // when the Future continuation runs.
          final displayed = onSolicitedWindowList(
            response.windows,
            serverId: effectiveServerId,
            connectionEpoch: _connectionEpoch,
            orderRevision: response.orderRevision,
            stateRevision: response.stateRevision,
            appliedRequestId: response.appliedRequestId,
          );
          if (displayed != null && !_controller.isClosed) {
            _controller.add(
              TmuxWindowListEvent(
                displayed,
                orderRevision: response.orderRevision,
                appliedRequestId: response.appliedRequestId,
              ),
            );
          }
        }
        pendingCommand.complete(
          response.copyWithTransport(
            serverId: effectiveServerId,
            connectionEpoch: _connectionEpoch,
            alreadyReconciled: isSolicitedWindowList,
          ),
        );
      }
      return;
    }
    switch (response.type) {
      case 'hello':
        final status = MonkeyMuxServerStatus(
          version: response.version,
          capabilities: response.capabilities.toSet(),
          serverId: response.serverId,
        );
        _connectionStatus = status;
        onServerStatus(status, connectionEpoch: _connectionEpoch);
      case 'window_updated':
      case 'window_added':
        final window = response.window;
        if (window != null && !_controller.isClosed) {
          final result = onWindowSnapshot(
            window,
            serverId: response.serverId ?? _connectionStatus?.serverId,
            connectionEpoch: _connectionEpoch,
            orderRevision: response.orderRevision,
            stateRevision: response.stateRevision,
            isAdd: response.type == 'window_added',
          );
          if (result.emitList && result.windows != null) {
            _controller.add(
              TmuxWindowListEvent(
                result.windows!,
                orderRevision: result.orderRevision,
              ),
            );
          } else if (result.emitSnapshot) {
            _controller.add(
              TmuxWindowSnapshotEvent(
                window,
                orderRevision: result.orderRevision,
              ),
            );
          }
        }
      case 'window_list':
      case 'active_window_changed':
        final displayed = onWindowList(
          response.windows,
          serverId: response.serverId ?? _connectionStatus?.serverId,
          connectionEpoch: _connectionEpoch,
          orderRevision: response.orderRevision,
          stateRevision: response.stateRevision,
          appliedRequestId: response.appliedRequestId,
        );
        if (displayed != null && !_controller.isClosed) {
          _controller.add(
            TmuxWindowListEvent(
              displayed,
              orderRevision: response.orderRevision,
              appliedRequestId: response.appliedRequestId,
            ),
          );
        }
      case 'window_removed':
        final removedId = response.window?.id?.trim();
        if (removedId != null && removedId.isNotEmpty) {
          onWindowRemoved(
            removedId,
            response.serverId ?? _connectionStatus?.serverId,
          );
          // A delayed removal's companion list can be rejected as older
          // than the confirmed layout. Never discard unrelated windows.
          final windows = _statusWindows;
          if (windows != null && windows.any((w) => w.id == removedId)) {
            confirmStatusWindows([
              for (final w in windows)
                if (w.id != removedId) w,
            ]);
          }
        }
        if (!_controller.isClosed) {
          _controller.add(const TmuxWindowReloadEvent());
        }
      case 'acp_stream_data':
        _acpStreams[response.stream]?._deliver(
          response.data ?? '',
          response.bytes ?? 0,
        );
      case 'acp_stream_closed':
        _acpStreams[response.stream]?._end();
    }
  }

  void _handleError(Object error, StackTrace stackTrace) {
    if (_disposed) return;
    DiagnosticsLogService.instance.warning(
      'monkeymux.watch',
      'failed',
      fields: {
        'connectionId': session.connectionId,
        'errorType': error.runtimeType,
      },
    );
    _failPending(error, stackTrace);
    // A start attempt still in flight may never finish, and every later command
    // would await that same dead future. Abandoning it lets the reconnect below
    // — and the next command — negotiate a fresh channel.
    _abandonStartAttempt();
    unawaited(_cleanup().whenComplete(_scheduleReconnect));
  }

  void _handleClosed() {
    if (_disposed) return;
    _failPending(
      const MonkeyMuxInstallException('MonkeyMux control channel closed.'),
      StackTrace.current,
    );
    unawaited(_cleanup().whenComplete(_scheduleReconnect));
  }

  void _failPending(Object error, StackTrace stackTrace) {
    while (_normalCommandQueue.isNotEmpty) {
      _normalCommandQueue.removeFirst().completeError(error, stackTrace);
    }
    while (_lowCommandQueue.isNotEmpty) {
      _lowCommandQueue.removeFirst().completeError(error, stackTrace);
    }
    for (final request in _pendingCommands.values) {
      request.completeError(error, stackTrace);
    }
    _pendingCommands.clear();
  }

  Future<void> _cleanup() async {
    _unansweredWindowOps.clear();
    confirmStatusWindows(null);
    _endAcpStreams();
    _connectionStatus = null;
    _connectionEpoch = null;
    final stdoutSubscription = _stdoutSubscription;
    final doneSubscription = _doneSubscription;
    final controlSession = _controlSession;
    _stdoutSubscription = null;
    _doneSubscription = null;
    _controlSession = null;
    await Future.wait([
      if (stdoutSubscription != null) stdoutSubscription.cancel(),
      if (doneSubscription != null) doneSubscription.cancel(),
    ]);
    if (controlSession != null) {
      await _closeControlSession(controlSession, operation: 'observer_cleanup');
    }
  }

  Future<void> _closeControlSession(
    SSHSession controlSession, {
    required String operation,
  }) => _closeMonkeyMuxSession(
    controlSession,
    connectionId: session.connectionId,
    category: 'monkeymux.watch',
    operation: operation,
  );

  bool get _isSessionClientClosed {
    try {
      return session.client.isClosed;
    } on Object {
      return false;
    }
  }

  void _scheduleReconnect() {
    if (_disposed ||
        _isSessionClientClosed ||
        _controller.isClosed ||
        !_hasListeners ||
        _controlSession != null ||
        _startFuture != null ||
        _reconnectTimer != null) {
      return;
    }
    final openedAt = _controlOpenedAt;
    _controlOpenedAt = null;
    if (openedAt != null &&
        clock.now().difference(openedAt) >= _stableControlSession) {
      _reconnectAttempts = 0;
    }
    final delay = _nextReconnectDelay();
    _reconnectAttempts += 1;
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (_disposed ||
          _isSessionClientClosed ||
          _controller.isClosed ||
          !_hasListeners) {
        return;
      }
      unawaited(_ensureStarted());
    });
  }

  /// Exponential backoff: 250ms doubling per attempt, capped at 4s, or at 16s
  /// while the app is off screen.
  Duration _nextReconnectDelay() {
    final away =
        UserEngagementMonitor.instance.level.value == UserEngagement.away;
    return Duration(milliseconds: 250 << min(_reconnectAttempts, away ? 6 : 4));
  }

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    if (_disposed) return;
    _disposed = true;
    session.previewed.removeListener(onPreviewedChanged);
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    // Queued and in-flight commands can never receive a response once the
    // channel is gone. Leaving them pending strands their callers — including
    // the window switcher, which then spins forever on a dead reload future.
    _failPending(
      const MonkeyMuxInstallException('MonkeyMux control channel closed.'),
      StackTrace.current,
    );
    await _cleanup();
    for (final listener in _statusListeners.toList()) {
      unawaited(listener.close());
    }
    _statusListeners.clear();
    if (!_controller.isClosed) {
      await _controller.close();
    }
    onDispose();
  }
}

class _MonkeyMuxControlRequest {
  _MonkeyMuxControlRequest(
    Map<String, Object?> command, {
    required SshExecPriority priority,
    String? requestId,
    void Function(String stream, String data)? onChunk,
    bool Function()? cancelled,
  }) : this._(
         requestId ?? _nextControlRequestId(),
         command,
         priority,
         onChunk,
         cancelled,
       );

  _MonkeyMuxControlRequest._(
    this.id,
    Map<String, Object?> command,
    this.priority,
    this.onChunk,
    this.cancelled,
  ) : payload = {'id': id, ...command};

  final String id;
  final SshExecPriority priority;
  final Map<String, Object?> payload;
  final bool Function()? cancelled;
  final void Function(String stream, String data)? onChunk;

  /// Called once this request is on the wire, before anything else is.
  void Function(SSHSession controlSession)? onSent;
  final _completer = Completer<_MonkeyMuxControlResponse>();
  Timer? _timeoutTimer;
  bool queuedBehindLaunch = false;

  /// When the response deadline was armed; lines received after this point
  /// prove the channel is alive even if this request never completes.
  DateTime? armedAt;

  Future<_MonkeyMuxControlResponse> get future => _completer.future;

  /// Whether this request already resolved with a response or an error.
  bool get isCompleted => _completer.isCompleted;

  /// Arms a one-shot timer that fires when no response arrives in time.
  ///
  /// The control channel is shared across commands, so a lost, dropped, or
  /// unparseable response would otherwise leave this request pending forever
  /// and stall the window switcher on a perpetual spinner.
  void scheduleTimeout(Duration timeout, void Function() onTimeout) {
    if (_timeoutTimer != null) return;
    armedAt = DateTime.now();
    _timeoutTimer = Timer(timeout, onTimeout);
  }

  /// Replaces the active deadline (for example when a queued request is
  /// actually written to the control channel after channel open finishes).
  void rescheduleTimeout(Duration timeout, void Function() onTimeout) {
    if (_completer.isCompleted) return;
    _timeoutTimer?.cancel();
    armedAt = DateTime.now();
    _timeoutTimer = Timer(timeout, onTimeout);
  }

  void complete(_MonkeyMuxControlResponse response) {
    if (!_completer.isCompleted) {
      _timeoutTimer?.cancel();
      _timeoutTimer = null;
      _completer.complete(response);
    }
  }

  void completeError(Object error, StackTrace stackTrace) {
    if (!_completer.isCompleted) {
      _timeoutTimer?.cancel();
      _timeoutTimer = null;
      _completer.completeError(error, stackTrace);
    }
  }
}

class _MonkeyMuxControlResponse {
  const _MonkeyMuxControlResponse({
    required this.type,
    required this.status,
    this.id,
    this.error,
    this.window,
    this.windows = const [],
    this.serverId,
    this.connectionEpoch,
    this.orderRevision,
    this.stateRevision,
    this.appliedRequestId,
    this.alreadyReconciled = false,
    this.currentPath,
    this.worktreePath,
    this.worktreePaths = const [],
    this.currentCommand,
    this.data,
    this.exitCode,
    this.timedOut = false,
    this.version,
    this.capabilities = const [],
    this.unrestoredWindowCount = 0,
    this.hasForegroundClient = false,
    this.imageIds = const [],
    this.imagesAcknowledged = false,
    this.focusChanged = false,
    this.pushResult,
    this.pushTestTarget,
    this.pushEvents,
    this.pushHeartbeatSeconds,
    this.stream,
    this.bytes,
    this.agentTool,
    this.agentSessionId,
  });

  factory _MonkeyMuxControlResponse.fromJson(Map<String, Object?> json) =>
      _MonkeyMuxControlResponse(
        id: json['id'] as String?,
        type: json['type'] as String? ?? '',
        status: json['status'] as String? ?? '',
        error: json['error'] as String?,
        window: _windowFromJson(json['window']),
        windows: switch (json['windows']) {
          final List<Object?> windows =>
            windows
                .map(_windowFromJson)
                .whereType<TmuxWindow>()
                .toList(growable: false),
          _ => const <TmuxWindow>[],
        },
        serverId: trimmedOrNull(json['serverId'] as String?),
        orderRevision: switch (json['orderRevision']) {
          final int rev when rev > 0 => rev,
          _ => null,
        },
        stateRevision: switch (json['stateRevision']) {
          final int rev when rev > 0 => rev,
          _ => null,
        },
        appliedRequestId: trimmedOrNull(json['appliedRequestId'] as String?),
        currentPath: json['currentPath'] as String?,
        worktreePath: json['worktreePath'] as String?,
        worktreePaths: _worktreePathsFromJson(json['worktreePaths']),
        currentCommand: json['currentCommand'] as String?,
        data: json['data'] as String?,
        exitCode: json['exitCode'] as int?,
        timedOut: json['timedOut'] == true,
        version: json['version'] as String?,
        capabilities: switch (json['capabilities']) {
          final List<Object?> capabilities =>
            capabilities.whereType<String>().toList(growable: false),
          _ => const <String>[],
        },
        unrestoredWindowCount: switch (json['unrestoredWindowCount']) {
          final int count when count > 0 => count,
          _ => 0,
        },
        hasForegroundClient: json['hasForegroundClient'] == true,
        imageIds: switch (json['imageIds']) {
          final List<Object?> ids => ids.whereType<String>().toList(
            growable: false,
          ),
          _ => const <String>[],
        },
        imagesAcknowledged: json['imagesAcknowledged'] == true,
        focusChanged: json['focusChanged'] == true,
        pushResult: switch (json['push']) {
          {'result': final String result} => result,
          _ => null,
        },
        pushTestTarget: switch (json['push']) {
          {'testTarget': final String digest} when digest.length == 32 =>
            digest,
          _ => null,
        },
        pushEvents: switch (json['push']) {
          {'events': final List<Object?> events} =>
            events.whereType<String>().toList(growable: false),
          _ => null,
        },
        pushHeartbeatSeconds: switch (json['push']) {
          {'heartbeatSeconds': final int seconds} => seconds,
          _ => null,
        },
        stream: json['stream'] as String?,
        bytes: json['bytes'] as int?,
        agentTool: trimmedOrNull(json['agentTool'] as String?),
        agentSessionId: trimmedOrNull(json['agentSessionId'] as String?),
      );

  static _MonkeyMuxControlResponse? tryParse(String line) {
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map<String, Object?>) {
        return null;
      }
      return _MonkeyMuxControlResponse.fromJson(decoded);
    } on FormatException {
      return null;
    }
  }

  final String? id;
  final String type;
  final String status;
  final String? error;
  final TmuxWindow? window;
  final List<TmuxWindow> windows;
  final String? serverId;
  final int? connectionEpoch;
  final int? orderRevision;
  final int? stateRevision;
  final String? appliedRequestId;
  final bool alreadyReconciled;
  final String? currentPath;
  final String? worktreePath;
  final List<String> worktreePaths;
  final String? currentCommand;
  final String? data;
  final int? exitCode;
  final bool timedOut;
  final String? version;
  final List<String> capabilities;
  final int unrestoredWindowCount;
  final bool hasForegroundClient;
  final List<String> imageIds;
  final bool imagesAcknowledged;
  final bool focusChanged;
  final String? pushResult;
  final String? pushTestTarget;
  final List<String>? pushEvents;
  final int? pushHeartbeatSeconds;
  final String? stream;
  final int? bytes;
  final String? agentTool;
  final String? agentSessionId;

  bool get isError => status == 'error' || type == 'error';

  _MonkeyMuxControlResponse copyWithTransport({
    String? serverId,
    String? version,
    int? connectionEpoch,
    bool? alreadyReconciled,
  }) => _MonkeyMuxControlResponse(
    id: id,
    type: type,
    status: status,
    error: error,
    window: window,
    windows: windows,
    serverId: serverId ?? this.serverId,
    connectionEpoch: connectionEpoch ?? this.connectionEpoch,
    orderRevision: orderRevision,
    stateRevision: stateRevision,
    appliedRequestId: appliedRequestId,
    alreadyReconciled: alreadyReconciled ?? this.alreadyReconciled,
    currentPath: currentPath,
    worktreePath: worktreePath,
    worktreePaths: worktreePaths,
    currentCommand: currentCommand,
    data: data,
    exitCode: exitCode,
    timedOut: timedOut,
    version: version ?? this.version,
    capabilities: capabilities,
    unrestoredWindowCount: unrestoredWindowCount,
    hasForegroundClient: hasForegroundClient,
    imageIds: imageIds,
    imagesAcknowledged: imagesAcknowledged,
    focusChanged: focusChanged,
    pushResult: pushResult,
    pushTestTarget: pushTestTarget,
    pushEvents: pushEvents,
    pushHeartbeatSeconds: pushHeartbeatSeconds,
    stream: stream,
    bytes: bytes,
    agentTool: agentTool,
    agentSessionId: agentSessionId,
  );
}

@immutable
class _MonkeyMuxWatchKey {
  const _MonkeyMuxWatchKey(this.connectionId, this.sessionName);

  final int connectionId;
  final String sessionName;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _MonkeyMuxWatchKey &&
          connectionId == other.connectionId &&
          sessionName == other.sessionName;

  @override
  int get hashCode => Object.hash(connectionId, sessionName);
}

_AppReviewDemoMonkeyMuxState _appReviewDemoMuxState(_MonkeyMuxWatchKey key) =>
    MonkeyMuxService._stateFor(key).appReviewDemo ??=
        _AppReviewDemoMonkeyMuxState();

String? _nonBlankPath(Object? value) =>
    value is String && value.trim().isNotEmpty ? value : null;

List<String> _worktreePathsFromJson(Object? value) => switch (value) {
  final List<Object?> items => [
    for (final item in items)
      if (item is String && item.trim().isNotEmpty) item,
  ],
  _ => const <String>[],
};

TmuxWindow? _windowFromJson(Object? value) {
  if (value is! Map<String, Object?>) return null;
  final index = value['index'];
  final active = value['active'];
  final privateModes = _privateModesFromJson(value['privateModes']);
  final terminalReportsMouseWheel =
      (value['terminalReportsMouseWheel'] as bool? ?? false) ||
      _privateModeEnabled(privateModes, '1000') ||
      _privateModeEnabled(privateModes, '1002') ||
      _privateModeEnabled(privateModes, '1003');
  final terminalMouseReportSgr =
      (value['terminalMouseReportSgr'] as bool? ?? false) ||
      _privateModeEnabled(privateModes, '1006');
  final explicitTerminalBracketedPasteMode =
      value['terminalBracketedPasteMode'];
  final terminalBracketedPasteMode = explicitTerminalBracketedPasteMode is bool
      ? explicitTerminalBracketedPasteMode
      : _privateModeValue(privateModes, '2004');
  final storedTool = trimmedOrNull(value['agentTool'] as String?);
  final agentTool = _agentToolFromMonkeyMuxMetadata(storedTool);
  final unsupportedTool =
      agentTool == null &&
      (storedTool != null || value['agentToolConfirmed'] == true);
  final agentSessionId = unsupportedTool
      ? null
      : trimmedOrNull(value['agentSessionId'] as String?);
  final nativeAcpProviderId = trimmedOrNull(
    value['nativeAcpProviderId'] as String?,
  );
  final paneTitle = trimmedOrNull(value['paneTitle'] as String?);
  // The MonkeyMux server only raises the `#` alert flag when a background
  // window emits a terminal bell (agents ring the bell when they need input),
  // and clears it as soon as the window is selected. Parsing it restores the
  // alert badge and the push notification for prompts/alerts without turning
  // ordinary background output into noisy notifications.
  return TmuxWindow(
    index: index is int ? index : 0,
    id: value['id'] as String?,
    name: currentAgentLabel(
      value['name'] as String? ?? 'shell',
      acpProviderId: nativeAcpProviderId,
    ),
    isActive: active is bool && active,
    isPinned: value['pinned'] == true,
    currentCommand: trimmedOrNull(value['currentCommand'] as String?),
    currentPath: trimmedOrNull(value['currentPath'] as String?),
    worktreePath: _nonBlankPath(value['worktreePath']),
    worktreePaths: _worktreePathsFromJson(value['worktreePaths']),
    panePid: value['panePid'] as int?,
    flags: trimmedOrNull(value['flags'] as String?),
    bellSequence: value['bellSeq'] is int ? value['bellSeq'] as int? : null,
    paneTitle: paneTitle == null
        ? null
        : currentAgentLabel(paneTitle, acpProviderId: nativeAcpProviderId),
    agentTool: agentTool,
    hasUnsupportedAgentTool: unsupportedTool,
    activeAgentSessionId: agentSessionId,
    agentSessionTitle: unsupportedTool
        ? null
        : trimmedOrNull(value['agentSessionTitle'] as String?),
    agentModelProvider: unsupportedTool
        ? null
        : trimmedOrNull(value['agentModelProvider'] as String?),
    activeAgentSessionConfidence:
        agentSessionId != null && value['agentSessionIdentityExact'] == true
        ? AgentSessionConfidence.high
        : null,
    agentVersion: unsupportedTool || value['agentVersion'] is! String
        ? null
        : trimmedOrNull(value['agentVersion']! as String),
    agentResumable: value['agentResumable'] is bool
        ? value['agentResumable']! as bool
        : null,
    nativeAcpBridgeId: trimmedOrNull(value['nativeAcpBridgeId'] as String?),
    nativeAcpPreviousBridgeIds: switch (value['nativeAcpPreviousBridgeIds']) {
      final List<Object?> ids => [
        for (final id in ids)
          if (id is String && isValidMonkeyMuxAcpBridgeId(id)) id,
      ],
      _ => const [],
    },
    nativeAcpProviderId: nativeAcpProviderId,
    nativeAcpSessionId: trimmedOrNull(value['nativeAcpSessionId'] as String?),
    terminalReportsMouseWheel: terminalReportsMouseWheel,
    terminalMouseReportSgr: terminalMouseReportSgr,
    terminalBracketedPasteMode: terminalBracketedPasteMode,
    terminalKittyPasteEventsMode: _privateModeValue(privateModes, '5522'),
    terminalProgress: _terminalProgressFromJson(value['terminalProgress']),
    programStatus: TerminalProgramStatus.fromJson(value['programStatus']),
    programStatusReporter: value['programStatusReporter'] == true,
    taskStatus: MuxTaskStatus.fromWire(value['taskStatus']),
    settledAtEpochSeconds: value['settledAtEpochSeconds'] as int?,
    lastActivityEpochSeconds: value['lastActivityEpochSeconds'] as int?,
    pendingNotifications: _muxWindowNotificationsFromJson(
      value['notifications'],
    ),
    linkedArtifacts: WindowLinkedArtifact.listFromJson(
      value['linkedArtifacts'],
    ),
  );
}

/// Parses server-forwarded background notification escapes, tolerating
/// malformed entries so one corrupt record never drops the window.
List<MuxWindowNotification> _muxWindowNotificationsFromJson(Object? value) {
  if (value is! List) return const [];
  final notifications = <MuxWindowNotification>[];
  for (final entry in value) {
    if (entry is! Map<String, Object?>) continue;
    final seq = entry['seq'];
    final payload = entry['payload'];
    if (seq is! int || seq <= 0) continue;
    if (payload is! String || payload.isEmpty) continue;
    late final String text;
    try {
      text = utf8.decode(base64Decode(payload), allowMalformed: true);
    } on FormatException {
      continue;
    }
    notifications.add(MuxWindowNotification(seq: seq, payload: text));
  }
  return notifications;
}

TerminalProgress? _terminalProgressFromJson(Object? value) {
  if (value is! Map<String, Object?>) {
    return null;
  }
  final state = switch (value['state']) {
    1 => TerminalProgressState.normal,
    2 => TerminalProgressState.error,
    3 => TerminalProgressState.indeterminate,
    4 => TerminalProgressState.pausedOrWarning,
    _ => null,
  };
  if (state == null) {
    return null;
  }
  final rawPercentage = value['percentage'];
  if (rawPercentage != null &&
      (rawPercentage is! int || rawPercentage < 0 || rawPercentage > 100)) {
    return null;
  }
  final percentage = rawPercentage as int?;
  if (state == TerminalProgressState.normal && percentage == null) {
    return null;
  }
  return TerminalProgress(state: state, percentage: percentage);
}

Map<String, bool> _privateModesFromJson(Object? value) {
  if (value is! Map<String, Object?>) {
    return const <String, bool>{};
  }
  final privateModes = <String, bool>{};
  for (final entry in value.entries) {
    final modeValue = entry.value;
    if (modeValue is bool) {
      privateModes[entry.key] = modeValue;
    }
  }
  return privateModes;
}

bool _privateModeEnabled(Map<String, bool> privateModes, String mode) =>
    privateModes[mode] ?? false;

bool? _privateModeValue(Map<String, bool> privateModes, String mode) =>
    privateModes.containsKey(mode) ? privateModes[mode] : null;

/// Agent panes worth probing: the server already names the exact session for
/// windows reported with high confidence, so the probe adds nothing there.
Set<int> _monkeyMuxAgentPanePids(Iterable<TmuxWindow> windows) => windows
    .where(
      (window) =>
          agentSessionMetadataProbeTools.contains(window.foregroundAgentTool) &&
          window.panePid != null &&
          window.activeAgentSessionConfidence != AgentSessionConfidence.high,
    )
    .map((window) => window.panePid!)
    .toSet();

/// Whether the app is backgrounded. A missing binding (plain unit tests)
/// counts as foreground.
bool _appIsBackgrounded() {
  try {
    return switch (WidgetsBinding.instance.lifecycleState) {
      null || AppLifecycleState.resumed || AppLifecycleState.inactive => false,
      _ => true,
    };
  } on Object {
    return false;
  }
}

/// Parses a MonkeyMux window snapshot for protocol regression tests.
@visibleForTesting
TmuxWindow? parseMonkeyMuxWindowSnapshotForTesting(Object? value) =>
    _windowFromJson(value);

/// Returns whether a MonkeyMux window list contains panes needing agent probes.
@visibleForTesting
bool shouldRefreshMonkeyMuxAgentMetadataForTesting(
  Iterable<TmuxWindow> windows,
) => _monkeyMuxAgentPanePids(windows).isNotEmpty;

/// Applies live agent metadata to MonkeyMux windows for regression tests.
@visibleForTesting
List<TmuxWindow> applyMonkeyMuxAgentMetadataForTesting(
  List<TmuxWindow> windows,
  String output,
) {
  final panePids = windows.map((window) => window.panePid).nonNulls.toSet();
  return _applyMonkeyMuxAgentSessionMetadata(
    windows,
    parseAgentActiveSessionMetadataOutput(output, panePids),
    refreshedPanePids: panePids,
  ).windows;
}

/// Parses a MonkeyMux attach-state response for protocol regression tests.
@visibleForTesting
bool? parseMonkeyMuxHasForegroundClientForTesting(String line) =>
    _MonkeyMuxControlResponse.tryParse(line)?.hasForegroundClient;

/// Parses a MonkeyMux image-replay acknowledgement for protocol tests.
@visibleForTesting
({bool acknowledged, List<String> imageIds})?
parseMonkeyMuxImageReplayAckForTesting(String line) {
  final response = _MonkeyMuxControlResponse.tryParse(line);
  if (response == null) {
    return null;
  }
  return (
    acknowledged: response.imagesAcknowledged,
    imageIds: response.imageIds,
  );
}

/// Parses whether a MonkeyMux focus response changed the primary client.
@visibleForTesting
bool? parseMonkeyMuxFocusChangedForTesting(String line) =>
    _MonkeyMuxControlResponse.tryParse(line)?.focusChanged;

/// Returns the one-shot control response timeout for protocol regression tests.
@visibleForTesting
Duration monkeyMuxOneShotResponseTimeoutForTesting(
  Map<String, Object?> request,
) => _oneShotResponseTimeout(request);

AgentLaunchTool? _agentToolFromMonkeyMuxMetadata(String? value) =>
    agentDescriptorForMetadata(value)?.tool;

/// Quotes a single MonkeyMux command argument for the remote shell. POSIX hosts
/// use single-quote escaping; Windows hosts use [_windowsQuoteArg], which
/// follows the CommandLineToArgvW parsing rules so embedded quotes and trailing
/// backslashes survive (helper path, session name, working directory, launch
/// command).
String _monkeyMuxQuoteArg(String value, {required bool windows}) =>
    windows ? _windowsQuoteArg(value) : shellEscapePosix(value);

// The Windows runtime and PowerShell parse a backslash before a quote
// differently. Shells can also expand variables inside double quotes.
final _windowsHelperExpansion = RegExp(r'[$`%!\r\n\u201c-\u201f]');

String _helperCommand(
  String path,
  String arguments, {
  required bool windows,
  bool attach = false,
}) {
  if (!windows) {
    final executable = attach
        ? _posixAttachExecutable(path)
        : shellEscapePosix(path);
    return '$executable $arguments';
  }
  if (arguments.contains(r'\"') ||
      _windowsHelperExpansion.hasMatch(arguments) ||
      _windowsHelperExpansion.hasMatch(path)) {
    // Pass the Windows-quoted arguments directly to the helper. The child
    // inherits stdin and stdout, including on a control connection.
    final command = buildCompactWindowsPowerShellCommand(
      r"$ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';"
      r'$i=[Diagnostics.ProcessStartInfo]::new();$i.UseShellExecute=$false;'
      '\$i.FileName=${powerShellSingleQuote(path)};'
      '\$i.Arguments=${powerShellSingleQuote(arguments)};'
      r'$p=[Diagnostics.Process]::Start($i);$p.WaitForExit();exit $p.ExitCode',
    );
    if (command.length > windowsCommandMaxLength) {
      throw const FormatException('Windows helper command is too long');
    }
    return command;
  }

  // Keep the common path free of an extra process. PowerShell needs & to
  // invoke a quoted path. cmd.exe accepts it as a separator after pushd;.
  final quoted = _windowsQuoteArg(path);
  return quoted.startsWith('"')
      ? 'pushd;& $quoted $arguments'
      : '$quoted $arguments';
}

/// Whitespace, plus the characters that cmd.exe or PowerShell reads as syntax
/// unless they are inside double quotes.
final _windowsShellSpecial = RegExp(r"[ \t&|<>^();,'{}@#]");

/// Quotes [value] as a single Windows argument following the
/// CommandLineToArgvW / C runtime rules (the same algorithm as Go's
/// `syscall.EscapeArg`). Backslashes are only significant immediately before a
/// double quote, and a run of backslashes preceding a quote (or the closing
/// quote) is doubled. This correctly handles values containing spaces, embedded
/// double quotes (for example `python -c "print(1)"`) and trailing backslashes
/// (for example `C:\src\`), which naive `"$value"` wrapping would corrupt.
///
/// Unlike `syscall.EscapeArg`, it also quotes a value that holds a character
/// cmd.exe or PowerShell acts on, such as the `&` in `C:\R&D`, because the
/// host's default shell reads the command line first.
String _windowsQuoteArg(String value) {
  if (value.isEmpty) {
    return '""';
  }
  final needsQuotes = _windowsShellSpecial.hasMatch(value);
  final buffer = StringBuffer();
  if (needsQuotes) {
    buffer.write('"');
  }
  var backslashes = 0;
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    switch (unit) {
      case 0x5c: // backslash
        backslashes++;
        buffer.writeCharCode(unit);
      case 0x22: // double quote
        buffer
          ..write(r'\' * (backslashes + 1))
          ..writeCharCode(unit);
        backslashes = 0;
      default:
        backslashes = 0;
        buffer.writeCharCode(unit);
    }
  }
  if (needsQuotes) {
    buffer
      ..write(r'\' * backslashes)
      ..write('"');
  }
  return buffer.toString();
}

// Shell quoting preserves a single argument, but Go's flag parser still
// treats a leading hyphen as an option. End option parsing for those names
// on both attach and control, including workspaces saved on older clients.
String _monkeyMuxWorkspaceArg(String name, {required bool windows}) {
  final quoted = _monkeyMuxQuoteArg(name, windows: windows);
  return name.startsWith('-') ? '-- $quoted' : quoted;
}

/// Builds the `<helper> control --json <session>` command for an installation,
/// quoting for the installed platform's shell.
String _buildMonkeyMuxControlCommand(
  MonkeyMuxInstallation installation,
  String sessionName,
) {
  final windows = installation.isWindows;
  return _helperCommand(
    installation.executablePath,
    'control --json ${_monkeyMuxWorkspaceArg(sessionName, windows: windows)}',
    windows: windows,
  );
}
