import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/acp_content.dart';
import '../models/acp_json.dart';
import '../models/mcp_ui.dart';
import 'mcp_ui_sandbox.dart';

/// Minimum height accepted from a view's `size-changed` notification.
const double kMcpUiMinReportedHeight = 48;

/// Maximum height accepted from a view's `size-changed` notification.
const double kMcpUiMaxReportedHeight = 2000;

/// Minimum width accepted from a view's `size-changed` notification.
const double kMcpUiMinReportedWidth = 100;

/// Maximum width accepted from a view's `size-changed` notification.
const double kMcpUiMaxReportedWidth = 4000;

/// Maximum number of host-to-view notifications buffered prior to receiving
/// `ui/notifications/initialized`.
const int kMcpUiMaxPendingNotifications = 64;

/// JSON-RPC error raised by a host callback to return a specific error code
/// and safe message to the MCP App view.
final class McpUiBridgeRpcException implements Exception {
  /// Creates a bridge JSON-RPC error.
  const McpUiBridgeRpcException({required this.code, required this.message});

  /// JSON-RPC 2.0 error code (for example `-32602` or `-32001`).
  final int code;

  /// Safe, content-free error description returned to the view.
  final String message;

  @override
  String toString() => 'McpUiBridgeRpcException($code): $message';
}

/// Size reported by an MCP App view via `ui/notifications/size-changed` or
/// legacy `ui-size-change`, clamped to safe host bounds.
@immutable
final class McpUiReportedSize {
  /// Creates a reported view size.
  const McpUiReportedSize({this.width, this.height});

  /// Clamped logical width, if reported.
  final double? width;

  /// Clamped logical height, if reported.
  final double? height;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiReportedSize &&
          width == other.width &&
          height == other.height;

  @override
  int get hashCode => Object.hash(width, height);
}

/// Host metadata advertised in the `ui/initialize` response.
@immutable
final class McpUiHostInfo {
  /// Creates host metadata.
  const McpUiHostInfo({this.name = 'monkeyssh', this.version = '1.0.0'});

  /// Host application name.
  final String name;

  /// Host application version string.
  final String version;

  /// Encodes this metadata to JSON.
  AcpJsonMap toJson() => <String, Object?>{'name': name, 'version': version};
}

/// Pure-Dart SEP-1865 (`2026-01-26`) Host <-> View JSON-RPC 2.0 state machine
/// with a legacy `@mcp-ui` `postMessage` adapter.
///
/// Enforces the normative handshake gate: host-to-view notifications
/// (`tool-input-partial`, `tool-input`, `tool-result`, `tool-cancelled`,
/// `host-context-changed`) are buffered until the view sends
/// `ui/notifications/initialized`, then flushed in order.
///
/// All privileged actions (`ui/open-link`, `ui/message`,
/// `ui/update-model-context`, `tools/call`, `resources/read`,
/// `ui/request-display-mode`) are delegated through async callbacks so the
/// presentation layer can enforce explicit user confirmation and UI gating.
final class McpUiHostBridge {
  /// Creates a host bridge.
  McpUiHostBridge({
    required void Function(Map<String, Object?> message) sendToView,
    required McpUiHostContext initialHostContext,
    this.hostInfo = const McpUiHostInfo(),
    this.onOpenLink,
    this.onSendMessage,
    this.onUpdateModelContext,
    this.onCallTool,
    this.onReadResource,
    this.onRequestDisplayMode,
    this.onSizeChanged,
    this.onRequestTeardown,
    this.onLogMessage,
    this.onNotify,
  }) : _sendToView = sendToView,
       _hostContext = initialHostContext;

  final void Function(Map<String, Object?> message) _sendToView;

  /// Host identity advertised during `ui/initialize`.
  final McpUiHostInfo hostInfo;

  /// Invoked for validated `http:`/`https:` links from `ui/open-link` or
  /// legacy `link`. Return `true` when approved and opened, `false` when
  /// declined.
  final FutureOr<bool> Function(Uri uri)? onOpenLink;

