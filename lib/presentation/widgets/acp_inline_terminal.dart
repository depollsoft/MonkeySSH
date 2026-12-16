/// Miniature interactive terminal rendered inline inside a native chat thread
/// for leading `!` shell commands.
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart' hide TerminalThemes;

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart'
    show TerminalThemeData, legibleColor;
import '../../domain/models/terminal_themes.dart';
import '../controllers/acp_inline_terminal_controller.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_composer.dart';
import 'acp_diff.dart' show legibleDiffColor;
import 'acp_live_terminal_pane.dart' show AcpTerminalExitBadge;
import 'acp_tool_chrome.dart' show AcpToolSurfaces;
import 'cursor_block.dart';
import 'keyboard_toolbar.dart' show KeyboardToolbarController;
import 'monkey_terminal_view.dart';
import 'terminal_key_input.dart' show sendTerminalEnterInput;
import 'terminal_text_input_handler.dart';
import 'terminal_text_style.dart';

/// Default compact height of an inline miniature terminal viewport.
const double kAcpInlineTerminalCompactHeight = 210;

/// Expanded height of an inline miniature terminal viewport.
const double kAcpInlineTerminalExpandedHeight = 360;

const double _kInlineTerminalPadding = 6;

/// Supplies live inline terminal sessions and keyboard/focus integration to
/// [AcpInlineTerminalCard] instances inside an [AcpMessageThread].
class AcpInlineTerminalScope extends InheritedWidget {
  /// Creates an inline terminal scope.
  const AcpInlineTerminalScope({
    required this.resolve,
    required super.child,
    this.onRunAgain,
    super.key,
    this.focusController,
    this.keyboardToolbarController,
    this.terminalTheme,
    this.onFocusedTerminalChanged,
  });

  /// Resolves the live session for an [AcpInlineTerminalEntry.id].
  final AcpInlineTerminalSession? Function(String id) resolve;

  /// Runs a fresh command at the current end of the conversation.
  final ValueChanged<AcpInlineTerminalSession>? onRunAgain;

  /// Optional focus bridge shared with the enclosing terminal shell.
  final AcpComposerFocusController? focusController;

  /// Optional extra-keys toolbar controller used for Ctrl/Alt/Shift modifiers.
  final KeyboardToolbarController? keyboardToolbarController;

  /// Active terminal color theme for miniature viewports.
  final TerminalThemeData? terminalTheme;

  /// Notifies the host chat when an inline terminal gains or loses focus.
  final void Function(
    AcpInlineTerminalSession session, {
    required bool focused,
  })?
  onFocusedTerminalChanged;

  /// Returns the nearest enclosing [AcpInlineTerminalScope], if any.
  static AcpInlineTerminalScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AcpInlineTerminalScope>();

  @override
  bool updateShouldNotify(AcpInlineTerminalScope oldWidget) =>
      resolve != oldWidget.resolve ||
      onRunAgain != oldWidget.onRunAgain ||
      focusController != oldWidget.focusController ||
      keyboardToolbarController != oldWidget.keyboardToolbarController ||
      terminalTheme != oldWidget.terminalTheme ||
      onFocusedTerminalChanged != oldWidget.onFocusedTerminalChanged;
}

/// Interactive miniature terminal card rendered inline in a native chat thread.
class AcpInlineTerminalCard extends StatefulWidget {
  /// Creates an inline miniature terminal card for [entry].
  const AcpInlineTerminalCard({
    required this.entry,
    super.key,
    this.session,
    this.terminalTheme,
    this.focusController,
    this.keyboardToolbarController,
    this.onFocusedTerminalChanged,
  });

  /// Immutable timeline entry describing this terminal command.
  final AcpInlineTerminalEntry entry;

  /// Direct session override (mainly for widget tests). When omitted, resolved
  /// from [AcpInlineTerminalScope].
  final AcpInlineTerminalSession? session;

  /// Optional terminal theme override.
  final TerminalThemeData? terminalTheme;

  /// Optional focus controller override.
  final AcpComposerFocusController? focusController;

  /// Optional extra-keys toolbar controller override.
  final KeyboardToolbarController? keyboardToolbarController;

  /// Optional focus callback override.
  final void Function(
    AcpInlineTerminalSession session, {
    required bool focused,
  })?
  onFocusedTerminalChanged;

