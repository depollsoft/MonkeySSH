import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:mime/mime.dart';

import '../../domain/models/acp_attachment.dart';
import '../../domain/models/acp_session_keys.dart';

/// A single platform share. Files are volatile and never reference a provider
/// URL, local path, or a caller-controlled staging location.
final class IncomingShare {
  IncomingShare._(this.text, this.attachment);

  /// Validate the platform envelope again before it reaches any destination.
  factory IncomingShare.decode(Map<Object?, Object?> payload) {
    if (payload['text'] is! String? ||
        payload['bytes'] is! Uint8List? ||
        payload['name'] is! String? ||
        payload['mime'] is! String?) {
      throw const FormatException('Invalid share');
    }
    final text = payload['text'] as String? ?? '';
    final bytes = payload['bytes'] as Uint8List?;
    if (utf8.encode(text).length > 64 * 1024 ||
        (bytes == null && text.trim().isEmpty)) {
      throw const FormatException('Invalid shared text');
    }
    if (bytes == null) return IncomingShare._(text, null);
    final original = payload['name'] as String? ?? '';
    // A colon is legal in sender labels (notably screenshot times) but
    // cannot appear in a portable remote basename. Reject paths as before.
    final name = original.replaceAll(':', '_').trim();
    if (RegExp('^[a-zA-Z]:').hasMatch(original) ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(original)) {
      throw const FormatException('Invalid shared file');
    }
    if (bytes.length > _maxFileBytes ||
        name.isEmpty ||
        name == '.' ||
        name == '..' ||
        utf8.encode(name).length >
            const AcpAttachmentLimits().maxFileNameBytes ||
        RegExp(r'[\\/:\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]')
            .hasMatch(name)) {
      throw const FormatException('Invalid shared file');
    }
    final supplied = (payload['mime'] as String? ?? '').trim().toLowerCase();
    // Never let a sender turn arbitrary bytes into a composer paste chip.
    final validMime =
        supplied != kAcpPastedTextMimeType &&
        supplied.length <= const AcpAttachmentLimits().maxMimeTypeBytes &&
        RegExp(r'^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$').hasMatch(supplied);
    // The MIME sniffer calls the shared WebM/Matroska header audio/weba.
    // Require an audio hint before treating an unknown EBML file as audio.
    final detected = lookupMimeType(name, headerBytes: bytes);
    final ambiguous =
        detected == 'audio/weba' &&
        !(validMime && supplied.startsWith('audio/')) &&
        lookupMimeType(name)?.startsWith('audio/') != true;
    final mime = supplied.startsWith('video/')
        ? (validMime ? supplied : 'video/unknown')
        : ambiguous
        ? 'video/unknown'
        : detected ?? (validMime ? supplied : 'application/octet-stream');
    return IncomingShare._(
      text,
      AcpMemoryAttachmentCandidate(
        name: name,
        bytes: bytes,
        mimeType: mime,
        inlineOnly: true,
      ),
    );
  }

  // Matches the native inboxes independently of chat display limits.
  static const _maxFileBytes = 10 * 1024 * 1024;

  /// A link preview never exposes a password, path, query or fragment.
  late final String? linkHost = _linkHost();

  String? _linkHost() {
    if (attachment != null) return null;
    final value = text.trim();
    if (RegExp(r'\s').hasMatch(value)) return null;
    final uri = Uri.tryParse(value);
    if (uri != null &&
        (uri.isScheme('https') || uri.isScheme('http')) &&
        uri.host.isNotEmpty) {
      return uri.host;
    }
    return null;
  }

  /// Limit the actual label, including what a screen reader announces.
  /// Non-web links (such as mailto: and data:) have no safe host summary.
  late final String summary = _summary();

  String _summary() {
    final label =
        attachment?.name ??
        linkHost ??
        (RegExp(
              r'https?:|(?:^|[^a-z0-9+.\-])[a-z][a-z0-9+.\-]*:',
              caseSensitive: false,
            ).hasMatch(text)
            ? 'Shared link'
            : text);
    final visible = label
        .trim()
        .replaceAll(RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]+'), ' ')
        .trim();
    if (visible.isEmpty) return 'Shared text';
    // One grapheme may contain thousands of combining marks. Bound the
    // shaped and spoken preview without splitting a cluster or the payload.
    var end = 0;
    for (final cluster in visible.characters.take(80)) {
      if (end + cluster.length > 256) break;
      end += cluster.length;
    }
    if (end == 0) return 'Shared text';
    return end == visible.length
        ? visible
        : '${visible.substring(0, end).trimRight()}…';
  }

  /// Shared text, link, or optional caption.
  final String text;

  /// File content, when present.
  final AcpMemoryAttachmentCandidate? attachment;
}

/// A user-selected destination. Shared content never travels in a route.
final class ShareDestination {
  /// A live, recent, or newly launched native agent.
  ShareDestination.agent(AcpSessionKey key, {this.hostLabel})
    : session = key,
      hostId = key.hostId,
      upload = false;

  /// A terminal or SFTP browser on a saved host.
  const ShareDestination.host(
    this.hostId, {
    required this.upload,
    this.hostLabel,
  }) : session = null;

  /// Local display label, never included in navigation or logs.
  final String? hostLabel;

  /// Saved host chosen in the picker.
  final int hostId;

  /// Agent identity, including its bridge.
  final AcpSessionKey? session;

  /// Whether to choose a directory in SFTP.
  final bool upload;

  /// An unnamed setup key cannot authorize a sibling on the same bridge.
  bool matches(AcpSessionKey key) =>
      key.acpSessionId.isNotEmpty && session == key;

  /// Adopt a replacement bridge only from a successful reconnect of this
  /// exact agent session. Switching or forking never changes the destination.
  ShareDestination? reconnected(AcpSessionKey from, AcpSessionKey to) =>
      matches(from) &&
          to.hostId == from.hostId &&
          to.providerId == from.providerId &&
          to.acpSessionId == from.acpSessionId
      ? ShareDestination.agent(to, hostLabel: hostLabel)
      : null;
}
