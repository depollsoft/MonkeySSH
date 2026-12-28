import 'package:flutter/foundation.dart';

/// Category of an external artifact reported by an agent for a MonkeyMux
/// window (for example a pull request, issue, CI run, preview, deployment, or
/// document).
enum LinkedArtifactKind {
  /// A pull request or merge request.
  pullRequest('pull_request'),

  /// An issue or ticket.
  issue('issue'),

  /// A CI/CD pipeline or workflow run.
  ciRun('ci_run'),

  /// A preview build or environment URL.
  preview('preview'),

  /// A deployment URL.
  deployment('deployment'),

  /// A design doc, spec, or external document.
  document('document'),

  /// A generic external link or unrecognized future artifact kind.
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
    LinkedArtifactKind.ciRun => 'CI run',
    LinkedArtifactKind.preview => 'Preview',
    LinkedArtifactKind.deployment => 'Deployment',
    LinkedArtifactKind.document => 'Document',
    LinkedArtifactKind.link => 'Link',
  };

  /// Short fallback label used when no numeric reference or short ref applies.
  String get compactFallbackLabel => switch (this) {
    LinkedArtifactKind.pullRequest => 'PR',
    LinkedArtifactKind.issue => 'Issue',
    LinkedArtifactKind.ciRun => 'CI',
    LinkedArtifactKind.preview => 'Preview',
    LinkedArtifactKind.deployment => 'Deploy',
    LinkedArtifactKind.document => 'Doc',
    LinkedArtifactKind.link => 'Link',
  };
}

/// Known agent-reported status values across artifact kinds.
enum LinkedArtifactStatus {
  /// Open PR or issue.
  open('open', 'Open'),

  /// Draft PR or document.
  draft('draft', 'Draft'),

  /// Merged PR.
  merged('merged', 'Merged'),

  /// Closed PR or issue.
  closed('closed', 'Closed'),

  /// Queued CI run.
  queued('queued', 'Queued'),

  /// Running CI run or deployment.
  running('running', 'Running'),

  /// Passed CI run.
  passed('passed', 'Passed'),

  /// Failed CI run, preview, or deployment.
  failed('failed', 'Failed'),

  /// Cancelled CI run.
  cancelled('cancelled', 'Cancelled'),

  /// Building preview.
  building('building', 'Building'),

  /// Ready preview, deployment, document, or link.
  ready('ready', 'Ready'),

  /// Pending deployment.
  pending('pending', 'Pending'),

  /// Archived document or link.
  archived('archived', 'Archived');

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

/// Durable external artifact attached to a MonkeyMux window by an agent.
///
/// Agent-supplied URLs are untrusted input: [fromJson] accepts only absolute
/// HTTPS URLs without embedded credentials or control characters, and
/// [isRecognizedDirectOpenPr] restricts single-tap external launching to
/// validated pull-request paths on recognized code-hosting providers.
@immutable
class WindowLinkedArtifact {
  /// Creates a [WindowLinkedArtifact].
  const WindowLinkedArtifact({
    required this.kind,
    required this.url,
    String? rawKind,
    this.title,
    this.repo,
    this.number,
    this.ref,
    this.status,
    this.rawStatus,
    this.createdAtEpochSeconds,
    this.updatedAtEpochSeconds,
  }) : _rawKind = rawKind;