  @override
  State<AcpInlineTerminalCard> createState() => _AcpInlineTerminalCardState();
}

class _AcpInlineTerminalCardState extends State<AcpInlineTerminalCard> {
  final _focusNode = FocusNode(debugLabel: 'acp-inline-terminal');
  final _inputController = TerminalTextInputHandlerController();
  late final _InlineTerminalInputBridge _inputBridge =
      _InlineTerminalInputBridge(this);

  AcpInlineTerminalSession? _attachedSession;
  AcpComposerFocusController? _attachedFocusController;
  void Function(AcpInlineTerminalSession session, {required bool focused})?
  _attachedFocusCallback;
  bool _wasInteractive = false;
  bool _reportedFocused = false;
  bool _copied = false;
  Timer? _copiedResetTimer;
  (String, double, TargetPlatform, TextScaler)? _cellHeightKey;
  double _cellHeight = 0;

  AcpInlineTerminalScope? _scope;

  AcpInlineTerminalSession? get _session =>
      widget.session ?? _scope?.resolve(widget.entry.id);

  AcpComposerFocusController? get _focusController =>
      widget.focusController ?? _scope?.focusController;

  KeyboardToolbarController? get _toolbarController =>
      widget.keyboardToolbarController ??
      _scope?.keyboardToolbarController ??
      _focusController?.keyboardToolbarController;

  void Function(AcpInlineTerminalSession session, {required bool focused})?
  get _onFocusedTerminalChanged =>
      widget.onFocusedTerminalChanged ?? _scope?.onFocusedTerminalChanged;

  bool get _isMobilePlatform {
    final platform = Theme.of(context).platform;
    return platform == TargetPlatform.iOS || platform == TargetPlatform.android;
  }

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(_onFocusChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scope = AcpInlineTerminalScope.maybeOf(context);
    _syncBindings();
  }

  @override
  void didUpdateWidget(covariant AcpInlineTerminalCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncBindings();
  }

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    _focusNode.removeListener(_onFocusChanged);
    _detachFocusRegistration();
    _attachedSession?.removeListener(_onSessionChanged);
    _attachedSession = null;
    _inputController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _syncBindings() {
    final nextSession = _session;
    if (!identical(_attachedSession, nextSession)) {
      _detachFocusRegistration();
      _attachedSession?.removeListener(_onSessionChanged);
      _attachedSession = nextSession;
      _wasInteractive = nextSession?.isInteractive ?? false;
      nextSession?.addListener(_onSessionChanged);
    }
    final nextFocusController = _focusController;
    if (!identical(_attachedFocusController, nextFocusController)) {
      _attachedFocusController?.detachInlineTerminal(_inputBridge);
      _attachedFocusController = nextFocusController;
      if (_focusNode.hasFocus) {
        _attachedFocusController?.attachInlineTerminal(_inputBridge);
      }
    }
    _attachedFocusCallback = _onFocusedTerminalChanged;
  }

  void _detachFocusRegistration() {
    _attachedFocusController?.detachInlineTerminal(_inputBridge);
    if (_reportedFocused && _attachedSession != null) {
      _reportedFocused = false;
      _attachedFocusCallback?.call(_attachedSession!, focused: false);
    }
  }

  void _onSessionChanged() {
    if (!mounted) return;
    final session = _attachedSession;
    final interactive = session?.isInteractive ?? false;
    if (_wasInteractive && !interactive && _focusNode.hasFocus) {
      _focusNode.unfocus();
    }
    _wasInteractive = interactive;
    setState(() {});
  }

  double _resolveCellHeight({
    required String fontFamily,
    required double fontSize,
    required TargetPlatform platform,
    required TextScaler textScaler,
    required TerminalStyle textStyle,
    required TerminalTheme theme,
  }) {
    final key = (fontFamily, fontSize, platform, textScaler);
    if (key != _cellHeightKey) {
      final painter = MonkeyTerminalPainter(
        theme: theme,
        textStyle: textStyle,
        textScaler: textScaler,
      );
      _cellHeight = painter.cellSize.height;
      painter.dispose();
      _cellHeightKey = key;
    }
    return _cellHeight;
  }

