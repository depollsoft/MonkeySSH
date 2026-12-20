import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import 'acp_ansi_text.dart';
import 'acp_chat_typography.dart';
import 'acp_diff.dart' show legibleDiffColor;
import 'acp_path_text.dart';
import 'acp_tool_chrome.dart' show AcpCardMetrics, AcpToolSurfaces;
import 'cursor_block.dart';

/// Exit status metadata rendered in the header of [AcpLiveTerminalPane].
@immutable
final class AcpTerminalExitBadge {
  /// Creates an exit status badge descriptor.
  const AcpTerminalExitBadge({
    required this.icon,
    required this.label,
    required this.failed,
  });

  /// Resolves an exit badge from terminal/command completion metadata, or
  /// `null` while the command is still running.
  static AcpTerminalExitBadge? resolve({
    required bool running,
    bool exited = false,
    int? exitCode,
    String? signal,
    bool released = false,
    bool interrupted = false,
  }) {
    if (running) return null;
    if (interrupted) {
      return const AcpTerminalExitBadge(
        icon: Icons.cancel_outlined,
        label: 'interrupted',
        failed: true,
      );
    }
    if (signal != null && signal.isNotEmpty) {
      return AcpTerminalExitBadge(
        icon: Icons.cancel_outlined,
        label: 'signal $signal',
        failed: true,
      );
    }
    if (exitCode != null) {
      return exitCode == 0
          ? const AcpTerminalExitBadge(
              icon: Icons.check_rounded,
              label: 'exit 0',
              failed: false,
            )
          : AcpTerminalExitBadge(
              icon: Icons.error_outline,
              label: 'exit $exitCode',
              failed: true,
            );
    }
    if (exited) {
      return const AcpTerminalExitBadge(
        icon: Icons.check_circle_outline,
        label: 'exited',
        failed: false,
      );
    }
    if (released) {
      return const AcpTerminalExitBadge(
        icon: Icons.stop_circle_outlined,
        label: 'stopped',
        failed: false,
      );
    }
    return null;
  }

  /// Leading status icon.
  final IconData icon;

  /// Monospace status text (e.g. `exit 0`, `exit 1`, `signal SIGKILL`).
  final String label;

  /// Whether this exit state represents a failure.
  final bool failed;
}

/// Compact pill rendering an [AcpTerminalExitBadge] in terminal headers.
class AcpTerminalExitPill extends StatelessWidget {
  /// Creates an exit status pill.
  const AcpTerminalExitPill({
    required this.exit,
    required this.color,
    required this.scheme,
    super.key,
  });

  /// Exit metadata to display.
  final AcpTerminalExitBadge exit;

  /// Foreground color for the icon and label.
  final Color color;

  /// Active color scheme used for error tinting.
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

/// Reusable, ANSI-aware, tail-following terminal viewport shared by client-run
/// ACP terminals and agent-run shell tool calls.
///
/// When [embedded] is true, the pane renders as a recessed tonal well with no
/// outer card border so it composes inside a tool card without nested cards.
class AcpLiveTerminalPane extends StatefulWidget {
  /// Creates a live terminal pane.
  const AcpLiveTerminalPane({
    super.key,
    this.command,
    this.cwd,
    this.stdout = '',
    this.stderr,
    this.running = false,
    this.truncated = false,
    this.exitBadge,
    this.embedded = false,
    this.showCommandHeader = true,
    this.maxHeight = 240,
    this.onTapPath,
  });

  /// Shell command line shown with a `$` prefix when [showCommandHeader] is
  /// true.
  final String? command;

  /// Optional working directory shown beneath the command.
  final String? cwd;

  /// Raw stdout / combined live terminal stream (may contain ANSI SGR escapes).
  final String stdout;

  /// Optional separate stderr stream (may contain ANSI SGR escapes).
  final String? stderr;

  /// Whether the command is currently executing and streaming output.
  final bool running;

  /// Whether earlier output was dropped to stay within bounded memory.
  final bool truncated;

  /// Optional exit-status badge rendered in the header.
  final AcpTerminalExitBadge? exitBadge;

  /// Whether this pane is embedded inside an enclosing card surface.
  final bool embedded;

  /// Whether to render the `$ command` header bar when [command] is present.
  final bool showCommandHeader;

  /// Maximum height of the scrollable output viewport.
  final double maxHeight;

  /// Optional callback when a detected remote path in the output is tapped.
  final ValueChanged<String>? onTapPath;

