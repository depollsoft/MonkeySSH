import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_content.dart';
import '../../domain/models/mcp_ui.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/services/acp_json_rpc_connection.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/mcp_ui_host_bridge.dart';
import '../../domain/services/mcp_ui_sandbox.dart';
import 'acp_chat_typography.dart';
import 'acp_mcp_app_actions.dart';
import 'system_vertical_bar.dart';

/// Builds a SEP-1865 [McpUiHostContext] snapshot from Flutter's active theme,
/// media query, container constraints, and [attachment].
McpUiHostContext buildMcpUiHostContext(
  BuildContext context, {
  required McpUiAttachment attachment,
  required McpUiDisplayMode displayMode,
  BoxConstraints? constraints,
  List<McpUiDisplayMode> availableDisplayModes = const <McpUiDisplayMode>[
    McpUiDisplayMode.inline,
    McpUiDisplayMode.fullscreen,
  ],
}) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final textTheme = theme.textTheme;
  final media = MediaQuery.maybeOf(context);
  final padding = media?.padding ?? EdgeInsets.zero;
  final locale = Localizations.maybeLocaleOf(context)?.toLanguageTag();
  final isMobile =
      defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.android;

  McpUiContainerDimensions? dimensions;
  if (constraints != null) {
    final width = constraints.hasBoundedWidth && constraints.maxWidth.isFinite
        ? constraints.maxWidth
        : null;
    final height =
        constraints.hasBoundedHeight && constraints.maxHeight.isFinite
        ? constraints.maxHeight
        : null;
    if (width != null || height != null) {
      dimensions = McpUiContainerDimensions(
        width: width,
        maxWidth: width,
        height: displayMode == McpUiDisplayMode.fullscreen ? height : null,
        maxHeight: height,
      );
    }
  }

  final sansToken = textTheme.bodyMedium?.fontFamily?.trim();
  final sansFamily = sansToken != null && sansToken.isNotEmpty
      ? '"$sansToken", -apple-system, BlinkMacSystemFont, "Segoe UI", '
            'system-ui, sans-serif'
      : 'Inter, -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, '
            'sans-serif';
  final monoToken = FluttyTheme.monoStyle.fontFamily?.trim();
  final monoFamily = monoToken != null && monoToken.isNotEmpty
      ? '"$monoToken", ui-monospace, SFMono-Regular, Menlo, Consolas, monospace'
      : '"JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, Consolas, '
            'monospace';

  final bgPrimary = displayMode == McpUiDisplayMode.fullscreen
      ? theme.scaffoldBackgroundColor
      : scheme.surface;
  final bgSecondary = displayMode == McpUiDisplayMode.fullscreen
      ? scheme.surface
      : scheme.surfaceContainerHighest;
  final bgTertiary = scheme.surfaceContainerHighest;
  final textInfo = legibleColor(scheme.primary, background: bgPrimary);
  final textWarning = legibleColor(scheme.tertiary, background: bgPrimary);
  final isDark = theme.brightness == Brightness.dark;
  final warningBg = Color.alphaBlend(
    scheme.tertiary.withValues(alpha: isDark ? 0.16 : 0.12),
    bgPrimary,
  );

  final styleVariables = <String, String>{
    '--color-background-primary': _cssColor(bgPrimary),
    '--color-background-secondary': _cssColor(bgSecondary),
    '--color-background-tertiary': _cssColor(bgTertiary),
    '--color-background-inverse': _cssColor(scheme.inverseSurface),
    '--color-background-info': _cssColor(scheme.primaryContainer),
    '--color-background-warning': _cssColor(warningBg),
    '--color-background-danger': _cssColor(scheme.errorContainer),
    '--color-accent-primary': _cssColor(scheme.primary),
    '--color-text-primary': _cssColor(scheme.onSurface),
    '--color-text-secondary': _cssColor(scheme.onSurfaceVariant),
    '--color-text-tertiary': _cssColor(
      scheme.onSurfaceVariant.withValues(alpha: 0.72),
    ),
    '--color-text-inverse': _cssColor(scheme.onInverseSurface),
    '--color-text-info': _cssColor(textInfo),
    '--color-text-warning': _cssColor(textWarning),
    '--color-text-danger': _cssColor(scheme.error),
    '--color-border-primary': _cssColor(scheme.outline),
    '--color-border-secondary': _cssColor(scheme.outlineVariant),
    '--color-ring-primary': _cssColor(scheme.primary),
    '--font-sans': sansFamily,
    '--font-mono': monoFamily,
    '--font-text-sm-size': '${(textTheme.bodySmall?.fontSize ?? 13).round()}px',
    '--font-text-md-size':
        '${(textTheme.bodyMedium?.fontSize ?? 15).round()}px',
    '--border-radius-sm': '${FluttyTheme.radiusSm.round()}px',
    '--border-radius-md': '${FluttyTheme.radiusMd.round()}px',
    '--border-radius-lg': '${FluttyTheme.radiusLg.round()}px',
  };

  final toolInfo = <String, Object?>{
    if (attachment.toolName != null && attachment.toolName!.isNotEmpty)
      'name': attachment.toolName,
    if (attachment.serverName != null && attachment.serverName!.isNotEmpty)
      'serverName': attachment.serverName,
  };

  return McpUiHostContext(
    theme: theme.brightness == Brightness.dark ? 'dark' : 'light',
    styleVariables: styleVariables,
    displayMode: displayMode,
    availableDisplayModes: availableDisplayModes,
    containerDimensions: dimensions,
    safeAreaInsets: McpUiSafeAreaInsets(
      top: padding.top,
      right: padding.right,
      bottom: padding.bottom,
      left: padding.left,
    ),
    locale: locale,
    platform: isMobile ? 'mobile' : 'desktop',
    deviceCapabilities: McpUiDeviceCapabilities(
      touch: isMobile,
      hover: !isMobile,
    ),
    toolInfo: toolInfo.isEmpty ? null : toolInfo,
  );
}

