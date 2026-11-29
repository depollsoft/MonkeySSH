import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../models/acp_timeline.dart';
import 'acp_audio_player.dart';
import 'acp_chat_typography.dart';
import 'acp_diff.dart';
import 'acp_inline_image.dart';
import 'acp_markdown.dart';
import 'acp_markdown_paths.dart';
import 'acp_mcp_app_card.dart';
import 'acp_path_text.dart';
import 'acp_resource_chip.dart';
import 'acp_terminal_output.dart';
import 'acp_tool_call_summary.dart';
import 'cursor_block.dart';

final _fenceLine = RegExp('^```', multiLine: true);
final _headingLine = RegExp(r'^#{1,6}\s', multiLine: true);
final _quoteLine = RegExp(r'^>\s', multiLine: true);
final _listLine = RegExp(r'^\s*(?:[-*+]|\d+\.)\s+', multiLine: true);
final _inlineLink = RegExp(r'\[[^\]]+\]\([^)]+\)');
final _inlineCode = RegExp('`[^`]+`');
final _tableLine = RegExp(r'^\|.+\|$', multiLine: true);

/// Whether a call's raw output renders as Markdown, decided once per call.
final _richOutputCache = Expando<bool>('ACP rich tool output');

/// Presentation helpers for [AcpToolStatus].
extension AcpToolStatusPresentation on AcpToolStatus {
  /// Short human-readable label for the status.
  String get label => switch (this) {
    AcpToolStatus.pending => 'Pending',
    AcpToolStatus.running => 'Running',
    AcpToolStatus.completed => 'Completed',
    AcpToolStatus.failed => 'Failed',
    AcpToolStatus.cancelled => 'Cancelled',
  };
}

/// Presentation helpers for [AcpToolKind].
extension AcpToolKindPresentation on AcpToolKind {
  /// Icon representing the tool kind.
  IconData get icon => switch (this) {
    AcpToolKind.read => Icons.description_outlined,
    AcpToolKind.edit => Icons.edit_outlined,
    AcpToolKind.delete => Icons.delete_outline,
    AcpToolKind.move => Icons.drive_file_move_outlined,
    AcpToolKind.search => Icons.search,
    AcpToolKind.execute => Icons.terminal_rounded,
    AcpToolKind.fetch => Icons.cloud_download_outlined,
    AcpToolKind.think => Icons.psychology_outlined,
    AcpToolKind.switchMode => Icons.swap_horiz_rounded,
    AcpToolKind.other => Icons.build_outlined,
  };
}

/// Renders a single tool call as a compact, expandable status row.
///
/// The row shows a kind icon, title with compact target preview, optional diff
/// tally, and a status indicator conveyed with both icon/shape and label (never
/// colour alone). Standalone active calls expand automatically once live
/// output, terminals, or diffs arrive, and collapse when they reach a terminal
/// state unless toggled by the user.
class AcpToolCallView extends StatefulWidget {
  /// Creates a tool call view.
  const AcpToolCallView({
    required this.toolCall,
    super.key,
    this.initiallyExpanded = false,
    this.grouped = false,
    this.autoExpandWhenActive = true,
    this.subagentExpanded,
    this.onToggleSubagent,
    this.revealToken,
    this.onOpenLocation,
    this.onTapLink,
  });

  /// Shared disclosure state when this call owns a subagent transcript.
  final bool? subagentExpanded;

  /// Toggles both the launch details and its descendants.
  final VoidCallback? onToggleSubagent;

  /// The merged tool call state to render.
  final AcpToolCall toolCall;

  /// Whether the detail section is expanded initially.
  final bool initiallyExpanded;

  /// Whether this row sits inside an [AcpToolCallGroupView] container.
  ///
  /// When `true`, the outer hairline border container is omitted so the group
  /// owns the single surface boundary and dividers.
  final bool grouped;

  /// Whether active calls auto-expand when output, terminals, or diffs arrive.
  final bool autoExpandWhenActive;

  /// Keeps the details expanded while non-null, even when the call finishes,
  /// and expands them again whenever it changes. Transcript search uses it
  /// to reveal a match inside the details.
  final Object? revealToken;

  /// Called when a file location is tapped.
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  /// Handles links and detected paths in rich tool results.
  final MarkdownTapLinkCallback? onTapLink;

  @override
  State<AcpToolCallView> createState() => _AcpToolCallViewState();
}

