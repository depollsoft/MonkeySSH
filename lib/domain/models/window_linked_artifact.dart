import 'package:flutter/foundation.dart';

/// Category of a durable artifact reported by an agent for a MonkeyMux window
/// (pull request, issue, or remote file on disk).
enum LinkedArtifactKind {
  /// A pull request or merge request.
  pullRequest('pull_request'),

  /// An issue or ticket.
  issue('issue'),

  /// A local file on the remote host to open in MonkeySSH's SFTP viewer.
  file('file'),

  /// Forward-compatible fallback for unrecognized future URL artifact kinds.
  link('link');

  const LinkedArtifactKind(this.wireValue);

  /// Wire identifier shared with MonkeyMux MCP and control snapshots.
  final String wireValue;

  /// Parses [raw], falling back to [link] for unknown future values so older
  /// app builds remain forward-compatible with newer MonkeyMux helpers.
  static LinkedArtifactKind parse(String? raw) {
    final normalized = raw?.trim().toLowerCase();
    for (final value in values) {
      if (value.wireValue == normalized) return value;
    }
    return LinkedArtifactKind.link;
  }

  /// Human-readable category label used in the linked-artifacts sheet.
  String get displayLabel => switch (this) {
    LinkedArtifactKind.pullRequest => 'Pull request',
    LinkedArtifactKind.issue => 'Issue',
    LinkedArtifactKind.file => 'File',
    LinkedArtifactKind.link => 'Link',
  };

  /// Short fallback label used when no numeric reference or filename applies.
  String get compactFallbackLabel => switch (this) {
    LinkedArtifactKind.pullRequest => 'PR',
    LinkedArtifactKind.issue => 'Issue',
    LinkedArtifactKind.file => 'File',
    LinkedArtifactKind.link => 'Link',
  };
}

/// Known agent-reported status values across artifact kinds.
enum LinkedArtifactStatus {
  /// Open PR or issue.
  open('open', 'Open'),

  /// Draft PR or file.
  draft('draft', 'Draft'),

  /// Merged PR.
  merged('merged', 'Merged'),

  /// Closed PR or issue.
  closed('closed', 'Closed'),

  /// Ready file or fallback link.
  ready('ready', 'Ready');

  const LinkedArtifactStatus(this.wireValue, this.label);

  /// Wire identifier shared with MonkeyMux.
  final String wireValue;

  /// Human-readable label shown beside the status glyph.
  final String label;

  /// Parses [raw], returning `null` when absent or unrecognized.
  static LinkedArtifactStatus? tryParse(String? raw) {
    final normalized = raw?.trim().toLowerCase();
    if (normalized == null || normalized.isEmpty) return null;
    for (final value in values) {
      if (value.wireValue == normalized) return value;
    }
    return null;
  }
}

/// Durable artifact attached to a MonkeyMux window by an agent.
///
/// Pull requests and issues carry an absolute HTTPS [url] (never credentials or
/// unsafe schemes). Remote host files carry a filesystem [path] that MonkeySSH
/// opens over SFTP in its built-in viewer rather than launching externally.
@immutable
class WindowLinkedArtifact {
  /// Creates a [WindowLinkedArtifact].
  const WindowLinkedArtifact({
    required this.kind,
    this.url,
    this.path,
    String? rawKind,
    this.title,
    this.repo,
    this.number,
    this.ref,
    this.status,
    this.rawStatus,
    this.pinned,
    this.order,
    this.createdAtEpochSeconds,
    this.updatedAtEpochSeconds,
    this.sessionId,
  }) : _rawKind = rawKind;

