// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../domain/models/remote_multiplexer.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/monkeymux_service.dart' show MonkeyMuxService;
import '../../domain/services/mux_session_end_holds.dart';
import '../../domain/services/remote_multiplexer_service.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/tmux_service.dart'
    show TmuxService, isAppInForeground;

/// A workspace on a connection.
typedef MuxWorkspace = ({RemoteMuxBackend backend, String name});

/// The windows each connection listed last. A list that scrolls away is
/// disposed, and has to come back at its old height or it moves the rows
/// around it. Entries go away with their session.
final _lastWindows =
    Expando<
      ({MuxWorkspace workspace, String? extraFlags, List<TmuxWindow> windows})
    >();

/// The workspace [session] has open, or was opened for. [backend] and [name]
/// apply while neither is known.
MuxWorkspace? knownMuxWorkspace(
  SshSession session, {
  RemoteMuxBackend? backend,
  String? name,
}) {
  final attached = session.remoteMuxSessionName?.trim() ?? '';
  final known =
      session.remoteMuxBackend ??
      session.projectBackend ??
      (backend == RemoteMuxBackend.auto ? RemoteMuxBackend.tmux : backend);
  if (known == null) return null;
  final workspace = session.remoteMuxBackend != null && attached.isNotEmpty
      ? attached
      : session.projectBackend == known
      ? session.project?.name ?? name
      : name;
  return workspace == null || workspace.isEmpty
      ? null
      : (backend: known, name: workspace);
}

class MuxBadgeController extends ChangeNotifier {
  MuxBadgeController({
    required this.getSession,
    required this.resolveBackend,
    required this.resolveSessionName,
    required this.serviceForBackend,
    required this.extraFlags,
    required this.onWindowsChanged,
    required this.disconnect,
    MuxSessionEndHolds? sessionEndHolds,
    this.searchable = false,
    this.isAppForeground = isAppInForeground,
    this.retryInitialDelay = const Duration(seconds: 2),
    this.retryMaxDelay = const Duration(seconds: 60),
  }) : sessionEndHolds = sessionEndHolds ?? MuxSessionEndHolds();
  final SshSession? Function() getSession;
  final RemoteMuxBackend Function(SshSession) resolveBackend;
  final Future<String?> Function(SshSession, RemoteMuxBackend)
  resolveSessionName;
  final RemoteMultiplexerService Function(RemoteMuxBackend) serviceForBackend;
  final String? Function() extraFlags;
  final void Function(List<TmuxWindow>?) onWindowsChanged;

  /// Searchable lists must not use the tmux service's fallback cache.
  final bool searchable;

  /// A failed search lookup needs a fresh list, even if cached events arrive.
  bool get windowLookupFailed => _windowLookupFailed;
  bool _windowLookupFailed = false;

  /// Disconnects a session whose workspace ended. The callback tells whether
  /// it still should, as the terminal can attach elsewhere meanwhile.
  final Future<void> Function(SshSession, bool Function() stillEnded)
  disconnect;

  /// Holds that an ended session's disconnect waits for. Shared with the
  /// terminal, so a close made there also holds this badge's disconnect.
  final MuxSessionEndHolds sessionEndHolds;

  /// Probes pause while this returns false; the retry timer keeps waiting.
  final bool Function() isAppForeground;

  /// First retry delay after a negative or failed query; later retries double
  /// up to [retryMaxDelay].
  final Duration retryInitialDelay;
  final Duration retryMaxDelay;
  bool _disposed = false;
  bool get mounted => !_disposed;

  /// Makes [connectionId]'s ended-session disconnect wait until the returned
  /// callback runs, so closing the last window can still use the connection,
  /// for example to offer removing the window's worktree. MonkeyMux announces
  /// the empty window list before it answers the close. The callback may run
  /// more than once.
  void Function() holdSessionEnd(int connectionId) =>
      sessionEndHolds.hold(connectionId);

  void _change(VoidCallback change) {
    change();
    notifyListeners();
  }

