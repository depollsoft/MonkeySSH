import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/models/window_linked_artifact.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';

void main() {
  group('WindowLinkedArtifact URL & path validation', () {
    test('accepts normalized HTTPS URLs and rejects unsafe schemes', () {
      expect(
        normalizeSafeHttpsArtifactUrl(
          'HTTPS://GitHub.com:443/depollsoft/MonkeySSH/pull/482/',
        ),
        'https://github.com/depollsoft/MonkeySSH/pull/482',
      );
      expect(
        normalizeSafeHttpsArtifactUrl('https://example.com/a%2Fb/'),
        'https://example.com/a%2Fb',
      );
      expect(
        normalizeSafeHttpsArtifactUrl('https://example.com/a%2F'),
        'https://example.com/a%2F',
      );
      expect(
        normalizeSafeHttpsArtifactUrl('http://github.com/a/b/pull/1'),
        isNull,
      );
      expect(normalizeSafeHttpsArtifactUrl('javascript:alert(1)'), isNull);
      expect(normalizeSafeHttpsArtifactUrl('file:///etc/passwd'), isNull);
      expect(
        normalizeSafeHttpsArtifactUrl(
          'https://user:pass@github.com/a/b/pull/1',
        ),
        isNull,
      );
      expect(
        normalizeSafeHttpsArtifactUrl('https://github.com/a/b/pull/1 bad'),
        isNull,
      );
      expect(
        normalizeSafeHttpsArtifactUrl('https://example.com/${'a' * 2050}'),
        isNull,
      );
    });

    test('validates remote file paths and extracts filenames', () {
      expect(
        normalizeSafeRemoteArtifactPath('/Users/dev/MonkeySSH/docs/spec.md'),
        '/Users/dev/MonkeySSH/docs/spec.md',
      );
      expect(
        normalizeSafeRemoteArtifactPath('~/reports/perf.md'),
        '~/reports/perf.md',
      );
      expect(
        normalizeSafeRemoteArtifactPath(r'C:\Users\dev\report.md'),
        r'C:\Users\dev\report.md',
      );
      expect(normalizeSafeRemoteArtifactPath(''), isNull);
      expect(normalizeSafeRemoteArtifactPath('/'), isNull);
      expect(normalizeSafeRemoteArtifactPath('~'), isNull);
      expect(normalizeSafeRemoteArtifactPath('https://example.com/a'), isNull);
      expect(normalizeSafeRemoteArtifactPath('/tmp/bad\nname.md'), isNull);

      const posixFile = WindowLinkedArtifact(
        kind: LinkedArtifactKind.file,
        path: '/Users/dev/MonkeySSH/docs/reconnect-spec.md',
      );
      expect(posixFile.isLocalFile, isTrue);
      expect(posixFile.fileName, 'reconnect-spec.md');
      expect(posixFile.compactLabel, 'reconnect-spec.md');
      expect(posixFile.displayTitle, 'reconnect-spec.md');
      expect(
        posixFile.copyValue,
        '/Users/dev/MonkeySSH/docs/reconnect-spec.md',
      );
      expect(posixFile.parsedUri, isNull);

      const winFile = WindowLinkedArtifact(
        kind: LinkedArtifactKind.file,
        path: r'C:\Users\dev\Report.PDF',
      );
      expect(winFile.fileName, 'Report.PDF');
      expect(winFile.canonicalKey, r'file:c:\users\dev\report.pdf');

      const posixBackslashFile = WindowLinkedArtifact(
        kind: LinkedArtifactKind.file,
        path: r'/tmp/reports/report\2026.md',
      );
      expect(posixBackslashFile.fileName, r'report\2026.md');
      expect(
        posixBackslashFile.compactPathDisplay,
        r'…/reports/report\2026.md',
      );
    });

    test('classifies file artifact types from extensions and filenames', () {
      const cases = <(String, LinkedArtifactFileType)>[
        ('/Users/dev/docs/spec.md', LinkedArtifactFileType.markdown),
        ('/Users/dev/docs/README.MARKDOWN', LinkedArtifactFileType.markdown),
        ('/Users/dev/docs/post.mdx', LinkedArtifactFileType.markdown),
        ('/tmp/shots/hero-dark.png', LinkedArtifactFileType.image),
        ('/tmp/shots/logo.SVG', LinkedArtifactFileType.image),
        ('/tmp/shots/photo.heic', LinkedArtifactFileType.image),
        ('/tmp/shots/banner.webp', LinkedArtifactFileType.image),
        ('/tmp/captures/demo.mp4', LinkedArtifactFileType.video),
        ('/tmp/captures/clip.MOV', LinkedArtifactFileType.video),
        ('/tmp/captures/capture.webm', LinkedArtifactFileType.video),
        ('/tmp/coverage/index.html', LinkedArtifactFileType.html),
        ('/tmp/coverage/report.HTM', LinkedArtifactFileType.html),
        (r'C:\Users\dev\Report.PDF', LinkedArtifactFileType.pdf),
        ('/tmp/audio/voice-memo.m4a', LinkedArtifactFileType.audio),
        ('/tmp/audio/sample.flac', LinkedArtifactFileType.audio),
        ('/Users/dev/app/lib/main.dart', LinkedArtifactFileType.code),
        ('/Users/dev/app/cmd/main.go', LinkedArtifactFileType.code),
        ('/Users/dev/app/src/index.d.ts', LinkedArtifactFileType.code),
        ('/Users/dev/app/Dockerfile', LinkedArtifactFileType.code),
        ('/Users/dev/app/Dockerfile.prod', LinkedArtifactFileType.code),
        ('/Users/dev/app/Makefile', LinkedArtifactFileType.code),
        ('/Users/dev/app/CMakeLists.txt', LinkedArtifactFileType.code),
        ('/Users/dev/app/config.json', LinkedArtifactFileType.data),
        ('/Users/dev/app/pubspec.yaml', LinkedArtifactFileType.data),
        ('/Users/dev/app/Cargo.toml', LinkedArtifactFileType.data),
        ('/Users/dev/app/.env', LinkedArtifactFileType.data),
        ('/Users/dev/app/.env.production', LinkedArtifactFileType.data),
        ('/Users/dev/app/.gitignore', LinkedArtifactFileType.data),
        (
          '/Users/dev/reports/bench-2026.csv',
          LinkedArtifactFileType.spreadsheet,
        ),
        ('/Users/dev/reports/metrics.xlsx', LinkedArtifactFileType.spreadsheet),
        ('/Users/dev/scripts/deploy.sh', LinkedArtifactFileType.shell),
        ('/Users/dev/scripts/build.ps1', LinkedArtifactFileType.shell),
        ('/Users/dev/.zshrc', LinkedArtifactFileType.shell),
        ('/Users/dev/changes/fix.patch', LinkedArtifactFileType.diff),
        ('/Users/dev/changes/pr.diff', LinkedArtifactFileType.diff),
        ('/Users/dev/dist/release.tar.gz', LinkedArtifactFileType.archive),
        ('/Users/dev/dist/bundle.zip', LinkedArtifactFileType.archive),
        ('/Users/dev/logs/session.log', LinkedArtifactFileType.text),
        ('/Users/dev/notes.txt', LinkedArtifactFileType.text),
        ('/Users/dev/repo/LICENSE', LinkedArtifactFileType.text),
        ('/Users/dev/repo/README', LinkedArtifactFileType.text),
        ('/Users/dev/build/output.bin', LinkedArtifactFileType.generic),
        ('/Users/dev/build/artifact', LinkedArtifactFileType.generic),
        ('/Users/dev/.unknown', LinkedArtifactFileType.generic),
        ('/Users/dev/trailing.', LinkedArtifactFileType.generic),
        (r'/tmp/reports/report\2026.md', LinkedArtifactFileType.markdown),
        (r'/tmp/C:\README', LinkedArtifactFileType.generic),
        ('/tmp/ README', LinkedArtifactFileType.generic),
      ];

      for (final (rawPath, expected) in cases) {
        final artifact = WindowLinkedArtifact(
          kind: LinkedArtifactKind.file,
          path: rawPath,
        );
        expect(
          artifact.fileType,
          expected,
          reason: 'Expected $expected for $rawPath',
        );
        expect(
          LinkedArtifactFileType.fromPath(rawPath),
          expected,
          reason: 'Expected fromPath($rawPath) == $expected',
        );
        expect(
          LinkedArtifactFileType.fromFileName(artifact.fileName),
          expected,
          reason: 'Expected fromFileName(${artifact.fileName}) == $expected',
        );
        expect(artifact.categoryDisplayLabel, expected.displayLabel);
        expect(artifact.referenceLabel, expected.displayLabel);
      }

      expect(
        LinkedArtifactFileType.fromFileName(r'C:\README'),
        LinkedArtifactFileType.generic,
      );
      expect(
        LinkedArtifactFileType.fromFileName(' README'),
        LinkedArtifactFileType.generic,
      );
      expect(
        LinkedArtifactFileType.fromFileName('README'),
        LinkedArtifactFileType.text,
      );

      const pr = WindowLinkedArtifact(
        kind: LinkedArtifactKind.pullRequest,
        url: 'https://github.com/depollsoft/MonkeySSH/pull/482',
      );
      expect(pr.fileType, isNull);
      expect(pr.categoryDisplayLabel, 'Pull request');

      const link = WindowLinkedArtifact(
        kind: LinkedArtifactKind.link,
        url: 'https://example.com/report.pdf',
      );
      expect(link.fileType, isNull);
      expect(link.categoryDisplayLabel, 'Link');
    });

    test('restricts direct-open URLs to recognized PR and issue paths', () {
      const recognized = [
        (
          LinkedArtifactKind.pullRequest,
          'https://github.com/depollsoft/MonkeySSH/pull/482',
        ),
        (
          LinkedArtifactKind.pullRequest,
          'https://www.github.com/depollsoft/MonkeySSH/pull/482/files',
        ),
        (
          LinkedArtifactKind.pullRequest,
          'https://gitlab.com/group/sub/repo/-/merge_requests/91',
        ),
        (
          LinkedArtifactKind.pullRequest,
          'https://bitbucket.org/team/repo/pull-requests/12',
        ),
        (
          LinkedArtifactKind.pullRequest,
          'https://codeberg.org/dev/app/pulls/7',
        ),
        (
          LinkedArtifactKind.pullRequest,
          'https://dev.azure.com/org/proj/_git/repo/pullrequest/55',
        ),
        (
          LinkedArtifactKind.pullRequest,
          'https://acme.visualstudio.com/proj/_git/repo/pullrequest/19',
        ),
        (
          LinkedArtifactKind.issue,
          'https://github.com/depollsoft/MonkeySSH/issues/87',
        ),
        (LinkedArtifactKind.issue, 'https://gitlab.com/org/repo/-/issues/14'),
        (LinkedArtifactKind.issue, 'https://bitbucket.org/team/repo/issues/9'),
        (LinkedArtifactKind.issue, 'https://codeberg.org/dev/app/issues/3'),
      ];
      for (final (kind, url) in recognized) {
        final artifact = WindowLinkedArtifact(kind: kind, url: url);
        expect(
          artifact.isRecognizedDirectOpenUrl,
          isTrue,
          reason: 'Expected direct open for $kind $url',
        );
      }

      const requiresSheet = [
        (
          LinkedArtifactKind.pullRequest,
          'https://git.internal.corp/org/repo/pull/12',
        ),
        (
          LinkedArtifactKind.pullRequest,
          'https://github.com/depollsoft/MonkeySSH/issues/482',
        ),
        (
          LinkedArtifactKind.pullRequest,
          'https://github.com/depollsoft/MonkeySSH',
        ),
        (LinkedArtifactKind.issue, 'https://jira.internal.corp/browse/APP-42'),
        (LinkedArtifactKind.link, 'https://example.com/some-link'),
      ];
      for (final (kind, url) in requiresSheet) {
        final artifact = WindowLinkedArtifact(kind: kind, url: url);
        expect(
          artifact.isRecognizedDirectOpenUrl,
          isFalse,
          reason: 'Expected sheet inspection before opening $url',
        );
      }
    });

    test('formats GitHub and GitLab compact labels and references', () {
      const gh = WindowLinkedArtifact(
        kind: LinkedArtifactKind.pullRequest,
        url: 'https://github.com/depollsoft/MonkeySSH/pull/482',
        repo: 'depollsoft/MonkeySSH',
        number: 482,
        status: LinkedArtifactStatus.open,
      );
      expect(gh.compactLabel, '#482');
      expect(gh.isMonoCompactLabel, isTrue);
      expect(gh.referenceLabel, 'depollsoft/MonkeySSH#482');

      const gl = WindowLinkedArtifact(
        kind: LinkedArtifactKind.pullRequest,
        url: 'https://gitlab.com/org/repo/-/merge_requests/91',
        repo: 'org/repo',
        number: 91,
        status: LinkedArtifactStatus.draft,
      );
      expect(gl.compactLabel, '!91');
      expect(gl.referenceLabel, 'org/repo!91');
    });
  });

  group('Sorting and MonkeyMux snapshot parsing', () {
    test(
      'fallback keeps active PRs first and sorts remaining items by recency',
      () {
        const file = WindowLinkedArtifact(
          kind: LinkedArtifactKind.file,
          path: '/Users/dev/MonkeySSH/docs/spec.md',
          createdAtEpochSeconds: 300,
        );
        const mergedPr = WindowLinkedArtifact(
          kind: LinkedArtifactKind.pullRequest,
          url: 'https://github.com/depollsoft/MonkeySSH/pull/400',
          number: 400,
          status: LinkedArtifactStatus.merged,
          createdAtEpochSeconds: 250,
        );
        const openIssue = WindowLinkedArtifact(
          kind: LinkedArtifactKind.issue,
          url: 'https://github.com/depollsoft/MonkeySSH/issues/87',
          number: 87,
          status: LinkedArtifactStatus.open,
          createdAtEpochSeconds: 150,
        );
        const openPrOlder = WindowLinkedArtifact(
          kind: LinkedArtifactKind.pullRequest,
          url: 'https://github.com/depollsoft/MonkeySSH/pull/481',
          number: 481,
          status: LinkedArtifactStatus.open,
          createdAtEpochSeconds: 100,
        );
        const draftPrNewer = WindowLinkedArtifact(
          kind: LinkedArtifactKind.pullRequest,
          url: 'https://github.com/depollsoft/MonkeySSH/pull/482',
          number: 482,
          status: LinkedArtifactStatus.draft,
          createdAtEpochSeconds: 200,
        );

        final summary = LinkedArtifactsSummary.from([
          file,
          mergedPr,
          openIssue,
          openPrOlder,
          draftPrNewer,
        ])!;
        expect(summary.primary, draftPrNewer);
        expect(summary.ordered, [
          draftPrNewer,
          openPrOlder,
          file,
          mergedPr,
          openIssue,
        ]);
        expect(summary.extraCount, 4);
        expect(summary.opensDirectly, isFalse);
        expect(summary.isGenericCountOnly, isFalse);
      },
    );

    test(
      'honors explicit MonkeyMux order and pinned overrides over timestamps',
      () {
        const pinnedSpec = WindowLinkedArtifact(
          kind: LinkedArtifactKind.file,
          path: '/Users/dev/MonkeySSH/docs/spec.md',
          pinned: true,
          order: 1,
          createdAtEpochSeconds: 100,
        );
        const primaryPr = WindowLinkedArtifact(
          kind: LinkedArtifactKind.pullRequest,
          url: 'https://github.com/depollsoft/MonkeySSH/pull/482',
          number: 482,
          status: LinkedArtifactStatus.open,
          pinned: true,
          order: 2,
          createdAtEpochSeconds: 150,
        );
        const secondaryPr = WindowLinkedArtifact(
          kind: LinkedArtifactKind.pullRequest,
          url: 'https://github.com/depollsoft/MonkeySSH/pull/485',
          number: 485,
          status: LinkedArtifactStatus.open,
          pinned: false,
          order: 3,
          createdAtEpochSeconds: 400,
        );
        const backgroundIssue = WindowLinkedArtifact(
          kind: LinkedArtifactKind.issue,
          url: 'https://github.com/depollsoft/MonkeySSH/issues/12',
          number: 12,
          status: LinkedArtifactStatus.open,
          pinned: false,
          order: 4,
          createdAtEpochSeconds: 500,
        );

        final summary = LinkedArtifactsSummary.from([
          backgroundIssue,
          secondaryPr,
          primaryPr,
          pinnedSpec,
        ])!;
        expect(summary.primary, pinnedSpec);
        expect(summary.ordered, [
          pinnedSpec,
          primaryPr,
          secondaryPr,
          backgroundIssue,
        ]);
      },
    );

    test(
      'respects explicit pinned flag in fallback sort when order is absent',
      () {
        const unpinnedOpenPr = WindowLinkedArtifact(
          kind: LinkedArtifactKind.pullRequest,
          url: 'https://github.com/depollsoft/MonkeySSH/pull/485',
          number: 485,
          status: LinkedArtifactStatus.open,
          pinned: false,
          createdAtEpochSeconds: 300,
        );
        const pinnedFile = WindowLinkedArtifact(
          kind: LinkedArtifactKind.file,
          path: '/Users/dev/MonkeySSH/docs/plan.md',
          pinned: true,
          createdAtEpochSeconds: 100,
        );
        const newerFile = WindowLinkedArtifact(
          kind: LinkedArtifactKind.file,
          path: '/Users/dev/MonkeySSH/reports/bench.md',
          createdAtEpochSeconds: 400,
        );

        expect(
          sortWindowLinkedArtifacts([unpinnedOpenPr, pinnedFile, newerFile]),
          [pinnedFile, newerFile, unpinnedOpenPr],
        );
      },
    );

    test('parses PR, issue, and file linkedArtifacts from window JSON', () {
      final window = parseMonkeyMuxWindowSnapshotForTesting(<String, Object?>{
        'id': '@3',
        'index': 2,
        'name': 'Codex',
        'active': true,
        'linkedArtifacts': [
          {
            'kind': 'pull_request',
            'url': 'https://github.com/depollsoft/MonkeySSH/pull/1447',
            'title': 'Show linked PR pills in chats',
            'repo': 'depollsoft/MonkeySSH',
            'number': 1447,
            'status': 'open',
            'pinned': true,
            'order': 1,
            'createdAt': 1700000100,
            'updatedAt': 1700000200,
          },
          {
            'kind': 'file',
            'path': '/Users/dev/MonkeySSH/docs/plan.md',
            'title': 'Implementation plan',
            'status': 'draft',
            'order': 2,
            'createdAt': 1700000150,
          },
          {'kind': 'pull_request', 'url': 'javascript:alert(1)'},
          {'kind': 'file', 'path': 'https://example.com/not-a-path'},
          {
            'kind': 'future_kind',
            'url': 'https://example.com/future',
            'title': 'Future artifact',
          },
        ],
      });
      expect(window, isNotNull);
      expect(window!.linkedArtifacts, hasLength(3));
      expect(window.linkedArtifacts[0].kind, LinkedArtifactKind.pullRequest);
      expect(window.linkedArtifacts[0].number, 1447);
      expect(window.linkedArtifacts[0].pinned, isTrue);
      expect(window.linkedArtifacts[0].order, 1);
      expect(window.linkedArtifacts[1].kind, LinkedArtifactKind.file);
      expect(
        window.linkedArtifacts[1].path,
        '/Users/dev/MonkeySSH/docs/plan.md',
      );
      expect(window.linkedArtifacts[1].isLocalFile, isTrue);
      expect(window.linkedArtifacts[1].pinned, isFalse);
      expect(window.linkedArtifacts[1].order, 2);
      // Forward-compatibility fallback for unknown future URL kind without order.
      expect(window.linkedArtifacts[2].kind, LinkedArtifactKind.link);
      expect(window.linkedArtifacts[2].rawKind, 'future_kind');
      expect(window.linkedArtifacts[2].pinned, isNull);
      expect(window.linkedArtifacts[2].order, isNull);
    });

    test(
      'serializes enum-only status, pinned, order, and sessionId in toJson',
      () {
        const artifact = WindowLinkedArtifact(
          kind: LinkedArtifactKind.pullRequest,
          url: 'https://github.com/depollsoft/MonkeySSH/pull/482',
          status: LinkedArtifactStatus.draft,
          pinned: false,
          order: 3,
          sessionId: 'sess-123',
        );
        final encoded = artifact.toJson();
        expect(encoded['status'], 'draft');
        expect(encoded['pinned'], isFalse);
        expect(encoded['order'], 3);
        expect(encoded['sessionId'], 'sess-123');
        final decoded = WindowLinkedArtifact.fromJson(encoded);
        expect(decoded, isNotNull);
        expect(decoded!.kind, LinkedArtifactKind.pullRequest);
        expect(decoded.url, artifact.url);
        expect(decoded.status, LinkedArtifactStatus.draft);
        expect(decoded.rawStatus, 'draft');
        expect(decoded.pinned, isFalse);
        expect(decoded.order, 3);
        expect(decoded.sessionId, 'sess-123');
      },
    );

    test('windowOwnsAcpSession scopes bridge ownership to acpSessionId', () {
      const window = TmuxWindow(
        id: '@2',
        index: 1,
        name: 'Codex',
        isActive: true,
        nativeAcpBridgeId: 'bridge-new',
        nativeAcpPreviousBridgeIds: ['bridge-old'],
        nativeAcpSessionId: 'sess-a',
      );
      expect(
        MonkeyMuxService.windowOwnsAcpSession(
          window,
          bridgeId: 'bridge-new',
          acpSessionId: 'sess-a',
        ),
        isTrue,
      );
      expect(
        MonkeyMuxService.windowOwnsAcpSession(
          window,
          bridgeId: 'bridge-old',
          acpSessionId: 'sess-a',
          includePrevious: true,
        ),
        isTrue,
      );
      expect(
        MonkeyMuxService.windowOwnsAcpSession(
          window,
          bridgeId: 'bridge-new',
          acpSessionId: 'sess-fork',
        ),
        isFalse,
      );
      expect(
        MonkeyMuxService.windowOwnsAcpSession(
          window,
          bridgeId: 'bridge-old',
          acpSessionId: 'sess-a',
        ),
        isFalse,
      );
    });

    test(
      'resolveRequestedSftpPath preserves POSIX backslashes when literal',
      () {
        expect(
          resolveRequestedSftpPath(
            r'/tmp/report\2026.md',
            preservePosixBackslashes: true,
          ),
          r'/tmp/report\2026.md',
        );
        expect(
          resolveRequestedSftpPath(
            r'C:\Users\dev\report.md',
            preservePosixBackslashes: true,
          ),
          'C:/Users/dev/report.md',
        );
      },
    );
  });
}
