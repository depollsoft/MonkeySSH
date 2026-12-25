/// In-app interactive terminal for an ACP `terminal` sign-in method.
///
/// Runs the agent's own login flow on the remote host in a pseudo-terminal
/// and reports whether it exited with status zero, which the ACP spec defines
/// as success. Output, typed input, and links are never logged or stored.
library;

import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:xterm/xterm.dart' hide TerminalThemes;

import '../../app/theme.dart';
import '../../domain/models/acp_authentication.dart';
import '../../domain/models/snippet_key_tokens.dart';
import '../../domain/models/terminal_theme.dart';
import '../../domain/models/terminal_themes.dart';
import '../../domain/services/acp_auth_browser_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/monkeymux_acp_bridge_service.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/terminal_hyperlink_tracker.dart';
import '../screens/terminal/terminal_screen_policy.dart';
import 'acp_launch_routes.dart';
import 'cursor_block.dart';
import 'keyboard_toolbar.dart';
import 'monkey_terminal_view.dart';
import 'snippet_key_sender.dart';
import 'system_vertical_bar.dart';
import 'terminal_pinch_zoom_gesture_handler.dart';
import 'terminal_text_input_handler.dart';
import 'terminal_text_style.dart';

/// An interactive login process attached to a pseudo-terminal.
abstract interface class AcpSignInProcess {
  /// Terminal output (stdout and stderr) as raw bytes.
  Stream<List<int>> get output;

  /// Exit status once the process ends, or `null` when it ended without one
  /// (for example after a signal or a dropped connection).
  Future<int?> get exitStatus;

  /// Sends raw input bytes to the process.
  void write(List<int> bytes);

  /// Informs the process of the visible terminal size.
  void resize(int columns, int rows);

  /// Ends the process and releases its channel.
  void close();
}

/// Starts an [AcpSignInProcess] sized to [columns] x [rows].
typedef AcpSignInProcessStarter = Future<AcpSignInProcess> Function({
  required int columns,
  required int rows,
});

/// Creates an [AcpAuthBrowserSession] for a single sign-in terminal attempt.
typedef AcpSignInBrowserSessionFactory = AcpAuthBrowserSession Function();

/// Loads saved keyboard toolbar snippets and folders when the paste menu opens.
typedef AcpSignInSnippetLoader =
    Future<
      ({
        List<KeyboardToolbarSnippet> snippets,
        List<KeyboardToolbarSnippetFolder> folders,
        bool keyTokensReady,
      })
    >
    Function();

/// Opens [command] over [session] as an interactive PTY exec channel.
///
/// Interactive channels are long-lived, so they bypass the short-command exec
/// queue just like the terminal shell does.
Future<AcpSignInProcess> startAcpSignInOverSsh(
  SshSession session,
  String command, {
  required int columns,
  required int rows,
  bool Function()? cancelled,
}) async {
  final pty = SSHPtyConfig(width: columns, height: rows);
  final channel = cancelled == null
      ? await session.execute(command, pty: pty)
      : await session.executeWhileAuthorized(command, cancelled, pty: pty);
  return _SshSignInProcess(channel);
}

final class _SshSignInProcess implements AcpSignInProcess {
  _SshSignInProcess(this._channel) {
    void forward(Uint8List data) {
      if (!_output.isClosed) _output.add(data);
    }

    var openStreams = 2;
    void finish() {
      openStreams -= 1;
      if (openStreams == 0 && !_output.isClosed) unawaited(_output.close());
    }

    _subscriptions
      ..add(_channel.stdout.listen(forward, onDone: finish, onError: (_) {}))
      ..add(_channel.stderr.listen(forward, onDone: finish, onError: (_) {}));
  }

  final SSHSession _channel;
  // Single-subscription, so output that arrives before the terminal listens
  // (a login URL or device code) is buffered instead of dropped.
  final _output = StreamController<List<int>>();
  final _subscriptions = <StreamSubscription<Uint8List>>[];

  @override
  Stream<List<int>> get output => _output.stream;

  @override
  Future<int?> get exitStatus => _channel.done.then<int?>(
    (_) => _channel.exitCode,
    onError: (Object _) => null,
  );

  @override
  void write(List<int> bytes) {
    try {
      _channel.write(Uint8List.fromList(bytes));
    } on Object {
      // The channel is closing; the exit status reports the outcome.
    }
  }

  @override
  void resize(int columns, int rows) {
    if (columns <= 0 || rows <= 0) return;
    try {
      _channel.resizeTerminal(columns, rows);
    } on Object {
      // Resizing a closing channel is harmless to skip.
    }
  }

  @override
  void close() {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    try {
      _channel.close();
    } on Object {
      // Already closed.
    }
    if (!_output.isClosed) unawaited(_output.close());
  }
}

/// Shows the sign-in terminal for [launch] and resolves to `true` only when
/// the login exited with status zero or the user confirmed completion.
///
/// When [browserNonce] and [createBrowserSession] are provided, remote
/// `$BROWSER` / `open` / `xdg-open` invocations inside the sign-in PTY are
/// intercepted and opened directly on this device with automatic SSH loopback
/// forwarding. A fresh browser session is created for each terminal attempt.
Future<bool> showAcpSignInTerminal(
  BuildContext context, {
  required AcpTerminalAuthLaunch launch,
  required Future<AcpSignInProcess> Function({
    required int columns,
    required int rows,
    required bool Function()? cancelled,
  })
  start,
  ShareRouteRegistration? registerShareRoute,
  String? browserNonce,
  AcpSignInBrowserSessionFactory? createBrowserSession,
  TerminalThemeData? terminalTheme,
  String? fontFamily,
  double? fontSize,
  bool tapToShowKeyboard = true,
  List<KeyboardToolbarSnippet> snippets = const <KeyboardToolbarSnippet>[],
  List<KeyboardToolbarSnippetFolder> snippetFolders =
      const <KeyboardToolbarSnippetFolder>[],
  bool snippetKeyTokensReady = false,
  AcpSignInSnippetLoader? onLoadSnippets,
}) async {
  final register = registerShareRoute ?? AcpLaunchScope.maybeOf(context);
  var revoked = false;
  late final MaterialPageRoute<bool> route;
  bool cancelled() => revoked || !route.isActive;
  route = MaterialPageRoute<bool>(
    fullscreenDialog: true,
    builder: (context) => AcpSignInTerminalScreen(
      launch: launch,
      start: ({required columns, required rows}) => start(
        columns: columns,
        rows: rows,
        cancelled: register == null ? null : cancelled,
      ),
      cancelled: register == null ? null : cancelled,
      browserNonce: browserNonce,
      createBrowserSession: createBrowserSession,
      terminalTheme: terminalTheme,
      fontFamily: fontFamily,
      fontSize: fontSize,
      tapToShowKeyboard: tapToShowKeyboard,
      snippets: snippets,
      snippetFolders: snippetFolders,
      snippetKeyTokensReady: snippetKeyTokensReady,
      onLoadSnippets: onLoadSnippets,
    ),
  );
  if (register?.call(route, onRevoke: () => revoked = true) == false) {
    return false;
  }
  final signedIn = await Navigator.of(context).push(route);
  return !revoked && signedIn == true;
}

/// Parses [link] as an http(s) address with a host, the only kind the
/// sign-in terminal opens, or returns `null`.
@visibleForTesting
Uri? acpSignInWebLink(String link) => parseSafeAcpAuthUri(link);

/// Extracts and strips nonce-authenticated browser-open OSC frames emitted by
/// the sign-in terminal's `$BROWSER`/`open`/`xdg-open` shim across arbitrary
/// chunk boundaries.
@visibleForTesting
final class AcpSignInBrowserOscFilter {
  /// Creates a filter accepting only frames tagged with [expectedNonce].
  AcpSignInBrowserOscFilter(this.expectedNonce);

