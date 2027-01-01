import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/database/database.dart';
import '../../data/repositories/host_repository.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/host_project.dart';
import '../../domain/models/monkeymux_acp_bridge.dart';
import '../../domain/models/remote_multiplexer.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/services/acp_recent_sessions_service.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/agent_launch_preset_service.dart';
import '../../domain/services/app_review_demo_service.dart';
import '../../domain/services/auth_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/serial_task_queue.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/ssh_service.dart';
import 'entity_list_providers.dart';

/// A window id is meaningful only in its original workspace and daemon.
typedef ContinueWindow = ({
  RemoteMuxBackend backend,
  String workspace,
  String id,
  String? server,
});

/// The last successful foreground selection. Connection numbers are local
/// to a process and must never be restored from storage.
typedef ContinueTarget = ({
  int hostId,
  String hostIdentity,
  ({int id, Object shell})? connection,
  ContinueWindow? window,
  AcpSessionKey? chat,
});

String _digest(String value) => sha256.convert(utf8.encode(value)).toString();

String _identity(Host host) => _digest(
  jsonEncode([
    host.id,
    host.createdAt.millisecondsSinceEpoch,
    host.hostname,
    host.port,
    host.username,
    host.keyId,
    host.jumpHostId,
    if (host.requirePostQuantum) true,
    host.tmuxExtraFlags,
  ]),
);

/// Checks both the saved host and the connection that will carry the session.
bool matchesContinueHost(Host host, SshSession session) =>
    !isAppReviewDemoHost(host) &&
    session.hostId == host.id &&
    session.config.hostname == host.hostname &&
    session.config.port == host.port &&
    session.config.username == host.username &&
    session.config.requirePostQuantum == host.requirePostQuantum &&
    !session.isClosing;

// The window reports the bridge's latest setup, which can be a fork
// selected on another device. Only the manager can verify the conversation.
bool _matchesChatWindow(TmuxWindow window, AcpSessionKey key) =>
    window.nativeAcpBridgeId == key.bridgeId &&
    window.nativeAcpProviderId == key.providerId;

/// A failed transport does not prove that the remote agent window closed.
bool canContinueChat(AcpSessionState? chat) {
  if (chat == null) return true;
  if (chat.status == AcpConnectionStatus.detached &&
      chat.detachReason == AcpDetachReason.user) {
    return false;
  }
  return chat.isOpenMuxWindow ||
      (chat.status == AcpConnectionStatus.failed &&
          (chat.error?.retryable == true ||
              chat.error?.kind == AcpSessionErrorKind.transport ||
              chat.error?.kind == AcpSessionErrorKind.timeout));
}

/// Identity checks shared by Home and the terminal after the liveness probe.
extension ContinueIdentity on ContinueTarget {
  /// A host edit or a replacement import can leave the integer id unchanged.
  bool matchesHost(Host? host) =>
      host != null &&
      host.id == hostId &&
      !isAppReviewDemoHost(host) &&
      _identity(host) == hostIdentity;

  /// Only the original shell, or an exact workspace or chat on cold start.
  bool matchesConnection(Host host, SshSession session) {
    if (!matchesContinueHost(host, session) ||
        session.resumableShell == null ||
        session.terminal == null) {
      return false;
    }
    if (connection case final live?) {
      if (session.connectionId != live.id ||
          session.resumableShell?.id != live.shell) {
        return false;
      }
    }
    if (window case final mux?) {
      return session.remoteMuxBackend == mux.backend &&
          session.remoteMuxSessionName == mux.workspace;
    }
    return session.remoteMuxSessionName == null &&
        session.activeNativeAcpSessionKey == chat &&
        (connection != null || chat != null);
  }

  /// Only destinations that can be verified independently of the socket.
  bool get durable =>
      (chat == null || isAcpAppDefinedProviderId(chat!.providerId)) &&
      (window == null
          ? chat != null
          : window!.backend == RemoteMuxBackend.monkeyMux &&
                window!.server != null);

