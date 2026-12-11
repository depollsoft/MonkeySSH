/// Controller and SSH PTY runner for inline `!` shell commands in native
/// coding windows.
///
/// Commands run directly on the remote host inside a pseudo-terminal and render
/// inline in the chat transcript. Output, typed input, commands, and paths are
/// kept strictly in memory and never logged or persisted.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';

import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/monkeymux_acp_bridge_service.dart'
    show buildMonkeyMuxAcpPosixShellCommand;
import '../../domain/services/remote_file_service.dart'
    show sftpPathToWindowsShellPath;
import '../../domain/services/shell_quoting.dart';
import '../../domain/services/ssh_exec_queue.dart' show closeAbandonedSshExec;
import '../../domain/services/ssh_service.dart';
import '../../domain/services/windows_remote_powershell.dart';
import '../models/acp_timeline.dart';

/// Lifecycle phase of an inline interactive terminal command.
enum AcpInlineTerminalPhase {
  /// Opening the remote PTY channel.
  starting,

  /// Command is running interactively in its PTY.
  running,

  /// Command finished on its own; [AcpInlineTerminalSession.exitCode] holds its
  /// exit status when reported.
  exited,

  /// User stopped the command before it exited.
  stopped,

  /// Could not open a terminal channel on the host.
  unavailable,
}

/// An interactive remote command process attached to a pseudo-terminal.
abstract interface class AcpInlineTerminalProcess {
  /// Combined terminal output (stdout and stderr) as raw bytes.
  Stream<List<int>> get output;

  /// Exit status once the process ends, or `null` when it ended without one.
  Future<int?> get exitStatus;

  /// Sends raw input bytes to the process.
  void write(List<int> bytes);

  /// Updates the remote PTY dimensions.
  void resize(int columns, int rows);

  /// Requests process termination and closes the channel.
  void stop();

  /// Releases the channel immediately.
  void close();
}

/// Starts an [AcpInlineTerminalProcess] for [command] in optional [cwd] with
/// initial PTY size [columns] x [rows].
typedef AcpInlineTerminalProcessStarter =
    Future<AcpInlineTerminalProcess> Function({
      required String command,
      required int columns,
      required int rows,
      String? cwd,
    });

/// Builds the remote shell command for running an interactive `!` command in
/// optional [workingDirectory].
///
/// POSIX hosts run under the user's POSIX `$SHELL` (or `/bin/sh`) via
/// [buildMonkeyMuxAcpPosixShellCommand], sourcing profile/PATH setup so
/// Homebrew and user-local tools resolve cleanly. Windows hosts run through
/// interactive PowerShell `-EncodedCommand` (without `-NonInteractive`) so
/// prompts and quoting survive `cmd.exe` or PowerShell login shells.
String buildAcpInlineTerminalCommand(
  String command, {
  required bool isWindows,
  String? workingDirectory,
}) {
  final cwd = workingDirectory?.trim();
  final hasCwd = cwd != null && cwd.isNotEmpty;
  if (isWindows) {
    final setLocationLine = hasCwd
        ? 'try { Set-Location -LiteralPath '
              '${powerShellSingleQuote(sftpPathToWindowsShellPath(cwd))} '
              '-ErrorAction Stop } catch { '
              r'[Console]::Error.WriteLine($_.Exception.Message); exit 1 }'
        : null;
    final script = <String>[
      powerShellProfilePathPreamble,
      r"$ErrorActionPreference='Continue';",
      ?setLocationLine,
      command,
      r'if($null -ne $LASTEXITCODE){exit $LASTEXITCODE}',
    ].join('\n');
    return 'powershell -NoLogo -NoProfile -ExecutionPolicy Bypass '
        '-EncodedCommand ${encodePowerShellCommand(script)}';
  }
  final inner = StringBuffer(remoteProfileSourcingPrefix)
    ..write('export COLORTERM=truecolor; ');
  if (hasCwd) {
    inner
      ..write('cd -- ')
      ..write(shellEscapePosixPath(cwd))
      ..write(r' || exit $?; ');
  }
  inner
    ..write('\n')
    ..write(command);
  return buildMonkeyMuxAcpPosixShellCommand(
    inner.toString(),
    scriptName: 'monkeyssh-inline-terminal',
  );
}