  /// Expected per-session nonce. When `null` or empty, nothing is intercepted.
  final String? expectedNonce;

  static const _oscHeader = '\x1b]$acpSignInBrowserOscPrefix';
  static const _maxPendingLength = acpAuthMaxUrlLength + 256;

  var _pending = '';

  /// Filters [chunk], invoking [onUrl] for each valid nonce-authenticated URL
  /// and returning the remaining text safe to write to the terminal.
  String process(String chunk, {required void Function(Uri uri) onUrl}) {
    final nonce = expectedNonce;
    if (nonce == null || nonce.isEmpty) return chunk;
    final input = _pending.isEmpty ? chunk : '$_pending$chunk';
    _pending = '';
    if (!input.contains('\x1b')) return input;

    final out = StringBuffer();
    var cursor = 0;
    while (cursor < input.length) {
      final esc = input.indexOf('\x1b', cursor);
      if (esc < 0) {
        out.write(input.substring(cursor));
        break;
      }
      if (esc > cursor) {
        out.write(input.substring(cursor, esc));
      }
      final remaining = input.length - esc;
      if (remaining < _oscHeader.length) {
        final tail = input.substring(esc);
        if (_oscHeader.startsWith(tail)) {
          _pending = tail;
          break;
        }
        out.writeCharCode(0x1b);
        cursor = esc + 1;
        continue;
      }
      if (!input.startsWith(_oscHeader, esc)) {
        out.writeCharCode(0x1b);
        cursor = esc + 1;
        continue;
      }

      final payloadStart = esc + _oscHeader.length;
      final bel = input.indexOf('\x07', payloadStart);
      final st = input.indexOf('\x1b\\', payloadStart);
      final int termStart;
      final int termEnd;
      if (bel >= 0 && (st < 0 || bel < st)) {
        termStart = bel;
        termEnd = bel + 1;
      } else if (st >= 0) {
        termStart = st;
        termEnd = st + 2;
      } else {
        if (remaining <= _maxPendingLength) {
          _pending = input.substring(esc);
          break;
        }
        out.writeCharCode(0x1b);
        cursor = esc + 1;
        continue;
      }

      final payload = input.substring(payloadStart, termStart);
      final sep = payload.indexOf(';');
      if (sep > 0) {
        final frameNonce = payload.substring(0, sep);
        final rawUrl = payload.substring(sep + 1);
        if (_constantTimeEquals(frameNonce, nonce)) {
          final uri = parseSafeAcpAuthUri(rawUrl);
          if (uri != null) {
            onUrl(uri);
          }
          cursor = termEnd;
          continue;
        }
      }
      out.write(input.substring(esc, termEnd));
      cursor = termEnd;
    }
    return out.toString();
  }

  /// Clears any buffered incomplete prefix and returns it.
  String flush() {
    final leftover = _pending;
    _pending = '';
    return leftover;
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}

enum _SignInPhase { starting, running, failed, unavailable }

/// Full-screen terminal that runs one interactive sign-in and pops with
/// `true` after a zero exit status or when the user taps Done.
class AcpSignInTerminalScreen extends StatefulWidget {
  /// Creates the sign-in terminal.
  const AcpSignInTerminalScreen({
    required this.launch,
    required this.start,
    this.cancelled,
    this.browserNonce,
    this.createBrowserSession,
    this.terminalTheme,
    this.fontFamily,
    this.fontSize,
    this.tapToShowKeyboard = true,
    this.snippets = const <KeyboardToolbarSnippet>[],
    this.snippetFolders = const <KeyboardToolbarSnippetFolder>[],
    this.snippetKeyTokensReady = false,
    this.onLoadSnippets,
    super.key,
  });

  /// The login being run.
  final AcpTerminalAuthLaunch launch;

  /// Starts the interactive process.
  final AcpSignInProcessStarter start;

  /// Revokes both pending and subsequent browser launches before disposal.
  final bool Function()? cancelled;

  /// Optional per-session nonce authenticating browser-open OSC sequences from
  /// the remote `$BROWSER`/`open`/`xdg-open` shim.
  final String? browserNonce;

  /// Optional factory creating a fresh browser sign-in session for each
  /// terminal attempt, providing device browser launches and automatic SSH
  /// loopback forwarding for OAuth callbacks.
  final AcpSignInBrowserSessionFactory? createBrowserSession;

  /// Optional user terminal theme matching the normal terminal screen.
  final TerminalThemeData? terminalTheme;

  /// Optional user terminal font family matching the normal terminal screen.
  final String? fontFamily;

  /// Optional user terminal font size matching the normal terminal screen.
  final double? fontSize;

  /// Whether tapping the terminal opens the mobile soft keyboard.
  final bool tapToShowKeyboard;

  /// Saved snippets available from the keyboard toolbar paste menu.
  final List<KeyboardToolbarSnippet> snippets;

  /// Saved snippet folders available from the keyboard toolbar paste menu.
  final List<KeyboardToolbarSnippetFolder> snippetFolders;

  /// Whether stored snippets are upgraded for `{key:...}` / `{delay:...}`
  /// tokens. Updated whenever [onLoadSnippets] refreshes snippets.
  final bool snippetKeyTokensReady;

  /// Optional lazy loader invoked when the user opens the paste/snippets menu.
  final AcpSignInSnippetLoader? onLoadSnippets;

  @override
  State<AcpSignInTerminalScreen> createState() =>
      _AcpSignInTerminalScreenState();
}

const _defaultSignInTerminalFontSize = 14.0;
const _maxLinkScanCarry = 2048;
final _oscHyperlinkPattern = RegExp(r'\x1b\]8;[^;\x07\x1b]*;([^\x07\x1b]*)');
final _escapeSequencePattern = RegExp(
  r'\x1b\][\s\S]*?(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]|\x1b[@-_]',
);
final _urlPattern = RegExp(r'''https?://[^\s<>"'`\x00-\x1f\x7f]+''');
final _trailingUrlPunctuation = RegExp(r'[.,;:!?)\]}>]+$');

class _AcpSignInTerminalScreenState extends State<AcpSignInTerminalScreen> {
  final _terminal = Terminal(maxLines: 5000);
  final _terminalViewKey = GlobalKey<MonkeyTerminalViewState>(
    debugLabel: 'acp-sign-in-terminal',
  );
  final _terminalController = TerminalController();
  final _terminalScrollController = ScrollController();
  final _terminalFocus = FocusNode(debugLabel: 'acp-sign-in-terminal');
  final _terminalTextInputController = TerminalTextInputHandlerController();
  final _toolbar = KeyboardToolbarController();
  final _hyperlinkTracker = TerminalHyperlinkTracker();
  final ValueNotifier<({double scale, double fontSize})?>
  _pinchPreviewNotifier = ValueNotifier<({double scale, double fontSize})?>(
    null,
  );
  ByteConversionSink? _decodeSink;
  AcpSignInProcess? _process;
  AcpAuthBrowserSession? _browserSession;
  StreamSubscription<List<int>>? _outputSubscription;
  var _phase = _SignInPhase.starting;
  var _attempt = 0;
  int? _exitStatus;
  String? _link;
  var _linkScanCarry = '';
  var _closed = false;

