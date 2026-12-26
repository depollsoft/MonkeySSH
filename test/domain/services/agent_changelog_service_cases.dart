import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:monkeyssh/domain/models/agent_changelog.dart';
import 'package:monkeyssh/domain/models/agent_runtime_info.dart';
import 'package:monkeyssh/domain/services/agent_changelog_service.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';

AgentRuntimeInfo _runtime(
  AgentChangelogSource? source, {
  String? installed,
  String? latest,
}) => AgentRuntimeInfo(
  definition: AgentRuntimeDefinition(
    id: 'cli:test',
    label: 'Test',
    kind: AgentRuntimeKind.cli,
    executableNames: const ['test'],
    changelog: source,
  ),
  status: installed != null && latest != null && installed != latest
      ? AgentRuntimeStatus.updateAvailable
      : AgentRuntimeStatus.installed,
  installedVersion: installed,
  latestVersion: latest,
);

const _file = AgentChangelogSource.gitHubFile(
  'example/agent',
  path: 'packages/cli/CHANGELOG.md',
);

AgentChangelogService _serving(String body) => AgentChangelogService(
  client: MockClient((_) async => http.Response.bytes(utf8.encode(body), 200)),
);

Future<List<AgentChangelogRelease>> _parse(String markdown) =>
    parseMarkdownChangelog(
      Stream.fromIterable(const LineSplitter().convert(markdown)),
      page: Uri.parse(
        'https://github.com/example/agent/blob/HEAD/CHANGELOG.md',
      ),
    ).toList();

Iterable<String> _versions(AgentChangelog changelog) =>
    changelog.releases.map((release) => release.version);

