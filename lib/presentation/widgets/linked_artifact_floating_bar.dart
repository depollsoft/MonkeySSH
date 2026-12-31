import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/models/window_linked_artifact.dart';
import 'acp_floating_surface.dart';
import 'linked_artifact_icon.dart';
import 'scroll_edge_fade.dart';

/// Launches a validated HTTPS linked artifact URI in the external browser.
typedef LinkedArtifactUrlLauncher = Future<void> Function(Uri uri);

/// Opens a remote-host `file` artifact inside MonkeySSH's SFTP viewer.
typedef LinkedArtifactFileOpener = Future<void> Function(
  WindowLinkedArtifact artifact,
);

/// Default external URL opener for linked artifacts.
Future<void> launchLinkedArtifactUrl(Uri uri) async {
  await launchUrl(uri, mode: LaunchMode.externalApplication);
}

/// Minimum interactive touch target for floating artifact controls, matching
/// Apple HIG (44pt) and Material (48dp) guidelines.
double _minFloatingTouchTargetFor(TargetPlatform platform) =>
    switch (platform) {
      TargetPlatform.iOS || TargetPlatform.macOS => 44.0,
      _ => kMinInteractiveDimension,
    };

/// Top clearance reserved in scrollable chat transcripts while
/// [LinkedArtifactFloatingBar] floats over the viewport top.
const double kLinkedArtifactFloatingBarHeight = 56;

/// Computes the vertical clearance needed for [LinkedArtifactFloatingBar] in
/// [context], accounting for platform touch targets and active text scaling
/// (including accessibility text scale and chat font zoom).
double linkedArtifactFloatingBarHeightOf(BuildContext context) =>
    linkedArtifactFloatingBarHeightFor(
      Theme.of(context).platform,
      textScaler: MediaQuery.textScalerOf(context),
    );

/// Platform- and text-scale-aware top clearance reserved in scrollable chat
/// transcripts while [LinkedArtifactFloatingBar] floats over the viewport top.
double linkedArtifactFloatingBarHeightFor(
  TargetPlatform platform, {
  TextScaler textScaler = TextScaler.noScaling,
}) {
  final minTouchTarget = _minFloatingTouchTargetFor(platform);
  final scaledPrimaryLine = textScaler.scale(12.5) * 1.2;
  final scaledStatusLine = textScaler.scale(11.5) * 1.2;
  final contentHeight = math.max<double>(
    15,
    math.max(scaledPrimaryLine, scaledStatusLine),
  );
  // Capsule vertical padding (5 top + 5 bottom) + 1px top/bottom border.
  final capsuleHeight = math.max<double>(30, contentHeight + 10) + 2;
  final controlHeight = math.max(minTouchTarget, capsuleHeight);
  // Bar top padding (2) + scroll view bottom padding (4) + 2px rounding slack.
  return (controlHeight + 8).ceilToDouble();
}

/// Maximum number of individual artifact pills shown before collapsing the
/// remainder into a `+N` pill that opens the full sheet.
const int kMaxFloatingLinkedArtifactPills = 4;

/// Floating row of quiet capsule pills showing the current chat or terminal's
/// linked pull requests and other agent-reported artifacts.
///
/// Built with [AcpFloatingSurface] and [ScrollEdgeFade] so no boxed bar or
/// divider cuts across the screen and open space beside the pills stays
/// interactive for the transcript or terminal underneath.
class LinkedArtifactFloatingBar extends StatelessWidget {
  /// Creates a top-floating linked artifacts pill bar.
  const LinkedArtifactFloatingBar({
    required this.artifacts,
    required this.onOpenSheet,
    this.onOpenUrl = launchLinkedArtifactUrl,
    this.onOpenFile,
    this.horizontalPadding = 12,
    this.collapsed = false,
    this.onToggleCollapsed,
    this.barKey,
    super.key,
  });

  /// Artifacts linked to the active window or conversation.
  final List<WindowLinkedArtifact> artifacts;

  /// Opens the linked-artifacts sheet for inspection, copying, or hiding.
  final VoidCallback onOpenSheet;

  /// Launches a recognized pull request or issue directly in the browser.
  final LinkedArtifactUrlLauncher onOpenUrl;

  /// Opens a local remote-host `file` artifact over SFTP in MonkeySSH's viewer.
  final LinkedArtifactFileOpener? onOpenFile;

