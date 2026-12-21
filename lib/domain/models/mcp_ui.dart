import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_content.dart';
import 'acp_json.dart';
import 'acp_updates.dart';

/// SEP-1865 MCP Apps extension identifier advertised in capabilities.
const String kMcpUiExtensionId = 'io.modelcontextprotocol/ui';

/// Native A2UI messages and fixed templates carried by MCP.
const kA2uiExtensionId = 'org.a2ui/ui';

/// JSON message list served by an A2UI resource.
const kA2uiMimeType = 'application/a2ui+json';

/// Accept only server-local declarative resources.
bool isA2uiUri(String uri) =>
    uri.startsWith('a2ui://') &&
    uri.length > 7 &&
    uri.length <= acpMaxIdentifierCharacters &&
    !uri.contains(RegExp(r'[\x00-\x20\x7f]'));

/// Stable SEP-1865 Host <-> View JSON-RPC bridge protocol version.
const String kMcpUiProtocolVersion = '2026-01-26';

/// Standard SEP-1865 MCP App HTML resource MIME type.
const String kMcpUiHtmlMimeType = 'text/html;profile=mcp-app';

/// Legacy `@mcp-ui` inline HTML MIME type accepted on `ui://` resources.
const String kMcpUiLegacyHtmlMimeType = 'text/html';

/// Legacy `@mcp-ui` external URL list MIME type accepted on `ui://` resources.
const String kMcpUiUriListMimeType = 'text/uri-list';

/// Required scheme prefix for MCP UI resources.
const String kMcpUiUriScheme = 'ui://';

/// Bridge-to-client notification emitted when a proxied MCP tool call involves
/// an MCP UI resource.
const String kMcpUiToolEventMethod = 'monkeyssh/mcp_ui/tool_event';

/// Client-to-bridge RPC that proxies MCP `resources/read` for a `ui://` URI.
const String kMcpUiResourcesReadMethod = 'monkeyssh/mcp_ui/resources_read';

/// Client-to-bridge RPC that proxies MCP `tools/call` scoped to a server.
const String kMcpUiToolsCallMethod = 'monkeyssh/mcp_ui/tools_call';

/// Maximum UTF-8 byte length retained for a single MCP UI resource payload.
const int kMcpUiMaxResourceBytes = 2 * 1024 * 1024;

/// Maximum number of content blocks stored per app model-context update.
const int kMcpUiMaxModelContextBlocks = 16;

/// Maximum approximate UTF-8 bytes stored per app model-context update.
const int kMcpUiMaxModelContextBytes = 64 * 1024;

/// Maximum number of concurrent per-app model-context entries per session.
const int kMcpUiMaxModelContextApps = 8;

/// Default SEP-1865 tool visibility when `_meta.ui.visibility` is omitted.
const List<String> kMcpUiDefaultVisibility = <String>['model', 'app'];

/// Validates an external link URL for `ui/open-link` and `text/uri-list`.
///
/// Only `http:` and `https:` URLs with a non-empty host and no ASCII control
/// characters or embedded whitespace are permitted. All other schemes
/// (`javascript:`, `file:`, `data:`, `blob:`, `ssh:`, custom deep links) return
/// `null`.
Uri? validateMcpUiExternalUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 4096) return null;
  for (var i = 0; i < trimmed.length; i++) {
    final code = trimmed.codeUnitAt(i);
    if (code <= 0x20 || code == 0x7F) return null;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'https' && scheme != 'http') return null;
  if (!uri.hasAuthority || uri.host.isEmpty) return null;
  return uri;
}

/// Parses the first valid external URL from a `text/uri-list` body.
///
/// Per RFC 2483, lines starting with `#` are comments and blank lines are
/// ignored. The first non-comment line must satisfy [validateMcpUiExternalUrl].
Uri? parseMcpUiUriList(String text) {
  for (final rawLine in text.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    return validateMcpUiExternalUrl(line);
  }
  return null;
}

/// SEP-1865 tool-level UI metadata from `_meta.ui` (or legacy
/// `_meta['ui/resourceUri']`).
@immutable
final class McpUiToolMeta {
  /// Creates tool-level UI metadata.
  McpUiToolMeta({
    this.resourceUri,
    List<String> visibility = kMcpUiDefaultVisibility,
  }) : visibility = List<String>.unmodifiable(visibility);

  /// Extracts [McpUiToolMeta] from a tool or update `_meta` map, or returns
  /// `null` when no UI metadata is present.
  ///
  /// Supports both standard SEP-1865 `_meta.ui` (`resourceUri`, `visibility`)
  /// and legacy `_meta['ui/resourceUri']`.
  static McpUiToolMeta? tryFromMeta(Map<String, Object?> meta) {
    final uiObject = AcpJson.objectField(meta, 'ui');
    if (uiObject != null) {
      final rawUri = AcpJson.string(uiObject, 'resourceUri')?.trim();
      final resourceUri = rawUri != null && rawUri.isNotEmpty ? rawUri : null;
      final hasVisibility = uiObject.containsKey('visibility');
      final visibility = hasVisibility
          ? AcpJson.strings(uiObject['visibility'])
          : kMcpUiDefaultVisibility;
      if (resourceUri != null || hasVisibility) {
        return McpUiToolMeta(resourceUri: resourceUri, visibility: visibility);
      }
    }
    final legacyUri = AcpJson.string(meta, 'ui/resourceUri')?.trim();
    if (legacyUri != null && legacyUri.isNotEmpty) {
      final hasVisibility = meta.containsKey('ui/visibility');
      final visibility = hasVisibility
          ? AcpJson.strings(meta['ui/visibility'])
          : kMcpUiDefaultVisibility;
      return McpUiToolMeta(resourceUri: legacyUri, visibility: visibility);
    }
    return null;
  }

  /// Target `ui://...` resource URI bound to this tool, if any.
  final String? resourceUri;

  /// Actors permitted to invoke this tool (`'model'`, `'app'`).
  final List<String> visibility;

  /// Whether the model/LLM may see and invoke this tool.
  bool get isVisibleToModel => visibility.contains('model');

  /// Whether an MCP App view may invoke this tool via proxied `tools/call`.
  bool get isVisibleToApp => visibility.contains('app');

  /// Encodes this metadata into its SEP-1865 `_meta.ui` JSON shape.
  AcpJsonMap toJson() => <String, Object?>{
    if (resourceUri != null) 'resourceUri': resourceUri,
    'visibility': visibility,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiToolMeta &&
          resourceUri == other.resourceUri &&
          const ListEquality<String>().equals(visibility, other.visibility);

  @override
  int get hashCode =>
      Object.hash(resourceUri, const ListEquality<String>().hash(visibility));
}

/// SEP-1865 Content Security Policy domain allowlists from `_meta.ui.csp`.
@immutable
final class McpUiCsp {
  /// Creates a CSP configuration.
  McpUiCsp({
    List<String> connectDomains = const <String>[],
    List<String> resourceDomains = const <String>[],
    List<String> frameDomains = const <String>[],
    List<String> baseUriDomains = const <String>[],
  }) : connectDomains = List<String>.unmodifiable(connectDomains),
       resourceDomains = List<String>.unmodifiable(resourceDomains),
       frameDomains = List<String>.unmodifiable(frameDomains),
       baseUriDomains = List<String>.unmodifiable(baseUriDomains);

  /// Empty deny-by-default CSP configuration.
  const McpUiCsp.empty()
    : connectDomains = const <String>[],
      resourceDomains = const <String>[],
      frameDomains = const <String>[],
      baseUriDomains = const <String>[];

  /// Parses CSP domain lists from JSON.
  factory McpUiCsp.fromJson(Map<String, Object?> json) => McpUiCsp(
    connectDomains: AcpJson.strings(json['connectDomains']),
    resourceDomains: AcpJson.strings(json['resourceDomains']),
    frameDomains: AcpJson.strings(json['frameDomains']),
    baseUriDomains: AcpJson.strings(json['baseUriDomains']),
  );

  /// Origins allowed for `connect-src` (`fetch`, `XHR`, `WebSocket`).
  final List<String> connectDomains;