/// Opens [command] over [session] as an interactive PTY exec channel.
Future<AcpInlineTerminalProcess> startAcpInlineTerminalOverSsh(
  SshSession session, {
  required String command,
  required int columns,
  required int rows,
  String? cwd,
}) async {
  final remoteCommand = buildAcpInlineTerminalCommand(
    command,
    isWindows: session.remoteIsWindows,
    workingDirectory: cwd,
  );
  final channel = await session.execute(
    remoteCommand,
    pty: SSHPtyConfig(
      width: columns > 0 ? columns : 80,
      height: rows > 0 ? rows : 14,
    ),
  );
  return _SshInlineTerminalProcess(channel);
}

final class _SshInlineTerminalProcess implements AcpInlineTerminalProcess {
  _SshInlineTerminalProcess(this._channel) {
    void forward(Uint8List data) {
      if (!_output.isClosed) _output.add(data);
    }

    var openStreams = 2;
    void finish() {
      openStreams -= 1;
      if (openStreams == 0) {
        if (!_output.isClosed) unawaited(_output.close());
        if (!_streamsDone.isCompleted) _streamsDone.complete();
      }
    }

    _subscriptions
      ..add(_channel.stdout.listen(forward, onDone: finish, onError: (_) {}))
      ..add(_channel.stderr.listen(forward, onDone: finish, onError: (_) {}));
  }

  final SSHSession _channel;
  // Single-subscription so early bytes that arrive before the terminal listens
  // are buffered instead of dropped. Pause/resume propagates to the underlying
  // SSH channel so heavy command output applies receive-window backpressure.
  late final StreamController<List<int>> _output = StreamController<List<int>>(
    onPause: _pauseChannelStreams,
    onResume: _resumeChannelStreams,
  );
  final _streamsDone = Completer<void>();
  final _subscriptions = <StreamSubscription<Uint8List>>[];
  var _closed = false;

  void _pauseChannelStreams() {
    for (final subscription in _subscriptions) {
      subscription.pause();
    }
  }

  void _resumeChannelStreams() {
    for (final subscription in _subscriptions) {
      subscription.resume();
    }
  }

  @override
  Stream<List<int>> get output => _output.stream;

  @override
  Future<int?> get exitStatus async {
    try {
      await Future.wait<void>([_channel.done, _streamsDone.future]);
      return _channel.exitCode;
    } on Object {
      return null;
    }
  }

  @override
  void write(List<int> bytes) {
    try {
      _channel.write(Uint8List.fromList(bytes));
    } on Object {
      // Channel closing; exitStatus reports completion.
    }
  }

  @override
  void resize(int columns, int rows) {
    if (columns <= 0 || rows <= 0) return;
    try {
      _channel.resizeTerminal(columns, rows);
    } on Object {
      // Harmless while closing.
    }
  }

  @override
  void stop() {
    try {
      _channel.kill(SSHSignal.TERM);
    } on Object {
      // Server may not support signal requests; channel teardown follows.
    }
    _teardown(destroyImmediately: false);
  }

  @override
  void close() => _teardown(destroyImmediately: true);

  void _teardown({required bool destroyImmediately}) {
    if (_closed) return;
    _closed = true;
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    if (!_output.isClosed) unawaited(_output.close());
    if (!_streamsDone.isCompleted) _streamsDone.complete();
    unawaited(
      closeAbandonedSshExec(
        _channel,
        grace: destroyImmediately
            ? Duration.zero
            : const Duration(milliseconds: 250),
      ).catchError((Object _) {}),
    );
  }
}

/// Default initial columns when a miniature terminal starts before layout.
const int kAcpInlineTerminalDefaultColumns = 80;

