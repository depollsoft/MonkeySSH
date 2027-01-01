import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show contrastRatio;
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_tool_chrome.dart';

/// Number of diff lines rendered before a show-more control is offered.
///
/// Bounds the number of line widgets built for very large diffs; each
/// show-more reveals another page of the same size.
const int kAcpDiffInitialLineCap = 200;

/// Maximum number of source characters split into lines. Source longer than
/// this is truncated to a bounded prefix before splitting so a multi-megabyte
/// diff (or a single enormous line) never allocates an unbounded line list.
const int kAcpDiffMaxSourceChars = 256 * 1024; // 256K characters

enum _DiffLineKind { addition, deletion, hunk, meta, context }

/// Returns [color] moved toward [ink] just far enough to reach a 4.5:1 WCAG
/// contrast against [background], so red and green diff text stays legible
/// on light themes where the raw status hue is too pale.
Color legibleDiffColor(
  Color color, {
  required Color background,
  required Color ink,
}) {
  const minimumContrast = 4.5;
  if (contrastRatio(color, background) >= minimumContrast) {
    return color;
  }
  for (var step = 1; step < 10; step++) {
    final candidate = Color.lerp(color, ink, step / 10)!;
    if (contrastRatio(candidate, background) >= minimumContrast) {
      return candidate;
    }
  }
  return ink;
}

/// The kind of a line inside a hunk, where its first character decides.
_DiffLineKind _classifyHunkLine(String line) {
  if (line.startsWith('+')) {
    return _DiffLineKind.addition;
  }
  if (line.startsWith('-')) {
    return _DiffLineKind.deletion;
  }
  return _DiffLineKind.context;
}

final _hunkRange = RegExp(r'^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@');

bool _isGitMetaLine(String line) =>
    line.startsWith('+++') ||
    line.startsWith('---') ||
    line.startsWith('diff ') ||
    line.startsWith('index ') ||
    line.startsWith('new file mode ') ||
    line.startsWith('deleted file mode ') ||
    line.startsWith('old mode ') ||
    line.startsWith('new mode ') ||
    line.startsWith('similarity index ') ||
    line.startsWith('dissimilarity index ') ||
    line.startsWith('rename from ') ||
    line.startsWith('rename to ') ||
    line.startsWith('copy from ') ||
    line.startsWith('copy to ') ||
    line.startsWith('Binary files ') ||
    line.startsWith('GIT binary patch');

