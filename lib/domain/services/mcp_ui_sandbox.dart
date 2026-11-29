import 'dart:convert';

import '../models/mcp_ui.dart';

/// Name of the single `JavaScriptChannel` registered on the MCP App host shell.
const String kMcpUiJsChannelName = 'MonkeySshMcpUi';

/// Name of the host-to-guest delivery function exposed on the host shell
/// `window`.
const String kMcpUiHostDeliverFunction = '__monkeySshMcpHostDeliver';

/// Maximum serialized UTF-8/UTF-16 character length accepted from a guest view
/// in a single `postMessage` bridge call.
const int kMcpUiMaxBridgeMessageChars = 2 * 1024 * 1024;

final RegExp _dnsLabelPattern = RegExp(
  r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
);
final RegExp _ipv4LiteralPattern = RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}$');
// HTML5 ASCII whitespace (WHATWG §13.2.5): TAB, LF, FF, CR, SPACE only.
// Do not use `\s` as a separator because Dart's `\s` matches non-ASCII
// whitespace (such as U+00A0 NBSP or U+000B VT), which HTML5 tokenizers treat
// as ordinary tag-name/attribute characters rather than attribute separators.
const String _htmlAsciiSpace = r'[ \t\n\f\r]';
final RegExp _leadingBomAndSpacePattern = RegExp('^\\uFEFF?$_htmlAsciiSpace*');
final RegExp _leadingSpacePattern = RegExp('$_htmlAsciiSpace*');
// Valid HTML5 start-tag attribute list: each attribute must be separated by
// ASCII whitespace, with double-quoted, single-quoted, or strictly unquoted
// values (forbidding any whitespace, quotes, `=`, `<`, `>`, and backticks
// inside unquoted values) so malformed attributes like
// `<head x=a"><script ...>` or `<head\u00A0x="><script ...>` fail closed and
// never push CSP injection past executable markup.
const String _htmlTagAttributePattern =
    r'''(?:[ \t\n\f\r]+[^\s"'<>/=]+(?:[ \t\n\f\r]*=[ \t\n\f\r]*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*[ \t\n\f\r]*/?>''';
final RegExp _headOpenTagPattern = RegExp(
  '<head$_htmlTagAttributePattern',
  caseSensitive: false,
);
final RegExp _htmlOpenTagPattern = RegExp(
  '<html$_htmlTagAttributePattern',
  caseSensitive: false,
);
final RegExp _doctypePattern = RegExp(
  r'''<!doctype(?:[ \t\n\f\r]+(?:"[^>"]*"|'[^>']*'|[^\s>"']+))*[ \t\n\f\r]*>''',
  caseSensitive: false,
);

