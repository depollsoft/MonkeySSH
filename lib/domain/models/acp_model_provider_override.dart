import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_mcp_server.dart';

/// Maximum headers on one saved model provider setting.
const kAcpModelProviderMaxHeaders = 32;

/// Maximum saved model provider settings for one agent on one host.
const kAcpModelProviderMaxOverrides = 16;

/// A model provider setting the user saved for one agent on one host.
///
/// Agents keep `providers/set` configuration only for the life of their
/// process, so MonkeySSH saves it and sends it again to each new agent
/// process before the first session starts. Header values are usually
/// credentials: they are encrypted at rest and never logged.
@immutable
final class AcpModelProviderOverride {
  /// Routes [providerId] through [baseUrl] with [apiType] and [headers].
  const AcpModelProviderOverride.route({
    required this.providerId,
    required this.apiType,
    required this.baseUrl,
    this.headers = const <AcpMcpNameValue>[],
    this.hasUnreadableSecrets = false,
  }) : disabled = false;

  /// Turns [providerId] off.
  const AcpModelProviderOverride.disabled(this.providerId)
    : disabled = true,
      apiType = '',
      baseUrl = '',
      headers = const <AcpMcpNameValue>[],
      hasUnreadableSecrets = false;

  /// Provider id from `providers/list`.
  final String providerId;

  /// Whether the provider is turned off instead of routed.
  final bool disabled;

  /// API protocol, for example `anthropic` or `openai`.
  final String apiType;

  /// Base URL requests go to.
  final String baseUrl;

  /// Request headers. Values are secrets.
  final List<AcpMcpNameValue> headers;

  /// Whether a saved header value could not be decrypted on this device.
  /// Such a setting is not sent until the user enters the values again.
  final bool hasUnreadableSecrets;

  /// Headers as the `providers/set` map. A repeated name keeps its last value.
  Map<String, String> get headerMap => <String, String>{
    for (final header in headers) header.name: header.value,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpModelProviderOverride &&
          providerId == other.providerId &&
          disabled == other.disabled &&
          apiType == other.apiType &&
          baseUrl == other.baseUrl &&
          hasUnreadableSecrets == other.hasUnreadableSecrets &&
          const ListEquality<AcpMcpNameValue>().equals(headers, other.headers);

  @override
  int get hashCode => Object.hash(
    providerId,
    disabled,
    apiType,
    baseUrl,
    hasUnreadableSecrets,
    const ListEquality<AcpMcpNameValue>().hash(headers),
  );

  // Never include the URL or header values.
  @override
  String toString() =>
      'AcpModelProviderOverride(disabled: $disabled, '
      'headers: ${headers.length})';
}

/// Validation for model provider settings. Each method returns a short
/// user-facing error, or `null` when the value is valid.
abstract final class AcpModelProviderValidation {
  /// Validates a provider base URL.
  ///
  /// The agent sends prompts, code, and the header values (usually an API
  /// key) to this URL, so it must use https. Plain http is allowed only for
  /// addresses that stay on the agent's host or its private network:
  /// `localhost`, loopback, private, link-local, and shared (CGNAT, used by
  /// Tailscale) IP ranges, and `.local`, `.internal`, and `.home.arpa`
  /// names. That covers a local model server or an SSH tunnel to a gateway.
  /// Credentials belong in a header, not in the URL, where they would be
  /// stored in plain text and shown on screen.
  static String? baseUrl(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return 'Enter the base URL.';
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty) {
      return 'Enter an https:// URL.';
    }
    if (uri.userInfo.isNotEmpty) {
      return 'Put credentials in a header, not the URL.';
    }
    if (uri.scheme == 'http' && !isPrivateHost(uri.host)) {
      return 'Use https://. http:// only works for localhost or a private '
          'network address.';
    }
    return null;
  }

  /// Whether [host] names the agent's own machine or a private network.
  static bool isPrivateHost(String host) {
    final lower = host.toLowerCase();
    if (lower == 'localhost' ||
        lower.endsWith('.localhost') ||
        lower.endsWith('.local') ||
        lower.endsWith('.internal') ||
        lower.endsWith('.home.arpa')) {
      return true;
    }
    final literal = lower.startsWith('[') && lower.endsWith(']')
        ? lower.substring(1, lower.length - 1)
        : lower;
    final ipv4 = _tryParse(Uri.parseIPv4Address, literal);
    if (ipv4 != null) {
      return ipv4[0] == 127 ||
          ipv4[0] == 10 ||
          (ipv4[0] == 172 && ipv4[1] >= 16 && ipv4[1] <= 31) ||
          (ipv4[0] == 192 && ipv4[1] == 168) ||
          (ipv4[0] == 169 && ipv4[1] == 254) ||
          (ipv4[0] == 100 && ipv4[1] >= 64 && ipv4[1] <= 127);
    }
    final ipv6 = _tryParse(Uri.parseIPv6Address, literal);
    if (ipv6 == null) return false;
    final loopback = ipv6.take(15).every((byte) => byte == 0) && ipv6[15] == 1;
    return loopback ||
        // Unique local fc00::/7 and link-local fe80::/10.
        (ipv6[0] & 0xfe) == 0xfc ||
        (ipv6[0] == 0xfe && (ipv6[1] & 0xc0) == 0x80);
  }

  static List<int>? _tryParse(
    List<int> Function(String host) parse,
    String host,
  ) {
    try {
      return parse(host);
    } on FormatException {
      return null;
    }
  }

  /// Validates an API type against the provider's supported list. An empty
  /// list means the agent did not say, so any non-empty value is allowed.
  static String? apiType(String value, List<String> supported) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return 'Choose an API type.';
    if (supported.isNotEmpty && !supported.contains(trimmed)) {
      return 'This provider does not support that API type.';
    }
    return null;
  }

  /// Validates a complete routed setting.
  static String? override(
    AcpModelProviderOverride value, {
    List<String> supported = const <String>[],
  }) {
    if (value.providerId.isEmpty) return 'Missing provider.';
    if (value.disabled) return null;
    final error = apiType(value.apiType, supported) ?? baseUrl(value.baseUrl);
    if (error != null) return error;
    if (value.headers.length > kAcpModelProviderMaxHeaders) {
      return 'Too many headers.';
    }
    final names = <String>{};
    for (final header in value.headers) {
      final headerError =
          AcpMcpServerValidation.headerName(header.name) ??
          AcpMcpServerValidation.secretValue(header.value, header: true);
      if (headerError != null) return headerError;
      if (!names.add(header.name.trim().toLowerCase())) {
        return 'Each header name can appear once.';
      }
    }
    return null;
  }
}