  /// Horizontal inset aligning the pills with the content column.
  final double horizontalPadding;

  /// When true (used on PTY terminals to keep row 1 clear for TUIs), shrinks
  /// to an unobtrusive corner button that restores the full row on tap.
  final bool collapsed;

  /// Optional toggle enabling collapse/expand on PTY terminal viewports.
  final VoidCallback? onToggleCollapsed;

  /// Optional test key applied to the floating bar root.
  final Key? barKey;

  @override
  Widget build(BuildContext context) {
    final sorted = sortWindowLinkedArtifacts(artifacts);
    if (sorted.isEmpty) return const SizedBox.shrink();

    if (collapsed && onToggleCollapsed != null) {
      return Padding(
        key: barKey ?? const ValueKey('linked-artifact-floating-bar'),
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          2,
          horizontalPadding,
          2,
        ),
        child: Align(
          alignment: AlignmentDirectional.topEnd,
          heightFactor: 1,
          child: _CollapsedFloatingArtifactToggle(
            primary: sorted.first,
            count: sorted.length,
            onTap: onToggleCollapsed!,
            onLongPress: onOpenSheet,
          ),
        ),
      );
    }

    final visible = sorted.length > kMaxFloatingLinkedArtifactPills
        ? sorted.take(kMaxFloatingLinkedArtifactPills).toList(growable: false)
        : sorted;
    final overflowCount = sorted.length - visible.length;

