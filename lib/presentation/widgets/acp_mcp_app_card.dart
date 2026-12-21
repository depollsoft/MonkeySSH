import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/mcp_ui.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/services/mcp_ui_host_bridge.dart';
import '../../domain/services/port_forward_browser_service.dart';
import '../models/acp_timeline.dart';
import 'acp_a2ui_card.dart';
import 'acp_chat_typography.dart';
import 'acp_floating_surface.dart';
import 'acp_mcp_app_actions.dart';
import 'acp_mcp_app_surface.dart';
import 'acp_message_thread.dart' show kAcpMessageThreadPadding;
import 'acp_tool_call.dart';
import 'acp_tool_chrome.dart' show AcpCardLeading, AcpCardMetrics;

/// Minimum height (in logical pixels) for an inline-expanded [AcpMcpAppSurface].
const double kMcpUiInlineMinHeight = 160;

/// Maximum height (in logical pixels) for an inline-expanded [AcpMcpAppSurface].
const double kMcpUiInlineMaxHeight = 480;

/// Default height (in logical pixels) before a view reports `size-changed`.
const double kMcpUiInlineDefaultHeight = 260;

/// Compact card surfacing an interactive MCP App / MCP UI attachment in a
/// tool call or assistant message.
///
/// Always starts collapsed so scrolling transcripts never auto-mount live
/// WebViews. On WebView-supported platforms (iOS, Android, macOS), users can
/// launch the app fullscreen in [AcpMcpAppSheet] or expand it inline inside a
/// height-bounded surface. On unsupported platforms (Windows, Linux), it
/// renders a fallback card with validated external-link and source-inspection
/// actions.
class AcpMcpAppCard extends StatefulWidget {
  /// Creates an MCP App card.
  const AcpMcpAppCard({
    required this.attachment,
    this.toolStatus,
    this.actions,
    this.toolTitle,
    super.key,
  });

  /// Attachment descriptor rendered by this card.
  final McpUiAttachment attachment;

  /// Optional status of the owning tool call, when not already shown by an
  /// enclosing [AcpToolCallView].
  final AcpToolStatus? toolStatus;

  /// Optional explicit action overrides; falls back to [AcpMcpAppActions.maybeOf].
  final AcpMcpAppActionsData? actions;

  /// The enclosing tool title when this attachment already has a frame.
  final String? toolTitle;

  @override
  State<AcpMcpAppCard> createState() => _AcpMcpAppCardState();
}

class _AcpMcpAppCardState extends State<AcpMcpAppCard> {
  var _inlineExpanded = false;
  var _inlineHeight = kMcpUiInlineDefaultHeight;
  var _inlineHeightClamped = false;
  var _fetchingSource = false;
  var _sourceFetchGeneration = 0;
  McpUiResourcePayload? _loadedPayload;
  ValueNotifier<McpUiAttachment>? _fullscreenAttachmentNotifier;

  bool _matchesAttachmentIdentity(McpUiAttachment other) =>
      widget.attachment.id == other.id &&
      widget.attachment.resourceUri == other.resourceUri &&
      widget.attachment.serverId == other.serverId;

  @override
  void initState() {
    super.initState();
    _loadedPayload = widget.attachment.inlineResource;
  }