/// Validates and normalizes a single SEP-1865 CSP domain entry.
///
/// Only valid `https:` origins and wildcard-subdomain `https:` host patterns
/// (such as `https://api.example.com`, `https://cdn.example.com:8443`,
/// `https://*.example.com`, or bare `api.example.com`) are accepted.
///
/// Returns `null` for:
/// - disallowed schemes (`http:`, `javascript:`, `file:`, `data:`, `blob:`,
///   `ws:`, `wss:`, etc.),
/// - bare wildcards (`*`, `*.com`, `https://*`),
/// - whitespace, semicolons, quotes, angle brackets, or control characters
///   (CSP directive injection),
/// - userinfo, query strings, fragments, paths, or loopback/IP literals.
String? sanitizeMcpUiCspDomain(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 255) return null;
  for (var i = 0; i < trimmed.length; i++) {
    final code = trimmed.codeUnitAt(i);
    if (code <= 0x20 ||
        code == 0x7F ||
        code == 0x3B || // ;
        code == 0x2C || // ,
        code == 0x22 || // "
        code == 0x27 || // '
        code == 0x3C || // <
        code == 0x3E || // >
        code == 0x5C) {
      // \
      return null;
    }
  }

  String authority;
  final schemeIndex = trimmed.indexOf('://');
  if (schemeIndex >= 0) {
    final scheme = trimmed.substring(0, schemeIndex).toLowerCase();
    if (scheme != 'https') return null;
    authority = trimmed.substring(schemeIndex + 3);
  } else {
    // Reject explicit schemes without `//` (e.g. `javascript:`, `data:`,
    // `file:`, `blob:`, `http:`) while still permitting `host:port`.
    final colonIndex = trimmed.indexOf(':');
    if (colonIndex >= 0) {
      final afterColon = trimmed.substring(colonIndex + 1);
      final portPart = afterColon.endsWith('/')
          ? afterColon.substring(0, afterColon.length - 1)
          : afterColon;
      if (int.tryParse(portPart) == null) return null;
    }
    authority = trimmed;
  }

  // Strip a single optional trailing slash, but reject paths, queries,
  // fragments, and userinfo.
  if (authority.endsWith('/')) {
    authority = authority.substring(0, authority.length - 1);
  }
  if (authority.isEmpty ||
      authority.contains('/') ||
      authority.contains('?') ||
      authority.contains('#') ||
      authority.contains('@') ||
      authority.contains('[') ||
      authority.contains(']')) {
    return null;
  }

  var hostPart = authority;
  int? port;
  final colonIndex = authority.lastIndexOf(':');
  if (colonIndex >= 0) {
    hostPart = authority.substring(0, colonIndex);
    final portText = authority.substring(colonIndex + 1);
    port = int.tryParse(portText);
    if (port == null || port < 1 || port > 65535) return null;
    if (hostPart.contains(':')) return null;
  }

  final lowerHost = hostPart.toLowerCase();
  final isWildcard = lowerHost.startsWith('*.');
  final bareHost = isWildcard ? lowerHost.substring(2) : lowerHost;
  if (bareHost.isEmpty || bareHost.contains('*')) return null;

  // Reject localhost and numeric IP literals so untrusted views cannot target
  // loopback or LAN services through CSP allowlists.
  if (bareHost == 'localhost' ||
      bareHost.endsWith('.localhost') ||
      _ipv4LiteralPattern.hasMatch(bareHost)) {
    return null;
  }

  final labels = bareHost.split('.');
  // Require at least two labels (e.g. example.com) so `*` and `*.com` are
  // never admitted.
  if (labels.length < 2) return null;
  for (final label in labels) {
    if (!_dnsLabelPattern.hasMatch(label)) return null;
  }
  // Reject all-numeric TLDs.
  if (RegExp(r'^\d+$').hasMatch(labels.last)) return null;

  final normalizedHost = isWildcard ? '*.$bareHost' : bareHost;
  final portSuffix = (port == null || port == 443) ? '' : ':$port';
  return 'https://$normalizedHost$portSuffix';
}

/// Sanitizes and deduplicates a list of CSP domain entries, preserving order.
List<String> sanitizeMcpUiCspDomains(Iterable<String> domains) {
  final sanitized = <String>[];
  final seen = <String>{};
  for (final entry in domains) {
    final clean = sanitizeMcpUiCspDomain(entry);
    if (clean != null && seen.add(clean)) {
      sanitized.add(clean);
    }
  }
  return List<String>.unmodifiable(sanitized);
}

/// Builds a strict deny-by-default Content Security Policy header value for an
/// untrusted MCP App guest document from [csp].
///
/// Empty/missing domain lists default to `'none'` for `connect-src`,
/// `frame-src`, and `base-uri`. `form-action` and `object-src` are always
/// `'none'`.
String buildMcpUiCspHeader(McpUiCsp csp) {
  final connectDomains = sanitizeMcpUiCspDomains(csp.connectDomains);
  final resourceDomains = sanitizeMcpUiCspDomains(csp.resourceDomains);
  final frameDomains = sanitizeMcpUiCspDomains(csp.frameDomains);
  final baseUriDomains = sanitizeMcpUiCspDomains(csp.baseUriDomains);

  final resourceSuffix = resourceDomains.isEmpty
      ? ''
      : ' ${resourceDomains.join(' ')}';
  final connectValue = connectDomains.isEmpty
      ? "'none'"
      : connectDomains.join(' ');
  final frameValue = frameDomains.isEmpty ? "'none'" : frameDomains.join(' ');
  final baseUriValue = baseUriDomains.isEmpty
      ? "'none'"
      : baseUriDomains.join(' ');

  return <String>[
    "default-src 'none'",
    "script-src 'unsafe-inline' 'unsafe-eval'$resourceSuffix",
    "style-src 'unsafe-inline'$resourceSuffix",
    'img-src data: blob:$resourceSuffix',
    'font-src data:$resourceSuffix',
    'media-src data: blob:$resourceSuffix',
    'connect-src $connectValue',
    'frame-src $frameValue',
    'base-uri $baseUriValue',
    "form-action 'none'",
    "object-src 'none'",
  ].join('; ');
}