  /// Parses an artifact snapshot from MonkeyMux JSON, returning `null` if the
  /// target URL or path is missing, unsafe, or malformed.
  static WindowLinkedArtifact? fromJson(Object? value) {
    if (value is! Map<String, Object?>) return null;
    final rawKind = _trimmedOrNull(value['kind']);
    final kind = LinkedArtifactKind.parse(rawKind);
    final rawStatus = _trimmedOrNull(value['status'])?.toLowerCase();
    final rawNumber = value['number'];
    final number = rawNumber is num && rawNumber.toInt() > 0
        ? rawNumber.toInt()
        : null;
    final rawOrder = value['order'];
    final order = rawOrder is num && rawOrder.toInt() > 0
        ? rawOrder.toInt()
        : null;
    final rawPinned = value['pinned'];
    final pinned = rawPinned is bool
        ? rawPinned
        : (order != null ? false : null);
    final rawCreatedAt = value['createdAt'];
    final createdAt = rawCreatedAt is num && rawCreatedAt.toInt() > 0
        ? rawCreatedAt.toInt()
        : null;
    final rawUpdatedAt = value['updatedAt'];
    final updatedAt = rawUpdatedAt is num && rawUpdatedAt.toInt() > 0
        ? rawUpdatedAt.toInt()
        : null;
    final sessionId = _trimmedOrNull(value['sessionId']);

    if (kind == LinkedArtifactKind.file) {
      final rawPath = value['path'];
      if (rawPath is! String) return null;
      final normalizedPath = normalizeSafeRemoteArtifactPath(rawPath);
      if (normalizedPath == null) return null;
      return WindowLinkedArtifact(
        kind: kind,
        rawKind: rawKind?.toLowerCase() ?? kind.wireValue,
        path: normalizedPath,
        title: _trimmedOrNull(value['title']),
        ref: _trimmedOrNull(value['ref']),
        status: LinkedArtifactStatus.tryParse(rawStatus),
        rawStatus: rawStatus,
        pinned: pinned,
        order: order,
        createdAtEpochSeconds: createdAt,
        updatedAtEpochSeconds: updatedAt,
        sessionId: sessionId,
      );
    }

    final rawUrl = value['url'];
    if (rawUrl is! String) return null;
    final normalizedUrl = normalizeSafeHttpsArtifactUrl(rawUrl);
    if (normalizedUrl == null) return null;
    return WindowLinkedArtifact(
      kind: kind,
      rawKind: rawKind?.toLowerCase() ?? kind.wireValue,
      url: normalizedUrl,
      title: _trimmedOrNull(value['title']),
      repo: _trimmedOrNull(value['repo']),
      number: number,
      ref: _trimmedOrNull(value['ref']),
      status: LinkedArtifactStatus.tryParse(rawStatus),
      rawStatus: rawStatus,
      pinned: pinned,
      order: order,
      createdAtEpochSeconds: createdAt,
      updatedAtEpochSeconds: updatedAt,
      sessionId: sessionId,
    );
  }

  /// Parses a list of artifact JSON entries, dropping invalid or unsafe items.
  static List<WindowLinkedArtifact> listFromJson(Object? value) {
    if (value is! List<Object?> || value.isEmpty) {
      return const <WindowLinkedArtifact>[];
    }
    final parsed = <WindowLinkedArtifact>[];
    final seen = <String>{};
    for (final entry in value) {
      final artifact = fromJson(entry);
      if (artifact == null) continue;
      if (seen.add(artifact.canonicalKey)) {
        parsed.add(artifact);
      }
    }
    return parsed.isEmpty
        ? const <WindowLinkedArtifact>[]
        : List<WindowLinkedArtifact>.unmodifiable(parsed);
  }

  /// Parsed artifact category.
  final LinkedArtifactKind kind;

  final String? _rawKind;

  /// Original wire kind string (preserved for round-tripping Undo restores).
  String get rawKind => _rawKind ?? kind.wireValue;

  /// Normalized absolute HTTPS URL for web artifacts (`pull_request`, `issue`).
  final String? url;

  /// Normalized remote filesystem path for `file` artifacts opened over SFTP.
  final String? path;

  /// Optional human-readable title.
  final String? title;

  /// Optional repository identifier (e.g. `owner/repo`).
  final String? repo;

  /// Optional PR or issue number.
  final int? number;

  /// Optional short reference string when no numeric ID applies.
  final String? ref;

  /// Known parsed status, if present.
  final LinkedArtifactStatus? status;

  /// Original lowercased wire status string.
  final String? rawStatus;

  /// Whether MonkeyMux has pinned this artifact ahead of unpinned items, or
  /// `null` when reported by an older helper that does not track pin state.
  final bool? pinned;

  /// 1-based display position supplied by MonkeyMux, or `null` when absent.
  final int? order;

  /// Unix epoch seconds when the artifact was first reported.
  final int? createdAtEpochSeconds;

  /// Unix epoch seconds when the artifact was last updated.
  final int? updatedAtEpochSeconds;

  /// Originating ACP session ID for native-chat artifacts, used to guard Hide
  /// and Undo against stale session switches on a reused bridge.
  final String? sessionId;

