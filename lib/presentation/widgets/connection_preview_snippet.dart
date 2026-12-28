import 'dart:math' as math;

import 'package:flutter/rendering.dart' show OverflowBoxFit;
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart' hide TerminalThemes;

import '../../app/theme.dart';
import '../../domain/models/acp_native_preview.dart';
import '../../domain/models/terminal_preview.dart';
import '../../domain/models/terminal_theme.dart';
import '../../domain/models/terminal_themes.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/terminal_osc_color_overrides.dart';
import 'monkey_terminal_view.dart';

/// Called once per styled-preview fitting search for measurement tests.
@visibleForTesting
VoidCallback? debugOnStyledPreviewFontFit;

/// Called when a styled preview allocates a [MonkeyTerminalPainter].
@visibleForTesting
VoidCallback? debugOnStyledPreviewPainterCreated;

/// Called when a styled preview disposes its [MonkeyTerminalPainter].
@visibleForTesting
VoidCallback? debugOnStyledPreviewPainterDisposed;

typedef _StyledPreviewMeasurement = ({double fontSize, Size cellSize});
typedef _StackCardLayout = ({
  double height,
  _StyledPreviewMeasurement? styledMeasurement,
});
typedef _StyledFitKey = ({
  int columnCount,
  double maxWidth,
  TextScaler textScaler,
});
typedef _StyledFitCache = Map<_StyledFitKey, _StyledPreviewMeasurement>;

/// Upper bound on memoised font-fit results per preview stack.
const _styledFitCacheLimit = 32;

const _previewMaxLines = 17;
const _previewMinFontSize = 6.5;
const _previewMaxFontSize = 10.5;
const _styledPreviewMaxFontSize = 18.0;
const _previewLineHeight = 1.22;
const _stackPreviewCardHeight = 198.0;
const _stackPreviewMetadataHeight = 18.0;
// 6px padding and 1px border above and below the measured content.
const _stackPreviewCardVerticalPadding = 14.0;
// 10px padding + 1px border on each side.
const _stackPreviewCardHorizontalPadding = 22.0;
const _stackPreviewTitleGap = 3.0;
const _stackPreviewMetadataGap = 3.0;
const _stackPreviewTextTopInset = 3.0;
const _stackPreviewMinCardHeight = 72.0;
const _nativeFontSize = 9.5;
const _nativeLineHeight = 1.18;
const _nativeMaxLines = 2;
const _nativeIconSize = 11.0;
const _nativeRowGap = 3.0;

/// Resolves the terminal theme that should be reflected in a preview chip.
///
/// Follows the same fallback order as the live terminal: connection override,
/// host override, global default, then the built-in default for [brightness].
/// When [availableThemesLoaded] is `false`, [activeTerminalTheme] is used if
/// its ID matches an unresolved candidate while custom themes are still
/// loading.
TerminalThemeData resolveConnectionPreviewTheme({
  required Brightness brightness,
  required TerminalThemeSettings themeSettings,
  required Iterable<TerminalThemeData> availableThemes,
  bool availableThemesLoaded = true,
  String? connectionLightThemeId,
  String? connectionDarkThemeId,
  String? lightThemeId,
  String? darkThemeId,
  TerminalThemeData? activeTerminalTheme,
  TerminalOscColorOverridesSnapshot? terminalColorOverrides,
}) {
  final isDark = brightness == Brightness.dark;
  final candidates = isDark
      ? <String?>[connectionDarkThemeId, darkThemeId, themeSettings.darkThemeId]
      : <String?>[
          connectionLightThemeId,
          lightThemeId,
          themeSettings.lightThemeId,
        ];

  TerminalThemeData? baseTheme;
  for (final candidateId in candidates) {
    if (candidateId == null) {
      continue;
    }
    final matchedTheme = TerminalThemes.getById(
      candidateId,
      additionalThemes: availableThemes,
    );
    if (matchedTheme != null) {
      baseTheme = matchedTheme;
      break;
    }
    if (!availableThemesLoaded &&
        activeTerminalTheme != null &&
        activeTerminalTheme.id == candidateId) {
      baseTheme = activeTerminalTheme;
      break;
    }
  }

  final resolvedBase =
      baseTheme ?? TerminalThemes.defaultThemeForBrightness(brightness);
  if (terminalColorOverrides != null) {
    return terminalColorOverrides.applyTo(resolvedBase);
  }
  return resolvedBase;
}

/// Fallback status text for a connection preview with no terminal output yet.
String fallbackConnectionPreviewStatus(SshConnectionState state) =>
    switch (state) {
      SshConnectionState.connecting => 'Connecting…',
      SshConnectionState.authenticating => 'Authenticating…',
      SshConnectionState.error => 'Connection failed',
      SshConnectionState.reconnecting => 'Reconnecting…',
      _ => 'Waiting for terminal output…',
    };