  /// The saved project for this workspace, if it still exists.
  HostProject? projectFor(Host host) {
    final mux = window;
    if (mux == null || host.projectBackend != mux.backend) return null;
    return host.projects.firstWhereOrNull(
      (entry) => entry.name == mux.workspace,
    );
  }

  /// A cold bookmark can only adopt a new login or its exact saved project.
  bool canAdoptRestoredConnection(Host host, SshSession session) =>
      connection == null &&
      durable &&
      session.isUnopenedRestore &&
      matchesContinueHost(host, session) &&
      (session.project == null ||
          (session.projectBackend == window?.backend &&
              session.project?.name == projectFor(host)?.name));

  /// Reconnect to the same remote work after the original transport died.
  ContinueTarget get detached => (
    hostId: hostId,
    hostIdentity: hostIdentity,
    connection: null,
    window: window,
    chat: chat,
  );

  /// Never substitute a sibling chat, a reused index or a new daemon.
  bool matchesWindow(TmuxWindow candidate, String? serverId) {
    final mux = window;
    if (mux == null || candidate.id != mux.id) return false;
    if (mux.server != null &&
        (serverId == null || _digest(serverId) != mux.server)) {
      return false;
    }
    final key = chat;
    if (key == null) return !candidate.isNativeAcp;
    return mux.backend == RemoteMuxBackend.monkeyMux &&
        key.hostId == hostId &&
        _matchesChatWindow(candidate, key);
  }
}

/// Shared by the foreground terminal and the Home row. Background output,
/// service connections and recent-list reordering never select a destination.
final lastSessionProvider = NotifierProvider<LastSession, ContinueTarget?>(
  LastSession.new,
);

/// Keeps one local bookmark. Only opaque digests and numeric routing ids
/// survive a restart. No session names, paths, titles, commands or URLs.
class LastSession extends Notifier<ContinueTarget?> {
  final _writes = SerialTaskQueue();
  int _revision = 0;
  SshSession? _observed;
  StreamSubscription<void>? _shellDone;
  ProviderSubscription<bool>? _chatStatus;
  StreamSubscription<AcpSessionKey>? _chatStops;

  void _observeChat(AcpSessionKey? key) {
    _chatStatus?.close();
    unawaited(_chatStops?.cancel());
    _chatStops = null;
    if (key == null) return;
    // A missing controller alone is ambiguous during cold start or restart.
    _chatStops = ref.read(acpSessionManagerProvider).sessionStops.listen((
      stopped,
    ) {
      final current = state;
      if (current != null && current.chat == stopped) forget(current);
    });
    _chatStatus = ref.listen(
      acpSessionManagerStateProvider.select(
        (value) => canContinueChat(value.asData?.value.byKeyValue(key.value)),
      ),
      (_, open) {
        final current = state;
        if (!open && current != null && current.chat == key) {
          forget(current);
        }
      },
    );
  }

  void _stopObserving() {
    unawaited(_shellDone?.cancel());
    _shellDone = null;
    _observed = null;
  }