  @override
  void didUpdateWidget(covariant AcpMcpAppCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.attachment != widget.attachment) {
      final notifier = _fullscreenAttachmentNotifier;
      if (notifier != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && identical(_fullscreenAttachmentNotifier, notifier)) {
            notifier.value = widget.attachment;
          }
        });
      }
    }
    if (!_matchesAttachmentIdentity(oldWidget.attachment)) {
      _inlineExpanded = false;
      _inlineHeight = kMcpUiInlineDefaultHeight;
      _inlineHeightClamped = false;
      _fetchingSource = false;
      _sourceFetchGeneration++;
      _loadedPayload = widget.attachment.inlineResource;
    } else if (widget.attachment.inlineResource != null &&
        (widget.attachment.inlineResource !=
                oldWidget.attachment.inlineResource ||
            _loadedPayload == null)) {
      _loadedPayload = widget.attachment.inlineResource;
    }
  }

  @override
  void dispose() {
    _fullscreenAttachmentNotifier = null;
    super.dispose();
  }

  AcpMcpAppActionsData? get _actions =>
      widget.actions ?? AcpMcpAppActions.maybeOf(context);

  bool get _webViewSupported =>
      _actions?.webViewSupported ?? isPortForwardBrowserSupported();

  bool get _prefersBorder => _loadedPayload?.meta.prefersBorder ?? true;

  Uri? get _externalUrl => _loadedPayload?.externalUrl;

  bool get _isExternalUrlOnly =>
      _loadedPayload?.kind == McpUiResourceKind.externalUrl &&
      _externalUrl != null;

  bool get _canInspectSource =>
      _loadedPayload?.html != null ||
      _loadedPayload?.externalUrl != null ||
      (widget.attachment.canFetchRemoteResource &&
          _actions?.readResource != null);

  void _handleSizeChanged(McpUiReportedSize size) {
    final reportedHeight = size.height;
    if (reportedHeight == null || !mounted) return;
    final clamped = reportedHeight.clamp(
      kMcpUiInlineMinHeight,
      kMcpUiInlineMaxHeight,
    );
    final isClamped = reportedHeight > kMcpUiInlineMaxHeight + 1;
    if ((clamped - _inlineHeight).abs() >= 1 ||
        isClamped != _inlineHeightClamped) {
      setState(() {
        _inlineHeight = clamped;
        _inlineHeightClamped = isClamped;
      });
    }
  }

  void _toggleInline() {
    unawaited(HapticFeedback.selectionClick());
    setState(() {
      _inlineExpanded = !_inlineExpanded;
      if (!_inlineExpanded) {
        _inlineHeightClamped = false;
      }
    });
  }

  Future<void> _openFullscreen() async {
    unawaited(HapticFeedback.selectionClick());
    if (_inlineExpanded) {
      setState(() {
        _inlineExpanded = false;
        _inlineHeightClamped = false;
      });
    }
    final notifier = ValueNotifier<McpUiAttachment>(widget.attachment);
    _fullscreenAttachmentNotifier = notifier;
    try {
      await AcpMcpAppSheet.show(
        context,
        attachment: widget.attachment,
        attachmentListenable: notifier,
        onSheetDisposed: () {
          if (identical(_fullscreenAttachmentNotifier, notifier)) {
            _fullscreenAttachmentNotifier = null;
          }
          notifier.dispose();
        },
        actions: _actions,
        initialPayload: _loadedPayload,
      );
    } finally {
      if (identical(_fullscreenAttachmentNotifier, notifier)) {
        _fullscreenAttachmentNotifier = null;
      }
    }
  }

  Future<void> _openExternalUrl(Uri uri) async {
    await openMcpUiExternalUrlWithConfirmation(
      context,
      attachment: widget.attachment,
      rawUrl: uri.toString(),
      onOpenLink: _actions?.openLink,
    );
  }

  Future<void> _inspectSource() async {
    if (_fetchingSource) return;
    final requestedAttachment = widget.attachment;
    var payload = _loadedPayload;
    if (payload == null) {
      final readResource = _actions?.readResource;
      final serverId = requestedAttachment.serverId;
      if (readResource == null ||
          serverId == null ||
          serverId.isEmpty ||
          !requestedAttachment.canFetchRemoteResource) {
        return;
      }
      final fetchGeneration = ++_sourceFetchGeneration;
      setState(() => _fetchingSource = true);
      try {
        payload = await readResource(
          serverId: serverId,
          uri: requestedAttachment.resourceUri,
        );
        if (!mounted ||
            fetchGeneration != _sourceFetchGeneration ||
            !_matchesAttachmentIdentity(requestedAttachment)) {
          return;
        }
        setState(() {
          _loadedPayload = payload;
          _fetchingSource = false;
        });
      } on Object {
        if (!mounted ||
            fetchGeneration != _sourceFetchGeneration ||
            !_matchesAttachmentIdentity(requestedAttachment)) {
          return;
        }
        setState(() => _fetchingSource = false);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('Could not load MCP App source.')),
        );
        return;
      }
    }
    if (!mounted || !_matchesAttachmentIdentity(requestedAttachment)) return;
    final source = payload.html ?? payload.externalUrl?.toString();
    if (source == null) return;
    await showMcpUiResourceSourceSheet(
      context,
      attachment: widget.attachment,
      sourceText: source,
      mimeType: payload.mimeType,
      customInspector: _actions?.inspectResourceText,
    );
  }

  String? _statusLabel() {
    if (widget.toolStatus case final status?) {
      return status.label;
    }
    if (widget.attachment.isCancelled) {
      return 'Cancelled';
    }
    return null;
  }

  IconData _statusIcon() {
    if (widget.attachment.isCancelled) {
      return Icons.cancel_outlined;
    }
    return switch (widget.toolStatus) {
      AcpToolStatus.pending => Icons.schedule,
      AcpToolStatus.running => Icons.sync,
      AcpToolStatus.paused => Icons.pause_circle_outline,
      AcpToolStatus.completed => Icons.check_circle_outline,
      AcpToolStatus.failed => Icons.error_outline,
      AcpToolStatus.cancelled => Icons.cancel_outlined,
      null => Icons.info_outline,
    };
  }

  bool get _isErrorStatus =>
      widget.attachment.isCancelled ||
      widget.toolStatus == AcpToolStatus.failed ||
      widget.toolStatus == AcpToolStatus.cancelled;

  ButtonStyle _compactPrimaryStyle(ColorScheme scheme) =>
      FilledButton.styleFrom(
        backgroundColor: scheme.primary,
        foregroundColor: scheme.onPrimary,
        elevation: 0,
        minimumSize: const Size(0, 44),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        tapTargetSize: MaterialTapTargetSize.padded,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
      );

  ButtonStyle _compactSecondaryStyle(ColorScheme scheme) =>
      OutlinedButton.styleFrom(
        foregroundColor: scheme.onSurface,
        minimumSize: const Size(0, 44),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        tapTargetSize: MaterialTapTargetSize.padded,
        side: BorderSide(color: scheme.outline),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500),
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final attachment = widget.attachment;
    final provenance = mcpUiAttachmentProvenance(attachment);
    if (attachment.isA2ui) {
      return AcpA2uiCard(
        key: ValueKey((
          attachment.id,
          attachment.serverId,
          attachment.resourceUri,
        )),
        attachment: attachment,
        actions: _actions,
        provenance: provenance,
        toolTitle: widget.toolTitle,
      );
    }
    final badgeLabel = attachment.isLegacyUiResource ? 'MCP UI' : 'MCP App';
    final statusLabel = _statusLabel();
    final webViewSupported = _webViewSupported;
    final showInlineSurface =
        webViewSupported && _inlineExpanded && !_isExternalUrlOnly;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final cardBg = scheme.surfaceContainerHighest;
    final legibleAccent = legibleColor(scheme.primary, background: cardBg);
    final iconAccent = legibleColor(
      scheme.primary,
      background: scheme.surface,
      minimumContrast: 3,
    );

    return Semantics(
      container: true,
      label: '$badgeLabel ${attachment.title}, $provenance',
      child: DecoratedBox(
        key: ValueKey('acp-mcp-app-card-${attachment.id}'),
        decoration: BoxDecoration(
          color: cardBg,
          borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(FluttyTheme.radiusMd - 1),
          child: AnimatedSize(
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: showInlineSurface
                ? _buildExpandedInline(
                    context,
                    scheme: scheme,
                    attachment: attachment,
                    provenance: provenance,
                    legibleAccent: legibleAccent,
                  )
                : _buildCollapsedCard(
                    context,
                    theme: theme,
                    scheme: scheme,
                    attachment: attachment,
                    provenance: provenance,
                    badgeLabel: badgeLabel,
                    statusLabel: statusLabel,
                    webViewSupported: webViewSupported,
                    legibleAccent: legibleAccent,
                    iconAccent: iconAccent,
                  ),
          ),
        ),
      ),
    );
  }

  Widget _buildCollapsedCard(
    BuildContext context, {
    required ThemeData theme,
    required ColorScheme scheme,
    required McpUiAttachment attachment,
    required String provenance,
    required String badgeLabel,
    required String? statusLabel,
    required bool webViewSupported,
    required Color legibleAccent,
    required Color iconAccent,
  }) {
    final mono = AcpChatTypography.monoStyleOf(context);
    final leadingIcon = _isExternalUrlOnly
        ? Icons.link_rounded
        : Icons.widgets_outlined;

    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: scheme.surface,
                  borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                child: Icon(leadingIcon, size: 16, color: iconAccent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            attachment.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: FluttyTheme.displayMono(
                              fontSize: 14,
                              color: scheme.onSurface,
                              letterSpacing: -0.2,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _MetaTag(
                          label: badgeLabel,
                          color: legibleAccent,
                          background: Color.alphaBlend(
                            scheme.primary.withValues(alpha: 0.12),
                            scheme.surfaceContainerHighest,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            provenance,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: mono.copyWith(
                              fontSize: 11.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        if (statusLabel != null) ...[
                          const SizedBox(width: 8),
                          _InlineStatus(
                            icon: _statusIcon(),
                            label: statusLabel,
                            color: _isErrorStatus
                                ? scheme.error
                                : scheme.onSurfaceVariant,
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (!webViewSupported && !_isExternalUrlOnly) ...[
            const SizedBox(height: 10),
            DecoratedBox(
              decoration: BoxDecoration(
                color: scheme.surface,
                borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(
                        Icons.info_outline_rounded,
                        size: 15,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Interactive MCP Apps require an embedded WebView, '
                        'which is unavailable on this platform.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: FluttyTheme.spacingSm,
            runSpacing: FluttyTheme.spacingXs,
            children: [
              if (_isExternalUrlOnly) ...[
                FilledButton.icon(
                  style: _compactPrimaryStyle(scheme),
                  onPressed: () => unawaited(_openExternalUrl(_externalUrl!)),
                  icon: const Icon(Icons.open_in_new_rounded, size: 15),
                  label: const Text('Open link'),
                ),
                if (_canInspectSource)
                  OutlinedButton.icon(
                    style: _compactSecondaryStyle(scheme),
                    onPressed: _fetchingSource
                        ? null
                        : () => unawaited(_inspectSource()),
                    icon: const Icon(Icons.code_rounded, size: 15),
                    label: const Text('Inspect source'),
                  ),
              ] else if (webViewSupported) ...[
                FilledButton.icon(
                  style: _compactPrimaryStyle(scheme),
                  onPressed: () => unawaited(_openFullscreen()),
                  icon: const Icon(Icons.open_in_full_rounded, size: 15),
                  label: const Text('Open'),
                ),
                OutlinedButton.icon(
                  style: _compactSecondaryStyle(scheme),
                  onPressed: _toggleInline,
                  icon: const Icon(Icons.expand_more_rounded, size: 17),
                  label: const Text('Show inline'),
                ),
              ] else ...[
                if (_externalUrl case final url?)
                  FilledButton.icon(
                    style: _compactPrimaryStyle(scheme),
                    onPressed: () => unawaited(_openExternalUrl(url)),
                    icon: const Icon(Icons.open_in_new_rounded, size: 15),
                    label: const Text('Open link'),
                  ),
                if (_canInspectSource)
                  OutlinedButton.icon(
                    style: _compactSecondaryStyle(scheme),
                    onPressed: _fetchingSource
                        ? null
                        : () => unawaited(_inspectSource()),
                    icon: _fetchingSource
                        ? SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: legibleAccent,
                            ),
                          )
                        : const Icon(Icons.code_rounded, size: 15),
                    label: const Text('Inspect source'),
                  ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildExpandedInline(
    BuildContext context, {
    required ColorScheme scheme,
    required McpUiAttachment attachment,
    required String provenance,
    required Color legibleAccent,
  }) {
    final mono = AcpChatTypography.monoStyleOf(context);
    final openTint = Color.alphaBlend(
      scheme.primary.withValues(alpha: 0.14),
      scheme.surfaceContainerHighest,
    );
    final openFg = legibleColor(scheme.primary, background: openTint);

    final surfaceFrame = Container(
      key: ValueKey('acp-mcp-app-inline-${attachment.id}'),
      height: _inlineHeight,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: _prefersBorder
            ? BorderRadius.circular(FluttyTheme.radiusSm)
            : null,
        border: _prefersBorder ? Border.all(color: scheme.outline) : null,
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          AcpMcpAppSurface(
            attachment: attachment,
            actions: _actions,
            initialPayload: _loadedPayload,
            onPayloadLoaded: (payload) {
              if (!mounted ||
                  !_matchesAttachmentIdentity(attachment) ||
                  _loadedPayload == payload) {
                return;
              }
              setState(() => _loadedPayload = payload);
            },
            onSizeChanged: _handleSizeChanged,
            onRequestDisplayMode: (requested) async {
              if (requested == McpUiDisplayMode.fullscreen && mounted) {
                unawaited(_openFullscreen());
                return McpUiDisplayMode.fullscreen;
              }
              return McpUiDisplayMode.inline;
            },
            onRequestTeardown: () {
              if (mounted && _inlineExpanded) {
                setState(() {
                  _inlineExpanded = false;
                  _inlineHeightClamped = false;
                });
              }
            },
          ),
          if (_inlineHeightClamped)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: 28,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        scheme.surface.withValues(alpha: 0),
                        scheme.surface.withValues(alpha: 0.92),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 6, 4),
          child: Row(
            children: [
              Icon(Icons.widgets_outlined, size: 15, color: legibleAccent),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      attachment.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: FluttyTheme.displayMono(
                        fontSize: 13,
                        color: scheme.onSurface,
                        letterSpacing: -0.2,
                      ),
                    ),
                    Text(
                      provenance,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono.copyWith(
                        fontSize: 10.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: scheme.onSurfaceVariant,
                  minimumSize: const Size(44, 36),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  tapTargetSize: MaterialTapTargetSize.padded,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                  ),
                  textStyle: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                onPressed: _toggleInline,
                icon: const Icon(Icons.expand_less_rounded, size: 17),
                label: const Text('Hide'),
              ),
              const SizedBox(width: 2),
              TextButton.icon(
                style: TextButton.styleFrom(
                  backgroundColor: openTint,
                  foregroundColor: openFg,
                  minimumSize: const Size(44, 36),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  tapTargetSize: MaterialTapTargetSize.padded,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                  ),
                  textStyle: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                onPressed: () => unawaited(_openFullscreen()),
                icon: const Icon(Icons.open_in_full_rounded, size: 14),
                label: const Text('Open'),
              ),
            ],
          ),
        ),
        Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
        if (_prefersBorder)
          Padding(padding: const EdgeInsets.all(6), child: surfaceFrame)
        else
          surfaceFrame,
        if (_inlineHeightClamped) ...[
          Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
          Material(
            color: scheme.surface,
            child: InkWell(
              key: ValueKey('acp-mcp-app-expand-cue-${attachment.id}'),
              onTap: () => unawaited(_openFullscreen()),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 40),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.open_in_full_rounded,
                        size: 13,
                        color: legibleColor(
                          scheme.primary,
                          background: scheme.surface,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        'Expand full view',
                        style: mono.copyWith(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: legibleColor(
                            scheme.primary,
                            background: scheme.surface,
                          ),
                        ),
                      ),
                    ],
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

class _MetaTag extends StatelessWidget {
  const _MetaTag({
    required this.label,
    required this.color,
    required this.background,
  });

  final String label;
  final Color color;
  final Color background;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(5),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      child: Text(
        label,
        style: AcpChatTypography.monoStyleOf(
          context,
        ).copyWith(fontSize: 10.5, fontWeight: FontWeight.w600, color: color),
      ),
    ),
  );
}

class _InlineStatus extends StatelessWidget {
  const _InlineStatus({
    required this.icon,
    required this.label,
    required this.color,
  });

  final IconData icon;
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(icon, size: 12, color: color),
      const SizedBox(width: 3),
      Text(
        label,
        style: AcpChatTypography.monoStyleOf(
          context,
        ).copyWith(fontSize: 10.5, fontWeight: FontWeight.w600, color: color),
      ),
    ],
  );
}

/// Compact dismissible dock strip shown above the chat composer whenever one or
/// more MCP Apps have attached model context via `ui/update-model-context`.
class AcpMcpUiModelContextBar extends StatelessWidget {
  /// Creates an MCP App model-context indicator bar.
  const AcpMcpUiModelContextBar({
    required this.contexts,
    required this.onClear,
    super.key,
  });

  /// Active per-app model contexts queued for the next prompt turn.
  final List<McpUiModelContext> contexts;

  /// Clears all stored MCP App model contexts for the current session.
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    if (contexts.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final titles = <String>[
      for (final entry in contexts)
        if (entry.title != null && entry.title!.trim().isNotEmpty)
          entry.title!.trim(),
    ];
    final titlesSummary = titles.join(' · ');
    final tooltipText = titles.isEmpty
        ? 'Attached context from ${contexts.length} MCP app(s)'
        : titles.join(', ');

    final fillColor = resolveAcpFloatingSurfaceColor(
      scheme,
      tint: scheme.primary,
      tintOpacity: isDark ? 0.11 : 0.06,
    );
    final borderColor = Color.alphaBlend(
      scheme.primary.withValues(alpha: isDark ? 0.34 : 0.24),
      scheme.outlineVariant,
    );
    final accentColor = legibleColor(scheme.primary, background: fillColor);
    final mono = AcpChatTypography.monoStyleOf(context);

    return Semantics(
      container: true,
      liveRegion: true,
      label: titles.isEmpty
          ? 'MCP app context attached (${contexts.length})'
          : 'MCP app context attached (${contexts.length}): $titlesSummary',
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          kAcpMessageThreadPadding.left,
          6,
          kAcpMessageThreadPadding.right,
          0,
        ),
        child: Tooltip(
          message: tooltipText,
          child: AcpFloatingSurface(
            surfaceKey: const ValueKey('acp-mcp-ui-model-context-bar'),
            color: fillColor,
            borderColor: borderColor,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(
                start: AcpCardMetrics.inset,
              ),
              child: Row(
                children: [
                  ExcludeSemantics(
                    child: AcpCardLeading(
                      child: Icon(
                        Icons.widgets_outlined,
                        size: AcpCardMetrics.leadingExtent,
                        color: accentColor,
                      ),
                    ),
                  ),
                  const SizedBox(width: AcpCardMetrics.leadingGap),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'MCP app context attached (${contexts.length})',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: mono.copyWith(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurface,
                            ),
                          ),
                          if (titlesSummary.isNotEmpty)
                            Text(
                              titlesSummary,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: mono.copyWith(
                                fontSize: 11,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('acp-mcp-ui-model-context-clear'),
                    tooltip: 'Clear MCP app context',
                    onPressed: onClear,
                    padding: const EdgeInsetsDirectional.only(
                      start:
                          44 -
                          AcpCardMetrics.disclosureSize -
                          AcpCardMetrics.inset,
                      end: AcpCardMetrics.inset,
                    ),
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    style: IconButton.styleFrom(
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      minimumSize: const Size(44, 44),
                      padding: const EdgeInsetsDirectional.only(
                        start:
                            44 -
                            AcpCardMetrics.disclosureSize -
                            AcpCardMetrics.inset,
                        end: AcpCardMetrics.inset,
                      ),
                    ),
                    iconSize: AcpCardMetrics.disclosureSize,
                    icon: Icon(
                      Icons.close_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