/// Default initial rows when a miniature terminal starts before layout.
const int kAcpInlineTerminalDefaultRows = 14;

/// State and PTY lifecycle for one inline miniature terminal in a native chat.
///
/// Owned by [AcpInlineTerminalRegistry] rather than widget state so the live
/// terminal buffer and process survive lazy list recycling and window switches.
class AcpInlineTerminalSession extends ChangeNotifier {
  /// Creates an inline terminal session and schedules its initial launch.
  AcpInlineTerminalSession({
    required this.id,
    required this.command,
    required AcpInlineTerminalProcessStarter start,
    this.cwd,
    this.anchorEntryId,
    DateTime? startedAt,
    Duration fallbackStartDelay = const Duration(milliseconds: 120),
  }) : _start = start,
       startedAt = startedAt ?? DateTime.now() {
    terminal
      ..onOutput = _sendText
      ..onResize = _handleTerminalResize;
    if (fallbackStartDelay == Duration.zero) {
      unawaited(ensureStarted());
    } else {
      _fallbackStartTimer = Timer(fallbackStartDelay, () {
        _fallbackStartTimer = null;
        if (!_disposed && !_started) {
          unawaited(ensureStarted());
        }
      });
    }
  }

  /// Stable identifier for keying this entry in the chat timeline.
  final String id;

  /// Raw shell command entered after the leading `!` (never logged).
  final String command;

  /// Optional working directory where the command runs (never logged).
  final String? cwd;

  /// Timeline entry ID this terminal was launched after, or `null` when
  /// launched before any conversation entry.
  final String? anchorEntryId;

  /// Timestamp when the user launched the command.
  final DateTime startedAt;

  /// Backing xterm terminal buffer rendered by the inline miniature view.
  final Terminal terminal = Terminal(maxLines: 2000);

  final AcpInlineTerminalProcessStarter _start;

  AcpInlineTerminalPhase _phase = AcpInlineTerminalPhase.starting;
  int? _exitCode;
  bool _expandedHeight = false;
  bool _started = false;
  bool _disposed = false;
  int _attempt = 0;
  int _columns = kAcpInlineTerminalDefaultColumns;
  int _rows = kAcpInlineTerminalDefaultRows;

  Timer? _fallbackStartTimer;
  Timer? _parsePumpTimer;
  AcpInlineTerminalProcess? _process;
  ByteConversionSink? _decodeSink;
  StreamSubscription<List<int>>? _outputSubscription;
  final Queue<String> _parseBacklog = Queue<String>();
  int _parseBacklogChars = 0;
  int _parseBacklogOffset = 0;
  bool _outputPausedForBackpressure = false;
  bool _settledResizeNotifyScheduled = false;
  final _scratchCell = CellData.empty();

  static const int _decorationFlags =
      CellAttr.underline | CellAttr.strikethrough | CellAttr.overline;
  static const int _parseSliceMaxChars = 16 * 1024;
  static const int _parseFrameBudgetMicros = 4000;
  static const int _backpressureHighWaterChars = 128 * 1024;
  static const int _backpressureLowWaterChars = 32 * 1024;

  /// Current execution phase.
  AcpInlineTerminalPhase get phase => _phase;

  /// Exit code reported when [phase] is [AcpInlineTerminalPhase.exited].
  int? get exitCode => _exitCode;

  /// Whether the command is currently starting or running.
  bool get isActive =>
      _phase == AcpInlineTerminalPhase.starting ||
      _phase == AcpInlineTerminalPhase.running;

  /// Whether the terminal accepts interactive input right now.
  bool get isInteractive => _phase == AcpInlineTerminalPhase.running;

  /// Whether the miniature terminal is expanded to its taller height.
  bool get expandedHeight => _expandedHeight;

  /// Builds the immutable presentation timeline entry for this session.
  AcpInlineTerminalEntry toTimelineEntry() => AcpInlineTerminalEntry(
    id: id,
    command: command,
    cwd: cwd,
    startedAt: startedAt,
  );