/// Interactive sandboxed host surface for an MCP App ([McpUiAttachment]).
///
/// Handles lazy `ui://` resource fetching, mounts the double-sandboxed host
/// shell via `webview_flutter` (or an injectable [AcpMcpAppWebViewBuilder]),
/// drives [McpUiHostBridge], enforces explicit user confirmation on privileged
/// actions (`ui/open-link`, `ui/message`, `tools/call`), and tears down
/// gracefully on unmount.
class AcpMcpAppSurface extends StatefulWidget {
  /// Creates an MCP App host surface.
  const AcpMcpAppSurface({
    required this.attachment,
    this.displayMode = McpUiDisplayMode.inline,
    this.actions,
    this.initialPayload,
    this.onPayloadLoaded,
    this.onSizeChanged,
    this.onRequestDisplayMode,
    this.onRequestTeardown,
    @visibleForTesting this.diagnostics,
    super.key,
  });

  /// Attachment descriptor rendered by this surface.
  final McpUiAttachment attachment;

  /// Active display mode (`inline` or `fullscreen`).
  final McpUiDisplayMode displayMode;

  /// Optional explicit action callbacks; falls back to [AcpMcpAppActions.maybeOf].
  final AcpMcpAppActionsData? actions;

  /// Preloaded resource payload (for example, carried from inline to fullscreen).
  final McpUiResourcePayload? initialPayload;

  /// Called whenever the decoded [McpUiResourcePayload] becomes available.
  final ValueChanged<McpUiResourcePayload>? onPayloadLoaded;

  /// Called when the guest reports updated logical dimensions.
  final ValueChanged<McpUiReportedSize>? onSizeChanged;

  /// Called when the guest requests transitioning display modes.
  final FutureOr<McpUiDisplayMode> Function(McpUiDisplayMode requested)?
  onRequestDisplayMode;

  /// Called when the guest emits `ui/notifications/request-teardown`.
  final VoidCallback? onRequestTeardown;

  /// Optional diagnostics logger override for tests.
  @visibleForTesting
  final DiagnosticsLogger? diagnostics;

  @override
  State<AcpMcpAppSurface> createState() => _AcpMcpAppSurfaceState();
}

class _AcpMcpAppSurfaceState extends State<AcpMcpAppSurface> {
  static const _deepEquality = DeepCollectionEquality();

  McpUiResourcePayload? _payload;
  String? _loadError;
  var _loading = false;
  var _loadGeneration = 0;

  McpUiHostBridge? _bridge;
  String? _hostShellHtml;
  bool? _hostShellDarkTheme;
  McpUiHostContext? _pendingHostContext;
  var _hostContextUpdateScheduled = false;

  AcpMcpAppHostMessageDeliverer? _deliverer;
  final List<(Map<String, Object?>, String)> _pendingOutbound =
      <(Map<String, Object?>, String)>[];
  var _disposed = false;

  AcpMcpAppActionsData? get _actions =>
      widget.actions ?? AcpMcpAppActions.maybeOf(context);

