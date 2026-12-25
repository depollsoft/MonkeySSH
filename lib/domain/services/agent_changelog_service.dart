import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import '../models/agent_changelog.dart';
import '../models/agent_runtime_info.dart';
import '../models/agent_version.dart';
import 'diagnostics_log_service.dart';

/// Error returned when an agent's release notes cannot be read.
class AgentChangelogException implements Exception {
  /// Creates a changelog loading error.
  const AgentChangelogException(this.message);

  /// Human-readable failure message.
  final String message;

  @override
  String toString() => message;
}

/// Reads the public release notes of the agents in Agent Management.
///
/// Nothing is read until the user opens a changelog. The sources are public
/// and the same for every host, so the app reads them itself instead of going
/// through the SSH connection. They list the newest release first and some are
/// over a megabyte, so reading stops soon after the installed version.
class AgentChangelogService {
  /// Creates a service that reads through [client].
  AgentChangelogService({required http.Client client, DateTime Function()? now})
    : _client = client,
      _now = now ?? DateTime.now;

  final http.Client _client;
  final DateTime Function() _now;

  static const _ttl = Duration(minutes: 15);
  static const _responseTimeout = Duration(seconds: 10);
  static const _maxBytes = 4 * 1024 * 1024;
  static const _maxCachedChangelogs = 24;

  /// Most releases listed for one update.
  static const _maxReleases = 50;

  /// Most per-release files read from a [AgentChangelogFormat.markdownIndex].
  static const _maxReleaseFiles = 10;

  /// Most pages read from the GitHub releases API, which allows an address 60
  /// requests an hour.
  static const _maxReleasePages = 5;

  /// Releases listed when there is no update. Reading for an update also goes
  /// this far past the installed version, because a patch to an older release
  /// line can be listed above newer releases.
  static const _latestReleases = 3;

  final Map<String, ({DateTime startedAt, Future<AgentChangelog> changelog})>
  _cache = {};

  /// The changes since the installed version of [runtime] when it has an
  /// update, otherwise its latest changes.
  ///
  /// Throws an [AgentChangelogException] when [runtime] has no release notes
  /// or they cannot be read.
  Future<AgentChangelog> load(AgentRuntimeInfo runtime) {
    final source = runtime.definition.changelog;
    if (source == null) {
      return Future.error(
        const AgentChangelogException('This agent has no public changelog.'),
      );
    }
    final range = _VersionRange.of(runtime);
    final key = '${source.url}|${range.since}|${range.newest}';
    final now = _now();
    _cache.removeWhere((_, entry) => now.difference(entry.startedAt) >= _ttl);
    if (_cache[key] case final cached?) return cached.changelog;

    final changelog = _load(runtime.definition.id, source, range);
    if (_cache.length >= _maxCachedChangelogs) {
      _cache.remove(_cache.keys.first);
    }
    _cache[key] = (startedAt: now, changelog: changelog);
    // A failure must not answer the next attempt.
    unawaited(
      changelog.then<void>(
        (_) {},
        onError: (Object _) {
          if (identical(_cache[key]?.changelog, changelog)) _cache.remove(key);
        },
      ),
    );
    return changelog;
  }

  Future<AgentChangelog> _load(
    String agentId,
    AgentChangelogSource source,
    _VersionRange range,
  ) async {
    final watch = Stopwatch()..start();
    try {
      final changelog = await _select(_releases(source, range), range);
      DiagnosticsLogService.instance.debug(
        'agent.changelog',
        'loaded',
        fields: {
          'agentId': agentId,
          'releaseCount': changelog.releases.length,
          'sinceInstalled': changelog.since != null,
          'reachesInstalled': changelog.reachesInstalled,
          'durationMs': watch.elapsedMilliseconds,
        },
      );
      return changelog;
    } on Object catch (error) {
      DiagnosticsLogService.instance.debug(
        'agent.changelog',
        'failed',
        fields: {
          'agentId': agentId,
          'errorType': error.runtimeType,
          'durationMs': watch.elapsedMilliseconds,
        },
      );
      if (error is AgentChangelogException) rethrow;
      throw const AgentChangelogException('Could not read the changelog.');
    }
  }