  /// Starts the command once if it has not yet started, using [columns] and
  /// [rows] when provided by initial layout.
  Future<void> ensureStarted({int? columns, int? rows}) async {
    if (_disposed) return;
    if (columns != null && columns > 0) _columns = columns;
    if (rows != null && rows > 0) _rows = rows;
    if (_started) return;
    _started = true;
    _fallbackStartTimer?.cancel();
    _fallbackStartTimer = null;
    await _run();
  }

  /// Resets terminal modes/parser state, clears the buffer, and runs the
  /// command again.
  Future<void> restart() async {
    if (_disposed) return;
    _started = true;
    _fallbackStartTimer?.cancel();
    _fallbackStartTimer = null;
    terminal
      ..resetForNextProgram()
      ..buffer.clear()
      ..write('\x1b[2J\x1b[3J\x1b[H');
    await _run();
  }

  /// Stops a running or starting command.
  void stop() {
    if (_disposed || !isActive) return;
    _attempt += 1;
    _fallbackStartTimer?.cancel();
    _fallbackStartTimer = null;
    final process = _process;
    _detachProcessStreams();
    _process = null;
    process?.stop();
    _phase = AcpInlineTerminalPhase.stopped;
    _exitCode = null;
    DiagnosticsLogService.instance.info('acp.inline_terminal', 'stopped');
    notifyListeners();
  }

  /// Toggles between compact and expanded miniature terminal heights.
  void toggleExpandedHeight() {
    if (_disposed) return;
    _expandedHeight = !_expandedHeight;
    notifyListeners();
  }

  /// Number of leading terminal rows that hold output once the command has
  /// settled, or `null` while it is starting or running.
  ///
  /// Also `null` when the output may not start at the top row of the viewport
  /// (rows scrolled into scrollback, or the alternate screen is still active)
  /// or holds images, placed or still decoding, which are not cells, so the
  /// card keeps its full viewport. A row counts as empty when nothing in it
  /// paints: no text, no background color or inverse video, and no line
  /// decoration.
  int? get settledOutputRows {
    if (isActive) return null;
    final buffer = terminal.buffer;
    if (terminal.isUsingAltBuffer ||
        buffer.scrollBack > 0 ||
        buffer.graphics.hasPlacements) {
      return null;
    }
    final lines = buffer.lines;
    // An image still decoding has no placement yet, only an anchor in its row.
    for (var row = 0; row < lines.length; row++) {
      if (buffer.graphics
          .physicalPlacementAnchorsInLine(lines[row])
          .isNotEmpty) {
        return null;
      }
    }
    final rows = lines.length < terminal.viewHeight
        ? lines.length
        : terminal.viewHeight;
    for (var row = rows - 1; row >= 0; row--) {
      if (_rowHasOutput(lines[row])) return row + 1;
    }
    return 0;
  }

  bool _rowHasOutput(BufferLine line) {
    if (line.getText().trim().isNotEmpty) return true;
    final cell = _scratchCell;
    for (var column = 0; column < line.length; column++) {
      line.getCellData(column, cell);
      if ((cell.background & CellColor.typeMask) != CellColor.normal ||
          cell.flags & CellAttr.inverse != 0) {
        return true;
      }
      // Underline, strikethrough and overline draw across written spaces.
      if (cell.flags & _decorationFlags != 0 &&
          cell.content & CellContent.codepointMask != 0) {
        return true;
      }
    }
    return false;
  }