  @override
  State<AcpLiveTerminalPane> createState() => _AcpLiveTerminalPaneState();
}

class _AcpLiveTerminalPaneState extends State<AcpLiveTerminalPane> {
  final ScrollController _scroll = ScrollController();
  bool _followTail = true;
  bool _copied = false;
  Timer? _copiedResetTimer;

  String? _cachedStdoutRaw;
  String? _cachedStderrRaw;
  Brightness? _cachedBrightness;
  Color? _cachedSurface;
  Color? _cachedOnSurface;
  Color? _cachedError;
  TextStyle? _cachedOutputStyle;
  List<TextSpan> _stdoutSpans = const <TextSpan>[];
  String _stdoutPlain = '';
  List<TextSpan> _stderrSpans = const <TextSpan>[];
  String _stderrPlain = '';

  @override
  void initState() {
    super.initState();
    if (widget.stdout.isNotEmpty || (widget.stderr?.isNotEmpty ?? false)) {
      _scrollToTailPostFrame();
    }
  }

  @override
  void didUpdateWidget(covariant AcpLiveTerminalPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    final outputChanged =
        oldWidget.stdout != widget.stdout || oldWidget.stderr != widget.stderr;
    if (outputChanged && _followTail) {
      _scrollToTailPostFrame();
    }
    if (!oldWidget.running && widget.running && _followTail) {
      _scrollToTailPostFrame();
    }
  }

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  void _scrollToTailPostFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || !_followTail) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  void _resumeFollow() {
    if (!_followTail) {
      setState(() => _followTail = true);
    }
    if (!_scroll.hasClients) return;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final target = _scroll.position.maxScrollExtent;
    if (reduceMotion) {
      _scroll.jumpTo(target);
    } else {
      unawaited(
        _scroll.animateTo(
          target,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOut,
        ),
      );
    }
  }

  bool _onScroll(ScrollNotification notification) {
    if (notification.metrics.axis != Axis.vertical) return false;
    final isUserDragUpdate =
        notification is ScrollUpdateNotification &&
        notification.dragDetails != null;
    if (notification is UserScrollNotification ||
        notification is ScrollEndNotification ||
        isUserDragUpdate) {
      final metrics = notification.metrics;
      final nearBottom = metrics.pixels >= metrics.maxScrollExtent - 12;
      if (nearBottom != _followTail) {
        setState(() => _followTail = nearBottom);
      }
    }
    return false;
  }

  void _ensureParsed({
    required Brightness brightness,
    required ColorScheme scheme,
    required Color wellSurface,
    required TextStyle outputStyle,
  }) {
    final themeChanged =
        _cachedBrightness != brightness ||
        _cachedSurface != wellSurface ||
        _cachedOnSurface != scheme.onSurface ||
        _cachedError != scheme.error ||
        _cachedOutputStyle != outputStyle;
    if (!themeChanged &&
        _cachedStdoutRaw == widget.stdout &&
        _cachedStderrRaw == widget.stderr) {
      return;
    }

    final palette = AcpAnsiPalette.of(
      scheme,
      brightness: brightness,
      surface: wellSurface,
    );
    if (themeChanged || _cachedStdoutRaw != widget.stdout) {
      _stdoutSpans = acpStyledTerminalSpans(
        widget.stdout,
        baseStyle: outputStyle,
        palette: palette,
      );
      _stdoutPlain = _spansPlainText(_stdoutSpans);
      _cachedStdoutRaw = widget.stdout;
    }
    if (themeChanged || _cachedStderrRaw != widget.stderr) {
      final rawErr = widget.stderr ?? '';
      if (rawErr.isEmpty) {
        _stderrSpans = const <TextSpan>[];
        _stderrPlain = '';
      } else {
        final errColor = legibleDiffColor(
          scheme.error,
          background: wellSurface,
          ink: scheme.onSurface,
        );
        _stderrSpans = acpStyledTerminalSpans(
          rawErr,
          baseStyle: outputStyle.copyWith(color: errColor),
          palette: palette,
        );
        _stderrPlain = _spansPlainText(_stderrSpans);
      }
      _cachedStderrRaw = widget.stderr;
    }
    _cachedBrightness = brightness;
    _cachedSurface = wellSurface;
    _cachedOnSurface = scheme.onSurface;
    _cachedError = scheme.error;
    _cachedOutputStyle = outputStyle;
  }

