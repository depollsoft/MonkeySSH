import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_content.dart';
import '../../domain/models/mcp_ui.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/services/mcp_ui_sandbox.dart';
import '../../domain/services/port_forward_browser_service.dart';
import '../models/acp_timeline.dart' as ui;
import 'acp_chat_typography.dart';
import 'acp_resource_text_sheet.dart';

/// Callback invoked by an MCP App host WebView wrapper when the guest iframe
/// sends a JSON-RPC 2.0 or legacy `@mcp-ui` message string.
typedef AcpMcpAppGuestMessageHandler = Future<void> Function(String rawJson);

/// Callback invoked when the host delivers a JSON-RPC message to the guest.
///
/// [message] is the structured envelope and [javaScript] is the pre-escaped
/// delivery call returned by [buildMcpUiHostDeliverJavaScript].
typedef AcpMcpAppHostMessageDeliverer = void Function(
  Map<String, Object?> message,
  String javaScript,
);

/// Configuration passed to an [AcpMcpAppWebViewBuilder].
@immutable
class AcpMcpAppWebViewConfig {
  /// Creates WebView mount configuration for an MCP App surface.
  const AcpMcpAppWebViewConfig({
    required this.attachment,
    required this.payload,
    required this.hostShellHtml,
    required this.isDarkTheme,
    required this.onGuestMessage,
    required this.onRegisterDeliverer,
    this.onUnregisterDeliverer,
  });

  /// Attachment descriptor rendered by this surface.
  final McpUiAttachment attachment;

  /// Resolved HTML resource payload rendered inside the sandboxed iframe.
  final McpUiResourcePayload payload;

  /// Outer sandboxed host-shell HTML built by [buildMcpUiHostShellHtml].
  final String hostShellHtml;

  /// Whether the active Flutter theme is dark.
  final bool isDarkTheme;

  /// Delivers a raw JSON string from the guest view into `McpUiHostBridge`.
  final AcpMcpAppGuestMessageHandler onGuestMessage;

  /// Registers the sink that sends host JSON-RPC envelopes into the WebView.
  final void Function(AcpMcpAppHostMessageDeliverer? deliverer)
  onRegisterDeliverer;

  /// Identity-safe unregistration called when a WebView instance disposes so
  /// an outgoing WebView never clears a newly mounted replacement deliverer.
  final void Function(AcpMcpAppHostMessageDeliverer deliverer)?
  onUnregisterDeliverer;
}

/// Injectable builder that renders the sandboxed WebView for an MCP App.
typedef AcpMcpAppWebViewBuilder = Widget Function(
  BuildContext context,
  AcpMcpAppWebViewConfig config,
);

/// Reads and decodes a `ui://` resource through the session bridge.
typedef AcpMcpAppReadResourceCallback = Future<McpUiResourcePayload> Function({
  required String serverId,
  required String uri,
});

/// Reads a raw `ReadResourceResult` map for a `ui://` resource.
typedef AcpMcpAppReadResourceRawCallback =
    Future<Map<String, Object?>> Function({
      required String serverId,
      required String uri,
    });

/// Invokes a proxied MCP tool scoped strictly to [serverId].
typedef AcpMcpAppCallToolCallback = Future<Map<String, Object?>> Function({
  required String serverId,
  required String name,
  Map<String, Object?>? arguments,
});

/// Sends user-approved content blocks from an MCP App to the agent session.
typedef AcpMcpAppSendMessageCallback = Future<void> Function(
  List<AcpContentBlock> content,
);

/// Updates per-app model context stored on the active session.
typedef AcpMcpAppUpdateModelContextCallback = void Function(
  String appId,
  List<AcpContentBlock> content, {
  String? title,
});

/// Opens a validated external `http:`/`https:` URL after user confirmation.
typedef AcpMcpAppOpenLinkCallback = Future<bool> Function(Uri uri);

