import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/window_linked_artifact.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';

void main() {
  group('WindowLinkedArtifact URL validation & recognition', () {
    test('accepts normalized HTTPS URLs and rejects unsafe schemes', () {
      expect(
        normalizeSafeHttpsArtifactUrl(
          'HTTPS://GitHub.com:443/depollsoft/MonkeySSH/pull/482/',
        ),
        'https://github.com/depollsoft/MonkeySSH/pull/482',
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

    test('restricts direct-open PRs to recognized code-hosting paths', () {
      const recognized = [
        'https://github.com/depollsoft/MonkeySSH/pull/482',
        'https://www.github.com/depollsoft/MonkeySSH/pull/482/files',
        'https://gitlab.com/group/sub/repo/-/merge_requests/91',
        'https://bitbucket.org/team/repo/pull-requests/12',
        'https://codeberg.org/dev/app/pulls/7',
        'https://dev.azure.com/org/proj/_git/repo/pullrequest/55',
        'https://acme.visualstudio.com/proj/_git/repo/pullrequest/19',
      ];
      for (final url in recognized) {
        final artifact = WindowLinkedArtifact(
          kind: LinkedArtifactKind.pullRequest,
          url: url,
        );
        expect(
          artifact.isRecognizedDirectOpenPr,
          isTrue,
          reason: 'Expected direct open for $url',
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
        (
          LinkedArtifactKind.issue,
          'https://github.com/depollsoft/MonkeySSH/issues/482',
        ),
        (LinkedArtifactKind.preview, 'https://preview.example.com/pr-482'),
      ];
      for (final (kind, url) in requiresSheet) {
        final artifact = WindowLinkedArtifact(kind: kind, url: url);
        expect(
          artifact.isRecognizedDirectOpenPr,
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

      const preview = WindowLinkedArtifact(
        kind: LinkedArtifactKind.preview,
        url: 'https://preview.example.com/build-4',
        status: LinkedArtifactStatus.ready,
      );
      expect(preview.compactLabel, 'Preview');
      expect(preview.isMonoCompactLabel, isFalse);
    });
  });

  group('Sorting and LinkedArtifactsSummary', () {
    test('prefers active PRs over merged PRs and other artifacts', () {
      const preview = WindowLinkedArtifact(
        kind: LinkedArtifactKind.preview,
        url: 'https://preview.example.com/1',
        createdAtEpochSeconds: 300,
      );
      const mergedPr = WindowLinkedArtifact(
        kind: LinkedArtifactKind.pullRequest,
        url: 'https://github.com/depollsoft/MonkeySSH/pull/400',
        number: 400,
        status: LinkedArtifactStatus.merged,
        createdAtEpochSeconds: 250,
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
        preview,
        mergedPr,
        openPrOlder,
        draftPrNewer,
      ])!;
      expect(summary.primary, draftPrNewer);
      expect(summary.ordered, [draftPrNewer, openPrOlder, mergedPr, preview]);
      expect(summary.extraCount, 3);
      expect(summary.opensDirectly, isFalse);
      expect(summary.isGenericCountOnly, isFalse);
    });

    test('condenses multiple non-PR links into generic count summary', () {
      const preview = WindowLinkedArtifact(
        kind: LinkedArtifactKind.preview,
        url: 'https://preview.example.com/1',
        createdAtEpochSeconds: 100,
      );
      const doc = WindowLinkedArtifact(
        kind: LinkedArtifactKind.document,
        url: 'https://docs.example.com/design',
        createdAtEpochSeconds: 200,
      );

      final summary = LinkedArtifactsSummary.from([preview, doc])!;
      expect(summary.isGenericCountOnly, isTrue);
      expect(summary.count, 2);
      expect(summary.opensDirectly, isFalse);
    });

    test('parses linkedArtifacts from MonkeyMux window snapshot JSON', () {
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
            'createdAt': 1700000100,
            'updatedAt': 1700000200,
          },
          {'kind': 'pull_request', 'url': 'javascript:alert(1)'},
          {
            'kind': 'future_kind',
            'url': 'https://example.com/future',
            'title': 'Future artifact',
          },
        ],
      });
      expect(window, isNotNull);
      expect(window!.linkedArtifacts, hasLength(2));
      expect(window.linkedArtifacts[0].kind, LinkedArtifactKind.pullRequest);
      expect(window.linkedArtifacts[0].number, 1447);
      expect(window.linkedArtifacts[0].status, LinkedArtifactStatus.open);
      // Forward-compatibility fallback for unknown future kind.
      expect(window.linkedArtifacts[1].kind, LinkedArtifactKind.link);
      expect(window.linkedArtifacts[1].rawKind, 'future_kind');
    });
  });
}