/// Classifies each of [lines]. File headers (`diff`, `index`, `---`, `+++`)
/// are only recognised outside a hunk. Inside one, for as many lines as its
/// `@@` header counts, a deleted `-- comment` or an added `++i` is content.
/// A hunk whose header has no counts (a combined diff) runs until the next
/// `@@` or `diff` line. When [bodyOnly] is true, [lines] hold one hunk's lines
/// with no headers at all.
List<_DiffLineKind> _classifyDiffLines(
  List<String> lines, {
  required bool bodyOnly,
}) {
  if (bodyOnly) {
    return [for (final line in lines) _classifyHunkLine(line)];
  }
  final kinds = <_DiffLineKind>[];
  var inHunk = false;
  int? oldLeft;
  int? newLeft;
  for (final line in lines) {
    if (line.startsWith('@@')) {
      final match = _hunkRange.firstMatch(line);
      inHunk = true;
      oldLeft = match == null ? null : int.parse(match.group(1) ?? '1');
      newLeft = match == null ? null : int.parse(match.group(2) ?? '1');
      kinds.add(_DiffLineKind.hunk);
      continue;
    }
    final counted = oldLeft != null && newLeft != null;
    if (inHunk && counted && oldLeft <= 0 && newLeft <= 0) {
      inHunk = false;
    }
    if (inHunk && (counted || !line.startsWith('diff '))) {
      final kind = _classifyHunkLine(line);
      if (counted && !line.startsWith(r'\')) {
        switch (kind) {
          case _DiffLineKind.addition:
            newLeft = newLeft - 1;
          case _DiffLineKind.deletion:
            oldLeft = oldLeft - 1;
          case _DiffLineKind.context ||
              _DiffLineKind.hunk ||
              _DiffLineKind.meta:
            oldLeft = oldLeft - 1;
            newLeft = newLeft - 1;
        }
      }
      kinds.add(kind);
      continue;
    }
    inHunk = false;
    kinds.add(
      _isGitMetaLine(line) ? _DiffLineKind.meta : _classifyHunkLine(line),
    );
  }
  return kinds;
}

/// Renders a unified diff as coloured, monospace lines.
///
/// Additions and deletions are conveyed with both a `+`/`-` prefix and a
/// background tint (never colour alone), avoiding nested cards and coloured
/// side stripes per the design system. Long lines scroll horizontally.
///
/// Large diffs are bounded: only [initialLineCap] lines are built initially,
/// with an accessible show-more/show-less control to reveal further pages, so
/// a huge diff never eagerly builds an unbounded number of line widgets.
class AcpDiffView extends StatefulWidget {
  /// Creates a diff view.
  const AcpDiffView({
    required this.diff,
    super.key,
    this.initialLineCap = kAcpDiffInitialLineCap,
    this.maxSourceChars = kAcpDiffMaxSourceChars,
    this.headerTrailing,
    this.semanticsLabel,
    this.bodyOnly = false,
    this.embedded = false,
    this.showHeader = true,
    this.showStats = true,
    this.onTapPath,
  });

  /// The diff to render.
  final AcpDiff diff;

  /// Number of lines shown before the show-more control appears.
  final int initialLineCap;

  /// Maximum number of source characters split into lines; longer source is
  /// truncated to this bounded prefix with a visible truncation notice.
  final int maxSourceChars;

  /// Optional action shown at the end of the header row, such as a per-hunk
  /// button. The header keeps its compact padding when this is null.
  final Widget? headerTrailing;

  /// Overrides the default `Diff for <path>, N lines` screen-reader label.
  final String? semanticsLabel;

  /// Whether [diff] holds the lines of a single hunk with no file or `@@`
  /// headers, so every line is content: a deleted `-- comment` reads as a
  /// deletion rather than a `---` file header.
  final bool bodyOnly;

  /// Whether this diff sits inside an enclosing card surface, omitting the
  /// outer card border to prevent nested cards.
  final bool embedded;

  /// Whether to render the path header bar above the diff lines.
  final bool showHeader;

  /// Whether to show `+N -M` line change statistics in the header bar.
  final bool showStats;

  /// Optional callback when the diff's file path header is tapped.
  final ValueChanged<String>? onTapPath;

  @override
  State<AcpDiffView> createState() => _AcpDiffViewState();
}

class _AcpDiffViewState extends State<AcpDiffView> {
  late List<String> _lines;
  late List<_DiffLineKind> _kinds;
  late int _addedLines;
  late int _removedLines;
  late int _visibleCount;
  late bool _sourceTruncated;

  @override
  void initState() {
    super.initState();
    _prepareSource();
  }

  @override
  void didUpdateWidget(AcpDiffView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.diff != widget.diff ||
        oldWidget.initialLineCap != widget.initialLineCap ||
        oldWidget.maxSourceChars != widget.maxSourceChars ||
        oldWidget.bodyOnly != widget.bodyOnly) {
      _prepareSource();
    }
  }

  void _prepareSource() {
    if (widget.diff.isPatchless) {
      _sourceTruncated = false;
      _lines = const <String>[];
      _kinds = const <_DiffLineKind>[];
      _addedLines = 0;
      _removedLines = 0;
      _visibleCount = 0;
      return;
    }
    final source = widget.diff.unifiedDiff;
    final maxChars = math.max(1, widget.maxSourceChars);
    _sourceTruncated = source.length > maxChars;
    // Only ever split the bounded prefix so the line list stays bounded even
    // for a multi-megabyte source or a single enormous line.
    final bounded = _sourceTruncated ? source.substring(0, maxChars) : source;
    _lines = bounded.split('\n');
    _kinds = _classifyDiffLines(_lines, bodyOnly: widget.bodyOnly);
    var added = 0;
    var removed = 0;
    for (final kind in _kinds) {
      if (kind == _DiffLineKind.addition) {
        added++;
      } else if (kind == _DiffLineKind.deletion) {
        removed++;
      }
    }
    // A diff that is cut knows how many lines the whole change has.
    final counts = widget.diff.fastLineCounts;
    _addedLines = counts?.added ?? added;
    _removedLines = counts?.removed ?? removed;
    _visibleCount = _initialCount;
  }

  int get _cap => math.max(1, widget.initialLineCap);

  int get _cappedChars => math.max(1, widget.maxSourceChars);

  int get _initialCount => math.min(_cap, _lines.length);

  void _showMore() => setState(
    () => _visibleCount = math.min(_visibleCount + _cap, _lines.length),
  );

  void _showLess() => setState(() => _visibleCount = _initialCount);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final headerBg = widget.embedded ? surfaces.subHeader : surfaces.header;
    final diffBodySurface = surfaces.body;
    final additionColor = isDark
        ? const Color(0xFF3FB950)
        : const Color(0xFF1A7F37);
    final deletionColor = scheme.error;
    final additionTint = additionColor.withValues(alpha: isDark ? 0.16 : 0.14);
    final deletionTint = deletionColor.withValues(alpha: isDark ? 0.16 : 0.14);
    final additionText = legibleDiffColor(
      additionColor,
      background: Color.alphaBlend(additionTint, diffBodySurface),
      ink: scheme.onSurface,
    );
    final deletionText = legibleDiffColor(
      deletionColor,
      background: Color.alphaBlend(deletionTint, diffBodySurface),
      ink: scheme.onSurface,
    );
    final hunkColor = legibleDiffColor(
      scheme.primary,
      background: diffBodySurface,
      ink: scheme.onSurface,
    );
    final monoBase = AcpChatTypography.monoStyleOf(context)
        .copyWith(fontSize: 12, height: 1.4);

    final rows = <Widget>[];
    final visible = math.min(_visibleCount, _lines.length);
    for (var i = 0; i < visible; i++) {
      final line = _lines[i];
      final kind = _kinds[i];
      final Color? background;
      final Color color;
      switch (kind) {
        case _DiffLineKind.addition:
          background = additionTint;
          color = additionText;
        case _DiffLineKind.deletion:
          background = deletionTint;
          color = deletionText;
        case _DiffLineKind.hunk:
          background = null;
          color = hunkColor;
        case _DiffLineKind.meta:
          background = null;
          color = surfaces.mutedText;
        case _DiffLineKind.context:
          background = null;
          color = scheme.onSurface;
      }
      rows.add(
        Container(
          color: background,
          padding: const EdgeInsets.symmetric(
            horizontal: FluttyTheme.spacingSm,
            vertical: 1,
          ),
          child: Text(
            line.isEmpty ? ' ' : line,
            style: monoBase.copyWith(color: color),
          ),
        ),
      );
    }

    final remaining = _lines.length - visible;
    final truncated = _lines.length > _cap;
    final isPatchless = widget.diff.isPatchless;
    final changes = widget.diff.changes;
    final singleChange = changes.length == 1 ? changes.single : null;

    final semanticsLabel =
        widget.semanticsLabel ??
        (isPatchless
            ? _patchlessSemanticsLabel(changes, fallbackPath: widget.diff.path)
            : _sourceTruncated
            ? 'Diff for ${widget.diff.path}, truncated, '
                  'first ${_lines.length} lines'
            : 'Diff for ${widget.diff.path}, ${_lines.length} lines');
    final headerTrailing = widget.headerTrailing;
    final onTapPath = widget.onTapPath;
    final canTapHeaderPath =
        onTapPath != null && (!isPatchless || changes.length <= 1);
    final headerLinkColor = legibleDiffColor(
      scheme.primary,
      background: headerBg,
      ink: scheme.onSurface,
    );
    // A header that shares its row with an action, such as a hunk header
    // with its function name, may wrap rather than lose that context.
    final rawHeaderText = Text(
      widget.diff.path,
      maxLines: headerTrailing == null ? 1 : 2,
      overflow: TextOverflow.ellipsis,
      style: AcpChatTypography.monoStyleOf(context).copyWith(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: canTapHeaderPath ? headerLinkColor : scheme.onSurface,
        decoration: canTapHeaderPath ? TextDecoration.underline : null,
        decorationColor: headerLinkColor,
      ),
    );
    final headerText = !canTapHeaderPath
        ? rawHeaderText
        : InkWell(
            onTap: () => onTapPath(singleChange?.path ?? widget.diff.path),
            borderRadius: BorderRadius.circular(4),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: rawHeaderText,
            ),
          );
    final showStats =
        widget.showStats && (_addedLines > 0 || _removedLines > 0);
    final showMoveStrip =
        !isPatchless &&
        singleChange != null &&
        (singleChange.oldPath?.isNotEmpty ?? false) &&
        singleChange.oldPath != singleChange.path;
    final showSingleFileTypeInHeader =
        singleChange != null &&
        (singleChange.fileType?.isNotEmpty ?? false) &&
        (isPatchless || singleChange.fileType != 'text');

    final contentColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.showHeader) ...[
          Container(
            width: double.infinity,
            color: headerBg,
            padding: EdgeInsets.symmetric(
              horizontal: widget.embedded ? 10 : FluttyTheme.spacingSm,
              vertical: headerTrailing == null ? 6 : 0,
            ),
            child: Row(
              children: [
                if (singleChange != null &&
                    singleChange.operation.isNotEmpty) ...[
                  _DiffOperationBadge(
                    operation: singleChange.operation,
                    surface: headerBg,
                    additionColor: additionColor,
                    deletionColor: deletionColor,
                  ),
                  const SizedBox(width: 6),
                ],
                Expanded(child: headerText),
                if (showSingleFileTypeInHeader) ...[
                  const SizedBox(width: 6),
                  AcpToolMetaPill(label: singleChange.fileType!),
                ],
                if (showStats) ...[
                  const SizedBox(width: FluttyTheme.spacingSm),
                  AcpDiffStatBadge(
                    addedLines: _addedLines,
                    removedLines: _removedLines,
                    surface: headerBg,
                  ),
                ],
                ?headerTrailing,
              ],
            ),
          ),
          Divider(height: 1, color: surfaces.divider),
        ],
        if (showMoveStrip) ...[
          ColoredBox(
            color: surfaces.subHeader,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: FluttyTheme.spacingSm,
                vertical: 5,
              ),
              child: Row(
                children: [
                  Icon(
                    singleChange.operation == 'copy'
                        ? Icons.file_copy_outlined
                        : Icons.drive_file_move_outlined,
                    size: 13,
                    color: surfaces.mutedText,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '${singleChange.oldPath} → ${singleChange.path}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: monoBase.copyWith(
                        fontSize: 11,
                        color: surfaces.mutedText,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Divider(height: 1, color: surfaces.divider),
        ],
        if (isPatchless)
          _DiffChangesSummary(
            changes: changes,
            surface: diffBodySurface,
            additionColor: additionColor,
            deletionColor: deletionColor,
            onTapPath: onTapPath,
          )
        else ...[
          // Rows span at least the visible width so each line's tint
          // reads as a full bar, and scroll sideways when a line is wider.
          ColoredBox(
            color: diffBodySurface,
            child: LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minWidth: constraints.hasBoundedWidth
                        ? constraints.maxWidth
                        : 0,
                  ),
                  // Scrolling moves the rows instead of painting them again.
                  child: RepaintBoundary(
                    child: IntrinsicWidth(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: rows,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (_sourceTruncated) _DiffTruncationNotice(limit: _cappedChars),
          if (truncated)
            _DiffPagingFooter(
              visible: visible,
              total: _lines.length,
              remaining: remaining,
              onShowMore: remaining > 0 ? _showMore : null,
              onShowLess: visible > _initialCount ? _showLess : null,
            ),
        ],
      ],
    );

    return Semantics(
      label: semanticsLabel,
      container: true,
      child: widget.embedded
          ? contentColumn
          : DecoratedBox(
              decoration: BoxDecoration(
                color: diffBodySurface,
                borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                border: Border.all(color: surfaces.border),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(FluttyTheme.radiusSm - 1),
                child: contentColumn,
              ),
            ),
    );
  }
}

class _DiffTruncationNotice extends StatelessWidget {
  const _DiffTruncationNotice({required this.limit});

  final int limit;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    return Semantics(
      label: 'Diff truncated because it exceeds $limit characters',
      container: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Divider(height: 1, color: surfaces.divider),
          Container(
            width: double.infinity,
            color: surfaces.subHeader,
            padding: const EdgeInsets.symmetric(
              horizontal: FluttyTheme.spacingSm,
              vertical: FluttyTheme.spacingXs,
            ),
            child: Row(
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  size: 14,
                  color: scheme.tertiary,
                ),
                const SizedBox(width: FluttyTheme.spacingXs),
                Expanded(
                  child: Text(
                    'Diff truncated (very large)',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: surfaces.mutedText,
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

class _DiffPagingFooter extends StatelessWidget {
  const _DiffPagingFooter({
    required this.visible,
    required this.total,
    required this.remaining,
    required this.onShowMore,
    required this.onShowLess,
  });

  final int visible;
  final int total;
  final int remaining;
  final VoidCallback? onShowMore;
  final VoidCallback? onShowLess;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final surfaces = AcpToolSurfaces.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Divider(height: 1, color: surfaces.divider),
        Container(
          width: double.infinity,
          color: surfaces.subHeader,
          padding: const EdgeInsets.symmetric(
            horizontal: FluttyTheme.spacingSm,
            vertical: FluttyTheme.spacingXs,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Showing $visible of $total lines',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: surfaces.mutedText,
                  ),
                ),
              ),
              if (onShowLess != null)
                TextButton(
                  onPressed: onShowLess,
                  child: const Text('Show less'),
                ),
              if (onShowMore != null)
                TextButton(
                  onPressed: onShowMore,
                  child: Text('Show more lines ($remaining remaining)'),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

String _patchlessSemanticsLabel(
  List<AcpDiffChange> changes, {
  required String fallbackPath,
}) {
  if (changes.isEmpty) return 'Diff for $fallbackPath';
  if (changes.length == 1) {
    final c = changes.single;
    final op = c.operation.isEmpty ? 'changed' : c.operation;
    final pathDesc = (c.oldPath?.isNotEmpty ?? false)
        ? '${c.oldPath} to ${c.path}'
        : c.path;
    final typeSuffix = (c.fileType?.isNotEmpty ?? false)
        ? ', ${c.fileType}'
        : '';
    return 'File $op: $pathDesc$typeSuffix';
  }
  return 'Diff with ${changes.length} file changes';
}

class _DiffOperationBadge extends StatelessWidget {
  const _DiffOperationBadge({
    required this.operation,
    required this.surface,
    required this.additionColor,
    required this.deletionColor,
  });

  final String operation;
  final Color surface;
  final Color additionColor;
  final Color deletionColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final normalized = operation.trim().toLowerCase();
    final accent = switch (normalized) {
      'add' => additionColor,
      'delete' => deletionColor,
      'modify' => scheme.primary,
      'move' || 'copy' => scheme.tertiary,
      _ => null,
    };
    if (accent == null) {
      return AcpToolMetaPill(label: normalized.isEmpty ? 'change' : normalized);
    }
    final tint = accent.withValues(alpha: isDark ? 0.18 : 0.14);
    final blended = Color.alphaBlend(tint, surface);
    final fg = legibleDiffColor(
      accent,
      background: blended,
      ink: scheme.onSurface,
    );
    return AcpToolMetaPill(
      label: normalized,
      foreground: fg,
      background: blended,
    );
  }
}

class _DiffChangesSummary extends StatelessWidget {
  const _DiffChangesSummary({
    required this.changes,
    required this.surface,
    required this.additionColor,
    required this.deletionColor,
    this.onTapPath,
  });

  final List<AcpDiffChange> changes;
  final Color surface;
  final Color additionColor;
  final Color deletionColor;
  final ValueChanged<String>? onTapPath;

  IconData _iconFor(AcpDiffChange change) => switch (change.operation) {
    'add' => Icons.add_circle_outline,
    'delete' => Icons.delete_outline,
    'move' => Icons.drive_file_move_outlined,
    'copy' => Icons.file_copy_outlined,
    'modify' => Icons.edit_outlined,
    _ => Icons.description_outlined,
  };

  String _singleSummaryText(AcpDiffChange change) {
    final opVerb = switch (change.operation.toLowerCase()) {
      'add' => 'Added',
      'delete' => 'Deleted',
      'modify' => 'Modified',
      'move' => 'Moved',
      'copy' => 'Copied',
      final other when other.isNotEmpty =>
        other[0].toUpperCase() + other.substring(1),
      _ => 'Changed',
    };
    final kind = switch (change.fileType?.toLowerCase()) {
      'binary' => 'binary file',
      'symlink' => 'symlink',
      'directory' => 'directory',
      'text' => 'file',
      final other? when other.isNotEmpty => other,
      _ => 'file',
    };
    final mime = change.mimeType?.trim();
    if (mime != null && mime.isNotEmpty) {
      return '$opVerb $kind ($mime)';
    }
    return '$opVerb $kind';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final mono = AcpChatTypography.monoStyleOf(context);

    if (changes.length == 1) {
      final change = changes.single;
      final hasMovePaths =
          (change.oldPath?.isNotEmpty ?? false) &&
          change.oldPath != change.path;
      return ColoredBox(
        color: surface,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: FluttyTheme.spacingSm,
            vertical: 8,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  _iconFor(change),
                  size: 14,
                  color: surfaces.mutedText,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: hasMovePaths
                    ? Text(
                        '${change.oldPath} → ${change.path}',
                        style: mono.copyWith(
                          fontSize: 11.5,
                          color: scheme.onSurface,
                        ),
                      )
                    : Text(
                        _singleSummaryText(change),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: surfaces.mutedText,
                        ),
                      ),
              ),
            ],
          ),
        ),
      );
    }

    final linkColor = legibleDiffColor(
      scheme.primary,
      background: surface,
      ink: scheme.onSurface,
    );
    return ColoredBox(
      color: surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < changes.length; i++) ...[
            if (i > 0) Divider(height: 1, color: surfaces.rowDivider),
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: FluttyTheme.spacingSm,
                vertical: 7,
              ),
              child: Row(
                children: [
                  _DiffOperationBadge(
                    operation: changes[i].operation,
                    surface: surface,
                    additionColor: additionColor,
                    deletionColor: deletionColor,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _buildChangePath(
                      changes[i],
                      mono: mono,
                      scheme: scheme,
                      linkColor: linkColor,
                    ),
                  ),
                  if (changes[i].fileType?.isNotEmpty ?? false) ...[
                    const SizedBox(width: 6),
                    AcpToolMetaPill(label: changes[i].fileType!),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildChangePath(
    AcpDiffChange change, {
    required TextStyle mono,
    required ColorScheme scheme,
    required Color linkColor,
  }) {
    final text =
        (change.oldPath?.isNotEmpty ?? false) && change.oldPath != change.path
        ? '${change.oldPath} → ${change.path}'
        : change.path;
    final canOpen = onTapPath != null && change.path.isNotEmpty;
    final widget = Text(
      text,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: mono.copyWith(
        fontSize: 11.5,
        color: canOpen ? linkColor : scheme.onSurface,
        decoration: canOpen ? TextDecoration.underline : null,
        decorationColor: linkColor,
      ),
    );
    if (!canOpen) return widget;
    return InkWell(
      onTap: () => onTapPath!(change.path),
      borderRadius: BorderRadius.circular(4),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: widget,
      ),
    );
  }
}