  /// Extracts a plain-text copy of the current terminal buffer, joining
  /// soft-wrapped rows and trimming trailing empty lines.
  String plainTextSnapshot() {
    final lines = terminal.buffer.lines;
    final logicalLines = <String>[];
    final current = StringBuffer();
    var hasCurrent = false;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final text = line.getText();
      if (line.isWrapped && hasCurrent) {
        current.write(text);
      } else {
        if (hasCurrent) {
          logicalLines.add(current.toString().trimRight());
          current.clear();
        }
        current.write(text);
        hasCurrent = true;
      }
    }
    if (hasCurrent) {
      logicalLines.add(current.toString().trimRight());
    }
    while (logicalLines.isNotEmpty && logicalLines.last.isEmpty) {
      logicalLines.removeLast();
    }
    return logicalLines.join('\n');
  }

  void _handleTerminalResize(
    int columns,
    int rows,
    int pixelWidth,
    int pixelHeight,
  ) {
    if (_disposed) return;
    if (columns > 0) _columns = columns;
    if (rows > 0) _rows = rows;
    if (!_started) {
      // MonkeyRenderTerminal invokes onResize during performLayout; defer the
      // launch to a microtask so listeners never rebuild mid-layout.
      scheduleMicrotask(() {
        if (!_disposed && !_started) {
          unawaited(ensureStarted(columns: _columns, rows: _rows));
        }
      });
      return;
    }
    _process?.resize(_columns, _rows);
    if (!isActive && !_settledResizeNotifyScheduled) {
      // A resize can reflow settled output onto more or fewer rows. onResize
      // runs during layout and before the buffers reflow, so tell listeners
      // afterwards to refit the card.
      _settledResizeNotifyScheduled = true;
      scheduleMicrotask(() {
        _settledResizeNotifyScheduled = false;
        if (!_disposed && !isActive) notifyListeners();
      });
    }
  }

  void _sendText(String text) {
    if (_disposed || _phase != AcpInlineTerminalPhase.running) return;
    _process?.write(utf8.encode(text));
  }

  Future<void> _run() async {
    final attempt = ++_attempt;
    _stopAndCloseProcess();
    final stateChanged =
        _phase != AcpInlineTerminalPhase.starting || _exitCode != null;
    _phase = AcpInlineTerminalPhase.starting;
    _exitCode = null;
    if (stateChanged) notifyListeners();

    final AcpInlineTerminalProcess process;
    try {
      process = await _start(
        command: command,
        cwd: cwd,
        columns: _columns,
        rows: _rows,
      );
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'acp.inline_terminal',
        'start_failed',
        fields: {'errorType': error.runtimeType},
      );
      if (_disposed || attempt != _attempt) return;
      _phase = AcpInlineTerminalPhase.unavailable;
      notifyListeners();
      return;
    }

    if (_disposed || attempt != _attempt) {
      process.close();
      return;
    }

    _process = process;
    _decodeSink = const Utf8Decoder(allowMalformed: true)
        .startChunkedConversion(_TerminalStringSink(_onDecodedOutput));
    final outputDrained = Completer<void>();
    _outputSubscription = process.output.listen(
      (bytes) => _decodeSink?.addSlice(bytes, 0, bytes.length, false),
      onDone: () {
        if (!outputDrained.isCompleted) outputDrained.complete();
      },
      onError: (Object _) {
        if (!outputDrained.isCompleted) outputDrained.complete();
      },
    );
    _phase = AcpInlineTerminalPhase.running;
    DiagnosticsLogService.instance.info('acp.inline_terminal', 'started');
    notifyListeners();

    // Sync any layout resize that happened while the channel was opening.
    process.resize(_columns, _rows);

    final status = await process.exitStatus;
    if (_disposed || attempt != _attempt) return;
    // Wait for buffered stdout/stderr chunks to drain into the terminal before
    // detaching the stream subscription.
    await outputDrained.future.timeout(
      const Duration(milliseconds: 250),
      onTimeout: () {},
    );
    if (_disposed || attempt != _attempt) return;
    _decodeSink?.close();
    _decodeSink = null;
    _drainParseBacklogSync();
    _detachProcessStreams();
    _process = null;
    _exitCode = status;
    _phase = AcpInlineTerminalPhase.exited;
    DiagnosticsLogService.instance.info(
      'acp.inline_terminal',
      'exited',
      fields: {'succeeded': status == 0, 'hasStatus': status != null},
    );
    notifyListeners();
  }

  void _onDecodedOutput(String text) {
    if (_disposed || text.isEmpty) return;
    _parseBacklog.add(text);
    _parseBacklogChars += text.length;
    _syncOutputBackpressure();
    if (_parsePumpTimer == null) {
      _pumpParseBacklog();
    }
  }

  void _pumpParseBacklog() {
    _parsePumpTimer?.cancel();
    _parsePumpTimer = null;
    if (_disposed) {
      _clearParseBacklog();
      return;
    }
    final stopwatch = Stopwatch()..start();
    while (_parseBacklog.isNotEmpty) {
      final slice = _takeParseSlice();
      if (slice.isNotEmpty) {
        terminal.write(slice);
      }
      if (stopwatch.elapsedMicroseconds >= _parseFrameBudgetMicros) {
        break;
      }
    }
    _syncOutputBackpressure();
    if (_parseBacklog.isNotEmpty && !_disposed) {
      _parsePumpTimer = Timer(Duration.zero, _pumpParseBacklog);
    }
  }

  String _takeParseSlice() {
    final first = _parseBacklog.first;
    final available = first.length - _parseBacklogOffset;
    if (available <= _parseSliceMaxChars) {
      _parseBacklog.removeFirst();
      final slice = _parseBacklogOffset == 0
          ? first
          : first.substring(_parseBacklogOffset);
      _parseBacklogOffset = 0;
      _parseBacklogChars -= slice.length;
      return slice;
    }
    var end = _parseBacklogOffset + _parseSliceMaxChars;
    // Never split a UTF-16 surrogate pair across separate terminal.write calls.
    if (end < first.length && _isHighSurrogate(first.codeUnitAt(end - 1))) {
      end -= 1;
    }
    final slice = first.substring(_parseBacklogOffset, end);
    _parseBacklogOffset = end;
    _parseBacklogChars -= slice.length;
    return slice;
  }

  static bool _isHighSurrogate(int codeUnit) =>
      codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

  void _drainParseBacklogSync() {
    _parsePumpTimer?.cancel();
    _parsePumpTimer = null;
    while (_parseBacklog.isNotEmpty && !_disposed) {
      final slice = _takeParseSlice();
      if (slice.isNotEmpty) {
        terminal.write(slice);
      }
    }
    _syncOutputBackpressure();
  }

  void _clearParseBacklog() {
    _parsePumpTimer?.cancel();
    _parsePumpTimer = null;
    _parseBacklog.clear();
    _parseBacklogChars = 0;
    _parseBacklogOffset = 0;
    _outputPausedForBackpressure = false;
  }

  void _syncOutputBackpressure() {
    if (!_outputPausedForBackpressure &&
        _parseBacklogChars >= _backpressureHighWaterChars) {
      _outputPausedForBackpressure = true;
      _outputSubscription?.pause();
    } else if (_outputPausedForBackpressure &&
        _parseBacklogChars <= _backpressureLowWaterChars) {
      _outputPausedForBackpressure = false;
      _outputSubscription?.resume();
    }
  }

  void _detachProcessStreams() {
    _clearParseBacklog();
    unawaited(_outputSubscription?.cancel());
    _outputSubscription = null;
    _decodeSink?.close();
    _decodeSink = null;
  }

  void _stopAndCloseProcess() {
    _detachProcessStreams();
    _process?.close();
    _process = null;
  }

  @override
  void dispose() {
    _disposed = true;
    _attempt += 1;
    _fallbackStartTimer?.cancel();
    _fallbackStartTimer = null;
    _stopAndCloseProcess();
    super.dispose();
  }
}

