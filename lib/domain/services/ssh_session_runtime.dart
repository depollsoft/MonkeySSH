part of 'ssh_service.dart';

enum _WindowsShellKind { cmd, powershell, pwsh }

/// The shells of Windows hosts that refuse the environment variables of a
/// terminal, by endpoint. There a terminal starts its shell by name, and asking
/// the host for that name takes longer than starting it. An entry counts for
/// one host key and server version, and is gone when the app ends.
final _knownWindowsShells =
    <String, ({String server, _WindowsShellKind kind})>{};

/// The connections over which a host was asked for its shell.
final _askedForWindowsShell = Expando<bool>('asked-for-windows-shell');

/// What a terminal sends by itself: answers to queries, and focus reports.
final _terminalReport = RegExp(
  r'^\x1b(?:\[(?:[IO]$|[?>]|[\d;]+(?:[Rnt]|\$y))|[\]P_].)',
);

class _SshSessionRuntime {
  _SshSessionRuntime(this._session);

  final SshSession _session;

  static const _stdinCloseTimeout = Duration(milliseconds: 250);

  SSHSession? _shell;
  Future<SSHSession>? _shellOpening;
  Future<void>? _shellClosing;
  StreamController<String>? _shellStdoutController;
  StreamController<void>? _shellDoneController;
  StreamController<void>? _shellCommandCompletedController;
  StreamSubscription<String>? _shellStdoutSubscription;
  StreamSubscription<String>? _shellStderrSubscription;
  StreamSubscription<void>? _shellDoneSubscription;
  SSHPtyConfig _shellPty = const SSHPtyConfig();
  bool _shellHasPty = true;
  bool _returnToLoginShell = false;
  ({SSHSession shell, Stopwatch open})? _shellFromMemory;
  bool _typedIntoShell = false;

  /// The remembered shell that did not start, until the terminal is closed.
  SSHSession? _failedShell;
  bool _isReplacingShell = false;
  int _shellGeneration = 0;
  Future<void>? _shellReplacement;
  Future<void>? _completedShellDrain;
  void Function(String)? _runtimeTerminalOutputHandler;
  final List<int> _pendingReplacementInput = [];
  Timer? _previewRefreshTimer;
  DateTime? _lastPreviewRefreshAt;
  // A repaint held back because nobody can see the terminal.
  Timer? _pacedRepaintTimer;
  DateTime? _lastRepaintAt;
  static const _drainGrace = Duration(milliseconds: 100);
  bool _followsEngagement = false;
  Timer? _shellIoDiagnosticsTimer;
  Timer? _terminalOutputFlushTimer;
  Timer? _monkeyMuxReplayCoalesceTimer;
  Timer? _terminalParsePumpTimer;
  // Bytes of an unfinished synchronized-output transaction (DEC 2026 from the
  // application, MonkeyMux's private 9002 around server redraws) withheld from
  // the parser until the end marker arrives. See _processTerminalParseSlice.
  final _synchronizedOutputHold = SynchronizedOutputHoldBuffer();
  Timer? _synchronizedOutputWatchdog;
  bool _terminalParsingPaused = false;
  // Whether output was dropped since parsing was paused; reported on resume.
  bool _terminalOutputDroppedWhilePaused = false;
  Duration _terminalOutputFlushInterval = _defaultTerminalOutputFlushInterval;
  SSHSession? _pendingShellOutputShell;
  Terminal? _pendingShellOutputTerminal;
  final _pendingShellOutputs =
      Queue<({String stdoutData, String terminalData})>();
  int _pendingTerminalWriteChars = 0;
  int _shellStdoutChunkCount = 0;
  int _shellStdoutCharCount = 0;
  int _shellOutputChunkSequence = 0;
  int _shellStderrChunkCount = 0;
  int _shellStderrCharCount = 0;
  int _shellStdinWriteCount = 0;
  int _shellStdinCharCount = 0;
  // Parse pumps too quick to be logged on their own, and their worst slice.
  int _quickParsePumpCount = 0;
  int _quickParsePumpWorstSliceMicros = 0;
  int _windowTitleChangeCount = 0;
  TerminalWindowMetrics? _terminalWindowMetrics;
  String _terminalWindowQueryPendingInput = '';
  final _terminalTmuxPassthroughDecoder = TerminalTmuxPassthroughDecoder();
  String _terminalControlModeUpdatePendingInput = '';
  final _terminalOutputDecoder = TerminalXtermOutputDecoder();
  String _monkeyMuxReplayDetectionTail = '';
  DateTime? _monkeyMuxReplayCoalesceDeadline;
  final _terminalParseBacklog = Queue<String>();
  int _terminalParsePendingChars = 0;
  int _terminalParseOffset = 0;
  bool _shellStreamsPausedForBackpressure = false;
  bool _shellHadBackpressurePause = false;
  bool _drainingCompletedShell = false;
  Completer<void>? _shellStdoutDone;
  Completer<void>? _shellStderrDone;
  int? _lastPreviewBufferRevision;
  Terminal? _lastPreviewTerminal;
  static const int _terminalBackpressureHighWaterChars = 256 * 1024;
  static const int _terminalBackpressureLowWaterChars = 64 * 1024;
  // Wall-clock time of the last repaint notification emitted while draining the
  // parse backlog. Null when the backlog is idle, so the first slice of a new
  // burst repaints immediately; while a multi-frame drain is in progress,
  // repaints are throttled to _terminalParseDrainNotifyInterval so a heavy
  // switch replay does not schedule one image-heavy frame per parsed slice.
  int? _lastTerminalParseNotifyAtMs;
  bool _isCoalescingMonkeyMuxReplay = false;
  bool _terminalColorSchemeUpdatesMode = false;
  bool _terminalWin32InputMode = false;

  Terminal? _terminal;

  static const _defaultTerminalOutputFlushInterval = Duration(milliseconds: 8);
  static const _defaultMonkeyMuxReplayCoalesceQuietPeriod = Duration(
    milliseconds: 24,
  );
  Duration _monkeyMuxReplayCoalesceQuietPeriod =
      _defaultMonkeyMuxReplayCoalesceQuietPeriod;
  // The replay that follows a window switch is coalesced so it renders as one
  // batch instead of janky pieces. The quiet-period timer resets on every
  // chunk, and a large image/content replay arrives as a continuous stream of
  // sub-quiet-period chunks, so the debounce never settles until the whole
  // multi-MB replay finishes downloading — the window stays blank and the
  // switch appears to hang (this happens whether or not the window's agent is
  // active; the replay stream alone is enough). Cap the hold so the batch
  // always flushes promptly; the budgeted parse keeps the catch-up smooth and
  // any replay still streaming after the cap renders progressively.
  static const _defaultMonkeyMuxReplayCoalesceMaxHold = Duration(
    milliseconds: 64,
  );
  Duration _monkeyMuxReplayCoalesceMaxHold =
      _defaultMonkeyMuxReplayCoalesceMaxHold;
  static const _maxTerminalOutputFlushChars = 64 * 1024;
  // A window switch with lots of content/images replays hundreds of KB (or MB)
  // at once. Parsing it all synchronously — the adapt pass, the xterm parser,
  // and the control-query scan all walk the whole payload — blocks the UI
  // thread and hangs the app. So the parse pipeline runs on bounded slices and
  // stops once a frame-time budget is spent, resuming on the next event-loop
  // turn. This drains as fast as the device allows (more per frame on faster
  // builds) while keeping any single turn short enough to stay responsive.
  // Image decoding is already async, so it does not count against this budget.
  static const _maxTerminalParseSliceChars = 32 * 1024;
  static const _terminalParseFrameBudget = Duration(milliseconds: 8);
  static const _terminalParseContinuationDelay = Duration(milliseconds: 1);
  // While draining a multi-frame backlog (a large switch/reconnect replay),
  // repaint at most this often. The parser keeps advancing every event-loop
  // turn, but coalescing the repaints keeps the raster thread — which must
  // re-composite the image-heavy screen each frame — from being handed frames
  // faster than it can draw them (which queues frames and stalls the switch for
  // hundreds of ms). The final slice always repaints, so the settled screen is
  // never delayed by more than this interval.
  static const _terminalParseDrainNotifyInterval = Duration(milliseconds: 96);
  // A synchronized frame whose end marker has not arrived within this window
  // is applied as-is. Real transactions close within a few ms (they are one
  // application write split only by transport chunking), so this only fires
  // when the program died mid-frame or the transport stalled; painting the
  // partial frame then is better than freezing on the previous one.
  static const _synchronizedOutputHoldTimeout = Duration(milliseconds: 200);
  static const _monkeyMuxActiveWindowReplayMarker =
      '\x1b\\\x1b[?1000l\x1b[?1002l\x1b[?1003l';
  // SSH pty negotiation sets TERM but cannot advertise COLORTERM or terminal
  // app hints. POSIX remotes get a login-shell bootstrap; Windows remotes first
  // try SSH env requests and then shell-specific prefixes because OpenSSH
  // commonly rejects env requests unless AcceptEnv is configured. Keep TERM
  // itself unchanged: xterm-kitty terminfo is often absent on remote hosts,
  // while TERM_PROGRAM/KITTY_WINDOW_ID are enough for image capable CLIs to
  // choose Kitty graphics sequences. FORCE_HYPERLINK=1 makes OSC 8 capable CLIs
  // (Copilot, gh, ...) emit hyperlinks even though their capability probes don't
  // recognize this TERM/TERM_PROGRAM combination; MonkeySSH renders and opens
  // OSC 8 links, so advertising support is safe.
  static const _terminalCapabilityEnvironmentBase = {
    'COLORTERM': 'truecolor',
    'TERM_PROGRAM': 'kitty',
    'KITTY_WINDOW_ID': '1',
    'FORCE_HYPERLINK': '1',
  };
  Map<String, String> get _terminalCapabilityEnvironment => {
    ..._terminalCapabilityEnvironmentBase,
    'MONKEYSSH_SHELL_TOKEN': _session.shellLineageToken,
  };
  String get _trueColorLoginShellCommand {
    const login =
        r'if [ -n "$SHELL" ]; then exec "$SHELL" -l; else exec /bin/sh; fi';
    final directory = _session.loginDirectory;
    final script = directory == null
        ? login
        : 'unset CDPATH; cd ${shellEscapePosixPath(directory, guardLeadingDash: true)} || exit 1; $login';
    return 'exec env COLORTERM=truecolor TERM_PROGRAM=kitty KITTY_WINDOW_ID=1 '
        'FORCE_HYPERLINK=1 MONKEYSSH_SHELL_TOKEN=${_session.shellLineageToken} '
        '/bin/sh -lc ${shellEscapePosixArg(script)}';
  }

  static const _windowsShellDetectionTimeout = Duration(seconds: 2);

