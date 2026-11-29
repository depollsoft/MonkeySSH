import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../domain/models/mcp_ui.dart';
import '../../domain/services/mcp_ui_host_bridge.dart';
import '../../domain/services/port_forward_browser_service.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_mcp_app_actions.dart';
import 'acp_mcp_app_surface.dart';
import 'acp_tool_call.dart';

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
    super.key,
  });

  /// Attachment descriptor rendered by this card.
  final McpUiAttachment attachment;

  /// Optional status of the owning tool call, when attached to a tool call.
  final AcpToolStatus? toolStatus;

  /// Optional explicit action overrides; falls back to [AcpMcpAppActions.maybeOf].
  final AcpMcpAppActionsData? actions;

  @override
  State<AcpMcpAppCard> createState() => _AcpMcpAppCardState();
}

class _AcpMcpAppCardState extends State<AcpMcpAppCard> {
  var _inlineExpanded = false;
  var _inlineHeight = kMcpUiInlineDefaultHeight;
  var _fetchingSource = false;
  McpUiResourcePayload? _loadedPayload;
  ValueNotifier<McpUiAttachment>? _fullscreenAttachmentNotifier;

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
    if (oldWidget.attachment.id != widget.attachment.id ||
        oldWidget.attachment.resourceUri != widget.attachment.resourceUri) {
      _inlineExpanded = false;
      _inlineHeight = kMcpUiInlineDefaultHeight;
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
    if ((clamped - _inlineHeight).abs() >= 1) {
      setState(() => _inlineHeight = clamped);
    }
  }

  Future<void> _openFullscreen() async {
    if (_inlineExpanded) {
      setState(() => _inlineExpanded = false);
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
    var payload = _loadedPayload;
    if (payload == null) {
      final readResource = _actions?.readResource;
      final serverId = widget.attachment.serverId;
      if (readResource == null ||
          serverId == null ||
          serverId.isEmpty ||
          !widget.attachment.canFetchRemoteResource) {
        return;
      }
      setState(() => _fetchingSource = true);
      try {
        payload = await readResource(
          serverId: serverId,
          uri: widget.attachment.resourceUri,
        );
        if (!mounted) return;
        setState(() {
          _loadedPayload = payload;
          _fetchingSource = false;
        });
      } on Object {
        if (!mounted) return;
        setState(() => _fetchingSource = false);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('Could not load MCP App source.')),
        );
        return;
      }
    }
    if (!mounted) return;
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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final attachment = widget.attachment;
    final provenance = mcpUiAttachmentProvenance(attachment);
    final badgeLabel = attachment.isLegacyUiResource ? 'MCP UI' : 'MCP App';
    final statusLabel = _statusLabel();
    final webViewSupported = _webViewSupported;

