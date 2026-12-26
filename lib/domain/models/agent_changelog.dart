import 'package:flutter/foundation.dart';

/// How an agent publishes its release notes.
enum AgentChangelogFormat {
  /// One Markdown file with a `## <version>` heading per release, newest first.
  markdown,

  /// A Markdown file that links to one Markdown file per release.
  markdownIndex,

  /// An RSS feed with one item per release, newest first.
  rss,

  /// The GitHub releases API.
  gitHubReleases,
}

/// Public release notes of an agent CLI or ACP adapter.
@immutable
class AgentChangelogSource {
  /// Release notes read from [url].
  const AgentChangelogSource({
    required this.url,
    required this.page,
    this.format = AgentChangelogFormat.markdown,
    this.titlePattern,
  });

  /// A changelog file on the default branch of a GitHub [repository].
  const AgentChangelogSource.gitHubFile(
    String repository, {
    String path = 'CHANGELOG.md',
    this.format = AgentChangelogFormat.markdown,
  }) : url = 'https://raw.githubusercontent.com/$repository/HEAD/$path',
       page = 'https://github.com/$repository/blob/HEAD/$path',
       titlePattern = null;

  /// The releases of a GitHub [repository] that keeps no changelog file.
  const AgentChangelogSource.gitHubReleases(String repository)
    : url = 'https://api.github.com/repos/$repository/releases?per_page=30',
      page = 'https://github.com/$repository/releases',
      format = AgentChangelogFormat.gitHubReleases,
      titlePattern = null;

  /// Address the app reads.
  final String url;

  /// Page a person can open in a browser.
  final String page;

  /// How [url] is laid out.
  final AgentChangelogFormat format;

  /// Matches the RSS items that are releases of this agent, with the version
  /// in group 1. A feed can cover other products too.
  final String? titlePattern;
}

/// The notes of one release.
@immutable
class AgentChangelogRelease {
  /// Creates a release from its Markdown [blocks].
  const AgentChangelogRelease({
    required this.version,
    required this.blocks,
    this.date,
  });

  /// Released version, without a leading `v`.
  final String version;

  /// Calendar day of the release (UTC midnight), when the source gives one.
  final DateTime? date;

  /// Markdown split at its top-level list items, paragraphs and headings, so
  /// a long release can be cut without breaking its formatting.
  final List<String> blocks;

  /// Number of [blocks] that say what changed, without the headings.
  int get changeCount => blocks.where((block) => !_isHeading(block)).length;

  /// Markdown of the first [maxChanges] changes, or of all of them.
  ///
  /// Headings turn into bold lines: these notes sit inside a card, under the
  /// release's own heading.
  String toMarkdown({int? maxChanges}) {
    final shown = <String>[];
    var changes = 0;
    for (final block in blocks) {
      if (_isHeading(block)) {
        shown.add(block);
        continue;
      }
      if (maxChanges != null && changes >= maxChanges) break;
      changes++;
      shown.add(block);
    }
    while (shown.isNotEmpty && _isHeading(shown.last)) {
      shown.removeLast();
    }
    final text = StringBuffer();
    for (final (index, block) in shown.indexed) {
      if (index > 0) {
        final sameList = _isListItem(shown[index - 1]) && _isListItem(block);
        text.write(sameList ? '\n' : '\n\n');
      }
      text.write(
        _isHeading(block)
            ? '**${block.replaceFirst(_headingMarker, '').replaceAll('**', '').trim()}**'
            : block,
      );
    }
    return text.toString();
  }

  static final _headingMarker = RegExp(r'^#{1,6}\s+');
  static final _listMarker = RegExp(r'^(?:[-*+]|\d{1,9}[.)])\s');
  static bool _isHeading(String block) => block.startsWith(_headingMarker);
  static bool _isListItem(String block) => block.startsWith(_listMarker);
}

/// The part of an agent's release notes that matters for one installation.
@immutable
class AgentChangelog {
  /// Creates a changelog.
  const AgentChangelog({
    required this.releases,
    this.since,
    this.reachesInstalled = true,
    this.unpublishedVersion,
  });

  /// Releases, newest first.
  final List<AgentChangelogRelease> releases;

  /// Installed version that [releases] are all newer than, or null when they
  /// are only the latest ones.
  final String? since;

  /// Whether [releases] goes all the way back to [since]. False when the
  /// source ends, or the app stopped reading, before that version.
  final bool reachesInstalled;

  /// The available update, when it has no notes. They can come out after the
  /// release, and a rebuild of the installed release never gets its own.
  final String? unpublishedVersion;
}
