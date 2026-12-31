import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/models/window_linked_artifact.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/host_notification_prefs_reader.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/remote_multiplexer_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_chat_actions_controller.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/screens/terminal_screen.dart';
import 'package:monkeyssh/presentation/widgets/linked_artifact_floating_bar.dart';
import 'package:monkeyssh/presentation/widgets/linked_artifact_icon.dart';
import 'package:monkeyssh/presentation/widgets/linked_artifacts_sheet.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_navigator.dart';

const _openPr = WindowLinkedArtifact(
  kind: LinkedArtifactKind.pullRequest,
  url: 'https://github.com/depollsoft/MonkeySSH/pull/482',
  title: 'Fix reconnect after sleep',
  repo: 'depollsoft/MonkeySSH',
  number: 482,
  status: LinkedArtifactStatus.open,
  createdAtEpochSeconds: 1700000200,
  updatedAtEpochSeconds: 1700000250,
);

const _draftPr = WindowLinkedArtifact(
  kind: LinkedArtifactKind.pullRequest,
  url: 'https://github.com/depollsoft/MonkeySSH/pull/483',
  title: 'Draft follow-up cleanup',
  repo: 'depollsoft/MonkeySSH',
  number: 483,
  status: LinkedArtifactStatus.draft,
  createdAtEpochSeconds: 1700000300,
  updatedAtEpochSeconds: 1700000350,
);

const _openIssue = WindowLinkedArtifact(
  kind: LinkedArtifactKind.issue,
  url: 'https://github.com/depollsoft/MonkeySSH/issues/87',
  title: 'Wake reconnect drops active mux session',
  repo: 'depollsoft/MonkeySSH',
  number: 87,
  status: LinkedArtifactStatus.open,
  createdAtEpochSeconds: 1700000180,
  updatedAtEpochSeconds: 1700000180,
);

const _localSpecFile = WindowLinkedArtifact(
  kind: LinkedArtifactKind.file,
  path: '/Users/dev/MonkeySSH/docs/reconnect-spec.md',
  title: 'Reconnect spec',
  status: LinkedArtifactStatus.ready,
  createdAtEpochSeconds: 1700000150,
  updatedAtEpochSeconds: 1700000150,
);

const _localUntitledFile = WindowLinkedArtifact(
  kind: LinkedArtifactKind.file,
  path: '/Users/dev/MonkeySSH/reports/bench-2026.csv',
  createdAtEpochSeconds: 1700000100,
);

const _unfamiliarPr = WindowLinkedArtifact(
  kind: LinkedArtifactKind.pullRequest,
  url: 'https://git.corp.internal/team/app/pull/19',
  title: 'Internal mirror PR',
  repo: 'team/app',
  number: 19,
  status: LinkedArtifactStatus.open,
  createdAtEpochSeconds: 1700000100,
);

Widget _wrap(Widget child, {Brightness brightness = Brightness.dark}) =>
    MaterialApp(
      theme: FluttyTheme.light,
      darkTheme: FluttyTheme.dark,
      themeMode: brightness == Brightness.dark
          ? ThemeMode.dark
          : ThemeMode.light,
      home: Scaffold(body: Center(child: child)),
    );

class _FakeMuxService extends Fake implements RemoteMultiplexerService {
  _FakeMuxService(this.windows);

  final List<TmuxWindow> windows;

  @override
  Future<List<TmuxWindow>> listWindows(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) async => windows;

  @override
  Stream<TmuxWindowChangeEvent> watchWindowChanges(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) => const Stream<TmuxWindowChangeEvent>.empty();
}

class _FakeSshSession extends Fake implements SshSession {
  @override
  int get connectionId => 7;

  @override
  int get hostId => 1;

  @override
  HostProject? get project => null;

  @override
  String? get remoteMuxSessionName => 'MonkeySSH';

  @override
  RemoteMuxBackend? get remoteMuxBackend => RemoteMuxBackend.monkeyMux;
}