/// Registers tests for [AgentChangelogService].
void registerDomainServicesAgentChangelogServiceTests() {
  group('agent_changelog_service', () {
    test('every agent that can be installed has a changelog', () {
      for (final definition in agentRuntimeDefinitions) {
        expect(
          definition.changelog,
          definition.deprecated ? isNull : isNotNull,
          reason: definition.id,
        );
      }
    });

    test('lists what an update adds and nothing past it', () async {
      final service = _serving('''
# Changelog

## Unreleased

- Not out yet

## 1.4.0

- Released, but not offered as an update yet

## 1.3.0

- Third

## 1.2.0

- Second

## 1.1.0

- Installed

## 1.0.0

- Old
''');
      final changelog = await service.load(
        _runtime(_file, installed: '1.1.0', latest: '1.3.0'),
      );
      expect(_versions(changelog), ['1.3.0', '1.2.0']);
      expect(changelog.since, '1.1.0');
      expect(changelog.reachesInstalled, isTrue);
      expect(changelog.unpublishedVersion, isNull);
    });

    test('lists the latest releases without an update', () async {
      final service = _serving(
        [for (var n = 9; n > 0; n--) '## 1.$n.0\n\n- Change $n\n'].join('\n'),
      );
      final changelog = await service.load(
        _runtime(_file, installed: '1.8.0', latest: '1.8.0'),
      );
      expect(_versions(changelog), ['1.8.0', '1.7.0', '1.6.0']);
      expect(changelog.since, isNull);
    });

    test('falls back to the latest notes when the update has none', () async {
      final service = _serving('## 1.1.0\n\n- Newest\n\n## 1.0.0\n\n- Old\n');
      final changelog = await service.load(
        _runtime(_file, installed: '1.1.0', latest: '1.2.0'),
      );
      expect(_versions(changelog), ['1.1.0', '1.0.0']);
      expect(changelog.since, isNull);
      expect(changelog.unpublishedVersion, '1.2.0');
    });

    test(
      'reports a changelog that ends before the installed version',
      () async {
        final service = _serving('## 3.0.0\n\n- C\n\n## 2.0.0\n\n- B\n');
        final changelog = await service.load(
          _runtime(_file, installed: '1.0.0', latest: '3.0.0'),
        );
        expect(_versions(changelog), ['3.0.0', '2.0.0']);
        expect(changelog.reachesInstalled, isFalse);
      },
    );

    test('ignores the build revision in a Muse Code version', () async {
      final service = _serving('## 1.5.5\n\n- B\n\n## 1.5.0\n\n- A\n');
      final changelog = await service.load(
        _runtime(_file, installed: '1.5.0-R9.1', latest: '1.5.5-R11.2'),
      );
      expect(_versions(changelog), ['1.5.5']);
      expect(changelog.unpublishedVersion, isNull);

      // A new build of the installed release has no notes of its own.
      final rebuild = await service.load(
        _runtime(_file, installed: '1.5.5-R9.1', latest: '1.5.5-R11.2'),
      );
      expect(_versions(rebuild), ['1.5.5', '1.5.0']);
      expect(rebuild.since, isNull);
      expect(rebuild.unpublishedVersion, '1.5.5-R11.2');
    });

    test(
      'finds newer releases listed below a patch to an older line',
      () async {
        final service = _serving(
          '## 1.2.0\n\n- D\n\n## 1.0.1\n\n- Patch\n\n## 1.1.0\n\n- C\n\n'
          '## 1.0.0\n\n- A\n',
        );
        final changelog = await service.load(
          _runtime(_file, installed: '1.0.1', latest: '1.2.0'),
        );
        expect(_versions(changelog), ['1.2.0', '1.1.0']);
      },
    );

    test('stops reading soon after the installed version', () async {
      var sent = 0;
      final stopped = Completer<void>();
      Stream<List<int>> body() async* {
        try {
          for (var n = 500; n > 0; n--) {
            sent++;
            yield utf8.encode('## 1.$n.0\n\n- Change $n\n\n');
            await Future<void>.delayed(Duration.zero);
          }
        } finally {
          stopped.complete();
        }
      }

      final service = AgentChangelogService(
        client: MockClient.streaming(
          (request, bodyStream) async => http.StreamedResponse(body(), 200),
        ),
      );
      final changelog = await service.load(
        _runtime(_file, installed: '1.498.0', latest: '1.500.0'),
      );
      expect(_versions(changelog), ['1.500.0', '1.499.0']);
      await stopped.future;
      expect(sent, lessThan(20));
    });

    test('reads version and date from each heading style', () async {
      final releases = await _parse('''
## [0.120.0](https://github.com/a/b/compare/v0.119.2...v0.120.0) (2026-12-24)

* A

## v2.6.7 — 2026-12-22

- B

## [1.12.0] - 2026-12-21

- C

## 1.5.5

*December 3, 2026*

- D

## 2.0.0-beta.1

- E
''');
      expect(
        {for (final release in releases) release.version: release.date},
        {
          '0.120.0': DateTime.utc(2026, 12, 24),
          '2.6.7': DateTime.utc(2026, 12, 22),
          '1.12.0': DateTime.utc(2026, 12, 21),
          '1.5.5': DateTime.utc(2026, 12, 3),
          '2.0.0-beta.1': null,
        },
      );
      expect(releases[3].blocks, ['- D']);
    });

    test('keeps entries whole and drops what a card cannot use', () async {
      final release = (await _parse('''
## 1.0.0

<!-- generated -->
### Release v1.0.0

![Screenshot](https://example.com/a.png)

### Features

* one ([#1](https://github.com/a/b/issues/1)) ([f623ebb](https://github.com/a/b/commit/f623ebbc5bd7))
- two, see [the guide](docs/guide.md#top)
  with a second line

  ```md
## not a release
  ```

A paragraph.

---

### Empty
''')).single;
      const guide =
          'https://github.com/example/agent/blob/HEAD/docs/guide.md#top';
      const fence = '```';
      expect(release.blocks, [
        '### Features',
        '* one ([#1](https://github.com/a/b/issues/1))',
        '''
- two, see [the guide]($guide)
  with a second line

  ${fence}md
## not a release
  $fence''',
        'A paragraph.',
      ]);
      expect(release.changeCount, 3);
    });

    test('shortens a release at whole entries', () {
      const release = AgentChangelogRelease(
        version: '1.0.0',
        blocks: ['### **New**', '- a', '- b', '### Fixed', '- c'],
      );
      expect(release.toMarkdown(), '**New**\n\n- a\n- b\n\n**Fixed**\n\n- c');
      expect(release.toMarkdown(maxChanges: 2), '**New**\n\n- a\n- b');
    });

    test("reads an RSS feed's items for this agent as Markdown", () async {
      String item(String title, String html) =>
          '''
<item><title>$title</title><pubDate>Wed, 23 Dec 2026 00:00:00 GMT</pubDate>
<content:encoded>${const HtmlEscape().convert(html)}</content:encoded></item>''';
      const source = AgentChangelogSource(
        url: 'https://example.com/rss.xml',
        page: 'https://example.com/changelog',
        format: AgentChangelogFormat.rss,
        titlePattern: r'^Agent CLI (\d\S*)$',
      );
      const html = '''
<h2>New</h2>
<ul>
<li>Set <code>--effort</code> in a_b (<a href="https://example.com/1">#1</a>)<ul><li>Nested</li></ul></li>
<li><strong>Bold</strong> &amp; plain<img src="x.png"></li>
</ul>''';
      final items = [
        item('Agent Desktop 9.0.0', '<p>Other product</p>'),
        item('Agent CLI 1.1.0', html),
        item('Agent CLI 1.0.0', '<p>Old</p>'),
      ].join();
      final service = _serving(
        '<?xml version="1.0"?><rss><channel><title>All</title>$items</channel></rss>',
      );
      final changelog = await service.load(
        _runtime(source, installed: '1.0.0', latest: '1.1.0'),
      );
      final release = changelog.releases.single;
      expect(release.version, '1.1.0');
      expect(release.date, DateTime.utc(2026, 12, 23));
      expect(release.blocks, [
        '### New',
        '- Set `--effort` in a\\_b ([#1](https://example.com/1))\n  - Nested',
        '- **Bold** & plain',
      ]);
    });

    test('reads GitHub releases without previews', () async {
      final requests = <http.Request>[];
      final service = AgentChangelogService(
        client: MockClient((request) async {
          requests.add(request);
          return http.Response(
            jsonEncode([
              {'tag_name': 'v1.2.0-rc.1', 'prerelease': true, 'body': '- RC'},
              {'tag_name': 'v1.1.0', 'draft': true, 'body': '- Draft'},
              {
                'tag_name': 'v1.1.0',
                'published_at': '2026-12-24T12:00:00Z',
                'body': '# Agent v1.1.0\r\n\r\n- New\r\n',
              },
              {'tag_name': 'nightly', 'body': '- Nightly'},
              {'tag_name': 'v1.0.0', 'body': null},
            ]),
            200,
          );
        }),
      );
      const source = AgentChangelogSource.gitHubReleases('example/agent');
      final changelog = await service.load(
        _runtime(source, installed: '1.1.0', latest: '1.1.0'),
      );
      expect(_versions(changelog), ['1.1.0', '1.0.0']);
      expect(changelog.releases.first.blocks, ['- New']);
      expect(changelog.releases.first.date, isNotNull);
      expect(changelog.releases.last.blocks, isEmpty);
      expect(requests.single.url.host, 'api.github.com');
    });

    group('GitHub release pages', () {
      const source = AgentChangelogSource.gitHubReleases('example/agent');
      late List<String> read;

      /// Serves [pages] of tags. A tag with a `-` is a preview.
      AgentChangelogService paged(List<String> Function(int page) pages) {
        read = [];
        return AgentChangelogService(
          client: MockClient((request) async {
            final page = request.url.queryParameters['page'] ?? '1';
            read.add(page);
            final next = request.url.replace(
              queryParameters: {'page': '${int.parse(page) + 1}'},
            );
            final tags = pages(int.parse(page));
            return http.Response(
              jsonEncode([
                for (final tag in tags)
                  {
                    'tag_name': tag,
                    'prerelease': tag.contains('-'),
                    'body': '- Notes of $tag',
                  },
              ]),
              200,
              headers: {
                if (pages(int.parse(page) + 1).isNotEmpty)
                  'link': '<$next>; rel="next", <$next>; rel="last"',
              },
            );
          }),
        );
      }

      test('are read until the changes are complete', () async {
        final service = paged(
          (page) => switch (page) {
            1 => ['v1.3.0', 'v1.3.0-canary.2', 'v1.3.0-canary.1'],
            // The first one moved here while the first page was read.
            2 => ['v1.3.0', 'v1.2.0', 'v1.1.0', 'v1.0.2', 'v1.0.1'],
            3 => ['v1.0.0'],
            _ => [],
          },
        );
        final changelog = await service.load(
          _runtime(source, installed: '1.1.0', latest: '1.3.0'),
        );
        expect(_versions(changelog), ['1.3.0', '1.2.0']);
        expect(changelog.reachesInstalled, isTrue);
        expect(read, ['1', '2']);
      });

      test('find an installed version that is not on the first one', () async {
        final service = paged(
          (page) => page > 3 ? [] : ['v1.${9 - page}.0', 'v2.0.0-rc.$page'],
        );
        final changelog = await service.load(
          _runtime(source, installed: '1.6.0'),
        );
        expect(_versions(changelog), ['1.6.0']);
        expect(read, ['1', '2', '3']);
      });

      test('stop at a limit', () async {
        final service = paged((page) => ['v1.${100 - page}.0']);
        final changelog = await service.load(
          _runtime(source, installed: '1.0.0', latest: '1.99.0'),
        );
        expect(changelog.releases, hasLength(5));
        expect(changelog.reachesInstalled, isFalse);
        expect(read, hasLength(5));
      });
    });

    test(
      'takes the version of a release tagged by date from its name',
      () async {
        final service = _serving(
          jsonEncode([
            {'tag_name': 'v0.21.6', 'name': 'Agent v0.21.6', 'body': '- C'},
            {
              'tag_name': 'v2026.9.24',
              'name': 'Agent v0.21.5 (v2026.9.24)',
              'body': '- B',
            },
            {
              'tag_name': 'v2026.9.21',
              'name': 'Agent v0.21.4 (2026.9.21)',
              'body': '- A',
            },
          ]),
        );
        const source = AgentChangelogSource.gitHubReleases('example/agent');
        final changelog = await service.load(
          _runtime(source, installed: '0.21.4', latest: '0.21.6'),
        );
        expect(_versions(changelog), ['0.21.6', '0.21.5']);
        expect(changelog.reachesInstalled, isTrue);
      },
    );

    test('lists the latest releases of an agent without a version', () async {
      final service = _serving(
        [for (var n = 9; n > 0; n--) '## 1.$n.0\n\n- Change $n\n'].join('\n'),
      );
      final changelog = await service.load(_runtime(_file));
      expect(_versions(changelog), ['1.9.0', '1.8.0', '1.7.0']);
      expect(changelog.since, isNull);
    });

    test('follows an index to the files of the releases it needs', () async {
      final paths = <String>[];
      final service = AgentChangelogService(
        client: MockClient((request) async {
          paths.add(request.url.path);
          final file = RegExp(r'CHANGELOG/(.+)\.md$')
              .firstMatch(request.url.path)?[1];
          return http.Response(
            file == null
                ? '''
- [Unreleased](CHANGELOG/Unreleased.md)
- [1.2.0](CHANGELOG/1.2.0.md) · [Raw](https://x/1.2.0.md)
- [1.1.0](CHANGELOG/1.1.0.md)
- [1.0.0](CHANGELOG/1.0.0.md)
'''
                : '## $file\n\n- Notes of $file\n',
            200,
          );
        }),
      );
      const source = AgentChangelogSource.gitHubFile(
        'example/agent',
        format: AgentChangelogFormat.markdownIndex,
      );
      final changelog = await service.load(
        _runtime(source, installed: '1.1.0', latest: '1.2.0'),
      );
      expect(changelog.releases.single.blocks, ['- Notes of 1.2.0']);
      expect(changelog.reachesInstalled, isTrue);
      // The older releases only show that the list is complete.
      expect(paths, [
        '/example/agent/HEAD/CHANGELOG.md',
        '/example/agent/HEAD/CHANGELOG/1.2.0.md',
      ]);

      final latest = await service.load(
        _runtime(source, installed: '1.1.0', latest: '1.1.0'),
      );
      expect(
        [for (final release in latest.releases) release.blocks.single],
        ['- Notes of 1.1.0', '- Notes of 1.0.0'],
      );
    });

    test('reuses a reply but retries after a failure', () async {
      var requests = 0;
      var now = DateTime(2026, 12, 25, 9);
      final service = AgentChangelogService(
        now: () => now,
        client: MockClient((_) async {
          requests++;
          return requests == 1
              ? http.Response('rate limited', 403)
              : http.Response('## 1.0.0\n\n- A\n', 200);
        }),
      );
      final runtime = _runtime(_file, installed: '1.0.0', latest: '1.0.0');
      await expectLater(
        service.load(runtime),
        throwsA(isA<AgentChangelogException>()),
      );
      await service.load(runtime);
      await service.load(runtime);
      expect(requests, 2);
      now = now.add(const Duration(minutes: 16));
      await service.load(runtime);
      expect(requests, 3);
    });

    test('reports a source without any release', () async {
      final runtime = _runtime(_file, installed: '1.0.0', latest: '1.0.0');
      await expectLater(
        _serving('# Changelog\n').load(runtime),
        throwsA(isA<AgentChangelogException>()),
      );
      await expectLater(
        _serving('').load(_runtime(null, installed: '1.0.0')),
        throwsA(isA<AgentChangelogException>()),
      );
    });
  });
}
