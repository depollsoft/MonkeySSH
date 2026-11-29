import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_code_block.dart' show buildAcpHighlightSpans, defaultAcpSyntaxTheme;
import 'acp_diff.dart';
import 'acp_inline_image.dart';
import 'acp_live_terminal_pane.dart';
import 'acp_markdown.dart';
import 'acp_markdown_paths.dart';
import 'acp_path_text.dart';
import 'acp_tool_chrome.dart';
import 'cursor_block.dart';

/// Builds the specialized, structured body widget for [presentation].
///
/// Every view renders flat inside the enclosing tool card (using recessed
/// tonal wells and 1px hairline dividers rather than nested cards).
class AcpToolPresentationBody extends StatelessWidget {
  /// Creates a presentation body dispatcher.
  const AcpToolPresentationBody({
    required this.presentation,
    required this.toolCall,
    required this.active,
    this.showsClientTerminals = false,
    this.onOpenLocation,
    this.onTapLink,
    super.key,
  });

  /// Typed structured presentation produced by the timeline mapper.
  final AcpToolPresentation presentation;

  /// Enclosing tool call metadata.
  final AcpToolCall toolCall;

  /// Whether the tool call is still active (`pending` or `running`).
  final bool active;

  /// Whether client-run terminals (`terminalIds`) are already rendered by the
  /// parent card.
  final bool showsClientTerminals;

  /// Opens a referenced remote file location.
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  /// Handles links and detected remote paths.
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) => switch (presentation) {
    final AcpCommandToolPresentation p => _CommandToolBody(
      presentation: p,
      toolCall: toolCall,
      active: active,
      showsClientTerminals: showsClientTerminals,
      onTapLink: onTapLink,
    ),
    final AcpEditToolPresentation p => _EditToolBody(
      presentation: p,
      active: active,
      onOpenLocation: onOpenLocation,
      onTapLink: onTapLink,
    ),
    final AcpReadToolPresentation p => _ReadToolBody(
      presentation: p,
      active: active,
      onOpenLocation: onOpenLocation,
      onTapLink: onTapLink,
    ),
    final AcpSearchToolPresentation p => _SearchToolBody(
      presentation: p,
      active: active,
      onOpenLocation: onOpenLocation,
    ),
    final AcpFetchToolPresentation p => _FetchToolBody(
      presentation: p,
      active: active,
      onTapLink: onTapLink,
    ),
    final AcpBatchToolPresentation p => _BatchToolBody(
      presentation: p,
      active: active,
      onTapLink: onTapLink,
    ),
    final AcpStructuredToolPresentation p => _StructuredToolBody(
      presentation: p,
      active: active,
      onOpenLocation: onOpenLocation,
      onTapLink: onTapLink,
    ),
  };
}

/// Recessed tonal well color inside a tool card (no nested card border).
Color _wellSurface(BuildContext context) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final isDark = theme.brightness == Brightness.dark;
  return Color.alphaBlend(
    (isDark ? Colors.black : scheme.onSurface).withValues(
      alpha: isDark ? 0.24 : 0.035,
    ),
    scheme.surface,
  );
}

class _CommandToolBody extends StatelessWidget {
  const _CommandToolBody({
    required this.presentation,
    required this.toolCall,
    required this.active,
    required this.showsClientTerminals,
    this.onTapLink,
  });

  final AcpCommandToolPresentation presentation;
  final AcpToolCall toolCall;
  final bool active;
  final bool showsClientTerminals;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final description = presentation.description?.trim();
    final showDescription =
        description != null &&
        description.isNotEmpty &&
        description != toolCall.title;

    // If client-run terminals (`terminalIds`) already render the live stream,
    // only show extra metadata (description/cwd/stderr) when present.
    if (showsClientTerminals &&
        (presentation.primaryOutput?.isEmpty ?? true) &&
        (presentation.stderr?.isEmpty ?? true)) {
      if (!showDescription) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Text(
          description,
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      );
    }