  /// Flags can select another tmux server, where the same window IDs mean
  /// other windows.
  String? _flagsFor(RemoteMuxBackend backend) =>
      backend == RemoteMuxBackend.tmux ? extraFlags() : null;

  /// Shows the windows last listed for [workspace] until a query answers.
  void restore(SshSession session, MuxWorkspace workspace) {
    final last = _lastWindows[session];
    if (last == null ||
        last.workspace != workspace ||
        last.extraFlags != _flagsFor(workspace.backend)) {
      return;
    }
    windows = last.windows;
    sessionName = workspace.name;
    muxBackend = workspace.backend;
    queried = true;
    _restored = true;
  }

  /// Whether [windows] come from [restore] and the host has not listed them
  /// since. A recreated workspace can give their IDs to other windows, and
  /// events can still describe the old ones from a cache.
  bool get isRestored => _restored;
  bool _restored = false;

  /// Whether an event said a restored workspace has no windows left. It can
  /// come from the workspace that this one replaced.
  bool _heardEnd = false;

  /// The MonkeyMux server that listed [windows], if known. Another server can
  /// use their IDs for other windows.
  String? serverId;

  /// The server now behind workspace [name].
  String? currentServerId(
    SshSession session,
    RemoteMuxBackend backend,
    String name,
  ) {
    final mux = serviceForBackend(backend);
    return mux is MonkeyMuxService ? mux.windowServerId(session, name) : null;
  }

  void _show(
    SshSession session,
    List<TmuxWindow> windows,
    String sessionName,
    RemoteMuxBackend muxBackend, {
    required String? serverId,
    bool isListed = false,
  }) {
    _lastWindows[session] = windows.isEmpty
        ? null
        : (
            workspace: (backend: muxBackend, name: sessionName),
            extraFlags: _flagsFor(muxBackend),
            windows: windows,
          );
    if (isListed) _restored = _heardEnd = _windowLookupFailed = false;
    _change(() {
      this.windows = windows;
      this.serverId = serverId;
      this.sessionName = sessionName;
      this.muxBackend = muxBackend;
      queried = true;
    });
    onWindowsChanged(windows);
  }

  bool _shows(
    List<TmuxWindow> windows,
    String sessionName,
    RemoteMuxBackend muxBackend, {
    required String? serverId,
  }) =>
      !_restored &&
      !windowLookupFailed &&
      identical(windows, this.windows) &&
      this.serverId == serverId &&
      this.sessionName == sessionName &&
      this.muxBackend == muxBackend;

  bool _isCurrentTmuxQuery(int generation) =>
      mounted && generation == _tmuxQueryGeneration;

  void invalidateQuery() {
    _tmuxQueryGeneration++;
    _tmuxRetryTimer?.cancel();
    _tmuxRetryTimer = null;
    final subscription = _windowChangeSubscription;
    _windowChangeSubscription = null;
    unawaited(subscription?.cancel());
    _muxSessionEnding = false;
    _retryAttempt = 0;
    _negativeMuxIdentity = null;
    windows = null;
    serverId = null;
    _restored = _heardEnd = _windowLookupFailed = false;
    sessionName = null;
    queried = false;
    loadingWindows = false;
    _pendingWindowReload = false;
    keepsPlainShell = false;
  }

  @override
  void dispose() {
    _disposed = true;
    _tmuxRetryTimer?.cancel();
    unawaited(_windowChangeSubscription?.cancel());
    super.dispose();
  }

  List<TmuxWindow>? windows;
  String? sessionName;
  RemoteMuxBackend muxBackend = RemoteMuxBackend.tmux;
  bool queried = false;
  StreamSubscription<TmuxWindowChangeEvent>? _windowChangeSubscription;
  Timer? _tmuxRetryTimer;
  bool loadingWindows = false;
  bool _pendingWindowReload = false;
  bool _muxSessionEnding = false;
  int _windowReloadGeneration = 0;
  List<TmuxWindowSnapshotEvent>? _snapshotsDuringReload;
  int _windowEventGeneration = 0;
  int _tmuxQueryGeneration = 0;
  int _retryAttempt = 0;