    return Padding(
      key: barKey ?? const ValueKey('linked-artifact-floating-bar'),
      padding: const EdgeInsets.only(top: 2),
      child: Align(
        alignment: AlignmentDirectional.topStart,
        heightFactor: 1,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: ScrollEdgeFade(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: EdgeInsetsDirectional.fromSTEB(
                    horizontalPadding,
                    0,
                    onToggleCollapsed != null ? 4 : horizontalPadding,
                    4,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < visible.length; i++) ...[
                        if (i > 0) const SizedBox(width: 8),
                        _LinkedArtifactFloatingChip(
                          chipKey: ValueKey('linked-artifact-floating-pill-$i'),
                          artifact: visible[i],
                          onOpenSheet: onOpenSheet,
                          onOpenUrl: onOpenUrl,
                          onOpenFile: onOpenFile,
                        ),
                      ],
                      if (overflowCount > 0) ...[
                        const SizedBox(width: 8),
                        _OverflowFloatingChip(
                          extraCount: overflowCount,
                          totalCount: sorted.length,
                          onTap: onOpenSheet,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            if (onToggleCollapsed != null) ...[
              Padding(
                padding: EdgeInsetsDirectional.fromSTEB(
                  2,
                  0,
                  horizontalPadding,
                  4,
                ),
                child: _CollapseFloatingBarButton(onTap: onToggleCollapsed!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _LinkedArtifactFloatingChip extends StatelessWidget {
  const _LinkedArtifactFloatingChip({
    required this.artifact,
    required this.onOpenSheet,
    required this.onOpenUrl,
    this.onOpenFile,
    this.chipKey,
  });

  final WindowLinkedArtifact artifact;
  final VoidCallback onOpenSheet;
  final LinkedArtifactUrlLauncher onOpenUrl;
  final LinkedArtifactFileOpener? onOpenFile;
  final Key? chipKey;

  bool get _usesMonoPrimary {
    if (artifact.isLocalFile) {
      return artifact.title == null || artifact.title!.isEmpty;
    }
    return artifact.isMonoCompactLabel;
  }

  String get _primaryLabel {
    if (artifact.isLocalFile) {
      final title = artifact.title;
      if (title != null && title.isNotEmpty) return title;
      return artifact.compactLabel;
    }
    if (artifact.isMonoCompactLabel) return artifact.compactLabel;
    final title = artifact.title;
    if (title != null && title.isNotEmpty) return title;
    return artifact.compactLabel;
  }

  String? get _secondaryStatusLabel {
    final status = artifact.statusLabel;
    if (status == null) return null;
    if (artifact.isLocalFile) {
      return artifact.status == LinkedArtifactStatus.draft ? status : null;
    }
    if (artifact.isMonoCompactLabel) return status;
    final hasTitle = artifact.title != null && artifact.title!.isNotEmpty;
    if (!hasTitle) return status;
    return null;
  }

  String get _tooltip {
    final status = artifact.statusLabel;
    final statusPart = status == null ? '' : ' · $status';
    if (artifact.isLocalFile) {
      final label = artifact.displayTitle;
      final pathPart = artifact.path != null && artifact.path != label
          ? ' (${artifact.path})'
          : '';
      return onOpenFile != null
          ? '$label$statusPart$pathPart (tap to view over SFTP, hold for details)'
          : '$label$statusPart$pathPart (tap to inspect)';
    }
    final title = artifact.title;
    final titlePart = title != null && title.isNotEmpty ? ' — $title' : '';
    final header =
        '${artifact.kind.displayLabel} ${artifact.compactLabel}$statusPart$titlePart';
    return artifact.isRecognizedDirectOpenUrl
        ? '$header (tap to open, hold for details)'
        : '$header (tap to inspect)';
  }

  String get _semanticsLabel {
    final status = artifact.statusLabel;
    final statusPart = status == null ? '' : ', $status';
    return '${artifact.categoryDisplayLabel} $_primaryLabel$statusPart';
  }

  String get _semanticsHint {
    if (artifact.isLocalFile && onOpenFile != null) {
      return 'Double tap to open in file viewer, or long press for details';
    }
    if (artifact.isRecognizedDirectOpenUrl) {
      return 'Double tap to open in browser, or long press for details';
    }
    return 'Double tap to show linked artifacts';
  }

  void _handleTap() {
    if (artifact.isLocalFile) {
      final openFile = onOpenFile;
      if (openFile != null) {
        unawaited(openFile(artifact));
        return;
      }
      onOpenSheet();
      return;
    }
    if (artifact.isRecognizedDirectOpenUrl) {
      final uri = artifact.parsedUri;
      if (uri != null) {
        unawaited(onOpenUrl(uri));
        return;
      }
    }
    onOpenSheet();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fill = resolveAcpFloatingSurfaceColor(scheme);
    final fg = legibleColor(scheme.onSurface, background: fill);
    final muted = legibleColor(scheme.onSurfaceVariant, background: fill);
    final primaryText = _primaryLabel;
    final statusText = _secondaryStatusLabel;
    final useMono = _usesMonoPrimary;

    final capsule = _FloatingArtifactCapsule(
      child: InkWell(
        key: chipKey,
        onTap: _handleTap,
        onLongPress: onOpenSheet,
        onSecondaryTap: onOpenSheet,
        borderRadius: BorderRadius.circular(999),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 30),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                LinkedArtifactIcon(artifact: artifact, size: 15, color: muted),
                const SizedBox(width: 5),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 168),
                  child: Text(
                    primaryText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    softWrap: false,
                    style: useMono
                        ? FluttyTheme.monoStyle.copyWith(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            height: 1.2,
                            letterSpacing: 0,
                            color: fg,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          )
                        : (theme.textTheme.labelMedium ?? const TextStyle())
                              .copyWith(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                height: 1.2,
                                letterSpacing: 0,
                                color: fg,
                              ),
                  ),
                ),
                if (statusText != null) ...[
                  Text(
                    ' · $statusText',
                    maxLines: 1,
                    softWrap: false,
                    style: (theme.textTheme.labelSmall ?? const TextStyle())
                        .copyWith(
                          fontSize: 11.5,
                          height: 1.2,
                          letterSpacing: 0,
                          color: muted,
                        ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );

    final minTouchTarget = _minFloatingTouchTargetFor(theme.platform);
    return Semantics(
      container: true,
      button: true,
      label: _semanticsLabel,
      hint: _semanticsHint,
      child: Tooltip(
        message: _tooltip,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _handleTap,
          onLongPress: onOpenSheet,
          onSecondaryTap: onOpenSheet,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: minTouchTarget,
              minWidth: minTouchTarget,
            ),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: ExcludeSemantics(child: capsule),
            ),
          ),
        ),
      ),
    );
  }
}

class _OverflowFloatingChip extends StatelessWidget {
  const _OverflowFloatingChip({
    required this.extraCount,
    required this.totalCount,
    required this.onTap,
  });

  final int extraCount;
  final int totalCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fill = resolveAcpFloatingSurfaceColor(scheme);
    final muted = legibleColor(scheme.onSurfaceVariant, background: fill);
    final capsule = _FloatingArtifactCapsule(
      child: InkWell(
        key: const ValueKey('linked-artifact-floating-more'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 30),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: Text(
                '+$extraCount',
                maxLines: 1,
                softWrap: false,
                style: FluttyTheme.monoStyle.copyWith(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  height: 1.2,
                  letterSpacing: 0,
                  color: muted,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final minTouchTarget = _minFloatingTouchTargetFor(
      Theme.of(context).platform,
    );
    return Semantics(
      container: true,
      button: true,
      label: 'Show all $totalCount linked artifacts',
      child: Tooltip(
        message: 'Show all $totalCount linked artifacts',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: minTouchTarget,
              minWidth: minTouchTarget,
            ),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: ExcludeSemantics(child: capsule),
            ),
          ),
        ),
      ),
    );
  }
}

class _CollapseFloatingBarButton extends StatelessWidget {
  const _CollapseFloatingBarButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fill = resolveAcpFloatingSurfaceColor(scheme);
    final muted = legibleColor(scheme.onSurfaceVariant, background: fill);
    final capsule = _FloatingArtifactCapsule(
      child: InkWell(
        key: const ValueKey('linked-artifact-floating-collapse'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: SizedBox(
          width: 30,
          height: 30,
          child: Center(
            child: Icon(Icons.close_rounded, size: 15, color: muted),
          ),
        ),
      ),
    );
    final minTouchTarget = _minFloatingTouchTargetFor(
      Theme.of(context).platform,
    );
    return Semantics(
      container: true,
      button: true,
      label: 'Collapse linked artifacts bar',
      child: Tooltip(
        message: 'Collapse linked artifacts',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: minTouchTarget,
              minWidth: minTouchTarget,
            ),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: ExcludeSemantics(child: capsule),
            ),
          ),
        ),
      ),
    );
  }
}

class _CollapsedFloatingArtifactToggle extends StatelessWidget {
  const _CollapsedFloatingArtifactToggle({
    required this.primary,
    required this.count,
    required this.onTap,
    required this.onLongPress,
  });