/// Inspects raw resource source text in [AcpResourceTextSheet].
typedef AcpMcpAppInspectResourceCallback = void Function(
  ui.AcpResourceRef resource,
  String text,
);

/// Bundles all host callbacks and platform/test overrides for MCP Apps.
@immutable
class AcpMcpAppActionsData {
  /// Creates an MCP App action bundle.
  const AcpMcpAppActionsData({
    this.readResource,
    this.readResourceRaw,
    this.callTool,
    this.sendMessage,
    this.updateModelContext,
    this.openLink,
    this.inspectResourceText,
    this.isWebViewSupported,
    this.webViewBuilder,
  });

  /// Lazy loader for remote `ui://` HTML or `text/uri-list` resources.
  final AcpMcpAppReadResourceCallback? readResource;

  /// Raw proxy for guest `resources/read` requests.
  final AcpMcpAppReadResourceRawCallback? readResourceRaw;

  /// Proxied MCP `tools/call` handler scoped to the originating server.
  final AcpMcpAppCallToolCallback? callTool;

  /// Submits confirmed `ui/message` content to the active ACP session.
  final AcpMcpAppSendMessageCallback? sendMessage;

  /// Stores bounded per-app model context from `ui/update-model-context`.
  final AcpMcpAppUpdateModelContextCallback? updateModelContext;

  /// Opens a confirmed external URL; defaults to `url_launcher`.
  final AcpMcpAppOpenLinkCallback? openLink;

  /// Opens raw source text in a sheet; defaults to [showMcpUiResourceSourceSheet].
  final AcpMcpAppInspectResourceCallback? inspectResourceText;

  /// Explicit override for whether embedded WebViews are supported.
  ///
  /// When `null`, falls back to [isPortForwardBrowserSupported].
  final bool? isWebViewSupported;

  /// Optional WebView widget builder override for deterministic tests.
  final AcpMcpAppWebViewBuilder? webViewBuilder;

  /// Host actions available to embedded apps in a read-only conversation.
  AcpMcpAppActionsData get readOnly => AcpMcpAppActionsData(
    readResource: readResource,
    readResourceRaw: readResourceRaw,
    openLink: openLink,
    inspectResourceText: inspectResourceText,
    isWebViewSupported: isWebViewSupported,
    webViewBuilder: webViewBuilder,
  );

  /// Whether embedded WebViews are available for interactive MCP Apps.
  bool get webViewSupported =>
      isWebViewSupported ?? isPortForwardBrowserSupported();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpMcpAppActionsData &&
          readResource == other.readResource &&
          readResourceRaw == other.readResourceRaw &&
          callTool == other.callTool &&
          sendMessage == other.sendMessage &&
          updateModelContext == other.updateModelContext &&
          openLink == other.openLink &&
          inspectResourceText == other.inspectResourceText &&
          isWebViewSupported == other.isWebViewSupported &&
          webViewBuilder == other.webViewBuilder;

  @override
  int get hashCode => Object.hash(
    readResource,
    readResourceRaw,
    callTool,
    sendMessage,
    updateModelContext,
    openLink,
    inspectResourceText,
    isWebViewSupported,
    webViewBuilder,
  );
}

/// Supplies MCP App host actions down the conversation thread.
class AcpMcpAppActions extends InheritedWidget {
  /// Creates an MCP App action scope.
  const AcpMcpAppActions({required this.data, required super.child, super.key});

  /// Action callbacks and overrides for descendant MCP App widgets.
  final AcpMcpAppActionsData data;

  /// Returns the nearest MCP App action data, if any.
  static AcpMcpAppActionsData? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AcpMcpAppActions>()?.data;

  @override
  bool updateShouldNotify(AcpMcpAppActions oldWidget) => data != oldWidget.data;
}