    // The enclosing card header already renders the exit pill once finished,
    // so keep the embedded command bar focused on `$ command`, `cwd`, and copy.
    final pane = AcpLiveTerminalPane(
      command: presentation.command,
      cwd: presentation.cwd,
      stdout: presentation.primaryOutput ?? '',
      stderr: presentation.stderr,
      running: active,
      truncated: presentation.outputTruncated,
      embedded: true,
      onTapPath: acpPathTapHandler(onTapLink),
    );

    if (!showDescription) return pane;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
          child: Text(
            description,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        Divider(height: 1, color: scheme.outlineVariant),
        pane,
      ],
    );
  }
}

class _EditToolBody extends StatelessWidget {
  const _EditToolBody({
    required this.presentation,
    required this.active,
    this.onOpenLocation,
    this.onTapLink,
  });

  final AcpEditToolPresentation presentation;
  final bool active;
  final ValueChanged<AcpToolLocation>? onOpenLocation;
  final MarkdownTapLinkCallback? onTapLink;

  void _openPath(String path) {
    if (onOpenLocation != null) {
      onOpenLocation!(AcpToolLocation(path: path));
    } else {
      acpPathTapHandler(onTapLink)?.call(path);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final canOpen = onOpenLocation != null || onTapLink != null;
    if (presentation.diffs.isEmpty) {
      if (active) {
        return AcpToolLiveActivityRow(
          label: presentation.isNewFile ? 'Writing file…' : 'Editing file…',
          detail: presentation.filePath,
        );
      }
      final path = presentation.filePath;
      if (path == null || path.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          children: [
            Icon(
              Icons.description_outlined,
              size: 14,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AcpChatTypography.monoStyleOf(context)
                    .copyWith(fontSize: 11.5, color: scheme.onSurface),
              ),
            ),
            if (presentation.isNewFile)
              const AcpToolMetaPill(label: 'new file'),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < presentation.diffs.length; i++) ...[
          if (i > 0) Divider(height: 1, color: scheme.outlineVariant),
          AcpDiffView(
            diff: presentation.diffs[i],
            embedded: true,
            onTapPath: canOpen ? _openPath : null,
            headerTrailing:
                presentation.isNewFile && presentation.diffs.length == 1
                ? const Padding(
                    padding: EdgeInsets.only(left: 6),
                    child: AcpToolMetaPill(label: 'new'),
                  )
                : null,
          ),
        ],
      ],
    );
  }
}

class _ReadToolBody extends StatefulWidget {
  const _ReadToolBody({
    required this.presentation,
    required this.active,
    this.onOpenLocation,
    this.onTapLink,
  });

  final AcpReadToolPresentation presentation;
  final bool active;
  final ValueChanged<AcpToolLocation>? onOpenLocation;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  State<_ReadToolBody> createState() => _ReadToolBodyState();
}

class _ReadToolBodyState extends State<_ReadToolBody> {
  static const int _collapsedMaxLines = 24;

  bool _expandedAll = false;
  bool _copied = false;
  Timer? _copiedTimer;
  Brightness? _brightness;
  String? _cachedCode;
  String? _cachedLanguage;
  List<TextSpan> _spans = const <TextSpan>[];

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  void _ensureHighlighted(String code, Brightness brightness) {
    if (_brightness == brightness &&
        _cachedCode == code &&
        _cachedLanguage == widget.presentation.language) {
      return;
    }
    _brightness = brightness;
    _cachedCode = code;
    _cachedLanguage = widget.presentation.language;
    _spans = buildAcpHighlightSpans(
      code,
      theme: defaultAcpSyntaxTheme(brightness),
      language: widget.presentation.language,
    );
  }