  /// The session's mux identity when the last negative answer was recorded.
  /// Once the retry delay has reached [retryMaxDelay] the answer is settled:
  /// no further remote probe runs until this identity changes.
  (RemoteMuxBackend?, String?)? _negativeMuxIdentity;

  Duration get _retryDelay => resolveTmuxWindowReloadRetryDelay(
    _retryAttempt,
    initialDelay: retryInitialDelay,
    maxDelay: retryMaxDelay,
  );

  bool get _isNegativeAnswerSettled {
    final identity = _negativeMuxIdentity;
    if (identity == null || _retryDelay < retryMaxDelay) return false;
    final session = getSession();
    return session != null && _muxIdentity(session) == identity;
  }

  static (RemoteMuxBackend?, String?) _muxIdentity(SshSession session) =>
      (session.remoteMuxBackend, session.remoteMuxSessionName);

  void _recordNegativeAnswer(int queryGeneration, SshSession? session) {
    if (!_isCurrentTmuxQuery(queryGeneration)) return;
    onWindowsChanged(null);
    _negativeMuxIdentity = session == null ? null : _muxIdentity(session);
    _change(() => queried = true);
    _scheduleTmuxRetry();
  }

  void _scheduleTmuxRetry() {
    if (_tmuxRetryTimer?.isActive ?? false) return;
    _tmuxRetryTimer = Timer(_retryDelay, () {
      _tmuxRetryTimer = null;
      if (!mounted) return;
      if (!isAppForeground() || _isNegativeAnswerSettled) {
        // Keep waiting without touching the host; a resumed app or a changed
        // mux identity is picked up on a later tick.
        _scheduleTmuxRetry();
        return;
      }
      _retryAttempt += 1;
      unawaited(queryTmux());
    });
  }

  /// A restored list or failed search still needs a server answer.
  void _cancelRetryAfterEvent() {
    if (_restored || windowLookupFailed) return;
    _tmuxRetryTimer?.cancel();
    _tmuxRetryTimer = null;
  }

  Future<void> queryTmux() async {
    final queryGeneration = ++_tmuxQueryGeneration;
    final session = getSession();
    if (session == null) {
      // Session not available yet; retry so the badge still appears for
      // connections that finish establishing shortly.
      _recordNegativeAnswer(queryGeneration, null);
      return;
    }

    final muxBackend = resolveBackend(session);
    final mux = serviceForBackend(muxBackend);
    final sessionName = await resolveSessionName(session, muxBackend);
    if (!_isCurrentTmuxQuery(queryGeneration)) {
      return;
    }
    if (sessionName == null) {
      _recordNegativeAnswer(queryGeneration, session);
      return;
    }
    _negativeMuxIdentity = null;
    this.muxBackend = muxBackend;

    await _windowChangeSubscription?.cancel();
    if (!_isCurrentTmuxQuery(queryGeneration)) {
      return;
    }
    final generation = ++_windowEventGeneration;
    _windowChangeSubscription = mux
        .watchWindowChanges(
          session,
          sessionName,
          extraFlags: _flagsFor(muxBackend),
        )
        .listen((event) {
          if (!_isCurrentTmuxQuery(queryGeneration)) return;
          _handleWindowChangeEvent(
            session,
            sessionName,
            event,
            generation,
            muxBackend,
            queryGeneration,
          );
        });
    await _refreshTmuxWindows(
      session,
      sessionName,
      muxBackend: muxBackend,
      queryGeneration: queryGeneration,
    );
  }