class _AcpToolCallViewState extends State<AcpToolCallView> {
  var _userToggled = false;
  late bool _expanded =
      widget.initiallyExpanded ||
      widget.revealToken != null ||
      (widget.autoExpandWhenActive && _shouldAutoExpand(widget.toolCall));
  late String? _headerPreview = acpToolCallCompactTarget(widget.toolCall);

  static bool _isActive(AcpToolCall call) =>
      call.status == AcpToolStatus.pending ||
      call.status == AcpToolStatus.running;

  static bool _shouldAutoExpand(AcpToolCall call) =>
      _isActive(call) &&
      ((call.rawOutput?.isNotEmpty ?? false) ||
          call.terminalIds.isNotEmpty ||
          call.diffs.isNotEmpty);

  @override
  void didUpdateWidget(covariant AcpToolCallView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final toolIdChanged = oldWidget.toolCall.id != widget.toolCall.id;
    if (toolIdChanged) {
      _userToggled = false;
      _expanded =
          widget.initiallyExpanded ||
          widget.revealToken != null ||
          (widget.autoExpandWhenActive && _shouldAutoExpand(widget.toolCall));
    } else if (widget.autoExpandWhenActive) {
      final becameAutoExpandable =
          (!oldWidget.autoExpandWhenActive ||
              !_shouldAutoExpand(oldWidget.toolCall)) &&
          _shouldAutoExpand(widget.toolCall);
      if (becameAutoExpandable && !_userToggled) {
        _expanded = true;
      } else if (_isActive(oldWidget.toolCall) &&
          !_isActive(widget.toolCall) &&
          !_userToggled) {
        _expanded = widget.initiallyExpanded || widget.revealToken != null;
      }
    }
    if (widget.revealToken != null &&
        widget.revealToken != oldWidget.revealToken) {
      _expanded = true;
    }
    if (oldWidget.toolCall != widget.toolCall) {
      _headerPreview = acpToolCallCompactTarget(widget.toolCall);
    }
  }

  bool get _hasDetails {
    final call = widget.toolCall;
    return _isActive(call) ||
        (call.rawInput?.isNotEmpty ?? false) ||
        (call.rawOutput?.isNotEmpty ?? false) ||
        call.locations.isNotEmpty ||
        call.diffs.isNotEmpty ||
        call.resources.isNotEmpty ||
        call.terminalIds.isNotEmpty;
  }

  void _toggleExpanded() => setState(() {
    _expanded = !_expanded;
    _userToggled = true;
  });