class _FakeLocalNotifications extends Fake implements LocalNotificationService {
  @override
  Future<void> clearWindowNotification(int notificationId) async {}
}

class _FakeAcpManager extends Fake implements AcpSessionManager {
  @override
  AcpSessionManagerState get state => AcpSessionManagerState();

  @override
  Stream<AcpSessionManagerState> get states =>
      Stream.value(AcpSessionManagerState());
}

class _FakeTmuxService extends Fake implements TmuxService {
  @override
  Future<void> prefetchInstalledAgentTools(SshSession session) async {}
}

class _FakePresetService extends Fake implements AgentLaunchPresetService {
  @override
  Future<AgentLaunchPreset?> getPresetForHost(int hostId) async => null;
}

void main() {
  group('LinkedArtifactIcon', () {
    testWidgets(
      'selects distinct glyph variants for PRs, issues, and file types',
      (tester) async {
        const artifacts = <(WindowLinkedArtifact, LinkedArtifactGlyphKind)>[
          (_openPr, LinkedArtifactGlyphKind.prOpen),
          (_draftPr, LinkedArtifactGlyphKind.prDraft),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.pullRequest,
              url: 'https://github.com/depollsoft/MonkeySSH/pull/1',
              status: LinkedArtifactStatus.merged,
            ),
            LinkedArtifactGlyphKind.prMerged,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.pullRequest,
              url: 'https://github.com/depollsoft/MonkeySSH/pull/2',
              status: LinkedArtifactStatus.closed,
            ),
            LinkedArtifactGlyphKind.prClosed,
          ),
          (_openIssue, LinkedArtifactGlyphKind.issueOpen),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.issue,
              url: 'https://github.com/depollsoft/MonkeySSH/issues/2',
              status: LinkedArtifactStatus.closed,
            ),
            LinkedArtifactGlyphKind.issueClosed,
          ),
          (_localSpecFile, LinkedArtifactGlyphKind.fileMarkdown),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/preview.png',
            ),
            LinkedArtifactGlyphKind.fileImage,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/demo.mp4',
            ),
            LinkedArtifactGlyphKind.fileVideo,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/report.html',
            ),
            LinkedArtifactGlyphKind.fileHtml,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/spec.pdf',
            ),
            LinkedArtifactGlyphKind.filePdf,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/clip.mp3',
            ),
            LinkedArtifactGlyphKind.fileAudio,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/main.dart',
            ),
            LinkedArtifactGlyphKind.fileCode,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/config.json',
            ),
            LinkedArtifactGlyphKind.fileData,
          ),
          (_localUntitledFile, LinkedArtifactGlyphKind.fileSpreadsheet),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/deploy.sh',
            ),
            LinkedArtifactGlyphKind.fileShell,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/fix.patch',
            ),
            LinkedArtifactGlyphKind.fileDiff,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/release.zip',
            ),
            LinkedArtifactGlyphKind.fileArchive,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/notes.txt',
            ),
            LinkedArtifactGlyphKind.fileText,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.file,
              path: '/tmp/output.bin',
            ),
            LinkedArtifactGlyphKind.fileGeneric,
          ),
          (
            WindowLinkedArtifact(
              kind: LinkedArtifactKind.link,
              url: 'https://example.com/preview.png',
            ),
            LinkedArtifactGlyphKind.link,
          ),
        ];

        await tester.pumpWidget(
          _wrap(
            Wrap(
              children: [
                for (final (artifact, _) in artifacts)
                  LinkedArtifactIcon(artifact: artifact, color: Colors.white),
                const LinkedArtifactIcon(
                  genericLink: true,
                  color: Colors.white,
                ),
              ],
            ),
          ),
        );
        expect(tester.takeException(), isNull);

        final icons = tester
            .widgetList<LinkedArtifactIcon>(find.byType(LinkedArtifactIcon))
            .toList();
        expect(icons, hasLength(artifacts.length + 1));
        for (var i = 0; i < artifacts.length; i++) {
          expect(
            icons[i].resolvedGlyphKind,
            artifacts[i].$2,
            reason: 'Expected ${artifacts[i].$2} for ${artifacts[i].$1}',
          );
        }
        expect(icons.last.resolvedGlyphKind, LinkedArtifactGlyphKind.link);
      },
    );
  });

  group('LinkedArtifactFloatingBar', () {
    testWidgets('empty list renders nothing', (tester) async {
      await tester.pumpWidget(
        _wrap(
          LinkedArtifactFloatingBar(artifacts: const [], onOpenSheet: () {}),
        ),
      );
      expect(
        find.byKey(const ValueKey('linked-artifact-floating-bar')),
        findsNothing,
      );
    });

    testWidgets(
      'recognized PR and issue open externally, local file opens via SFTP, hold opens sheet',
      (tester) async {
        final launchedUrls = <Uri>[];
        final openedFiles = <String>[];
        var sheetOpened = 0;

        await tester.pumpWidget(
          _wrap(
            SizedBox(
              width: 600,
              child: LinkedArtifactFloatingBar(
                artifacts: const [_openPr, _openIssue, _localSpecFile],
                onOpenUrl: (uri) async => launchedUrls.add(uri),
                onOpenFile: (artifact) async => openedFiles.add(artifact.path!),
                onOpenSheet: () => sheetOpened++,
              ),
            ),
          ),
        );

        expect(find.text('#482'), findsOneWidget);
        expect(find.text('#87'), findsOneWidget);
        expect(find.text('Reconnect spec'), findsOneWidget);

        final specPillIcon = tester.widget<LinkedArtifactIcon>(
          find.descendant(
            of: find.byKey(const ValueKey('linked-artifact-floating-pill-2')),
            matching: find.byType(LinkedArtifactIcon),
          ),
        );
        expect(
          specPillIcon.resolvedGlyphKind,
          LinkedArtifactGlyphKind.fileMarkdown,
        );
        expect(
          find.bySemanticsLabel(RegExp('^Markdown Reconnect spec, Ready')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('linked-artifact-floating-pill-0')),
        );
        await tester.pump();
        expect(launchedUrls, [Uri.parse(_openPr.url!)]);

        await tester.tap(
          find.byKey(const ValueKey('linked-artifact-floating-pill-1')),
        );
        await tester.pump();
        expect(launchedUrls, [
          Uri.parse(_openPr.url!),
          Uri.parse(_openIssue.url!),
        ]);

        await tester.tap(
          find.byKey(const ValueKey('linked-artifact-floating-pill-2')),
        );
        await tester.pump();
        expect(openedFiles, [_localSpecFile.path]);
        expect(sheetOpened, 0);

        await tester.longPress(
          find.byKey(const ValueKey('linked-artifact-floating-pill-2')),
        );
        await tester.pump();
        expect(sheetOpened, 1);
      },
    );

    testWidgets('unfamiliar-host PR opens sheet before external navigation', (
      tester,
    ) async {
      Uri? launched;
      var sheetOpened = 0;

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 390,
            child: LinkedArtifactFloatingBar(
              artifacts: const [_unfamiliarPr],
              onOpenUrl: (uri) async => launched = uri,
              onOpenSheet: () => sheetOpened++,
            ),
          ),
        ),
      );

      await tester.tap(
        find.byKey(const ValueKey('linked-artifact-floating-pill-0')),
      );
      await tester.pump();
      expect(launched, isNull);
      expect(sheetOpened, 1);
    });

    testWidgets('caps visible pills at 4 and renders +N overflow pill', (
      tester,
    ) async {
      var sheetOpened = 0;
      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 800,
            child: LinkedArtifactFloatingBar(
              artifacts: const [
                _openPr,
                _draftPr,
                _openIssue,
                _localSpecFile,
                _localUntitledFile,
              ],
              onOpenSheet: () => sheetOpened++,
            ),
          ),
        ),
      );

      expect(find.text('#483'), findsOneWidget);
      expect(find.text('#482'), findsOneWidget);
      expect(find.text('#87'), findsOneWidget);
      expect(find.text('Reconnect spec'), findsOneWidget);
      expect(find.text('bench-2026.csv'), findsNothing);
      expect(find.text('+1'), findsOneWidget);

      await tester.ensureVisible(
        find.byKey(const ValueKey('linked-artifact-floating-more')),
      );
      await tester.tap(
        find.byKey(const ValueKey('linked-artifact-floating-more')),
      );
      await tester.pump();
      expect(sheetOpened, 1);
    });

    testWidgets(
      'renders pills in explicit MonkeyMux order even when a file leads an open PR',
      (tester) async {
        const pinnedFile = WindowLinkedArtifact(
          kind: LinkedArtifactKind.file,
          path: '/Users/dev/MonkeySSH/docs/reconnect-spec.md',
          title: 'Reconnect spec',
          pinned: true,
          order: 1,
          createdAtEpochSeconds: 100,
        );
        const secondaryPr = WindowLinkedArtifact(
          kind: LinkedArtifactKind.pullRequest,
          url: 'https://github.com/depollsoft/MonkeySSH/pull/482',
          number: 482,
          status: LinkedArtifactStatus.open,
          pinned: false,
          order: 2,
          createdAtEpochSeconds: 200,
        );

        await tester.pumpWidget(
          _wrap(
            SizedBox(
              width: 600,
              child: LinkedArtifactFloatingBar(
                artifacts: const [secondaryPr, pinnedFile],
                onOpenSheet: () {},
              ),
            ),
          ),
        );

        expect(
          find.descendant(
            of: find.byKey(const ValueKey('linked-artifact-floating-pill-0')),
            matching: find.text('Reconnect spec'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('linked-artifact-floating-pill-1')),
            matching: find.text('#482'),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'collapsible mode toggles between expanded row and corner chip',
      (tester) async {
        var collapsed = false;
        var sheetOpened = 0;

        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) => _wrap(
              SizedBox(
                width: 390,
                child: LinkedArtifactFloatingBar(
                  artifacts: const [_openPr, _localSpecFile],
                  collapsed: collapsed,
                  onToggleCollapsed: () =>
                      setState(() => collapsed = !collapsed),
                  onOpenSheet: () => sheetOpened++,
                ),
              ),
            ),
          ),
        );

        expect(find.text('#482'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('linked-artifact-floating-collapse')),
        );
        await tester.pump();
        expect(find.text('#482'), findsNothing);
        expect(
          find.byKey(const ValueKey('linked-artifact-floating-expand')),
          findsOneWidget,
        );
        expect(find.text('2'), findsOneWidget);

        await tester.longPress(
          find.byKey(const ValueKey('linked-artifact-floating-expand')),
        );
        await tester.pump();
        expect(sheetOpened, 1);

        await tester.tap(
          find.byKey(const ValueKey('linked-artifact-floating-expand')),
        );
        await tester.pump();
        expect(find.text('#482'), findsOneWidget);
      },
    );

    testWidgets('does not overflow at 1.3x text scale', (tester) async {
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
          child: _wrap(
            SizedBox(
              width: 390,
              child: LinkedArtifactFloatingBar(
                artifacts: const [_openPr, _openIssue, _localUntitledFile],
                onOpenSheet: () {},
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('#482'), findsOneWidget);
    });

    testWidgets(
      'floats over content without blocking taps in the open space beside pills',
      (tester) async {
        var backgroundTapped = 0;
        await tester.pumpWidget(
          _wrap(
            SizedBox(
              width: 390,
              height: 200,
              child: Stack(
                children: [
                  Positioned.fill(
                    child: Align(
                      alignment: Alignment.topRight,
                      child: SizedBox(
                        width: 120,
                        height: 44,
                        child: GestureDetector(
                          key: const ValueKey('behind-floating-bar-target'),
                          behavior: HitTestBehavior.opaque,
                          onTap: () => backgroundTapped++,
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 4,
                    left: 0,
                    right: 0,
                    child: LinkedArtifactFloatingBar(
                      artifacts: const [_openPr],
                      onOpenSheet: () {},
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        await tester.tap(
          find.byKey(const ValueKey('behind-floating-bar-target')),
        );
        await tester.pump();
        expect(backgroundTapped, 1);
      },
    );

    testWidgets(
      'meets platform minimum touch targets on Android (48dp) and iOS (44pt)',
      (tester) async {
        for (final (platform, expectedMin) in [
          (TargetPlatform.android, 48.0),
          (TargetPlatform.iOS, 44.0),
        ]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: FluttyTheme.dark.copyWith(platform: platform),
              home: Scaffold(
                body: Center(
                  child: SizedBox(
                    width: 800,
                    child: LinkedArtifactFloatingBar(
                      artifacts: const [
                        _openPr,
                        _draftPr,
                        _openIssue,
                        _localSpecFile,
                        _localUntitledFile,
                      ],
                      onToggleCollapsed: () {},
                      onOpenSheet: () {},
                    ),
                  ),
                ),
              ),
            ),
          );

          final pillTarget = tester.getSize(
            find
                .ancestor(
                  of: find.byKey(
                    const ValueKey('linked-artifact-floating-pill-0'),
                  ),
                  matching: find.byType(GestureDetector),
                )
                .first,
          );
          final moreTarget = tester.getSize(
            find
                .ancestor(
                  of: find.byKey(
                    const ValueKey('linked-artifact-floating-more'),
                  ),
                  matching: find.byType(GestureDetector),
                )
                .first,
          );
          final collapseTarget = tester.getSize(
            find
                .ancestor(
                  of: find.byKey(
                    const ValueKey('linked-artifact-floating-collapse'),
                  ),
                  matching: find.byType(GestureDetector),
                )
                .first,
          );

          expect(pillTarget.height, greaterThanOrEqualTo(expectedMin));
          expect(pillTarget.width, greaterThanOrEqualTo(expectedMin));
          expect(moreTarget.height, greaterThanOrEqualTo(expectedMin));
          expect(moreTarget.width, greaterThanOrEqualTo(expectedMin));
          expect(collapseTarget.height, greaterThanOrEqualTo(expectedMin));
          expect(collapseTarget.width, greaterThanOrEqualTo(expectedMin));
        }
      },
    );

    testWidgets(
      'linkedArtifactFloatingBarHeightOf covers actual bar height under large chat zoom',
      (tester) async {
        late double reportedClearance;
        const zoomScale = 1.3 * 32 / 14;
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark.copyWith(platform: TargetPlatform.iOS),
            home: Scaffold(
              body: Builder(
                builder: (outerContext) => MediaQuery(
                  data: MediaQuery.of(outerContext)
                      .copyWith(textScaler: const TextScaler.linear(zoomScale)),
                  child: Builder(
                    builder: (context) {
                      reportedClearance = linkedArtifactFloatingBarHeightOf(
                        context,
                      );
                      return Align(
                        alignment: Alignment.topLeft,
                        child: SizedBox(
                          width: 390,
                          child: LinkedArtifactFloatingBar(
                            artifacts: const [_openPr, _localSpecFile],
                            onOpenSheet: () {},
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );

        final actualHeight = tester
            .getSize(find.byType(LinkedArtifactFloatingBar))
            .height;
        expect(reportedClearance, greaterThanOrEqualTo(actualHeight));
      },
    );
  });

  group('LinkedArtifactsSheet', () {
    testWidgets(
      'lists PR, issue, and file items; opens URL/SFTP; copies URL/path; hides and undoes',
      (tester) async {
        final openedUrls = <Uri>[];
        final openedFiles = <String>[];
        final removedKeys = <String>[];
        final restoredKeys = <String>[];
        String? copiedText;

        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copiedText =
                  (call.arguments as Map<Object?, Object?>)['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );

        await tester.pumpWidget(
          _wrap(
            LinkedArtifactsSheet(
              artifacts: const [_openPr, _openIssue, _localSpecFile],
              onOpenUrl: (uri) async => openedUrls.add(uri),
              onOpenFile: (artifact) async => openedFiles.add(artifact.path!),
              onRemove: (artifact) async {
                removedKeys.add(artifact.canonicalKey);
                return true;
              },
              onRestore: (artifact) async {
                restoredKeys.add(artifact.canonicalKey);
                return true;
              },
            ),
          ),
        );

        expect(find.text('linked artifacts'), findsOneWidget);
        expect(find.text('Fix reconnect after sleep'), findsOneWidget);
        expect(find.text('#482'), findsOneWidget);
        expect(
          find.text('Wake reconnect drops active mux session'),
          findsOneWidget,
        );
        expect(find.text('#87'), findsOneWidget);
        expect(find.text('Reconnect spec'), findsOneWidget);
        expect(find.text('Markdown'), findsOneWidget);
        expect(find.text('…/docs/reconnect-spec.md'), findsOneWidget);

        await tester.tap(
          find.byKey(ValueKey('linked-artifact-row-${_openPr.canonicalKey}')),
        );
        await tester.pump();
        expect(openedUrls, [Uri.parse(_openPr.url!)]);

        await tester.tap(
          find.byKey(
            ValueKey('linked-artifact-row-${_localSpecFile.canonicalKey}'),
          ),
        );
        await tester.pump();
        expect(openedFiles, [_localSpecFile.path]);

        await tester.tap(
          find.byKey(
            ValueKey('linked-artifact-copy-${_localSpecFile.canonicalKey}'),
          ),
        );
        await tester.pump();
        expect(copiedText, _localSpecFile.path);
        expect(find.text('Copied path to clipboard'), findsOneWidget);

        await tester.tap(
          find.byKey(
            ValueKey('linked-artifact-hide-${_localSpecFile.canonicalKey}'),
          ),
        );
        await tester.pumpAndSettle();
        expect(removedKeys, [_localSpecFile.canonicalKey]);
        expect(find.text('Reconnect spec'), findsNothing);
        expect(find.text('Hidden from this chat'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('linked-artifacts-undo')));
        await tester.pumpAndSettle();
        expect(restoredKeys, [_localSpecFile.canonicalKey]);
        expect(find.text('Reconnect spec'), findsOneWidget);
      },
    );

    testWidgets(
      'rolls back hide on thrown error and retains Undo when restore fails',
      (tester) async {
        var failRemove = true;
        var restoreAttempts = 0;

        await tester.pumpWidget(
          _wrap(
            LinkedArtifactsSheet(
              artifacts: const [_openPr],
              onOpenUrl: (_) async {},
              onRemove: (_) async {
                if (failRemove) {
                  throw StateError('network down');
                }
                return true;
              },
              onRestore: (_) async {
                restoreAttempts++;
                if (restoreAttempts == 1) {
                  throw StateError('temporary failure');
                }
                return true;
              },
            ),
          ),
        );

        await tester.tap(
          find.byKey(ValueKey('linked-artifact-hide-${_openPr.canonicalKey}')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Fix reconnect after sleep'), findsOneWidget);
        expect(find.text('Could not hide artifact'), findsOneWidget);

        failRemove = false;
        await tester.tap(
          find.byKey(ValueKey('linked-artifact-hide-${_openPr.canonicalKey}')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Fix reconnect after sleep'), findsNothing);
        expect(find.text('Hidden from this chat'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('linked-artifacts-undo')));
        await tester.pumpAndSettle();
        expect(restoreAttempts, 1);
        expect(find.text('Fix reconnect after sleep'), findsNothing);
        expect(find.text('Could not restore artifact'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('linked-artifacts-undo')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('linked-artifacts-undo')));
        await tester.pumpAndSettle();
        expect(restoreAttempts, 2);
        expect(find.text('Fix reconnect after sleep'), findsOneWidget);
      },
    );

    testWidgets(
      'does not overflow on narrow 320dp Android sheets at 2x text scale',
      (tester) async {
        const mergedPr = WindowLinkedArtifact(
          kind: LinkedArtifactKind.pullRequest,
          url: 'https://github.com/depollsoft/MonkeySSH/pull/482',
          title: 'Fix reconnect after sleep',
          repo: 'depollsoft/MonkeySSH',
          number: 482,
          status: LinkedArtifactStatus.merged,
          createdAtEpochSeconds: 1700000200,
          updatedAtEpochSeconds: 1700000250,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark.copyWith(platform: TargetPlatform.android),
            home: Scaffold(
              body: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: const TextScaler.linear(2)),
                  child: SizedBox(
                    width: 320,
                    child: LinkedArtifactsSheet(
                      artifacts: const [mergedPr],
                      onOpenUrl: (_) async {},
                      onRemove: (_) async => true,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('#482'), findsOneWidget);
      },
    );
  });

  group('Window rows and untouched bottom handle', () {
    testWidgets(
      'MuxWindowRow renders passive indicator and opens artifacts from context menu even without layout editing',
      (tester) async {
        var openedArtifacts = 0;
        const window = TmuxWindow(
          id: '@1',
          index: 0,
          name: 'Codex',
          isActive: true,
          linkedArtifacts: [_openPr, _localSpecFile],
        );

        await tester.pumpWidget(
          _wrap(
            SizedBox(
              width: 360,
              child: MuxWindowRow(
                presentation: MuxWindowPresentation.window(
                  window,
                  isActive: true,
                ),
                onTap: () {},
                onClose: () {},
                onOpenLinkedArtifacts: () => openedArtifacts++,
              ),
            ),
          ),
        );

        expect(
          find.byKey(const ValueKey('tmux-window-artifact-indicator-0')),
          findsOneWidget,
        );

        await tester.longPress(find.byType(MuxWindowRow));
        await tester.pumpAndSettle();
        expect(find.text('Linked artifacts (2)'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('mux-window-menu-linked-artifacts')),
        );
        await tester.pumpAndSettle();
        expect(openedArtifacts, 1);
      },
    );

    testWidgets(
      'collapsed MonkeyMux handle bar keeps full title width without inline artifact pills',
      (tester) async {
        const window = TmuxWindow(
          id: '@1',
          index: 0,
          name: 'Fix reconnect after sleep',
          isActive: true,
          linkedArtifacts: [_openPr],
        );
        final service = _FakeMuxService(const [window]);
        final session = _FakeSshSession();
        final actions = AcpChatActionsController();
        addTearDown(actions.dispose);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              allHostsProvider.overrideWith((ref) => Stream.value(const [])),
              hostNotificationPrefsProvider(1).overrideWith(
                (ref) => Stream.value(const HostNotificationPrefs()),
              ),
              localNotificationServiceProvider.overrideWithValue(
                _FakeLocalNotifications(),
              ),
              acpSessionManagerProvider.overrideWithValue(_FakeAcpManager()),
              acpSessionManagerStateProvider.overrideWith(
                (ref) => Stream.value(AcpSessionManagerState()),
              ),
              tmuxServiceProvider.overrideWithValue(_FakeTmuxService()),
              agentLaunchPresetServiceProvider.overrideWithValue(
                _FakePresetService(),
              ),
            ],
            child: MaterialApp(
              theme: FluttyTheme.light,
              darkTheme: FluttyTheme.dark,
              themeMode: ThemeMode.dark,
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => Align(
                    alignment: Alignment.bottomCenter,
                    child: SizedBox(
                      width: 390,
                      child: buildTmuxExpandableBarTestHost(
                        ref: ref,
                        session: session,
                        remoteMultiplexerService: service,
                        activeMuxBackend: RemoteMuxBackend.monkeyMux,
                        initiallyExpanded: false,
                        nativeChatActions: actions,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.textContaining('Fix reconnect after sleep'),
          findsOneWidget,
        );
        expect(find.text('#482'), findsNothing);
      },
    );
  });
}