  bool get _inactive => _closed || widget.cancelled?.call() == true;
  int _lastObservedTerminalBufferRevision = -1;
  bool _isUsingAltBuffer = false;
  bool _terminalReportsMouseWheel = false;
  bool _detectedSensitiveKeyboardPrompt = false;
  BufferLine? _sensitivePromptStartLine;
  String? _sensitivePromptPrefix;
  bool _sensitivePromptAltBuffer = false;
  bool _keyboardVisibilityRebuildScheduled = false;
  double? _sessionFontSizeOverride;
  double? _pinchBaseFontSize;
  double? _pinchFontSize;
  double? _lastPinchScale;
  bool _isPinchZooming = false;
  TextStyle? _terminalStyleSource;
  TerminalStyle? _terminalStyle;
  late List<KeyboardToolbarSnippet> _snippets;
  late List<KeyboardToolbarSnippetFolder> _snippetFolders;
  late bool _snippetKeyTokensReady;
  var _loadingSnippets = false;
  var _snippetSequenceRun = 0;
  var _userInputGeneration = 0;
  String? _pendingTerminalLinkTap;
  int? _pendingTerminalLinkTapPointer;
  Offset? _pendingTerminalLinkTapDownPosition;
  Duration? _pendingTerminalLinkTapDownTimestamp;
  bool _terminalLinkTapOpenedByPointer = false;
  int? _pendingTerminalMouseTapPointer;
  Offset? _pendingTerminalMouseTapDownPosition;
  Duration? _pendingTerminalMouseTapDownTimestamp;
  bool _pendingTerminalMouseTapHadSelection = false;
  int? _pendingTerminalDoubleTapPointer;
  Offset? _pendingTerminalDoubleTapDownPosition;
  Duration? _pendingTerminalDoubleTapDownTimestamp;
  Offset? _lastTerminalTapPosition;
  Duration? _lastTerminalTapTimestamp;
  int? _terminalDoubleTapConsumedPointer;
  late AcpSignInBrowserOscFilter _browserOscFilter;
  final Set<String> _autoOpenedUrls = <String>{};

  @override
  void initState() {
    super.initState();
    _snippets = widget.snippets;
    _snippetFolders = widget.snippetFolders;
    _snippetKeyTokensReady = widget.snippetKeyTokensReady;
    _browserOscFilter = AcpSignInBrowserOscFilter(widget.browserNonce);
    _hyperlinkTracker.attach(_terminal);
    _terminal
      ..onOutput = _sendText
      ..onPrivateOSC = _hyperlinkTracker.handlePrivateOsc
      ..addListener(_onTerminalStateChanged)
      ..onResize = (columns, rows, _, _) {
        _process?.resize(columns, rows);
      };
    _terminalTextInputController.addListener(
      _handleTerminalKeyboardVisibilityChanged,
    );
    if (widget.onLoadSnippets != null) {
      unawaited(_refreshSnippets());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_run()));
  }

  @override
  void dispose() {
    _closed = true;
    _snippetSequenceRun++;
    _sensitivePromptStartLine = null;
    _sensitivePromptPrefix = null;
    _stopProcess();
    _closeBrowserSession();
    _terminal.removeListener(_onTerminalStateChanged);
    _terminalTextInputController.removeListener(
      _handleTerminalKeyboardVisibilityChanged,
    );
    _hyperlinkTracker.reset(keepTerminalReference: false);
    _terminalController.dispose();
    _terminalScrollController.dispose();
    _terminalTextInputController.dispose();
    _pinchPreviewNotifier.dispose();
    _terminalFocus.dispose();
    _toolbar.dispose();
    super.dispose();
  }

  bool get _isMobilePlatform {
    final platform = Theme.of(context).platform;
    return platform == TargetPlatform.iOS || platform == TargetPlatform.android;
  }

  bool get _hasActiveSystemSelection {
    final selection = _terminalController.selection;
    return selection != null && !selection.isCollapsed;
  }

  BufferLine? _currentWrappedLineStartLine() {
    final buffer = _terminal.buffer;
    var row = buffer.absoluteCursorY;
    if (row < 0 || row >= buffer.height) return null;
    while (row > 0 && buffer.lines[row].isWrapped) {
      row--;
    }
    return buffer.lines[row];
  }

  void _onTerminalStateChanged() {
    if (!mounted || _closed) return;
    final bufferRevision = _terminal.bufferRevision;
    if (bufferRevision == _lastObservedTerminalBufferRevision) return;
    _lastObservedTerminalBufferRevision = bufferRevision;

    final isUsingAltBuffer = _terminal.isUsingAltBuffer;
    final terminalReportsMouseWheel = _terminal.mouseMode.reportScroll;
    final scrollPolicyChanged = didTerminalScrollPolicyChange(
      previousIsUsingAltBuffer: _isUsingAltBuffer,
      nextIsUsingAltBuffer: isUsingAltBuffer,
      previousReportsMouseWheel: _terminalReportsMouseWheel,
      nextReportsMouseWheel: terminalReportsMouseWheel,
    );
    final promptTextBeforeCursor = _isMobilePlatform
        ? terminalSensitivePromptTextBeforeCursor(_terminal)
        : null;
    final detectedSensitiveKeyboardPrompt =
        _isMobilePlatform &&
        terminalCursorMayFollowSensitivePrompt(_terminal) &&
        terminalTextLooksLikeSensitiveInputPrompt(
          promptTextBeforeCursor,
          stripEscapeSequences: false,
        );
    final currentStartLine = _isMobilePlatform
        ? _currentWrappedLineStartLine()
        : null;
    // Keep sensitive-input protection latched while masked output (such as
    // `Password: ***`) is echoed on the same prompt line; submission or
    // overwriting the line with a different prompt clears it.
    final promptPrefix = _sensitivePromptPrefix;
    final matchesLatchedPrefix =
        promptTextBeforeCursor == null ||
        (promptPrefix != null &&
            promptTextBeforeCursor.startsWith(promptPrefix));
    final retainLatchedSensitivePrompt =
        _isMobilePlatform &&
        _detectedSensitiveKeyboardPrompt &&
        isUsingAltBuffer == _sensitivePromptAltBuffer &&
        currentStartLine != null &&
        identical(currentStartLine, _sensitivePromptStartLine) &&
        matchesLatchedPrefix;
    final nextSensitiveKeyboardPrompt =
        detectedSensitiveKeyboardPrompt || retainLatchedSensitivePrompt;
    if (detectedSensitiveKeyboardPrompt) {
      _sensitivePromptStartLine = currentStartLine;
      _sensitivePromptPrefix = promptTextBeforeCursor;
      _sensitivePromptAltBuffer = isUsingAltBuffer;
    } else if (!nextSensitiveKeyboardPrompt) {
      _sensitivePromptStartLine = null;
      _sensitivePromptPrefix = null;
    }
    final sensitiveChanged =
        nextSensitiveKeyboardPrompt != _detectedSensitiveKeyboardPrompt;
    if (!scrollPolicyChanged && !sensitiveChanged) return;

    setState(() {
      if (scrollPolicyChanged) {
        _isUsingAltBuffer = isUsingAltBuffer;
        _terminalReportsMouseWheel = terminalReportsMouseWheel;
      }
      if (sensitiveChanged) {
        _detectedSensitiveKeyboardPrompt = nextSensitiveKeyboardPrompt;
      }
    });
  }

  void _clearDetectedSensitiveKeyboardPromptAfterInput(String text) {
    if (!_detectedSensitiveKeyboardPrompt ||
        (!text.contains('\r') &&
            !text.contains('\n') &&
            !text.contains('\x03') &&
            !text.contains('\x04'))) {
      return;
    }
    _sensitivePromptStartLine = null;
    _sensitivePromptPrefix = null;
    if (!mounted) {
      _detectedSensitiveKeyboardPrompt = false;
      return;
    }
    setState(() => _detectedSensitiveKeyboardPrompt = false);
  }