  /// Invoked for `ui/message` or legacy `prompt`. Return `true` when approved
  /// and submitted, `false` when declined.
  final FutureOr<bool> Function(List<AcpContentBlock> content)? onSendMessage;

  /// Invoked for `ui/update-model-context` with bounded content blocks.
  final FutureOr<void> Function(List<AcpContentBlock> content)?
  onUpdateModelContext;

  /// Invoked for proxied MCP `tools/call` or legacy `tool` requests.
  final FutureOr<Map<String, Object?>> Function(
    String name,
    Map<String, Object?> arguments,
  )?
  onCallTool;

  /// Invoked for proxied MCP `resources/read` requests for `ui://` URIs.
  final FutureOr<Map<String, Object?>> Function(String uri)? onReadResource;

  /// Invoked for `ui/request-display-mode`. Return the display mode actually
  /// granted by the host.
  final FutureOr<McpUiDisplayMode> Function(McpUiDisplayMode requested)?
  onRequestDisplayMode;

  /// Invoked when the view reports updated content dimensions.
  final void Function(McpUiReportedSize size)? onSizeChanged;

  /// Invoked when the view requests teardown via
  /// `ui/notifications/request-teardown`.
  final void Function()? onRequestTeardown;

  /// Invoked when the view emits a `notifications/message` log notification.
  final void Function(String level, String? logger, Object? data)? onLogMessage;

  /// Invoked when a legacy `@mcp-ui` view emits a `notify` message.
  final void Function(String message)? onNotify;

  McpUiHostContext _hostContext;
  bool _initializeReceived = false;
  bool _initialized = false;
  bool _disposed = false;
  AcpJsonMap? _appInfo;
  AcpJsonMap? _appCapabilities;
  int _nextHostRequestId = 1;
  final List<Map<String, Object?>> _pendingNotifications =
      <Map<String, Object?>>[];
  final Map<Object, Completer<Map<String, Object?>>> _pendingHostRequests =
      <Object, Completer<Map<String, Object?>>>{};

  /// Latest host context.
  McpUiHostContext get hostContext => _hostContext;

  /// Whether the view has sent `ui/initialize`.
  bool get hasReceivedInitialize => _initializeReceived;

  /// Whether the normative `ui/notifications/initialized` handshake has
  /// completed and host-to-view notifications are flowing live.
  bool get isInitialized => _initialized;

  /// Whether this bridge has been torn down or disposed.
  bool get isDisposed => _disposed;

  /// App metadata reported in `ui/initialize`, if received.
  AcpJsonMap? get appInfo => _appInfo;

  /// App capabilities reported in `ui/initialize`, if received.
  AcpJsonMap? get appCapabilities => _appCapabilities;

  /// Number of host-to-view notifications currently queued awaiting
  /// `ui/notifications/initialized`.
  int get pendingNotificationCount => _pendingNotifications.length;

  /// Sends (or queues before initialization) `ui/notifications/tool-input-partial`.
  void sendToolInputPartial(Map<String, Object?> arguments) {
    _sendOrQueueNotification(
      'ui/notifications/tool-input-partial',
      <String, Object?>{'arguments': arguments},
    );
  }

  /// Sends (or queues before initialization) `ui/notifications/tool-input`.
  void sendToolInput(Map<String, Object?> arguments) {
    _sendOrQueueNotification('ui/notifications/tool-input', <String, Object?>{
      'arguments': arguments,
    });
  }

  /// Sends (or queues before initialization) `ui/notifications/tool-result`.
  void sendToolResult(Map<String, Object?> result) {
    _sendOrQueueNotification('ui/notifications/tool-result', result);
  }

  /// Sends (or queues before initialization) `ui/notifications/tool-cancelled`.
  void sendToolCancelled({String? reason}) {
    _sendOrQueueNotification(
      'ui/notifications/tool-cancelled',
      <String, Object?>{
        if (reason != null && reason.isNotEmpty) 'reason': reason,
      },
    );
  }