/// Injects a `<meta http-equiv="Content-Security-Policy" ...>` tag into
/// [guestHtml] anchored strictly at document start so guest comments or
/// pre-`<head>` tags cannot bypass CSP injection.
String injectMcpUiCspIntoHtml(String guestHtml, McpUiCsp csp) {
  final policy = buildMcpUiCspHeader(csp);
  final metaTag =
      '<meta http-equiv="Content-Security-Policy" content="${_escapeHtmlAttribute(policy)}">';

  // Only walk an optional anchored document-start prefix (BOM/whitespace,
  // <!doctype ...>, <html ...>, <head ...>). Never scan past HTML comments
  // (`<!--`) or executable tags such as `<script>`.
  var cursor = _leadingBomAndSpacePattern.matchAsPrefix(guestHtml)?.end ?? 0;
  var insertAt = cursor;
  var matchedDocumentWrapper = false;

  final doctypeMatch = _doctypePattern.matchAsPrefix(guestHtml, cursor);
  if (doctypeMatch != null) {
    matchedDocumentWrapper = true;
    insertAt = doctypeMatch.end;
    cursor =
        _leadingSpacePattern.matchAsPrefix(guestHtml, insertAt)?.end ??
        insertAt;
  }

  final htmlMatch = _htmlOpenTagPattern.matchAsPrefix(guestHtml, cursor);
  if (htmlMatch != null) {
    matchedDocumentWrapper = true;
    insertAt = htmlMatch.end;
    cursor =
        _leadingSpacePattern.matchAsPrefix(guestHtml, insertAt)?.end ??
        insertAt;
  }

  final headMatch = _headOpenTagPattern.matchAsPrefix(guestHtml, cursor);
  if (headMatch != null) {
    return '${guestHtml.substring(0, headMatch.end)}$metaTag${guestHtml.substring(headMatch.end)}';
  }

  final injected = matchedDocumentWrapper ? '<head>$metaTag</head>' : metaTag;
  return '${guestHtml.substring(0, insertAt)}$injected${guestHtml.substring(insertAt)}';
}

/// Builds the outer host-shell Content Security Policy header value derived
/// from the sanitized guest [csp] policy.
///
/// Because `<iframe srcdoc="...">` inherits its parent document's CSP and can
/// only further restrict (never relax) inherited directives, the host shell
/// derives its `connect-src`, `img-src`, and `base-uri` directives from the
/// sanitized guest [csp] while keeping `object-src 'none'`,
/// `form-action 'none'`, and the opaque-origin iframe sandbox intact.
String buildMcpUiHostShellCspHeader(McpUiCsp csp) {
  final connectDomains = sanitizeMcpUiCspDomains(csp.connectDomains);
  final resourceDomains = sanitizeMcpUiCspDomains(csp.resourceDomains);
  final baseUriDomains = sanitizeMcpUiCspDomains(csp.baseUriDomains);

  final resourceSuffix = resourceDomains.isEmpty
      ? ''
      : ' ${resourceDomains.join(' ')}';
  final connectValue = connectDomains.isEmpty
      ? "'none'"
      : connectDomains.join(' ');
  final baseUriValue = baseUriDomains.isEmpty
      ? "'none'"
      : baseUriDomains.join(' ');

  return <String>[
    'connect-src $connectValue',
    'img-src data: blob:$resourceSuffix',
    "object-src 'none'",
    'base-uri $baseUriValue',
    "form-action 'none'",
  ].join('; ');
}