  Future<void> _copy(String content) async {
    await Clipboard.setData(ClipboardData(text: content));
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  String? _lineRangeLabel() {
    final start = widget.presentation.startLine;
    final end = widget.presentation.endLine;
    final total = widget.presentation.totalLines;
    if (start != null && end != null) {
      final range = start == end ? 'L$start' : 'L$start–$end';
      return total != null ? '$range / $total' : range;
    }
    if (start != null) return 'L$start+';
    if (total != null) return '$total lines';
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final p = widget.presentation;
    final content = p.content;

    if ((content == null || content.isEmpty) && widget.active) {
      return AcpToolLiveActivityRow(label: 'Reading file…', detail: p.filePath);
    }

    final filePath = p.filePath;
    final canOpen =
        filePath != null &&
        filePath.isNotEmpty &&
        (widget.onOpenLocation != null || widget.onTapLink != null);
    final rangeLabel = _lineRangeLabel();
    final language = p.language;
    final well = _wellSurface(context);

    final lines = content?.split('\n') ?? const <String>[];
    final hasOverflowLines = lines.length > _collapsedMaxLines;
    final displayedCode = content == null
        ? ''
        : (!_expandedAll && hasOverflowLines
              ? lines.take(_collapsedMaxLines).join('\n')
              : content);
    if (displayedCode.isNotEmpty) {
      _ensureHighlighted(displayedCode, theme.brightness);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if ((filePath != null && filePath.isNotEmpty) ||
            rangeLabel != null ||
            language != null ||
            displayedCode.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
            child: Row(
              children: [
                if (filePath != null && filePath.isNotEmpty)
                  Expanded(
                    child: canOpen
                        ? InkWell(
                            onTap: () {
                              if (widget.onOpenLocation != null) {
                                widget.onOpenLocation!(
                                  AcpToolLocation(
                                    path: filePath,
                                    line: p.startLine,
                                  ),
                                );
                              } else {
                                acpPathTapHandler(widget.onTapLink)
                                    ?.call(filePath);
                              }
                            },
                            borderRadius: BorderRadius.circular(4),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 2),
                              child: Text(
                                filePath,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: mono.copyWith(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: scheme.primary,
                                  decoration: TextDecoration.underline,
                                  decorationColor: scheme.primary,
                                ),
                              ),
                            ),
                          )
                        : Text(
                            filePath,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: mono.copyWith(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurface,
                            ),
                          ),
                  )
                else
                  const Spacer(),
                if (rangeLabel != null) ...[
                  const SizedBox(width: 6),
                  AcpToolMetaPill(label: rangeLabel),
                ],
                if (language != null && language.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  AcpToolMetaPill(label: language),
                ],
                if (content != null && content.isNotEmpty) ...[
                  const SizedBox(width: 2),
                  Tooltip(
                    message: _copied ? 'Copied' : 'Copy code',
                    child: InkWell(
                      onTap: () => unawaited(_copy(content)),
                      borderRadius: BorderRadius.circular(6),
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Icon(
                          _copied ? Icons.check_rounded : Icons.copy_rounded,
                          size: 14,
                          color: _copied
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                          semanticLabel: _copied ? 'Copied' : 'Copy code',
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        if (displayedCode.isNotEmpty) ...[
          Divider(height: 1, color: scheme.outlineVariant),
          ColoredBox(
            color: well,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: _expandedAll ? 420 : 260),
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: AcpPathText(
                    text: displayedCode,
                    spans: _spans,
                    style: mono.copyWith(
                      fontSize: 11.5,
                      height: 1.4,
                      color: scheme.onSurface,
                    ),
                    onTapPath: acpPathTapHandler(widget.onTapLink),
                  ),
                ),
              ),
            ),
          ),
          if (hasOverflowLines || p.truncated) ...[
            Divider(height: 1, color: scheme.outlineVariant),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      p.truncated
                          ? 'Preview truncated'
                          : 'Showing ${math.min(_expandedAll ? lines.length : _collapsedMaxLines, lines.length)} of ${lines.length} lines',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (hasOverflowLines)
                    TextButton(
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        minimumSize: const Size(0, 32),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () =>
                          setState(() => _expandedAll = !_expandedAll),
                      child: Text(
                        _expandedAll
                            ? 'Show less'
                            : 'Show all (${lines.length} lines)',
                      ),
                    ),
                ],
              ),
            ),
          ],
        ],
      ],
    );
  }
}

class _SearchToolBody extends StatefulWidget {
  const _SearchToolBody({
    required this.presentation,
    required this.active,
    this.onOpenLocation,
  });