  Future<AgentChangelog> _select(
    Stream<AgentChangelogRelease> releases,
    _VersionRange range,
  ) async {
    final since = range.since;
    final newer = <AgentChangelogRelease>[];
    final others = <AgentChangelogRelease>[];
    // A release published between two page reads moves the last one of the
    // first page onto the second.
    final seen = <String>{};
    await for (final release in releases) {
      if (range.excludes(release.version) || !seen.add(release.version)) {
        continue;
      }
      if (range.isNew(release.version)) {
        newer.add(release);
        if (newer.length >= _maxReleases) break;
      } else {
        others.add(release);
        if (others.length >= _latestReleases) break;
      }
    }
    if (newer.isEmpty && others.isEmpty) {
      throw const AgentChangelogException('No release notes found.');
    }
    int newestFirst(AgentChangelogRelease a, AgentChangelogRelease b) =>
        _compareReleases(b.version, a.version);
    final update = range.newest;
    return AgentChangelog(
      // The notes can trail the release itself. Until they catch up, the
      // latest ones are more use than an empty list.
      releases: List.unmodifiable(
        (newer.isEmpty ? others : newer)..sort(newestFirst),
      ),
      since: newer.isEmpty ? null : since,
      reachesInstalled: newer.isEmpty || others.isNotEmpty,
      unpublishedVersion:
          since != null &&
              update != null &&
              !newer.any(
                (release) => _compareReleases(release.version, update) == 0,
              )
          ? update
          : null,
    );
  }

  Stream<AgentChangelogRelease> _releases(
    AgentChangelogSource source,
    _VersionRange range,
  ) {
    final page = Uri.parse(source.page);
    return switch (source.format) {
      AgentChangelogFormat.markdown => parseMarkdownChangelog(
        _lines(Uri.parse(source.url)),
        page: page,
      ),
      AgentChangelogFormat.rss => parseRssChangelog(
        _lines(Uri.parse(source.url)),
        titlePattern: RegExp(source.titlePattern!),
        page: page,
      ),
      AgentChangelogFormat.markdownIndex => _indexedReleases(source, range),
      AgentChangelogFormat.gitHubReleases => _gitHubReleases(source),
    };
  }

  Stream<AgentChangelogRelease> _indexedReleases(
    AgentChangelogSource source,
    _VersionRange range,
  ) async* {
    final index = Uri.parse(source.url);
    final page = Uri.parse(source.page);
    final files = <({String version, String path})>[];
    var others = 0;
    await for (final line in _lines(index)) {
      final match = _indexLinkPattern.firstMatch(line);
      if (match == null || range.excludes(match[1]!)) continue;
      if (!range.isNew(match[1]!) && ++others > _latestReleases) break;
      files.add((version: match[1]!, path: match[2]!));
      if (files.length >= _maxReleaseFiles) break;
    }
    // Next to newer releases, the older ones only tell that the list reaches
    // the installed version, which takes no notes.
    final hasNewer = files.any((file) => range.isNew(file.version));
    final releases = await Future.wait([
      for (final file in files)
        if (hasNewer && !range.isNew(file.version))
          Future.value(
            AgentChangelogRelease(version: file.version, blocks: const []),
          )
        else
          parseMarkdownChangelog(
            _lines(index.resolve(file.path)),
            page: page.resolve(file.path),
          ).firstWhere(
            (release) => release.version == file.version,
            orElse: () =>
                AgentChangelogRelease(version: file.version, blocks: const []),
          ),
    ]);
    yield* Stream.fromIterable(releases);
  }

  Stream<AgentChangelogRelease> _gitHubReleases(
    AgentChangelogSource source,
  ) async* {
    Uri? next = Uri.parse(source.url);
    // Previews can fill most of a page. The next one is only read when the
    // listener still wants more releases.
    for (var page = 0; next != null && page < _maxReleasePages; page++) {
      final reply = await _get(next, accept: 'application/vnd.github+json');
      // Decoded as it arrives, so that a large reply never blocks a frame.
      final decoded = await reply.body
          .transform(utf8.decoder.fuse(json.decoder))
          .single;
      if (decoded is! List<Object?>) {
        throw const AgentChangelogException('Could not read the changelog.');
      }
      for (final entry in decoded) {
        if (entry is! Map<String, Object?> ||
            entry['draft'] == true ||
            entry['prerelease'] == true) {
          continue;
        }
        // Hermes used to tag a release with its date and only give the version
        // in its name.
        final version =
            _versionPattern.firstMatch(entry['name'] as String? ?? '')?[0] ??
            _versionPattern.firstMatch(entry['tag_name'] as String? ?? '')?[0];
        if (version == null) continue;
        final published = DateTime.tryParse(
          entry['published_at'] as String? ?? '',
        )?.toLocal();
        yield _release(
          version,
          const LineSplitter().convert(entry['body'] as String? ?? ''),
          date: published == null
              ? null
              : DateTime.utc(published.year, published.month, published.day),
          page: Uri.parse(source.page),
        );
      }
      final link = _nextPagePattern.firstMatch(reply.headers['link'] ?? '');
      next = link == null ? null : next.resolve(link[1]!);
    }
  }