  Widget _buildStatusIndicator(
    BuildContext context,
    ColorScheme scheme,
    Color primaryText,
    Color errorText,
    TextStyle monoStyle,
    AcpToolCall call, {
    required bool expanded,
  }) {
    switch (call.status) {
      case AcpToolStatus.completed:
        return Icon(
          Icons.check_rounded,
          size: 15,
          color: scheme.onSurfaceVariant,
        );
      case AcpToolStatus.running:
        final showsLiveTerminal =
            expanded &&
            call.terminalIds.isNotEmpty &&
            AcpTerminalOutputScope.maybeOf(context) != null;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!widget.grouped && !showsLiveTerminal) ...[
              CursorBlock(size: 10, color: scheme.primary),
              const SizedBox(width: 5),
            ] else ...[
              Icon(Icons.sync, size: 13, color: primaryText),
              const SizedBox(width: 3),
            ],
            Flexible(
              child: Text(
                'running',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoStyle.copyWith(fontSize: 11, color: primaryText),
              ),
            ),
          ],
        );
      case AcpToolStatus.pending:
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.schedule, size: 13, color: scheme.onSurfaceVariant),
            const SizedBox(width: 3),
            Flexible(
              child: Text(
                'pending',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoStyle.copyWith(
                  fontSize: 11,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        );
      case AcpToolStatus.failed:
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, size: 14, color: errorText),
            const SizedBox(width: 3),
            Flexible(
              child: Text(
                'failed',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoStyle.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: errorText,
                ),
              ),
            ),
          ],
        );
      case AcpToolStatus.cancelled:
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.cancel_outlined,
              size: 13,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 3),
            Flexible(
              child: Text(
                'cancelled',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoStyle.copyWith(
                  fontSize: 11,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final monoStyle = AcpChatTypography.monoStyleOf(context);
    final call = widget.toolCall;
    final status = call.status;
    final reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final surfaceBackground = Color.lerp(
      scheme.surface,
      scheme.surfaceContainerHighest,
      0.35,
    )!;
    final primaryText = legibleDiffColor(
      scheme.primary,
      background: surfaceBackground,
      ink: scheme.onSurface,
    );
    final errorText = legibleDiffColor(
      scheme.error,
      background: surfaceBackground,
      ink: scheme.onSurface,
    );
    final kindColor = switch (status) {
      AcpToolStatus.failed => errorText,
      AcpToolStatus.running => primaryText,
      _ => scheme.onSurfaceVariant,
    };

    String? diffTally;
    if (call.diffs.isNotEmpty && !_isActive(call)) {
      final stats = acpToolCallDiffStats(call);
      diffTally = acpFormatDiffTally(
        additions: stats.additions,
        deletions: stats.deletions,
      );
    }

    final expanded = widget.subagentExpanded ?? _expanded;
    final hasDisclosure = widget.subagentExpanded != null || _hasDetails;
    final onHeaderTap =
        widget.onToggleSubagent ?? (_hasDetails ? _toggleExpanded : null);
    final title = widget.subagentExpanded == null || call.title == 'Subagent'
        ? call.title
        : '${call.title} (subagent)';

    final header = ExcludeSemantics(
      child: InkWell(
        onTap: onHeaderTap,
        borderRadius: widget.grouped
            ? BorderRadius.zero
            : BorderRadius.circular(FluttyTheme.radiusSm),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: hasDisclosure || !widget.grouped ? 44 : 36,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final trailingMaxWidth =
                    constraints.maxWidth.isFinite && constraints.maxWidth > 0
                    ? constraints.maxWidth * 0.48
                    : double.infinity;
                return Row(
                  children: [
                    Icon(call.kind.icon, size: 15, color: kindColor),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: [
                          Flexible(
                            flex: 2,
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              // No line height: an ellipsized line clips to its
                              // box, and one shorter than the font cuts off
                              // descenders.
                              style: monoStyle.copyWith(
                                color: scheme.onSurface,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (_headerPreview case final target?
                              when widget.subagentExpanded != false)
                            Flexible(
                              flex: 3,
                              child: Text(
                                ' · $target',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: monoStyle.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w400,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: trailingMaxWidth),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (diffTally != null) ...[
                              Text(
                                diffTally,
                                style: monoStyle.copyWith(
                                  fontSize: 11,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(width: 6),
                            ],
                            _buildStatusIndicator(
                              context,
                              scheme,
                              primaryText,
                              errorText,
                              monoStyle,
                              call,
                              expanded: expanded,
                            ),
                            if (hasDisclosure) ...[
                              const SizedBox(width: 4),
                              Icon(
                                expanded
                                    ? Icons.expand_less
                                    : Icons.expand_more,
                                size: 18,
                                color: scheme.onSurfaceVariant,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );

    final imageActions = AcpImageActions.maybeOf(context);
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        header,
        if (widget.subagentExpanded != false && call.images.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingSm,
              0,
              FluttyTheme.spacingSm,
              FluttyTheme.spacingSm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var index = 0; index < call.images.length; index++) ...[
                  if (index > 0) const SizedBox(height: FluttyTheme.spacingSm),
                  AcpInlineImage(
                    image: call.images[index],
                    resolver: imageActions?.resolver,
                    onTap: imageActions?.onTap,
                  ),
                ],
              ],
            ),
          ),
        if (widget.subagentExpanded != false && call.audio.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingSm,
              0,
              FluttyTheme.spacingSm,
              FluttyTheme.spacingSm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var index = 0; index < call.audio.length; index++) ...[
                  if (index > 0) const SizedBox(height: FluttyTheme.spacingSm),
                  AcpAudioPlayer(clip: call.audio[index]),
                ],
              ],
            ),
          ),
        if (widget.subagentExpanded != false &&
            call.mcpUiAttachments.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingSm,
              0,
              FluttyTheme.spacingSm,
              FluttyTheme.spacingSm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (
                  var index = 0;
                  index < call.mcpUiAttachments.length;
                  index++
                ) ...[
                  if (index > 0) const SizedBox(height: FluttyTheme.spacingSm),
                  AcpMcpAppCard(
                    key: ValueKey(
                      'tool-mcp-app-${call.mcpUiAttachments[index].id}',
                    ),
                    attachment: call.mcpUiAttachments[index],
                  ),
                ],
              ],
            ),
          ),
        _ToolCallDetailsBody(
          reduceMotion: reduceMotion,
          child: expanded && _hasDetails
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(
                    FluttyTheme.spacingSm,
                    0,
                    FluttyTheme.spacingSm,
                    6,
                  ),
                  child: _ToolCallDetails(
                    toolCall: call,
                    onOpenLocation: widget.onOpenLocation,
                    onTapLink: widget.onTapLink,
                  ),
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );

    final surface = widget.grouped
        ? body
        : DecoratedBox(
            decoration: BoxDecoration(
              color: surfaceBackground,
              borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
              border: Border.all(
                color: status == AcpToolStatus.failed
                    ? scheme.error.withValues(alpha: 0.45)
                    : scheme.outlineVariant,
              ),
            ),
            child: body,
          );

    final semanticLabel = <String>[
      title,
      if (widget.subagentExpanded != false) ?_headerPreview,
      ?diffTally,
      status.label,
    ].join(', ');

    return Semantics(
      container: true,
      button: hasDisclosure,
      expanded: hasDisclosure ? expanded : null,
      onTap: onHeaderTap,
      label: semanticLabel,
      child: surface,
    );
  }
}

class _ToolCallDetailsBody extends StatelessWidget {
  const _ToolCallDetailsBody({required this.reduceMotion, required this.child});

  final bool reduceMotion;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reduceMotion) {
      return child;
    }
    return AnimatedSize(
      duration: const Duration(milliseconds: 150),
      alignment: Alignment.topCenter,
      curve: Curves.easeOut,
      child: child,
    );
  }
}

class _ToolCallDetails extends StatelessWidget {
  const _ToolCallDetails({
    required this.toolCall,
    this.onOpenLocation,
    this.onTapLink,
  });

  final AcpToolCall toolCall;
  final ValueChanged<AcpToolLocation>? onOpenLocation;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    final input = toolCall.rawInput;
    final output = toolCall.rawOutput;
    final active =
        toolCall.status == AcpToolStatus.pending ||
        toolCall.status == AcpToolStatus.running;
    final hasOutput = output?.isNotEmpty ?? false;
    final richOutput =
        hasOutput &&
        !toolCall.rawOutputIsStructured &&
        (_richOutputCache[toolCall] ??= _looksLikeRichToolOutput(output!));
    final terminals = AcpTerminalOutputScope.maybeOf(context);
    final showsTerminals = terminals != null && toolCall.terminalIds.isNotEmpty;
    if ((input?.isNotEmpty ?? false) ||
        (hasOutput && !richOutput) ||
        (active && !hasOutput && !showsTerminals)) {
      children.add(
        _ToolPayloadStream(
          input: input,
          output: richOutput ? null : output,
          active: active && !showsTerminals,
          onTapLink: onTapLink,
        ),
      );
    }
    if (showsTerminals) {
      for (final terminalId in toolCall.terminalIds) {
        children.add(
          AcpTerminalOutputView(
            key: ValueKey('terminal-$terminalId'),
            display: terminals.resolver(terminalId),
          ),
        );
      }
      if (toolCall.omittedTerminalCount > 0) {
        final count = toolCall.omittedTerminalCount;
        children.add(
          Text(
            '$count more ${count == 1 ? 'terminal' : 'terminals'} not shown',
            style: AcpChatTypography.monoStyleOf(context).copyWith(
              fontSize: 11.5,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        );
      }
    }
    if (richOutput) {
      final markdown = output!;
      children.add(
        _RichToolResult(
          onTapLink: onTapLink,
          markdown: active
              ? _ToolPayloadStream._boundedLiveValue(
                  markdown,
                  keepTail: !markdown.contains('```'),
                )
              : markdown,
        ),
      );
    }
    if (toolCall.locations.isNotEmpty) {
      children.add(
        _LocationsSection(
          locations: toolCall.locations,
          onOpenLocation: onOpenLocation,
        ),
      );
    }
    for (final diff in toolCall.diffs) {
      children.add(AcpDiffView(diff: diff));
    }
    if (toolCall.resources.isNotEmpty) {
      final actions = AcpResourceActions.maybeOf(context);
      children.add(
        Wrap(
          spacing: FluttyTheme.spacingXs,
          runSpacing: FluttyTheme.spacingXs,
          children: [
            for (final resource in toolCall.resources)
              AcpResourceChip(
                resource: resource,
                onOpen: actions?.onOpen,
                onCopy: actions?.onCopy,
              ),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0) const SizedBox(height: 6),
          children[i],
        ],
      ],
    );
  }
}

bool _looksLikeRichToolOutput(String value) {
  // Markdown syntax shows up early; the live view is bounded to 4 KiB anyway.
  const probeChars = 8192;
  final text = value.length > probeChars
      ? value.substring(0, probeChars).trimLeft()
      : value.trimLeft();
  return _fenceLine.hasMatch(text) ||
      _headingLine.hasMatch(text) ||
      _quoteLine.hasMatch(text) ||
      _listLine.hasMatch(text) ||
      _inlineLink.hasMatch(text) ||
      _inlineCode.hasMatch(text) ||
      text.contains('**') ||
      _tableLine.hasMatch(text);
}

class _RichToolResult extends StatelessWidget {
  const _RichToolResult({required this.markdown, this.onTapLink});

  final String markdown;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final imageActions = AcpImageActions.maybeOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          'result',
          style: Theme.of(context).textTheme.labelSmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 2),
        AcpMarkdown(
          data: markdown,
          onTapLink: onTapLink,
          machineContent: true,
          imageResolver: imageActions?.resolver,
          onTapImage: imageActions?.onTap,
        ),
      ],
    );
  }
}