  /// Whether this artifact points to a local file on the remote host to be
  /// opened via SFTP.
  bool get isLocalFile =>
      kind == LinkedArtifactKind.file && (path?.trim().isNotEmpty ?? false);

  /// Parsed safe HTTPS [Uri], or `null` for local files or malformed URLs.
  Uri? get parsedUri =>
      isLocalFile || url == null ? null : parseSafeHttpsArtifactUri(url!);

  /// Canonical deduplication key matching MonkeyMux's identity semantics.
  String get canonicalKey {
    if (isLocalFile) {
      final normalized = normalizeSafeRemoteArtifactPath(path!) ?? path!.trim();
      final keyPath = _isWindowsArtifactPath(normalized)
          ? normalized.toLowerCase()
          : normalized;
      return 'file:$keyPath';
    }
    final uri = parsedUri;
    if (uri == null) return (url ?? '').trim();
    return uri.removeFragment().toString();
  }

  /// Value copied to the clipboard by the sheet's Copy action.
  String get copyValue => isLocalFile ? (path ?? '') : (url ?? '');

  /// Lowercased destination hostname (without `www.`) for web links, or empty
  /// for local files.
  String get hostDisplay {
    final host = parsedUri?.host.toLowerCase() ?? '';
    if (host.startsWith('www.')) return host.substring(4);
    return host;
  }