  /// Origins allowed for scripts, styles, images, fonts, and media.
  final List<String> resourceDomains;

  /// Origins allowed for nested iframes (`frame-src`).
  final List<String> frameDomains;

  /// Origins allowed for `<base href>` (`base-uri`).
  final List<String> baseUriDomains;

  /// Whether all allowlists are empty (strict offline/deny-all default).
  bool get isEmpty =>
      connectDomains.isEmpty &&
      resourceDomains.isEmpty &&
      frameDomains.isEmpty &&
      baseUriDomains.isEmpty;

  /// Encodes this CSP configuration to JSON.
  AcpJsonMap toJson() => <String, Object?>{
    if (connectDomains.isNotEmpty) 'connectDomains': connectDomains,
    if (resourceDomains.isNotEmpty) 'resourceDomains': resourceDomains,
    if (frameDomains.isNotEmpty) 'frameDomains': frameDomains,
    if (baseUriDomains.isNotEmpty) 'baseUriDomains': baseUriDomains,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiCsp &&
          const ListEquality<String>().equals(
            connectDomains,
            other.connectDomains,
          ) &&
          const ListEquality<String>().equals(
            resourceDomains,
            other.resourceDomains,
          ) &&
          const ListEquality<String>().equals(
            frameDomains,
            other.frameDomains,
          ) &&
          const ListEquality<String>().equals(
            baseUriDomains,
            other.baseUriDomains,
          );

  @override
  int get hashCode => Object.hash(
    const ListEquality<String>().hash(connectDomains),
    const ListEquality<String>().hash(resourceDomains),
    const ListEquality<String>().hash(frameDomains),
    const ListEquality<String>().hash(baseUriDomains),
  );
}

/// SEP-1865 browser permission requests declared in `_meta.ui.permissions`.
@immutable
final class McpUiPermissions {
  /// Creates a permission declaration.
  const McpUiPermissions({
    this.camera = false,
    this.microphone = false,
    this.geolocation = false,
    this.clipboardWrite = false,
  });

  /// Parses permission declarations from JSON.
  ///
  /// SEP-1865 represents requested permissions as empty objects (`{}`), and
  /// boolean `true` is also accepted defensively.
  factory McpUiPermissions.fromJson(Map<String, Object?> json) =>
      McpUiPermissions(
        camera: _permissionRequested(json['camera']),
        microphone: _permissionRequested(json['microphone']),
        geolocation: _permissionRequested(json['geolocation']),
        clipboardWrite: _permissionRequested(json['clipboardWrite']),
      );

  /// Whether the app requests camera access.
  final bool camera;

  /// Whether the app requests microphone access.
  final bool microphone;

  /// Whether the app requests geolocation access.
  final bool geolocation;

  /// Whether the app requests clipboard write access.
  final bool clipboardWrite;

  /// Whether no permissions are requested.
  bool get isEmpty => !camera && !microphone && !geolocation && !clipboardWrite;

  /// Encodes this permission declaration to JSON.
  AcpJsonMap toJson() => <String, Object?>{
    if (camera) 'camera': const <String, Object?>{},
    if (microphone) 'microphone': const <String, Object?>{},
    if (geolocation) 'geolocation': const <String, Object?>{},
    if (clipboardWrite) 'clipboardWrite': const <String, Object?>{},
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiPermissions &&
          camera == other.camera &&
          microphone == other.microphone &&
          geolocation == other.geolocation &&
          clipboardWrite == other.clipboardWrite;

  @override
  int get hashCode =>
      Object.hash(camera, microphone, geolocation, clipboardWrite);

  static bool _permissionRequested(Object? value) =>
      value == true || value is Map;
}

/// SEP-1865 resource-level UI metadata from `_meta.ui`.
@immutable
final class McpUiResourceMeta {
  /// Creates resource-level UI metadata.
  const McpUiResourceMeta({
    this.csp = const McpUiCsp.empty(),
    this.permissions = const McpUiPermissions(),
    this.domain,
    this.prefersBorder,
  });

  /// Parses resource-level UI metadata from a `_meta.ui` JSON object.
  factory McpUiResourceMeta.fromJson(Map<String, Object?> json) {
    final cspJson = AcpJson.objectField(json, 'csp');
    final permissionsJson = AcpJson.objectField(json, 'permissions');
    final rawDomain = AcpJson.string(json, 'domain')?.trim();
    return McpUiResourceMeta(
      csp: cspJson == null
          ? const McpUiCsp.empty()
          : McpUiCsp.fromJson(cspJson),
      permissions: permissionsJson == null
          ? const McpUiPermissions()
          : McpUiPermissions.fromJson(permissionsJson),
      domain: rawDomain != null && rawDomain.isNotEmpty ? rawDomain : null,
      prefersBorder: AcpJson.boolean(json, 'prefersBorder'),
    );
  }

  /// Extracts [McpUiResourceMeta] from a resource's `_meta` map.
  factory McpUiResourceMeta.fromResourceMetaMap(Map<String, Object?> meta) {
    final uiObject = AcpJson.objectField(meta, 'ui');
    if (uiObject == null) return const McpUiResourceMeta();
    return McpUiResourceMeta.fromJson(uiObject);
  }

  /// CSP domain allowlists requested by the resource.
  final McpUiCsp csp;

  /// Browser permissions requested by the resource.
  final McpUiPermissions permissions;

  /// Optional dedicated sandbox domain requested by the resource.
  final String? domain;

  /// Optional hint indicating whether the host should frame the view with a
  /// visible border.
  final bool? prefersBorder;

  /// Encodes this metadata into its SEP-1865 `_meta.ui` JSON shape.
  AcpJsonMap toJson() => <String, Object?>{
    if (!csp.isEmpty) 'csp': csp.toJson(),
    if (!permissions.isEmpty) 'permissions': permissions.toJson(),
    if (domain != null) 'domain': domain,
    if (prefersBorder != null) 'prefersBorder': prefersBorder,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiResourceMeta &&
          csp == other.csp &&
          permissions == other.permissions &&
          domain == other.domain &&
          prefersBorder == other.prefersBorder;

  @override
  int get hashCode => Object.hash(csp, permissions, domain, prefersBorder);
}

/// SEP-1865 display modes supported between Host and View.
enum McpUiDisplayMode {
  /// Embedded inline within the conversation timeline.
  inline('inline'),

  /// Expanded to fill the viewport or modal sheet.
  fullscreen('fullscreen'),

  /// Floating picture-in-picture surface.
  pip('pip');

  const McpUiDisplayMode(this.wireValue);

  /// Wire string value used in JSON-RPC payloads.
  final String wireValue;

  /// Parses [value] into a [McpUiDisplayMode], or returns `null` if unknown.
  static McpUiDisplayMode? tryParse(String? value) => switch (value) {
    'inline' => McpUiDisplayMode.inline,
    'fullscreen' => McpUiDisplayMode.fullscreen,
    'pip' => McpUiDisplayMode.pip,
    _ => null,
  };
}

/// Safe-area insets reported in [McpUiHostContext].
@immutable
final class McpUiSafeAreaInsets {
  /// Creates safe-area insets in CSS logical pixels.
  const McpUiSafeAreaInsets({
    this.top = 0,
    this.right = 0,
    this.bottom = 0,
    this.left = 0,
  });

  /// Top inset.
  final double top;

  /// Right inset.
  final double right;

  /// Bottom inset.
  final double bottom;

  /// Left inset.
  final double left;

  /// Encodes these insets to JSON.
  AcpJsonMap toJson() => <String, Object?>{
    'top': top,
    'right': right,
    'bottom': bottom,
    'left': left,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiSafeAreaInsets &&
          top == other.top &&
          right == other.right &&
          bottom == other.bottom &&
          left == other.left;

  @override
  int get hashCode => Object.hash(top, right, bottom, left);
}

/// Container viewport bounds reported in [McpUiHostContext].
@immutable
final class McpUiContainerDimensions {
  /// Creates container dimension bounds in CSS logical pixels.
  const McpUiContainerDimensions({
    this.width,
    this.maxWidth,
    this.height,
    this.maxHeight,
  });