class _ToolPayloadStream extends StatefulWidget {
  const _ToolPayloadStream({
    required this.input,
    required this.output,
    required this.active,
    this.onTapLink,
  });

  final String? input;
  final String? output;
  final bool active;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  State<_ToolPayloadStream> createState() => _ToolPayloadStreamState();

  String get _text {
    final sections = <String>[];
    final input = this.input;
    if (input != null && input.isNotEmpty) {
      sections.add(
        _section(
          'input',
          active ? _boundedLiveValue(input, keepTail: false) : input,
        ),
      );
    }
    final output = this.output;
    if (output != null && output.isNotEmpty) {
      sections.add(
        _section(
          'result',
          active ? _boundedLiveValue(output, keepTail: true) : output,
        ),
      );
    } else if (active) {
      sections.add('result: …');
    }
    return sections.join('\n');
  }

  static String _boundedLiveValue(String value, {required bool keepTail}) {
    const maxChars = 4096;
    const maxLines = 16;
    var bounded = value;
    var clipped = false;
    if (bounded.length > maxChars) {
      bounded = keepTail
          ? bounded.substring(bounded.length - maxChars)
          : bounded.substring(0, maxChars);
      clipped = true;
    }
    final lines = bounded.split('\n');
    if (lines.length > maxLines) {
      bounded =
          (keepTail
                  ? lines.sublist(lines.length - maxLines)
                  : lines.sublist(0, maxLines))
              .join('\n');
      clipped = true;
    }
    if (!clipped) return bounded;
    return keepTail ? '…\n$bounded' : '$bounded\n…';
  }