  /// Parses an artifact snapshot from MonkeyMux JSON, returning `null` if the
  /// URL is missing, unsafe, or malformed.
  static WindowLinkedArtifact? fromJson(Object? value) {
    if (value is! Map<String, Object?>) return null;
    final rawUrl = value['url'];
    if (rawUrl is! String) return null;
    final normalizedUrl = normalizeSafeHttpsArtifactUrl(rawUrl);
    if (normalizedUrl == null) return null;

    final rawKind = _trimmedOrNull(value['kind']);
    final kind = LinkedArtifactKind.parse(rawKind);
    final rawStatus = _trimmedOrNull(value['status'])?.toLowerCase();
    final status = LinkedArtifactStatus.tryParse(rawStatus);
    final rawNumber = value['number'];
    final number = rawNumber is int && rawNumber > 0 ? rawNumber : null;
    final rawCreated = value['createdAt'];
    final createdAt = rawCreated is int && rawCreated > 0 ? rawCreated : null;
    final rawUpdated = value['updatedAt'];
    final updatedAt = rawUpdated is int && rawUpdated > 0 ? rawUpdated : null;

    return WindowLinkedArtifact(
      kind: kind,
      rawKind: rawKind ?? kind.wireValue,
      url: normalizedUrl,
      title: _trimmedOrNull(value['title']),
      repo: _trimmedOrNull(value['repo']),
      number: number,
      ref: _trimmedOrNull(value['ref']),
      status: status,
      rawStatus: rawStatus,
      createdAtEpochSeconds: createdAt,
      updatedAtEpochSeconds: updatedAt,
    );
  }

  /// Parses a list of MonkeyMux artifact snapshots, dropping malformed entries.
  static List<WindowLinkedArtifact> listFromJson(Object? value) {
    if (value is! List) return const <WindowLinkedArtifact>[];
    final parsed = <WindowLinkedArtifact>[];
    for (final entry in value) {
      final artifact = fromJson(entry);
      if (artifact != null) parsed.add(artifact);
    }
    return parsed.isEmpty
        ? const <WindowLinkedArtifact>[]
        : List<WindowLinkedArtifact>.unmodifiable(parsed);
  }

  /// Artifact category.
  final LinkedArtifactKind kind;

  final String? _rawKind;

  /// Raw wire kind preserved for forward compatibility when re-sending.
  String get rawKind => _rawKind ?? kind.wireValue;

  /// Normalized absolute HTTPS URL.
  final String url;

  /// Optional human-readable title (for example the PR title).
  final String? title;

  /// Optional repository name (for example `owner/repo`).
  final String? repo;

  /// Optional positive pull-request, issue, or CI run number.
  final int? number;

  /// Optional short reference label when no numeric ID applies.
  final String? ref;

  /// Parsed known status, if recognized.
  final LinkedArtifactStatus? status;

  /// Raw lowercase status wire string, if reported.
  final String? rawStatus;

  /// Unix epoch seconds when this artifact was first reported.
  final int? createdAtEpochSeconds;

  /// Unix epoch seconds when this artifact was most recently updated.
  final int? updatedAtEpochSeconds;

  /// Parsed HTTPS [Uri], or `null` if invalid.
  Uri? get parsedUri => parseSafeHttpsArtifactUri(url);

  /// Lowercase destination hostname (without leading `www.`).
  String get hostDisplay {
    final host = parsedUri?.host.toLowerCase() ?? '';
    return host.startsWith('www.') ? host.substring(4) : host;
  }

  /// Canonical identity key matching MonkeyMux's URL deduplication key.
  String get canonicalKey {
    final uri = parsedUri;
    if (uri == null) return url;
    return uri.removeFragment().toString();
  }

  /// Whether this is an active (open, draft, or unspecified-status) PR.
  bool get isActivePullRequest =>
      kind == LinkedArtifactKind.pullRequest &&
      (status == null ||
          status == LinkedArtifactStatus.open ||
          status == LinkedArtifactStatus.draft);

  /// Whether this artifact uses GitLab's `!123` merge-request prefix.
  bool get _usesGitLabMrPrefix =>
      kind == LinkedArtifactKind.pullRequest && hostDisplay == 'gitlab.com';

  /// Compact pill text (for example `#482`, `!482`, `Preview`, or `Doc`).
  String get compactLabel {
    final num = number;
    if (num != null && num > 0) {
      return _usesGitLabMrPrefix ? '!$num' : '#$num';
    }
    final shortRef = ref;
    if (shortRef != null && shortRef.isNotEmpty) return shortRef;
    return kind.compactFallbackLabel;
  }