  /// Fixed viewport width, when fixed.
  final double? width;

  /// Maximum viewport width, when flexible.
  final double? maxWidth;

  /// Fixed viewport height, when fixed.
  final double? height;

  /// Maximum viewport height, when flexible.
  final double? maxHeight;

  /// Encodes these dimensions to JSON.
  AcpJsonMap toJson() => <String, Object?>{
    if (width != null) 'width': width,
    if (maxWidth != null) 'maxWidth': maxWidth,
    if (height != null) 'height': height,
    if (maxHeight != null) 'maxHeight': maxHeight,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiContainerDimensions &&
          width == other.width &&
          maxWidth == other.maxWidth &&
          height == other.height &&
          maxHeight == other.maxHeight;

  @override
  int get hashCode => Object.hash(width, maxWidth, height, maxHeight);
}

/// Device input capabilities reported in [McpUiHostContext].
@immutable
final class McpUiDeviceCapabilities {
  /// Creates device capabilities.
  const McpUiDeviceCapabilities({this.touch = false, this.hover = false});

  /// Whether the device supports touch input.
  final bool touch;

  /// Whether the device supports pointer hover.
  final bool hover;

  /// Encodes these capabilities to JSON.
  AcpJsonMap toJson() => <String, Object?>{'touch': touch, 'hover': hover};

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiDeviceCapabilities &&
          touch == other.touch &&
          hover == other.hover;

  @override
  int get hashCode => Object.hash(touch, hover);
}

/// SEP-1865 host context delivered in `ui/initialize` responses and
/// `ui/notifications/host-context-changed` notifications.
@immutable
final class McpUiHostContext {
  /// Creates a host context snapshot.
  McpUiHostContext({
    this.theme = 'dark',
    Map<String, String> styleVariables = const <String, String>{},
    this.displayMode = McpUiDisplayMode.inline,
    List<McpUiDisplayMode> availableDisplayModes = const <McpUiDisplayMode>[
      McpUiDisplayMode.inline,
      McpUiDisplayMode.fullscreen,
    ],
    this.containerDimensions,
    this.safeAreaInsets,
    this.locale,
    this.timeZone,
    this.platform = 'mobile',
    this.deviceCapabilities,
    AcpJsonMap? toolInfo,
  }) : styleVariables = Map<String, String>.unmodifiable(styleVariables),
       availableDisplayModes = List<McpUiDisplayMode>.unmodifiable(
         availableDisplayModes,
       ),
       toolInfo = toolInfo == null ? null : AcpJson.immutableObject(toolInfo);

  /// Active theme (`'light'` or `'dark'`).
  final String theme;

  /// CSS custom property tokens exposed under `styles.variables`.
  final Map<String, String> styleVariables;

  /// Current display mode of the MCP App container.
  final McpUiDisplayMode displayMode;

  /// Display modes the host can transition into.
  final List<McpUiDisplayMode> availableDisplayModes;

  /// Current container viewport dimensions, if known.
  final McpUiContainerDimensions? containerDimensions;

  /// Current safe-area insets, if known.
  final McpUiSafeAreaInsets? safeAreaInsets;

  /// BCP-47 locale tag, if known.
  final String? locale;

  /// IANA time-zone identifier, if known.
  final String? timeZone;

  /// Host form factor (`'mobile'`, `'desktop'`, or `'web'`).
  final String platform;

  /// Pointer/touch capabilities of the host device.
  final McpUiDeviceCapabilities? deviceCapabilities;

  /// Optional tool descriptor associated with this view.
  final AcpJsonMap? toolInfo;

  /// Returns a copy with selected fields replaced.
  McpUiHostContext copyWith({
    String? theme,
    Map<String, String>? styleVariables,
    McpUiDisplayMode? displayMode,
    List<McpUiDisplayMode>? availableDisplayModes,
    McpUiContainerDimensions? containerDimensions,
    McpUiSafeAreaInsets? safeAreaInsets,
    String? locale,
    String? timeZone,
    String? platform,
    McpUiDeviceCapabilities? deviceCapabilities,
    AcpJsonMap? toolInfo,
  }) => McpUiHostContext(
    theme: theme ?? this.theme,
    styleVariables: styleVariables ?? this.styleVariables,
    displayMode: displayMode ?? this.displayMode,
    availableDisplayModes: availableDisplayModes ?? this.availableDisplayModes,
    containerDimensions: containerDimensions ?? this.containerDimensions,
    safeAreaInsets: safeAreaInsets ?? this.safeAreaInsets,
    locale: locale ?? this.locale,
    timeZone: timeZone ?? this.timeZone,
    platform: platform ?? this.platform,
    deviceCapabilities: deviceCapabilities ?? this.deviceCapabilities,
    toolInfo: toolInfo ?? this.toolInfo,
  );

  /// Encodes this host context into its SEP-1865 JSON representation.
  AcpJsonMap toJson() => <String, Object?>{
    'theme': theme,
    if (styleVariables.isNotEmpty)
      'styles': <String, Object?>{'variables': styleVariables},
    'displayMode': displayMode.wireValue,
    'availableDisplayModes': [
      for (final mode in availableDisplayModes) mode.wireValue,
    ],
    if (containerDimensions != null)
      'containerDimensions': containerDimensions!.toJson(),
    if (safeAreaInsets != null) 'safeAreaInsets': safeAreaInsets!.toJson(),
    if (locale != null && locale!.isNotEmpty) 'locale': locale,
    if (timeZone != null && timeZone!.isNotEmpty) 'timeZone': timeZone,
    'platform': platform,
    if (deviceCapabilities != null)
      'deviceCapabilities': deviceCapabilities!.toJson(),
    if (toolInfo != null && toolInfo!.isNotEmpty) 'toolInfo': toolInfo,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiHostContext &&
          theme == other.theme &&
          displayMode == other.displayMode &&
          containerDimensions == other.containerDimensions &&
          safeAreaInsets == other.safeAreaInsets &&
          locale == other.locale &&
          timeZone == other.timeZone &&
          platform == other.platform &&
          deviceCapabilities == other.deviceCapabilities &&
          const MapEquality<String, String>().equals(
            styleVariables,
            other.styleVariables,
          ) &&
          const ListEquality<McpUiDisplayMode>().equals(
            availableDisplayModes,
            other.availableDisplayModes,
          ) &&
          const DeepCollectionEquality().equals(toolInfo, other.toolInfo);

  @override
  int get hashCode => Object.hash(
    theme,
    displayMode,
    containerDimensions,
    safeAreaInsets,
    locale,
    timeZone,
    platform,
    deviceCapabilities,
    const MapEquality<String, String>().hash(styleVariables),
    const ListEquality<McpUiDisplayMode>().hash(availableDisplayModes),
    const DeepCollectionEquality().hash(toolInfo),
  );
}

/// Supported content kinds for a parsed [McpUiResourcePayload].
enum McpUiResourceKind {
  /// Declarative native widgets, never an HTML document.
  a2ui,

  /// HTML document (`text/html;profile=mcp-app` or legacy `text/html` on
  /// `ui://`).
  html,

  /// External URL parsed from legacy `text/uri-list` on `ui://`.
  externalUrl,
}

/// Decoded MCP UI resource payload from `resources/read` or an inline
/// `EmbeddedResource`.
@immutable
final class McpUiResourcePayload {
  /// Creates a decoded MCP UI resource payload.
  const McpUiResourcePayload({
    required this.uri,
    required this.mimeType,
    required this.kind,
    this.html,
    this.a2uiJson,
    this.externalUrl,
    this.meta = const McpUiResourceMeta(),
    this.isLegacyUiResource = false,
  }) : assert(
         (kind == McpUiResourceKind.a2ui && a2uiJson != null) ||
             (kind == McpUiResourceKind.html && html != null) ||
             (kind == McpUiResourceKind.externalUrl && externalUrl != null),
       );