final class _TerminalStringSink implements Sink<String> {
  _TerminalStringSink(this._write);

  final void Function(String text) _write;

  @override
  void add(String data) {
    if (data.isNotEmpty) _write(data);
  }

  @override
  void close() {}
}

/// Bounded in-memory registry of inline `!` terminals keyed by ACP session.
class AcpInlineTerminalRegistry extends ChangeNotifier {
  /// Creates a registry retaining at most [maxPerSession] terminals per chat.
  AcpInlineTerminalRegistry({
    this.maxPerSession = 20,
    this.fallbackStartDelay = const Duration(milliseconds: 120),
  });

  /// Maximum inline terminals retained per native coding session.
  final int maxPerSession;

  /// Delay before a newly launched terminal starts if no view attaches first.
  final Duration fallbackStartDelay;

  final Map<String, List<AcpInlineTerminalSession>> _bySession =
      <String, List<AcpInlineTerminalSession>>{};
  var _nextId = 0;

  /// Returns the inline terminals launched in [sessionKey], in launch order.
  List<AcpInlineTerminalSession> sessionsFor(AcpSessionKey sessionKey) =>
      List<AcpInlineTerminalSession>.unmodifiable(
        _bySession[sessionKey.value] ?? const <AcpInlineTerminalSession>[],
      );

