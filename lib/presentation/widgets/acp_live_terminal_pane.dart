import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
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
  final _selection = _ParagraphSelection();

  Brightness? _cachedBrightness;
  Color? _cachedSurface;
  Color? _cachedOnSurface;
  Color? _cachedError;
  TextStyle? _cachedOutputStyle;
  AcpTerminalLines? _stdout;
  AcpTerminalLines? _stderr;

  // Flutter leaves out a widget that is the same instance as before, so an
  // update only builds and lays out the paragraphs that it changed.
  var _paragraphViews = Expando<Widget>();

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
    if ((oldWidget.onTapPath == null) != (widget.onTapPath == null)) {
      _paragraphViews = Expando<Widget>();
    }
    if (outputChanged) {
      _keepSelection();
      if (_followTail) _scrollToTailPostFrame();
    }
    if (!oldWidget.running && widget.running && _followTail) {
      _scrollToTailPostFrame();
    }
  }

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    _scroll.dispose();
    _selection.dispose();
    super.dispose();
  }

  void _scrollToTailPostFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || !_followTail) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  bool get _hasOutput =>
      _stdout!.paragraphs.isNotEmpty || _stderr!.paragraphs.isNotEmpty;

  void _keepSelection() {
    _selection.textWillChange();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // The paragraphs take in their new text in callbacks of this frame.
      scheduleMicrotask(() {
        if (!mounted) return;
        if (widget.running || _hasOutput) _selection.textChanged();
      });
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
    if (themeChanged || _stdout == null || _stderr == null) {
      final palette = AcpAnsiPalette.of(
        scheme,
        brightness: brightness,
        surface: wellSurface,
      );
      _stdout = AcpTerminalLines(baseStyle: outputStyle, palette: palette);
      _stderr = AcpTerminalLines(
        baseStyle: outputStyle.copyWith(
          color: legibleDiffColor(
            scheme.error,
            background: wellSurface,
            ink: scheme.onSurface,
          ),
        ),
        palette: palette,
      );
      _paragraphViews = Expando<Widget>();
      _cachedBrightness = brightness;
      _cachedSurface = wellSurface;
      _cachedOnSurface = scheme.onSurface;
      _cachedError = scheme.error;
      _cachedOutputStyle = outputStyle;
    }
    _stdout!.update(widget.stdout);
    _stderr!.update(widget.stderr ?? '');
  }

  void _openPath(String path) => widget.onTapPath?.call(path);

  List<Widget> _paragraphs(
    String stream,
    AcpTerminalLines lines,
    TextStyle style,
  ) => [
    for (final paragraph in lines.paragraphs)
      _paragraphViews[paragraph] ??= AcpPathText(
        key: ValueKey((stream, paragraph.id)),
        text: paragraph.text,
        spans: paragraph.spans,
        style: style,
        onTapPath: widget.onTapPath == null ? null : _openPath,
        inSelectionArea: true,
      ),
  ];

  /// The usual menu and, on iOS, the entries that only a text with a selection
  /// of its own adds by itself.
  Widget _buildSelectionMenu(
    BuildContext context,
    SelectableRegionState region,
  ) {
    final selected = _selection.getSelectedContent()?.plainText ?? '';
    ContextMenuButtonItem item(ContextMenuButtonKind kind, String method) =>
        ContextMenuButtonItem(
          kind: kind,
          onPressed: () {
            unawaited(
              SystemChannels.platform.invokeMethod<void>(method, selected),
            );
            region.hideToolbar();
          },
        );
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: region.contextMenuAnchors,
      buttonItems: [
        ...region.contextMenuButtonItems,
        if (defaultTargetPlatform == TargetPlatform.iOS &&
            selected.trim().isNotEmpty) ...[
          item(ContextMenuButtonKind.lookUp, 'LookUp.invoke'),
          item(ContextMenuButtonKind.searchWeb, 'SearchWeb.invoke'),
          item(ContextMenuButtonKind.share, 'Share.invoke'),
        ],
      ],
    );
  }

  Future<void> _copyText() async {
    final parts = <String>[
      if (_stdout case final stdout? when stdout.paragraphs.isNotEmpty)
        stdout.text,
      if (_stderr case final stderr? when stderr.paragraphs.isNotEmpty)
        stderr.text,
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

    final hasStdout = _stdout!.paragraphs.isNotEmpty;
    final hasStderr = _stderr!.paragraphs.isNotEmpty;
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
                    _ExitPill(exit: exit, color: exitColor, scheme: scheme),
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
                // Around the scroll view, so that dragging a selection past
                // the edge scrolls.
                child: SelectionArea(
                  contextMenuBuilder: _buildSelectionMenu,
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
                              child: SelectionContainer.disabled(
                                child: Text(
                                  '… earlier output trimmed',
                                  style: mono.copyWith(
                                    fontSize: 10.5,
                                    color: surfaces.mutedText,
                                  ),
                                ),
                              ),
                            ),
                          SelectionContainer(
                            delegate: _selection,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                ..._paragraphs('stdout', _stdout!, outputStyle),
                                if (hasStdout && hasStderr)
                                  Padding(
                                    key: const ValueKey('stderr label'),
                                    padding: const EdgeInsets.only(
                                      top: 6,
                                      bottom: 2,
                                    ),
                                    child: SelectionContainer.disabled(
                                      child: Text(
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
                                    ),
                                  ),
                                ..._paragraphs('stderr', _stderr!, outputStyle),
                              ],
                            ),
                          ),
                          if (widget.running)
                            Padding(
                              padding: EdgeInsets.only(top: hasOutput ? 3 : 0),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  CursorBlock(color: activeSignal, size: 11.5),
                                  if (!hasOutput) ...[
                                    const SizedBox(width: 6),
                                    SelectionContainer.disabled(
                                      child: Text(
                                        'Waiting for output…',
                                        style: mono.copyWith(
                                          fontSize: 11,
                                          color: surfaces.mutedText,
                                        ),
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

/// Selects across paragraphs as across the lines of one text.
final class _ParagraphSelection extends StaticSelectionContainerDelegate {
  // Where the two edges and the tops of the paragraphs are inside this
  // container. The base class and the paragraphs remember the edges as places
  // on the screen, which show other text once output has scrolled by.
  Offset? _start;
  Offset? _end;
  final Map<Selectable, double> _tops = {};
  double _width = 0;
  bool _textChanging = false;

  /// Just inside a paragraph, whose text ends short of the width.
  static const _leftInset = 0.5;
  static const _rightInset = AcpPathText.selectionAreaEndInset + 0.5;

  /// Call before the paragraphs change, and [textChanged] once they have.
  void textWillChange() => _textChanging = true;

  /// Puts the selection back on the text that it was on.
  void textChanged() {
    if (!_textChanging) return;
    _textChanging = false;
    final start = _start;
    final end = _end;
    if (start == null && end == null) return;
    if (!hasSize || _width != containerSize.width) {
      // The lines wrap at other places now.
      dispatchSelectionEvent(const ClearSelectionEvent());
      return;
    }
    final toGlobal = getTransformTo(null);
    Offset? moved(Offset? edge) => edge == null
        ? null
        : MatrixUtils.transformPoint(
            toGlobal,
            edge.translate(0, _shiftAt(edge.dy)),
          );
    final newStart = moved(start);
    final newEnd = moved(end);
    selectables.forEach(clearInternalSelectionStateForSelectable);
    if (newStart != null) {
      updateLastSelectionEdgeLocation(
        globalSelectionEdgeLocation: newStart,
        forEnd: false,
      );
    }
    if (newEnd != null) {
      dispatchSelectionEvent(
        SelectionEdgeUpdateEvent.forEnd(globalPosition: newEnd),
      );
    }
    if (newStart != null) {
      dispatchSelectionEvent(
        SelectionEdgeUpdateEvent.forStart(globalPosition: newStart),
      );
    }
    // The edges reach only the paragraphs that hold them.
    final first = math.min(
      currentSelectionStartIndex,
      currentSelectionEndIndex,
    );
    final last = math.max(currentSelectionStartIndex, currentSelectionEndIndex);
    for (var i = first + 1; first >= 0 && i < last; i++) {
      final range = selectables[i].getSelection();
      if (range == null ||
          (range.endOffset - range.startOffset).abs() !=
              selectables[i].contentLength) {
        ensureChildUpdated(selectables[i]);
      }
    }
  }

  /// How far the text at [y] moved.
  ///
  /// A paragraph that grew at its end moved as far as its top. One that lost
  /// text at its start moved as far as the paragraph below it.
  double _shiftAt(double y) {
    MapEntry<Selectable, double>? at;
    MapEntry<Selectable, double>? below;
    for (final entry in _tops.entries) {
      if (entry.value <= y) {
        if (at == null || entry.value > at.value) at = entry;
      } else if (below == null || entry.value < below.value) {
        below = entry;
      }
    }
    final shifts = [
      for (final entry in [?at, ?below]) _topOf(entry.key) - entry.value,
    ];
    return shifts.isEmpty ? 0 : shifts.reduce(math.min);
  }

  double _topOf(Selectable paragraph) =>
      MatrixUtils.transformPoint(getTransformFrom(paragraph), Offset.zero).dy;

  @override
  void updateLastSelectionEdgeLocation({
    required Offset globalSelectionEdgeLocation,
    required bool forEnd,
  }) {
    super.updateLastSelectionEdgeLocation(
      globalSelectionEdgeLocation: globalSelectionEdgeLocation,
      forEnd: forEnd,
    );
    // While the text changes, these are the old places on the screen.
    if (_textChanging) return;
    final toLocal = Matrix4.tryInvert(getTransformTo(null));
    if (toLocal == null) return;
    final edge = MatrixUtils.transformPoint(
      toLocal,
      globalSelectionEdgeLocation,
    );
    if (forEnd) {
      _end = edge;
    } else {
      _start = edge;
    }
    _width = containerSize.width;
    _tops.clear();
    for (final paragraph in selectables) {
      _tops[paragraph] = _topOf(paragraph);
    }
  }

  @override
  void clearInternalSelectionState() {
    super.clearInternalSelectionState();
    _start = _end = null;
    _tops.clear();
  }

  @override
  void remove(Selectable selectable) {
    _tops.remove(selectable);
    super.remove(selectable);
  }

  // Beside a paragraph, an edge would move to the paragraph's start or end
  // instead of staying on the line that the pointer is at. Below the last line
  // it would take in the output that comes later.
  @override
  SelectionResult handleSelectionEdgeUpdate(SelectionEdgeUpdateEvent event) {
    final size = containerSize;
    final toGlobal = getTransformTo(null);
    final toLocal = Matrix4.tryInvert(toGlobal);
    if (toLocal == null || size.width <= 8 || size.height <= 1) {
      return super.handleSelectionEdgeUpdate(event);
    }
    final right = size.width - _rightInset;
    final bottom = size.height - 0.5;
    var local = event.globalPosition.isFinite
        ? MatrixUtils.transformPoint(toLocal, event.globalPosition)
        : Offset(right, bottom);
    if (local.dy < 0) {
      local = const Offset(_leftInset, 0.5);
    } else if (local.dy > bottom) {
      local = Offset(right, bottom);
    }
    final position = MatrixUtils.transformPoint(
      toGlobal,
      Offset(local.dx.clamp(_leftInset, right), local.dy),
    );
    return super.handleSelectionEdgeUpdate(
      event.type == SelectionEventType.startEdgeUpdate
          ? SelectionEdgeUpdateEvent.forStart(
              globalPosition: position,
              granularity: event.granularity,
            )
          : SelectionEdgeUpdateEvent.forEnd(
              globalPosition: position,
              granularity: event.granularity,
            ),
    );
  }

  // A paragraph holds no line feed at its end.
  @override
  SelectedContent? getSelectedContent() {
    final parts = [
      for (final selectable in selectables)
        if (selectable.getSelectedContent() case final part?) part.plainText,
    ];
    return parts.isEmpty ? null : SelectedContent(plainText: parts.join('\n'));
  }
}

class _ExitPill extends StatelessWidget {
  const _ExitPill({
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