  @override
  ContinueTarget? build() {
    ref.onDispose(_stopObserving);
    ref.onDispose(() => unawaited(_chatStops?.cancel()));
    void restore() {
      // Never restore over a selection (or a close) made during async reads.
      _restore(++_revision).ignore();
    }

    restore();
    ref.listen(settingsGenerationProvider, (_, _) {
      // Imports can replace saved references. A still-live shell keeps its
      // identity and remains subject to Home's current host check.
      if (state?.connection != null) return;
      state = null;
      restore();
    });
    if (ref.read(authStateProvider.exists)) {
      ref.listen(authStateProvider, (_, next) {
        if (canContinue(next) && state == null) restore();
      });
    }
    ref.listen(activeSessionsProvider, (previous, next) {
      final current = state;
      final id = current?.connection?.id;
      if (current != null &&
          id != null &&
          previous?.containsKey(id) == true &&
          !next.containsKey(id)) {
        if (_observed?.transportLost == true && current.durable) {
          _stopObserving();
          state = current.detached;
        } else {
          forget(current);
        }
      }
    });
    final subscription = ref.watch(monkeyMuxSessionWindowStatesProvider).listen(
      (event) {
        final current = state;
        final mux = current?.window;
        if (current != null &&
            mux?.backend == RemoteMuxBackend.monkeyMux &&
            current.hostId == event.hostId &&
            mux!.workspace == event.sessionName) {
          // An edited host can leave a previous login watching a workspace
          // of the same name. Only its owning connection and daemon can
          // retire a live bookmark. A detached one still requires its daemon.
          final source = event.connectionId;
          final connection = current.connection;
          final server = mux.server;
          if (source == null ||
              (connection != null && source != connection.id) ||
              (server != null &&
                  (event.serverId == null ||
                      _digest(event.serverId!) != server))) {
            return;
          }
          if (event.isWindowClosed(mux.id) ||
              event.closedBridgeIds.contains(current.chat?.bridgeId)) {
            forget(current);
          } else {
            // Closing a different window may have renumbered this one.
            ref.notifyListeners();
          }
        }
      },
    );
    ref.onDispose(() => unawaited(subscription.cancel()));
    return null;
  }

  /// Records a visible, connected shell or a fully named native chat.
  void remember(
    Host host,
    SshSession session, {
    AcpSessionKey? chat,
    String? serverId,
    String? presetWorkspace,
  }) {
    final shell = session.resumableShell;
    if (shell == null || !matchesContinueHost(host, session)) return;
    if (chat != null &&
        (chat.hostId != host.id ||
            chat.acpSessionId.isEmpty ||
            chat.providerId.isEmpty ||
            chat.bridgeId.isEmpty)) {
      return;
    }
    final backend = session.remoteMuxBackend;
    ContinueWindow? window;
    if (backend != null && backend != RemoteMuxBackend.auto) {
      final workspace = session.remoteMuxSessionName;
      if (workspace == null || workspace.isEmpty) return;
      final String? id;
      if (chat != null) {
        // The shared foreground belongs to the terminal. This device may
        // independently be viewing a chat in a different window.
        if (backend != RemoteMuxBackend.monkeyMux) return;
        final confirmed = ref
            .read(monkeyMuxServiceProvider)
            .confirmedWindowSnapshot(session, workspace);
        final local = confirmed?.windows
            .where((candidate) => _matchesChatWindow(candidate, chat))
            .singleOrNull;
        id = local?.id;
      } else {
        if (session.activeMuxWindowSessionName != workspace) return;
        id = session.activeMuxWindowId;
      }
      if (id == null || !isValidTmuxWindowId(id)) return;
      window = (
        backend: backend,
        workspace: workspace,
        id: id,
        server: serverId == null || serverId.isEmpty ? null : _digest(serverId),
      );
    }
    final target = (
      hostId: host.id,
      hostIdentity: _identity(host),
      connection: (id: session.connectionId, shell: shell.id),
      window: window,
      chat: chat,
    );
    if (target == state) return;
    if (state?.connection != target.connection) {
      _stopObserving();
      _observed = session;
      void completed() {
        final current = state;
        if (current != null &&
            current.connection == target.connection &&
            !session.isClosing) {
          // Channel EOF can beat the transport's disconnect callback. A
          // live daemon or bridge is only retired by a confirmed close.
          if (current.durable) {
            ref.notifyListeners();
          } else {
            forget(current);
          }
        }
      }

      _shellDone = shell.channel.done.asStream().listen(
        (_) => completed(),
        onError: (Object _) => completed(),
      );
    }
    _revision++;
    _observeChat(chat);
    state = target;
    // Plain shells and tmux lack a durable, verifiable server identity.
    // Clear any previous bookmark instead of resurrecting an older chat.
    _save(
      target.durable &&
              (window == null ||
                  window.workspace == host.tmuxSessionName?.trim() ||
                  target.projectFor(host) != null ||
                  window.workspace == presetWorkspace?.trim())
          ? <String, dynamic>{
              'host': host.id,
              'identity': target.hostIdentity,
              if (chat != null) 'chat': _digest(chat.value),
              if (window != null) ...{
                'workspace': _digest(window.workspace),
                'window': window.id,
                'server': window.server,
              },
            }
          : null,
    );
  }