/// Builds the outer sandboxed host-shell HTML document that mounts [guestHtml]
/// inside an opaque-origin `<iframe sandbox="allow-scripts allow-forms"
/// referrerpolicy="no-referrer" srcdoc="...">`.
///
/// The iframe intentionally omits `allow-same-origin`, `allow-top-navigation`,
/// and `allow-popups` so guest code cannot reach host globals,
/// [kMcpUiJsChannelName], cookies, or `localStorage`, and communicates solely
/// through validated `window.postMessage` JSON-RPC 2.0 envelopes.
String buildMcpUiHostShellHtml({
  required String guestHtml,
  McpUiCsp csp = const McpUiCsp.empty(),
  bool isDarkTheme = true,
}) {
  final securedGuest = injectMcpUiCspIntoHtml(guestHtml, csp);
  final escapedSrcdoc = _escapeHtmlAttribute(securedGuest);
  final hostCsp = _escapeHtmlAttribute(buildMcpUiHostShellCspHeader(csp));
  final colorScheme = isDarkTheme ? 'dark' : 'light';

  return '''
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="$hostCsp">
<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0">
<meta name="referrer" content="no-referrer">
<style>
html, body {
  margin: 0;
  padding: 0;
  width: 100%;
  height: 100%;
  overflow: hidden;
  background: transparent;
  color-scheme: $colorScheme;
}
#mcp-app-frame {
  display: block;
  width: 100%;
  height: 100%;
  border: 0;
  background: transparent;
}
</style>
</head>
<body>
<iframe id="mcp-app-frame" sandbox="allow-scripts allow-forms" referrerpolicy="no-referrer" srcdoc="$escapedSrcdoc"></iframe>
<script>
(function() {
  'use strict';
  var frame = document.getElementById('mcp-app-frame');
  var pendingToGuest = [];
  var frameLoaded = false;

  function deliverRaw(jsonText) {
    if (!frame || !frame.contentWindow) return;
    var parsed;
    try {
      parsed = JSON.parse(jsonText);
    } catch (_) {
      return;
    }
    try {
      frame.contentWindow.postMessage(parsed, '*');
    } catch (_) {}
  }

  function markFrameReady() {
    if (frameLoaded) return;
    frameLoaded = true;
    while (pendingToGuest.length > 0) {
      deliverRaw(pendingToGuest.shift());
    }
  }

  frame.addEventListener('load', markFrameReady);

  window.$kMcpUiHostDeliverFunction = function(jsonText) {
    if (typeof jsonText !== 'string') return;
    if (!frameLoaded || !frame || !frame.contentWindow) {
      if (pendingToGuest.length < 256) {
        pendingToGuest.push(jsonText);
      }
      return;
    }
    deliverRaw(jsonText);
  };

  window.addEventListener('message', function(event) {
    if (!frame || event.source !== frame.contentWindow) return;
    var data = event.data;
    if (!data || typeof data !== 'object') return;
    markFrameReady();
    var serialized;
    try {
      serialized = JSON.stringify(data);
    } catch (_) {
      return;
    }
    if (typeof serialized !== 'string' || serialized.length > $kMcpUiMaxBridgeMessageChars) {
      return;
    }
    var channel = window.$kMcpUiJsChannelName;
    if (channel && typeof channel.postMessage === 'function') {
      channel.postMessage(serialized);
    }
  });
})();
</script>
</body>
</html>''';
}

/// Builds the JavaScript statement that delivers [message] from the Flutter
/// host to the mounted guest iframe via [kMcpUiHostDeliverFunction].
///
/// The JSON payload is double-encoded as a JS string literal with U+2028 and
/// U+2029 escaped so `WebViewController.runJavaScript` cannot suffer quote or
/// line-terminator breakout.
String buildMcpUiHostDeliverJavaScript(Map<String, Object?> message) {
  final payloadJson = jsonEncode(message);
  final jsStringLiteral = jsonEncode(payloadJson)
      .replaceAll('\u2028', r'\u2028')
      .replaceAll('\u2029', r'\u2029')
      .replaceAll('</', r'<\/');
  return 'window.$kMcpUiHostDeliverFunction($jsStringLiteral);';
}