/// Formats a compact provenance string for [attachment] (server/tool or host).
String mcpUiAttachmentProvenance(McpUiAttachment attachment) {
  final parts = <String>[];
  final server = attachment.serverName?.trim();
  if (server != null && server.isNotEmpty) {
    parts.add(server);
  }
  final tool = attachment.toolName?.trim();
  if (tool != null && tool.isNotEmpty && tool != attachment.title.trim()) {
    parts.add(tool);
  }
  if (parts.isNotEmpty) {
    return parts.join(' · ');
  }
  final parsed = Uri.tryParse(attachment.resourceUri.trim());
  if (parsed != null && parsed.host.isNotEmpty) {
    return '${parsed.scheme}://${parsed.host}';
  }
  return attachment.resourceUri;
}

/// Shows an explicit user confirmation dialog before opening [uri] externally.
Future<bool> confirmMcpUiOpenLink(
  BuildContext context, {
  required McpUiAttachment attachment,
  required Uri uri,
}) async {
  final provenance = mcpUiAttachmentProvenance(attachment);
  final isHttps = uri.scheme.toLowerCase() == 'https';
  final hostLabel = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) {
      final scheme = Theme.of(dialogContext).colorScheme;
      return _McpUiConfirmDialog(
        icon: Icons.open_in_new_rounded,
        title: 'Open external link?',
        description:
            '${attachment.title} ($provenance) wants to open this page in '
            'your browser.',
        targetRow: _ConfirmTargetPill(
          icon: isHttps ? Icons.lock_outline_rounded : Icons.lock_open_rounded,
          iconColor: isHttps ? scheme.onSurfaceVariant : scheme.tertiary,
          iconSemanticLabel: isHttps ? 'Encrypted HTTPS' : 'Unencrypted HTTP',
          primaryLabel: hostLabel.isNotEmpty ? hostLabel : uri.toString(),
          secondaryLabel: isHttps ? 'https' : 'http · not encrypted',
          secondaryColor: isHttps ? scheme.onSurfaceVariant : scheme.tertiary,
        ),
        payloadLabel: 'url',
        payloadText: uri.toString(),
        confirmLabel: 'Open link',
        maxWidth: 420,
        maxPayloadHeight: 160,
      );
    },
  );
  return confirmed ?? false;
}

/// Validates [rawUrl], prompts the user for confirmation, and launches it.
Future<bool> openMcpUiExternalUrlWithConfirmation(
  BuildContext context, {
  required McpUiAttachment attachment,
  required String rawUrl,
  AcpMcpAppOpenLinkCallback? onOpenLink,
}) async {
  final uri = sanitizeMcpUiExternalUrl(rawUrl);
  if (uri == null) return false;
  final confirmed = await confirmMcpUiOpenLink(
    context,
    attachment: attachment,
    uri: uri,
  );
  if (!confirmed) return false;
  if (onOpenLink != null) {
    return onOpenLink(uri);
  }
  return launchUrl(uri, mode: LaunchMode.externalApplication);
}

/// Maximum formatted character length shown in MCP UI confirmation dialogs.
///
/// Payloads exceeding this limit are rejected rather than truncated so a user
/// can never approve undisplayed tool arguments or chat message content.
const int kMcpUiMaxConfirmPayloadChars = 64 * 1024;

/// Shows an explicit confirmation dialog before submitting [content] as a chat
/// prompt from [attachment].
///
/// Rejects non-text blocks and oversized messages that exceed
/// [kMcpUiMaxConfirmPayloadChars] without showing an approval dialog so
/// undisplayed content can never be authorized.
Future<bool> confirmMcpUiSendMessage(
  BuildContext context, {
  required McpUiAttachment attachment,
  required List<AcpContentBlock> content,
}) async {
  final preview = _formatContentBlocksForConfirmation(content);
  if (preview == null) return false;
  final provenance = mcpUiAttachmentProvenance(attachment);
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => _McpUiConfirmDialog(
      icon: Icons.send_rounded,
      title: 'Send message to agent?',
      description:
          '${attachment.title} wants to submit this prompt to the active '
          'conversation.',
      targetRow: _ConfirmTargetPill(
        icon: Icons.widgets_outlined,
        primaryLabel: attachment.title,
        secondaryLabel: provenance,
      ),
      payloadLabel: 'message',
      payloadText: preview,
      confirmLabel: 'Send message',
      maxWidth: 420,
      maxPayloadHeight: 220,
    ),
  );
  return confirmed ?? false;
}