  /// Drops a closed target without erasing a more recent selection.
  void forget(ContinueTarget target) {
    if (state != target) return;
    _stopObserving();
    _observeChat(null);
    _revision++;
    state = null;
    _save(null);
  }

  void _save(Map<String, dynamic>? data) {
    final settings = ref.read(settingsServiceProvider);
    _writes
        .run(
          () => data == null
              ? settings.delete(SettingKeys.lastSession)
              : settings.setJson(SettingKeys.lastSession, data),
        )
        .ignore();
  }

  /// Restores only by matching configured workspace names and exact local
  /// recent keys. A stored string is never passed to a shell or a router.
  Future<void> _restore(int revision) async {
    final data = await ref
        .read(settingsServiceProvider)
        .getJson(SettingKeys.lastSession);
    if (!ref.mounted ||
        data == null ||
        data['host'] is! int ||
        !canContinue(ref.read(authStateProvider))) {
      return;
    }
    final host = await ref
        .read(hostRepositoryProvider)
        .getById(data['host'] as int);
    if (!ref.mounted ||
        host == null ||
        data['identity'] != _identity(host) ||
        isAppReviewDemoHost(host)) {
      return;
    }
    AcpSessionKey? chat;
    if (data.containsKey('chat')) {
      final recent = await ref.read(acpRecentSessionsServiceProvider).list();
      chat = recent
          .map((entry) => entry.key)
          .firstWhereOrNull(
            (key) =>
                key.hostId == host.id && _digest(key.value) == data['chat'],
          );
      if (!ref.mounted ||
          chat == null ||
          !isValidMonkeyMuxAcpBridgeId(chat.bridgeId) ||
          !isAcpAppDefinedProviderId(chat.providerId)) {
        return;
      }
    }
    ContinueWindow? window;
    if (data.containsKey('workspace') ||
        data.containsKey('window') ||
        data.containsKey('server')) {
      final id = data['window'];
      final server = data['server'];
      if (id is! String ||
          !isValidTmuxWindowId(id) ||
          server is! String ||
          server.length != 64) {
        return;
      }
      final preset = await ref
          .read(agentLaunchPresetServiceProvider)
          .getPresetForHost(host.id);
      final name =
          [
            host.tmuxSessionName?.trim(),
            if (host.projectBackend == RemoteMuxBackend.monkeyMux)
              for (final project in host.projects) project.name,
            if (preset?.usesMonkeyMuxSession ?? false)
              preset?.tmuxSessionName?.trim(),
          ].nonNulls.firstWhereOrNull(
            (value) => value.isNotEmpty && _digest(value) == data['workspace'],
          );
      if (name == null) return;
      window = (
        backend: RemoteMuxBackend.monkeyMux,
        workspace: name,
        id: id,
        server: server,
      );
    }
    if (!ref.mounted ||
        revision != _revision ||
        (chat == null && window == null) ||
        !canContinue(ref.read(authStateProvider))) {
      return;
    }
    _observeChat(chat);
    state = (
      hostId: host.id,
      hostIdentity: _identity(host),
      connection: null,
      window: window,
      chat: chat,
    );
  }
}

/// App links and Continue both wait until authentication is resolved.
bool canContinue(AuthState auth) =>
    auth == AuthState.unlocked || auth == AuthState.notConfigured;

final _recentKeyProvider = FutureProvider.autoDispose
    .family<bool, AcpSessionKey>((ref, key) async {
      final recents = ref.watch(acpRecentSessionsServiceProvider);
      final revision = recents.revision..addListener(ref.invalidateSelf);
      ref.onDispose(() => revision.removeListener(ref.invalidateSelf));
      return (await recents.list()).any((item) => item.key == key);
    });