/// Returns a validated `http:` or `https:` [Uri] for external links
/// (`ui/open-link` and `text/uri-list`), or `null` if the URL is disallowed.
Uri? sanitizeMcpUiExternalUrl(String raw) => validateMcpUiExternalUrl(raw);

/// Returns whether a top-level WebView navigation to [url] should be allowed.
///
/// Only the initial in-memory shell documents (`about:blank`, `about:srcdoc`,
/// or the exact [initialBaseUrl] passed to `loadHtmlString`) are allowed. All
/// other top-level navigations are blocked so guest content cannot navigate
/// the host WebView.
bool isAllowedMcpUiTopLevelNavigation(String url, {String? initialBaseUrl}) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return false;
  final lower = trimmed.toLowerCase();
  if (lower == 'about:blank' || lower == 'about:srcdoc') return true;
  if (initialBaseUrl != null &&
      initialBaseUrl.isNotEmpty &&
      trimmed == initialBaseUrl) {
    return true;
  }
  return false;
}

/// Returns whether a subframe (iframe) WebView navigation to [url] should be
/// allowed under [csp].
///
/// Only `about:blank`, `about:srcdoc`, and `https:` URLs whose host and port
/// match an allowlisted origin in `sanitizeMcpUiCspDomains(csp.frameDomains)`
/// (supporting exact host/port matches and `*.domain` subdomain wildcards) are
/// permitted. All other URLs (`http:`, non-allowlisted `https:`, IP literals,
/// `localhost`, `data:`, `javascript:`, `file:`, etc.) are blocked so an
/// untrusted `srcdoc` iframe cannot self-navigate out of its CSP sandbox.
bool isAllowedMcpUiSubframeNavigation(String url, McpUiCsp csp) {
  if (url.isEmpty || url.length > 4096) return false;
  for (var i = 0; i < url.length; i++) {
    final code = url.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F) return false;
  }
  final trimmed = url.trim();
  if (trimmed.isEmpty) return false;
  if (trimmed.contains(' ')) return false;
  final lower = trimmed.toLowerCase();
  if (lower == 'about:blank' || lower == 'about:srcdoc') return true;

  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      !uri.hasAuthority ||
      uri.userInfo.isNotEmpty ||
      uri.host.isEmpty) {
    return false;
  }

  final targetHost = uri.host.toLowerCase();
  if (targetHost == 'localhost' ||
      targetHost.endsWith('.localhost') ||
      targetHost.contains(':') ||
      _ipv4LiteralPattern.hasMatch(targetHost)) {
    return false;
  }
  final targetLabels = targetHost.split('.');
  if (targetLabels.length < 2) return false;
  for (final label in targetLabels) {
    if (!_dnsLabelPattern.hasMatch(label)) return false;
  }
  if (RegExp(r'^\d+$').hasMatch(targetLabels.last)) return false;

  final targetPort = uri.hasPort ? uri.port : 443;
  final allowedDomains = sanitizeMcpUiCspDomains(csp.frameDomains);
  if (allowedDomains.isEmpty) return false;

  for (final allowed in allowedDomains) {
    // Sanitized entries always have the canonical form `https://<host>[:port]`.
    final authority = allowed.substring('https://'.length);
    var allowedHost = authority;
    var allowedPort = 443;
    final colonIndex = authority.lastIndexOf(':');
    if (colonIndex >= 0) {
      allowedHost = authority.substring(0, colonIndex);
      allowedPort = int.parse(authority.substring(colonIndex + 1));
    }
    if (targetPort != allowedPort) continue;
    if (allowedHost.startsWith('*.')) {
      final suffix = allowedHost.substring(1); // `.example.com`
      if (targetHost.endsWith(suffix) && targetHost.length > suffix.length) {
        return true;
      }
    } else if (targetHost == allowedHost) {
      return true;
    }
  }
  return false;
}

String _escapeHtmlAttribute(String input) => input
    .replaceAll('&', '&amp;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');