String? _trimmedNonEmpty(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

String? _connectionActivityTitle({
  required String? sessionTitle,
  required String? windowTitle,
  required String? iconName,
}) =>
    _trimmedNonEmpty(sessionTitle) ??
    _trimmedNonEmpty(windowTitle) ??
    _trimmedNonEmpty(iconName);

/// Builds a stacked preview entry for a connection.
ConnectionPreviewStackEntry buildConnectionPreviewStackEntry({
  required int connectionId,
  required SshConnectionState state,
  required Brightness brightness,
  required TerminalThemeSettings themeSettings,
  required Iterable<TerminalThemeData> availableThemes,
  bool availableThemesLoaded = true,
  String? preview,
  TerminalPreviewSnapshot? previewSnapshot,
  AcpNativePreviewSnapshot? nativeAcpPreviewSnapshot,
  TerminalThemeData? activeTerminalTheme,
  TerminalOscColorOverridesSnapshot? terminalColorOverrides,
  String? sessionTitle,
  String? windowTitle,
  String? iconName,
  Uri? workingDirectory,
  TerminalShellStatus? shellStatus,
  int? lastExitCode,
  String? hostLightThemeId,
  String? hostDarkThemeId,
  String? connectionLightThemeId,
  String? connectionDarkThemeId,
}) {
  final activityTitle = _connectionActivityTitle(
    sessionTitle: sessionTitle,
    windowTitle: windowTitle,
    iconName: iconName,
  );
  final titleSegments = <String>['Connection #$connectionId'];
  if (activityTitle != null) {
    titleSegments.add(activityTitle);
  }
  final resolvedPreview = preview?.trim();
  final workingDirectoryLabel = formatTerminalWorkingDirectoryLabel(
    workingDirectory,
  );
  final shellStatusLabel = describeTerminalShellStatus(
    shellStatus,
    lastExitCode: lastExitCode,
  );
  final metadataSegments = <String>[];
  if ((workingDirectoryLabel ?? '').isNotEmpty) {
    metadataSegments.add(workingDirectoryLabel!);
  }
  if ((shellStatusLabel ?? '').isNotEmpty) {
    metadataSegments.add(shellStatusLabel!);
  }
  final hasText = resolvedPreview != null && resolvedPreview.isNotEmpty;

  return ConnectionPreviewStackEntry(
    title: titleSegments.join(' • '),
    body: hasText ? resolvedPreview : fallbackConnectionPreviewStatus(state),
    isStatus: !hasText,
    hasPreview:
        state != SshConnectionState.connected ||
        hasText ||
        previewSnapshot != null ||
        nativeAcpPreviewSnapshot != null ||
        metadataSegments.isNotEmpty,
    previewSnapshot: previewSnapshot,
    nativeAcpPreviewSnapshot: nativeAcpPreviewSnapshot,
    metadata: metadataSegments.isEmpty ? null : metadataSegments.join(' • '),
    terminalTheme: resolveConnectionPreviewTheme(
      brightness: brightness,
      themeSettings: themeSettings,
      availableThemes: availableThemes,
      availableThemesLoaded: availableThemesLoaded,
      connectionLightThemeId: connectionLightThemeId,
      connectionDarkThemeId: connectionDarkThemeId,
      lightThemeId: hostLightThemeId,
      darkThemeId: hostDarkThemeId,
      activeTerminalTheme: activeTerminalTheme,
      terminalColorOverrides: nativeAcpPreviewSnapshot == null
          ? terminalColorOverrides
          : null,
    ),
  );
}

/// Renders connection metadata with a visually distinct live terminal preview.
class ConnectionPreviewSnippet extends StatelessWidget {
  /// Creates a [ConnectionPreviewSnippet].
  const ConnectionPreviewSnippet({
    required this.endpoint,
    this.preview,
    this.previewSnapshot,
    this.nativeAcpPreviewSnapshot,
    this.sessionTitle,
    this.windowTitle,
    this.iconName,
    this.workingDirectory,
    this.shellStatus,
    this.lastExitCode,
    this.endpointStyle,
    this.terminalTheme,
    super.key,
  });

  /// Endpoint or connection metadata shown above the preview.
  final String endpoint;

  /// Latest terminal preview text, when available.
  final String? preview;

  /// Latest styled terminal preview snapshot, when available.
  final TerminalPreviewSnapshot? previewSnapshot;

  /// Role-aware native-agent preview, when available.
  final AcpNativePreviewSnapshot? nativeAcpPreviewSnapshot;

  /// Active coding-agent session title, when available.
  final String? sessionTitle;

  /// Latest remote window title, when available.
  final String? windowTitle;

  /// Latest remote icon name, when available. Used as a fallback when the
  /// window title is unavailable.
  final String? iconName;

  /// Latest working-directory URI, when available.
  final Uri? workingDirectory;

  /// Latest shell integration status, when available.
  final TerminalShellStatus? shellStatus;

  /// Latest command exit code emitted through shell integration.
  final int? lastExitCode;

  /// Optional style override for the endpoint metadata.
  final TextStyle? endpointStyle;

  /// Terminal theme used to tint the preview surface.
  final TerminalThemeData? terminalTheme;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final previewText = preview?.trim();
    final activityTitle = _connectionActivityTitle(
      sessionTitle: sessionTitle,
      windowTitle: windowTitle,
      iconName: iconName,
    );
    final workingDirectoryLabel = formatTerminalWorkingDirectoryLabel(
      workingDirectory,
    );
    final shellStatusLabel = describeTerminalShellStatus(
      shellStatus,
      lastExitCode: lastExitCode,
    );
    final colorScheme = theme.colorScheme;
    final previewTheme = terminalTheme;
    final previewBackgroundBase = _previewSurfaceColor(
      previewTheme,
      colorScheme,
    );
    final previewTextColor = _previewReadableTextColor(
      previewTheme,
      previewBackgroundBase,
      colorScheme,
    );
    final borderColor = _previewBorderColor(previewTheme, colorScheme);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(endpoint, style: endpointStyle),
        if (activityTitle != null) ...[
          const SizedBox(height: 2),
          Text(
            'Active: $activityTitle',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurface,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
        if ((workingDirectoryLabel?.isNotEmpty ?? false) ||
            (shellStatusLabel?.isNotEmpty ?? false)) ...[
          const SizedBox(height: 2),
          Text(
            [
              if ((workingDirectoryLabel ?? '').isNotEmpty)
                workingDirectoryLabel!,
              if ((shellStatusLabel ?? '').isNotEmpty) shellStatusLabel!,
            ].join(' • '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
        if ((previewText != null && previewText.isNotEmpty) ||
            nativeAcpPreviewSnapshot != null) ...[
          const SizedBox(height: 4),
          Container(
            width: double.infinity,
            constraints: const BoxConstraints(minHeight: 48),
            padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
            decoration: BoxDecoration(
              color: previewBackgroundBase,
              border: Border.all(color: borderColor),
              borderRadius: BorderRadius.circular(12),
            ),
            child: nativeAcpPreviewSnapshot == null
                ? _AdaptiveTerminalPreviewText(
                    text: previewText ?? '',
                    previewSnapshot: previewSnapshot,
                    terminalTheme: terminalTheme,
                    color: previewTextColor,
                    maxLines: _previewMaxLines,
                  )
                : _NativeAcpConnectionPreview(
                    snapshot: nativeAcpPreviewSnapshot!,
                    terminalTheme: previewTheme,
                  ),
          ),
        ],
      ],
    );
  }
}

/// Data for a single card in a stacked connection preview.
@immutable
class ConnectionPreviewStackEntry {
  /// Creates a [ConnectionPreviewStackEntry].
  const ConnectionPreviewStackEntry({
    required this.title,
    required this.body,
    this.isStatus = false,
    this.hasPreview = true,
    this.previewSnapshot,
    this.nativeAcpPreviewSnapshot,
    this.metadata,
    this.terminalTheme,
  });

  /// Short title shown at the top of the stacked card.
  final String title;

  /// Skip a full preview box until the terminal or agent has produced content.
  final bool hasPreview;

  /// Main preview or status text shown inside the card.
  final String body;

  /// A fallback message can wrap at words. Terminal lines keep their columns.
  final bool isStatus;

  /// Styled preview cell data shown inside the card, when available.
  final TerminalPreviewSnapshot? previewSnapshot;

  /// Role-aware native-agent preview shown inside the card.
  final AcpNativePreviewSnapshot? nativeAcpPreviewSnapshot;

  /// Connection metadata shown separately from the terminal preview.
  final String? metadata;

  /// Terminal theme used to tint the preview surface.
  final TerminalThemeData? terminalTheme;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ConnectionPreviewStackEntry &&
          other.title == title &&
          other.body == body &&
          other.isStatus == isStatus &&
          other.hasPreview == hasPreview &&
          other.previewSnapshot == previewSnapshot &&
          other.nativeAcpPreviewSnapshot == nativeAcpPreviewSnapshot &&
          other.metadata == metadata &&
          other.terminalTheme == terminalTheme;

  @override
  int get hashCode => Object.hash(
    title,
    body,
    isStatus,
    hasPreview,
    previewSnapshot,
    nativeAcpPreviewSnapshot,
    metadata,
    terminalTheme,
  );
}

/// Renders one or more connection preview cards in a visibly offset stack.
class ConnectionPreviewStack extends StatefulWidget {
  /// Creates a [ConnectionPreviewStack].
  const ConnectionPreviewStack({
    required this.entries,
    this.onTap,
    this.compact = false,
    this.showTitle = true,
    super.key,
  });

  /// Hide redundant connection numbers under a project header.
  final bool showTitle;

  /// Show just the tail on short host lists. Connections retains the full preview.
  final bool compact;

  /// Cards to render in the stack, ordered from oldest to newest.
  final List<ConnectionPreviewStackEntry> entries;

  /// Called when the preview stack is tapped.
  final VoidCallback? onTap;

  @override
  State<ConnectionPreviewStack> createState() => _ConnectionPreviewStackState();
}

class _ConnectionPreviewStackState extends State<ConnectionPreviewStack> {
  /// Font-fit results keyed on the only inputs that affect them, so a preview
  /// tick that changes text but not column count skips the painter bisection.
  final _StyledFitCache _styledFits = {};

  // Last measured inputs; entries equal to their previous counterpart reuse
  // the previous layout instead of re-measuring the card chrome.
  ({
    double cardWidth,
    TextScaler textScaler,
    TextDirection textDirection,
    bool compact,
    bool showTitle,
  })?
  _measuredContext;
  List<ConnectionPreviewStackEntry> _measuredEntries = const [];
  List<_StackCardLayout> _measuredLayouts = const [];

  List<_StackCardLayout> _layoutCards(BuildContext context, double cardWidth) {
    final entries = widget.entries;
    final layoutContext = (
      compact: widget.compact,
      showTitle: widget.showTitle,
      cardWidth: cardWidth,
      textScaler: MediaQuery.textScalerOf(context),
      textDirection: Directionality.of(context),
    );
    final reusable = layoutContext == _measuredContext
        ? _measuredEntries
        : const <ConnectionPreviewStackEntry>[];
    final layouts = [
      for (var index = 0; index < entries.length; index++)
        if (index < reusable.length && reusable[index] == entries[index])
          _measuredLayouts[index]
        else
          _measureStackPreviewCard(
            context: context,
            entry: entries[index],
            showTitle: widget.showTitle,
            cardWidth: cardWidth,
            maxHeight:
                (widget.compact ? 96.0 : _stackPreviewCardHeight) +
                (entries[index].metadata != null
                    ? _stackPreviewMetadataHeight
                    : 0),
            styledFits: _styledFits,
          ),
    ];
    _measuredContext = layoutContext;
    _measuredEntries = entries;
    _measuredLayouts = layouts;
    return layouts;
  }

  @override
  Widget build(BuildContext context) {
    final entries = widget.entries;
    final onTap = widget.onTap;
    if (entries.isEmpty) {
      return const SizedBox.shrink();
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxHorizontalInset = (entries.length - 1) * 10.0;
        final cardWidth = constraints.maxWidth > maxHorizontalInset
            ? constraints.maxWidth - maxHorizontalInset
            : 0.0;
        final cardLayouts = _layoutCards(context, cardWidth);
        final stackHeight = [
          for (var index = 0; index < cardLayouts.length; index++)
            cardLayouts[index].height + (index * 14.0),
        ].reduce(math.max);

        final stack = SizedBox(
          width: double.infinity,
          height: stackHeight,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              for (var index = 0; index < entries.length; index++)
                Positioned(
                  top: index * 14.0,
                  left: index * 10.0,
                  width: cardWidth,
                  child: _ConnectionPreviewStackCard(
                    entry: entries[index],
                    showTitle: widget.showTitle,
                    height: cardLayouts[index].height,
                    styledMeasurement: cardLayouts[index].styledMeasurement,
                    opacity: index == entries.length - 1
                        ? 1
                        : 0.9 - ((entries.length - index - 2) * 0.05),
                    onTap: onTap,
                  ),
                ),
            ],
          ),
        );
        final handleTap = onTap;
        if (handleTap == null) {
          return stack;
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: handleTap,
          child: stack,
        );
      },
    );
  }
}