    return Semantics(
      container: true,
      label: '$badgeLabel ${attachment.title}, $provenance',
      child: DecoratedBox(
        key: ValueKey('acp-mcp-app-card-${attachment.id}'),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.all(FluttyTheme.spacingSm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                    ),
                    child: Icon(
                      Icons.widgets_outlined,
                      size: 16,
                      color: scheme.primary,
                    ),
                  ),
                  const SizedBox(width: FluttyTheme.spacingSm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            _BadgeChip(
                              label: badgeLabel,
                              background: scheme.primary.withValues(
                                alpha: 0.14,
                              ),
                              foreground: scheme.primary,
                            ),
                            if (statusLabel != null) ...[
                              const SizedBox(width: 6),
                              _BadgeChip(
                                label: statusLabel,
                                background: attachment.isCancelled
                                    ? scheme.error.withValues(alpha: 0.14)
                                    : scheme.surfaceContainerHigh,
                                foreground: attachment.isCancelled
                                    ? scheme.error
                                    : scheme.onSurfaceVariant,
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          attachment.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                        Text(
                          provenance,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AcpChatTypography.monoStyleOf(context)
                              .copyWith(
                                fontSize: 11,
                                color: scheme.onSurfaceVariant,
                              ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (!webViewSupported && !_isExternalUrlOnly) ...[
                const SizedBox(height: FluttyTheme.spacingSm),
                Text(
                  'Interactive MCP Apps require an embedded WebView, which '
                  'is unavailable on this platform.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: FluttyTheme.spacingSm),
              Wrap(
                spacing: FluttyTheme.spacingSm,
                runSpacing: FluttyTheme.spacingXs,
                children: [
                  if (_isExternalUrlOnly) ...[
                    FilledButton.tonalIcon(
                      onPressed: () =>
                          unawaited(_openExternalUrl(_externalUrl!)),
                      icon: const Icon(Icons.open_in_new_rounded, size: 16),
                      label: const Text('Open link'),
                    ),
                    if (_canInspectSource)
                      OutlinedButton.icon(
                        onPressed: _fetchingSource
                            ? null
                            : () => unawaited(_inspectSource()),
                        icon: const Icon(Icons.code_rounded, size: 16),
                        label: const Text('Inspect source'),
                      ),
                  ] else if (webViewSupported) ...[
                    FilledButton.tonalIcon(
                      onPressed: () => unawaited(_openFullscreen()),
                      icon: const Icon(Icons.open_in_full_rounded, size: 16),
                      label: const Text('Open'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () =>
                          setState(() => _inlineExpanded = !_inlineExpanded),
                      icon: Icon(
                        _inlineExpanded
                            ? Icons.visibility_off_outlined
                            : Icons.visibility_outlined,
                        size: 16,
                      ),
                      label: Text(_inlineExpanded ? 'Hide' : 'Show inline'),
                    ),
                  ] else ...[
                    if (_externalUrl case final url?)
                      FilledButton.tonalIcon(
                        onPressed: () => unawaited(_openExternalUrl(url)),
                        icon: const Icon(Icons.open_in_new_rounded, size: 16),
                        label: const Text('Open link'),
                      ),
                    if (_canInspectSource)
                      OutlinedButton.icon(
                        onPressed: _fetchingSource
                            ? null
                            : () => unawaited(_inspectSource()),
                        icon: _fetchingSource
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.code_rounded, size: 16),
                        label: const Text('Inspect source'),
                      ),
                  ],
                ],
              ),
              if (webViewSupported && _inlineExpanded && !_isExternalUrlOnly)
                Padding(
                  padding: const EdgeInsets.only(top: FluttyTheme.spacingSm),
                  child: Container(
                    key: ValueKey('acp-mcp-app-inline-${attachment.id}'),
                    height: _inlineHeight,
                    clipBehavior: Clip.antiAlias,
                    decoration: BoxDecoration(
                      color: scheme.surface,
                      borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                      border: _prefersBorder
                          ? Border.all(color: scheme.outline)
                          : null,
                    ),
                    child: AcpMcpAppSurface(
                      attachment: attachment,
                      actions: _actions,
                      initialPayload: _loadedPayload,
                      onPayloadLoaded: (payload) {
                        if (!mounted || _loadedPayload == payload) return;
                        setState(() => _loadedPayload = payload);
                      },
                      onSizeChanged: _handleSizeChanged,
                      onRequestDisplayMode: (requested) async {
                        if (requested == McpUiDisplayMode.fullscreen &&
                            mounted) {
                          unawaited(_openFullscreen());
                          return McpUiDisplayMode.fullscreen;
                        }
                        return McpUiDisplayMode.inline;
                      },
                      onRequestTeardown: () {
                        if (mounted && _inlineExpanded) {
                          setState(() => _inlineExpanded = false);
                        }
                      },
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

class _BadgeChip extends StatelessWidget {
  const _BadgeChip({
    required this.label,
    required this.background,
    required this.foreground,
  });

  final String label;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(4),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      child: Text(
        label,
        style: AcpChatTypography.monoStyleOf(context).copyWith(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: foreground,
        ),
      ),
    ),
  );
}

/// Compact dismissible indicator bar shown above the chat composer whenever one
/// or more MCP Apps have attached model context via `ui/update-model-context`.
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
    final scheme = Theme.of(context).colorScheme;
    final titles = <String>[
      for (final entry in contexts)
        if (entry.title != null && entry.title!.trim().isNotEmpty)
          entry.title!.trim(),
    ];
    final tooltipText = titles.isEmpty
        ? 'Attached context from ${contexts.length} MCP app(s)'
        : titles.join(', ');

    return Semantics(
      container: true,
      label: 'MCP app context attached (${contexts.length})',
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          FluttyTheme.spacingSm,
          FluttyTheme.spacingXs,
          FluttyTheme.spacingSm,
          0,
        ),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Tooltip(
            message: tooltipText,
            child: DecoratedBox(
              key: const ValueKey('acp-mcp-ui-model-context-bar'),
              decoration: BoxDecoration(
                color: scheme.primary.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                border: Border.all(
                  color: scheme.primary.withValues(alpha: 0.35),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.only(left: FluttyTheme.spacingSm),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.widgets_outlined,
                      size: 14,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        'MCP app context attached (${contexts.length})',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AcpChatTypography.monoStyleOf(context).copyWith(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: scheme.primary,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('acp-mcp-ui-model-context-clear'),
                      tooltip: 'Clear MCP app context',
                      onPressed: onClear,
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 32,
                      ),
                      padding: EdgeInsets.zero,
                      iconSize: 16,
                      icon: Icon(Icons.close_rounded, color: scheme.primary),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