  @override
  void initState() {
    super.initState();
    _payload = widget.initialPayload ?? widget.attachment.inlineResource;
    if (_payload != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _payload != null) {
          widget.onPayloadLoaded?.call(_payload!);
        }
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_payload == null && !_loading && _loadError == null) {
      unawaited(_loadRemoteResource());
    }
  }

  @override
  void didUpdateWidget(covariant AcpMcpAppSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    final identityChanged =
        oldWidget.attachment.id != widget.attachment.id ||
        oldWidget.attachment.resourceUri != widget.attachment.resourceUri ||
        oldWidget.attachment.serverId != widget.attachment.serverId;

    if (identityChanged) {
      _resetForNewAttachment();
      return;
    }

    final inlineReplacement =
        widget.attachment.inlineResource != null &&
            widget.attachment.inlineResource !=
                oldWidget.attachment.inlineResource
        ? widget.attachment.inlineResource
        : null;
    final initialReplacement =
        widget.initialPayload != null &&
            widget.initialPayload != oldWidget.initialPayload
        ? widget.initialPayload
        : null;
    final replacement =
        inlineReplacement ??
        initialReplacement ??
        (_payload == null ? widget.attachment.inlineResource : null);
    if (replacement != null && replacement != _payload) {
      _reloadWithPayload(replacement);
      return;
    }

    final bridge = _bridge;
    if (bridge != null && !bridge.isDisposed) {
      if (widget.attachment.toolInput != null &&
          !_deepEquality.equals(
            oldWidget.attachment.toolInput,
            widget.attachment.toolInput,
          )) {
        bridge.sendToolInput(widget.attachment.toolInput!);
      }
      if (widget.attachment.toolResult != null &&
          !_deepEquality.equals(
            oldWidget.attachment.toolResult,
            widget.attachment.toolResult,
          )) {
        bridge.sendToolResult(widget.attachment.toolResult!);
      }
      if (!oldWidget.attachment.isCancelled && widget.attachment.isCancelled) {
        bridge.sendToolCancelled();
      }
    }
  }

  void _reloadWithPayload(McpUiResourcePayload payload) {
    final oldBridge = _bridge;
    _bridge = null;
    if (oldBridge != null) {
      unawaited(oldBridge.teardown());
      oldBridge.dispose();
    }
    _hostShellHtml = null;
    _hostShellDarkTheme = null;
    _pendingOutbound.clear();
    _payload = payload;
    _loadError = null;
    _loading = false;
    _loadGeneration++;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _payload == payload) {
        widget.onPayloadLoaded?.call(payload);
      }
    });
  }

  void _resetForNewAttachment() {
    final oldBridge = _bridge;
    _bridge = null;
    if (oldBridge != null) {
      unawaited(oldBridge.teardown());
      oldBridge.dispose();
    }
    _hostShellHtml = null;
    _hostShellDarkTheme = null;
    _deliverer = null;
    _pendingOutbound.clear();
    _payload = widget.initialPayload ?? widget.attachment.inlineResource;
    _loadError = null;
    _loading = false;
    _loadGeneration++;
    if (_payload != null) {
      widget.onPayloadLoaded?.call(_payload!);
    } else {
      unawaited(_loadRemoteResource());
    }
  }

  @override
  void deactivate() {
    // Tear down while the child WebView is still mounted so
    // `ui/resource-teardown` reaches the view before child dispose unregisters
    // the deliverer.
    final bridge = _bridge;
    _bridge = null;
    if (bridge != null) {
      unawaited(bridge.teardown());
      bridge.dispose();
    }
    super.deactivate();
  }

  @override
  void dispose() {
    _disposed = true;
    final bridge = _bridge;
    _bridge = null;
    if (bridge != null) {
      unawaited(bridge.teardown());
      bridge.dispose();
    }
    _deliverer = null;
    _pendingOutbound.clear();
    super.dispose();
  }

  Future<void> _loadRemoteResource() async {
    final attachment = widget.attachment;
    if (!attachment.canFetchRemoteResource) {
      setState(() {
        _loading = false;
        _loadError = 'This MCP App resource is not available for loading.';
      });
      return;
    }
    final readResource = _actions?.readResource;
    if (readResource == null) {
      setState(() {
        _loading = false;
        _loadError = 'MCP resource fetching is not available in this session.';
      });
      return;
    }

    final generation = ++_loadGeneration;
    setState(() {
      _loading = true;
      _loadError = null;
    });

    try {
      final loaded = await readResource(
        serverId: attachment.serverId!,
        uri: attachment.resourceUri,
      );
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _payload = loaded;
        _loading = false;
        _loadError = null;
      });
      widget.onPayloadLoaded?.call(loaded);
    } on Object catch (error) {
      if (!mounted || generation != _loadGeneration) return;
      (widget.diagnostics ?? DiagnosticsLogService.instance).warning(
        'acp.mcp_app',
        'resource_load_failed',
        fields: {'errorType': error.runtimeType},
      );
      setState(() {
        _loading = false;
        _loadError = _safeLoadErrorMessage(error);
      });
    }
  }

  String _safeLoadErrorMessage(Object error) =>
      'Could not load this MCP App resource.';

  void _ensureBridgeInitialized(
    McpUiResourcePayload payload,
    McpUiHostContext hostContext,
    bool isDarkTheme,
  ) {
    if (_hostShellHtml == null) {
      _hostShellDarkTheme = isDarkTheme;
      _hostShellHtml = buildMcpUiHostShellHtml(
        guestHtml: payload.html!,
        csp: payload.meta.csp,
        isDarkTheme: isDarkTheme,
      );
    }
    if (_bridge != null) {
      if (hostContext != _bridge!.hostContext) {
        _scheduleHostContextUpdate(hostContext);
      }
      return;
    }

    final attachment = widget.attachment;
    final actions = _actions;
    final bridge = McpUiHostBridge(
      sendToView: _sendMessageToView,
      initialHostContext: hostContext,
      onOpenLink: _handleOpenLink,
      onSendMessage: actions?.sendMessage == null ? null : _handleSendMessage,
      onUpdateModelContext: actions?.updateModelContext == null
          ? null
          : _handleUpdateModelContext,
      onCallTool: attachment.canCallTools && actions?.callTool != null
          ? _handleCallTool
          : null,
      onReadResource:
          attachment.serverId != null &&
              attachment.serverId!.isNotEmpty &&
              actions?.readResourceRaw != null
          ? _handleReadResource
          : null,
      onRequestDisplayMode: _handleRequestDisplayMode,
      onSizeChanged: widget.onSizeChanged,
      onRequestTeardown: widget.onRequestTeardown,
    );

    if (attachment.toolInput != null) {
      bridge.sendToolInput(attachment.toolInput!);
    }
    if (attachment.toolResult != null) {
      bridge.sendToolResult(attachment.toolResult!);
    }
    if (attachment.isCancelled) {
      bridge.sendToolCancelled();
    }

    _bridge = bridge;
  }

  void _scheduleHostContextUpdate(McpUiHostContext nextContext) {
    _pendingHostContext = nextContext;
    if (_hostContextUpdateScheduled) return;
    _hostContextUpdateScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _hostContextUpdateScheduled = false;
      final pending = _pendingHostContext;
      _pendingHostContext = null;
      final bridge = _bridge;
      if (!mounted || pending == null || bridge == null || bridge.isDisposed) {
        return;
      }
      bridge.updateHostContext(pending);
    });
  }

  void _registerDeliverer(AcpMcpAppHostMessageDeliverer? deliverer) {
    _deliverer = deliverer;
    if (deliverer == null || _pendingOutbound.isEmpty) return;
    final queued = List<(Map<String, Object?>, String)>.of(_pendingOutbound);
    _pendingOutbound.clear();
    for (final (message, js) in queued) {
      deliverer(message, js);
    }
  }

  void _unregisterDeliverer(AcpMcpAppHostMessageDeliverer deliverer) {
    if (identical(_deliverer, deliverer)) {
      _deliverer = null;
    }
  }

  void _sendMessageToView(Map<String, Object?> message) {
    final js = buildMcpUiHostDeliverJavaScript(message);
    final deliverer = _deliverer;
    if (deliverer == null) {
      if (!_disposed && _pendingOutbound.length < 128) {
        _pendingOutbound.add((message, js));
      }
      return;
    }
    try {
      deliverer(message, js);
    } on Object {
      // Best-effort delivery when WebView is tearing down.
    }
  }

  Future<void> _handleGuestMessage(String rawJson) async {
    final bridge = _bridge;
    if (bridge == null || bridge.isDisposed) return;
    await bridge.handleIncomingMessage(rawJson);
  }

  Future<bool> _handleOpenLink(Uri uri) async {
    if (!mounted) return false;
    final sanitized = sanitizeMcpUiExternalUrl(uri.toString());
    if (sanitized == null) return false;
    final confirmed = await confirmMcpUiOpenLink(
      context,
      attachment: widget.attachment,
      uri: sanitized,
    );
    if (!confirmed || !mounted) return false;
    final customOpen = _actions?.openLink;
    if (customOpen != null) {
      return customOpen(sanitized);
    }
    return launchUrl(sanitized, mode: LaunchMode.externalApplication);
  }

  Future<bool> _handleSendMessage(List<AcpContentBlock> blocks) async {
    final sendMessage = _actions?.sendMessage;
    if (!mounted || sendMessage == null) return false;
    final confirmed = await confirmMcpUiSendMessage(
      context,
      attachment: widget.attachment,
      content: blocks,
    );
    if (!confirmed || !mounted) return false;
    await sendMessage(blocks);
    return true;
  }

  void _handleUpdateModelContext(List<AcpContentBlock> blocks) {
    _actions?.updateModelContext?.call(
      widget.attachment.id,
      blocks,
      title: widget.attachment.title,
    );
  }

  Future<Map<String, Object?>> _handleCallTool(
    String name,
    Map<String, Object?> arguments,
  ) async {
    final callTool = _actions?.callTool;
    final serverId = widget.attachment.serverId;
    if (!mounted || callTool == null || serverId == null || serverId.isEmpty) {
      throw const McpUiBridgeRpcException(
        code: -32601,
        message: 'Server tool calls are not available',
      );
    }
    final confirmed = await confirmMcpUiCallTool(
      context,
      attachment: widget.attachment,
      toolName: name,
      arguments: arguments,
    );
    if (!confirmed) {
      throw const McpUiBridgeRpcException(
        code: -32001,
        message: 'Tool call declined by user',
      );
    }
    try {
      return await callTool(
        serverId: serverId,
        name: name,
        arguments: arguments,
      );
    } on AcpJsonRpcException catch (error) {
      throw _mapRpcException(error, fallbackMessage: 'Tool call failed');
    }
  }

  Future<Map<String, Object?>> _handleReadResource(String uri) async {
    final readResourceRaw = _actions?.readResourceRaw;
    final serverId = widget.attachment.serverId;
    if (readResourceRaw == null || serverId == null || serverId.isEmpty) {
      throw const McpUiBridgeRpcException(
        code: -32601,
        message: 'Server resource reads are not available',
      );
    }
    if (!uri.trim().toLowerCase().startsWith(kMcpUiUriScheme)) {
      throw const McpUiBridgeRpcException(
        code: -32602,
        message: 'Only ui:// resource URIs are allowed',
      );
    }
    try {
      return await readResourceRaw(serverId: serverId, uri: uri.trim());
    } on AcpJsonRpcException catch (error) {
      throw _mapRpcException(error, fallbackMessage: 'Resource read failed');
    }
  }

  McpUiBridgeRpcException _mapRpcException(
    AcpJsonRpcException error, {
    required String fallbackMessage,
  }) {
    final safeMessage = error.message.trim().isNotEmpty
        ? error.message.trim()
        : fallbackMessage;
    if (error is AcpRemoteException) {
      return McpUiBridgeRpcException(code: error.code, message: safeMessage);
    }
    return McpUiBridgeRpcException(code: -32603, message: safeMessage);
  }

  Future<McpUiDisplayMode> _handleRequestDisplayMode(
    McpUiDisplayMode requested,
  ) async {
    final handler = widget.onRequestDisplayMode;
    if (handler != null) {
      return handler(requested);
    }
    if (requested == McpUiDisplayMode.inline ||
        requested == McpUiDisplayMode.fullscreen) {
      return requested;
    }
    return widget.displayMode;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final surfaceBg = widget.displayMode == McpUiDisplayMode.fullscreen
        ? theme.scaffoldBackgroundColor
        : scheme.surface;
    final legibleAccent = legibleColor(scheme.primary, background: surfaceBg);

    if (_loading) {
      final provenance = mcpUiAttachmentProvenance(widget.attachment);
      return ColoredBox(
        color: surfaceBg,
        child: Center(
          child: Semantics(
            container: true,
            liveRegion: true,
            label: 'Loading ${widget.attachment.title}',
            child: Padding(
              padding: const EdgeInsets.all(FluttyTheme.spacingMd),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 300),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
                    border: Border.all(color: scheme.outlineVariant),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 14,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: legibleColor(
                              scheme.primary,
                              background: scheme.surfaceContainerHighest,
                              minimumContrast: 3,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Flexible(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Loading ${widget.attachment.title}…',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: mono.copyWith(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: scheme.onSurface,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                provenance,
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
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    if (_loadError case final error?) {
      final errorPlateBg = Color.alphaBlend(
        scheme.error.withValues(alpha: 0.12),
        surfaceBg,
      );
      final canRetry =
          widget.attachment.canFetchRemoteResource &&
          _actions?.readResource != null;
      final inspectableSource =
          _payload?.html ?? _payload?.externalUrl?.toString();
      return ColoredBox(
        color: surfaceBg,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(FluttyTheme.spacingMd),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: errorPlateBg,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: scheme.error.withValues(alpha: 0.32),
                      ),
                    ),
                    child: Icon(
                      Icons.error_outline_rounded,
                      size: 18,
                      color: scheme.error,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Couldn’t load MCP App',
                    textAlign: TextAlign.center,
                    style: FluttyTheme.displayMono(
                      fontSize: 14,
                      color: scheme.onSurface,
                      letterSpacing: -0.2,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    error,
                    textAlign: TextAlign.center,
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                  if (canRetry || inspectableSource != null) ...[
                    const SizedBox(height: 12),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: FluttyTheme.spacingSm,
                      runSpacing: FluttyTheme.spacingXs,
                      children: [
                        if (canRetry)
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: scheme.onSurface,
                              minimumSize: const Size(0, 44),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 10,
                              ),
                              side: BorderSide(color: scheme.outline),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                              textStyle: const TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            onPressed: () => unawaited(_loadRemoteResource()),
                            icon: const Icon(Icons.refresh_rounded, size: 15),
                            label: const Text('Retry'),
                          ),
                        if (inspectableSource != null)
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              foregroundColor: scheme.onSurfaceVariant,
                              minimumSize: const Size(0, 44),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                            ),
                            onPressed: () => unawaited(
                              showMcpUiResourceSourceSheet(
                                context,
                                attachment: widget.attachment,
                                sourceText: inspectableSource,
                                mimeType: _payload?.mimeType,
                                customInspector: _actions?.inspectResourceText,
                              ),
                            ),
                            icon: const Icon(Icons.code_rounded, size: 15),
                            label: const Text('Inspect source'),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }

    final payload = _payload;
    if (payload == null) {
      return ColoredBox(color: surfaceBg);
    }

    if (payload.kind == McpUiResourceKind.externalUrl &&
        payload.externalUrl != null) {
      final externalUrl = payload.externalUrl!;
      return ColoredBox(
        color: surfaceBg,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(FluttyTheme.spacingMd),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: scheme.outlineVariant),
                    ),
                    child: Icon(
                      Icons.open_in_new_rounded,
                      size: 18,
                      color: legibleAccent,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    externalUrl.toString(),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: mono.copyWith(fontSize: 12, color: scheme.onSurface),
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: scheme.primary,
                      foregroundColor: scheme.onPrimary,
                      elevation: 0,
                      minimumSize: const Size(0, 44),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                      textStyle: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    onPressed: () => unawaited(
                      openMcpUiExternalUrlWithConfirmation(
                        context,
                        attachment: widget.attachment,
                        rawUrl: externalUrl.toString(),
                        onOpenLink: _actions?.openLink,
                      ),
                    ),
                    icon: const Icon(Icons.open_in_new_rounded, size: 15),
                    label: const Text('Open link'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final isDarkTheme = Theme.of(context).brightness == Brightness.dark;
        final hostContext = buildMcpUiHostContext(
          context,
          attachment: widget.attachment,
          displayMode: widget.displayMode,
          constraints: constraints,
        );
        _ensureBridgeInitialized(payload, hostContext, isDarkTheme);

        final config = AcpMcpAppWebViewConfig(
          attachment: widget.attachment,
          payload: payload,
          hostShellHtml: _hostShellHtml!,
          isDarkTheme: _hostShellDarkTheme ?? isDarkTheme,
          onGuestMessage: _handleGuestMessage,
          onRegisterDeliverer: _registerDeliverer,
          onUnregisterDeliverer: _unregisterDeliverer,
        );

        final customBuilder = _actions?.webViewBuilder;
        if (customBuilder != null) {
          return customBuilder(context, config);
        }
        return _DefaultMcpAppWebView(
          key: ValueKey('mcp-webview-${widget.attachment.id}-${payload.uri}'),
          config: config,
          backgroundColor: surfaceBg,
        );
      },
    );
  }
}

class _DefaultMcpAppWebView extends StatefulWidget {
  const _DefaultMcpAppWebView({
    required this.config,
    required this.backgroundColor,
    super.key,
  });

  final AcpMcpAppWebViewConfig config;
  final Color backgroundColor;

  @override
  State<_DefaultMcpAppWebView> createState() => _DefaultMcpAppWebViewState();
}

class _DefaultMcpAppWebViewState extends State<_DefaultMcpAppWebView> {
  late final WebViewController _controller;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        kMcpUiJsChannelName,
        onMessageReceived: (JavaScriptMessage message) {
          unawaited(widget.config.onGuestMessage(message.message));
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (NavigationRequest request) {
            if (request.isMainFrame) {
              return isAllowedMcpUiTopLevelNavigation(request.url)
                  ? NavigationDecision.navigate
                  : NavigationDecision.prevent;
            }
            return isAllowedMcpUiSubframeNavigation(
                  request.url,
                  widget.config.payload.meta.csp,
                )
                ? NavigationDecision.navigate
                : NavigationDecision.prevent;
          },
        ),
      );
    if (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS) {
      unawaited(_controller.setBackgroundColor(Colors.transparent));
    }
    widget.config.onRegisterDeliverer(_deliverToWebView);
    unawaited(_controller.loadHtmlString(widget.config.hostShellHtml));
  }

  @override
  void didUpdateWidget(covariant _DefaultMcpAppWebView oldWidget) {
    super.didUpdateWidget(oldWidget);
    widget.config.onRegisterDeliverer(_deliverToWebView);
    if (oldWidget.config.hostShellHtml != widget.config.hostShellHtml) {
      unawaited(_controller.loadHtmlString(widget.config.hostShellHtml));
    }
  }

  void _deliverToWebView(Map<String, Object?> _, String javaScript) {
    if (!mounted) return;
    try {
      unawaited(_controller.runJavaScript(javaScript));
    } on Object {
      // Best-effort delivery when WebView is tearing down.
    }
  }

  @override
  void dispose() {
    widget.config.onUnregisterDeliverer?.call(_deliverToWebView);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: widget.backgroundColor,
    child: WebViewWidget(controller: _controller),
  );
}

/// Fullscreen sheet hosting an interactive [AcpMcpAppSurface].
///
/// Follows the iPhone Duo layout rules: its [AppBar] is wrapped in
/// [VerticalBarAppBar] and its body applies `SafeArea(top: false, bottom: false)`
/// so interactive app content never sits under the vertical bar status cluster.
class AcpMcpAppSheet extends StatefulWidget {
  /// Creates a fullscreen MCP App sheet.
  const AcpMcpAppSheet({
    required this.attachment,
    this.attachmentListenable,
    this.onSheetDisposed,
    this.actions,
    this.initialPayload,
    super.key,
  });

  /// Pushes a fullscreen [AcpMcpAppSheet] while preserving [AcpMcpAppActions]
  /// across the route boundary.
  static Future<void> show(
    BuildContext context, {
    required McpUiAttachment attachment,
    ValueListenable<McpUiAttachment>? attachmentListenable,
    VoidCallback? onSheetDisposed,
    AcpMcpAppActionsData? actions,
    McpUiResourcePayload? initialPayload,
  }) {
    final resolvedActions = actions ?? AcpMcpAppActions.maybeOf(context);
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (routeContext) {
          final sheet = AcpMcpAppSheet(
            attachment: attachment,
            attachmentListenable: attachmentListenable,
            onSheetDisposed: onSheetDisposed,
            actions: resolvedActions,
            initialPayload: initialPayload,
          );
          if (resolvedActions == null) return sheet;
          return AcpMcpAppActions(data: resolvedActions, child: sheet);
        },
      ),
    );
  }

  /// Attachment descriptor rendered by this sheet.
  final McpUiAttachment attachment;

  /// Optional live attachment stream so an open fullscreen sheet receives
  /// subsequent tool-result, cancellation, and inline-resource updates.
  final ValueListenable<McpUiAttachment>? attachmentListenable;

  /// Optional callback invoked when the sheet state disposes after detaching
  /// from [attachmentListenable].
  final VoidCallback? onSheetDisposed;

  /// Optional explicit action callbacks; falls back to [AcpMcpAppActions.maybeOf].
  final AcpMcpAppActionsData? actions;

  /// Optional preloaded resource payload.
  final McpUiResourcePayload? initialPayload;

  @override
  State<AcpMcpAppSheet> createState() => _AcpMcpAppSheetState();
}

class _AcpMcpAppSheetState extends State<AcpMcpAppSheet> {
  late McpUiAttachment _attachment;
  McpUiResourcePayload? _loadedPayload;

  @override
  void initState() {
    super.initState();
    _attachment = widget.attachmentListenable?.value ?? widget.attachment;
    _loadedPayload = widget.initialPayload ?? _attachment.inlineResource;
    widget.attachmentListenable?.addListener(_handleAttachmentChanged);
  }

  void _handleAttachmentChanged() {
    final next = widget.attachmentListenable?.value;
    if (next == null || next == _attachment || !mounted) return;
    final previous = _attachment;
    setState(() {
      _attachment = next;
      if (previous.id != next.id || previous.resourceUri != next.resourceUri) {
        _loadedPayload = next.inlineResource;
      } else if (next.inlineResource != null &&
          next.inlineResource != previous.inlineResource) {
        _loadedPayload = next.inlineResource;
      }
    });
  }

  @override
  void didUpdateWidget(covariant AcpMcpAppSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.attachmentListenable != widget.attachmentListenable) {
      oldWidget.attachmentListenable?.removeListener(_handleAttachmentChanged);
      widget.attachmentListenable?.addListener(_handleAttachmentChanged);
    }
    final next = widget.attachmentListenable?.value ?? widget.attachment;
    final previous = _attachment;
    _attachment = next;
    if (previous.id != next.id || previous.resourceUri != next.resourceUri) {
      _loadedPayload = widget.initialPayload ?? next.inlineResource;
    } else if (next.inlineResource != null &&
        next.inlineResource != previous.inlineResource) {
      _loadedPayload = next.inlineResource;
    } else if (widget.initialPayload != null &&
        widget.initialPayload != oldWidget.initialPayload) {
      _loadedPayload = widget.initialPayload;
    }
  }

  @override
  void dispose() {
    widget.attachmentListenable?.removeListener(_handleAttachmentChanged);
    widget.onSheetDisposed?.call();
    super.dispose();
  }

  String? get _inspectableSource {
    final payload = _loadedPayload;
    if (payload == null) return null;
    if (payload.html != null) return payload.html;
    if (payload.externalUrl != null) return payload.externalUrl.toString();
    return null;
  }

  void _inspectSource() {
    final source = _inspectableSource;
    if (source == null) return;
    final actions = widget.actions ?? AcpMcpAppActions.maybeOf(context);
    unawaited(
      showMcpUiResourceSourceSheet(
        context,
        attachment: _attachment,
        sourceText: source,
        mimeType: _loadedPayload?.mimeType,
        customInspector: actions?.inspectResourceText,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final provenance = mcpUiAttachmentProvenance(_attachment);
    final canInspect = _inspectableSource != null;

    return Scaffold(
      appBar: VerticalBarAppBar(
        AppBar(
          titleSpacing: 4,
          title: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _attachment.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.displayMono(
                  fontSize: 15,
                  color: scheme.onSurface,
                  letterSpacing: -0.2,
                ),
              ),
              Text(
                provenance,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.monoStyle.copyWith(
                  fontSize: 11,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          actions: [
            IconButton(
              tooltip: 'Inspect source',
              icon: const Icon(Icons.code_rounded),
              onPressed: canInspect ? _inspectSource : null,
            ),
          ],
        ),
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
          Expanded(
            child: SafeArea(
              top: false,
              bottom: false,
              child: AcpMcpAppSurface(
                attachment: _attachment,
                displayMode: McpUiDisplayMode.fullscreen,
                actions: widget.actions,
                initialPayload: _loadedPayload,
                onPayloadLoaded: (payload) {
                  if (!mounted || _loadedPayload == payload) return;
                  setState(() => _loadedPayload = payload);
                },
                onRequestDisplayMode: (requested) {
                  if (requested == McpUiDisplayMode.inline && mounted) {
                    unawaited(Navigator.of(context).maybePop());
                    return McpUiDisplayMode.inline;
                  }
                  return McpUiDisplayMode.fullscreen;
                },
                onRequestTeardown: () {
                  if (mounted) {
                    unawaited(Navigator.of(context).maybePop());
                  }
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _cssColor(Color color) {
  final r = (color.r * 255).round().clamp(0, 255);
  final g = (color.g * 255).round().clamp(0, 255);
  final b = (color.b * 255).round().clamp(0, 255);
  final a = color.a.clamp(0.0, 1.0);
  if (a >= 0.999) {
    return '#${r.toRadixString(16).padLeft(2, '0')}'
        '${g.toRadixString(16).padLeft(2, '0')}'
        '${b.toRadixString(16).padLeft(2, '0')}';
  }
  return 'rgba($r, $g, $b, ${a.toStringAsFixed(3)})';
}