  /// Looks up a specific inline terminal by [id] in [sessionKey].
  AcpInlineTerminalSession? byId(AcpSessionKey sessionKey, String id) {
    final list = _bySession[sessionKey.value];
    if (list == null) return null;
    for (final session in list) {
      if (session.id == id) return session;
    }
    return null;
  }

  /// Launches a new inline terminal in [sessionKey] and notifies listeners.
  AcpInlineTerminalSession launch({
    required AcpSessionKey sessionKey,
    required String command,
    required AcpInlineTerminalProcessStarter start,
    String? cwd,
    String? anchorEntryId,
  }) {
    final list = _bySession.putIfAbsent(
      sessionKey.value,
      () => <AcpInlineTerminalSession>[],
    );
    while (list.length >= maxPerSession && list.isNotEmpty) {
      final finishedIndex = list.indexWhere((item) => !item.isActive);
      list.removeAt(finishedIndex >= 0 ? finishedIndex : 0).dispose();
    }
    final session = AcpInlineTerminalSession(
      id: 'inline-term-${++_nextId}',
      command: command,
      cwd: cwd,
      anchorEntryId: anchorEntryId,
      start: start,
      fallbackStartDelay: fallbackStartDelay,
    );
    list.add(session);
    notifyListeners();
    return session;
  }

  /// Moves inline terminals from a temporary setup key [from] to [to].
  void rekey(AcpSessionKey from, AcpSessionKey to) {
    if (from.value == to.value) return;
    final moved = _bySession.remove(from.value);
    if (moved == null || moved.isEmpty) return;
    final target = _bySession.putIfAbsent(
      to.value,
      () => <AcpInlineTerminalSession>[],
    )..insertAll(0, moved);
    while (target.length > maxPerSession) {
      final finishedIndex = target.indexWhere((item) => !item.isActive);
      target.removeAt(finishedIndex >= 0 ? finishedIndex : 0).dispose();
    }
    notifyListeners();
  }

  /// Removes and disposes one inline terminal from [sessionKey].
  void remove(AcpSessionKey sessionKey, String id) {
    final list = _bySession[sessionKey.value];
    if (list == null) return;
    final index = list.indexWhere((session) => session.id == id);
    if (index < 0) return;
    list.removeAt(index).dispose();
    if (list.isEmpty) _bySession.remove(sessionKey.value);
    notifyListeners();
  }

  /// Disposes all inline terminals associated with [sessionKey].
  void disposeSession(AcpSessionKey sessionKey) =>
      disposeSessionByKeyValue(sessionKey.value);

  /// Disposes all inline terminals associated with [sessionKeyValue].
  void disposeSessionByKeyValue(String sessionKeyValue) {
    final removed = _bySession.remove(sessionKeyValue);
    if (removed == null || removed.isEmpty) return;
    for (final session in removed) {
      session.dispose();
    }
    notifyListeners();
  }

  @override
  void dispose() {
    for (final list in _bySession.values) {
      for (final session in list) {
        session.dispose();
      }
    }
    _bySession.clear();
    super.dispose();
  }
}