/// A known target can be resumed directly. With conflicting transports the
/// action leads to the existing Connections picker and never guesses a shell.
typedef ContinueRow = ({
  ContinueTarget target,
  String hostLabel,
  bool choose,
  int? number,
});

/// A window number can be reassigned. Never persist it or use it to route.
int? _windowNumber(
  ContinueTarget target,
  SshSession session,
  MonkeyMuxService mux,
) {
  final window = target.window;
  if (window == null) return null;
  if (window.backend == RemoteMuxBackend.tmux) {
    return session.activeMuxWindowId == window.id &&
            session.activeMuxWindowSessionName == window.workspace
        ? session.activeMuxWindowIndex
        : null;
  }
  final server = mux.windowServerId(session, window.workspace);
  if (server == null || window.server == null) return null;
  return mux
      .confirmedWindowSnapshot(session, window.workspace)
      ?.windows
      .where((candidate) => target.matchesWindow(candidate, server))
      .singleOrNull
      ?.index;
}

/// Never reveals a target behind the app lock or for a missing host.
final continueSessionProvider = Provider.autoDispose<ContinueRow?>((ref) {
  final target = ref.watch(lastSessionProvider);
  if (target == null) return null;
  final auth = ref.watch(authStateProvider);
  if (!canContinue(auth)) return null;
  final host = ref.watch(
    allHostsProvider.select(
      (hosts) =>
          hosts.asData?.value.firstWhereOrNull((h) => h.id == target.hostId),
    ),
  );
  if (host == null || !target.matchesHost(host)) return null;
  final sessions = ref.watch(activeSessionsProvider.notifier);
  final mux = ref.watch(monkeyMuxServiceProvider);
  final availability = ref.watch(
    activeSessionsProvider.select((states) {
      var count = 0;
      var matches = 0;
      var adoptable = 0;
      var assigned = false;
      int? number;
      var hasLive = false;
      for (final id in states.keys) {
        final session = sessions.getSession(id);
        if (session == null || session.hostId != host.id) continue;
        count++;
        if (states[id] != SshConnectionState.connected || session.isClosing) {
          continue;
        }
        hasLive = true;
        if (target.matchesConnection(host, session)) {
          matches++;
          number = _windowNumber(target, session, mux);
        } else if (target.canAdoptRestoredConnection(host, session)) {
          adoptable++;
          assigned = session.project != null;
        }
      }
      final attemptInProgress =
          sessions.getConnectionAttempt(host.id)?.isInProgress == true;
      final canAdopt =
          matches == 0 &&
          (count == 1 || assigned) &&
          adoptable == 1 &&
          !attemptInProgress;
      final canConnect =
          target.connection == null && count == 0 && !attemptInProgress;
      return (
        canOpen: matches == 1 || canAdopt || canConnect,
        number: number,
        multiple: count > 1,
        hasLive: hasLive,
      );
    }),
  );
  var choose = !availability.canOpen;
  // A durable target can outlive just its shell. Keep the original binding
  // until SSH disconnects and offer the picker without opening a new shell.
  if (choose && (!target.durable || !availability.hasLive)) {
    return null;
  }
  if (target.chat case final chat?) {
    final manager = ref.watch(acpSessionManagerProvider);
    final eligible = ref.watch(
      acpSessionManagerStateProvider.select((value) {
        final tracked = (value.asData?.value ?? manager.state).byKeyValue(
          chat.value,
        );
        return (
          live: tracked?.isLive == true,
          available: canContinueChat(tracked),
        );
      }),
    );
    if (!eligible.available) return null;
    if (!eligible.live) {
      if (!isAcpAppDefinedProviderId(chat.providerId)) return null;
      choose = choose || availability.multiple;
    }
    final recent = ref.watch(_recentKeyProvider(chat));
    if (recent.hasError || recent.value != true) return null;
  }
  return (
    target: target,
    hostLabel: host.label,
    choose: choose,
    number: choose ? null : availability.number,
  );
});