  Stream<String> _lines(Uri url) async* {
    final reply = await _get(url, accept: 'text/plain, */*;q=0.5');
    yield* reply.body
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter());
  }

  Future<({Stream<List<int>> body, Map<String, String> headers})> _get(
    Uri url, {
    required String accept,
  }) async {
    final response = await _client
        .send(
          http.Request('GET', url)
            ..headers.addAll({
              'Accept': accept,
              'User-Agent': 'MonkeySSH-AgentManager/1.0',
            }),
        )
        .timeout(_responseTimeout);
    final body = response.stream.timeout(_responseTimeout);
    if (response.statusCode != 200) {
      unawaited(body.listen(null, onError: (Object _) {}).cancel());
      throw const AgentChangelogException('Could not read the changelog.');
    }
    return (body: _capped(body), headers: response.headers);
  }

  static Stream<List<int>> _capped(Stream<List<int>> body) async* {
    var received = 0;
    await for (final chunk in body) {
      yield chunk;
      received += chunk.length;
      if (received >= _maxBytes) return;
    }
  }
}

/// The versions one changelog covers.
class _VersionRange {
  const _VersionRange({required this.since, required this.newest});

  factory _VersionRange.of(AgentRuntimeInfo runtime) {
    final installed = runtime.installedVersion;
    final latest = runtime.latestVersion;
    if (runtime.hasUpdate) {
      return _VersionRange(since: installed, newest: latest);
    }
    // A preview build can be newer than the latest release.
    final installedIsNewest =
        installed != null &&
        (latest == null || _compareReleases(installed, latest) > 0);
    return _VersionRange(
      since: null,
      newest: installedIsNewest ? installed : latest,
    );
  }

  /// Installed version an update starts from, or null without an update.
  final String? since;

  /// Newest version the user has or can update to. Sources also list releases
  /// that the agent's updater does not offer yet.
  final String? newest;

  bool excludes(String version) =>
      newest != null && _compareReleases(version, newest!) > 0;

  bool isNew(String version) =>
      since != null && _compareReleases(version, since!) > 0;
}

/// Muse Code's versions end in a build revision that its changelog leaves out.
final _buildRevisionPattern = RegExp(r'-R\d+(?:\.\d+)?$');

int _compareReleases(String left, String right) => compareAgentVersions(
  left.replaceFirst(_buildRevisionPattern, ''),
  right.replaceFirst(_buildRevisionPattern, ''),
);

const _version = r'\d+(?:\.\d+)+(?:-[0-9A-Za-z][0-9A-Za-z.-]*)?';
final _versionPattern = RegExp(_version);
final _versionHeadingPattern = RegExp(
  '^##\\s+\\[?v?($_version)(?![0-9A-Za-z.])(.*)\$',
);
final _nextPagePattern = RegExp('<([^>]+)>; *rel="next"');
final _indexLinkPattern = RegExp('\\[v?($_version)\\]\\(([^)\\s]+\\.md)\\)');
final _isoDatePattern = RegExp(r'\b(\d{4})-(\d{2})-(\d{2})\b');
final _fencePattern = RegExp(r'^\s*(`{3,}|~{3,})');
final _blockStartPattern = RegExp(r'^(?:[-*+]|\d{1,9}[.)]|#{1,6})\s');
final _headingPattern = RegExp(r'^#{1,6}\s');
final _rulePattern = RegExp(r'^(?:-{3,}|\*{3,}|_{3,})$');
final _htmlCommentPattern = RegExp(r'<!--[\s\S]*?-->');
final _imageLinePattern = RegExp(
  r'^\s*!\[[^\]]*\]\([^)]*\)\s*$',
  multiLine: true,
);
final _imagePattern = RegExp(r'!\[([^\]]*)\]\([^)]*\)');
final _commitLinkPattern = RegExp(
  r' ?\(\[[0-9a-f]{7,40}\]\([^)\s]+/commit/[0-9a-f]+\)\)',
);
final _relativeLinkPattern = RegExp(
  r'\]\((?![a-z][a-z0-9+.-]*:)([^)\s]+)',
  caseSensitive: false,
);
const _months = [
  'january',
  'february',
  'march',
  'april',
  'may',
  'june',
  'july',
  'august',
  'september',
  'october',
  'november',
  'december',
];
final _writtenDatePattern = RegExp(
  '^[*_]*(?:release date:)?[*_\\s]*(${_months.join('|')}) '
  r'(\d{1,2}), (\d{4})[*_]*$',
  caseSensitive: false,
);