/// Riverpod provider holding in-memory inline `!` terminals per native chat.
///
/// Follows [AcpSessionManager.sessionRekeys] independently of screen lifetime
/// and disposes retained terminals when a session is permanently removed from
/// manager state (while preserving them across navigation and detaches).
final acpInlineTerminalsProvider = Provider<AcpInlineTerminalRegistry>((ref) {
  final manager = ref.watch(acpSessionManagerProvider);
  final registry = AcpInlineTerminalRegistry();
  var disposed = false;
  final trackedKeys = <String>{
    for (final session in manager.state.sessions)
      if (session.status != AcpConnectionStatus.closed) session.key.value,
  };
  final rekeySub = manager.sessionRekeys.listen((rekey) {
    registry.rekey(rekey.from, rekey.to);
    if (trackedKeys.remove(rekey.from.value)) {
      trackedKeys.add(rekey.to.value);
    }
  });
  final stateSub = manager.states.listen((state) {
    final activeKeys = <String>{
      for (final session in state.sessions)
        if (session.status != AcpConnectionStatus.closed) session.key.value,
    };
    final removed = <String>[
      for (final previous in trackedKeys)
        if (!activeKeys.contains(previous)) previous,
    ];
    trackedKeys
      ..clear()
      ..addAll(activeKeys);
    if (removed.isEmpty) return;
    // Defer disposal past the current microtask turn so a setup completion
    // that publishes the new-key state before emitting sessionRekeys can
    // migrate terminals out of the provisional key first.
    Timer.run(() {
      if (disposed) return;
      for (final keyValue in removed) {
        if (!trackedKeys.contains(keyValue)) {
          registry.disposeSessionByKeyValue(keyValue);
        }
      }
    });
  });
  ref.onDispose(() {
    disposed = true;
    unawaited(rekeySub.cancel());
    unawaited(stateSub.cancel());
    registry.dispose();
  });
  return registry;
});

/// Finds the conversation entry ID that a newly launched inline terminal
/// should anchor after, skipping trailing plan/usage/status metadata and
/// queued prompts so the terminal stays in chronological order as later turns
/// arrive.
String? resolveAcpInlineTerminalAnchorId(List<AcpTimelineEntry> entries) {
  for (var i = entries.length - 1; i >= 0; i--) {
    final entry = entries[i];
    if (entry is AcpUsageEntry ||
        entry is AcpPlanEntry ||
        entry is AcpStatusEntry ||
        entry is AcpModelChangeEntry ||
        entry is AcpInlineTerminalEntry) {
      continue;
    }
    if (entry is AcpUserPromptEntry && entry.queued) {
      continue;
    }
    return entry.id;
  }
  return null;
}

/// Interleaves [terminals] into [baseEntries] right after each terminal's
/// anchored entry, preserving launch order for terminals sharing an anchor.
///
/// Returns [baseEntries] unmodified when [terminals] is empty so downstream
/// identity caches keep their hits.
List<AcpTimelineEntry> mergeAcpInlineTerminals(
  List<AcpTimelineEntry> baseEntries,
  List<AcpInlineTerminalSession> terminals,
) {
  if (terminals.isEmpty) return baseEntries;
  final baseIds = <String>{for (final entry in baseEntries) entry.id};
  final leading = <AcpInlineTerminalEntry>[];
  final afterAnchor = <String, List<AcpInlineTerminalEntry>>{};

  for (final terminal in terminals) {
    final entry = terminal.toTimelineEntry();
    final anchor = terminal.anchorEntryId;
    if (anchor == null || !baseIds.contains(anchor)) {
      leading.add(entry);
    } else {
      afterAnchor
          .putIfAbsent(anchor, () => <AcpInlineTerminalEntry>[])
          .add(entry);
    }
  }

  final merged = <AcpTimelineEntry>[...leading];
  for (final entry in baseEntries) {
    merged.add(entry);
    if (afterAnchor[entry.id] case final attached?) {
      merged.addAll(attached);
    }
  }
  return List<AcpTimelineEntry>.unmodifiable(merged);
}