  /// Updates [hostContext] and notifies the view via
  /// `ui/notifications/host-context-changed` (or buffers until initialized).
  void updateHostContext(McpUiHostContext nextContext) {
    if (_disposed) return;
    if (nextContext == _hostContext) return;
    _hostContext = nextContext;
    final payload = nextContext.toJson();
    if (!_initialized) {
      // Replace any older buffered host-context-changed with the freshest one
      // so the view receives only the latest layout/theme after init.
      _pendingNotifications.removeWhere(
        (msg) => msg['method'] == 'ui/notifications/host-context-changed',
      );
    }
    _sendOrQueueNotification('ui/notifications/host-context-changed', payload);
  }

  /// Requests graceful teardown (`ui/resource-teardown`) when initialized,
  /// waits up to [timeout] for acknowledgement, and disposes the bridge.
  Future<void> teardown({Duration timeout = const Duration(seconds: 2)}) async {
    if (_disposed) return;
    if (_initialized) {
      final requestId = 'host-${_nextHostRequestId++}';
      final completer = Completer<Map<String, Object?>>();
      _pendingHostRequests[requestId] = completer;
      _emit(<String, Object?>{
        'jsonrpc': '2.0',
        'id': requestId,
        'method': 'ui/resource-teardown',
        'params': const <String, Object?>{},
      });
      try {
        await completer.future.timeout(timeout);
      } on Object {
        // Teardown acknowledgement is best-effort; never block unmount.
      } finally {
        _pendingHostRequests.remove(requestId);
      }
    }
    dispose();
  }