class _ConnectionPreviewStackCard extends StatelessWidget {
  const _ConnectionPreviewStackCard({
    required this.entry,
    required this.height,
    required this.styledMeasurement,
    required this.showTitle,
    required this.opacity,
    this.onTap,
  });

  final ConnectionPreviewStackEntry entry;
  final _StyledPreviewMeasurement? styledMeasurement;
  final double height;
  final double opacity;
  final bool showTitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final previewTheme = entry.terminalTheme;
    final backgroundColor = _previewSurfaceColor(previewTheme, colorScheme);
    final borderColor = _previewBorderColor(previewTheme, colorScheme);
    final textColor = _previewReadableTextColor(
      previewTheme,
      backgroundColor,
      colorScheme,
    );

    final effectiveOpacity = opacity.clamp(0.7, 1).toDouble();
    final container = Container(
      height: height,
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
      decoration: BoxDecoration(
        color: backgroundColor,
        border: Border.all(color: borderColor),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (showTitle) ...[
            Text(
              entry.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                color: textColor,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(height: 3),
          ],
          if (entry.metadata != null) ...[
            Text(
              entry.metadata!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                color: textColor.withAlpha(190),
              ),
            ),
            const SizedBox(height: 3),
          ],
          Expanded(
            child: ClipRect(
              child: Padding(
                padding: const EdgeInsets.only(top: _stackPreviewTextTopInset),
                child: entry.nativeAcpPreviewSnapshot == null
                    ? _AdaptiveTerminalPreviewText(
                        text: entry.body,
                        isStatus: entry.isStatus,
                        styledMeasurement: styledMeasurement,
                        previewSnapshot: entry.previewSnapshot,
                        terminalTheme: entry.terminalTheme,
                        color: textColor,
                        maxLines: _previewMaxLines,
                      )
                    : _NativeAcpConnectionPreview(
                        snapshot: entry.nativeAcpPreviewSnapshot!,
                        terminalTheme: previewTheme,
                      ),
              ),
            ),
          ),
        ],
      ),
    );
    final card = effectiveOpacity < 1
        ? Opacity(opacity: effectiveOpacity, child: container)
        : container;

    final handleTap = onTap;
    if (handleTap == null) {
      return RepaintBoundary(child: card);
    }

    return RepaintBoundary(
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: handleTap,
          borderRadius: BorderRadius.circular(12),
          child: card,
        ),
      ),
    );
  }
}