  /// A remembered shell that ends this soon may be gone from the host. Its exit
  /// code does not tell: OpenSSH for Windows reports 0 for a missing program.
  static const _windowsShellStartWindow = Duration(seconds: 5);
  static const _windowsShellDetectionCommand = r'''
$ErrorActionPreference='SilentlyContinue'
function __flNormalizeShellName([string]$value){
if(!$value){return ''}
$value=[System.IO.Path]::GetFileNameWithoutExtension($value).ToLowerInvariant()
while($value.StartsWith('-')){$value=$value.Substring(1)}
if($value -eq 'cmd' -or $value -eq 'powershell' -or $value -eq 'pwsh'){$value}else{''}
}
$__flDefault=''
try{$__flDefault=(Get-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -ErrorAction Stop).DefaultShell}catch{}
$__flResolved=__flNormalizeShellName $__flDefault
if(!$__flResolved){$__flResolved='cmd'}
[Console]::Out.Write($__flResolved)
''';

  /// UTF-8 decoder that tolerates malformed bytes by emitting U+FFFD instead
  /// of throwing a [FormatException]. The shell stream carries raw terminal
  /// bytes, including replay history from MonkeyMux that can be truncated at
  /// the byte cap mid-character, so a strict decoder would drop the entire
  /// chunk (and any redraw bytes inside it) when the chunk happens to start
  /// mid-sequence. See https://github.com/depollsoft/MonkeySSH/issues for
  /// the symptom where window switches lose composer borders until the next
  /// resize redraw.
  static const _shellStreamDecoder = Utf8Decoder(allowMalformed: true);

  SSHSession? get shell => _shell;

  bool get hasShell => _shell != null;

  // _shell is retained while output drains, including when the screen that
  // listened for its completion has already gone away.
  Object? _openShellId;

  ({Object id, SSHSession channel})? get resumableShell {
    final id = _openShellId;
    final channel = _shell;
    if (id == null || channel == null || _isReplacingShell) return null;
    return (id: id, channel: channel);
  }

  Terminal? get terminal => _terminal;

  bool get terminalColorSchemeUpdatesMode => _terminalColorSchemeUpdatesMode;

  bool get terminalWin32InputMode => _terminalWin32InputMode;

  TerminalWindowMetrics? get terminalWindowMetrics => _terminalWindowMetrics;

  Stream<String> get shellStdoutStream =>
      _shellStdoutController?.stream ?? const Stream.empty();

  Stream<void> get shellDoneStream =>
      _shellDoneController?.stream ?? const Stream.empty();

  Stream<void> get shellCommandCompletedStream =>
      _shellCommandCompletedController?.stream ?? const Stream.empty();

  void updateTerminalWindowMetrics({
    required int columns,
    required int rows,
    required int pixelWidth,
    required int pixelHeight,
  }) {
    _shellPty = SSHPtyConfig(
      width: columns,
      height: rows,
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight,
    );
    _terminalWindowMetrics = (
      columns: columns,
      rows: rows,
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight,
    );
  }

  Terminal getOrCreateTerminal({int maxLines = 10000}) {
    _terminal ??= Terminal(maxLines: maxLines);
    _terminal!
      ..onTitleChange = _session._handleWindowTitleChange
      ..onIconChange = _session._handleIconNameChange
      ..onFullReset = _session._handleTerminalFullReset
      ..canResizeFromHost = _session._canTerminalResizeFromHost
      ..externalDecModeState = _externalDecModeState
      ..kittyGraphicsEnabled = !_session.remoteIsWindows || !_shellHasPty
      ..kittyGraphicsTransmissionReplies =
          _session._kittyGraphicsTransmissionReplies;
    _session.terminalHyperlinkTracker.attach(_terminal!);
    _session.terminalCommandMarkTracker.attach(_terminal!);
    _terminal!.onPrivateOSC = _session._handlePrivateOsc;
    _refreshTerminalPreview();
    return _terminal!;
  }

  void writeToShell(String data) {
    final report = _terminalReport.hasMatch(data);
    if (!report) _typedIntoShell = true;
    final output = utf8.encode(_encodeForWin32InputModeIfNeeded(data));
    _recordShellIo(stdinChars: output.length);
    if (_isReplacingShell) {
      // Nobody waits for the answers to a shell that did not start.
      if (!report || _failedShell == null) {
        _pendingReplacementInput.addAll(output);
      }
      return;
    }
    final shell = _shell;
    if (shell == null) {
      throw StateError('No active shell');
    }
    shell.write(output);
  }

  void resizeShell(int width, int height, int pixelWidth, int pixelHeight) {
    updateTerminalWindowMetrics(
      columns: width,
      rows: height,
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight,
    );
    if (_isReplacingShell) {
      return;
    }
    final shell = _shell;
    if (shell == null) {
      throw StateError('No active shell');
    }
    if (!_shellHasPty) {
      return;
    }
    shell.resizeTerminal(width, height, pixelWidth, pixelHeight);
  }

  /// Encodes terminal input and OSC/DCS responses as win32-input-mode key
  /// events when the remote ConPTY has requested that mode, so both survive
  /// conhost's input-side parser and reach the foreground app.
  String _encodeForWin32InputModeIfNeeded(String data) {
    if (!_terminalWin32InputMode) {
      return data;
    }
    return encodeTerminalResponsesForWin32InputMode(
      encodeTerminalInputForWin32InputMode(data),
    );
  }

  Future<SSHSession> getShell({
    SSHPtyConfig? pty,
    bool requestPty = true,
    bool forceNew = false,
    String? command,
    bool returnToLoginShell = false,
  }) async {
    final shellReplacement = _shellReplacement;
    if (shellReplacement != null) {
      await shellReplacement;
    }
    // The screen may have stopped listening before this channel ended.
    // Let its final output reach the old terminal before detaching the pipes.
    final drain = _completedShellDrain;
    if (drain != null) await drain;
    if (forceNew) {
      await closeShell();
    } else {
      final closing = _shellClosing;
      if (closing != null) await closing;
    }
    final opening = _shellOpening ??= _getOrOpenShell(
      pty: pty,
      requestPty: requestPty,
      command: command,
      returnToLoginShell: returnToLoginShell,
    );
    try {
      return await opening;
    } finally {
      // A cancelled older negotiation must not clear a replacement's future.
      if (identical(_shellOpening, opening)) _shellOpening = null;
    }
  }

  Future<SSHSession> _getOrOpenShell({
    required bool requestPty,
    required bool returnToLoginShell,
    SSHPtyConfig? pty,
    String? command,
  }) async {
    if (_shell == null) {
      final generation = _shellGeneration;
      _isReplacingShell = true;
      final shellPty = pty ?? const SSHPtyConfig();
      final commandKind = command == null
          ? 'interactive_shell'
          : _diagnosticSshCommandKind(command);
      DiagnosticsLogService.instance.info(
        'ssh.shell',
        'open_start',
        fields: {
          'connectionId': _session.connectionId,
          'hostId': _session.hostId,
          'requestedPty': requestPty,
          'hasCommand': command != null,
          'commandKind': commandKind,
        },
      );
      SSHSession? openedShell;
      try {
        openedShell = await _openShell(
          pty: requestPty ? shellPty : null,
          command: command,
        );
        // Closing or replacing the shell while channel negotiation is pending
        // invalidates this result. Never install it over a newer shell.
        if (generation != _shellGeneration || _session._isClosing) {
          throw StateError('Shell opening was cancelled');
        }
        _shellPty = shellPty;
        _shellHasPty = requestPty;
        _syncKittyGraphicsAvailability();
        // Seed terminal metrics regardless of requestPty so no-PTY channels
        // (such as Windows MonkeyMux attaches) still answer early CSI 14 t /
        // CSI 16 t queries before the first resize callback arrives.
        if (_terminalWindowMetrics == null &&
            shellPty.width > 0 &&
            shellPty.height > 0 &&
            shellPty.pixelWidth > 0 &&
            shellPty.pixelHeight > 0) {
          _terminalWindowMetrics = (
            columns: shellPty.width,
            rows: shellPty.height,
            pixelWidth: shellPty.pixelWidth,
            pixelHeight: shellPty.pixelHeight,
          );
        }
        if (requestPty) {
          final latest = _terminalWindowMetrics;
          final ptyMatchesLatest =
              latest == null ||
              (latest.columns == shellPty.width &&
                  latest.rows == shellPty.height &&
                  latest.pixelWidth == shellPty.pixelWidth &&
                  latest.pixelHeight == shellPty.pixelHeight);
          if (!ptyMatchesLatest) {
            _applyLatestTerminalWindowMetrics(openedShell);
          }
        }
        _shell = openedShell;
        _returnToLoginShell = command != null && returnToLoginShell;
        _shellGeneration += 1;
        DiagnosticsLogService.instance.info(
          'ssh.shell',
          'open_success',
          fields: {
            'connectionId': _session.connectionId,
            'hasCommand': command != null,
            'commandKind': commandKind,
          },
        );
      } on Object catch (error) {
        if (openedShell != null) {
          _closeShellBestEffort(openedShell, immediately: true);
        }
        if (generation == _shellGeneration) {
          _isReplacingShell = false;
          _pendingReplacementInput.clear();
        }
        DiagnosticsLogService.instance.error(
          'ssh.shell',
          'open_failed',
          fields: {
            'connectionId': _session.connectionId,
            'errorType': error.runtimeType,
            'hasCommand': command != null,
            'commandKind': commandKind,
          },
        );
        _session._reportConnectionHealthFailureIfClosed(
          error,
          operation: 'shell',
        );
        rethrow;
      }
    } else {
      DiagnosticsLogService.instance.debug(
        'ssh.shell',
        'reuse_existing',
        fields: {'connectionId': _session.connectionId},
      );
    }
    _ensureShellStreamPipes();
    final shell = _shell!;
    if (_isReplacingShell) {
      _finishShellTransition(shell);
    }
    return shell;
  }

  Future<SSHSession> _openShell({SSHPtyConfig? pty, String? command}) async {
    if (command != null) {
      final markedCommand = _session.remoteIsWindows
          ? command
          : 'env MONKEYSSH_SHELL_TOKEN=${_session.shellLineageToken} '
                '/bin/sh -c '
                '${shellEscapePosixArg(r'if [ -n "$SHELL" ]; then exec "$SHELL" -c "$1"; else exec /bin/sh -c "$1"; fi')} '
                'sh ${shellEscapePosixArg(command)}';
      return _session.client.execute(markedCommand, pty: pty);
    }

    final ptyConfig = pty ?? const SSHPtyConfig();
    if (_session.remoteIsWindows) {
      return _openWindowsCapabilityShell(ptyConfig);
    }

    try {
      return await _session.client.execute(
        _trueColorLoginShellCommand,
        pty: ptyConfig,
      );
    } on SSHChannelRequestError {
      // Falling back to a default shell would silently lose the project path.
      if (_session.loginDirectory != null) rethrow;
      DiagnosticsLogService.instance.warning(
        'ssh.shell',
        'truecolor_bootstrap_rejected',
        fields: {
          'connectionId': _session.connectionId,
          'hostId': _session.hostId,
        },
      );
      return _session.client.shell(pty: ptyConfig);
    }
  }