/// Shows an explicit confirmation dialog before invoking an MCP tool on
/// [attachment]'s server.
///
/// Always displays the complete formatted [arguments] without truncation.
/// Rejects oversized requests that exceed [kMcpUiMaxConfirmPayloadChars]
/// without showing an approval dialog so undisplayed arguments can never be
/// executed.
Future<bool> confirmMcpUiCallTool(
  BuildContext context, {
  required McpUiAttachment attachment,
  required String toolName,
  required Map<String, Object?> arguments,
  String? actionName,
}) async {
  final formattedArgs = _formatToolArgumentsForConfirmation(arguments);
  if (formattedArgs == null) return false;
  final serverLabel = attachment.serverName?.trim().isNotEmpty == true
      ? attachment.serverName!.trim()
      : (attachment.serverId ?? 'MCP server');
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => _McpUiConfirmDialog(
      icon: Icons.terminal_rounded,
      title: actionName == null ? 'Run MCP tool?' : 'Send action?',
      description: actionName == null
          ? '${attachment.title} wants to invoke this server tool.'
          : '${attachment.title} requests “$actionName”.',
      targetRow: _ConfirmTargetPill(
        icon: Icons.dns_outlined,
        prefixLabel: serverLabel,
        primaryLabel: toolName,
      ),
      payloadLabel: 'arguments',
      payloadText: formattedArgs,
      confirmLabel: actionName == null ? 'Run tool' : 'Send action',
      maxWidth: 440,
      maxPayloadHeight: 240,
    ),
  );
  return confirmed ?? false;
}

class _McpUiConfirmDialog extends StatefulWidget {
  const _McpUiConfirmDialog({
    required this.icon,
    required this.title,
    required this.description,
    required this.targetRow,
    required this.payloadLabel,
    required this.payloadText,
    required this.confirmLabel,
    required this.maxWidth,
    required this.maxPayloadHeight,
  });

  final IconData icon;
  final String title;
  final String description;
  final Widget targetRow;
  final String payloadLabel;
  final String payloadText;
  final String confirmLabel;
  final double maxWidth;
  final double maxPayloadHeight;

  @override
  State<_McpUiConfirmDialog> createState() => _McpUiConfirmDialogState();
}

class _McpUiConfirmDialogState extends State<_McpUiConfirmDialog> {
  final ScrollController _payloadScrollController = ScrollController();