  final AcpSearchToolPresentation presentation;
  final bool active;
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  @override
  State<_SearchToolBody> createState() => _SearchToolBodyState();
}

class _SearchToolBodyState extends State<_SearchToolBody> {
  static const int _initialLimit = 10;
  bool _showAll = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final p = widget.presentation;

    final count = p.totalMatchCount ?? p.matches.length;
    final hasQueryBar =
        (p.pattern?.isNotEmpty ?? false) ||
        (p.scopePath?.isNotEmpty ?? false) ||
        (p.glob?.isNotEmpty ?? false);

    final visibleCount = _showAll
        ? p.matches.length
        : math.min(_initialLimit, p.matches.length);
    final remaining = p.matches.length - visibleCount;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasQueryBar)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (p.pattern case final pattern? when pattern.isNotEmpty)
                  AcpToolMetaPill(
                    icon: Icons.search,
                    label: pattern,
                    foreground: scheme.onSurface,
                  ),
                if (p.scopePath case final scope? when scope.isNotEmpty)
                  AcpToolMetaPill(icon: Icons.folder_outlined, label: scope),
                if (p.glob case final glob? when glob.isNotEmpty)
                  AcpToolMetaPill(label: glob),
                if (!widget.active || count > 0)
                  AcpToolMetaPill(
                    label:
                        '$count ${count == 1 ? 'match' : 'matches'}${p.truncated ? '+' : ''}',
                  ),
              ],
            ),
          ),
        if (p.matches.isEmpty && widget.active) ...[
          if (hasQueryBar) Divider(height: 1, color: scheme.outlineVariant),
          AcpToolLiveActivityRow(label: 'Searching…', detail: p.pattern),
        ] else if (p.matches.isEmpty) ...[
          if (hasQueryBar) Divider(height: 1, color: scheme.outlineVariant),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Text(
              'No matches found',
              style: mono.copyWith(
                fontSize: 11.5,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ] else ...[
          if (hasQueryBar) Divider(height: 1, color: scheme.outlineVariant),
          ColoredBox(
            color: _wellSurface(context),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < visibleCount; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      color: scheme.outlineVariant.withValues(alpha: 0.6),
                    ),
                  _SearchMatchRow(
                    match: p.matches[i],
                    onOpenLocation: widget.onOpenLocation,
                  ),
                ],
              ],
            ),
          ),
          if (remaining > 0 ||
              (_showAll && p.matches.length > _initialLimit)) ...[
            Divider(height: 1, color: scheme.outlineVariant),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Showing $visibleCount of ${p.matches.length} matches',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: const Size(0, 32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => setState(() => _showAll = !_showAll),
                    child: Text(
                      _showAll ? 'Show less' : 'Show $remaining more',
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ],
    );
  }
}

class _SearchMatchRow extends StatelessWidget {
  const _SearchMatchRow({required this.match, this.onOpenLocation});