  Future<SSHSession> _openWindowsCapabilityShell(SSHPtyConfig ptyConfig) async {
    final known = _knownWindowsShells[_windowsShellKey];
    if (known != null &&
        known.server == _windowsServer &&
        _failedShell == null) {
      // Input may already wait for this shell.
      _typedIntoShell = _pendingReplacementInput.isNotEmpty;
      final generation = _shellGeneration;
      try {
        final shell = await _session.client.execute(
          _windowsShellCommand(known.kind),
          pty: ptyConfig,
        );
        // The terminal may have been closed meanwhile, and opened again.
        if (generation == _shellGeneration) {
          _shellFromMemory = (shell: shell, open: clock.stopwatch()..start());
        }
        DiagnosticsLogService.instance.info(
          'ssh.shell',
          'windows_known_shell',
          fields: {
            'connectionId': _session.connectionId,
            'hostId': _session.hostId,
            'shellKind': known.kind.name,
          },
        );
        unawaited(_checkKnownWindowsShell());
        return shell;
      } on SSHChannelRequestError {
        _forgetWindowsShell();
      }
    }
    if (_session.loginDirectory != null) {
      final kind = await _detectWindowsShellKind();
      return _session.client.execute(
        _windowsShellCommand(kind ?? _WindowsShellKind.cmd),
        pty: ptyConfig,
      );
    }
    try {
      // Keep this probe unpipelined so OpenSSH refusing `AcceptEnv` still
      // throws SSHChannelRequestError and falls back to the shell-prefixed path.
      final shell = await SSHClient.withoutChannelRequestPipelining(
        _session.client,
        () => _session.client.shell(
          pty: ptyConfig,
          environment: _terminalCapabilityEnvironment,
        ),
      );
      DiagnosticsLogService.instance.info(
        'ssh.shell',
        'windows_env_shell',
        fields: {
          'connectionId': _session.connectionId,
          'hostId': _session.hostId,
        },
      );
      return shell;
    } on SSHChannelRequestError {
      DiagnosticsLogService.instance.warning(
        'ssh.shell',
        'windows_env_rejected',
        fields: {
          'connectionId': _session.connectionId,
          'hostId': _session.hostId,
        },
      );
    }

    final detected = await _detectWindowsShellKind();
    final shellKind = detected ?? _WindowsShellKind.cmd;
    final command = _windowsShellCommand(shellKind);
    try {
      final shell = await _session.client.execute(command, pty: ptyConfig);
      if (detected != null) _rememberWindowsShell(detected);
      DiagnosticsLogService.instance.info(
        'ssh.shell',
        'windows_prefixed_shell',
        fields: {
          'connectionId': _session.connectionId,
          'hostId': _session.hostId,
          'shellKind': shellKind.name,
        },
      );
      return shell;
    } on SSHChannelRequestError {
      DiagnosticsLogService.instance.warning(
        'ssh.shell',
        'windows_prefixed_shell_rejected',
        fields: {
          'connectionId': _session.connectionId,
          'hostId': _session.hostId,
          'shellKind': shellKind.name,
        },
      );
      return _session.client.shell(pty: ptyConfig);
    }
  }

  String get _windowsShellKey => _sshEndpointKey(_session.config);

  /// The server that [_knownWindowsShells] knows a shell of, or null for a
  /// connection without a verified host key.
  String? get _windowsServer {
    final hostKey = _session.hostKeyFingerprint;
    return hostKey == null
        ? null
        : '$hostKey ${_session.remoteSoftwareVersion}';
  }

  void _rememberWindowsShell(_WindowsShellKind kind) {
    _askedForWindowsShell[_session.client] = true;
    final server = _windowsServer;
    if (server == null) return;
    _knownWindowsShells[_windowsShellKey] = (server: server, kind: kind);
  }

  void _forgetWindowsShell() {
    _knownWindowsShells.remove(_windowsShellKey);
    DiagnosticsLogService.instance.warning(
      'ssh.shell',
      'windows_known_shell_failed',
      fields: {
        'connectionId': _session.connectionId,
        'hostId': _session.hostId,
      },
    );
  }

  /// Asks the host for its shell while a remembered one is already in use, once
  /// per connection. The answer counts from the next terminal on.
  Future<void> _checkKnownWindowsShell() async {
    if (_askedForWindowsShell[_session.client] ?? false) return;
    _askedForWindowsShell[_session.client] = true;
    final known = _knownWindowsShells[_windowsShellKey];
    try {
      final kind = await _session.runQueuedExec(
        _detectWindowsShellKind,
        priority: SshExecPriority.low,
      );
      // A shell that failed meanwhile was asked for anew.
      if (kind != null && _knownWindowsShells[_windowsShellKey] == known) {
        _rememberWindowsShell(kind);
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'ssh.shell',
        'windows_shell_check_failed',
        fields: {
          'connectionId': _session.connectionId,
          'errorType': error.runtimeType,
        },
      );
    }
  }

  /// Whether [shell] was started from memory and ended before anyone used it,
  /// for example because it was removed from the host. The next terminal then
  /// asks the host again, also when something was typed and nobody can tell why
  /// the shell ended.
  bool _failedFromMemory(SSHSession shell) {
    final started = _shellFromMemory;
    if (started == null || !identical(started.shell, shell)) return false;
    _shellFromMemory = null;
    if (started.open.elapsed > _windowsShellStartWindow ||
        _session.isTransportClosed) {
      return false;
    }
    _forgetWindowsShell();
    if (_typedIntoShell) return false;
    _failedShell = shell;
    return true;
  }

  /// Types a startup command into [shell]. If that is a remembered shell that
  /// did not start, the command goes to the one that takes its place.
  void typeStartupCommand(SSHSession shell, String text) {
    _typedIntoShell = true;
    final input = utf8.encode(text);
    if (!identical(shell, _failedShell)) {
      shell.write(input);
      return;
    }
    unawaited(
      (_shellReplacement ?? Future<void>.value()).then((_) {
        if (identical(shell, _failedShell) && !identical(shell, _shell)) {
          _shell?.write(input);
        }
      }),
    );
  }

  /// The default shell of the host, or null when it does not say.
  Future<_WindowsShellKind?> _detectWindowsShellKind() async {
    final command = buildWindowsPowerShellCommand(
      _windowsShellDetectionCommand,
    );
    SSHSession? detectionSession;
    var finished = false;
    try {
      detectionSession = await openSshExec(
        _session.client.execute(command),
        _windowsShellDetectionTimeout,
      );
      final output = await _shellStreamDecoder
          .bind(detectionSession.stdout)
          .join()
          .timeout(_windowsShellDetectionTimeout);
      finished = true;
      return _parseWindowsShellKind(output);
    } on SSHChannelRequestError {
      DiagnosticsLogService.instance.warning(
        'ssh.shell',
        'windows_shell_detection_rejected',
        fields: {
          'connectionId': _session.connectionId,
          'hostId': _session.hostId,
        },
      );
      return null;
    } on TimeoutException {
      DiagnosticsLogService.instance.warning(
        'ssh.shell',
        'windows_shell_detection_timed_out',
        fields: {
          'connectionId': _session.connectionId,
          'hostId': _session.hostId,
        },
      );
      return null;
    } finally {
      final sessionToClose = detectionSession;
      if (sessionToClose != null) {
        if (finished) {
          sessionToClose.close();
        } else {
          unawaited(
            closeAbandonedSshExec(
              sessionToClose,
              grace: Duration.zero,
            ).then<void>(
              (_) {},
              onError: (Object _, StackTrace _) {
                try {
                  sessionToClose.close();
                } on Object {
                  // Best-effort teardown on synthetic mocks or closed peers.
                }
              },
            ),
          );
        }
      }
    }
  }

  _WindowsShellKind? _parseWindowsShellKind(String output) =>
      _WindowsShellKind.values.asNameMap()[output.trim().toLowerCase()];