  static String _section(String label, String value) {
    final indented = value.split('\n').map((line) => '  $line').join('\n');
    return '$label:\n$indented';
  }
}

class _ToolPayloadStreamState extends State<_ToolPayloadStream> {
  // The indented payload is re-derived only when the payload itself changes,
  // not on every thread rebuild while a long-running call streams.
  late String _text = widget._text;

  @override
  void didUpdateWidget(_ToolPayloadStream oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.input != widget.input ||
        oldWidget.output != widget.output ||
        oldWidget.active != widget.active) {
      _text = widget._text;
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
      ),
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: AcpPathText(
            text: _text,
            onTapPath: acpPathTapHandler(widget.onTapLink),
            style: AcpChatTypography.monoStyleOf(
              context,
            ).copyWith(fontSize: 11.5, color: scheme.onSurface, height: 1.35),
          ),
        ),
      ),
    );
  }
}

class _LocationsSection extends StatelessWidget {
  const _LocationsSection({required this.locations, this.onOpenLocation});

  final List<AcpToolLocation> locations;
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          locations.length == 1 ? 'Location' : 'Locations',
          style: theme.textTheme.labelSmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: FluttyTheme.spacingXs),
        for (final location in locations)
          _LocationRow(location: location, onOpen: onOpenLocation),
      ],
    );
  }
}

class _LocationRow extends StatelessWidget {
  const _LocationRow({required this.location, this.onOpen});

  final AcpToolLocation location;
  final ValueChanged<AcpToolLocation>? onOpen;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final line = location.line;
    final label = line != null ? '${location.path}:$line' : location.path;
    final onOpen = this.onOpen;
    final content = Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Icon(Icons.chevron_right, size: 14, color: scheme.onSurfaceVariant),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AcpChatTypography.monoStyleOf(context).copyWith(
                fontSize: 12,
                color: onOpen != null ? scheme.primary : scheme.onSurface,
                decoration: onOpen != null ? TextDecoration.underline : null,
                decorationColor: scheme.primary,
              ),
            ),
          ),
        ],
      ),
    );
    return Semantics(
      button: onOpen != null,
      label: 'Location $label',
      child: onOpen == null
          ? content
          : InkWell(
              onTap: () => onOpen(location),
              borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
              child: content,
            ),
    );
  }
}