  /// Whether [compactLabel] is a machine identifier (mono) rather than a
  /// descriptive category word (Inter).
  bool get isMonoCompactLabel =>
      (number != null && number! > 0) || (ref != null && ref!.isNotEmpty);

  /// Best primary title for the linked-artifacts sheet and tooltips.
  String get displayTitle {
    final t = title;
    if (t != null && t.isNotEmpty) return t;
    final refLine = referenceLabel;
    if (refLine != null && refLine.isNotEmpty) return refLine;
    return hostDisplay.isNotEmpty ? hostDisplay : compactLabel;
  }

  /// Secondary monospace reference (for example `owner/repo#482` or `Preview`).
  String? get referenceLabel {
    final r = repo;
    final num = number;
    if (r != null && r.isNotEmpty && num != null && num > 0) {
      return _usesGitLabMrPrefix ? '$r!$num' : '$r#$num';
    }
    if (num != null && num > 0) {
      return _usesGitLabMrPrefix ? '!$num' : '#$num';
    }
    if (r != null && r.isNotEmpty && ref != null && ref!.isNotEmpty) {
      return '$r · ${ref!}';
    }
    if (ref != null && ref!.isNotEmpty) return ref;
    if (r != null && r.isNotEmpty) return r;
    return kind.displayLabel;
  }

  /// Human-readable status text, if reported.
  String? get statusLabel {
    if (status != null) return status!.label;
    final raw = rawStatus;
    if (raw == null || raw.isEmpty) return null;
    return '${raw[0].toUpperCase()}${raw.substring(1)}';
  }