  String _spansPlainText(List<TextSpan> spans) {
    if (spans.isEmpty) return '';
    if (spans.length == 1) return spans.first.text ?? '';
    final buffer = StringBuffer();
    for (final span in spans) {
      if (span.text != null) buffer.write(span.text);
    }
    return buffer.toString();
  }

  Future<void> _copyText() async {
    final parts = <String>[
      if (_stdoutPlain.isNotEmpty) _stdoutPlain,
      if (_stderrPlain.isNotEmpty) _stderrPlain,
    ];
    final payload = parts.isNotEmpty
        ? parts.join('\n')
        : (widget.command?.trim() ?? '');
    if (payload.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: payload));
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedResetTimer?.cancel();
    _copiedResetTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final mono = AcpChatTypography.monoStyleOf(context);
    final wellSurface = surfaces.body;
    final headerSurface = widget.embedded
        ? surfaces.subHeader
        : surfaces.header;

    final outputStyle = mono.copyWith(
      fontSize: 11.5,
      height: 1.4,
      color: scheme.onSurface,
    );

    _ensureParsed(
      brightness: theme.brightness,
      scheme: scheme,
      wellSurface: wellSurface,
      outputStyle: outputStyle,
    );

    final hasStdout = _stdoutPlain.isNotEmpty;
    final hasStderr = _stderrPlain.isNotEmpty;
    final hasOutput = hasStdout || hasStderr;
    final command = widget.command?.trim();
    final hasCommand =
        widget.showCommandHeader && command != null && command.isNotEmpty;
    final cwd = widget.cwd?.trim();
    final hasCwd = widget.showCommandHeader && cwd != null && cwd.isNotEmpty;
    final exit = widget.exitBadge;
    final canCopy = hasOutput || (command != null && command.isNotEmpty);
    final showHeader = hasCommand || hasCwd || exit != null;

    final exitColor = exit == null
        ? surfaces.mutedText
        : exit.failed
        ? legibleDiffColor(
            scheme.error,
            background: headerSurface,
            ink: scheme.onSurface,
          )
        : surfaces.mutedText;

    final headerSignal = legibleColor(
      scheme.primary,
      background: headerSurface,
    );
    final activeSignal = legibleColor(scheme.primary, background: wellSurface);
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showHeader)
          ColoredBox(
            color: headerSurface,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                10,
                canCopy ? 0 : 8,
                canCopy ? 0 : 10,
                canCopy ? 0 : 6,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: canCopy ? 8 : 0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (hasCommand)
                            Text.rich(
                              TextSpan(
                                children: [
                                  TextSpan(
                                    text: r'$ ',
                                    style: outputStyle.copyWith(
                                      fontWeight: FontWeight.w700,
                                      color: widget.running
                                          ? headerSignal
                                          : surfaces.mutedText,
                                    ),
                                  ),
                                  TextSpan(
                                    text: command,
                                    style: outputStyle.copyWith(
                                      fontWeight: FontWeight.w600,
                                      color: scheme.onSurface,
                                    ),
                                  ),
                                ],
                              ),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                            ),
                          if (hasCwd)
                            Padding(
                              padding: EdgeInsets.only(top: hasCommand ? 2 : 0),
                              child: Text(
                                cwd,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: mono.copyWith(
                                  fontSize: 10.5,
                                  height: 1.2,
                                  color: surfaces.mutedText,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  if (exit != null) ...[
                    const SizedBox(width: FluttyTheme.spacingSm),
                    AcpTerminalExitPill(
                      exit: exit,
                      color: exitColor,
                      scheme: scheme,
                    ),
                  ],
                  if (canCopy)
                    _CopyIconButton(copied: _copied, onTap: _copyText),
                ],
              ),
            ),
          ),
        if (showHeader && (hasOutput || widget.running))
          Divider(height: 1, color: surfaces.divider),
        if (hasOutput || widget.running)
          Stack(
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: !showHeader && canCopy
                      ? math.min(48, widget.maxHeight)
                      : 0,
                  maxHeight: widget.maxHeight,
                ),
                child: NotificationListener<ScrollNotification>(
                  onNotification: _onScroll,
                  child: SingleChildScrollView(
                    controller: _scroll,
                    padding: EdgeInsets.fromLTRB(
                      10,
                      8,
                      showHeader || !canCopy ? 10 : 48,
                      8,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (widget.truncated)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Text(
                              '… earlier output trimmed',
                              style: mono.copyWith(
                                fontSize: 10.5,
                                color: surfaces.mutedText,
                              ),
                            ),
                          ),
                        if (hasStdout)
                          _TerminalTextBlock(
                            plainText: _stdoutPlain,
                            spans: _stdoutSpans,
                            style: outputStyle,
                            onTapPath: widget.onTapPath,
                          ),
                        if (hasStderr) ...[
                          if (hasStdout) ...[
                            const SizedBox(height: 6),
                            Text(
                              'stderr',
                              style: mono.copyWith(
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                                color: legibleDiffColor(
                                  scheme.error,
                                  background: wellSurface,
                                  ink: scheme.onSurface,
                                ),
                              ),
                            ),
                            const SizedBox(height: 2),
                          ],
                          _TerminalTextBlock(
                            plainText: _stderrPlain,
                            spans: _stderrSpans,
                            style: outputStyle,
                            onTapPath: widget.onTapPath,
                          ),
                        ],
                        if (widget.running)
                          Padding(
                            padding: EdgeInsets.only(top: hasOutput ? 3 : 0),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                CursorBlock(color: activeSignal, size: 11.5),
                                if (!hasOutput) ...[
                                  const SizedBox(width: 6),
                                  Text(
                                    'Waiting for output…',
                                    style: mono.copyWith(
                                      fontSize: 11,
                                      color: surfaces.mutedText,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              if (!showHeader && canCopy)
                // Flush with the edge, as in the header, so the glyph sits on
                // the chevron column.
                Positioned(
                  top: 2,
                  right: 0,
                  child: _CopyIconButton(copied: _copied, onTap: _copyText),
                ),
              if (!_followTail && widget.running)
                Positioned(
                  right: 8,
                  bottom: 8,
                  child: _FollowTailPill(onTap: _resumeFollow),
                ),
            ],
          ),
      ],
    );

    if (widget.embedded) {
      return ColoredBox(color: wellSurface, child: body);
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: wellSurface,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        border: Border.all(color: surfaces.border),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm - 1),
        child: body,
      ),
    );
  }
}