  /// Starts a [shellKind] shell with the environment of a terminal, in the
  /// session's login directory if it has one.
  String _windowsShellCommand(_WindowsShellKind shellKind) {
    if (_session.loginDirectory case final directory?) {
      final shell = switch (shellKind) {
        _WindowsShellKind.cmd => 'cmd.exe /d',
        _WindowsShellKind.powershell => 'powershell.exe -NoLogo',
        _WindowsShellKind.pwsh => 'pwsh.exe -NoLogo',
      };
      final path =
          directory == '~' ||
              directory.startsWith('~/') ||
              directory.startsWith(r'~\')
          ? '(\$HOME + ${powerShellSingleQuote(directory.substring(1))})'
          : powerShellSingleQuote(directory);
      return buildWindowsPowerShellCommand(
        [
          _windowsCapabilityEnvironmentScript,
          'Set-Location -LiteralPath $path -ErrorAction Stop',
          r'[Environment]::CurrentDirectory = $PWD.ProviderPath',
          '& $shell',
        ].join(';'),
      );
    }
    switch (shellKind) {
      case _WindowsShellKind.cmd:
        return 'cmd.exe /d /k "set COLORTERM=truecolor&& '
            'set TERM_PROGRAM=kitty&& '
            'set KITTY_WINDOW_ID=1&& '
            'set FORCE_HYPERLINK=1&& '
            'set MONKEYSSH_SHELL_TOKEN=${_session.shellLineageToken}"';
      case _WindowsShellKind.powershell:
        return _windowsPowerShellCapabilityShellCommand('powershell.exe');
      case _WindowsShellKind.pwsh:
        return _windowsPowerShellCapabilityShellCommand('pwsh.exe');
    }
  }

  String get _windowsCapabilityEnvironmentScript =>
      _terminalCapabilityEnvironment.entries
          .map(
            (entry) =>
                '\$env:${entry.key}=${powerShellSingleQuote(entry.value)}',
          )
          .join(';');

  String _windowsPowerShellCapabilityShellCommand(String executable) {
    final script = _windowsCapabilityEnvironmentScript;
    return '$executable -NoLogo -NoExit '
        '-EncodedCommand ${encodePowerShellCommand(script)}';
  }

  /// Close only the interactive shell channel while keeping the SSH client.
  ///
  /// Pass [resetTerminal] as `false` when retiring an ended channel in place
  /// so a screen that already captured [terminal] stays bound to the same
  /// instance when the replacement channel opens.
  Future<void> closeShell({
    bool waitForStreams = true,
    bool resetTerminal = true,
  }) => _shellClosing ??=
      _closeShell(
        waitForStreams: waitForStreams,
        resetTerminal: resetTerminal,
      ).whenComplete(() {
        _shellClosing = null;
      });

  Future<void> _closeShell({
    required bool waitForStreams,
    required bool resetTerminal,
  }) async {
    _openShellId = null;
    _completedShellDrain = null;
    _shellGeneration += 1;
    _shellOpening = null;
    _returnToLoginShell = false;
    _isReplacingShell = false;
    _pendingReplacementInput.clear();
    _flushPendingShellOutput(drainAll: true);
    _drainTerminalParseBacklogNow();
    _terminalParsePumpTimer?.cancel();
    _terminalParsePumpTimer = null;
    _flushShellIoDiagnostics();
    _shellIoDiagnosticsTimer?.cancel();
    _shellIoDiagnosticsTimer = null;
    DiagnosticsLogService.instance.info(
      'ssh.shell',
      'close_start',
      fields: {
        'connectionId': _session.connectionId,
        'hadShell': _shell != null,
      },
    );
    _previewRefreshTimer?.cancel();
    _previewRefreshTimer = null;
    _pacedRepaintTimer?.cancel();
    _pacedRepaintTimer = null;
    _stopFollowingEngagement();
    if (waitForStreams) {
      await _shellStdoutSubscription?.cancel();
      await _shellStderrSubscription?.cancel();
      await _shellDoneSubscription?.cancel();
    } else {
      unawaited(_shellStdoutSubscription?.cancel());
      unawaited(_shellStderrSubscription?.cancel());
      unawaited(_shellDoneSubscription?.cancel());
    }
    _shellStdoutSubscription = null;
    _shellStderrSubscription = null;
    _shellDoneSubscription = null;
    _shellStreamsPausedForBackpressure = false;
    _shellHadBackpressurePause = false;
    _drainingCompletedShell = false;
    _completeShellStream(_shellStdoutDone);
    _completeShellStream(_shellStderrDone);
    _shellStdoutDone = null;
    _shellStderrDone = null;

    if (waitForStreams) {
      await _shellStdoutController?.close();
      await _shellDoneController?.close();
      await _shellCommandCompletedController?.close();
    } else {
      unawaited(_shellStdoutController?.close());
      unawaited(_shellDoneController?.close());
      unawaited(_shellCommandCompletedController?.close());
    }
    _shellStdoutController = null;
    _shellDoneController = null;
    _shellCommandCompletedController = null;

    final shell = _shell;
    if (shell != null) {
      try {
        await shell.stdin.close().timeout(_stdinCloseTimeout);
      } on TimeoutException {
        DiagnosticsLogService.instance.warning(
          'ssh.shell',
          'stdin_close_timed_out',
          fields: {'connectionId': _session.connectionId},
        );
      } on Object catch (error) {
        DiagnosticsLogService.instance.warning(
          'ssh.shell',
          'stdin_close_failed',
          fields: {
            'connectionId': _session.connectionId,
            'errorType': error.runtimeType,
          },
        );
      }
      _closeShellBestEffort(shell);
    }
    _shell = null;
    _failedShell = null;
    _shellPty = const SSHPtyConfig();
    _shellHasPty = true;
    _syncKittyGraphicsAvailability();
    final terminal = _terminal;
    if (terminal != null &&
        identical(terminal.onOutput, _runtimeTerminalOutputHandler)) {
      terminal.onOutput = null;
    }
    _runtimeTerminalOutputHandler = null;
    _resetShellChannelState();
    if (resetTerminal) {
      _terminalWindowMetrics = null;
      _terminal = null;
    }
    DiagnosticsLogService.instance.info(
      'ssh.shell',
      'close_complete',
      fields: {'connectionId': _session.connectionId},
    );
  }

  /// Closes [shell] without waiting. A shell nobody consumed is destroyed
  /// [immediately]; others get a bounded graceful close first.
  void _closeShellBestEffort(SSHSession shell, {bool immediately = false}) {
    void logFailure(Object error) {
      DiagnosticsLogService.instance.warning(
        'ssh.shell',
        'close_failed',
        fields: {
          'connectionId': _session.connectionId,
          'errorType': error.runtimeType,
        },
      );
    }

    runZonedGuarded(
      () => closeAbandonedSshExec(
        shell,
        grace: immediately ? Duration.zero : abandonedSshExecCloseGrace,
      ),
      (error, _) => logFailure(error),
    );
  }

  void _ensureShellStreamPipes() {
    final shell = _shell;
    if (shell == null || _shellStdoutSubscription != null) {
      return;
    }

    final terminal = getOrCreateTerminal();
    _shellStdoutController ??= StreamController<String>.broadcast();
    _shellDoneController ??= StreamController<void>.broadcast();
    _shellCommandCompletedController ??= StreamController<void>.broadcast();
    _attachShellStreamPipes(shell, terminal);
    _refreshTerminalPreview();
  }

  void _attachShellStreamPipes(SSHSession shell, Terminal terminal) {
    _openShellId = Object();
    _shellHadBackpressurePause = false;
    _drainingCompletedShell = false;
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();
    _shellStdoutDone = stdoutDone;
    _shellStderrDone = stderrDone;
    _shellStdoutSubscription = shell.stdout
        .cast<List<int>>()
        .transform(_shellStreamDecoder)
        .listen(
          (data) {
            _recordShellIo(stdoutChars: data.length);
            _shellOutputChunkSequence += 1;
            final terminalData = _terminalTmuxPassthroughDecoder.add(data);
            if (identical(_shell, shell) &&
                (terminalData.isNotEmpty || data.isNotEmpty)) {
              _enqueueShellOutput(
                shell: shell,
                terminal: terminal,
                terminalData: terminalData,
                stdoutData: data,
              );
              if (_shouldFlushShellOutputImmediately(terminalData)) {
                _flushPendingShellOutput(drainAll: true);
              }
            }
          },
          onDone: () => _completeShellStream(stdoutDone),
          onError: (Object error, StackTrace stackTrace) {
            _completeShellStream(stdoutDone);
            _flushPendingShellOutput(drainAll: true);
            DiagnosticsLogService.instance.error(
              'ssh.shell',
              'stdout_error',
              fields: {
                'connectionId': _session.connectionId,
                'errorType': error.runtimeType,
              },
            );
            _session._reportConnectionHealthFailureIfClosed(
              error,
              operation: 'shell_stdout',
            );
            final stdoutController = _shellStdoutController;
            if (identical(_shell, shell) &&
                stdoutController != null &&
                !stdoutController.isClosed) {
              stdoutController.addError(error, stackTrace);
            }
          },
        );
    _shellStderrSubscription = shell.stderr
        .cast<List<int>>()
        .transform(_shellStreamDecoder)
        .listen(
          (data) {
            _recordShellIo(stderrChars: data.length);
            if (identical(_shell, shell) && data.isNotEmpty) {
              _enqueueShellOutput(
                shell: shell,
                terminal: terminal,
                terminalData: data,
              );
            }
          },
          onDone: () => _completeShellStream(stderrDone),
          onError: (Object error, StackTrace _) {
            _completeShellStream(stderrDone);
            _flushPendingShellOutput(drainAll: true);
            DiagnosticsLogService.instance.error(
              'ssh.shell',
              'stderr_error',
              fields: {
                'connectionId': _session.connectionId,
                'errorType': error.runtimeType,
              },
            );
            _session._reportConnectionHealthFailureIfClosed(
              error,
              operation: 'shell_stderr',
            );
          },
        );
    _shellDoneSubscription = shell.done.asStream().listen(
      (_) {
        final isCurrentShell = identical(_shell, shell);
        if (isCurrentShell) _openShellId = null;
        final failedToStart = isCurrentShell && _failedFromMemory(shell);
        final returnToLoginShell =
            failedToStart || (isCurrentShell && _returnToLoginShell);
        if (isCurrentShell) {
          _drainingCompletedShell = true;
          _syncShellOutputBackpressure();
        }
        if (returnToLoginShell) {
          _withoutTerminalReplies(
            () => _flushPendingShellOutput(drainAll: true),
          );
        } else {
          _flushPendingShellOutput(drainAll: true);
        }
        DiagnosticsLogService.instance.info(
          'ssh.shell',
          'done',
          fields: {
            'connectionId': _session.connectionId,
            'returnToLoginShell': returnToLoginShell,
          },
        );
        if (returnToLoginShell) {
          _returnToLoginShell = false;
          _isReplacingShell = true;
          final replacement = _replaceCompletedCommandWithLoginShell(
            shell,
            failedToStart: failedToStart,
          );
          _shellReplacement = replacement;
          unawaited(
            replacement.whenComplete(() {
              if (identical(_shellReplacement, replacement)) {
                _shellReplacement = null;
              }
            }),
          );
          return;
        }
        if (isCurrentShell) {
          _retireCompletedShell(shell);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        DiagnosticsLogService.instance.error(
          'ssh.shell',
          'done_error',
          fields: {
            'connectionId': _session.connectionId,
            'errorType': error.runtimeType,
          },
        );
        _session._reportConnectionHealthFailureIfClosed(
          error,
          operation: 'shell_done',
        );
        if (identical(_shell, shell)) {
          _openShellId = null;
          _drainingCompletedShell = true;
          _syncShellOutputBackpressure();
          _retireCompletedShell(shell, error: error, stackTrace: stackTrace);
        }
      },
    );

    final previousRuntimeHandler = _runtimeTerminalOutputHandler;
    void handleTerminalOutput(String data) {
      writeToShell(data);
    }

    _runtimeTerminalOutputHandler = handleTerminalOutput;
    if (terminal.onOutput == null ||
        identical(terminal.onOutput, previousRuntimeHandler)) {
      terminal.onOutput = handleTerminalOutput;
    }
  }

  /// Runs [parse] over the last output of a command that has ended, with the
  /// terminal's replies switched off. Nothing is left to read them, and
  /// whichever handler owns the terminal would pass them on to the login
  /// shell that replaces the command, even later: the screen's Enter pacer
  /// queues them behind an Enter it is holding.
  void _withoutTerminalReplies(void Function() parse) {
    final terminal = _terminal;
    if (terminal == null) {
      parse();
      return;
    }
    final onOutput = terminal.onOutput;
    terminal.onOutput = null;
    try {
      parse();
    } finally {
      terminal.onOutput ??= onOutput;
    }
  }

  Future<void> _replaceCompletedCommandWithLoginShell(
    SSHSession completedShell, {
    required bool failedToStart,
  }) async {
    final generation = _shellGeneration;
    DiagnosticsLogService.instance.info(
      'ssh.shell',
      'return_to_login_start',
      fields: {'connectionId': _session.connectionId},
    );
    // If backpressure paused stdout/stderr at any point on this shell, resume
    // them and wait briefly for stream EOF so buffered events still queued for
    // asynchronous delivery are not lost before replacing the shell.
    _drainingCompletedShell = true;
    _syncShellOutputBackpressure();
    if (_hasPendingBackpressureStreamEof()) {
      await _awaitShellStreamsEofAfterBackpressure();
      if (generation != _shellGeneration ||
          !identical(_shell, completedShell)) {
        return;
      }
    }
    _withoutTerminalReplies(() {
      _flushPendingShellOutput(drainAll: true);
      _drainTerminalParseBacklogNow();
    });
    // The session answers some queries itself, past the terminal; those
    // replies are waiting here for the login shell. The modes the command left
    // on have no owner either: the screen drops focus on this transition, and
    // with focus reporting still on the shell would read `^[[O`.
    if (!failedToStart) _pendingReplacementInput.clear();
    _terminal?.resetForNextProgram();
    if (failedToStart) _terminal?.write('\x1b[2J\x1b[H');
    _resetShellChannelState();
    final completedController = _shellCommandCompletedController;
    if (completedController != null && !completedController.isClosed) {
      completedController.add(null);
    }

    final stdoutSubscription = _shellStdoutSubscription;
    final stderrSubscription = _shellStderrSubscription;
    _shellStdoutSubscription = null;
    _shellStderrSubscription = null;
    _shellDoneSubscription = null;
    _shellStreamsPausedForBackpressure = false;
    _shellHadBackpressurePause = false;
    _drainingCompletedShell = false;
    _completeShellStream(_shellStdoutDone);
    _completeShellStream(_shellStderrDone);
    _shellStdoutDone = null;
    _shellStderrDone = null;
    await stdoutSubscription?.cancel();
    await stderrSubscription?.cancel();

    SSHSession? loginShell;
    try {
      loginShell = await _openShell(pty: _shellPty);
      _shellHasPty = true;
      _syncKittyGraphicsAvailability();
      _applyLatestTerminalWindowMetrics(loginShell);
    } on Object catch (error) {
      if (loginShell != null) {
        _closeShellBestEffort(loginShell, immediately: true);
      }

      if (generation != _shellGeneration ||
          !identical(_shell, completedShell)) {
        return;
      }
      DiagnosticsLogService.instance.error(
        'ssh.shell',
        'return_to_login_failed',
        fields: {
          'connectionId': _session.connectionId,
          'errorType': error.runtimeType,
        },
      );
      _session._reportConnectionHealthFailureIfClosed(
        error,
        operation: 'shell_return_to_login',
      );
      _isReplacingShell = false;
      _pendingReplacementInput.clear();
      _retireCompletedShell(completedShell);
      return;
    }
    final replacementShell = loginShell;

    if (generation != _shellGeneration || !identical(_shell, completedShell)) {
      _closeShellBestEffort(replacementShell, immediately: true);
      return;
    }

    _shell = replacementShell;
    _attachShellStreamPipes(replacementShell, getOrCreateTerminal());
    _finishShellTransition(replacementShell);
    _closeShellBestEffort(completedShell);
    _refreshTerminalPreview();
    DiagnosticsLogService.instance.info(
      'ssh.shell',
      'return_to_login_success',
      fields: {'connectionId': _session.connectionId},
    );
  }

  void _syncKittyGraphicsAvailability() {
    final terminal = _terminal;
    if (terminal == null) {
      return;
    }
    terminal
      ..kittyGraphicsEnabled = !_session.remoteIsWindows || !_shellHasPty
      ..kittyGraphicsTransmissionReplies =
          _session._kittyGraphicsTransmissionReplies;
  }

  void _finishShellTransition(SSHSession shell) {
    _isReplacingShell = false;
    if (_pendingReplacementInput.isEmpty) {
      return;
    }
    final pendingInput = Uint8List.fromList(_pendingReplacementInput);
    _pendingReplacementInput.clear();
    shell.write(pendingInput);
  }

  void _applyLatestTerminalWindowMetrics(SSHSession shell) {
    final metrics = _terminalWindowMetrics;
    if (metrics == null) {
      return;
    }
    shell.resizeTerminal(
      metrics.columns,
      metrics.rows,
      metrics.pixelWidth,
      metrics.pixelHeight,
    );
  }

  void _resetShellChannelState() {
    _clearPendingShellOutput();
    _session._resetShellRuntimeMetadata();
    // Replies the closed channel's program still waits for must not reach
    // whatever shell comes next.
    _session.kittyClipboard.abandonChannel();
    _terminalWindowQueryPendingInput = '';
    _terminalTmuxPassthroughDecoder.reset();
    _terminalControlModeUpdatePendingInput = '';
    _terminalColorSchemeUpdatesMode = false;
    _terminalWin32InputMode = false;
  }

  void _emitShellDone(SSHSession shell) {
    final doneController = _shellDoneController;
    if (!identical(_shell, shell) ||
        doneController == null ||
        doneController.isClosed) {
      return;
    }
    doneController.add(null);
  }

  /// Monotonic count of shell output chunks received from the remote.
  ///
  /// Callers use it as evidence that the remote actually sent something, so a
  /// repaint can be demanded only when one demonstrably never arrived.
  int get shellOutputChunkSequence => _shellOutputChunkSequence;

  void _recordShellIo({
    int stdoutChars = 0,
    int stderrChars = 0,
    int stdinChars = 0,
  }) {
    if (!DiagnosticsLogService.instance.enabled) {
      return;
    }
    if (stdoutChars > 0) {
      _shellStdoutChunkCount += 1;
      _shellStdoutCharCount += stdoutChars;
    }
    if (stderrChars > 0) {
      _shellStderrChunkCount += 1;
      _shellStderrCharCount += stderrChars;
    }
    if (stdinChars > 0) {
      _shellStdinWriteCount += 1;
      _shellStdinCharCount += stdinChars;
    }
    if (!(_shellIoDiagnosticsTimer?.isActive ?? false)) {
      _shellIoDiagnosticsTimer = Timer(
        SshSession._shellIoDiagnosticsInterval,
        _flushShellIoDiagnostics,
      );
    }
  }

  /// Counts a title change for the next summary. An agent animates its title
  /// many times a second, too often for an entry each.
  void _recordWindowTitleChange() {
    if (DiagnosticsLogService.instance.enabled) _windowTitleChangeCount += 1;
  }

  void _flushShellIoDiagnostics() {
    _shellIoDiagnosticsTimer?.cancel();
    _shellIoDiagnosticsTimer = null;
    if (_shellStdoutChunkCount == 0 &&
        _shellStderrChunkCount == 0 &&
        _shellStdinWriteCount == 0 &&
        _quickParsePumpCount == 0 &&
        _windowTitleChangeCount == 0) {
      return;
    }
    DiagnosticsLogService.instance.debug(
      'ssh.shell',
      'io_summary',
      fields: {
        'connectionId': _session.connectionId,
        'stdoutChunks': _shellStdoutChunkCount,
        'stdoutChars': _shellStdoutCharCount,
        'stderrChunks': _shellStderrChunkCount,
        'stderrChars': _shellStderrCharCount,
        'stdinWrites': _shellStdinWriteCount,
        'stdinChars': _shellStdinCharCount,
        'parsePumps': _quickParsePumpCount,
        'worstSliceMs': (_quickParsePumpWorstSliceMicros / 1000).round(),
        'titleChanges': _windowTitleChangeCount,
      },
    );
    _shellStdoutChunkCount = 0;
    _shellStdoutCharCount = 0;
    _shellStderrChunkCount = 0;
    _shellStderrCharCount = 0;
    _shellStdinWriteCount = 0;
    _shellStdinCharCount = 0;
    _quickParsePumpCount = 0;
    _quickParsePumpWorstSliceMicros = 0;
    _windowTitleChangeCount = 0;
  }

  void _enqueueShellOutput({
    required SSHSession shell,
    required Terminal terminal,
    required String terminalData,
    String? stdoutData,
  }) {
    if (!identical(_shell, shell)) {
      return;
    }

    final stdoutChunk = stdoutData ?? '';
    if (terminalData.isEmpty && stdoutChunk.isEmpty) {
      return;
    }
    _pendingShellOutputs.add((
      terminalData: terminalData,
      stdoutData: stdoutChunk,
    ));
    _pendingTerminalWriteChars += terminalData.length;
    _pendingShellOutputShell = shell;
    _pendingShellOutputTerminal = terminal;
    _syncShellOutputBackpressure();

    if (_trackMonkeyMuxActiveWindowReplay(terminalData) ||
        _isCoalescingMonkeyMuxReplay) {
      _scheduleMonkeyMuxReplayCoalesceFlush();
      return;
    }

    // Leading-edge flush for interactive responsiveness: when the terminal has
    // been idle for at least `_terminalOutputFlushInterval` (e.g. a user
    // keystroke echo arriving after idle), flush immediately with 0 ms delay
    // instead of waiting 8 ms, then coalesce any follow-up burst chunks that
    // arrive within the next interval. Keep deterministic buffering when a
    // caller explicitly configures a longer flush interval (e.g. tests).
    final now = DateTime.now();
    final canLeadingEdgeFlush =
        _terminalOutputFlushInterval <= _defaultTerminalOutputFlushInterval &&
        _pendingShellOutputs.length == 1 &&
        !(_terminalOutputFlushTimer?.isActive ?? false) &&
        _terminalParseBacklog.isEmpty &&
        (_lastShellOutputFlushAt == null ||
            now.difference(_lastShellOutputFlushAt!) >=
                _terminalOutputFlushInterval);
    if (canLeadingEdgeFlush) {
      _flushPendingShellOutput();
      return;
    }

    if (!(_terminalOutputFlushTimer?.isActive ?? false)) {
      _terminalOutputFlushTimer = Timer(
        _terminalOutputFlushInterval,
        _flushPendingShellOutput,
      );
    }
  }

  DateTime? _lastShellOutputFlushAt;

  bool _trackMonkeyMuxActiveWindowReplay(String terminalData) {
    if (terminalData.isEmpty) {
      return false;
    }
    if (_monkeyMuxReplayDetectionTail.isEmpty &&
        !terminalData.contains('\x1b')) {
      return false;
    }
    final combined = _monkeyMuxReplayDetectionTail.isEmpty
        ? terminalData
        : _monkeyMuxReplayDetectionTail + terminalData;
    final detected = combined.contains(_monkeyMuxActiveWindowReplayMarker);
    final partialMarkerLength = _activeWindowReplayMarkerPrefixSuffixLength(
      combined,
    );
    const tailLength = _monkeyMuxActiveWindowReplayMarker.length - 1;
    _monkeyMuxReplayDetectionTail = combined.length <= tailLength
        ? combined
        : combined.substring(combined.length - tailLength);
    if (detected || partialMarkerLength > 2) {
      _isCoalescingMonkeyMuxReplay = true;
    }
    return detected;
  }

  int _activeWindowReplayMarkerPrefixSuffixLength(String data) {
    final maxLength = math.min(
      data.length,
      _monkeyMuxActiveWindowReplayMarker.length - 1,
    );
    for (var length = maxLength; length > 0; length -= 1) {
      final suffix = data.substring(data.length - length);
      if (_monkeyMuxActiveWindowReplayMarker.startsWith(suffix)) {
        return length;
      }
    }
    return 0;
  }

  void _scheduleMonkeyMuxReplayCoalesceFlush() {
    _terminalOutputFlushTimer?.cancel();
    _terminalOutputFlushTimer = null;
    final now = DateTime.now();
    final deadline = _monkeyMuxReplayCoalesceDeadline ??= now.add(
      _monkeyMuxReplayCoalesceMaxHold,
    );
    final untilDeadline = deadline.difference(now);
    if (untilDeadline <= Duration.zero) {
      _flushCoalescedMonkeyMuxReplay();
      return;
    }
    // Debounce on the quiet period, but never hold past the deadline so a
    // continuously-printing window still renders without waiting for a pause.
    final delay = untilDeadline < _monkeyMuxReplayCoalesceQuietPeriod
        ? untilDeadline
        : _monkeyMuxReplayCoalesceQuietPeriod;
    _monkeyMuxReplayCoalesceTimer?.cancel();
    _monkeyMuxReplayCoalesceTimer = Timer(
      delay,
      _flushCoalescedMonkeyMuxReplay,
    );
  }

  void _flushCoalescedMonkeyMuxReplay() {
    _monkeyMuxReplayCoalesceTimer?.cancel();
    _monkeyMuxReplayCoalesceTimer = null;
    if (DiagnosticsLogService.instance.enabled) {
      final heldMs = _monkeyMuxReplayCoalesceDeadline == null
          ? 0
          : _monkeyMuxReplayCoalesceMaxHold.inMilliseconds -
                _monkeyMuxReplayCoalesceDeadline!
                    .difference(DateTime.now())
                    .inMilliseconds;
      DiagnosticsLogService.instance.debug(
        'terminal.replay',
        'coalesce_flush',
        fields: {
          'connectionId': _session.connectionId,
          'chunks': _pendingShellOutputs.length,
          'chars': _pendingTerminalWriteChars,
          'heldMs': heldMs,
        },
      );
    }
    _monkeyMuxReplayCoalesceDeadline = null;
    _isCoalescingMonkeyMuxReplay = false;
    _flushPendingShellOutput(drainAll: true);
  }

  bool _shouldFlushShellOutputImmediately(String terminalData) =>
      !_isCoalescingMonkeyMuxReplay &&
      (terminalData.contains('\x1b]') || terminalData.contains('\x1b[?'));

  void _flushPendingShellOutput({bool drainAll = false}) {
    _lastShellOutputFlushAt = DateTime.now();
    _terminalOutputFlushTimer?.cancel();
    _terminalOutputFlushTimer = null;
    _monkeyMuxReplayCoalesceTimer?.cancel();
    _monkeyMuxReplayCoalesceTimer = null;
    _monkeyMuxReplayCoalesceDeadline = null;
    _isCoalescingMonkeyMuxReplay = false;

    final shell = _pendingShellOutputShell;
    final terminal = _pendingShellOutputTerminal;
    if (shell != null && !identical(_shell, shell)) {
      // Pending output belongs to a stale shell (e.g. gathered before a
      // reconnect swapped `_shell`): discard it, and the parse backlog, so old
      // bytes never render into the new shell.
      _clearPendingShellOutput();
      return;
    }
    if (shell == null || terminal == null) {
      // No raw output is queued to flush. Leave any in-flight parse backlog
      // intact for the pump/drain: it belongs to the current shell, and wiping
      // it here (as `_clearPendingShellOutput` does) would drop the tail of a
      // large replay that `closeShell` then expects `_drainTerminalParseBacklogNow`
      // to render.
      return;
    }

    final output = _drainPendingShellOutputs(drainAll: drainAll);
    if (output.terminalData.isNotEmpty) {
      _enqueueTerminalParse(terminal, output.terminalData);
    }

    if (output.stdoutData.isNotEmpty) {
      final stdoutController = _shellStdoutController;
      if (stdoutController != null && !stdoutController.isClosed) {
        stdoutController.add(output.stdoutData);
      }
    }

    if (_pendingShellOutputs.isNotEmpty) {
      _terminalOutputFlushTimer = Timer(
        _terminalOutputFlushInterval,
        _flushPendingShellOutput,
      );
      return;
    }

    _pendingShellOutputShell = null;
    _pendingShellOutputTerminal = null;
  }

  @visibleForTesting
  Duration get debugTerminalOutputFlushInterval => _terminalOutputFlushInterval;

  @visibleForTesting
  set debugTerminalOutputFlushInterval(Duration value) =>
      _terminalOutputFlushInterval = value;

  @visibleForTesting
  Duration get debugMonkeyMuxReplayCoalesceQuietPeriod =>
      _monkeyMuxReplayCoalesceQuietPeriod;

  @visibleForTesting
  set debugMonkeyMuxReplayCoalesceQuietPeriod(Duration value) =>
      _monkeyMuxReplayCoalesceQuietPeriod = value;

  @visibleForTesting
  Duration get debugMonkeyMuxReplayCoalesceMaxHold =>
      _monkeyMuxReplayCoalesceMaxHold;

  @visibleForTesting
  set debugMonkeyMuxReplayCoalesceMaxHold(Duration value) =>
      _monkeyMuxReplayCoalesceMaxHold = value;

  @visibleForTesting
  void debugFlushPendingTerminalOutput() =>
      _flushPendingShellOutput(drainAll: true);

  /// Pauses terminal parsing while a native ACP viewport hides the terminal,
  /// or resumes it. Resuming returns whether output was dropped meanwhile, in
  /// which case the terminal still shows the screen from before the pause.
  bool setTerminalParsingPaused({required bool paused}) {
    if (_terminalParsingPaused == paused) {
      return false;
    }
    _terminalParsingPaused = paused;
    if (paused) {
      _terminalParsePumpTimer?.cancel();
      _terminalParsePumpTimer = null;
      // The native viewport has no use for hidden terminal replay. Retaining
      // megabytes here would only risk a large catch-up drain; the caller asks
      // MonkeyMux to replay the active window when terminal mode returns.
      // MonkeyMux can send the rest of a split query to another parser.
      // Drop the prefix now so it cannot consume the first text on resume,
      // even if no bytes arrive here during the pause.
      _terminalOutputDroppedWhilePaused =
          _terminalParseBacklog.isNotEmpty ||
          _synchronizedOutputHold.isNotEmpty ||
          _terminalOutputDecoder.pendingCodeUnits != 0;
      // The helper can have already handed a query to this device. It
      // cannot safely repeat a successful write on a different terminal.
      // Service window reports in order without painting the backlog or
      // dispatching hidden clipboard, title or notification commands.
      if (_synchronizedOutputHold.isNotEmpty) {
        _respondToTerminalWindowControlQueries(
          _synchronizedOutputHold.takeAll(),
        );
      }
      while (_terminalParseBacklog.isNotEmpty) {
        _respondToTerminalWindowControlQueries(_takeTerminalParseSlice());
      }
      _terminalOutputDecoder.reset();
      _terminalControlModeUpdatePendingInput = '';
      _terminalParsePendingChars = 0;
      _terminalParseOffset = 0;
      _discardSynchronizedOutputHold();
      _syncShellOutputBackpressure();
      return false;
    }
    // A partial window query may have completed on another client.
    _terminalWindowQueryPendingInput = '';
    final droppedOutput = _terminalOutputDroppedWhilePaused;
    _terminalOutputDroppedWhilePaused = false;
    _lastTerminalParseNotifyAtMs = null;
    final terminal = _terminal;
    if (terminal != null && _terminalParseBacklog.isNotEmpty) {
      _pumpTerminalParse(terminal);
    }
    terminal?.notifyListeners();
    return droppedOutput;
  }

  /// Queues [data] for parsing and pumps as much as fits in a frame-time
  /// budget. A single large remote replay (e.g. switching to a Copilot window
  /// full of images) must not run the whole adapt/parse/control-query pipeline
  /// synchronously, which would block the UI thread. The remainder resumes on
  /// the next event-loop turn so the app stays responsive while draining as
  /// fast as the device can manage.
  void _enqueueTerminalParse(Terminal terminal, String data) {
    if (data.isEmpty) {
      return;
    }
    if (_terminalParsingPaused) {
      _terminalOutputDroppedWhilePaused = true;
      // SSH may deliver the last query after the UI moved to chat.
      _respondToTerminalWindowControlQueries(data);
      return;
    }
    _terminalParseBacklog.add(data);
    _terminalParsePendingChars += data.length;
    if (!_terminalParsingPaused) _pumpTerminalParse(terminal);
  }

  void _pumpTerminalParse(Terminal terminal) {
    _terminalParsePumpTimer?.cancel();
    _terminalParsePumpTimer = null;
    if (_terminalParsingPaused) return;
    if (!identical(_terminal, terminal)) {
      _terminalParseBacklog.clear();
      _terminalParsePendingChars = 0;
      _terminalParseOffset = 0;
      return;
    }

    final diagnosticsEnabled = DiagnosticsLogService.instance.enabled;
    final pendingBefore = _terminalParsePendingChars;
    final stopwatch = Stopwatch()..start();
    var processedAny = false;
    var appliedAny = false;
    var sliceCount = 0;
    var worstSliceMicros = 0;
    while (_terminalParseBacklog.isNotEmpty) {
      final sliceStartMicros = diagnosticsEnabled
          ? stopwatch.elapsedMicroseconds
          : 0;
      appliedAny |= _processTerminalParseSlice(
        terminal,
        _takeTerminalParseSlice(),
      );
      processedAny = true;
      sliceCount += 1;
      if (diagnosticsEnabled) {
        final sliceMicros = stopwatch.elapsedMicroseconds - sliceStartMicros;
        if (sliceMicros > worstSliceMicros) {
          worstSliceMicros = sliceMicros;
        }
      }
      if (stopwatch.elapsed >= _terminalParseFrameBudget) {
        break;
      }
    }

    final processedChars = pendingBefore - _terminalParsePendingChars;
    final remaining = _terminalParsePendingChars;
    if (remaining > 0) {
      _scheduleTerminalParsePump(terminal);
    } else {
      _terminalParseBacklog.clear();
      _terminalParsePendingChars = 0;
      _terminalParseOffset = 0;
    }
    _syncShellOutputBackpressure();
    _updateSynchronizedOutputWatchdog(terminal);
    if (appliedAny) {
      // A slice withheld in full (an open synchronized frame) changed nothing,
      // so it must not repaint: the point of the hold is that no vsync sees
      // the half-drawn frame.
      _notifyTerminalParseProgress(terminal, drained: remaining == 0);
      if (!_terminalParsingPaused) _scheduleTerminalPreviewRefresh();
    }
    if (processedAny && diagnosticsEnabled) {
      // Output pumps many times a second. An entry each would push connection
      // history out of the log, so the next summary counts the quick pumps. Do
      // not start its timer from here: it could then outlive the shell.
      if (remaining == 0 && stopwatch.elapsed < _terminalParseFrameBudget) {
        _quickParsePumpCount += 1;
        if (worstSliceMicros > _quickParsePumpWorstSliceMicros) {
          _quickParsePumpWorstSliceMicros = worstSliceMicros;
        }
      } else {
        DiagnosticsLogService.instance.debug(
          'terminal.parse',
          'pump',
          fields: {
            'connectionId': _session.connectionId,
            'slices': sliceCount,
            'chars': processedChars,
            'durationMs': stopwatch.elapsedMilliseconds,
            'worstSliceMs': (worstSliceMicros / 1000).round(),
            'remainingChars': remaining,
            'heldChars': _synchronizedOutputHold.length,
          },
        );
      }
    }
  }

  /// Repaints the terminal view for the slices parsed in this pump, coalescing
  /// repaints while a large backlog is still draining.
  ///
  /// Slices are written with [Terminal.writeSilently] (no per-slice repaint), so
  /// this owns the repaint. When the backlog is [drained] the settled screen is
  /// shown immediately. While it is still draining, repaints are throttled to
  /// [_terminalParseDrainNotifyInterval] so a burst of parsed slices collapses
  /// to one image-heavy frame instead of overrunning the raster thread. The
  /// first slice after an idle backlog always repaints so incoming output is not
  /// held back for interactive use.
  void _notifyTerminalParseProgress(
    Terminal terminal, {
    required bool drained,
  }) {
    if (_terminalParsingPaused) return;
    final pace = terminalOutputPace(
      UserEngagementMonitor.instance.level.value,
      hidden: _session.terminalViewHidden,
      previewed: _session.previewed.value,
    );
    if (pace > Duration.zero) {
      _schedulePacedRepaint(terminal, pace, drained: drained);
      return;
    }
    if (drained) {
      _repaint(terminal);
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final lastMs = _lastTerminalParseNotifyAtMs;
    if (lastMs != null &&
        nowMs - lastMs < _terminalParseDrainNotifyInterval.inMilliseconds) {
      return;
    }
    _lastTerminalParseNotifyAtMs = nowMs;
    terminal.notifyListeners();
  }

  void _repaint(Terminal terminal) {
    _pacedRepaintTimer?.cancel();
    _pacedRepaintTimer = null;
    _lastTerminalParseNotifyAtMs = null;
    _lastRepaintAt = DateTime.now();
    terminal.notifyListeners();
  }

  /// Announces output at [terminalOutputPace] while the terminal is out of
  /// sight: an agent's spinner redraws many times a second for as long as it
  /// works. The output is parsed as it arrives, so programs get their answers
  /// at once and the terminal is current when it is shown again.
  ///
  /// Output that is not [drained] yet waits a little for the rest, so that a
  /// half-parsed screen does not stay up until the next repaint.
  void _schedulePacedRepaint(
    Terminal terminal,
    Duration pace, {
    required bool drained,
  }) {
    final last = _lastRepaintAt;
    final wait = last == null
        ? Duration.zero
        : pace - DateTime.now().difference(last);
    // A clock set back must not stretch the wait.
    final isDue = wait <= Duration.zero || wait > pace;
    if (isDue && drained) {
      _repaint(terminal);
      return;
    }
    if (_pacedRepaintTimer != null) return;
    _pacedRepaintTimer = Timer(isDue ? _drainGrace : wait, () {
      _pacedRepaintTimer = null;
      if (identical(_terminal, terminal) && !_terminalParsingPaused) {
        _repaint(terminal);
      }
    });
    _followEngagement();
  }

  /// Draws output that still waits, now that someone looks at it.
  void showPacedOutput() {
    if (_pacedRepaintTimer == null) return;
    _pacedRepaintTimer?.cancel();
    _pacedRepaintTimer = null;
    final terminal = _terminal;
    if (terminal != null && !_terminalParsingPaused) _repaint(terminal);
  }

  void _followEngagement() {
    if (_followsEngagement) return;
    _followsEngagement = true;
    UserEngagementMonitor.instance.level.addListener(_onEngagementChanged);
  }

  void _stopFollowingEngagement() {
    if (!_followsEngagement) return;
    _followsEngagement = false;
    UserEngagementMonitor.instance.level.removeListener(_onEngagementChanged);
  }

  // Catches up the moment the app is back on screen.
  void _onEngagementChanged() {
    if (UserEngagementMonitor.instance.level.value == UserEngagement.away) {
      return;
    }
    _stopFollowingEngagement();
    showPacedOutput();
  }

  void _updateSynchronizedOutputWatchdog(Terminal terminal) {
    // The core terminal still holds repaints while a MonkeyMux 9002 redraw is
    // open. The runtime normally applies begin and end together, so the mode
    // is only left open here when a redraw exceeded the hold cap or a flush
    // applied a partial one; bound that the same way as the hold itself.
    if (_synchronizedOutputHold.isEmpty &&
        !terminal.isMonkeyMuxSynchronizedOutputOpen) {
      _synchronizedOutputWatchdog?.cancel();
      _synchronizedOutputWatchdog = null;
      return;
    }
    if (_synchronizedOutputWatchdog?.isActive ?? false) {
      // Keep the original deadline: the bound is on how long any bytes may be
      // withheld, not on the gap between chunks.
      return;
    }
    _synchronizedOutputWatchdog = Timer(_synchronizedOutputHoldTimeout, () {
      _synchronizedOutputWatchdog = null;
      if (!identical(_terminal, terminal) || _terminalParsingPaused) {
        return;
      }
      _flushSynchronizedOutputHold(terminal, reason: 'timeout');
    });
  }

  /// Applies withheld synchronized-output bytes without waiting for the end
  /// marker and repaints, so a lost end marker can never freeze the view.
  void _flushSynchronizedOutputHold(
    Terminal terminal, {
    required String reason,
  }) {
    _synchronizedOutputWatchdog?.cancel();
    _synchronizedOutputWatchdog = null;
    if (_synchronizedOutputHold.isEmpty &&
        !terminal.isMonkeyMuxSynchronizedOutputOpen) {
      return;
    }
    final held = _synchronizedOutputHold.takeAll();
    if (held.isNotEmpty) {
      _applyTerminalParseSlice(terminal, held);
    }
    _lastTerminalParseNotifyAtMs = null;
    // A partial 9002 redraw leaves the core mode set, which would suppress
    // this repaint (and every later one) until an end marker arrives.
    if (!terminal.endSynchronizedOutput()) {
      terminal.notifyListeners();
    }
    DiagnosticsLogService.instance.debug(
      'terminal.parse',
      'sync_hold_flush',
      fields: {
        'connectionId': _session.connectionId,
        'reason': reason,
        'chars': held.length,
      },
    );
  }

  void _discardSynchronizedOutputHold() {
    _synchronizedOutputWatchdog?.cancel();
    _synchronizedOutputWatchdog = null;
    _synchronizedOutputHold.clear();
  }

  String _takeTerminalParseSlice() {
    final start = _terminalParseOffset;
    final head = _terminalParseBacklog.first;
    var end = math.min(start + _maxTerminalParseSliceChars, head.length);
    if (end < head.length && _isHighSurrogate(head.codeUnitAt(end - 1))) {
      end--;
    }
    final slice = head.substring(start, end);
    _terminalParsePendingChars -= slice.length;
    if (end == head.length) {
      _terminalParseBacklog.removeFirst();
      _terminalParseOffset = 0;
    } else {
      _terminalParseOffset = end;
    }
    return slice;
  }

  /// Applies [slice] to [terminal], withholding any unfinished
  /// synchronized-output transaction until its end marker arrives.
  ///
  /// ratatui / Codex erase the inline viewport and redraw it inside one
  /// `CSI ? 2026 h` ... `CSI ? 2026 l` transaction, and MonkeyMux wraps its
  /// redraws in the private mode 9002 the same way. Both are written by their
  /// producer in one go, but SSH routinely delivers them split across chunks,
  /// and Flutter paints straight from the live buffer at the next vsync, so
  /// parsing the first half on its own lets a repaint observe the erased
  /// composer (it "blinks in and out" while Codex streams). Keeping the whole
  /// transaction out of the parser until it is complete makes it land in the
  /// buffer atomically between two vsyncs, which is the only place atomicity
  /// can be guaranteed on this side.
  ///
  /// Returns whether any bytes reached the parser.
  bool _processTerminalParseSlice(Terminal terminal, String slice) {
    final apply = _synchronizedOutputHold.add(slice);
    if (apply.isEmpty) {
      return false;
    }
    _applyTerminalParseSlice(terminal, apply);
    return true;
  }

  /// DECRQM (`CSI ? Ps $ p`). The terminal answers a query as it parses it,
  /// and asks [_externalDecModeState] for the modes this runtime tracks by
  /// scanning each piece before the terminal parses it. A slice is applied in
  /// pieces around each query so those are current at the query's own
  /// position too: `2031h`, query, `2031l` in one chunk reports the mode as
  /// set.
  static final _terminalModeReportQuery = RegExp(r'\x1b\[\?\d+\$p');

  void _applyTerminalParseSlice(Terminal terminal, String slice) {
    if (!slice.contains(r'$p')) {
      _applyTerminalParsePiece(terminal, slice);
      return;
    }
    var start = 0;
    for (final match in _terminalModeReportQuery.allMatches(slice)) {
      _applyTerminalParsePiece(terminal, slice.substring(start, match.end));
      start = match.end;
    }
    if (start < slice.length) {
      _applyTerminalParsePiece(terminal, slice.substring(start));
    }
  }

  void _applyTerminalParsePiece(Terminal terminal, String slice) {
    final terminalOutput = _terminalOutputDecoder.add(input: slice);
    // Track control-mode updates before the xterm parser dispatches any OSC
    // queries in this slice, so a query that arrives in the same chunk as a
    // mode change (for example ConPTY's win32-input-mode request) is answered
    // under the new mode.
    _trackTerminalControlModeUpdates(slice);
    if (terminalOutput.isNotEmpty) {
      terminal.writeSilently(terminalOutput);
    }
    _respondToTerminalWindowControlQueries(slice);
  }

  void _scheduleTerminalParsePump(Terminal terminal) {
    if (_terminalParsePumpTimer?.isActive ?? false) {
      return;
    }
    // A zero-delay timer can repeatedly win the event loop ahead of vsync and
    // starve rendering while a multi-megabyte replay drains. A tiny positive
    // delay gives queued platform/frame events a guaranteed turn without
    // materially slowing catch-up.
    _terminalParsePumpTimer = Timer(_terminalParseContinuationDelay, () {
      _terminalParsePumpTimer = null;
      _pumpTerminalParse(terminal);
    });
  }

  bool _isHighSurrogate(int codeUnit) =>
      codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

  ({String stdoutData, String terminalData}) _drainPendingShellOutputs({
    required bool drainAll,
  }) {
    if (_pendingShellOutputs.isEmpty) {
      return (terminalData: '', stdoutData: '');
    }
    if (_pendingShellOutputs.length == 1) {
      final only = _pendingShellOutputs.removeFirst();
      _pendingTerminalWriteChars = 0;
      return only;
    }

    final terminalOutput = StringBuffer();
    final stdoutOutput = StringBuffer();
    var remaining = drainAll
        ? _pendingTerminalWriteChars
        : _maxTerminalOutputFlushChars;
    while (_pendingShellOutputs.isNotEmpty) {
      final next = _pendingShellOutputs.first;
      final terminalLength = next.terminalData.length;
      if (!drainAll &&
          terminalOutput.isNotEmpty &&
          terminalLength > remaining) {
        break;
      }

      _pendingShellOutputs.removeFirst();
      _pendingTerminalWriteChars -= terminalLength;
      terminalOutput.write(next.terminalData);
      stdoutOutput.write(next.stdoutData);
      if (!drainAll) {
        remaining -= terminalLength;
        if (remaining <= 0 && terminalOutput.isNotEmpty) {
          break;
        }
      }
    }
    return (
      terminalData: terminalOutput.toString(),
      stdoutData: stdoutOutput.toString(),
    );
  }

  void _clearPendingShellOutput() {
    _pendingShellOutputs.clear();
    _pendingTerminalWriteChars = 0;
    _pendingShellOutputShell = null;
    _pendingShellOutputTerminal = null;
    _monkeyMuxReplayDetectionTail = '';
    _monkeyMuxReplayCoalesceDeadline = null;
    _isCoalescingMonkeyMuxReplay = false;
    // Discard the chunked parse backlog and its in-flight pump too. This path
    // runs when queued output is dropped because it belongs to a stale shell;
    // leaving the backlog (or partial-sequence parser state) would let old
    // bytes render into a reconnected shell's terminal.
    _terminalParsePumpTimer?.cancel();
    _terminalParsePumpTimer = null;
    _terminalParseBacklog.clear();
    _terminalParsePendingChars = 0;
    _terminalParseOffset = 0;
    _discardSynchronizedOutputHold();
    _lastTerminalParseNotifyAtMs = null;
    _lastShellOutputFlushAt = null;
    _terminalOutputDecoder.reset();
    // Insert mode belongs to the program on the old channel; the next one
    // starts in replace mode.
    _terminal?.setInsertMode(false);
  }

  /// Drains any queued terminal parse backlog immediately, ignoring the frame
  /// budget. Used on shutdown so the final frames of replay are not stranded by
  /// the pump timer.
  void _drainTerminalParseBacklogNow() {
    _terminalParsePumpTimer?.cancel();
    _terminalParsePumpTimer = null;
    final terminal = _terminal;
    if (terminal == null) {
      _terminalParseBacklog.clear();
      _terminalParsePendingChars = 0;
      _terminalParseOffset = 0;
      _discardSynchronizedOutputHold();
      return;
    }
    final hadBacklog =
        _terminalParseBacklog.isNotEmpty || _synchronizedOutputHold.isNotEmpty;
    while (_terminalParseBacklog.isNotEmpty) {
      _processTerminalParseSlice(terminal, _takeTerminalParseSlice());
    }
    _terminalParseBacklog.clear();
    _terminalParsePendingChars = 0;
    _terminalParseOffset = 0;
    _synchronizedOutputWatchdog?.cancel();
    _synchronizedOutputWatchdog = null;
    final held = _synchronizedOutputHold.takeAll();
    if (held.isNotEmpty) {
      _applyTerminalParseSlice(terminal, held);
      terminal.endSynchronizedOutput();
    }
    if (hadBacklog) {
      // Slices are written silently, so repaint the drained result once.
      _lastTerminalParseNotifyAtMs = null;
      terminal.notifyListeners();
    }
  }

  void _trackTerminalControlModeUpdates(String data) {
    final modeUpdateResult = extractTerminalControlModeUpdates(
      input: data,
      pendingInput: _terminalControlModeUpdatePendingInput,
    );
    _terminalControlModeUpdatePendingInput = modeUpdateResult.pendingInput;
    final nextColorSchemeUpdatesMode = modeUpdateResult.colorSchemeUpdatesMode;
    if (nextColorSchemeUpdatesMode != null &&
        nextColorSchemeUpdatesMode != _terminalColorSchemeUpdatesMode) {
      _terminalColorSchemeUpdatesMode = nextColorSchemeUpdatesMode;
    }
    final nextWin32InputMode = modeUpdateResult.win32InputMode;
    if (nextWin32InputMode != null &&
        nextWin32InputMode != _terminalWin32InputMode) {
      _terminalWin32InputMode = nextWin32InputMode;
      DiagnosticsLogService.instance.info(
        'terminal.osc',
        'win32_input_mode_changed',
        fields: {
          'connectionId': _session.connectionId,
          'win32InputMode': nextWin32InputMode,
        },
      );
    }
  }

  void _respondToTerminalWindowControlQueries(String data) {
    final result = buildTerminalWindowControlQueryResponses(
      input: data,
      pendingInput: _terminalWindowQueryPendingInput,
      metrics: _terminalWindowMetrics,
      theme: _session.terminalTheme,
    );
    _terminalWindowQueryPendingInput = result.pendingInput;

    final response = result.response;
    if (response == null) {
      return;
    }

    _shell?.write(utf8.encode(response));
  }

  /// DECRQM states of the DEC private modes this runtime tracks outside the
  /// terminal: colour-scheme updates (2031) and ConPTY's win32-input-mode
  /// (9001).
  int? _externalDecModeState(int mode) => switch (mode) {
    2031 => ModeReportState.of(_terminalColorSchemeUpdatesMode),
    9001 => ModeReportState.of(_terminalWin32InputMode),
    _ => null,
  };

  /// Refreshes the preview if one is on screen. MonkeyMux already held the
  /// output back for up to [terminalPreviewInterval], so the first output after
  /// that long shows at once.
  void _scheduleTerminalPreviewRefresh() {
    if (!_session.previewed.value ||
        (_previewRefreshTimer?.isActive ?? false)) {
      return;
    }
    final last = _lastPreviewRefreshAt;
    final wait = last == null
        ? Duration.zero
        : terminalPreviewInterval - DateTime.now().difference(last);
    // A clock set back must not stretch the wait.
    final isDue = wait <= Duration.zero || wait > terminalPreviewInterval;
    _previewRefreshTimer = Timer(isDue ? Duration.zero : wait, () {
      _previewRefreshTimer = null;
      _refreshTerminalPreview();
    });
  }

  static void _completeShellStream(Completer<void>? completer) {
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  bool _hasPendingBackpressureStreamEof() {
    if (!_shellHadBackpressurePause) {
      return false;
    }
    return _hasPendingShellStreamEof();
  }

  bool _hasPendingShellStreamEof() {
    final stdoutDone = _shellStdoutDone;
    final stderrDone = _shellStderrDone;
    return (stdoutDone != null && !stdoutDone.isCompleted) ||
        (stderrDone != null && !stderrDone.isCompleted);
  }

  Future<void> _awaitShellStreamsEofAfterBackpressure() async {
    final stdoutDone = _shellStdoutDone;
    final stderrDone = _shellStderrDone;
    if (stdoutDone == null && stderrDone == null) {
      return;
    }
    await Future.wait<void>([
      if (stdoutDone != null) stdoutDone.future,
      if (stderrDone != null) stderrDone.future,
    ]).timeout(const Duration(milliseconds: 250), onTimeout: () => const []);
  }

  void _retireCompletedShell(
    SSHSession shell, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    final generation = _shellGeneration;
    _completedShellDrain =
        _drainCompletedShellAndEmitDone(
          shell,
          generation,
          error: error,
          stackTrace: stackTrace,
        ).then((_) async {
          if (generation == _shellGeneration &&
              identical(_shell, shell) &&
              _hasPendingShellStreamEof()) {
            await _awaitShellStreamsEofAfterBackpressure();
            if (generation == _shellGeneration && identical(_shell, shell)) {
              _flushPendingShellOutput(drainAll: true);
              _drainTerminalParseBacklogNow();
            }
          }
          if (generation == _shellGeneration && identical(_shell, shell)) {
            // Queued broadcast events still reach current listeners. A paused
            // screen must not hold up the next channel negotiation, and any
            // screen that already captured `terminal` keeps that instance.
            await closeShell(waitForStreams: false, resetTerminal: false);
          }
        });
  }

  Future<void> _drainCompletedShellAndEmitDone(
    SSHSession completedShell,
    int generation, {
    Object? error,
    StackTrace? stackTrace,
  }) async {
    if (_hasPendingBackpressureStreamEof()) {
      await _awaitShellStreamsEofAfterBackpressure();
    }
    if (generation != _shellGeneration || !identical(_shell, completedShell)) {
      return;
    }
    _flushPendingShellOutput(drainAll: true);
    _drainTerminalParseBacklogNow();
    if (error == null) {
      _emitShellDone(completedShell);
    } else {
      final controller = _shellDoneController;
      if (controller != null && !controller.isClosed) {
        controller.addError(error, stackTrace);
      }
    }
  }

  void _syncShellOutputBackpressure() {
    final pendingTotal =
        _pendingTerminalWriteChars + _terminalParsePendingChars;
    if (!_shellStreamsPausedForBackpressure &&
        !_terminalParsingPaused &&
        !_drainingCompletedShell &&
        pendingTotal >= _terminalBackpressureHighWaterChars) {
      _shellStreamsPausedForBackpressure = true;
      _shellHadBackpressurePause = true;
      _shellStdoutSubscription?.pause();
      _shellStderrSubscription?.pause();
    } else if (_shellStreamsPausedForBackpressure &&
        (_terminalParsingPaused ||
            _drainingCompletedShell ||
            pendingTotal <= _terminalBackpressureLowWaterChars)) {
      _shellStreamsPausedForBackpressure = false;
      _shellStdoutSubscription?.resume();
      _shellStderrSubscription?.resume();
    }
  }

  void _refreshTerminalPreview() {
    _lastPreviewRefreshAt = DateTime.now();
    final terminal = _terminal;
    if (terminal != null &&
        identical(terminal, _lastPreviewTerminal) &&
        terminal.bufferRevision == _lastPreviewBufferRevision) {
      return;
    }
    final nextPreview = terminal == null
        ? null
        : SshSession.buildTerminalPreview(terminal);
    final nextPreviewSnapshot = terminal == null
        ? null
        : SshSession.buildTerminalPreviewSnapshot(terminal);
    _lastPreviewTerminal = terminal;
    _lastPreviewBufferRevision = terminal?.bufferRevision;
    if (nextPreview == _session._terminalPreview &&
        nextPreviewSnapshot == _session._terminalPreviewSnapshot) {
      return;
    }
    _session._terminalPreview = nextPreview;
    _session._terminalPreviewSnapshot = nextPreviewSnapshot;
    DiagnosticsLogService.instance.debug(
      'ssh.preview',
      'changed',
      fields: {
        'connectionId': _session.connectionId,
        'hasPreview': nextPreview != null,
        'charCount': nextPreview?.length ?? 0,
      },
    );
    _session._notifyPreviewChanged();
  }
}
