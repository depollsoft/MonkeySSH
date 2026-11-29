import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_content.dart';
import '../../domain/models/mcp_ui.dart';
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
  final scheme = Theme.of(context).colorScheme;
  final provenance = mcpUiAttachmentProvenance(attachment);
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Open external link?'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${attachment.title} ($provenance) wants to open this link in '
              'your browser:',
              style: Theme.of(dialogContext).textTheme.bodyMedium,
            ),
            const SizedBox(height: FluttyTheme.spacingSm),
            DecoratedBox(
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Padding(
                padding: const EdgeInsets.all(FluttyTheme.spacingSm),
                child: SelectableText(
                  uri.toString(),
                  style: AcpChatTypography.monoStyleOf(dialogContext)
                      .copyWith(fontSize: 12, color: scheme.onSurface),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('Open link'),
        ),
      ],
    ),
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
/// Rejects oversized messages that exceed [kMcpUiMaxConfirmPayloadChars]
/// without showing an approval dialog so undisplayed content can never be
/// authorized.
Future<bool> confirmMcpUiSendMessage(
  BuildContext context, {
  required McpUiAttachment attachment,
  required List<AcpContentBlock> content,
}) async {
  final preview = _formatContentBlocksForConfirmation(content);
  if (preview == null) return false;
  final scheme = Theme.of(context).colorScheme;
  final provenance = mcpUiAttachmentProvenance(attachment);
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Send message to agent?'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420, maxHeight: 320),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${attachment.title} ($provenance) wants to send this message '
              'to the conversation:',
              style: Theme.of(dialogContext).textTheme.bodyMedium,
            ),
            const SizedBox(height: FluttyTheme.spacingSm),
            Flexible(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(FluttyTheme.spacingSm),
                  child: SelectableText(
                    preview,
                    style: AcpChatTypography.monoStyleOf(dialogContext)
                        .copyWith(fontSize: 12, color: scheme.onSurface),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('Send message'),
        ),
      ],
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
}) async {
  final formattedArgs = _formatToolArgumentsForConfirmation(arguments);
  if (formattedArgs == null) return false;
  final scheme = Theme.of(context).colorScheme;
  final serverLabel = attachment.serverName?.trim().isNotEmpty == true
      ? attachment.serverName!.trim()
      : (attachment.serverId ?? 'MCP server');
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Run MCP tool?'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440, maxHeight: 340),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${attachment.title} wants to run tool "$toolName" on '
              '$serverLabel.',
              style: Theme.of(dialogContext).textTheme.bodyMedium,
            ),
            const SizedBox(height: FluttyTheme.spacingSm),
            Text(
              'Arguments',
              style: Theme.of(dialogContext).textTheme.labelSmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: FluttyTheme.spacingXs),
            Flexible(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(FluttyTheme.spacingSm),
                  child: SelectableText(
                    formattedArgs,
                    style: AcpChatTypography.monoStyleOf(dialogContext)
                        .copyWith(fontSize: 12, color: scheme.onSurface),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('Run tool'),
        ),
      ],
    ),
  );
  return confirmed ?? false;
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
    showDragHandle: true,
    builder: (sheetContext) =>
        AcpResourceTextSheet(resource: ref, text: sourceText),
  );
}

String? _formatContentBlocksForConfirmation(List<AcpContentBlock> blocks) {
  final parts = <String>[];
  for (final block in blocks) {
    switch (block) {
      case AcpTextContent(:final text):
        if (text.trim().isNotEmpty) {
          parts.add(text.trim());
        }
      case AcpImageContent(:final mimeType):
        parts.add('[Image: $mimeType]');
      case AcpAudioContent(:final mimeType):
        parts.add('[Audio: $mimeType]');
      case AcpResourceLinkContent(:final name, :final uri):
        parts.add('[Resource: ${name.isNotEmpty ? name : uri}]');
      case AcpResourceContent(:final resource):
        parts.add('[Resource: ${resource.uri}]');
      case AcpUnknownContent(:final type):
        parts.add('[$type]');
    }
  }
  final combined = parts.isEmpty ? '(empty message)' : parts.join('\n\n');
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