  /// Parses an MCP `ReadResourceResult` (`{ contents: [...] }`) into the first
  /// valid [McpUiResourcePayload], or returns `null` when none is supported.
  static McpUiResourcePayload? tryFromReadResult(
    Map<String, Object?> json, {
    int maxBytes = kMcpUiMaxResourceBytes,
  }) {
    final contents = json['contents'];
    if (contents is List) {
      for (final item in contents) {
        final map = AcpJson.object(item);
        if (map == null) continue;
        final payload = tryFromResourceObject(map, maxBytes: maxBytes);
        if (payload != null) return payload;
      }
      return null;
    }
    return tryFromResourceObject(json, maxBytes: maxBytes);
  }

  /// Parses a single MCP resource content object (`{ uri, mimeType, text|blob,
  /// _meta }`), or returns `null` when unsupported or invalid.
  static McpUiResourcePayload? tryFromResourceObject(
    Map<String, Object?> json, {
    int maxBytes = kMcpUiMaxResourceBytes,
  }) {
    final uri = AcpJson.string(json, 'uri')?.trim() ?? '';
    final mimeType = AcpJson.string(json, 'mimeType')?.trim();
    final meta = McpUiResourceMeta.fromResourceMetaMap(AcpJson.meta(json));
    final text = _decodeResourceText(
      text: AcpJson.string(json, 'text'),
      blob: AcpJson.string(json, 'blob'),
      maxBytes: maxBytes,
    );
    if (text == null) return null;
    return _buildPayload(uri: uri, mimeType: mimeType, text: text, meta: meta);
  }

  /// Parses an inline ACP [AcpEmbeddedResource] into a [McpUiResourcePayload],
  /// or returns `null` when it is not a supported MCP UI resource.
  static McpUiResourcePayload? tryFromEmbeddedResource(
    AcpEmbeddedResource resource, {
    int maxBytes = kMcpUiMaxResourceBytes,
  }) {
    final uri = resource.uri.trim();
    final meta = McpUiResourceMeta.fromResourceMetaMap(resource.meta);
    final String? text;
    switch (resource) {
      case AcpTextResource():
        text = _decodeResourceText(text: resource.text, maxBytes: maxBytes);
      case AcpBlobResource():
        text = _decodeResourceText(blob: resource.blob, maxBytes: maxBytes);
      case AcpUnknownResource():
        return null;
    }
    if (text == null) return null;
    return _buildPayload(
      uri: uri,
      mimeType: resource.mimeType?.trim(),
      text: text,
      meta: meta,
    );
  }

  /// Resource URI (typically `ui://...`).
  final String uri;

  /// Normalized MIME type declared by the resource.
  final String mimeType;

  /// Kind of renderable payload.
  final McpUiResourceKind kind;

  /// Raw HTML document when [kind] is [McpUiResourceKind.html].
  final String? html;

  /// JSON message list for a native A2UI view.
  final String? a2uiJson;

  /// Validated `http:`/`https:` URL when [kind] is
  /// [McpUiResourceKind.externalUrl].
  final Uri? externalUrl;

  /// Resource-level SEP-1865 metadata (`csp`, `permissions`, `domain`,
  /// `prefersBorder`).
  final McpUiResourceMeta meta;

  /// Whether this payload came from a legacy `@mcp-ui` MIME type (`text/html`
  /// or `text/uri-list`) rather than SEP-1865 `text/html;profile=mcp-app`.
  final bool isLegacyUiResource;

  /// Approximate retained byte footprint for bounded memory accounting.
  int get approximateBytes =>
      uri.length +
      mimeType.length +
      (html?.length ?? 0) +
      (a2uiJson?.length ?? 0) +
      (externalUrl?.toString().length ?? 0) +
      256;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiResourcePayload &&
          uri == other.uri &&
          mimeType == other.mimeType &&
          kind == other.kind &&
          html == other.html &&
          a2uiJson == other.a2uiJson &&
          externalUrl == other.externalUrl &&
          meta == other.meta &&
          isLegacyUiResource == other.isLegacyUiResource;

  @override
  int get hashCode => Object.hash(
    uri,
    mimeType,
    kind,
    html,
    a2uiJson,
    externalUrl,
    meta,
    isLegacyUiResource,
  );

  static McpUiResourcePayload? _buildPayload({
    required String uri,
    required String? mimeType,
    required String text,
    required McpUiResourceMeta meta,
  }) {
    final normalizedMime = _normalizeMimeType(mimeType);
    final isUiScheme = uri.toLowerCase().startsWith(kMcpUiUriScheme);

    if (uri.startsWith('a2ui:')) {
      if (!isA2uiUri(uri) || normalizedMime.split(';').first != kA2uiMimeType) {
        return null;
      }
      return McpUiResourcePayload(
        uri: uri,
        mimeType: kA2uiMimeType,
        kind: McpUiResourceKind.a2ui,
        a2uiJson: text,
      );
    }
    if (_isSep1865HtmlMimeType(normalizedMime)) {
      if (uri.isEmpty) return null;
      return McpUiResourcePayload(
        uri: uri,
        mimeType: kMcpUiHtmlMimeType,
        kind: McpUiResourceKind.html,
        html: text,
        meta: meta,
      );
    }

    if (!isUiScheme) return null;

    if (normalizedMime == kMcpUiLegacyHtmlMimeType ||
        normalizedMime.startsWith('$kMcpUiLegacyHtmlMimeType;')) {
      return McpUiResourcePayload(
        uri: uri,
        mimeType: kMcpUiLegacyHtmlMimeType,
        kind: McpUiResourceKind.html,
        html: text,
        meta: meta,
        isLegacyUiResource: true,
      );
    }

    if (normalizedMime == kMcpUiUriListMimeType ||
        normalizedMime.startsWith('$kMcpUiUriListMimeType;')) {
      final externalUrl = parseMcpUiUriList(text);
      if (externalUrl == null) return null;
      return McpUiResourcePayload(
        uri: uri,
        mimeType: kMcpUiUriListMimeType,
        kind: McpUiResourceKind.externalUrl,
        externalUrl: externalUrl,
        meta: meta,
        isLegacyUiResource: true,
      );
    }

    return null;
  }

  static String _normalizeMimeType(String? raw) {
    if (raw == null) return '';
    return raw
        .split(';')
        .map((part) => part.trim().toLowerCase())
        .where((part) => part.isNotEmpty)
        .join(';');
  }

  static bool _isSep1865HtmlMimeType(String normalizedMime) {
    if (normalizedMime == kMcpUiHtmlMimeType) return true;
    final parts = normalizedMime.split(';');
    if (parts.isEmpty || parts.first != kMcpUiLegacyHtmlMimeType) return false;
    return parts.skip(1).contains('profile=mcp-app');
  }

  static String? _decodeResourceText({
    required int maxBytes,
    String? text,
    String? blob,
  }) {
    if (text != null) {
      if (utf8.encode(text).length > maxBytes) return null;
      return text;
    }
    if (blob != null) {
      // Base64 expands by ~4/3, so fail fast before allocating decoded bytes.
      final maxEncodedLength = ((maxBytes + 2) ~/ 3) * 4 + 16;
      final normalized = blob.replaceAll(RegExp(r'\s+'), '');
      if (normalized.length > maxEncodedLength) return null;
      try {
        final decoded = base64Decode(normalized);
        if (decoded.length > maxBytes) return null;
        return utf8.decode(decoded, allowMalformed: false);
      } on FormatException {
        return null;
      }
    }
    return null;
  }
}

/// Returns `true` when [resource] is a supported MCP UI embedded resource.
bool isMcpUiEmbeddedResource(AcpEmbeddedResource resource) =>
    McpUiResourcePayload.tryFromEmbeddedResource(resource) != null;

/// Lifecycle phase of a `monkeyssh/mcp_ui/tool_event` notification.
enum McpUiToolEventPhase {
  /// Tool invocation started with arguments.
  input('input'),

  /// Tool invocation completed with a `CallToolResult`.
  result('result'),

  /// Tool invocation failed with an error.
  error('error');

  const McpUiToolEventPhase(this.wireValue);

  /// Wire string value used in JSON-RPC payloads.
  final String wireValue;