  /// Basename of [path] for local file artifacts.
  String get fileName {
    final raw = path?.trim() ?? '';
    if (raw.isEmpty) return '';
    final isWindows = _isWindowsArtifactPath(raw);
    final normalized = isWindows ? raw.replaceAll(r'\', '/') : raw;
    final trimmed = normalized.endsWith('/')
        ? normalized.substring(0, normalized.length - 1)
        : normalized;
    final slash = trimmed.lastIndexOf('/');
    return slash >= 0 ? trimmed.substring(slash + 1) : trimmed;
  }

  /// Tail-preserving compact path for sheet display (e.g.
  /// `…/docs/reconnect-spec.md`) so the filename and parent directory stay
  /// visible instead of ellipsizing down to `/Users/dev/...`.
  String get compactPathDisplay {
    final raw = path?.trim() ?? '';
    if (raw.isEmpty) return '';
    final isWindows = _isWindowsArtifactPath(raw);
    final sep = isWindows && !raw.contains('/') ? r'\' : '/';
    final normalized = isWindows ? raw.replaceAll(r'\', '/') : raw;
    final segments = normalized
        .split('/')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    if (segments.length <= 2) return raw;
    final tail = segments.sublist(segments.length - 2).join(sep);
    return '…$sep$tail';
  }

  /// Whether this artifact is an active (open or draft) pull request.
  bool get isActivePullRequest =>
      kind == LinkedArtifactKind.pullRequest &&
      (status == null ||
          status == LinkedArtifactStatus.open ||
          status == LinkedArtifactStatus.draft);

  /// Whether this artifact is an open issue.
  bool get isOpenIssue =>
      kind == LinkedArtifactKind.issue &&
      (status == null || status == LinkedArtifactStatus.open);

  /// Whether this artifact's compact label should use monospace tabular text.
  bool get isMonoCompactLabel =>
      isLocalFile ||
      (number != null && number! > 0) ||
      (ref != null && ref!.isNotEmpty);

  /// Compact pill text (e.g. `#482`, `!91`, `spec.md`).
  String get compactLabel {
    if (isLocalFile) {
      if (ref != null && ref!.isNotEmpty) return ref!;
      final name = fileName;
      return name.isNotEmpty ? name : kind.compactFallbackLabel;
    }
    if (number != null && number! > 0) {
      if (kind == LinkedArtifactKind.pullRequest &&
          hostDisplay == 'gitlab.com') {
        return '!$number';
      }
      return '#$number';
    }
    if (ref != null && ref!.isNotEmpty) return ref!;
    return kind.compactFallbackLabel;
  }

  /// Primary title shown in the linked-artifacts sheet.
  String get displayTitle {
    if (title != null && title!.isNotEmpty) return title!;
    if (isLocalFile) {
      final name = fileName;
      if (name.isNotEmpty) return name;
      return path ?? kind.displayLabel;
    }
    if (repo != null && repo!.isNotEmpty && number != null && number! > 0) {
      return '$repo$compactLabel';
    }
    if (number != null && number! > 0) {
      return '${kind.displayLabel} $compactLabel';
    }
    if (ref != null && ref!.isNotEmpty) return ref!;
    return hostDisplay.isNotEmpty ? hostDisplay : kind.displayLabel;
  }

  /// Explicit human-readable status label (e.g. `Open`, `Draft`, `Merged`).
  String? get statusLabel {
    if (status != null) return status!.label;
    final raw = rawStatus;
    if (raw == null || raw.isEmpty) return null;
    return '${raw[0].toUpperCase()}${raw.substring(1)}';
  }

  /// Secondary repository/reference line shown in the linked-artifacts sheet.
  String? get referenceLabel {
    if (isLocalFile) return kind.displayLabel;
    if (repo != null && repo!.isNotEmpty && number != null && number! > 0) {
      return '$repo$compactLabel';
    }
    if (repo != null && repo!.isNotEmpty) return repo;
    if (number != null && number! > 0) {
      return '${kind.displayLabel} $compactLabel';
    }
    if (ref != null && ref!.isNotEmpty) return ref;
    return kind.displayLabel;
  }

  /// Whether tapping a pill for this web artifact may open [url] directly
  /// without previewing the destination hostname in the sheet first.
  ///
  /// Only pull-request and issue URLs matching recognized code-hosting provider
  /// paths qualify for direct external launch; unfamiliar hosts open in the
  /// sheet first so the user inspects the destination host before navigating.
  bool get isRecognizedDirectOpenUrl {
    if (isLocalFile) return false;
    if (kind != LinkedArtifactKind.pullRequest &&
        kind != LinkedArtifactKind.issue) {
      return false;
    }
    final uri = parsedUri;
    if (uri == null) return false;
    final host = hostDisplay;
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    bool isPositiveInt(String s) {
      final n = int.tryParse(s);
      return n != null && n > 0 && '$n' == s;
    }

    final isPr = kind == LinkedArtifactKind.pullRequest;
    switch (host) {
      case 'github.com':
        return segments.length >= 4 &&
            segments[2] == (isPr ? 'pull' : 'issues') &&
            isPositiveInt(segments[3]);
      case 'gitlab.com':
        final dash = segments.indexOf('-');
        return dash >= 2 &&
            dash + 2 < segments.length &&
            segments[dash + 1] == (isPr ? 'merge_requests' : 'issues') &&
            isPositiveInt(segments[dash + 2]);
      case 'bitbucket.org':
        return segments.length >= 4 &&
            segments[2] == (isPr ? 'pull-requests' : 'issues') &&
            isPositiveInt(segments[3]);
      case 'codeberg.org':
        return segments.length >= 4 &&
            segments[2] == (isPr ? 'pulls' : 'issues') &&
            isPositiveInt(segments[3]);
      case 'dev.azure.com':
        return isPr &&
            segments.length >= 6 &&
            segments[2] == '_git' &&
            segments[4] == 'pullrequest' &&
            isPositiveInt(segments[5]);
      default:
        if (isPr &&
            host.endsWith('.visualstudio.com') &&
            host.length > '.visualstudio.com'.length) {
          final gitIdx = segments.indexOf('_git');
          return gitIdx >= 1 &&
              gitIdx + 3 < segments.length &&
              segments[gitIdx + 2] == 'pullrequest' &&
              isPositiveInt(segments[gitIdx + 3]);
        }
        return false;
    }
  }

  /// Relative age string for the last agent report (e.g. `4m ago`), or `null`
  /// when no timestamp was recorded.
  String? reportedAgeLabel({DateTime? now}) {
    final epoch = updatedAtEpochSeconds ?? createdAtEpochSeconds;
    if (epoch == null || epoch <= 0) return null;
    final current = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    final diff = current - epoch;
    if (diff < 60) return 'just now';
    if (diff < 3600) return '${diff ~/ 60}m ago';
    if (diff < 86400) return '${diff ~/ 3600}h ago';
    return '${diff ~/ 86400}d ago';
  }

  /// Encodes this artifact for MonkeyMux control commands (such as Undo).
  Map<String, Object?> toJson() {
    final wireStatus = rawStatus ?? status?.wireValue;
    return <String, Object?>{
      'kind': rawKind,
      if (url != null && url!.isNotEmpty) 'url': url,
      if (path != null && path!.isNotEmpty) 'path': path,
      if (title != null && title!.isNotEmpty) 'title': title,
      if (repo != null && repo!.isNotEmpty) 'repo': repo,
      if (number != null && number! > 0) 'number': number,
      if (ref != null && ref!.isNotEmpty) 'ref': ref,
      if (wireStatus != null && wireStatus.isNotEmpty) 'status': wireStatus,
      if (pinned != null) 'pinned': pinned,
      if (order != null && order! > 0) 'order': order,
      if (createdAtEpochSeconds != null && createdAtEpochSeconds! > 0)
        'createdAt': createdAtEpochSeconds,
      if (updatedAtEpochSeconds != null && updatedAtEpochSeconds! > 0)
        'updatedAt': updatedAtEpochSeconds,
      if (sessionId != null && sessionId!.isNotEmpty) 'sessionId': sessionId,
    };
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WindowLinkedArtifact &&
          kind == other.kind &&
          rawKind == other.rawKind &&
          url == other.url &&
          path == other.path &&
          title == other.title &&
          repo == other.repo &&
          number == other.number &&
          ref == other.ref &&
          status == other.status &&
          rawStatus == other.rawStatus &&
          pinned == other.pinned &&
          order == other.order &&
          createdAtEpochSeconds == other.createdAtEpochSeconds &&
          updatedAtEpochSeconds == other.updatedAtEpochSeconds &&
          sessionId == other.sessionId;

  @override
  int get hashCode => Object.hash(
    kind,
    rawKind,
    url,
    path,
    title,
    repo,
    number,
    ref,
    status,
    rawStatus,
    pinned,
    order,
    createdAtEpochSeconds,
    updatedAtEpochSeconds,
    sessionId,
  );

  static String? _trimmedOrNull(Object? raw) {
    if (raw is! String) return null;
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}

bool _isWindowsArtifactPath(String p) {
  if (p.startsWith(r'\\') && p.length > 2) return true;
  if (p.length < 3) return false;
  final c = p.codeUnitAt(0);
  final isLetter = (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);
  return isLetter && p[1] == ':' && (p[2] == r'\' || p[2] == '/');
}

/// Validates and normalizes a remote filesystem path for a `file` artifact.
String? normalizeSafeRemoteArtifactPath(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 2048) return null;
  for (var i = 0; i < trimmed.length; i++) {
    final code = trimmed.codeUnitAt(i);
    if (code < 0x20 || code == 0x7f) return null;
  }
  if (trimmed.contains('://')) return null;
  if (trimmed == '/' || trimmed == '~' || trimmed == '.' || trimmed == '..') {
    return null;
  }
  if (trimmed.length == 3 &&
      _isWindowsArtifactPath(trimmed) &&
      (trimmed[2] == r'\' || trimmed[2] == '/')) {
    return null;
  }
  return trimmed;
}

/// Validates and parses an absolute HTTPS artifact URI with no credentials,
/// whitespace, or control characters.
Uri? parseSafeHttpsArtifactUri(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 2048) return null;
  for (var i = 0; i < trimmed.length; i++) {
    final code = trimmed.codeUnitAt(i);
    if (code <= 0x20 || code == 0x7f) return null;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme || uri.scheme.toLowerCase() != 'https') {
    return null;
  }
  if (!uri.hasAuthority || uri.host.trim().isEmpty || uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri;
}

/// Normalizes a safe absolute HTTPS URL, returning `null` if invalid or unsafe.
String? normalizeSafeHttpsArtifactUrl(String raw) {
  final uri = parseSafeHttpsArtifactUri(raw);
  if (uri == null) return null;
  final normalizedHost = uri.host.toLowerCase();
  final normalizedBase = uri.replace(
    scheme: 'https',
    host: normalizedHost,
    port: uri.hasPort && uri.port == 443
        ? null
        : (uri.hasPort ? uri.port : null),
  );
  final rawNormalized = normalizedBase.toString();
  final encodedPath = normalizedBase.path;
  if (encodedPath.length <= 1 || !encodedPath.endsWith('/')) {
    return rawNormalized;
  }
  final trimmedPath = encodedPath.replaceFirst(RegExp(r'/+$'), '');
  final effectivePath = trimmedPath.isEmpty ? '/' : trimmedPath;
  if (effectivePath == encodedPath) {
    return rawNormalized;
  }
  // Replace only the path slice of the already-normalized URI string so
  // percent-encoded characters such as `%2F` are never re-encoded.
  final authorityEnd = rawNormalized.indexOf('/', 'https://'.length);
  if (authorityEnd < 0) return rawNormalized;
  var pathEnd = rawNormalized.length;
  final queryIndex = rawNormalized.indexOf('?', authorityEnd);
  if (queryIndex >= 0 && queryIndex < pathEnd) pathEnd = queryIndex;
  final fragmentIndex = rawNormalized.indexOf('#', authorityEnd);
  if (fragmentIndex >= 0 && fragmentIndex < pathEnd) pathEnd = fragmentIndex;
  return '${rawNormalized.substring(0, authorityEnd)}'
      '$effectivePath'
      '${rawNormalized.substring(pathEnd)}';
}

int _compareFallbackArtifactOrder(
  WindowLinkedArtifact a,
  WindowLinkedArtifact b,
) {
  final aSticky = a.pinned ?? a.isActivePullRequest;
  final bSticky = b.pinned ?? b.isActivePullRequest;
  if (aSticky != bSticky) return aSticky ? -1 : 1;
  final aRecent = a.updatedAtEpochSeconds ?? a.createdAtEpochSeconds ?? 0;
  final bRecent = b.updatedAtEpochSeconds ?? b.createdAtEpochSeconds ?? 0;
  if (aRecent != bRecent) return bRecent.compareTo(aRecent);
  final aCreated = a.createdAtEpochSeconds ?? 0;
  final bCreated = b.createdAtEpochSeconds ?? 0;
  if (aCreated != bCreated) return bCreated.compareTo(aCreated);
  return a.canonicalKey.compareTo(b.canonicalKey);
}

/// Sorts [artifacts] for display.
///
/// Honors MonkeyMux's explicit 1-based [WindowLinkedArtifact.order] when
/// present so agent ordering decisions (`pinned` and `placement`) stay intact.
/// For older helpers without explicit order, keeps pinned items and active pull
/// requests first and orders the rest most-recent-first.
List<WindowLinkedArtifact> sortWindowLinkedArtifacts(
  Iterable<WindowLinkedArtifact> artifacts,
) {
  final list = artifacts.toList(growable: false);
  if (list.length <= 1) return list;
  final sorted = List<WindowLinkedArtifact>.of(list)
    ..sort((a, b) {
      if (a.order != null || b.order != null) {
        if (a.order == null) return 1;
        if (b.order == null) return -1;
        final orderDiff = a.order!.compareTo(b.order!);
        if (orderDiff != 0) return orderDiff;
      }
      return _compareFallbackArtifactOrder(a, b);
    });
  return List<WindowLinkedArtifact>.unmodifiable(sorted);
}

/// Resolved presentation summary for a chat or window's linked artifacts.
@immutable
class LinkedArtifactsSummary {
  /// Creates a [LinkedArtifactsSummary].
  const LinkedArtifactsSummary({
    required this.ordered,
    required this.primary,
    required this.extraCount,
    required this.opensDirectly,
    required this.isGenericCountOnly,
  });

  /// Resolves the summary for [artifacts], or `null` when empty.
  static LinkedArtifactsSummary? from(List<WindowLinkedArtifact> artifacts) {
    if (artifacts.isEmpty) return null;
    final ordered = sortWindowLinkedArtifacts(artifacts);
    final primary = ordered.first;
    final extraCount = ordered.length - 1;
    final hasTypedPrimary = ordered.any(
      (a) =>
          a.kind == LinkedArtifactKind.pullRequest ||
          a.kind == LinkedArtifactKind.issue ||
          a.kind == LinkedArtifactKind.file,
    );
    return LinkedArtifactsSummary(
      ordered: ordered,
      primary: primary,
      extraCount: extraCount,
      opensDirectly:
          ordered.length == 1 &&
          (primary.isLocalFile || primary.isRecognizedDirectOpenUrl),
      isGenericCountOnly: ordered.length > 1 && !hasTypedPrimary,
    );
  }

  /// Artifacts sorted for display.
  final List<WindowLinkedArtifact> ordered;

  /// Representative artifact shown first.
  final WindowLinkedArtifact primary;

  /// Number of additional artifacts beyond [primary].
  final int extraCount;

  /// Whether tapping a single item opens directly (SFTP viewer or recognized
  /// PR/issue URL).
  final bool opensDirectly;

  /// True when all items are unrecognized fallback links.
  final bool isGenericCountOnly;

  /// Total number of linked artifacts.
  int get count => ordered.length;
}