  final AcpSearchMatch match;
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final locationLabel = match.line != null
        ? '${match.path}:${match.line}'
        : match.path;
    final preview = match.preview?.trim();
    final content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 38),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  Icons.description_outlined,
                  size: 13,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    locationLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mono.copyWith(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: onOpenLocation != null
                          ? scheme.primary
                          : scheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
            if (preview != null && preview.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 19, top: 2),
                child: Text(
                  preview,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: mono.copyWith(
                    fontSize: 11,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
    if (onOpenLocation == null) return content;
    return Semantics(
      button: true,
      label: 'Match in $locationLabel',
      child: InkWell(
        onTap: () => onOpenLocation!(
          AcpToolLocation(path: match.path, line: match.line),
        ),
        child: content,
      ),
    );
  }
}

class _FetchToolBody extends StatelessWidget {
  const _FetchToolBody({
    required this.presentation,
    required this.active,
    this.onTapLink,
  });

  final AcpFetchToolPresentation presentation;
  final bool active;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final p = presentation;
    final url = p.url?.trim();
    final query = p.query?.trim();
    final prompt = p.prompt?.trim();
    final content = p.content?.trim();
    final hasTarget =
        (url != null && url.isNotEmpty) || (query != null && query.isNotEmpty);
    final imageActions = AcpImageActions.maybeOf(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasTarget || (prompt != null && prompt.isNotEmpty))
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (url != null && url.isNotEmpty)
                  InkWell(
                    onTap: onTapLink == null
                        ? null
                        : () => onTapLink!(p.host ?? url, url, ''),
                    borderRadius: BorderRadius.circular(4),
                    child: Row(
                      children: [
                        Icon(
                          Icons.public_rounded,
                          size: 14,
                          color: scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            url,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: mono.copyWith(
                              fontSize: 11.5,
                              color: onTapLink != null
                                  ? scheme.primary
                                  : scheme.onSurface,
                              decoration: onTapLink != null
                                  ? TextDecoration.underline
                                  : null,
                              decorationColor: scheme.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                else if (query != null && query.isNotEmpty)
                  Row(
                    children: [
                      Icon(
                        Icons.travel_explore_rounded,
                        size: 14,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          query,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: mono.copyWith(
                            fontSize: 11.5,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                if (prompt != null && prompt.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      prompt,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        if ((content == null || content.isEmpty) && active) ...[
          if (hasTarget) Divider(height: 1, color: scheme.outlineVariant),
          AcpToolLiveActivityRow(label: 'Fetching…', detail: p.host ?? query),
        ] else if (content != null && content.isNotEmpty) ...[
          if (hasTarget) Divider(height: 1, color: scheme.outlineVariant),
          ColoredBox(
            color: _wellSurface(context),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 260),
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: p.isMarkdown
                    ? AcpMarkdown(
                        data: content,
                        onTapLink: onTapLink,
                        machineContent: true,
                        imageResolver: imageActions?.resolver,
                        onTapImage: imageActions?.onTap,
                      )
                    : AcpPathText(
                        text: content,
                        onTapPath: acpPathTapHandler(onTapLink),
                        style: mono.copyWith(
                          fontSize: 11.5,
                          height: 1.4,
                          color: scheme.onSurface,
                        ),
                      ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _BatchToolBody extends StatelessWidget {
  const _BatchToolBody({
    required this.presentation,
    required this.active,
    this.onTapLink,
  });

  final AcpBatchToolPresentation presentation;
  final bool active;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final items = presentation.items;
    final total = items.length;
    final completed = presentation.completedCount;
    final progress = total == 0 ? 0.0 : completed / total;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (total > 0) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 7, 10, 6),
            child: Row(
              children: [
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: progress,
                      minHeight: 3,
                      backgroundColor: scheme.outlineVariant.withValues(
                        alpha: 0.45,
                      ),
                      valueColor: AlwaysStoppedAnimation<Color>(
                        active ? scheme.primary : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '$completed/$total complete',
                  style: mono.copyWith(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w500,
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: scheme.outlineVariant),
          ColoredBox(
            color: _wellSurface(context),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < items.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      color: scheme.outlineVariant.withValues(alpha: 0.5),
                    ),
                  _BatchItemRow(item: items[i], onTapLink: onTapLink),
                ],
              ],
            ),
          ),
        ] else if (active)
          const AcpToolLiveActivityRow(label: 'Running batch…'),
        if (presentation.summary case final summary?
            when summary.trim().isNotEmpty) ...[
          Divider(height: 1, color: scheme.outlineVariant),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Text(
              summary.trim(),
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
        if (presentation.error case final err? when err.trim().isNotEmpty) ...[
          Divider(height: 1, color: scheme.outlineVariant),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.error_outline,
                    size: 14,
                    color: scheme.error,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    err.trim(),
                    style: mono.copyWith(fontSize: 11.5, color: scheme.error),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _BatchItemRow extends StatelessWidget {
  const _BatchItemRow({required this.item, this.onTapLink});

  final AcpBatchToolItem item;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final isRunning = item.status == AcpToolStatus.running;
    final isFailed = item.status == AcpToolStatus.failed;
    final well = _wellSurface(context);
    final activeSignal = legibleColor(scheme.primary, background: well);
    final errorSignal = legibleDiffColor(
      scheme.error,
      background: well,
      ink: scheme.onSurface,
    );
    final statusWidget = switch (item.status) {
      AcpToolStatus.running => SizedBox(
        width: 14,
        child: Center(child: CursorBlock(color: activeSignal, size: 10.5)),
      ),
      AcpToolStatus.completed => Icon(
        Icons.check_rounded,
        size: 14,
        color: scheme.onSurfaceVariant,
      ),
      AcpToolStatus.failed => Icon(
        Icons.error_outline,
        size: 14,
        color: errorSignal,
      ),
      AcpToolStatus.cancelled => Icon(
        Icons.cancel_outlined,
        size: 14,
        color: scheme.onSurfaceVariant,
      ),
      AcpToolStatus.pending => Icon(
        Icons.schedule,
        size: 14,
        color: scheme.onSurfaceVariant,
      ),
    };

    final subject = item.subject?.trim();
    final detail = item.detail?.trim();

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(padding: const EdgeInsets.only(top: 1), child: statusWidget),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Text(
                      item.tool,
                      style: mono.copyWith(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: isRunning
                            ? activeSignal
                            : isFailed
                            ? errorSignal
                            : scheme.onSurface,
                      ),
                    ),
                    if (detail != null &&
                        detail.isNotEmpty &&
                        !detail.contains('\n') &&
                        detail.length <= 28) ...[
                      const Spacer(),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          detail,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.right,
                          style: mono.copyWith(
                            fontSize: 10.5,
                            color: isFailed
                                ? scheme.error
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                if (subject != null && subject.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: AcpPathText(
                      text: subject,
                      onTapPath: acpPathTapHandler(onTapLink),
                      style: mono.copyWith(
                        fontSize: 11,
                        height: 1.3,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                if (detail != null &&
                    detail.isNotEmpty &&
                    (detail.contains('\n') || detail.length > 28))
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      detail,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: mono.copyWith(
                        fontSize: 11,
                        color: isFailed
                            ? scheme.error
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _StructuredToolBody extends StatefulWidget {
  const _StructuredToolBody({
    required this.presentation,
    required this.active,
    this.onOpenLocation,
    this.onTapLink,
  });

  final AcpStructuredToolPresentation presentation;
  final bool active;
  final ValueChanged<AcpToolLocation>? onOpenLocation;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  State<_StructuredToolBody> createState() => _StructuredToolBodyState();
}

class _StructuredToolBodyState extends State<_StructuredToolBody> {
  String? _cachedOutputText;
  Brightness? _cachedBrightness;
  String? _cachedLanguage;
  List<TextSpan>? _cachedSpans;

  static String? _structuredLanguage(
    AcpStructuredToolPresentation presentation,
    String outputText,
  ) {
    if (!presentation.outputIsJson) return null;
    final trimmed = outputText.trimLeft();
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      return 'json';
    }
    return 'yaml';
  }

  List<TextSpan>? _resolveSpans(
    AcpStructuredToolPresentation presentation,
    String outputText,
    Brightness brightness,
  ) {
    final language = _structuredLanguage(presentation, outputText);
    if (language == null) {
      _cachedOutputText = null;
      _cachedBrightness = null;
      _cachedLanguage = null;
      _cachedSpans = null;
      return null;
    }
    if (_cachedSpans != null &&
        _cachedOutputText == outputText &&
        _cachedBrightness == brightness &&
        _cachedLanguage == language) {
      return _cachedSpans;
    }
    _cachedOutputText = outputText;
    _cachedBrightness = brightness;
    _cachedLanguage = language;
    return _cachedSpans = buildAcpHighlightSpans(
      outputText,
      theme: defaultAcpSyntaxTheme(brightness),
      language: language,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final p = widget.presentation;
    final hasInputs = p.inputs.isNotEmpty;
    final hasOutputFields = p.outputFields.isNotEmpty;
    final outputText = p.outputText;
    final hasOutputText = outputText != null && outputText.isNotEmpty;
    final hasOutput = hasOutputFields || hasOutputText;
    final imageActions = AcpImageActions.maybeOf(context);
    final well = _wellSurface(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasInputs)
          _KeyValueSection(
            fields: p.inputs,
            onOpenLocation: widget.onOpenLocation,
            onTapLink: widget.onTapLink,
          ),
        if (hasInputs && (hasOutput || widget.active))
          Divider(height: 1, color: scheme.outlineVariant),
        if (!hasOutput && widget.active)
          const AcpToolLiveActivityRow(label: 'Running…')
        else if (hasOutputFields)
          ColoredBox(
            color: well,
            child: _KeyValueSection(
              fields: p.outputFields,
              onOpenLocation: widget.onOpenLocation,
              onTapLink: widget.onTapLink,
            ),
          )
        else if (hasOutputText)
          ColoredBox(
            color: well,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240),
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (p.outputIsMarkdown)
                      AcpMarkdown(
                        data: outputText,
                        onTapLink: widget.onTapLink,
                        machineContent: true,
                        imageResolver: imageActions?.resolver,
                        onTapImage: imageActions?.onTap,
                      )
                    else
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: AcpPathText(
                          text: outputText,
                          spans: _resolveSpans(p, outputText, theme.brightness),
                          onTapPath: acpPathTapHandler(widget.onTapLink),
                          style: mono.copyWith(
                            fontSize: 11.5,
                            height: 1.38,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                    if (widget.active)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: CursorBlock(color: scheme.primary, size: 11.5),
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _KeyValueSection extends StatelessWidget {
  const _KeyValueSection({
    required this.fields,
    this.onOpenLocation,
    this.onTapLink,
  });

  final List<AcpToolField> fields;
  final ValueChanged<AcpToolLocation>? onOpenLocation;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < fields.length; i++) ...[
            if (i > 0) const SizedBox(height: 5),
            _KeyValueFieldRow(
              field: fields[i],
              mono: mono,
              scheme: scheme,
              onOpenLocation: onOpenLocation,
              onTapLink: onTapLink,
            ),
          ],
        ],
      ),
    );
  }
}

class _KeyValueFieldRow extends StatelessWidget {
  const _KeyValueFieldRow({
    required this.field,
    required this.mono,
    required this.scheme,
    this.onOpenLocation,
    this.onTapLink,
  });

  final AcpToolField field;
  final TextStyle mono;
  final ColorScheme scheme;
  final ValueChanged<AcpToolLocation>? onOpenLocation;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final keyText = Text(
      field.key,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: mono.copyWith(
        fontSize: 11,
        fontWeight: FontWeight.w500,
        color: scheme.onSurfaceVariant,
      ),
    );
    final canOpenPath =
        field.isPath && (onOpenLocation != null || onTapLink != null);
    final valueWidget = canOpenPath
        ? InkWell(
            onTap: () {
              if (onOpenLocation != null) {
                onOpenLocation!(AcpToolLocation(path: field.value));
              } else {
                acpPathTapHandler(onTapLink)?.call(field.value);
              }
            },
            borderRadius: BorderRadius.circular(4),
            child: Text(
              field.value,
              maxLines: field.isMultiline ? 6 : 2,
              overflow: TextOverflow.ellipsis,
              style: mono.copyWith(
                fontSize: 11.5,
                color: scheme.primary,
                decoration: TextDecoration.underline,
                decorationColor: scheme.primary,
              ),
            ),
          )
        : AcpPathText(
            text: field.value,
            onTapPath: acpPathTapHandler(onTapLink),
            style: mono.copyWith(
              fontSize: 11.5,
              height: 1.35,
              color: scheme.onSurface,
            ),
          );

    if (field.isMultiline) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [keyText, const SizedBox(height: 2), valueWidget],
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 56, maxWidth: 110),
          child: keyText,
        ),
        const SizedBox(width: 8),
        Expanded(child: valueWidget),
      ],
    );
  }
}