  @override
  void dispose() {
    _payloadScrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final iconBg = scheme.surfaceContainerHighest;
    final iconColor = legibleColor(
      scheme.primary,
      background: iconBg,
      minimumContrast: 3,
    );

    return AlertDialog(
      scrollable: true,
      backgroundColor: scheme.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(FluttyTheme.radiusLg),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      titlePadding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
      contentPadding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
      actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      title: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: iconBg,
              borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
              border: Border.all(color: scheme.outlineVariant),
            ),
            child: Icon(widget.icon, size: 17, color: iconColor),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              widget.title,
              style: FluttyTheme.displayMono(
                fontSize: 17,
                color: scheme.onSurface,
                letterSpacing: -0.3,
              ),
            ),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: widget.maxWidth),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.description,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            widget.targetRow,
            const SizedBox(height: 12),
            Text(
              widget.payloadLabel,
              style: mono.copyWith(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: widget.maxPayloadHeight),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.scaffoldBackgroundColor,
                  borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                child: Scrollbar(
                  controller: _payloadScrollController,
                  thumbVisibility: true,
                  child: SingleChildScrollView(
                    controller: _payloadScrollController,
                    padding: const EdgeInsets.all(12),
                    child: SelectableText(
                      widget.payloadText,
                      style: mono.copyWith(
                        fontSize: 12,
                        height: 1.45,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(
            foregroundColor: scheme.onSurfaceVariant,
            minimumSize: const Size(0, 44),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          ),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: scheme.primary,
            foregroundColor: scheme.onPrimary,
            elevation: 0,
            minimumSize: const Size(0, 44),
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
            textStyle: theme.textTheme.labelLarge?.copyWith(
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

class _ConfirmTargetPill extends StatelessWidget {
  const _ConfirmTargetPill({
    required this.icon,
    required this.primaryLabel,
    this.prefixLabel,
    this.secondaryLabel,
    this.iconColor,
    this.iconSemanticLabel,
    this.secondaryColor,
  });

  final IconData icon;
  final String primaryLabel;
  final String? prefixLabel;
  final String? secondaryLabel;
  final Color? iconColor;
  final String? iconSemanticLabel;
  final Color? secondaryColor;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          children: [
            Icon(
              icon,
              size: 15,
              color: iconColor ?? scheme.onSurfaceVariant,
              semanticLabel: iconSemanticLabel,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (prefixLabel case final prefix?)
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 4,
                      runSpacing: 2,
                      children: [
                        Text(
                          prefix,
                          style: mono.copyWith(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        Text(
                          '/',
                          style: mono.copyWith(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant.withValues(
                              alpha: 0.65,
                            ),
                          ),
                        ),
                        Text(
                          primaryLabel,
                          style: mono.copyWith(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                      ],
                    )
                  else
                    Text(
                      primaryLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono.copyWith(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurface,
                      ),
                    ),
                  if (secondaryLabel case final secondary?
                      when secondary.isNotEmpty) ...[
                    const SizedBox(height: 1),
                    Text(
                      secondary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono.copyWith(
                        fontSize: 11,
                        color: secondaryColor ?? scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Presents raw MCP UI resource text inside [AcpResourceTextSheet].
Future<void> showMcpUiResourceSourceSheet(
  BuildContext context, {
  required McpUiAttachment attachment,
  required String sourceText,
  String? mimeType,
  AcpMcpAppInspectResourceCallback? customInspector,
}) {
  final ref = ui.AcpResourceRef(
    uri: attachment.resourceUri,
    name: attachment.title,
    mimeType: mimeType ?? kMcpUiHtmlMimeType,
    text: sourceText,
  );
  if (customInspector != null) {
    customInspector(ref, sourceText);
    return Future<void>.value();
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (sheetContext) =>
        AcpResourceTextSheet(resource: ref, text: sourceText),
  );
}

String? _formatContentBlocksForConfirmation(List<AcpContentBlock> blocks) {
  final parts = <String>[];
  var totalRawChars = 0;
  for (final block in blocks) {
    if (block is! AcpTextContent) {
      // Only text blocks are advertised in hostCapabilities.message; reject
      // non-text blocks (such as embedded resources) so hidden payloads can
      // never bypass user review or the size limit behind a short placeholder.
      return null;
    }
    totalRawChars += block.text.length;
    if (totalRawChars > kMcpUiMaxConfirmPayloadChars) {
      return null;
    }
    final trimmed = block.text.trim();
    if (trimmed.isNotEmpty) {
      parts.add(trimmed);
    }
  }
  if (parts.isEmpty) {
    return null;
  }
  final combined = parts.join('\n\n');
  if (combined.length > kMcpUiMaxConfirmPayloadChars) {
    return null;
  }
  return combined;
}

String? _formatToolArgumentsForConfirmation(Map<String, Object?> arguments) {
  if (arguments.isEmpty) {
    return '{}';
  }
  const encoder = JsonEncoder.withIndent('  ');
  String encoded;
  try {
    encoded = encoder.convert(arguments);
  } on Object {
    encoded = arguments.toString();
  }
  if (encoded.length > kMcpUiMaxConfirmPayloadChars) {
    return null;
  }
  return encoded;
}