/// Reads releases from Markdown with a `## <version>` heading for each one.
///
/// Relative links resolve against [page]. Cancelling the returned stream
/// stops reading [lines].
@visibleForTesting
Stream<AgentChangelogRelease> parseMarkdownChangelog(
  Stream<String> lines, {
  required Uri page,
}) async* {
  String? version;
  DateTime? date;
  var body = <String>[];
  String? fence;
  await for (final line in lines) {
    final wasFenced = fence != null;
    fence = _fenceAfter(line, fence);
    if (wasFenced || fence != null || !line.startsWith('## ')) {
      if (version != null) body.add(line);
      continue;
    }
    if (version != null) yield _release(version, body, date: date, page: page);
    // Any other heading, such as "Unreleased", ends the release above it.
    final heading = _versionHeadingPattern.firstMatch(line);
    version = heading?[1];
    final day = _isoDatePattern.firstMatch(heading?[2] ?? '');
    date = day == null
        ? null
        : DateTime.utc(
            int.parse(day[1]!),
            int.parse(day[2]!),
            int.parse(day[3]!),
          );
    body = [];
  }
  if (version != null) yield _release(version, body, date: date, page: page);
}

/// Reads releases from an RSS feed whose items hold HTML.
///
/// [titlePattern] picks this agent's items and captures their version.
/// Cancelling the returned stream stops reading [lines].
@visibleForTesting
Stream<AgentChangelogRelease> parseRssChangelog(
  Stream<String> lines, {
  required RegExp titlePattern,
  required Uri page,
}) async* {
  const itemEnd = '</item>';
  final pending = StringBuffer();
  await for (final line in lines) {
    pending.writeln(line);
    if (!line.contains(itemEnd)) continue;
    var text = pending.toString();
    for (
      var end = text.indexOf(itemEnd);
      end >= 0;
      end = text.indexOf(itemEnd)
    ) {
      final start = text.lastIndexOf('<item>', end);
      if (start >= 0) {
        final release = _rssRelease(
          text.substring(start, end + itemEnd.length),
          titlePattern: titlePattern,
          page: page,
        );
        if (release != null) yield release;
      }
      text = text.substring(end + itemEnd.length);
    }
    pending
      ..clear()
      ..write(text);
  }
}

AgentChangelogRelease? _rssRelease(
  String source, {
  required RegExp titlePattern,
  required Uri page,
}) {
  final item = XmlDocument.parse(source).rootElement;
  String? text(String name) {
    for (final child in item.childElements) {
      if (child.name.qualified == name) return child.innerText.trim();
    }
    return null;
  }

  final version = titlePattern.firstMatch(text('title') ?? '')?[1];
  if (version == null) return null;
  DateTime? date;
  try {
    final published = HttpDate.parse(text('pubDate') ?? '');
    date = DateTime.utc(published.year, published.month, published.day);
  } on Exception {
    // The notes are still worth showing without a date.
  }
  final html = text('content:encoded') ?? text('description') ?? '';
  return _release(
    version,
    _htmlBlocks(html_parser.parseFragment(html).nodes),
    date: date,
    page: page,
  );
}

/// The fence still open after [line], given the one [open] before it.
String? _fenceAfter(String line, String? open) {
  final marker = _fencePattern.firstMatch(line)?[1];
  if (marker == null) return open;
  if (open == null) return marker;
  return marker[0] == open[0] && marker.length >= open.length ? null : open;
}