  /// Parses [value] into a [McpUiToolEventPhase], or returns `null`.
  static McpUiToolEventPhase? tryParse(String? value) => switch (value) {
    'input' => McpUiToolEventPhase.input,
    'result' => McpUiToolEventPhase.result,
    'error' => McpUiToolEventPhase.error,
    _ => null,
  };
}

/// Bridge notification (`monkeyssh/mcp_ui/tool_event`) reporting an MCP UI
/// tool call observed by the MonkeyMux MCP proxy.
@immutable
final class McpUiToolEvent {
  /// Creates a tool event.
  McpUiToolEvent({
    required this.eventId,
    required this.serverId,
    required this.serverName,
    required this.toolName,
    required this.phase,
    this.sessionId,
    this.resourceUri,
    List<String> visibility = kMcpUiDefaultVisibility,
    AcpJsonMap? arguments,
    AcpJsonMap? result,
    this.error,
    this.timestampMs = 0,
  }) : visibility = List<String>.unmodifiable(visibility),
       arguments = arguments == null
           ? null
           : AcpJson.immutableObject(arguments),
       result = result == null ? null : AcpJson.immutableObject(result);

  /// Parses a `monkeyssh/mcp_ui/tool_event` params map, or returns `null` when
  /// required fields are missing or invalid.
  static McpUiToolEvent? tryFromJson(Map<String, Object?> json) {
    final eventId = AcpJson.identifier(json, 'eventId')?.trim();
    final serverId = AcpJson.identifier(json, 'serverId')?.trim();
    final toolName = AcpJson.string(json, 'toolName')?.trim();
    final phase = McpUiToolEventPhase.tryParse(AcpJson.string(json, 'phase'));
    if (eventId == null ||
        eventId.isEmpty ||
        serverId == null ||
        serverId.isEmpty ||
        toolName == null ||
        toolName.isEmpty ||
        phase == null) {
      return null;
    }
    final rawSessionId = AcpJson.identifier(json, 'sessionId')?.trim();
    final serverName = AcpJson.string(json, 'serverName')?.trim();
    final rawUri = AcpJson.string(json, 'resourceUri')?.trim();
    final hasVisibility = json.containsKey('visibility');
    final visibility = hasVisibility
        ? AcpJson.strings(json['visibility'])
        : kMcpUiDefaultVisibility;
    return McpUiToolEvent(
      eventId: eventId,
      sessionId: rawSessionId != null && rawSessionId.isNotEmpty
          ? rawSessionId
          : null,
      serverId: serverId,
      serverName: (serverName != null && serverName.isNotEmpty)
          ? serverName
          : serverId,
      toolName: toolName,
      phase: phase,
      resourceUri: rawUri != null && rawUri.isNotEmpty ? rawUri : null,
      visibility: visibility,
      arguments: AcpJson.objectField(json, 'arguments'),
      result: AcpJson.objectField(json, 'result'),
      error: AcpJson.string(json, 'error'),
      timestampMs: AcpJson.integer(json, 'timestampMs') ?? 0,
    );
  }

  /// Opaque correlation identifier shared across `input` and `result`/`error`.
  final String eventId;

  /// Originating ACP session identifier reported by the proxy, if known.
  final String? sessionId;

  /// Opaque proxy-assigned MCP server identifier used for `resources/read` and
  /// `tools/call`.
  final String serverId;

  /// Human-readable MCP server name.
  final String serverName;

  /// Name of the invoked MCP tool.
  final String toolName;

  /// Event lifecycle phase.
  final McpUiToolEventPhase phase;

  /// Resource URI from `_meta.ui.resourceUri`, if known.
  final String? resourceUri;

  /// SEP-1865 visibility list for the tool.
  final List<String> visibility;

  /// Tool call input arguments, when available.
  final AcpJsonMap? arguments;

  /// Tool call `CallToolResult` map, when [phase] is
  /// [McpUiToolEventPhase.result].
  final AcpJsonMap? result;

  /// Short safe error string when [phase] is [McpUiToolEventPhase.error].
  final String? error;

  /// Bridge-side Unix timestamp in milliseconds.
  final int timestampMs;

  /// Encodes this event to JSON.
  AcpJsonMap toJson() => <String, Object?>{
    'eventId': eventId,
    if (sessionId != null) 'sessionId': sessionId,
    'serverId': serverId,
    'serverName': serverName,
    'toolName': toolName,
    'phase': phase.wireValue,
    if (resourceUri != null) 'resourceUri': resourceUri,
    'visibility': visibility,
    if (arguments != null) 'arguments': arguments,
    if (result != null) 'result': result,
    if (error != null) 'error': error,
    'timestampMs': timestampMs,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiToolEvent &&
          eventId == other.eventId &&
          sessionId == other.sessionId &&
          serverId == other.serverId &&
          serverName == other.serverName &&
          toolName == other.toolName &&
          phase == other.phase &&
          resourceUri == other.resourceUri &&
          error == other.error &&
          timestampMs == other.timestampMs &&
          const ListEquality<String>().equals(visibility, other.visibility) &&
          const DeepCollectionEquality().equals(arguments, other.arguments) &&
          const DeepCollectionEquality().equals(result, other.result);

  @override
  int get hashCode => Object.hash(
    eventId,
    sessionId,
    serverId,
    serverName,
    toolName,
    phase,
    resourceUri,
    error,
    timestampMs,
    const ListEquality<String>().hash(visibility),
    const DeepCollectionEquality().hash(arguments),
    const DeepCollectionEquality().hash(result),
  );
}

/// Unified descriptor for an MCP App / MCP UI surface attached to a tool call
/// or timeline message.
@immutable
final class McpUiAttachment {
  /// Creates an MCP UI attachment descriptor.
  McpUiAttachment({
    required this.id,
    required this.resourceUri,
    required this.title,
    this.serverId,
    this.serverName,
    this.toolName,
    AcpJsonMap? toolInput,
    AcpJsonMap? toolResult,
    bool? hasProxyToolResult,
    this.inlineResource,
    this.isCancelled = false,
    this.isLegacyUiResource = false,
    List<String> visibility = kMcpUiDefaultVisibility,
    List<String>? audience,
  }) : toolInput = toolInput == null
           ? null
           : AcpJson.immutableObject(toolInput),
       toolResult = toolResult == null
           ? null
           : AcpJson.immutableObject(toolResult),
       hasProxyToolResult =
           hasProxyToolResult ?? (serverId != null && toolResult != null),
       visibility = List<String>.unmodifiable(visibility),
       audience = audience == null || audience.isEmpty
           ? null
           : List<String>.unmodifiable(audience);

  /// Stable identifier for this attachment within the timeline.
  final String id;

  /// Resource URI (`ui://...`).
  final String resourceUri;

  /// Display title shown in preview cards and modal headers.
  final String title;

  /// Opaque MCP server identifier for proxied `resources/read` and
  /// `tools/call`, when backed by the MonkeyMux MCP proxy.
  final String? serverId;

  /// Human-readable MCP server name, if known.
  final String? serverName;

  /// Associated MCP tool name, if known.
  final String? toolName;

  /// Tool input arguments delivered via `ui/notifications/tool-input`.
  final AcpJsonMap? toolInput;

  /// Structured `CallToolResult` delivered via `ui/notifications/tool-result`.
  final AcpJsonMap? toolResult;

  /// Whether [toolResult] originated from the MonkeyMux MCP proxy (preserving
  /// `structuredContent` and app-only `_meta`) rather than a text-only ACP
  /// completion.
  final bool hasProxyToolResult;

  /// Inline decoded resource payload when embedded directly in tool/message
  /// content (no `resources/read` fetch needed).
  final McpUiResourcePayload? inlineResource;

  /// Whether the associated tool call failed or was cancelled.
  final bool isCancelled;

  /// Whether this attachment uses legacy `@mcp-ui` inline resources rather than
  /// SEP-1865 `text/html;profile=mcp-app`.
  final bool isLegacyUiResource;

  /// SEP-1865 visibility flags (`'model'`, `'app'`).
  final List<String> visibility;