class _NativeAcpConnectionPreview extends StatelessWidget {
  const _NativeAcpConnectionPreview({
    required this.snapshot,
    this.terminalTheme,
  });

  final AcpNativePreviewSnapshot snapshot;
  final TerminalThemeData? terminalTheme;

  @override
  Widget build(BuildContext context) {
    final previewTheme = terminalTheme;
    final effectiveTheme = previewTheme == null
        ? Theme.of(context)
        : FluttyTheme.fromTerminalTheme(
            previewTheme,
            brightness: previewTheme.isDark
                ? Brightness.dark
                : Brightness.light,
          );
    final scheme = effectiveTheme.colorScheme;
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Flexible(
          child: ClipRect(
            child: OverflowBox(
              alignment: Alignment.bottomLeft,
              maxHeight: double.infinity,
              fit: OverflowBoxFit.deferToChild,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final line in snapshot.lines)
                    Padding(
                      padding: const EdgeInsets.only(bottom: _nativeRowGap),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            switch (line.kind) {
                              AcpNativePreviewKind.user => Icons.person_outline,
                              AcpNativePreviewKind.agent =>
                                Icons.smart_toy_outlined,
                              AcpNativePreviewKind.tool => Icons.terminal,
                              AcpNativePreviewKind.status => Icons.info_outline,
                            },
                            size: _nativeIconSize,
                            color: switch (line.kind) {
                              AcpNativePreviewKind.user => scheme.primary,
                              AcpNativePreviewKind.agent => scheme.onSurface,
                              AcpNativePreviewKind.tool => scheme.tertiary,
                              AcpNativePreviewKind.status =>
                                scheme.onSurfaceVariant,
                            },
                          ),
                          const SizedBox(width: 5),
                          Expanded(
                            child: Text(
                              line.text,
                              maxLines: _nativeMaxLines,
                              overflow: TextOverflow.ellipsis,
                              style: FluttyTheme.monoStyle.copyWith(
                                fontSize: _nativeFontSize,
                                height: _nativeLineHeight,
                                color: scheme.onSurface,
                                fontWeight:
                                    line.kind == AcpNativePreviewKind.user
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                              ),
                            ),
                          ),
                          if (line.active)
                            Padding(
                              padding: const EdgeInsets.only(left: 4, top: 3),
                              child: RepaintBoundary(
                                child: SizedBox.square(
                                  dimension: 7,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 1.2,
                                    color: scheme.primary,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        if (snapshot.indeterminate || snapshot.progressFraction != null) ...[
          const SizedBox(height: 4),
          RepaintBoundary(
            child: LinearProgressIndicator(
              value: snapshot.indeterminate ? null : snapshot.progressFraction,
              minHeight: 2,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ],
      ],
    );
    if (previewTheme == null) {
      return content;
    }
    return Theme(data: effectiveTheme, child: content);
  }
}

Color _previewSurfaceColor(
  TerminalThemeData? previewTheme,
  ColorScheme colorScheme,
) => previewTheme?.background ?? colorScheme.surfaceContainerHighest;

Color _previewReadableTextColor(
  TerminalThemeData? previewTheme,
  Color background,
  ColorScheme colorScheme,
) {
  if (previewTheme == null) {
    return colorScheme.onSurfaceVariant;
  }
  final blended = Color.alphaBlend(
    previewTheme.foreground.withAlpha(230),
    background,
  );
  return legibleColor(blended, background: background);
}

Color _previewBorderColor(
  TerminalThemeData? previewTheme,
  ColorScheme colorScheme,
) {
  if (previewTheme == null) {
    return Color.alphaBlend(
      colorScheme.primary.withAlpha(18),
      colorScheme.outlineVariant,
    );
  }
  final borderForeground = legibleColor(
    previewTheme.foreground,
    background: previewTheme.background,
  );
  return Color.alphaBlend(
    borderForeground.withAlpha(previewTheme.isDark ? 46 : 64),
    previewTheme.background,
  );
}

_StackCardLayout _measureStackPreviewCard({
  required BuildContext context,
  required ConnectionPreviewStackEntry entry,
  required bool showTitle,
  required double cardWidth,
  required double maxHeight,
  required _StyledFitCache styledFits,
}) {
  final textDirection = Directionality.of(context);
  final textScaler = MediaQuery.textScalerOf(context);
  final theme = Theme.of(context);
  final titleHeight = _singleLineTextHeight(
    style: theme.textTheme.labelSmall?.copyWith(fontWeight: FontWeight.w500),
    textDirection: textDirection,
    textScaler: textScaler,
  );
  final metadataHeight = entry.metadata == null
      ? 0.0
      : _singleLineTextHeight(
          style: theme.textTheme.labelSmall,
          textDirection: textDirection,
          textScaler: textScaler,
        );
  final chromeHeight =
      _stackPreviewCardVerticalPadding +
      (showTitle ? titleHeight + _stackPreviewTitleGap : 0.0) +
      (entry.metadata == null
          ? 0.0
          : metadataHeight + _stackPreviewMetadataGap);
  final previewMaxHeight = math.max<double>(0, maxHeight - chromeHeight);
  final previewTextMaxHeight = math.max<double>(
    0,
    previewMaxHeight - _stackPreviewTextTopInset,
  );
  final previewTextMaxWidth = math.max<double>(
    0,
    cardWidth - _stackPreviewCardHorizontalPadding,
  );

  final native = entry.nativeAcpPreviewSnapshot;
  if (native != null) {
    // Reserve both lines per entry and the progress track. Wrapping a
    // streaming reply or toggling progress must not move the windows below.
    final rowHeight =
        math.max(
          _nativeIconSize,
          textScaler.scale(_nativeFontSize) *
              _nativeLineHeight *
              _nativeMaxLines,
        ) +
        _nativeRowGap;
    final height =
        chromeHeight +
        _stackPreviewTextTopInset +
        native.lines.length * rowHeight +
        6;
    return (
      height: height.ceilToDouble().clamp(
        _stackPreviewMinCardHeight,
        maxHeight,
      ),
      styledMeasurement: null,
    );
  }

  final styledSnapshot = entry.previewSnapshot;
  final styledTheme = entry.terminalTheme;
  double previewHeight;
  _StyledPreviewMeasurement? styledMeasurement;
  if (styledSnapshot != null && styledTheme != null) {
    final lineCount = math.max(
      1,
      math.min(styledSnapshot.lines.length, _previewMaxLines),
    );
    final columnCount = _styledContentColumns(styledSnapshot);
    styledMeasurement = _measureStyledPreview(
      columnCount: columnCount,
      maxWidth: previewTextMaxWidth,
      textScaler: textScaler,
      cache: styledFits,
    );
    final naturalHeight = styledMeasurement.cellSize.height * lineCount;
    previewHeight =
        math.min(naturalHeight, previewTextMaxHeight) +
        _stackPreviewTextTopInset;
  } else {
    final baseStyle = FluttyTheme.monoStyle.copyWith(
      fontSize: _previewMaxFontSize,
      height: _previewLineHeight,
    );
    final fontSize = _fitPreviewFontSize(
      text: entry.body,
      maxLines: _previewMaxLines,
      constraints: BoxConstraints(maxHeight: previewTextMaxHeight),
    );
    previewHeight =
        _previewTextHeight(
          text: entry.body,
          wrapWidth: entry.isStatus ? previewTextMaxWidth : null,
          maxLines: _previewMaxLines,
          style: baseStyle.copyWith(fontSize: fontSize),
          textDirection: textDirection,
          textScaler: textScaler,
        ) +
        _stackPreviewTextTopInset;
  }
  return (
    height: (chromeHeight + math.min(previewHeight, previewMaxHeight)).clamp(
      _stackPreviewMinCardHeight,
      maxHeight,
    ),
    styledMeasurement: styledMeasurement,
  );
}

double _singleLineTextHeight({
  required TextStyle? style,
  required TextDirection textDirection,
  required TextScaler textScaler,
}) {
  final painter = TextPainter(
    text: TextSpan(text: 'Hg', style: style),
    textDirection: textDirection,
    textScaler: textScaler,
    maxLines: 1,
  )..layout();
  final height = painter.height;
  painter.dispose();
  return height;
}

class _AdaptiveTerminalPreviewText extends StatelessWidget {
  const _AdaptiveTerminalPreviewText({
    required this.text,
    required this.previewSnapshot,
    required this.terminalTheme,
    required this.color,
    required this.maxLines,
    this.styledMeasurement,
    this.isStatus = false,
  });

  final bool isStatus;
  final String text;
  final _StyledPreviewMeasurement? styledMeasurement;
  final TerminalPreviewSnapshot? previewSnapshot;
  final TerminalThemeData? terminalTheme;
  final Color color;
  final int maxLines;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final styledPreview = previewSnapshot;
      final resolvedTerminalTheme = terminalTheme;
      if (styledPreview != null && resolvedTerminalTheme != null) {
        return _StyledTerminalPreviewText(
          measurement:
              styledMeasurement ??
              _measureStyledPreview(
                columnCount: _styledContentColumns(styledPreview),
                maxWidth: constraints.maxWidth,
                textScaler: MediaQuery.textScalerOf(context),
              ),
          preview: styledPreview,
          terminalTheme: resolvedTerminalTheme,
          maxLines: maxLines,
          maxWidth: constraints.maxWidth,
          maxHeight: constraints.maxHeight,
        );
      }

      final style = FluttyTheme.monoStyle.copyWith(
        fontSize: _previewMaxFontSize,
        color: color,
        height: _previewLineHeight,
      );
      final fontSize = _fitPreviewFontSize(
        text: text,
        maxLines: maxLines,
        constraints: constraints,
      );

      final textStyle = style.copyWith(fontSize: fontSize);
      final scaler = MediaQuery.textScalerOf(context);
      var visible = text;
      // At large text sizes prefer a tail of whole lines to a clipped final
      // prompt. Do not scale the text back down against the user's preference.
      if (constraints.hasBoundedHeight && scaler.scale(fontSize) > fontSize) {
        final lineHeight = _singleLineTextHeight(
          style: textStyle,
          textDirection: Directionality.of(context),
          textScaler: scaler,
        );
        if (lineHeight > 0) {
          final count = (constraints.maxHeight / lineHeight).floor().clamp(
            1,
            maxLines,
          );
          final lines = text.split('\n');
          if (lines.length > count) {
            visible = lines.skip(lines.length - count).join('\n');
          }
        }
      }
      return Text(
        visible,
        maxLines: maxLines,
        overflow: isStatus ? TextOverflow.ellipsis : TextOverflow.clip,
        softWrap: isStatus,
        style: textStyle,
      );
    },
  );
}

class _StyledTerminalPreviewText extends StatefulWidget {
  const _StyledTerminalPreviewText({
    required this.preview,
    required this.measurement,
    required this.terminalTheme,
    required this.maxLines,
    required this.maxWidth,
    required this.maxHeight,
  });

  final TerminalPreviewSnapshot preview;
  final _StyledPreviewMeasurement measurement;
  final TerminalThemeData terminalTheme;
  final int maxLines;
  final double maxWidth;
  final double maxHeight;

  @override
  State<_StyledTerminalPreviewText> createState() =>
      _StyledTerminalPreviewTextState();
}

class _StyledTerminalPreviewTextState
    extends State<_StyledTerminalPreviewText> {
  MonkeyTerminalPainter? _painter;
  TerminalThemeData? _painterTheme;
  double? _painterFontSize;
  TextScaler? _painterTextScaler;
  int _painterGeneration = 0;

  MonkeyTerminalPainter _resolvePainter(TextScaler textScaler) {
    final existing = _painter;
    final theme = widget.terminalTheme;
    final fontSize = widget.measurement.fontSize;
    if (existing == null) {
      final created = _buildStyledPreviewPainter(
        terminalTheme: theme,
        fontSize: fontSize,
        textScaler: textScaler,
      );
      _painter = created;
      _painterTheme = theme;
      _painterFontSize = fontSize;
      _painterTextScaler = textScaler;
      _painterGeneration++;
      debugOnStyledPreviewPainterCreated?.call();
      return created;
    }

    var changed = false;
    if (_painterTheme != theme) {
      existing.theme = theme.toXtermTheme();
      _painterTheme = theme;
      changed = true;
    }
    if (_painterFontSize != fontSize) {
      existing.textStyle = TerminalStyle.fromTextStyle(
        FluttyTheme.monoStyle.copyWith(
          fontSize: fontSize,
          height: _previewLineHeight,
        ),
      );
      _painterFontSize = fontSize;
      changed = true;
    }
    if (_painterTextScaler != textScaler) {
      existing.textScaler = textScaler;
      _painterTextScaler = textScaler;
      changed = true;
    }
    if (changed) {
      _painterGeneration++;
    }
    return existing;
  }

  @override
  void dispose() {
    final painter = _painter;
    if (painter != null) {
      _painter = null;
      painter.dispose();
      debugOnStyledPreviewPainterDisposed?.call();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final textScaler = MediaQuery.textScalerOf(context);
    final lineCount = math.max(
      1,
      math.min(widget.preview.lines.length, widget.maxLines),
    );
    final painter = _resolvePainter(textScaler);
    final naturalHeight = widget.measurement.cellSize.height * lineCount;
    final height = widget.maxHeight.isFinite
        ? math.min(widget.maxHeight, naturalHeight)
        : naturalHeight;
    final paint = CustomPaint(
      painter: _TerminalPreviewPainter(
        preview: widget.preview,
        maxLines: widget.maxLines,
        painter: painter,
        painterGeneration: _painterGeneration,
      ),
    );

    return ClipRect(
      child: widget.maxWidth.isFinite
          ? SizedBox(width: widget.maxWidth, height: height, child: paint)
          : SizedBox(height: height, child: paint),
    );
  }
}

double _fitStyledPreviewFontSize({
  required int columnCount,
  required double maxWidth,
  required TextScaler textScaler,
}) {
  if (!maxWidth.isFinite || maxWidth <= 0 || columnCount <= 0) {
    return _previewMinFontSize;
  }
  // Pick the largest font size where columnCount * cellWidth(F) <= maxWidth,
  // so the snapshot content fills the card horizontally without stretching.
  var low = _previewMinFontSize;
  var high = _styledPreviewMaxFontSize;
  for (var index = 0; index < 14; index++) {
    final midpoint = (low + high) / 2;
    final painter = _buildStyledPreviewPainter(
      terminalTheme: TerminalThemes.defaultDarkTheme,
      fontSize: midpoint,
      textScaler: textScaler,
    );
    final cellWidth = painter.cellSize.width;
    painter.dispose();
    if (cellWidth * columnCount <= maxWidth) {
      low = midpoint;
    } else {
      high = midpoint;
    }
  }
  return low;
}

MonkeyTerminalPainter _buildStyledPreviewPainter({
  required TerminalThemeData terminalTheme,
  required double fontSize,
  required TextScaler textScaler,
}) => MonkeyTerminalPainter(
  theme: terminalTheme.toXtermTheme(),
  textStyle: TerminalStyle.fromTextStyle(
    FluttyTheme.monoStyle.copyWith(
      fontSize: fontSize,
      height: _previewLineHeight,
    ),
  ),
  textScaler: textScaler,
);

_StyledPreviewMeasurement _measureStyledPreview({
  required int columnCount,
  required double maxWidth,
  required TextScaler textScaler,
  _StyledFitCache? cache,
}) {
  final key = (
    columnCount: columnCount,
    maxWidth: maxWidth,
    textScaler: textScaler,
  );
  final cached = cache?[key];
  if (cached != null) {
    return cached;
  }
  debugOnStyledPreviewFontFit?.call();
  final fontSize = _fitStyledPreviewFontSize(
    columnCount: columnCount,
    maxWidth: maxWidth,
    textScaler: textScaler,
  );
  final painter = _buildStyledPreviewPainter(
    terminalTheme: TerminalThemes.defaultDarkTheme,
    fontSize: fontSize,
    textScaler: textScaler,
  );
  final cellSize = painter.cellSize;
  painter.dispose();
  final measurement = (fontSize: fontSize, cellSize: cellSize);
  if (cache != null) {
    if (cache.length >= _styledFitCacheLimit) {
      cache.remove(cache.keys.first);
    }
    cache[key] = measurement;
  }
  return measurement;
}

/// Returns the widest occupied terminal column, counting both cells of wide
/// characters. Trailing blank and empty cells stay padding, as in `text`.
int _styledContentColumns(TerminalPreviewSnapshot snapshot) {
  var columns = 0;
  for (final line in snapshot.lines) {
    final cells = line.cells;
    // A wide character ending at `columns - 1` can still extend the extent.
    final stop = math.max(0, columns - 1);
    for (var index = cells.length - 1; index >= stop; index--) {
      final codePoint = cells.getCodePoint(index);
      if (codePoint != 0 && codePoint != 0x20) {
        columns = math.max(columns, index + math.max(1, cells.getWidth(index)));
        break;
      }
    }
  }
  return math.max(1, columns);
}

class _TerminalPreviewPainter extends CustomPainter {
  const _TerminalPreviewPainter({
    required this.preview,
    required this.maxLines,
    required this.painter,
    required this.painterGeneration,
  });

  final TerminalPreviewSnapshot preview;
  final int maxLines;
  final MonkeyTerminalPainter painter;
  final int painterGeneration;

  @override
  void paint(Canvas canvas, Size size) {
    final cellData = CellData.empty();
    final cellWidth = painter.cellSize.width;
    final lineHeight = painter.cellSize.height;
    final availableRows = math.max(1, size.height ~/ lineHeight);
    final totalRows = math.min(preview.lines.length, maxLines);
    final lineCount = math.min(totalRows, availableRows);
    // Show the most recent rows when the snapshot exceeds the available height.
    final startRow = math.max(0, totalRows - lineCount);
    final visibleColumns = math.max(1, (size.width / cellWidth).ceil());

    canvas
      ..save()
      ..clipRect(Offset.zero & size)
      ..drawRect(Offset.zero & size, Paint()..color = painter.theme.background);

    // Kitty images with a negative z-index sit behind the terminal text.
    _paintImages(
      canvas,
      size,
      cellWidth: cellWidth,
      lineHeight: lineHeight,
      startRow: startRow,
      belowText: true,
    );

    for (var visibleIndex = 0; visibleIndex < lineCount; visibleIndex++) {
      final row = startRow + visibleIndex;
      final line = preview.lines[row].cells;
      final y = visibleIndex * lineHeight;
      canvas
        ..save()
        ..clipRect(Rect.fromLTWH(0, y, size.width, lineHeight));
      for (
        var column = 0;
        column < line.length && column < visibleColumns;
        column++
      ) {
        line.getCellData(column, cellData);
        final width = cellData.content >> CellContent.widthShift;
        final x = column * cellWidth;
        if (x >= size.width) {
          break;
        }
        painter.paintCell(canvas, Offset(x, y), cellData);
        if (width == 2) {
          column++;
        }
      }
      canvas.restore();
    }

    // Non-negative z-index placements and Unicode-placeholder strips draw on top.
    _paintImages(
      canvas,
      size,
      cellWidth: cellWidth,
      lineHeight: lineHeight,
      startRow: startRow,
      belowText: false,
    );
    canvas.restore();
  }

  /// Composites the snapshot's captured Kitty-graphics images, scaling their
  /// cell-space geometry to the preview's cell metrics. Mirrors the live
  /// terminal compositing in `monkey_terminal_view.dart`; failures are swallowed
  /// so an optional preview adornment never crashes the card.
  void _paintImages(
    Canvas canvas,
    Size size, {
    required double cellWidth,
    required double lineHeight,
    required int startRow,
    required bool belowText,
  }) {
    if (preview.images.isEmpty ||
        !cellWidth.isFinite ||
        !lineHeight.isFinite ||
        cellWidth <= 0 ||
        lineHeight <= 0) {
      return;
    }
    final paint = Paint()..filterQuality = FilterQuality.medium;
    for (final image in preview.images) {
      if (belowText ? image.z >= 0 : image.z < 0) {
        continue;
      }
      final xOffset = image.xOffset * cellWidth;
      final yOffset = image.yOffset * lineHeight;
      final double dstWidth;
      final double dstHeight;
      if (image.fitToWidth) {
        final maxWidth = image.colSpan * cellWidth;
        final scale = image.src.width > maxWidth
            ? maxWidth / image.src.width
            : 1.0;
        dstWidth = image.src.width * scale;
        dstHeight = image.src.height * scale;
      } else {
        // The far edges stay on cell boundaries, so an offset shrinks the
        // image, as the live terminal draws it.
        dstWidth = image.colSpan * cellWidth - xOffset;
        dstHeight = image.rowSpan * lineHeight - yOffset;
      }
      final x = image.col * cellWidth + xOffset;
      final y = (image.row - startRow) * lineHeight + yOffset;
      if (!dstWidth.isFinite ||
          !dstHeight.isFinite ||
          dstWidth <= 0 ||
          dstHeight <= 0 ||
          !x.isFinite ||
          !y.isFinite ||
          y >= size.height ||
          y + dstHeight <= 0 ||
          x >= size.width ||
          x + dstWidth <= 0) {
        continue;
      }
      try {
        canvas.drawImageRect(
          image.image,
          image.src,
          Rect.fromLTWH(x, y, dstWidth, dstHeight),
          paint,
        );
      } on Object catch (_) {
        // Preview image compositing is optional adornment; never crash the card.
      }
    }
  }

  @override
  bool shouldRepaint(covariant _TerminalPreviewPainter oldDelegate) =>
      oldDelegate.preview != preview ||
      oldDelegate.maxLines != maxLines ||
      oldDelegate.painterGeneration != painterGeneration;
}

double _fitPreviewFontSize({
  required String text,
  required int maxLines,
  required BoxConstraints constraints,
}) {
  final lines = text.split('\n').take(maxLines).toList(growable: false);
  final visibleLineCount = math.max(lines.length, 1);
  var maxFontSize = _previewMaxFontSize;
  if (constraints.maxHeight.isFinite && constraints.maxHeight > 0) {
    maxFontSize = math.min(
      maxFontSize,
      constraints.maxHeight / (visibleLineCount * _previewLineHeight),
    );
  }

  return maxFontSize.clamp(_previewMinFontSize, _previewMaxFontSize);
}

double _previewTextHeight({
  required String text,
  required double? wrapWidth,
  required int maxLines,
  required TextStyle style,
  required TextDirection textDirection,
  required TextScaler textScaler,
}) {
  if (wrapWidth == null) {
    final lineCount = math.max(text.split('\n').take(maxLines).length, 1);
    return _singleLineTextHeight(
          style: style,
          textDirection: textDirection,
          textScaler: textScaler,
        ) *
        lineCount;
  }
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: textDirection,
    textScaler: textScaler,
    maxLines: maxLines,
  )..layout(maxWidth: wrapWidth);
  // Include the 1px card border above and below the wrapped message.
  final height = painter.height + 2;
  painter.dispose();
  return height;
}