  final WindowLinkedArtifact primary;
  final int count;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fill = resolveAcpFloatingSurfaceColor(scheme);
    final muted = legibleColor(scheme.onSurfaceVariant, background: fill);
    final capsule = _FloatingArtifactCapsule(
      child: InkWell(
        key: const ValueKey('linked-artifact-floating-expand'),
        onTap: onTap,
        onLongPress: onLongPress,
        onSecondaryTap: onLongPress,
        borderRadius: BorderRadius.circular(999),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 30, minWidth: 30),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                LinkedArtifactIcon(artifact: primary, size: 15, color: muted),
                if (count > 1) ...[
                  const SizedBox(width: 4),
                  Text(
                    '$count',
                    style: FluttyTheme.monoStyle.copyWith(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                      color: muted,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    final minTouchTarget = _minFloatingTouchTargetFor(
      Theme.of(context).platform,
    );
    return Semantics(
      container: true,
      button: true,
      label: count == 1
          ? 'Show linked artifact'
          : 'Show $count linked artifacts',
      child: Tooltip(
        message: count == 1
            ? 'Show linked artifact'
            : 'Show $count linked artifacts',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          onLongPress: onLongPress,
          onSecondaryTap: onLongPress,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: minTouchTarget,
              minWidth: minTouchTarget,
            ),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: ExcludeSemantics(child: capsule),
            ),
          ),
        ),
      ),
    );
  }
}

/// Elevated floating capsule shell matching MonkeySSH's top-floating unread
/// digest pill so linked artifacts clearly lift off content scrolling directly
/// behind them in both dark and light themes.
class _FloatingArtifactCapsule extends StatelessWidget {
  const _FloatingArtifactCapsule({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    final fill = resolveAcpFloatingSurfaceColor(scheme);
    final border = resolveAcpFloatingBorderColor(scheme);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: border),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.42 : 0.10),
            blurRadius: isDark ? 10 : 8,
            offset: Offset(0, isDark ? 3 : 2),
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.24 : 0.05),
            blurRadius: 2,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(999),
        child: Material(type: MaterialType.transparency, child: child),
      ),
    );
  }
}