  /// Source content block `annotations.audience`, when explicitly specified.
  ///
  /// When non-empty and missing `'user'` (for example `['assistant']`), the
  /// attachment is model-only context and must not render as a user-visible
  /// MCP App card.
  final List<String>? audience;

  /// A native message list, or a template supplied by the originating server.
  bool get isA2ui => isA2uiUri(resourceUri) || resourceUri == 'a2ui:messages';

  /// Whether this attachment can lazy-load its resource via
  /// `monkeyssh/mcp_ui/resources_read`.
  bool get canFetchRemoteResource =>
      serverId != null &&
      serverId!.isNotEmpty &&
      (resourceUri.toLowerCase().startsWith(kMcpUiUriScheme) ||
          isA2uiUri(resourceUri));

  /// Whether the view can invoke MCP tools on its originating server.
  bool get canCallTools => serverId != null && serverId!.isNotEmpty;

  /// Whether the tool is visible to the model.
  bool get isVisibleToModel => visibility.contains('model');

  /// Whether the tool is visible to the app view.
  bool get isVisibleToApp => visibility.contains('app');

  /// Whether this attachment is meant for the user to see.
  bool get isVisibleToUser =>
      audience == null || audience!.isEmpty || audience!.contains('user');

  /// Approximate retained byte footprint for timeline memory accounting.
  int get approximateBytes {
    var total =
        id.length +
        resourceUri.length +
        title.length +
        (serverId?.length ?? 0) +
        (serverName?.length ?? 0) +
        (toolName?.length ?? 0) +
        (inlineResource?.approximateBytes ?? 0) +
        128;
    if (audience != null) {
      for (final entry in audience!) {
        total += entry.length;
      }
    }
    if (toolInput != null) {
      total += _safeJsonByteLength(toolInput!);
    }
    if (toolResult != null) {
      total += _safeJsonByteLength(toolResult!);
    }
    return total;
  }

  /// Returns a copy with selected fields replaced.
  McpUiAttachment copyWith({
    String? id,
    String? resourceUri,
    String? title,
    String? serverId,
    String? serverName,
    String? toolName,
    AcpJsonMap? toolInput,
    AcpJsonMap? toolResult,
    bool? hasProxyToolResult,
    McpUiResourcePayload? inlineResource,
    bool? isCancelled,
    bool? isLegacyUiResource,
    List<String>? visibility,
    List<String>? audience,
  }) => McpUiAttachment(
    id: id ?? this.id,
    resourceUri: resourceUri ?? this.resourceUri,
    title: title ?? this.title,
    serverId: serverId ?? this.serverId,
    serverName: serverName ?? this.serverName,
    toolName: toolName ?? this.toolName,
    toolInput: toolInput ?? this.toolInput,
    toolResult: toolResult ?? this.toolResult,
    hasProxyToolResult: hasProxyToolResult ?? this.hasProxyToolResult,
    inlineResource: inlineResource ?? this.inlineResource,
    isCancelled: isCancelled ?? this.isCancelled,
    isLegacyUiResource: isLegacyUiResource ?? this.isLegacyUiResource,
    visibility: visibility ?? this.visibility,
    audience: audience ?? this.audience,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiAttachment &&
          id == other.id &&
          resourceUri == other.resourceUri &&
          title == other.title &&
          serverId == other.serverId &&
          serverName == other.serverName &&
          toolName == other.toolName &&
          hasProxyToolResult == other.hasProxyToolResult &&
          inlineResource == other.inlineResource &&
          isCancelled == other.isCancelled &&
          isLegacyUiResource == other.isLegacyUiResource &&
          const ListEquality<String>().equals(visibility, other.visibility) &&
          const ListEquality<String>().equals(audience, other.audience) &&
          const DeepCollectionEquality().equals(toolInput, other.toolInput) &&
          const DeepCollectionEquality().equals(toolResult, other.toolResult);

  @override
  int get hashCode => Object.hash(
    id,
    resourceUri,
    title,
    serverId,
    serverName,
    toolName,
    hasProxyToolResult,
    inlineResource,
    isCancelled,
    isLegacyUiResource,
    const ListEquality<String>().hash(visibility),
    const ListEquality<String>().hash(audience),
    const DeepCollectionEquality().hash(toolInput),
    const DeepCollectionEquality().hash(toolResult),
  );
}

/// Per-app bounded model context updated via `ui/update-model-context`.
///
/// Exported blocks carry `AcpAnnotations(audience: ['assistant'])` so the
/// presentation timeline hides them from the user's message bubble while
/// forwarding them to the agent on the next prompt turn.
@immutable
final class McpUiModelContext {
  /// Creates an app model-context snapshot.
  McpUiModelContext({
    required this.appId,
    required List<AcpContentBlock> content,
    required this.updatedAt,
    this.title,
  }) : content = List<AcpContentBlock>.unmodifiable(content);

  /// Identifier of the MCP App instance that produced this context.
  final String appId;

  /// Optional human-readable app title for the composer indicator.
  final String? title;

  /// Context blocks to include on the next prompt turn.
  final List<AcpContentBlock> content;

  /// Timestamp of the latest `ui/update-model-context` update.
  final DateTime updatedAt;

  /// Returns [content] with `audience: ['assistant']` annotations applied so
  /// the agent receives the context without rendering raw context blocks in
  /// the user's visible chat bubble.
  List<AcpContentBlock> toPromptBlocks() => List<AcpContentBlock>.unmodifiable([
    for (final block in content) _withAssistantAudience(block),
  ]);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is McpUiModelContext &&
          appId == other.appId &&
          title == other.title &&
          updatedAt == other.updatedAt &&
          const ListEquality<AcpContentBlock>().equals(content, other.content);