AgentChangelogRelease _release(
  String version,
  Iterable<String> lines, {
  required DateTime? date,
  required Uri page,
}) {
  final source = lines
      .join('\n')
      .replaceAll(_htmlCommentPattern, '')
      // The app loads no remote images here. Inside a sentence, an image's
      // description can stand in for it.
      .replaceAll(_imageLinePattern, '')
      .replaceAllMapped(_imagePattern, (match) => match[1]!)
      // Generated changelogs follow each pull request with its commit.
      .replaceAll(_commitLinkPattern, '')
      .replaceAllMapped(_relativeLinkPattern, (match) {
        final link = Uri.tryParse(match[1]!);
        return link == null ? match[0]! : '](${page.resolveUri(link)}';
      });

  final blocks = <String>[];
  var block = <String>[];
  String? fence;
  void endBlock() {
    final text = block.join('\n').trimRight();
    if (text.isNotEmpty) blocks.add(text);
    block = [];
  }

  for (final line in const LineSplitter().convert(source)) {
    final wasFenced = fence != null;
    fence = _fenceAfter(line, fence);
    if (!wasFenced && line.isNotEmpty && !line.startsWith(RegExp(r'\s'))) {
      if (block.isEmpty ||
          block.last.trim().isEmpty ||
          _blockStartPattern.hasMatch(line) ||
          _headingPattern.hasMatch(block.last)) {
        endBlock();
      }
    }
    if (block.isNotEmpty || line.trim().isNotEmpty) block.add(line);
  }
  endBlock();
  blocks.removeWhere(_rulePattern.hasMatch);

  // Titles and dates that repeat what the release's own heading shows.
  var day = date;
  while (blocks.isNotEmpty) {
    final first = blocks.first;
    final written = _writtenDatePattern.firstMatch(first);
    if (written != null) {
      day ??= DateTime.utc(
        int.parse(written[3]!),
        _months.indexOf(written[1]!.toLowerCase()) + 1,
        int.parse(written[2]!),
      );
    } else if (!_headingPattern.hasMatch(first) || !first.contains(version)) {
      break;
    }
    blocks.removeAt(0);
  }
  while (blocks.isNotEmpty && _headingPattern.hasMatch(blocks.last)) {
    blocks.removeLast();
  }
  return AgentChangelogRelease(
    version: version,
    date: day,
    blocks: List.unmodifiable(blocks),
  );
}

/// Converts HTML to lines of Markdown.
List<String> _htmlBlocks(Iterable<dom.Node> nodes) {
  final lines = <String>[];
  final run = StringBuffer();
  void endRun() {
    final text = run.toString().trim();
    run.clear();
    if (text.isNotEmpty) lines.addAll([text, '']);
  }

  for (final node in nodes) {
    if (node is! dom.Element) {
      run.write(_htmlInline(node));
      continue;
    }
    switch (node.localName) {
      case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
        endRun();
        lines.addAll(['### ${node.nodes.map(_htmlInline).join().trim()}', '']);
      case 'ul' || 'ol':
        endRun();
        var number = 0;
        for (final item in node.children) {
          final marker = node.localName == 'ol' ? '${++number}. ' : '- ';
          final indent = ' ' * marker.length;
          final content = _htmlBlocks(item.nodes);
          // Blank lines would set the whole list apart as paragraphs.
          if (item.querySelector('pre') == null) {
            content.removeWhere((line) => line.isEmpty);
          }
          for (final (index, line) in content.indexed) {
            lines.add(
              index == 0
                  ? '$marker$line'
                  : line.isEmpty
                  ? ''
                  : '$indent$line',
            );
          }
        }
        lines.add('');
      case 'pre':
        endRun();
        lines.addAll([
          '```',
          ...const LineSplitter().convert(node.text),
          '```',
          '',
        ]);
      case 'blockquote':
        endRun();
        lines.addAll([
          for (final line in _htmlBlocks(node.nodes)) '> $line'.trimRight(),
          '',
        ]);
      case 'p' ||
          'div' ||
          'section' ||
          'article' ||
          'details' ||
          'summary' ||
          'table' ||
          'thead' ||
          'tbody' ||
          'tr' ||
          'th' ||
          'td':
        endRun();
        lines.addAll(_htmlBlocks(node.nodes));
      case 'hr':
        endRun();
      default:
        run.write(_htmlInline(node));
    }
  }
  endRun();
  return lines;
}

String _htmlInline(dom.Node node) {
  if (node is dom.Text) {
    return node.text
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAllMapped(RegExp(r'[\\`*_\[\]<]'), (match) => '\\${match[0]}');
  }
  if (node is! dom.Element) return '';
  final children = node.nodes.map(_htmlInline).join();
  switch (node.localName) {
    case 'code' || 'tt' || 'kbd' || 'samp':
      final code = node.text;
      if (code.trim().isEmpty) return '';
      return code.contains('`') ? '`` $code ``' : '`$code`';
    case 'a':
      final href = node.attributes['href']?.trim() ?? '';
      return href.isEmpty || children.trim().isEmpty
          ? children
          : '[$children]($href)';
    case 'strong' || 'b' when children.trim().isNotEmpty:
      return '**${children.trim()}**';
    case 'em' || 'i' when children.trim().isNotEmpty:
      return '*${children.trim()}*';
    case 'br':
      return '\n';
    case 'script' || 'style' || 'img':
      return '';
  }
  return children;
}

/// Provider for [AgentChangelogService].
final agentChangelogServiceProvider = Provider<AgentChangelogService>((ref) {
  final client = http.Client();
  ref.onDispose(client.close);
  return AgentChangelogService(client: client);
});