  void _onFocusChanged() {
    if (!mounted) return;
    final focused = _focusNode.hasFocus;
    final session = _attachedSession;
    if (focused && session != null && session.isInteractive) {
      _attachedFocusController?.attachInlineTerminal(_inputBridge);
      if (!_reportedFocused) {
        _reportedFocused = true;
        _attachedFocusCallback?.call(session, focused: true);
      }
    } else {
      _attachedFocusController?.detachInlineTerminal(_inputBridge);
      if (_reportedFocused && session != null) {
        _reportedFocused = false;
        _attachedFocusCallback?.call(session, focused: false);
      }
    }
    setState(() {});
  }

  void _focusTerminal() {
    final session = _attachedSession;
    if (session == null || !session.isInteractive) return;
    _focusNode.requestFocus();
    if (_isMobilePlatform) {
      _inputController.requestKeyboard();
    }
  }

  Future<void> _pasteFromClipboard() async {
    final session = _attachedSession;
    if (session == null || !session.isInteractive) return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty || !mounted) return;
    _pasteText(text);
  }

  void _insertText(String text) {
    final session = _attachedSession;
    if (session == null || !session.isInteractive || text.isEmpty) return;
    final toolbar = _toolbarController;
    final modified = toolbar != null
        ? toolbar.applySystemKeyboardModifiers(text)
        : text;
    session.terminal.textInput(modified);
    _inputController.clearImeBuffer();
  }

  void _pasteText(String text) {
    final session = _attachedSession;
    if (session == null || !session.isInteractive || text.isEmpty) return;
    session.terminal.paste(text);
    _inputController.clearImeBuffer();
  }

  void _sendSpecialKey(TerminalKey key) {
    final session = _attachedSession;
    if (session == null || !session.isInteractive) return;
    final toolbar = _toolbarController;
    final ctrl = toolbar?.isCtrlActive ?? false;
    final alt = toolbar?.isAltActive ?? false;
    final shift = toolbar?.isShiftActive ?? false;
    if (key == TerminalKey.enter) {
      sendTerminalEnterInput(
        session.terminal,
        shiftActive: shift,
        altActive: alt,
        ctrlActive: ctrl,
      );
    } else {
      session.terminal.keyInput(key, ctrl: ctrl, alt: alt, shift: shift);
    }
    toolbar?.consumeOneShot();
    _inputController.clearImeBuffer();
  }

  void _runAgain(AcpInlineTerminalSession session) {
    final launch = _scope?.onRunAgain;
    if (launch != null) {
      launch(session);
    } else {
      unawaited(session.restart());
    }
  }

  Future<void> _copyOutput() async {
    final session = _attachedSession;
    final text = session?.plainTextSnapshot().trim() ?? '';
    final payload = text.isNotEmpty ? text : widget.entry.command;
    if (payload.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: payload));
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedResetTimer?.cancel();
    _copiedResetTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  AcpTerminalExitBadge? _resolveExitBadge(AcpInlineTerminalSession session) =>
      switch (session.phase) {
        AcpInlineTerminalPhase.starting ||
        AcpInlineTerminalPhase.running => null,
        AcpInlineTerminalPhase.exited => AcpTerminalExitBadge.resolve(
          running: false,
          exited: true,
          exitCode: session.exitCode,
        ),
        AcpInlineTerminalPhase.stopped => AcpTerminalExitBadge.resolve(
          running: false,
          released: true,
        ),
        AcpInlineTerminalPhase.unavailable => const AcpTerminalExitBadge(
          icon: Icons.error_outline,
          label: 'unavailable',
          failed: true,
        ),
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final mono = AcpChatTypography.monoStyleOf(context);
    final session = _attachedSession;
    final isMobile = _isMobilePlatform;
    final terminalTheme =
        widget.terminalTheme ??
        _scope?.terminalTheme ??
        TerminalThemes.defaultThemeForBrightness(theme.brightness);
    final keyboardAppearance = terminalTheme.isDark
        ? Brightness.dark
        : Brightness.light;
    final interactive = session?.isInteractive ?? false;
    final active = session?.isActive ?? false;
    final focused = _focusNode.hasFocus && interactive;
    final accentOnHeader = legibleColor(
      scheme.tertiary,
      background: surfaces.header,
    );
    final exitBadge = session == null ? null : _resolveExitBadge(session);
    final exitColor = exitBadge == null
        ? surfaces.mutedText
        : exitBadge.failed
        ? legibleDiffColor(
            scheme.error,
            background: surfaces.header,
            ink: scheme.onSurface,
          )
        : surfaces.mutedText;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final viewportHeight = (session?.expandedHeight ?? false)
        ? kAcpInlineTerminalExpandedHeight
        : kAcpInlineTerminalCompactHeight;
    final fontSize = ((mono.fontSize ?? 13.0) - 1.0).clamp(10.5, 15.0);
    final fontFamily = mono.fontFamily ?? 'monospace';

    final showUnavailablePlaceholder =
        session != null &&
        session.phase == AcpInlineTerminalPhase.unavailable &&
        session.plainTextSnapshot().isEmpty;

    Widget? viewport;
    // Once the command settles, a viewport its output does not fill shrinks
    // to the output rows, or to nothing when there is no output.
    double? settledHeight;
    var hideExpandToggle = false;
    if (session != null && !showUnavailablePlaceholder) {
      final xtermTheme = terminalTheme.toXtermTheme();
      final textStyle = TerminalStyle.fromTextStyle(
        resolveMonospaceTextStyle(
          fontFamily,
          platform: theme.platform,
          fontSize: fontSize,
        ),
      );
      final outputRows = session.settledOutputRows;
      final terminalRows = session.terminal.viewHeight;
      // While settled the view is laid out at exactly its current grid
      // height, so it keeps its rows (no resize) and the grid starts at the
      // top padding, where the clip below keeps the output rows.
      double? gridHeight;
      if (outputRows != null && outputRows < terminalRows) {
        final cellHeight = _resolveCellHeight(
          fontFamily: fontFamily,
          fontSize: fontSize,
          platform: theme.platform,
          textScaler: MediaQuery.textScalerOf(context),
          textStyle: textStyle,
          theme: xtermTheme,
        );
        final fitted = outputRows == 0
            ? 0.0
            : outputRows * cellHeight + 2 * _kInlineTerminalPadding;
        if (fitted < viewportHeight) {
          settledHeight = fitted;
          gridHeight = terminalRows * cellHeight + 2 * _kInlineTerminalPadding;
          hideExpandToggle = fitted <= kAcpInlineTerminalCompactHeight;
        }
      }
      Widget terminalView = MonkeyTerminalView(
        session.terminal,
        key: ValueKey('acp-inline-terminal-view-${widget.entry.id}'),
        focusNode: _focusNode,
        cursorFocusNode: isMobile ? _focusNode : null,
        theme: xtermTheme,
        textStyle: textStyle,
        padding: const EdgeInsets.all(_kInlineTerminalPadding),
        keyboardAppearance: keyboardAppearance,
        readOnly: !interactive,
        hardwareKeyboardOnly: isMobile,
        onPasteText: _pasteFromClipboard,
      );
      if (isMobile) {
        final toolbar = _toolbarController;
        terminalView = TerminalTextInputHandler(
          terminal: session.terminal,
          focusNode: _focusNode,
          controller: _inputController,
          keyboardAppearance: keyboardAppearance,
          readOnly: !interactive,
          onPasteText: _pasteFromClipboard,
          resolveTerminalKeyModifiers: toolbar == null
              ? null
              : () => (
                  ctrl: toolbar.isCtrlActive,
                  alt: toolbar.isAltActive,
                  shift: toolbar.isShiftActive,
                ),
          consumeTerminalKeyModifiers: toolbar?.consumeOneShot,
          applyTerminalTextInputModifiers:
              toolbar?.applySystemKeyboardModifiers,
          hasActiveToolbarModifier: toolbar == null
              ? null
              : () => toolbar.isCtrlActive || toolbar.isAltActive,
          child: terminalView,
        );
      }
      viewport = AnimatedContainer(
        key: ValueKey('acp-inline-terminal-viewport-${widget.entry.id}'),
        duration: reduceMotion
            ? Duration.zero
            : const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        height: settledHeight ?? viewportHeight,
        color: terminalTheme.background,
        // The view takes its target height at once and the animated box only
        // clips it, so the terminal (and the remote PTY) never passes through
        // the rows of an animation frame. When settled, the clip ends above
        // the bottom padding so the row after the output (often holding the
        // cursor) does not peek into it.
        child: Padding(
          padding: EdgeInsets.only(
            bottom: gridHeight == null ? 0 : _kInlineTerminalPadding,
          ),
          child: ClipRect(
            child: OverflowBox(
              alignment: Alignment.topCenter,
              minHeight: gridHeight ?? viewportHeight,
              maxHeight: gridHeight ?? viewportHeight,
              child: terminalView,
            ),
          ),
        ),
      );
    }
    final hasBody = settledHeight != 0;

    return DecoratedBox(
      key: ValueKey('acp-inline-terminal-card-${widget.entry.id}'),
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        border: Border.all(
          color: focused ? scheme.tertiary : surfaces.border,
          width: focused ? 1.5 : 1,
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        child: ColoredBox(
          color: surfaces.body,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              ColoredBox(
                color: surfaces.header,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 0, 2, 0),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 44),
                    child: Row(
                      children: [
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text.rich(
                                  TextSpan(
                                    children: [
                                      TextSpan(
                                        text: '${widget.entry.prefix} ',
                                        style: mono.copyWith(
                                          fontSize: 11.5,
                                          height: 1.3,
                                          fontWeight: FontWeight.w700,
                                          color: active || focused
                                              ? accentOnHeader
                                              : surfaces.mutedText,
                                        ),
                                      ),
                                      TextSpan(
                                        text: widget.entry.command,
                                        style: mono.copyWith(
                                          fontSize: 11.5,
                                          height: 1.3,
                                          fontWeight: FontWeight.w600,
                                          color: scheme.onSurface,
                                        ),
                                      ),
                                    ],
                                  ),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (session != null) ...[
                                  const SizedBox(height: 3),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 3,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      if (session.phase ==
                                          AcpInlineTerminalPhase.starting)
                                        CursorBlock(
                                          color: accentOnHeader,
                                          size: 10,
                                        )
                                      else if (interactive && focused)
                                        _FocusedBadge(
                                          surface: surfaces.header,
                                          accent: scheme.tertiary,
                                        )
                                      else if (exitBadge != null)
                                        _InlineExitPill(
                                          exit: exitBadge,
                                          color: exitColor,
                                          scheme: scheme,
                                        ),
                                      _DeliveryStatus(
                                        session: session,
                                        color: surfaces.mutedText,
                                      ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        if (session != null && active)
                          _HeaderActionButton(
                            tooltip: 'Stop command',
                            icon: Icons.stop_rounded,
                            color: legibleDiffColor(
                              scheme.error,
                              background: surfaces.header,
                              ink: scheme.onSurface,
                            ),
                            onTap: session.stop,
                          )
                        else if (session != null)
                          _HeaderActionButton(
                            tooltip: _scope?.onRunAgain == null
                                ? 'Run again'
                                : session.sendToAgent
                                ? 'Run again and send output to agent'
                                : 'Run again without sending',
                            icon: Icons.replay_rounded,
                            color: surfaces.mutedText,
                            onTap: () => _runAgain(session),
                          ),
                        _HeaderActionButton(
                          tooltip: _copied ? 'Copied' : 'Copy output',
                          icon: _copied
                              ? Icons.check_rounded
                              : Icons.copy_rounded,
                          color: _copied
                              ? legibleColor(
                                  scheme.primary,
                                  background: surfaces.header,
                                )
                              : surfaces.mutedText,
                          onTap: () => unawaited(_copyOutput()),
                        ),
                        if (session != null &&
                            !showUnavailablePlaceholder &&
                            !hideExpandToggle)
                          _HeaderActionButton(
                            tooltip: session.expandedHeight
                                ? 'Compact terminal'
                                : 'Expand terminal',
                            icon: session.expandedHeight
                                ? Icons.unfold_less_rounded
                                : Icons.unfold_more_rounded,
                            color: surfaces.mutedText,
                            onTap: session.toggleExpandedHeight,
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              if (session != null &&
                  session.delivery == AcpTranscriptDelivery.failed)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    onPressed: session.retrySend,
                    icon: const Icon(Icons.send_outlined, size: 16),
                    label: const Text('Retry sending output'),
                  ),
                ),
              if (hasBody) Divider(height: 1, color: surfaces.divider),
              if (showUnavailablePlaceholder)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 12,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.error_outline,
                        size: 16,
                        color: legibleDiffColor(
                          scheme.error,
                          background: surfaces.body,
                          ink: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Couldn’t open a terminal on this host.',
                          style: mono.copyWith(
                            fontSize: 11.5,
                            color: surfaces.mutedText,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () => _runAgain(session),
                        child: const Text('Run again'),
                      ),
                    ],
                  ),
                )
              else if (viewport != null)
                Stack(
                  children: [
                    viewport,
                    if (interactive && !focused)
                      Positioned(
                        right: 8,
                        bottom: 6,
                        child: Semantics(
                          button: true,
                          label: 'Tap to type in terminal',
                          excludeSemantics: true,
                          onTap: _focusTerminal,
                          child: GestureDetector(
                            onTap: _focusTerminal,
                            behavior: HitTestBehavior.opaque,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: surfaces.header.withValues(alpha: 0.92),
                                borderRadius: BorderRadius.circular(
                                  FluttyTheme.radiusSm,
                                ),
                                border: Border.all(color: surfaces.divider),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                child: Text(
                                  'Tap to type',
                                  style: mono.copyWith(
                                    fontSize: 10.5,
                                    color: surfaces.mutedText,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                )
              else
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  child: Text(
                    'Terminal session ended.',
                    style: mono.copyWith(
                      fontSize: 11.5,
                      color: surfaces.mutedText,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

final class _InlineTerminalInputBridge implements AcpInlineTerminalInputTarget {
  _InlineTerminalInputBridge(this._state);

  final _AcpInlineTerminalCardState _state;

  @override
  bool get hasFocus => _state.mounted && _state._focusNode.hasFocus;

  @override
  Terminal? get terminal => _state._attachedSession?.terminal;

  @override
  FocusNode get focusNode => _state._focusNode;

  @override
  void showKeyboard() => _state._focusTerminal();

  @override
  void dismissKeyboard() {
    if (_state.mounted) _state._focusNode.unfocus();
  }

  @override
  void insertText(String text) => _state._insertText(text);

  @override
  void pasteText(String text) => _state._pasteText(text);

  @override
  void sendSpecialKey(TerminalKey key) => _state._sendSpecialKey(key);

  @override
  void onExternalToolbarKeyPressed() =>
      _state._inputController.clearImeBuffer();
}

class _DeliveryStatus extends StatelessWidget {
  const _DeliveryStatus({required this.session, required this.color});

  final AcpInlineTerminalSession session;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final label = !session.sendToAgent
        ? 'Only in this chat'
        : switch (session.delivery) {
            AcpTranscriptDelivery.none =>
              session.isActive ? 'Sends output on exit' : 'Output not sent',
            AcpTranscriptDelivery.sending => 'Sending to agent…',
            AcpTranscriptDelivery.sent => 'Sent to agent',
            AcpTranscriptDelivery.failed => 'Output not sent',
            AcpTranscriptDelivery.unconfirmed => 'Delivery unconfirmed',
          };
    return Semantics(
      liveRegion: true,
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: color),
      ),
    );
  }
}

class _FocusedBadge extends StatelessWidget {
  const _FocusedBadge({required this.surface, required this.accent});

  final Color surface;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = Color.lerp(surface, accent, isDark ? 0.16 : 0.18)!;
    final fg = legibleColor(accent, background: bg);
    final mono = AcpChatTypography.monoStyleOf(context);
    return DecoratedBox(
      key: const ValueKey('acp-inline-terminal-focused-badge'),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          'Interactive',
          style: mono.copyWith(
            fontSize: 10.5,
            fontWeight: FontWeight.w600,
            color: fg,
          ),
        ),
      ),
    );
  }
}

class _InlineExitPill extends StatelessWidget {
  const _InlineExitPill({
    required this.exit,
    required this.color,
    required this.scheme,
  });

  final AcpTerminalExitBadge exit;
  final Color color;
  final ColorScheme scheme;

  @override
  Widget build(BuildContext context) {
    final surfaces = AcpToolSurfaces.of(context);
    final mono = AcpChatTypography.monoStyleOf(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: exit.failed
            ? scheme.error.withValues(alpha: 0.14)
            : surfaces.pillBackground,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(exit.icon, size: 12, color: color),
            const SizedBox(width: 3),
            Text(
              exit.label,
              style: mono.copyWith(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HeaderActionButton extends StatelessWidget {
  const _HeaderActionButton({
    required this.tooltip,
    required this.icon,
    required this.color,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: SizedBox(
        width: 44,
        height: 44,
        child: Center(
          child: Icon(icon, size: 15, color: color, semanticLabel: tooltip),
        ),
      ),
    ),
  );
}