  @override
  int get hashCode => Object.hash(
    appId,
    title,
    updatedAt,
    const ListEquality<AcpContentBlock>().hash(content),
  );
}

/// Extracts a structured MCP `CallToolResult` object from [rawOutput] and/or
/// tool [content] blocks, or returns `null` when no tool result is available.
AcpJsonMap? extractMcpCallToolResult({
  Object? rawOutput,
  List<AcpToolContent> content = const <AcpToolContent>[],
}) {
  final result = _baseToolResult(rawOutput, content);
  if (rawOutput == null || result == null || content.isEmpty) return result;

  // Some adapters return only a text summary in rawOutput and put the
  // actual sequence of renderer messages in ACP content. Different updates
  // can share a URI. Skip only blocks already mirrored by the adapter.
  final native = <AcpJsonMap>[];
  final positions = <(String, String), int>{};
  for (final item in content) {
    if (item is! AcpToolContentBlock) continue;
    final block = item.content;
    if (block is! AcpResourceContent ||
        !isA2uiUri(block.resource.uri) ||
        !_visibleAudience(_extractResourceAudience(block))) {
      continue;
    }
    final payload = McpUiResourcePayload.tryFromEmbeddedResource(
      block.resource,
    );
    if (payload?.a2uiJson case final String text) {
      positions[(payload!.uri, text)] = native.length;
      native.add(block.toJson());
    }
  }
  if (native.isEmpty) return result;
  final rawBlocks = result['content'];
  final merged = <Object?>[];
  var next = 0;
  if (rawBlocks is List) {
    for (final raw in rawBlocks) {
      // A partial mirror may contain the last update but omit its layout.
      // Insert missing predecessors before the matching raw block.
      final block = AcpJson.object(raw);
      final resource = block?['type'] == 'resource'
          ? AcpJson.objectField(block!, 'resource')
          : block;
      if (resource != null &&
          isA2uiUri(AcpJson.string(resource, 'uri') ?? '')) {
        final payload = McpUiResourcePayload.tryFromResourceObject(resource);
        if (payload?.a2uiJson case final String text) {
          final index = positions[(payload!.uri, text)];
          if (index != null && index >= next) {
            merged.addAll(native.getRange(next, index));
            next = index + 1;
          }
        }
      }
      merged.add(raw);
    }
  }
  merged.addAll(native.skip(next));
  return AcpJson.immutableObject({...result, 'content': merged});
}

AcpJsonMap? _baseToolResult(Object? rawOutput, List<AcpToolContent> content) {
  final outputMap = AcpJson.object(rawOutput);
  if (outputMap != null) {
    final hasStructuredShape =
        outputMap.containsKey('resultType') ||
        outputMap.containsKey('content') ||
        outputMap.containsKey('structuredContent') ||
        outputMap.containsKey('isError') ||
        AcpJson.meta(outputMap).containsKey(kA2uiExtensionId);
    if (hasStructuredShape) {
      return AcpJson.immutableObject(<String, Object?>{
        if (outputMap.containsKey('resultType'))
          'resultType': outputMap['resultType'],
        if (outputMap['content'] is List) 'content': outputMap['content'],
        if (outputMap.containsKey('structuredContent'))
          'structuredContent': outputMap['structuredContent'],
        if (outputMap['isError'] is bool) 'isError': outputMap['isError'],
        if (outputMap['_meta'] is Map) '_meta': outputMap['_meta'],
      });
    }
    if (outputMap.isNotEmpty) {
      return AcpJson.immutableObject(<String, Object?>{
        'content': <Object?>[
          <String, Object?>{'type': 'text', 'text': jsonEncode(outputMap)},
        ],
        'structuredContent': outputMap,
      });
    }
  }
  if (rawOutput is List) {
    final blocks = <AcpJsonMap>[];
    for (final item in rawOutput) {
      final map = AcpJson.object(item);
      if (map != null && map['type'] is String) {
        blocks.add(map);
      }
    }
    if (blocks.isNotEmpty) {
      return AcpJson.immutableObject(<String, Object?>{'content': blocks});
    }
  }
  if (rawOutput is String && rawOutput.isNotEmpty) {
    return AcpJson.immutableObject(<String, Object?>{
      'content': <Object?>[
        <String, Object?>{'type': 'text', 'text': rawOutput},
      ],
    });
  }
  final extractedBlocks = <AcpJsonMap>[];
  for (final item in content) {
    if (item is AcpToolContentBlock) {
      extractedBlocks.add(item.content.toJson());
    }
  }
  if (extractedBlocks.isNotEmpty) {
    return AcpJson.immutableObject(<String, Object?>{
      'content': extractedBlocks,
    });
  }
  return null;
}

/// Extracts MCP UI attachments from an ACP tool call's metadata, content
/// blocks, and nested `rawOutput.content`.
List<McpUiAttachment> extractMcpUiAttachmentsFromToolCall({
  required String toolCallId,
  String? title,
  String? name,
  Map<String, Object?> meta = const <String, Object?>{},
  List<AcpToolContent> content = const <AcpToolContent>[],
  Object? rawInput,
  Object? rawOutput,
  bool isCancelled = false,
}) {
  final toolInput = AcpJson.object(rawInput);
  final toolResult = extractMcpCallToolResult(
    rawOutput: rawOutput,
    content: content,
  );
  final toolMeta =
      McpUiToolMeta.tryFromMeta(meta) ?? _tryToolMetaFromRawOutput(rawOutput);
  final visibility = toolMeta?.visibility ?? kMcpUiDefaultVisibility;
  final resolvedTitle = _bestAttachmentTitle(
    title: title,
    toolName: name,
    resourceUri: toolMeta?.resourceUri,
  );

  final inlinePayloads =
      <({McpUiResourcePayload payload, List<String>? audience})>[];
  final seenUriIndices = <String, int>{};

  void addInline(McpUiResourcePayload? payload, List<String>? audience) {
    if (payload == null) return;
    final normalizedAudience = audience == null || audience.isEmpty
        ? null
        : audience;
    final existingIndex = seenUriIndices[payload.uri];
    if (existingIndex == null) {
      seenUriIndices[payload.uri] = inlinePayloads.length;
      inlinePayloads.add((payload: payload, audience: normalizedAudience));
    } else if (payload.kind == McpUiResourceKind.a2ui) {
      // Successive updates may have the same URI but different audiences.
      // Keep the first visible one as the attachment, never a hidden sibling.
      if (!_visibleAudience(inlinePayloads[existingIndex].audience) &&
          _visibleAudience(normalizedAudience)) {
        inlinePayloads[existingIndex] = (
          payload: payload,
          audience: normalizedAudience,
        );
      }
    } else if (inlinePayloads[existingIndex].audience == null &&
        normalizedAudience != null) {
      inlinePayloads[existingIndex] = (
        payload: inlinePayloads[existingIndex].payload,
        audience: normalizedAudience,
      );
    }
  }

  for (final item in content) {
    if (item is AcpToolContentBlock) {
      final block = item.content;
      if (block is AcpResourceContent) {
        addInline(
          McpUiResourcePayload.tryFromEmbeddedResource(block.resource),
          _extractResourceAudience(block),
        );
      }
    }
  }

  for (final extracted in _extractInlineResourcesFromRawOutput(rawOutput)) {
    addInline(extracted.payload, extracted.audience);
  }

  final native = inlinePayloads
      .where(
        (e) =>
            e.payload.kind == McpUiResourceKind.a2ui &&
            _visibleAudience(e.audience),
      )
      .firstOrNull;
  if (native != null || _hasA2uiMessages(toolResult)) {
    return [
      McpUiAttachment(
        id: '$toolCallId:a2ui',
        resourceUri: native?.payload.uri ?? 'a2ui:messages',
        title: resolvedTitle,
        toolName: name,
        toolInput: toolInput,
        toolResult: toolResult,
        inlineResource: native?.payload,
        isCancelled: isCancelled,
        visibility: visibility,
        audience: native?.audience,
      ),
    ];
  }
  final attachments = <McpUiAttachment>[];
  for (var i = 0; i < inlinePayloads.length; i++) {
    final item = inlinePayloads[i];
    final payload = item.payload;
    attachments.add(
      McpUiAttachment(
        id: '$toolCallId:inline:$i',
        resourceUri: payload.uri,
        title: _bestAttachmentTitle(
          title: title,
          toolName: name,
          resourceUri: payload.uri,
        ),
        toolName: name,
        toolInput: toolInput,
        toolResult: toolResult,
        inlineResource: payload,
        isCancelled: isCancelled,
        isLegacyUiResource: payload.isLegacyUiResource,
        visibility: visibility,
        audience: item.audience,
      ),
    );
  }

  final metaUri = toolMeta?.resourceUri;
  if (metaUri != null &&
      metaUri.isNotEmpty &&
      !seenUriIndices.containsKey(metaUri)) {
    attachments.add(
      McpUiAttachment(
        id: '$toolCallId:meta',
        resourceUri: metaUri,
        title: resolvedTitle,
        toolName: name,
        toolInput: toolInput,
        toolResult: toolResult,
        isCancelled: isCancelled,
        visibility: visibility,
      ),
    );
  }

  return List<McpUiAttachment>.unmodifiable(attachments);
}

/// Extracts MCP UI attachments from assistant or message [AcpContentBlock]s.
List<McpUiAttachment> extractMcpUiAttachmentsFromContentBlocks(
  List<AcpContentBlock> blocks, {
  required String ownerId,
  String? title,
}) {
  final attachments = <McpUiAttachment>[];
  final seenUris = <String>{};
  for (var i = 0; i < blocks.length; i++) {
    final block = blocks[i];
    if (block is! AcpResourceContent) continue;
    final payload = McpUiResourcePayload.tryFromEmbeddedResource(
      block.resource,
    );
    if (payload == null || !seenUris.add(payload.uri)) continue;
    attachments.add(
      McpUiAttachment(
        id: '$ownerId:inline:$i',
        resourceUri: payload.uri,
        title: _bestAttachmentTitle(title: title, resourceUri: payload.uri),
        inlineResource: payload,
        isLegacyUiResource: payload.isLegacyUiResource,
        audience: _extractResourceAudience(block),
      ),
    );
  }
  return List<McpUiAttachment>.unmodifiable(attachments);
}

bool _visibleAudience(List<String>? audience) =>
    audience == null || audience.isEmpty || audience.contains('user');

bool _hasA2uiMessages(AcpJsonMap? result) {
  if (result == null) return false;
  final meta = AcpJson.objectField(AcpJson.meta(result), kA2uiExtensionId);
  final uri = meta?['resourceUri'];
  return meta?['messages'] is List && !(uri is List && uri.isEmpty);
}

/// Visible inline updates in wire order. Keep model-only data out of the view.
Iterable<String> a2uiInlineUpdates(AcpJsonMap? result) sync* {
  for (final item in _extractInlineResourcesFromRawOutput(result)) {
    if (!_visibleAudience(item.audience)) continue;
    if (item.payload.a2uiJson case final String text) yield text;
  }
}

/// Builds a [McpUiAttachment] from a [McpUiToolEvent], extracting any inline
/// MCP UI resource carried in [McpUiToolEvent.result].
McpUiAttachment? attachmentFromMcpUiToolEvent(McpUiToolEvent event) {
  final inlineResources = _extractInlineResourcesFromRawOutput(event.result);
  final visible = inlineResources.where((e) => _visibleAudience(e.audience));
  final native = visible
      .where((e) => e.payload.kind == McpUiResourceKind.a2ui)
      .firstOrNull;
  final hasMessages = _hasA2uiMessages(event.result);

  // A message-only view has its own audience. Never borrow an unrelated
  // block's payload or visibility. Retain a sole hidden attachment so the
  // timeline can filter it and suppress its raw resource text as usual.
  final inlineEntry = switch (event.resourceUri) {
    null when native != null || hasMessages => native,
    null => visible.firstOrNull ?? inlineResources.firstOrNull,
    final uri when isA2uiUri(uri) =>
      visible.where((e) => e.payload.uri == uri).firstOrNull,
    _ =>
      visible
          .where((e) => e.payload.kind != McpUiResourceKind.a2ui)
          .firstOrNull,
  };
  final inlineResource = inlineEntry?.payload;
  final resourceUri =
      event.resourceUri ??
      inlineResource?.uri ??
      (hasMessages ? 'a2ui:messages' : null);
  if (resourceUri == null || resourceUri.isEmpty) return null;
  return McpUiAttachment(
    id: event.eventId,
    resourceUri: resourceUri,
    title: _bestAttachmentTitle(
      toolName: event.toolName,
      resourceUri: resourceUri,
    ),
    serverId: event.serverId,
    serverName: event.serverName,
    toolName: event.toolName,
    toolInput: event.arguments,
    toolResult: event.result,
    hasProxyToolResult: event.result != null,
    inlineResource: inlineResource,
    isCancelled:
        event.phase == McpUiToolEventPhase.error ||
        event.result?['isError'] == true,
    isLegacyUiResource:
        inlineResource != null &&
        inlineResource.isLegacyUiResource &&
        event.resourceUri == null,
    visibility: event.visibility,
    audience: event.resourceUri == null ? inlineEntry?.audience : null,
  );
}

McpUiToolMeta? _tryToolMetaFromRawOutput(Object? rawOutput) {
  final map = AcpJson.object(rawOutput);
  if (map == null) return null;
  return McpUiToolMeta.tryFromMeta(AcpJson.meta(map));
}

List<String>? _extractBlockAudience(Map<String, Object?> map) {
  final annotations = AcpJson.objectField(map, 'annotations');
  if (annotations == null || !annotations.containsKey('audience')) return null;
  final audience = AcpJson.strings(annotations['audience']);
  return audience.isEmpty ? null : audience;
}

// Both the outer block and the embedded resource can restrict display.
// An empty list means unrestricted in ACP, so retain a denying audience
// rather than intersecting disjoint lists and inadvertently granting access.
List<String>? _resourceAudience(List<String>? outer, List<String>? inner) {
  if (!_visibleAudience(outer)) return outer;
  if (!_visibleAudience(inner)) return inner;
  return outer != null && outer.isNotEmpty ? outer : inner;
}

List<String>? _extractResourceAudience(AcpResourceContent block) =>
    _resourceAudience(
      block.annotations?.audience,
      _extractBlockAudience(block.resource.extensions),
    );

List<({McpUiResourcePayload payload, List<String>? audience})>
_extractInlineResourcesFromRawOutput(Object? rawOutput) {
  final results = <({McpUiResourcePayload payload, List<String>? audience})>[];
  void inspectList(List<Object?> items) {
    for (final item in items) {
      final map = AcpJson.object(item);
      if (map == null) continue;
      if (AcpJson.string(map, 'type') == 'resource') {
        final resourceMap = AcpJson.objectField(map, 'resource');
        if (resourceMap != null) {
          final payload = McpUiResourcePayload.tryFromResourceObject(
            resourceMap,
          );
          if (payload != null) {
            results.add((
              payload: payload,
              audience: _resourceAudience(
                _extractBlockAudience(map),
                _extractBlockAudience(resourceMap),
              ),
            ));
          }
        }
      } else if (map.containsKey('uri') &&
          (map.containsKey('text') || map.containsKey('blob'))) {
        final payload = McpUiResourcePayload.tryFromResourceObject(map);
        if (payload != null) {
          results.add((payload: payload, audience: _extractBlockAudience(map)));
        }
      }
    }
  }

  if (rawOutput is List) {
    inspectList(rawOutput);
  } else {
    final map = AcpJson.object(rawOutput);
    if (map != null) {
      final content = map['content'];
      if (content is List) {
        inspectList(content);
      } else if (AcpJson.string(map, 'type') == 'resource') {
        inspectList([map]);
      }
    }
  }
  return results;
}

String _bestAttachmentTitle({
  String? title,
  String? toolName,
  String? resourceUri,
}) {
  final trimmedTitle = title?.trim();
  if (trimmedTitle != null && trimmedTitle.isNotEmpty) return trimmedTitle;
  final trimmedTool = toolName?.trim();
  if (trimmedTool != null && trimmedTool.isNotEmpty) return trimmedTool;
  final trimmedUri = resourceUri?.trim();
  if (trimmedUri != null && trimmedUri.isNotEmpty) {
    final parsed = Uri.tryParse(trimmedUri);
    if (parsed != null && parsed.host.isNotEmpty) {
      return parsed.host;
    }
    return trimmedUri;
  }
  return 'Interactive app';
}

AcpContentBlock _withAssistantAudience(AcpContentBlock block) {
  final existing = block.annotations;
  final annotations = AcpAnnotations(
    audience: const <String>['assistant'],
    lastModified: existing?.lastModified,
    priority: existing?.priority,
    meta: existing?.meta ?? const <String, Object?>{},
    extensions: existing?.extensions ?? const <String, Object?>{},
  );
  return switch (block) {
    AcpTextContent() => AcpTextContent(
      block.text,
      annotations: annotations,
      meta: block.meta,
      extensions: block.extensions,
    ),
    AcpImageContent() => AcpImageContent(
      data: block.data,
      mimeType: block.mimeType,
      uri: block.uri,
      annotations: annotations,
      meta: block.meta,
      extensions: block.extensions,
    ),
    AcpAudioContent() => AcpAudioContent(
      data: block.data,
      mimeType: block.mimeType,
      annotations: annotations,
      meta: block.meta,
      extensions: block.extensions,
    ),
    AcpResourceContent() => AcpResourceContent(
      resource: block.resource,
      annotations: annotations,
      meta: block.meta,
      extensions: block.extensions,
    ),
    AcpResourceLinkContent() => AcpResourceLinkContent(
      name: block.name,
      uri: block.uri,
      title: block.title,
      description: block.description,
      mimeType: block.mimeType,
      size: block.size,
      annotations: annotations,
      meta: block.meta,
      extensions: block.extensions,
    ),
    AcpUnknownContent() => AcpUnknownContent(
      type: block.type,
      raw: block.raw,
      annotations: annotations,
      meta: block.meta,
      extensions: block.extensions,
    ),
  };
}

int _safeJsonByteLength(Object value) {
  try {
    return utf8.encode(jsonEncode(value)).length;
  } on Object {
    return 256;
  }
}