  /// Whether tapping a single pill for this artifact may open [url] directly
  /// without previewing the destination hostname in the sheet first.
  ///
  /// Only pull-request URLs matching recognized code-hosting provider paths
  /// qualify for direct open; unfamiliar hosts and generic links open in the
  /// sheet first so the user inspects the destination host before navigating.
  bool get isRecognizedDirectOpenPr {
    if (kind != LinkedArtifactKind.pullRequest) return false;
    final uri = parsedUri;
    if (uri == null) return false;
    final host = hostDisplay;
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    bool isPositiveInt(String s) {
      final n = int.tryParse(s);
      return n != null && n > 0 && '$n' == s;
    }

    switch (host) {
      case 'github.com':
        // /<owner>/<repo>/pull/<n>[/...]
        return segments.length >= 4 &&
            segments[2] == 'pull' &&
            isPositiveInt(segments[3]);
      case 'gitlab.com':
        // /<group...>/<project>/-/merge_requests/<n>[/...]
        final dash = segments.indexOf('-');
        return dash >= 2 &&
            dash + 2 < segments.length &&
            segments[dash + 1] == 'merge_requests' &&
            isPositiveInt(segments[dash + 2]);
      case 'bitbucket.org':
        // /<workspace>/<repo>/pull-requests/<n>[/...]
        return segments.length >= 4 &&
            segments[2] == 'pull-requests' &&
            isPositiveInt(segments[3]);
      case 'codeberg.org':
        // /<owner>/<repo>/pulls/<n>[/...]
        return segments.length >= 4 &&
            segments[2] == 'pulls' &&
            isPositiveInt(segments[3]);
      case 'dev.azure.com':
        // /<org>/<project>/_git/<repo>/pullrequest/<n>[/...]
        return segments.length >= 6 &&
            segments[2] == '_git' &&
            segments[4] == 'pullrequest' &&
            isPositiveInt(segments[5]);
      default:
        // <org>.visualstudio.com/<project>/_git/<repo>/pullrequest/<n>
        if (host.endsWith('.visualstudio.com') &&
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
  Map<String, Object?> toJson() => <String, Object?>{
    'kind': rawKind,
    'url': url,
    if (title != null && title!.isNotEmpty) 'title': title,
    if (repo != null && repo!.isNotEmpty) 'repo': repo,
    if (number != null && number! > 0) 'number': number,
    if (ref != null && ref!.isNotEmpty) 'ref': ref,
    if (rawStatus != null && rawStatus!.isNotEmpty) 'status': rawStatus,
    if (createdAtEpochSeconds != null && createdAtEpochSeconds! > 0)
      'createdAt': createdAtEpochSeconds,
    if (updatedAtEpochSeconds != null && updatedAtEpochSeconds! > 0)
      'updatedAt': updatedAtEpochSeconds,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WindowLinkedArtifact &&
          kind == other.kind &&
          rawKind == other.rawKind &&
          url == other.url &&
          title == other.title &&
          repo == other.repo &&
          number == other.number &&
          ref == other.ref &&
          status == other.status &&
          rawStatus == other.rawStatus &&
          createdAtEpochSeconds == other.createdAtEpochSeconds &&
          updatedAtEpochSeconds == other.updatedAtEpochSeconds;

  @override
  int get hashCode => Object.hash(
    kind,
    rawKind,
    url,
    title,
    repo,
    number,
    ref,
    status,
    rawStatus,
    createdAtEpochSeconds,
    updatedAtEpochSeconds,
  );

  static String? _trimmedOrNull(Object? raw) {
    if (raw is! String) return null;
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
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
  final normalizedPath = uri.path.length > 1 && uri.path.endsWith('/')
      ? uri.path.replaceFirst(RegExp(r'/+$'), '')
      : uri.path;
  final normalized = uri.replace(
    scheme: 'https',
    host: normalizedHost,
    port: uri.hasPort && uri.port == 443
        ? null
        : (uri.hasPort ? uri.port : null),
    path: normalizedPath.isEmpty && uri.path.isNotEmpty ? '/' : normalizedPath,
  );
  return normalized.toString();
}

int _artifactPriorityGroup(WindowLinkedArtifact artifact) {
  if (artifact.isActivePullRequest) return 0;
  if (artifact.kind == LinkedArtifactKind.pullRequest) return 1;
  return 2;
}

/// Sorts [artifacts] with active PRs first, then historical PRs, then other
/// links. Within each group, the most recently created artifact leads so
/// status updates never reshuffle equivalent items.
List<WindowLinkedArtifact> sortWindowLinkedArtifacts(
  Iterable<WindowLinkedArtifact> artifacts,
) {
  final list = artifacts.toList(growable: false);
  if (list.length <= 1) return list;
  final sorted = List<WindowLinkedArtifact>.of(list)
    ..sort((a, b) {
      final groupDiff = _artifactPriorityGroup(a)
          .compareTo(_artifactPriorityGroup(b));
      if (groupDiff != 0) return groupDiff;
      final aCreated = a.createdAtEpochSeconds ?? 0;
      final bCreated = b.createdAtEpochSeconds ?? 0;
      if (aCreated != bCreated) return bCreated.compareTo(aCreated);
      return a.canonicalKey.compareTo(b.canonicalKey);
    });
  return List<WindowLinkedArtifact>.unmodifiable(sorted);
}

/// Resolved presentation summary for a chat or window's linked artifacts pill.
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
    final hasAnyPr = ordered.any(
      (a) => a.kind == LinkedArtifactKind.pullRequest,
    );
    return LinkedArtifactsSummary(
      ordered: ordered,
      primary: primary,
      extraCount: extraCount,
      opensDirectly: ordered.length == 1 && primary.isRecognizedDirectOpenPr,
      isGenericCountOnly: ordered.length > 1 && !hasAnyPr,
    );
  }

  /// Artifacts sorted for display in the sheet.
  final List<WindowLinkedArtifact> ordered;

  /// Representative artifact shown on the pill.
  final WindowLinkedArtifact primary;

  /// Number of additional artifacts beyond [primary].
  final int extraCount;

  /// Whether tapping the pill directly launches [primary.url] externally.
  final bool opensDirectly;

  /// True when there are multiple non-PR links and the pill condenses to the
  /// generic link icon + total count (e.g. `3`).
  final bool isGenericCountOnly;

  /// Total number of linked artifacts.
  int get count => ordered.length;
}