  /// Immediately disposes the bridge and cancels any awaiting host requests.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pendingNotifications.clear();
    for (final completer in _pendingHostRequests.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('MCP UI host bridge disposed'));
      }
    }
    _pendingHostRequests.clear();
  }

  /// Decodes and handles a raw JSON string received from the WebView
  /// `JavaScriptChannel`.
  Future<void> handleIncomingMessage(String rawJson) async {
    if (_disposed) return;
    if (rawJson.isEmpty || rawJson.length > kMcpUiMaxBridgeMessageChars) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(rawJson);
    } on FormatException {
      return;
    }
    final map = AcpJson.object(decoded);
    if (map == null) return;
    await handleIncomingObject(map);
  }

  /// Handles an already-decoded message object received from the guest view.
  Future<void> handleIncomingObject(Map<String, Object?> message) async {
    if (_disposed) return;
    if (message['jsonrpc'] == '2.0') {
      await _handleJsonRpcMessage(message);
      return;
    }
    if (message['type'] is String) {
      await _handleLegacyMessage(message);
    }
  }

  Future<void> _handleJsonRpcMessage(Map<String, Object?> message) async {
    final hasId = message.containsKey('id') && message['id'] != null;
    final id = message['id'];
    final method = AcpJson.string(message, 'method');

    // Response to a host-initiated request (such as ui/resource-teardown).
    if (method == null) {
      if (hasId) {
        final pending = _pendingHostRequests.remove(id);
        if (pending != null && !pending.isCompleted) {
          pending.complete(AcpJson.immutableObject(message));
        }
      }
      return;
    }

    final params =
        AcpJson.objectField(message, 'params') ?? const <String, Object?>{};

    switch (method) {
      case 'ui/initialize':
        if (!hasId) return;
        _initializeReceived = true;
        _appInfo = AcpJson.objectField(params, 'appInfo');
        _appCapabilities = AcpJson.objectField(params, 'appCapabilities');
        _sendResult(id!, <String, Object?>{
          'protocolVersion': kMcpUiProtocolVersion,
          'hostInfo': hostInfo.toJson(),
          'hostCapabilities': _buildHostCapabilities(),
          'hostContext': _hostContext.toJson(),
        });
      case 'ui/notifications/initialized':
        if (!_initializeReceived || _initialized) return;
        _initialized = true;
        _flushPendingNotifications();
      case 'ui/notifications/size-changed':
        _handleSizeChanged(params);
      case 'ui/notifications/request-teardown':
        onRequestTeardown?.call();
      case 'notifications/message':
        final level = AcpJson.string(params, 'level') ?? 'info';
        final logger = AcpJson.string(params, 'logger');
        onLogMessage?.call(level, logger, params['data']);
      case 'ui/request-display-mode':
        if (!hasId) return;
        await _handleRequestDisplayMode(id!, params);
      case 'ui/open-link':
        if (!hasId) return;
        await _handleOpenLink(id!, params);
      case 'ui/message':
        if (!hasId) return;
        await _handleSendMessage(id!, params);
      case 'ui/update-model-context':
        if (!hasId) return;
        await _handleUpdateModelContext(id!, params);
      case 'tools/call':
        if (!hasId) return;
        await _handleToolsCall(id!, params);
      case 'resources/read':
        if (!hasId) return;
        await _handleResourcesRead(id!, params);
      default:
        if (hasId) {
          _sendError(id!, -32601, 'Method not found');
        }
    }
  }

  Map<String, Object?> _buildHostCapabilities() => <String, Object?>{
    if (onOpenLink != null) 'openLinks': const <String, Object?>{},
    if (onCallTool != null) 'serverTools': const <String, Object?>{},
    if (onReadResource != null) 'serverResources': const <String, Object?>{},
    'logging': const <String, Object?>{},
    if (onSendMessage != null)
      'message': const <String, Object?>{'text': <String, Object?>{}},
    if (onUpdateModelContext != null)
      'updateModelContext': const <String, Object?>{
        'text': <String, Object?>{},
      },
  };

  void _handleSizeChanged(Map<String, Object?> params) {
    final width = _clampDimension(
      params['width'],
      min: kMcpUiMinReportedWidth,
      max: kMcpUiMaxReportedWidth,
    );
    final height = _clampDimension(
      params['height'],
      min: kMcpUiMinReportedHeight,
      max: kMcpUiMaxReportedHeight,
    );
    if (width == null && height == null) return;
    onSizeChanged?.call(McpUiReportedSize(width: width, height: height));
  }

  Future<void> _handleRequestDisplayMode(
    Object id,
    Map<String, Object?> params,
  ) async {
    final requested = McpUiDisplayMode.tryParse(AcpJson.string(params, 'mode'));
    if (requested == null) {
      _sendError(id, -32602, 'Invalid display mode');
      return;
    }
    try {
      final McpUiDisplayMode granted;
      if (onRequestDisplayMode != null) {
        granted = await onRequestDisplayMode!(requested);
      } else if (_hostContext.availableDisplayModes.contains(requested)) {
        granted = requested;
      } else {
        granted = _hostContext.displayMode;
      }
      if (_disposed) return;
      _hostContext = _hostContext.copyWith(displayMode: granted);
      _sendResult(id, <String, Object?>{'mode': granted.wireValue});
    } on McpUiBridgeRpcException catch (error) {
      _sendError(id, error.code, error.message);
    } on Object {
      _sendError(id, -32603, 'Failed to change display mode');
    }
  }

  Future<void> _handleOpenLink(Object id, Map<String, Object?> params) async {
    final callback = onOpenLink;
    if (callback == null) {
      _sendError(id, -32601, 'Opening links is not supported');
      return;
    }
    final rawUrl = AcpJson.string(params, 'url');
    final uri = rawUrl == null ? null : sanitizeMcpUiExternalUrl(rawUrl);
    if (uri == null) {
      _sendError(id, -32602, 'Only http and https URLs are allowed');
      return;
    }
    try {
      final opened = await callback(uri);
      if (_disposed) return;
      _sendResult(
        id,
        opened
            ? const <String, Object?>{}
            : const <String, Object?>{'isError': true},
      );
    } on McpUiBridgeRpcException catch (error) {
      _sendError(id, error.code, error.message);
    } on Object {
      _sendError(id, -32603, 'Failed to open link');
    }
  }

  Future<void> _handleSendMessage(
    Object id,
    Map<String, Object?> params,
  ) async {
    final callback = onSendMessage;
    if (callback == null) {
      _sendError(id, -32601, 'Sending messages is not supported');
      return;
    }
    final parsed = _parseTextMessageBlocks(
      params['content'],
      maxBlocks: kMcpUiMaxModelContextBlocks,
      maxBytes: kMcpUiMaxModelContextBytes,
    );
    if (parsed.errorMessage != null) {
      _sendError(id, -32602, parsed.errorMessage!);
      return;
    }
    final blocks = parsed.blocks;
    if (blocks.isEmpty) {
      _sendError(id, -32602, 'Message content must be non-empty');
      return;
    }
    try {
      final accepted = await callback(blocks);
      if (_disposed) return;
      _sendResult(
        id,
        accepted
            ? const <String, Object?>{}
            : const <String, Object?>{'isError': true},
      );
    } on McpUiBridgeRpcException catch (error) {
      _sendError(id, error.code, error.message);
    } on Object {
      _sendError(id, -32603, 'Failed to send message');
    }
  }

  Future<void> _handleUpdateModelContext(
    Object id,
    Map<String, Object?> params,
  ) async {
    final callback = onUpdateModelContext;
    if (callback == null) {
      _sendError(id, -32601, 'Updating model context is not supported');
      return;
    }
    final blocks = <AcpContentBlock>[
      ..._parseContentBlocks(
        params['content'],
        maxBlocks: kMcpUiMaxModelContextBlocks,
        maxBytes: kMcpUiMaxModelContextBytes,
      ),
    ];
    final structured = AcpJson.objectField(params, 'structuredContent');
    if (structured != null &&
        structured.isNotEmpty &&
        blocks.length < kMcpUiMaxModelContextBlocks) {
      final encoded = jsonEncode(structured);
      if (utf8.encode(encoded).length <= kMcpUiMaxModelContextBytes) {
        blocks.add(AcpTextContent(encoded));
      }
    }
    try {
      await callback(List<AcpContentBlock>.unmodifiable(blocks));
      if (_disposed) return;
      _sendResult(id, const <String, Object?>{});
    } on McpUiBridgeRpcException catch (error) {
      _sendError(id, error.code, error.message);
    } on Object {
      _sendError(id, -32603, 'Failed to update model context');
    }
  }

  Future<void> _handleToolsCall(Object id, Map<String, Object?> params) async {
    final callback = onCallTool;
    if (callback == null) {
      _sendError(id, -32601, 'Server tool calls are not available');
      return;
    }
    final name = AcpJson.string(params, 'name')?.trim();
    if (name == null || name.isEmpty) {
      _sendError(id, -32602, 'Tool name is required');
      return;
    }
    final arguments =
        AcpJson.objectField(params, 'arguments') ?? const <String, Object?>{};
    try {
      final result = await callback(name, arguments);
      if (_disposed) return;
      _sendResult(id, result);
    } on McpUiBridgeRpcException catch (error) {
      _sendError(id, error.code, error.message);
    } on Object {
      _sendError(id, -32603, 'Tool call failed');
    }
  }

  Future<void> _handleResourcesRead(
    Object id,
    Map<String, Object?> params,
  ) async {
    final callback = onReadResource;
    if (callback == null) {
      _sendError(id, -32601, 'Server resource reads are not available');
      return;
    }
    final uri = AcpJson.string(params, 'uri')?.trim();
    if (uri == null || !uri.toLowerCase().startsWith(kMcpUiUriScheme)) {
      _sendError(id, -32602, 'Only ui:// resource URIs are allowed');
      return;
    }
    try {
      final result = await callback(uri);
      if (_disposed) return;
      _sendResult(id, result);
    } on McpUiBridgeRpcException catch (error) {
      _sendError(id, error.code, error.message);
    } on Object {
      _sendError(id, -32603, 'Resource read failed');
    }
  }

  Future<void> _handleLegacyMessage(Map<String, Object?> message) async {
    final type = AcpJson.string(message, 'type');
    final messageId = AcpJson.string(message, 'messageId');
    final payload =
        AcpJson.objectField(message, 'payload') ?? const <String, Object?>{};

    void sendLegacyAck() {
      if (messageId == null || messageId.isEmpty) return;
      _emit(<String, Object?>{
        'type': 'ui-message-received',
        'messageId': messageId,
      });
    }

    void sendLegacyResponse({Object? response, String? error}) {
      if (messageId == null || messageId.isEmpty) return;
      _emit(<String, Object?>{
        'type': 'ui-message-response',
        'messageId': messageId,
        'payload': <String, Object?>{'response': ?response, 'error': ?error},
      });
    }

    switch (type) {
      case 'ui-size-change':
        _handleSizeChanged(payload);
      case 'notify':
        sendLegacyAck();
        final text = AcpJson.string(payload, 'message')?.trim();
        if (text != null && text.isNotEmpty) {
          onNotify?.call(text);
          onLogMessage?.call('info', 'mcp-ui', text);
        }
        sendLegacyResponse(response: const <String, Object?>{'ok': true});
      case 'link':
        sendLegacyAck();
        final rawUrl = AcpJson.string(payload, 'url');
        final uri = rawUrl == null ? null : sanitizeMcpUiExternalUrl(rawUrl);
        if (uri == null) {
          sendLegacyResponse(error: 'Only http and https URLs are allowed');
          return;
        }
        final callback = onOpenLink;
        if (callback == null) {
          sendLegacyResponse(error: 'Opening links is not supported');
          return;
        }
        try {
          final opened = await callback(uri);
          if (_disposed) return;
          if (opened) {
            sendLegacyResponse(response: const <String, Object?>{'ok': true});
          } else {
            sendLegacyResponse(error: 'Link request declined');
          }
        } on Object {
          sendLegacyResponse(error: 'Failed to open link');
        }
      case 'prompt':
        sendLegacyAck();
        final prompt = AcpJson.string(payload, 'prompt')?.trim();
        if (prompt == null || prompt.isEmpty) {
          sendLegacyResponse(error: 'Prompt text is required');
          return;
        }
        final callback = onSendMessage;
        if (callback == null) {
          sendLegacyResponse(error: 'Sending messages is not supported');
          return;
        }
        try {
          final accepted = await callback(<AcpContentBlock>[
            AcpTextContent(prompt),
          ]);
          if (_disposed) return;
          if (accepted) {
            sendLegacyResponse(response: const <String, Object?>{'ok': true});
          } else {
            sendLegacyResponse(error: 'Prompt declined');
          }
        } on Object {
          sendLegacyResponse(error: 'Failed to send prompt');
        }
      case 'tool':
        sendLegacyAck();
        final toolName = AcpJson.string(payload, 'toolName')?.trim();
        if (toolName == null || toolName.isEmpty) {
          sendLegacyResponse(error: 'Tool name is required');
          return;
        }
        final callback = onCallTool;
        if (callback == null) {
          sendLegacyResponse(error: 'Server tool calls are not available');
          return;
        }
        final args =
            AcpJson.objectField(payload, 'params') ?? const <String, Object?>{};
        try {
          final result = await callback(toolName, args);
          if (_disposed) return;
          sendLegacyResponse(response: result);
        } on McpUiBridgeRpcException catch (error) {
          sendLegacyResponse(error: error.message);
        } on Object {
          sendLegacyResponse(error: 'Tool call failed');
        }
    }
  }

  void _sendOrQueueNotification(String method, Map<String, Object?> params) {
    if (_disposed) return;
    final envelope = <String, Object?>{
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
    };
    if (!_initialized) {
      if (_pendingNotifications.length >= kMcpUiMaxPendingNotifications) {
        _pendingNotifications.removeAt(0);
      }
      _pendingNotifications.add(envelope);
      return;
    }
    _emit(envelope);
  }

  void _flushPendingNotifications() {
    if (_pendingNotifications.isEmpty || _disposed) return;
    final queued = List<Map<String, Object?>>.of(_pendingNotifications);
    _pendingNotifications.clear();
    for (final message in queued) {
      if (_disposed) return;
      _emit(message);
    }
  }

  void _sendResult(Object id, Map<String, Object?> result) {
    _emit(<String, Object?>{'jsonrpc': '2.0', 'id': id, 'result': result});
  }

  void _sendError(Object id, int code, String message) {
    _emit(<String, Object?>{
      'jsonrpc': '2.0',
      'id': id,
      'error': <String, Object?>{'code': code, 'message': message},
    });
  }

  void _emit(Map<String, Object?> message) {
    if (_disposed) return;
    _sendToView(message);
  }

  static double? _clampDimension(
    Object? raw, {
    required double min,
    required double max,
  }) {
    if (raw is! num) return null;
    final value = raw.toDouble();
    if (!value.isFinite || value <= 0) return null;
    return value.clamp(min, max);
  }

  static ({List<AcpContentBlock> blocks, String? errorMessage})
  _parseTextMessageBlocks(
    Object? raw, {
    required int maxBlocks,
    required int maxBytes,
  }) {
    final rawItems = <Object?>[];
    if (raw is List) {
      rawItems.addAll(raw);
    } else if (raw is Map) {
      rawItems.add(raw);
    } else if (raw is String && raw.trim().isNotEmpty) {
      rawItems.add(<String, Object?>{'type': 'text', 'text': raw});
    } else {
      return (blocks: const <AcpContentBlock>[], errorMessage: null);
    }
    if (rawItems.length > maxBlocks) {
      return (
        blocks: const <AcpContentBlock>[],
        errorMessage: 'Message contains too many content blocks',
      );
    }

    final blocks = <AcpContentBlock>[];
    var totalBytes = 0;
    for (final item in rawItems) {
      final map = AcpJson.object(item);
      if (map == null) {
        return (
          blocks: const <AcpContentBlock>[],
          errorMessage: 'Only text content blocks are supported for ui/message',
        );
      }
      final block = AcpContentBlock.fromJson(map);
      if (block is! AcpTextContent) {
        return (
          blocks: const <AcpContentBlock>[],
          errorMessage: 'Only text content blocks are supported for ui/message',
        );
      }
      if (block.text.trim().isEmpty) continue;
      // Strip any unreviewed annotations/_meta/extensions so only the exact
      // text shown in the confirmation dialog is forwarded to the agent.
      final cleanBlock = AcpTextContent(block.text);
      final encodedLength = utf8.encode(jsonEncode(cleanBlock.toJson())).length;
      if (totalBytes + encodedLength > maxBytes) {
        return (
          blocks: const <AcpContentBlock>[],
          errorMessage: 'Message content exceeds maximum allowed size',
        );
      }
      totalBytes += encodedLength;
      blocks.add(cleanBlock);
    }
    return (
      blocks: List<AcpContentBlock>.unmodifiable(blocks),
      errorMessage: null,
    );
  }

  static List<AcpContentBlock> _parseContentBlocks(
    Object? raw, {
    required int maxBlocks,
    required int maxBytes,
  }) {
    final rawItems = <Object?>[];
    if (raw is List) {
      rawItems.addAll(raw);
    } else if (raw is Map) {
      rawItems.add(raw);
    } else if (raw is String && raw.trim().isNotEmpty) {
      rawItems.add(<String, Object?>{'type': 'text', 'text': raw});
    }

    final blocks = <AcpContentBlock>[];
    var totalBytes = 0;
    for (final item in rawItems) {
      if (blocks.length >= maxBlocks) break;
      final map = AcpJson.object(item);
      if (map == null) continue;
      final block = AcpContentBlock.fromJson(map);
      final encodedLength = utf8.encode(jsonEncode(block.toJson())).length;
      if (totalBytes + encodedLength > maxBytes) break;
      totalBytes += encodedLength;
      blocks.add(block);
    }
    return List<AcpContentBlock>.unmodifiable(blocks);
  }
}