  void _handleWindowChangeEvent(
    SshSession session,
    String sessionName,
    TmuxWindowChangeEvent event,
    int generation,
    RemoteMuxBackend muxBackend,
    int queryGeneration,
  ) {
    if (!mounted || !_isCurrentTmuxQuery(queryGeneration)) return;
    if (generation != _windowEventGeneration) return;
    if (event is TmuxWindowReloadEvent) {
      _refreshTmuxWindows(
        session,
        sessionName,
        muxBackend: muxBackend,
        queryGeneration: queryGeneration,
      );
      return;
    }
    if (event is TmuxWindowListEvent) {
      final isEnd =
          event.windows.isEmpty && muxBackend == RemoteMuxBackend.monkeyMux;
      if (isEnd && _restored) {
        // The pending answer decides.
        _heardEnd = true;
        return;
      }
      _windowReloadGeneration += 1;
      _snapshotsDuringReload?.clear();
      _cancelRetryAfterEvent();
      final serverId = currentServerId(session, muxBackend, sessionName);
      if (isEnd) {
        _show(session, const [], sessionName, muxBackend, serverId: serverId);
        unawaited(disconnectEndedMonkeyMuxSession(session));
        return;
      }
      final currentWindows = windows;
      final nextWindows = currentWindows == null
          ? event.windows
          : applyTmuxWindowChangeEvent(currentWindows, event);
      if (_shows(nextWindows, sessionName, muxBackend, serverId: serverId)) {
        return;
      }
      _show(session, nextWindows, sessionName, muxBackend, serverId: serverId);
      return;
    }
    final currentWindows = windows;
    if (currentWindows == null) {
      _refreshTmuxWindows(
        session,
        sessionName,
        muxBackend: muxBackend,
        queryGeneration: queryGeneration,
      );
      return;
    }
    // A per-window snapshot cannot remove a closed window, so an in-flight
    // reload still decides membership; the snapshot is replayed onto it.
    _snapshotsDuringReload?.add(event as TmuxWindowSnapshotEvent);
    _cancelRetryAfterEvent();
    final nextWindows = applyTmuxWindowChangeEvent(currentWindows, event);
    // The other windows still come from the server that listed them.
    if (_shows(nextWindows, sessionName, muxBackend, serverId: serverId)) {
      return;
    }
    _show(session, nextWindows, sessionName, muxBackend, serverId: serverId);
  }