class _TerminalTextBlock extends StatelessWidget {
  const _TerminalTextBlock({
    required this.plainText,
    required this.spans,
    required this.style,
    this.onTapPath,
  });

  final String plainText;
  final List<TextSpan> spans;
  final TextStyle style;
  final ValueChanged<String>? onTapPath;

  @override
  Widget build(BuildContext context) {
    if (onTapPath != null) {
      return AcpPathText(
        text: plainText,
        spans: spans,
        style: style,
        onTapPath: onTapPath,
      );
    }
    if (spans.length == 1 && spans.first.style == style) {
      return SelectableText(plainText, style: style);
    }
    return SelectableText.rich(TextSpan(style: style, children: spans));
  }
}

class _CopyIconButton extends StatelessWidget {
  const _CopyIconButton({required this.copied, required this.onTap});

  final bool copied;
  final VoidCallback onTap;

  static const double _glyphSize = 14;
  static const double _glyphEndInset =
      AcpCardMetrics.inset + (AcpCardMetrics.disclosureSize - _glyphSize) / 2;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final copiedColor = legibleColor(
      scheme.primary,
      background: surfaces.subHeader,
    );
    return Tooltip(
      message: copied ? 'Copied' : 'Copy output',
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          // A 44 pt target flush with the card's edge whose glyph sits on the
          // card header's chevron column instead of the target's centre.
          child: Padding(
            padding: const EdgeInsets.only(
              left: 44 - _glyphSize - _glyphEndInset,
              right: _glyphEndInset,
            ),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: Icon(
                copied ? Icons.check_rounded : Icons.copy_rounded,
                size: _glyphSize,
                color: copied ? copiedColor : surfaces.mutedText,
                semanticLabel: copied ? 'Copied' : 'Copy output',
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FollowTailPill extends StatelessWidget {
  const _FollowTailPill({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final mono = AcpChatTypography.monoStyleOf(context);
    final labelColor = legibleColor(
      scheme.primary,
      background: surfaces.header,
    );
    return Material(
      color: surfaces.header,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        side: BorderSide(color: scheme.primary.withValues(alpha: 0.65)),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.arrow_downward_rounded, size: 13, color: labelColor),
              const SizedBox(width: 4),
              Text(
                'Follow',
                style: mono.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: labelColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