  void _handleTerminalKeyboardVisibilityChanged() {
    if (_keyboardVisibilityRebuildScheduled || !mounted) return;
    _keyboardVisibilityRebuildScheduled = true;
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        _keyboardVisibilityRebuildScheduled = false;
        if (mounted) setState(() {});
      })
      ..ensureVisualUpdate();
  }

  void _stopProcess() {
    unawaited(_outputSubscription?.cancel());
    _outputSubscription = null;
    _decodeSink?.close();
    _decodeSink = null;
    _process?.close();
    _process = null;
  }

  void _closeBrowserSession({
    Duration drain = const Duration(milliseconds: 1500),
  }) {
    final session = _browserSession;
    _browserSession = null;
    if (session != null) {
      unawaited(session.close(drain: drain));
    }
  }

  Future<void> _run() async {
    if (_inactive) return;
    final attempt = ++_attempt;
    _stopProcess();
    final previousBrowserSession = _browserSession;
    _browserSession = null;
    _browserOscFilter = AcpSignInBrowserOscFilter(widget.browserNonce);
    _autoOpenedUrls.clear();
    _hyperlinkTracker.reset();
    _linkScanCarry = '';
    _snippetSequenceRun++;
    _sensitivePromptStartLine = null;
    _sensitivePromptPrefix = null;
    setState(() {
      _phase = _SignInPhase.starting;
      _exitStatus = null;
      _link = null;
      _detectedSensitiveKeyboardPrompt = false;
    });
    if (previousBrowserSession != null) {
      await previousBrowserSession.close(drain: Duration.zero);
    }
    if (_inactive || attempt != _attempt) return;
    final AcpSignInProcess process;
    try {
      process = await widget.start(
        columns: _terminal.viewWidth,
        rows: _terminal.viewHeight,
      );
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'acp.auth',
        'terminal_start_failed',
        fields: {'errorType': error.runtimeType},
      );
      if (!mounted || attempt != _attempt) return;
      setState(() => _phase = _SignInPhase.unavailable);
      return;
    }
    if (_inactive || attempt != _attempt) {
      process.close();
      return;
    }
    _browserSession = widget.createBrowserSession?.call();
    _process = process;
    _decodeSink = const Utf8Decoder(allowMalformed: true)
        .startChunkedConversion(_TerminalWriterSink(_onDecodedOutput));
    _outputSubscription = process.output.listen(
      (bytes) => _decodeSink?.addSlice(bytes, 0, bytes.length, false),
      onDone: _flushOutputBuffers,
    );
    setState(() => _phase = _SignInPhase.running);
    DiagnosticsLogService.instance.info('acp.auth', 'terminal_started');
    final status = await process.exitStatus;
    if (_inactive || attempt != _attempt || !mounted) return;
    _flushOutputBuffers();
    DiagnosticsLogService.instance.info(
      'acp.auth',
      'terminal_exited',
      fields: {'succeeded': status == 0, 'hasStatus': status != null},
    );
    if (status == 0) {
      _closed = true;
      _stopProcess();
      _closeBrowserSession();
      AcpLaunchScope.complete(context, true);
      return;
    }
    _terminalFocus.unfocus();
    setState(() {
      _phase = _SignInPhase.failed;
      _exitStatus = status;
    });
  }

  void _flushOutputBuffers() {
    if (_inactive) return;
    final trailing = _browserOscFilter.flush();
    if (trailing.isEmpty) return;
    _terminal.write(trailing);
    _scanForLink(trailing);
  }

  void _onDecodedOutput(String text) {
    if (_inactive) return;
    final visible = _browserOscFilter.process(
      text,
      onUrl: _onInterceptedBrowserUrl,
    );
    if (visible.isEmpty) return;
    _terminal.write(visible);
    _scanForLink(visible);
  }

  void _onInterceptedBrowserUrl(Uri uri) {
    if (_inactive) return;
    final urlText = uri.toString();
    if (urlText != _link && mounted) {
      setState(() => _link = urlText);
    }
    if (!_autoOpenedUrls.add(urlText)) return;
    _openBrowserUri(uri);
  }

  void _openBrowserUri(Uri uri) {
    if (_inactive) return;
    var browserSession = _browserSession;
    if (browserSession == null || browserSession.isClosed) {
      browserSession = widget.createBrowserSession?.call();
      _browserSession = browserSession;
    }
    if (browserSession != null) {
      unawaited(browserSession.openUrl(uri, cancelled: widget.cancelled));
      return;
    }
    unawaited(launchUrl(uri, mode: LaunchMode.externalApplication));
  }

  /// Remembers the most recent http(s) link the login printed, so a device
  /// or OAuth URL can be opened on this phone. Never logged or stored.
  void _scanForLink(String text) {
    final scan = '$_linkScanCarry$text';
    String? found;
    for (final match in _oscHyperlinkPattern.allMatches(scan)) {
      // A hyperlink target is agent-controlled; only a whole web address
      // counts, not one embedded in another scheme.
      final target = match.group(1);
      if (target != null && acpSignInWebLink(target) != null) found = target;
    }
    final plain = scan.replaceAll(_escapeSequencePattern, '');
    for (final match in _urlPattern.allMatches(plain)) {
      found = match.group(0)!.replaceFirst(_trailingUrlPunctuation, '');
    }
    _linkScanCarry = scan.length <= _maxLinkScanCarry
        ? scan
        : scan.substring(scan.length - _maxLinkScanCarry);
    if (found != null && found != _link && mounted) {
      setState(() => _link = found);
    }
  }

  void _sendText(String text) {
    if (_inactive) return;
    _clearDetectedSensitiveKeyboardPromptAfterInput(text);
    _process?.write(utf8.encode(text));
  }

  void _handleTerminalUserInput() {
    _userInputGeneration++;
    if (!_terminalScrollController.hasClients) return;
    final position = _terminalScrollController.position;
    if ((position.maxScrollExtent - position.pixels).abs() > 1) {
      _terminalScrollController.jumpTo(position.maxScrollExtent);
    }
  }

  void _handleKeyboardToolbarKeyPressed() {
    _handleTerminalUserInput();
    _terminalTextInputController.clearImeBuffer();
  }

  Future<void> _paste() async {
    if (_inactive) return;
    final process = _process;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null ||
        text.isEmpty ||
        !mounted ||
        _inactive ||
        !identical(_process, process)) {
      return;
    }
    _terminal.paste(text);
    _handleTerminalUserInput();
    _terminalTextInputController.clearImeBuffer();
  }

  Future<void> _pasteSnippet(KeyboardToolbarSnippet selectedSnippet) async {
    if (_inactive ||
        _phase != _SignInPhase.running ||
        selectedSnippet.command.isEmpty) {
      return;
    }
    final parsedSequence = _snippetKeyTokensReady
        ? parseSnippetKeySequence(selectedSnippet.command)
        : SnippetKeySequence.literal(selectedSnippet.command);
    if (parsedSequence.errors.isNotEmpty) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(SnackBar(content: Text(parsedSequence.errors.first)));
      }
      return;
    }

    final attemptBeforePrompt = _attempt;
    final substitution = await promptSnippetVariables(
      context,
      snippetName: selectedSnippet.name,
      command: selectedSnippet.command,
    );
    if (!mounted || _inactive) {
      return;
    }
    if (substitution == null || substitution.hadVariableSubstitution) {
      _terminalFocus.requestFocus();
    }
    if (_phase != _SignInPhase.running || _attempt != attemptBeforePrompt) {
      return;
    }
    if (substitution == null || substitution.command.isEmpty) {
      return;
    }

    final sequence = parsedSequence.withVariables(substitution.values);
    _handleTerminalUserInput();
    _terminalTextInputController.clearImeBuffer();
    _terminalController.clearSelection();
    if (sequence.hasActions) {
      final run = ++_snippetSequenceRun;
      final inputGeneration = _userInputGeneration;
      final process = _process;
      final outcome = await sendSnippetKeySequence(
        _terminal,
        sequence,
        canContinue: () =>
            mounted &&
            !_inactive &&
            _phase == _SignInPhase.running &&
            identical(_process, process) &&
            run == _snippetSequenceRun &&
            inputGeneration == _userInputGeneration,
      );
      if (outcome == SnippetSendOutcome.stopped &&
          mounted &&
          !_inactive &&
          run == _snippetSequenceRun) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(
              inputGeneration == _userInputGeneration
                  ? 'Snippet stopped: sign-in terminal ended.'
                  : 'Snippet stopped: other input went to the terminal.',
            ),
          ),
        );
      }
      return;
    }
    _terminal.paste(sequence.plainText);
  }

  Future<void> _refreshSnippets() async {
    final loader = widget.onLoadSnippets;
    if (loader == null || _loadingSnippets) return;
    _loadingSnippets = true;
    try {
      final loaded = await loader();
      if (!mounted) return;
      setState(() {
        _snippets = loaded.snippets;
        _snippetFolders = loaded.folders;
        _snippetKeyTokensReady = loaded.keyTokensReady;
      });
    } on Object {
      // Snippet loading is best-effort for the sign-in terminal.
    } finally {
      _loadingSnippets = false;
    }
  }

  void _handleTerminalLinkTapDown(TapDownDetails _, CellOffset _) {
    _terminalTextInputController.suppressNextTouchKeyboardRequest();
  }

  void _handleTerminalGestureLinkTap(String link) {
    if (_terminalLinkTapOpenedByPointer) {
      _terminalLinkTapOpenedByPointer = false;
      return;
    }
    _clearPendingTerminalLinkTap();
    _openLink(link);
  }

  void _handleTerminalPointerDown(PointerDownEvent event) {
    _handleTerminalLinkPointerDown(event);
    _handleTerminalDoubleTapPointerDown(
      event,
      allowDoubleTap: _pendingTerminalLinkTap == null,
    );
    _handleTerminalMouseTapPointerDown(
      event,
      allowTap:
          _pendingTerminalLinkTap == null &&
          _terminalDoubleTapConsumedPointer != event.pointer,
    );
  }

  void _handleTerminalPointerMove(PointerMoveEvent event) {
    if (!mounted) return;
    _handleTerminalLinkPointerMove(event);
    _handleTerminalDoubleTapPointerMove(event);
    _handleTerminalMouseTapPointerMove(event);
  }

  void _handleTerminalPointerUp(PointerUpEvent event) {
    if (!mounted) return;
    if (!_handleTerminalLinkPointerUp(event)) {
      _handleTerminalDoubleTapPointerUp(event);
      _handleTerminalMouseTapPointerUp(event);
    } else {
      _clearPendingTerminalMouseTap(event.pointer);
      _clearLastTerminalTap();
    }
  }

  void _handleTerminalPointerCancel(PointerCancelEvent event) {
    if (!mounted) return;
    if (_pendingTerminalLinkTapPointer == event.pointer) {
      _clearPendingTerminalLinkTap();
    }
    _handleTerminalDoubleTapPointerCancel(event);
    _clearPendingTerminalMouseTap(event.pointer);
  }

  void _handleTerminalLinkPointerDown(PointerDownEvent event) {
    _clearPendingTerminalLinkTap();
    _terminalLinkTapOpenedByPointer = false;
    if (event.kind != PointerDeviceKind.touch) return;
    final terminalViewState = _terminalViewKey.currentState;
    if (terminalViewState == null) return;
    final localPosition = terminalViewState.renderTerminal.globalToLocal(
      event.position,
    );
    final offset = terminalViewState.renderTerminal.getCellOffset(
      localPosition,
    );
    final link = _resolveTerminalLinkTap(offset);
    if (link == null) return;
    _terminalTextInputController.suppressNextTouchKeyboardRequest();
    _pendingTerminalLinkTap = link;
    _pendingTerminalLinkTapPointer = event.pointer;
    _pendingTerminalLinkTapDownPosition = event.position;
    _pendingTerminalLinkTapDownTimestamp = event.timeStamp;
  }

  void _handleTerminalLinkPointerMove(PointerMoveEvent event) {
    if (_pendingTerminalLinkTapPointer != event.pointer) return;
    final downPosition = _pendingTerminalLinkTapDownPosition;
    if (downPosition != null &&
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingTerminalLinkTap();
    }
  }

  bool _handleTerminalLinkPointerUp(PointerUpEvent event) {
    if (event.kind != PointerDeviceKind.touch) return false;
    final pendingLink = _pendingTerminalLinkTap;
    final downPosition = _pendingTerminalLinkTapDownPosition;
    final downTimestamp = _pendingTerminalLinkTapDownTimestamp;
    if (pendingLink == null ||
        _pendingTerminalLinkTapPointer != event.pointer ||
        downPosition == null ||
        downTimestamp == null ||
        event.timeStamp - downTimestamp > kLongPressTimeout ||
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingTerminalLinkTap();
      return pendingLink != null;
    }
    _clearPendingTerminalLinkTap();
    _terminalLinkTapOpenedByPointer = true;
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _terminalLinkTapOpenedByPointer = false,
    );
    _openLink(pendingLink);
    return true;
  }

  void _clearPendingTerminalLinkTap() {
    _pendingTerminalLinkTap = null;
    _pendingTerminalLinkTapPointer = null;
    _pendingTerminalLinkTapDownPosition = null;
    _pendingTerminalLinkTapDownTimestamp = null;
  }

  void _handleTerminalMouseTapPointerDown(
    PointerDownEvent event, {
    required bool allowTap,
  }) {
    _clearPendingTerminalMouseTap();
    final terminalViewState = _terminalViewKey.currentState;
    if (!allowTap ||
        event.buttons != kPrimaryButton ||
        terminalViewState == null ||
        !terminalViewState.leavesTapToParent(event.kind) ||
        !((event.kind == PointerDeviceKind.touch &&
                terminalViewState.shouldSendTerminalTapPointerInput) ||
            terminalViewState.canMoveTerminalPromptCursor)) {
      return;
    }
    _pendingTerminalMouseTapPointer = event.pointer;
    _pendingTerminalMouseTapDownPosition = event.position;
    _pendingTerminalMouseTapDownTimestamp = event.timeStamp;
    _pendingTerminalMouseTapHadSelection = _hasActiveSystemSelection;
  }

  void _handleTerminalMouseTapPointerMove(PointerMoveEvent event) {
    if (_pendingTerminalMouseTapPointer != event.pointer) return;
    final downPosition = _pendingTerminalMouseTapDownPosition;
    if (downPosition != null &&
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingTerminalMouseTap(event.pointer);
    }
  }

  void _handleTerminalMouseTapPointerUp(PointerUpEvent event) {
    if (_terminalDoubleTapConsumedPointer == event.pointer) {
      _clearPendingTerminalMouseTap(event.pointer);
      return;
    }
    final downPosition = _pendingTerminalMouseTapDownPosition;
    final downTimestamp = _pendingTerminalMouseTapDownTimestamp;
    if (_pendingTerminalMouseTapPointer != event.pointer ||
        downPosition == null ||
        downTimestamp == null ||
        event.timeStamp - downTimestamp > kLongPressTimeout ||
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingTerminalMouseTap(event.pointer);
      return;
    }
    final hadSelection = _pendingTerminalMouseTapHadSelection;
    _clearPendingTerminalMouseTap(event.pointer);
    final terminalViewState = _terminalViewKey.currentState;
    if (terminalViewState == null) return;
    if (event.kind == PointerDeviceKind.touch &&
        terminalViewState.sendTerminalPrimaryTap(event.position)) {
      _terminalTextInputController.resetImeForExternalCursorMove();
    } else if (!hadSelection) {
      terminalViewState.moveTerminalPromptCursor(event.position);
    }
  }

  void _clearPendingTerminalMouseTap([int? pointer]) {
    if (pointer != null && _pendingTerminalMouseTapPointer != pointer) return;
    _pendingTerminalMouseTapPointer = null;
    _pendingTerminalMouseTapDownPosition = null;
    _pendingTerminalMouseTapDownTimestamp = null;
    _pendingTerminalMouseTapHadSelection = false;
  }

  void _handleTerminalDoubleTapPointerDown(
    PointerDownEvent event, {
    required bool allowDoubleTap,
  }) {
    if (event.kind != PointerDeviceKind.touch || !allowDoubleTap) {
      _clearPendingTerminalDoubleTap();
      return;
    }
    final lastTapPosition = _lastTerminalTapPosition;
    final lastTapTimestamp = _lastTerminalTapTimestamp;
    final isDoubleTap =
        lastTapPosition != null &&
        lastTapTimestamp != null &&
        event.timeStamp - lastTapTimestamp <= kDoubleTapTimeout &&
        (event.position - lastTapPosition).distance <= kDoubleTapSlop;
    if (isDoubleTap) {
      _terminalDoubleTapConsumedPointer = event.pointer;
      _clearPendingTerminalDoubleTap();
      _clearLastTerminalTap();
      return;
    }
    _pendingTerminalDoubleTapPointer = event.pointer;
    _pendingTerminalDoubleTapDownPosition = event.position;
    _pendingTerminalDoubleTapDownTimestamp = event.timeStamp;
  }

  void _handleTerminalDoubleTapPointerMove(PointerMoveEvent event) {
    if (_pendingTerminalDoubleTapPointer != event.pointer) return;
    final downPosition = _pendingTerminalDoubleTapDownPosition;
    if (downPosition != null &&
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingTerminalDoubleTap();
      _clearLastTerminalTap();
    }
  }

  void _handleTerminalDoubleTapPointerUp(PointerUpEvent event) {
    if (event.kind != PointerDeviceKind.touch) return;
    if (_terminalDoubleTapConsumedPointer == event.pointer) {
      _terminalDoubleTapConsumedPointer = null;
      _clearPendingTerminalDoubleTap();
      return;
    }
    final downPosition = _pendingTerminalDoubleTapDownPosition;
    final downTimestamp = _pendingTerminalDoubleTapDownTimestamp;
    if (_pendingTerminalDoubleTapPointer != event.pointer ||
        downPosition == null ||
        downTimestamp == null ||
        event.timeStamp - downTimestamp > kLongPressTimeout ||
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingTerminalDoubleTap();
      _clearLastTerminalTap();
      return;
    }
    _lastTerminalTapPosition = event.position;
    _lastTerminalTapTimestamp = event.timeStamp;
    _clearPendingTerminalDoubleTap();
  }

  void _handleTerminalDoubleTapPointerCancel(PointerCancelEvent event) {
    if (_pendingTerminalDoubleTapPointer == event.pointer) {
      _clearPendingTerminalDoubleTap();
    }
    if (_terminalDoubleTapConsumedPointer == event.pointer) {
      _terminalDoubleTapConsumedPointer = null;
    }
  }

  void _clearPendingTerminalDoubleTap() {
    _pendingTerminalDoubleTapPointer = null;
    _pendingTerminalDoubleTapDownPosition = null;
    _pendingTerminalDoubleTapDownTimestamp = null;
  }

  void _clearLastTerminalTap() {
    _lastTerminalTapPosition = null;
    _lastTerminalTapTimestamp = null;
  }

  ({
    int startRow,
    String text,
    List<int> rowStarts,
    List<List<int>> columnOffsets,
  })?
  _buildWrappedLineSnapshot(int row) {
    final buffer = _terminal.buffer;
    if (row < 0 || row >= buffer.height) return null;
    var startRow = row;
    while (startRow > 0 && buffer.lines[startRow].isWrapped) {
      startRow--;
    }
    var endRow = row;
    while (endRow + 1 < buffer.height && buffer.lines[endRow + 1].isWrapped) {
      endRow++;
    }
    final builder = StringBuffer();
    final rowStarts = <int>[];
    final columnOffsets = <List<int>>[];
    for (var lineIndex = startRow; lineIndex <= endRow; lineIndex++) {
      rowStarts.add(builder.length);
      final lineSnapshot = buildTerminalLineSnapshot(
        buffer.lines[lineIndex],
        buffer.viewWidth,
        preserveTrailingPadding: lineIndex < endRow,
      );
      builder.write(lineSnapshot.text);
      columnOffsets.add(lineSnapshot.columnOffsets);
    }
    return (
      startRow: startRow,
      text: builder.toString(),
      rowStarts: rowStarts,
      columnOffsets: columnOffsets,
    );
  }

  String? _resolveTerminalLinkTap(CellOffset offset) {
    final isMobile = _isMobilePlatform;
    final candidateOffsets = isMobile
        ? resolveForgivingTerminalTapOffsets(
            offset,
            shownRows: _terminalViewKey.currentState?.renderTerminal.shownRows,
          )
        : <CellOffset>[offset];
    for (final candidateOffset in candidateOffsets) {
      final tracked = _hyperlinkTracker.resolveLinkAt(candidateOffset);
      if (tracked != null && acpSignInWebLink(tracked) != null) {
        return tracked;
      }

      if (_terminal.buffer.height == 0 || _terminal.buffer.viewWidth == 0) {
        continue;
      }
      final row = candidateOffset.y.clamp(0, _terminal.buffer.height - 1);
      final column = candidateOffset.x.clamp(0, _terminal.buffer.viewWidth - 1);
      final line = _terminal.buffer.lines[row];
      if (line.getCodePoint(column) == 0) continue;

      final snapshot = _buildWrappedLineSnapshot(row);
      if (snapshot == null) continue;
      final rowIndex = row - snapshot.startRow;
      if (rowIndex < 0 || rowIndex >= snapshot.columnOffsets.length) continue;
      final rowOffsets = snapshot.columnOffsets[rowIndex];
      if (column >= rowOffsets.length) continue;
      final textOffset = snapshot.rowStarts[rowIndex] + rowOffsets[column];
      final detected = detectTerminalLinkAtTextOffset(
        snapshot.text,
        textOffset,
      );
      if (detected != null) {
        final uriText = detected.uri.toString();
        if (acpSignInWebLink(uriText) != null) return uriText;
      }
    }

    if (isMobile && _terminal.buffer.height > 0) {
      final rowLink = _hyperlinkTracker.resolveLinkOnRow(
        offset.y.clamp(0, _terminal.buffer.height - 1),
      );
      if (rowLink != null && acpSignInWebLink(rowLink) != null) {
        return rowLink;
      }
    }
    return null;
  }

  Widget _buildSelectionContextMenu(
    BuildContext context,
    SelectableRegionState selectableRegionState,
  ) {
    final selection = _terminalController.selection;
    final rawSelection = selection == null
        ? null
        : _terminal.buffer.getText(selection);
    final selectedText = rawSelection == null
        ? null
        : trimTerminalSelectionText(rawSelection);
    final hasSelection = selectedText != null && selectedText.isNotEmpty;
    final items = <ContextMenuButtonItem>[
      if (hasSelection)
        ContextMenuButtonItem(
          type: ContextMenuButtonType.copy,
          onPressed: () {
            selectableRegionState.hideToolbar();
            unawaited(Clipboard.setData(ClipboardData(text: selectedText)));
            _terminalController.clearSelection();
          },
        ),
      if (_phase == _SignInPhase.running)
        ContextMenuButtonItem(
          type: ContextMenuButtonType.paste,
          onPressed: () {
            selectableRegionState.hideToolbar();
            unawaited(_paste());
          },
        ),
    ];
    if (items.isEmpty) return const SizedBox.shrink();
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: selectableRegionState.contextMenuAnchors,
      buttonItems: items,
    );
  }

  TerminalStyle _terminalStyleFrom(TextStyle textStyle) {
    final cached = _terminalStyle;
    if (cached != null && _terminalStyleSource == textStyle) {
      return cached;
    }
    _terminalStyleSource = textStyle;
    return _terminalStyle = TerminalStyle.fromTextStyle(textStyle);
  }

  void _handleTerminalScaleStart(double currentFontSize) {
    _pinchBaseFontSize = currentFontSize;
    _pinchFontSize = currentFontSize;
    _lastPinchScale = 1;
    _isPinchZooming = false;
  }

  void _handleTerminalScaleUpdate(double scale, double currentFontSize) {
    final baseFontSize = _pinchBaseFontSize ?? currentFontSize;
    final displayedFontSize = _pinchFontSize ?? currentFontSize;
    final previousScale = _lastPinchScale ?? 1;
    final nextFontSize = applyTerminalScaleDelta(
      displayedFontSize,
      previousScale,
      scale,
    );
    if (_isPinchZooming && _pinchFontSize == nextFontSize) return;
    _isPinchZooming = true;
    _pinchFontSize = nextFontSize;
    _lastPinchScale = scale;
    _pinchPreviewNotifier.value = (
      scale: nextFontSize / baseFontSize,
      fontSize: nextFontSize,
    );
  }

  void _handleTerminalScaleEnd() {
    final nextFontSize = _pinchFontSize;
    _pinchBaseFontSize = null;
    _pinchFontSize = null;
    _lastPinchScale = null;
    _isPinchZooming = false;
    _pinchPreviewNotifier.value = null;
    if (nextFontSize != null && mounted) {
      setState(() => _sessionFontSizeOverride = nextFontSize);
    }
  }

  void _toggleSystemKeyboard(bool isVisible) {
    if (isVisible) {
      unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
      _terminalFocus.unfocus();
    } else {
      _terminalFocus.requestFocus();
      _terminalTextInputController.requestKeyboard();
    }
  }

  void _openLink(String link) {
    final uri = acpSignInWebLink(link);
    if (uri == null) return;
    _openBrowserUri(uri);
  }

  void _copyLink(String link) {
    unawaited(Clipboard.setData(ClipboardData(text: link)));
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Link copied')));
  }

  void _finishSignIn() {
    _closed = true;
    _attempt++;
    _stopProcess();
    _closeBrowserSession();
    Navigator.of(context).pop(true);
  }

  void _cancel() {
    // Cancellation is a failed sign-in; end the remote login right away.
    _closed = true;
    _attempt++;
    _stopProcess();
    _closeBrowserSession(drain: Duration.zero);
    Navigator.of(context).pop(false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final terminalTheme =
        widget.terminalTheme ??
        TerminalThemes.defaultThemeForBrightness(theme.brightness);
    final keyboardAppearance = terminalTheme.isDark
        ? Brightness.dark
        : Brightness.light;
    final isMobile =
        theme.platform == TargetPlatform.iOS ||
        theme.platform == TargetPlatform.android;
    final running = _phase == _SignInPhase.running;
    final description = widget.launch.method.description?.trim();
    final methodName = widget.launch.method.name.trim();
    final baseFontSize = widget.fontSize ?? _defaultSignInTerminalFontSize;
    final storedFontSize = _sessionFontSizeOverride ?? baseFontSize;
    final fontSize = resolveTerminalFontSize(
      globalFontSize: baseFontSize,
      sessionFontSize: _sessionFontSizeOverride,
    );
    final fontFamily = widget.fontFamily ?? 'monospace';
    final terminalTextStyle = _terminalStyleFrom(
      resolveMonospaceTextStyle(
        fontFamily,
        platform: theme.platform,
        fontSize: fontSize,
      ),
    );
    final isKeyboardVisible =
        isMobile &&
        (_terminalTextInputController.isKeyboardVisible ||
            MediaQuery.viewInsetsOf(context).bottom > 0);

    Widget terminal = MonkeyTerminalView(
      _terminal,
      key: _terminalViewKey,
      controller: _terminalController,
      scrollController: _terminalScrollController,
      resolveLinkTap: _resolveTerminalLinkTap,
      onLinkTapDown: _handleTerminalLinkTapDown,
      onLinkTap: _handleTerminalGestureLinkTap,
      suppressLongPressDragSelection: isMobile,
      useSystemSelection: isMobile,
      systemSelectionContextMenuBuilder: _buildSelectionContextMenu,
      focusNode: _terminalFocus,
      cursorFocusNode: isMobile ? _terminalFocus : null,
      theme: terminalTheme.toXtermTheme(),
      textStyle: terminalTextStyle,
      padding: terminalViewportPadding,
      keyboardAppearance: keyboardAppearance,
      deleteDetection: !isMobile,
      readOnly: !running,
      autofocus: running && !isMobile,
      hardwareKeyboardOnly: isMobile,
      simulateScroll: shouldUseSyntheticAltBufferScrollFallback(
        isUsingAltBuffer: _isUsingAltBuffer,
        terminalReportsMouseWheel: _terminalReportsMouseWheel,
        isAgentToolActive: true,
      ),
      touchScrollToTerminal: shouldRouteTouchScrollToTerminal(
        isMobile: isMobile,
        isUsingAltBuffer: _isUsingAltBuffer,
        terminalReportsMouseWheel: _terminalReportsMouseWheel,
        isAgentToolActive: true,
      ),
      onPasteText: _paste,
      onUserInput: _handleTerminalUserInput,
      onPromptCursorMove:
          _terminalTextInputController.resetImeForExternalCursorMove,
    );
    if (isMobile) {
      terminal = Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: _handleTerminalPointerDown,
        onPointerMove: _handleTerminalPointerMove,
        onPointerUp: _handleTerminalPointerUp,
        onPointerCancel: _handleTerminalPointerCancel,
        child: terminal,
      );
      terminal = TextSelectionTheme(
        data: TextSelectionTheme.of(context).copyWith(
          selectionColor: terminalTheme.readableSelection,
          selectionHandleColor: terminalTheme.cursor,
        ),
        child: terminal,
      );
      final mobileTerminalView =
          ValueListenableBuilder<({double scale, double fontSize})?>(
            valueListenable: _pinchPreviewNotifier,
            child: terminal,
            builder: (context, preview, child) => Stack(
              fit: StackFit.expand,
              children: [
                ClipRect(
                  child: Transform.scale(
                    scale: preview?.scale ?? 1.0,
                    child: child,
                  ),
                ),
                if (preview != null)
                  Positioned(
                    top: 12,
                    right: 12,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHigh.withValues(
                          alpha: 0.92,
                        ),
                        borderRadius: BorderRadius.circular(
                          FluttyTheme.radiusSm,
                        ),
                        border: Border.all(color: scheme.outlineVariant),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        child: Text(
                          '${preview.fontSize.toStringAsFixed(0)} pt',
                          style: FluttyTheme.monoStyle.copyWith(
                            color: scheme.onSurface,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
      terminal = TerminalTextInputHandler(
        terminal: _terminal,
        focusNode: _terminalFocus,
        controller: _terminalTextInputController,
        keyboardAppearance: keyboardAppearance,
        onUserInput: _handleTerminalUserInput,
        onPasteText: _paste,
        resolveTextBeforeCursor: () => terminalTextBeforeCursor(_terminal),
        sensitiveInput: _detectedSensitiveKeyboardPrompt,
        readOnly: !running,
        tapToShowKeyboard: widget.tapToShowKeyboard && running,
        showKeyboardOnFocus: false,
        resolveTerminalKeyModifiers: () => (
          ctrl: _toolbar.isCtrlActive,
          alt: _toolbar.isAltActive,
          shift: _toolbar.isShiftActive,
        ),
        consumeTerminalKeyModifiers: _toolbar.consumeOneShot,
        applyTerminalTextInputModifiers: _toolbar.applySystemKeyboardModifiers,
        hasActiveToolbarModifier: () =>
            _toolbar.isCtrlActive || _toolbar.isAltActive,
        child: TerminalPinchZoomGestureHandler(
          onPinchStart: () => _handleTerminalScaleStart(storedFontSize),
          onPinchUpdate: (scale) =>
              _handleTerminalScaleUpdate(scale, storedFontSize),
          onPinchEnd: _handleTerminalScaleEnd,
          child: mobileTerminalView,
        ),
      );
    }

    return Scaffold(
      backgroundColor: terminalTheme.background,
      appBar: VerticalBarAppBar(
        AppBar(
          leading: IconButton(
            tooltip: 'Cancel sign-in',
            icon: const Icon(Icons.close),
            onPressed: _cancel,
          ),
          titleSpacing: 0,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Sign in to ${widget.launch.providerLabel}',
                style: FluttyTheme.displayMono(fontSize: 16),
                overflow: TextOverflow.ellipsis,
              ),
              if (methodName.isNotEmpty)
                Text(
                  methodName,
                  style: FluttyTheme.monoStyle.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
            ],
          ),
          actions: [
            if (isMobile && running)
              IconButton(
                tooltip: isKeyboardVisible ? 'Hide keyboard' : 'Show keyboard',
                icon: Icon(
                  isKeyboardVisible ? Icons.keyboard_hide : Icons.keyboard,
                ),
                onPressed: () => _toggleSystemKeyboard(isKeyboardVisible),
              ),
            if (running)
              TextButton(onPressed: _finishSignIn, child: const Text('Done')),
          ],
        ),
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ColoredBox(
            color: scheme.surfaceContainerHigh,
            child: SafeArea(
              top: false,
              bottom: false,
              child: _SignInStatusBanner(
                phase: _phase,
                exitStatus: _exitStatus,
                touchInput: isMobile,
                onRetry: () => unawaited(_run()),
              ),
            ),
          ),
          if (description != null && description.isNotEmpty)
            ColoredBox(
              color: theme.scaffoldBackgroundColor,
              child: SafeArea(
                top: false,
                bottom: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    FluttyTheme.spacingMd,
                    FluttyTheme.spacingSm,
                    FluttyTheme.spacingMd,
                    FluttyTheme.spacingSm,
                  ),
                  child: Text(
                    description,
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ),
          Expanded(
            child: ColoredBox(
              color: terminalTheme.background,
              child: SafeArea(top: false, bottom: false, child: terminal),
            ),
          ),
          if (_link case final link?)
            ColoredBox(
              color: scheme.surfaceContainerHigh,
              child: SafeArea(
                top: false,
                bottom: false,
                child: _SignInLinkBar(
                  link: link,
                  onOpen: () => _openLink(link),
                  onCopy: () => _copyLink(link),
                ),
              ),
            ),
          if (isMobile && running)
            KeyboardToolbar(
              controller: _toolbar,
              terminal: _terminal,
              onKeyPressed: _handleKeyboardToolbarKeyPressed,
              onPasteRequested: _paste,
              onPasteMenuOpened: widget.onLoadSnippets == null
                  ? null
                  : () => unawaited(_refreshSnippets()),
              onSnippetPasteRequested: (snippet) =>
                  unawaited(_pasteSnippet(snippet)),
              snippets: _snippets,
              snippetFolders: _snippetFolders,
              terminalFocusNode: _terminalFocus,
            )
          else
            SizedBox(height: MediaQuery.paddingOf(context).bottom),
        ],
      ),
    );
  }
}

/// Adapts a chunked UTF-8 decoder to the terminal writer.
final class _TerminalWriterSink implements Sink<String> {
  _TerminalWriterSink(this._write);

  final void Function(String text) _write;

  @override
  void add(String data) {
    if (data.isNotEmpty) _write(data);
  }

  @override
  void close() {}
}

/// Status strip in the chat banner's voice: icon plus lowercase mono label.
class _SignInStatusBanner extends StatelessWidget {
  const _SignInStatusBanner({
    required this.phase,
    required this.exitStatus,
    required this.touchInput,
    required this.onRetry,
  });

  final _SignInPhase phase;
  final int? exitStatus;
  final bool touchInput;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final failed =
        phase == _SignInPhase.failed || phase == _SignInPhase.unavailable;
    final (message, icon) = switch (phase) {
      _SignInPhase.starting => ('opening terminal on host', Icons.link),
      _SignInPhase.running => (
        touchInput
            ? 'sign-in running · tap to type'
            : 'sign-in running · closes when done',
        Icons.login,
      ),
      _SignInPhase.failed => (
        exitStatus == null
            ? 'sign-in ended without reporting success'
            : 'sign-in exited with status $exitStatus',
        Icons.error_outline,
      ),
      _SignInPhase.unavailable => (
        'couldn’t open a terminal on this host',
        Icons.error_outline,
      ),
    };
    return Semantics(
      container: true,
      liveRegion: true,
      label: message,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          border: Border(bottom: BorderSide(color: scheme.outlineVariant)),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: FluttyTheme.spacingMd,
              vertical: FluttyTheme.spacingXs,
            ),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 18,
                  color: failed ? scheme.error : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          message,
                          style: FluttyTheme.monoStyle.copyWith(
                            color: failed ? scheme.error : scheme.onSurface,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (!failed) ...[
                        const SizedBox(width: FluttyTheme.spacingSm),
                        CursorBlock(color: scheme.onSurface, size: 10),
                      ],
                    ],
                  ),
                ),
                if (failed)
                  TextButton(
                    onPressed: onRetry,
                    child: const Text('Run again'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The most recent link the login printed, ready to open on this device.
class _SignInLinkBar extends StatelessWidget {
  const _SignInLinkBar({
    required this.link,
    required this.onOpen,
    required this.onCopy,
  });

  final String link;
  final VoidCallback onOpen;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        border: Border(top: BorderSide(color: scheme.outlineVariant)),
      ),
      child: Padding(
        padding: const EdgeInsets.only(
          left: FluttyTheme.spacingMd,
          right: FluttyTheme.spacingXs,
        ),
        child: Row(
          children: [
            Icon(Icons.link, size: 18, color: scheme.onSurfaceVariant),
            const SizedBox(width: FluttyTheme.spacingSm),
            Expanded(
              child: Text(
                link,
                key: const ValueKey('acp-sign-in-link'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.monoStyle.copyWith(
                  color: scheme.onSurface,
                  fontSize: 12,
                ),
              ),
            ),
            IconButton(
              tooltip: 'Copy link',
              icon: const Icon(Icons.copy_rounded, size: 18),
              color: scheme.onSurfaceVariant,
              onPressed: onCopy,
            ),
            TextButton.icon(
              onPressed: onOpen,
              icon: const Icon(Icons.open_in_new, size: 18),
              label: const Text('Open'),
            ),
          ],
        ),
      ),
    );
  }
}