  Future<void> _refreshTmuxWindows(
    SshSession session,
    String sessionName, {
    required RemoteMuxBackend muxBackend,
    required int queryGeneration,
  }) async {
    if (!_isCurrentTmuxQuery(queryGeneration)) {
      return;
    }
    if (loadingWindows) {
      _pendingWindowReload = true;
      return;
    }
    loadingWindows = true;
    final reloadGeneration = ++_windowReloadGeneration;
    final snapshots = _snapshotsDuringReload = <TmuxWindowSnapshotEvent>[];
    final confirmsRestored = _restored || windowLookupFailed;
    try {
      final mux = serviceForBackend(muxBackend);
      final extraFlags = _flagsFor(muxBackend);
      // An older request or tmux's cache cannot confirm restored windows.
      final listed = await switch (mux) {
        TmuxService() when confirmsRestored || searchable => mux.freshWindows(
          session,
          sessionName,
          extraFlags: extraFlags,
        ),
        MonkeyMuxService() when confirmsRestored => mux.refreshWindows(
          session,
          sessionName,
          extraFlags: extraFlags,
        ),
        _ => mux.listWindows(session, sessionName, extraFlags: extraFlags),
      };
      if (!_isCurrentTmuxQuery(queryGeneration)) {
        return;
      }
      // A list event is newer, but only this answer confirms restored windows.
      if (reloadGeneration < _windowReloadGeneration && !confirmsRestored) {
        return;
      }
      // Until now an event could describe old windows from a cache. It could
      // also be news, so ask once more if this answer disagrees with it.
      if (confirmsRestored &&
          (snapshots.isNotEmpty ||
              reloadGeneration < _windowReloadGeneration) &&
          !listEquals(listed, this.windows)) {
        _pendingWindowReload = true;
      }
      final windows = confirmsRestored
          ? listed
          : snapshots.fold(listed, applyTmuxWindowChangeEvent);
      final serverId = currentServerId(session, muxBackend, sessionName);
      if (windows.isEmpty && muxBackend == RemoteMuxBackend.monkeyMux) {
        await _showEnded(session, sessionName, serverId: serverId);
        return;
      }
      if (windows.isEmpty) {
        _scheduleTmuxRetry();
      } else {
        _retryAttempt = 0;
        _tmuxRetryTimer?.cancel();
        _tmuxRetryTimer = null;
      }
      if (_shows(windows, sessionName, muxBackend, serverId: serverId)) return;
      _show(
        session,
        windows,
        sessionName,
        muxBackend,
        serverId: serverId,
        isListed: true,
      );
    } on Object {
      if (!_isCurrentTmuxQuery(queryGeneration)) {
        return;
      }
      final mux = serviceForBackend(muxBackend);
      if (_restored && mux is MonkeyMuxService) {
        final isMissing = await mux.isWorkspaceMissing(session, sessionName);
        if (!_isCurrentTmuxQuery(queryGeneration)) return;
        if (isMissing && _heardEnd) {
          await _showEnded(session, sessionName, serverId: null);
          return;
        }
        if (isMissing) _forgetRestored(session);
      }
      _scheduleTmuxRetry();
      _change(() {
        queried = true;
        _windowLookupFailed = searchable;
      });
    } finally {
      loadingWindows = false;
      if (identical(_snapshotsDuringReload, snapshots)) {
        _snapshotsDuringReload = null;
      }
      if (_pendingWindowReload && mounted) {
        _pendingWindowReload = false;
        unawaited(
          _isCurrentTmuxQuery(queryGeneration)
              ? _refreshTmuxWindows(
                  session,
                  sessionName,
                  muxBackend: muxBackend,
                  queryGeneration: queryGeneration,
                )
              : queryTmux(),
        );
      }
    }
  }

  /// Drops windows whose workspace is gone. No list said that it ended, so
  /// its server may only be restarting: stay connected and keep looking.
  void _forgetRestored(SshSession session) {
    _lastWindows[session] = null;
    _restored = false;
    windows = null;
    onWindowsChanged(null);
  }

  Future<void> _showEnded(
    SshSession session,
    String sessionName, {
    required String? serverId,
  }) {
    _tmuxRetryTimer?.cancel();
    _tmuxRetryTimer = null;
    _show(
      session,
      const [],
      sessionName,
      RemoteMuxBackend.monkeyMux,
      serverId: serverId,
      isListed: true,
    );
    return disconnectEndedMonkeyMuxSession(session);
  }

  /// Whether the terminal was already a plain shell when the last window was
  /// closed here. The shell outlives the workspace that it had left.
  bool keepsPlainShell = false;

  Future<void> disconnectEndedMonkeyMuxSession(SshSession session) async {
    final ended = sessionName;
    // Having no workspace is not a move: ending it detaches the terminal too.
    bool stillEnded() {
      final attached = session.remoteMuxSessionName?.trim() ?? '';
      return ended == null ||
          attached.isEmpty ||
          attached == ended &&
              session.remoteMuxBackend != RemoteMuxBackend.tmux;
    }

    if (_muxSessionEnding ||
        (keepsPlainShell && session.hasLeftMux) ||
        !stillEnded()) {
      return;
    }
    _muxSessionEnding = true;
    await sessionEndHolds.released(session.connectionId);
    // A move also gives this badge another workspace to follow.
    if (!stillEnded()) return;
    DiagnosticsLogService.instance.info(
      'tmux.ui',
      'monkeymux_badge_disconnect',
      fields: {'connectionId': session.connectionId},
    );
    _tmuxRetryTimer?.cancel();
    _tmuxRetryTimer = null;
    final subscription = _windowChangeSubscription;
    _windowChangeSubscription = null;
    await subscription?.cancel();
    await disconnect(session, stillEnded);
  }
}
