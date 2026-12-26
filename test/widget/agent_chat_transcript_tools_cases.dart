// ignore_for_file: public_member_api_docs

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_chat_actions_controller.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/shortcuts/app_shortcut_scope.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_prompt_rail.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_chrome.dart';
import 'package:monkeyssh/presentation/widgets/acp_transcript_search_bar.dart';

import '../helpers/prompt_rail.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';

class _MockSshService extends Mock implements SshService {}

class _MockLaunchPreferences extends Mock
    implements HostCliLaunchPreferencesService {}

AcpSessionState _session() => fakeAcpSession(
  title: 'Flaky test hunt',
  timeline: AcpTimeline(
    entries: [
      AcpMessageEntry(
        order: 0,
        role: AcpMessageRole.user,
        content: const [AcpTextContent('Why does CI fail?')],
      ),
      AcpToolCallEntry(
        toolCallId: 'run-tests',
        order: 1,
        title: 'Run tests',
        status: AcpToolStatus.completed,
        content: const [
          AcpToolContentBlock(
            content: AcpTextContent('Expected: haystack-needle found'),
          ),
        ],
      ),
      AcpMessageEntry(
        order: 2,
        role: AcpMessageRole.agent,
        content: const [AcpTextContent('The widget test raced a timer.')],
      ),
    ],
  ),
);

AcpSessionState _longSession({int messages = 40}) => fakeAcpSession(
  title: 'Long hunt',
  timeline: AcpTimeline(
    entries: [
      for (var i = 0; i < messages; i++)
        AcpMessageEntry(
          order: i,
          role: i.isEven ? AcpMessageRole.user : AcpMessageRole.agent,
          content: [AcpTextContent('Message $i about the flaky test')],
        ),
    ],
  ),
);

Widget _chat(
  FakeAcpSessionManager manager, {
  bool embedded = false,
  AcpChatActionsController? chatActions,
  AcpComposerFocusController? composerFocusController,
  MediaQueryData media = const MediaQueryData(size: Size(390, 800)),
  bool appShortcuts = false,
}) {
  final ssh = _MockSshService();
  final launchPreferences = _MockLaunchPreferences();
  when(() => ssh.getSessionsForHost(any())).thenReturn(const <SshSession>[]);
  when(() => launchPreferences.getPreferencesForHost(any()))
      .thenAnswer((_) async => const HostCliLaunchPreferences());
  final key = fakeAcpKey();
  return ProviderScope(
    overrides: [
      acpSessionManagerProvider.overrideWithValue(manager),
      sshServiceProvider.overrideWithValue(ssh),
      hostAgentFeaturesProvider.overrideWith(
        (_, _) => Stream.value(const HostAgentFeatures()),
      ),
      hostCliLaunchPreferencesServiceProvider.overrideWithValue(
        launchPreferences,
      ),
    ],
    child: MaterialApp(
      builder: appShortcuts
          ? (context, child) => AppShortcutsHost(child: child!)
          : null,
      home: MediaQuery(
        data: media,
        child: AgentChatScreen(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          attachmentActionsBuilder: (_, _) =>
              const AcpComposerAttachmentActions(),
          embedded: embedded,
          connectOnMount: false,
          chatActions: chatActions,
          composerFocusController: composerFocusController,
        ),
      ),
    ),
  );
}

void registerAgentChatTranscriptToolsTests() {
  group('native chat transcript tools', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    testWidgets('the shell opens the resume picker for an embedded chat', (
      tester,
    ) async {
      final manager =
          FakeAcpSessionManager(
              sessions: [
                fakeAcpSession(
                  capabilities: const AcpAgentCapabilities(loadSession: true),
                ),
              ],
            )
            ..storedSessions = const [
              AcpSessionInfo(
                sessionId: 'stored-1',
                cwd: '/home/dev/project',
                title: 'Earlier work',
              ),
            ];
      final actions = AcpChatActionsController();
      await tester.pumpWidget(
        _chat(manager, embedded: true, chatActions: actions),
      );
      await tester.pumpAndSettle();

      actions.resumeSession();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Earlier work'));
      await tester.pumpAndSettle();

      expect(manager.resumesInPlace.single.acpSessionId, 'stored-1');
    });

    testWidgets('search finds tool output and reveals the tool call', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(390, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _chat(
          FakeAcpSessionManager(sessions: [_session()]),
          // A phone with its keyboard up.
          media: const MediaQueryData(
            size: Size(390, 800),
            viewInsets: EdgeInsets.only(bottom: 320),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('haystack-needle'), findsNothing);

      await tester.enterText(
        find.byKey(const ValueKey('acp-composer-field')),
        'half-written draft',
      );
      await tester.tap(findTooltip('Search chat'));
      await tester.pumpAndSettle();
      expect(find.byType(AcpTranscriptSearchBar), findsOneWidget);
      // While the search field has focus in a short chat the composer folds
      // away, still mounted, keeping its draft.
      expect(find.byType(AcpComposer), findsNothing);
      expect(find.byType(AcpComposer, skipOffstage: false), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('acp-transcript-search-field')),
        'needle',
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();

      expect(find.text('1/1'), findsOneWidget);
      expect(find.text('tool'), findsOneWidget);
      final highlightedCard = find.byWidgetPredicate(
        (widget) => widget is AcpCardFrame && widget.highlighted,
      );
      expect(highlightedCard, findsOneWidget);
      expect(
        find.textContaining('haystack-needle', findRichText: true),
        findsWidgets,
      );

      await tester.tap(findTooltip('Close search'));
      await tester.pumpAndSettle();
      expect(find.byType(AcpTranscriptSearchBar), findsNothing);
      expect(find.text('half-written draft'), findsOneWidget);
      expect(highlightedCard, findsNothing);
    });

    testWidgets('search fits phone landscape with the keyboard up', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(844, 390)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final composerFocus = AcpComposerFocusController();
      // Embedded chats have no app bar: the shell opens search.
      final actions = AcpChatActionsController();
      await tester.pumpWidget(
        _chat(
          FakeAcpSessionManager(sessions: [_session()]),
          embedded: true,
          chatActions: actions,
          composerFocusController: composerFocus,
          media: const MediaQueryData(
            size: Size(844, 390),
            viewInsets: EdgeInsets.only(bottom: 200),
          ),
        ),
      );
      await tester.pumpAndSettle();
      actions.openSearch();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      // The composer folds away while the search field has focus, but the
      // shell can still reach it, which brings it back.
      expect(find.byType(AcpComposer), findsNothing);
      composerFocus.insertText('typed');
      await tester.pumpAndSettle();
      expect(find.byType(AcpComposer), findsOneWidget);
      expect(find.text('typed'), findsOneWidget);
    });

    testWidgets('Ctrl+F returns focus to an open search from the composer', (
      tester,
    ) async {
      await tester.pumpWidget(
        _chat(FakeAcpSessionManager(sessions: [_session()])),
      );
      await tester.pumpAndSettle();
      Future<void> pressFind() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
      }

      await tester.tap(findTooltip('Search chat'));
      await tester.pumpAndSettle();
      FocusNode fieldFocus() => tester
          .widget<TextField>(
            find.byKey(const ValueKey('acp-transcript-search-field')),
          )
          .focusNode!;
      expect(fieldFocus().hasFocus, isTrue);
      Future<void> composerFocusFromTap() async {
        await tester.tap(
          find.byKey(const ValueKey('acp-composer-field')),
          warnIfMissed: false,
        );
        await tester.pumpAndSettle();
      }

      // Moving to the composer brings it back; the shortcut returns.
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await composerFocusFromTap();
      expect(fieldFocus().hasFocus, isFalse);
      await pressFind();
      expect(fieldFocus().hasFocus, isTrue);
    });

    testWidgets('Ctrl+F opens search from the composer', (tester) async {
      await tester.pumpWidget(
        _chat(FakeAcpSessionManager(sessions: [_session()])),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('acp-composer-field')));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byType(AcpTranscriptSearchBar), findsOneWidget);
    });

    testWidgets(
      'the app find shortcut opens search, as Cmd/Ctrl+F does',
      (tester) async {
        await tester.pumpWidget(
          _chat(
            FakeAcpSessionManager(sessions: [_session()]),
            appShortcuts: true,
          ),
        );
        await tester.pumpAndSettle();
        // ⌘F on iPadOS is also the chat's own binding; Android adds
        // Ctrl+Shift+F to the chat's Ctrl+F.
        final ios = defaultTargetPlatform == TargetPlatform.iOS;
        final modifiers = ios
            ? [LogicalKeyboardKey.metaLeft]
            : [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.shiftLeft];
        for (final modifier in modifiers) {
          await tester.sendKeyDownEvent(modifier);
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
        for (final modifier in modifiers.reversed) {
          await tester.sendKeyUpEvent(modifier);
        }
        await tester.pumpAndSettle();

        expect(find.byType(AcpTranscriptSearchBar), findsOneWidget);
        expect(
          tester
              .widget<TextField>(
                find.byKey(const ValueKey('acp-transcript-search-field')),
              )
              .focusNode!
              .hasFocus,
          isTrue,
        );
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.iOS,
      }),
    );

    testWidgets('the overflow menu exports the transcript as Markdown', (
      tester,
    ) async {
      await tester.pumpWidget(
        _chat(FakeAcpSessionManager(sessions: [_session()])),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export chat'));
      await tester.pumpAndSettle();

      expect(find.text('Export chat'), findsOneWidget);
      expect(find.textContaining('# Flaky test hunt'), findsOneWidget);
      expect(find.textContaining('**Run tests** · completed'), findsOneWidget);
      expect(find.textContaining('haystack-needle'), findsNothing);
    });

    testWidgets('an embedding shell opens search and export', (tester) async {
      final actions = AcpChatActionsController();
      final composerFocus = AcpComposerFocusController();
      await tester.pumpWidget(
        _chat(
          FakeAcpSessionManager(sessions: [_session()]),
          embedded: true,
          chatActions: actions,
          composerFocusController: composerFocus,
        ),
      );
      await tester.pumpAndSettle();
      expect(findTooltip('Search chat'), findsNothing);
      expect(actions.isAttached, isTrue);

      actions.openSearch();
      await tester.pumpAndSettle();
      expect(find.byType(AcpTranscriptSearchBar), findsOneWidget);
      // The shell's extra keys and paste still reach the composer.
      composerFocus.insertText('from the toolbar');
      await tester.pump();
      expect(find.text('from the toolbar'), findsOneWidget);

      actions.exportTranscript();
      await tester.pumpAndSettle();
      expect(find.textContaining('# Flaky test hunt'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      expect(actions.isAttached, isFalse);
    });

    testWidgets('the standalone chat fits phone landscape with the keyboard', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(844, 390)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _chat(
          FakeAcpSessionManager(sessions: [_session()]),
          media: const MediaQueryData(
            size: Size(844, 390),
            viewInsets: EdgeInsets.only(bottom: 200),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // The search bar's first frame already has the composer folded.
      await tester.tap(findTooltip('Search chat'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('acp-transcript-search-field')),
        'needle',
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('1/1'), findsOneWidget);

      // The two do not fit together: the composer, once focused, takes the
      // bar's place, and opening search again swaps them back.
      await tester.showKeyboard(
        find.byKey(const ValueKey('acp-composer-field'), skipOffstage: false),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AcpComposer), findsOneWidget);
      expect(find.byType(AcpTranscriptSearchBar), findsNothing);
      await tester.tap(findTooltip('Search chat'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AcpTranscriptSearchBar), findsOneWidget);
      expect(find.byType(AcpComposer), findsNothing);
      expect(find.text('1/1'), findsOneWidget);
    });

    testWidgets('a tall chat keeps the composer while searching', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(1024, 1366)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _chat(
          FakeAcpSessionManager(sessions: [_session()]),
          media: const MediaQueryData(size: Size(1024, 1366)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Search chat'));
      await tester.pumpAndSettle();
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('acp-transcript-search-field')),
      );
      expect(field.focusNode!.hasFocus, isTrue);
      expect(find.byType(AcpComposer), findsOneWidget);
    });

    // In the margin a touch on the rail also stops the transcript under it. In
    // a gutter the fling runs on until the jump takes over.
    for (final (layout, width) in [('margin', 390.0), ('gutter', 2400.0)]) {
      for (final reduceMotion in [false, true]) {
        testWidgets('the latest line in the $layout follows again out of a '
            'fling${reduceMotion ? ', at once with reduced motion' : ''}', (
          tester,
        ) async {
          final size = Size(width, 800);
          tester.view
            ..physicalSize = size
            ..devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await tester.pumpWidget(
            _chat(
              FakeAcpSessionManager(sessions: [_longSession()]),
              media: MediaQueryData(
                size: size,
                disableAnimations: reduceMotion,
              ),
            ),
          );
          await tester.pumpAndSettle();
          final thread = find.byType(AcpMessageThread);
          expect(
            tester
                .widget<AcpPromptRail>(find.byType(AcpPromptRail))
                .overContent,
            layout == 'margin',
          );
          final position = tester
              .widget<AcpMessageThread>(thread)
              .controller!
              .position;
          await tester.fling(thread, const Offset(0, 300), 4000);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(position.isScrollingNotifier.value, isTrue);
          expect(position.extentAfter, greaterThan(100));

          await tester.tapAt(latestLine(tester));
          await tester.pump();
          if (reduceMotion) expect(position.extentAfter, lessThan(1));
          await tester.pumpAndSettle();
          expect(position.extentAfter, lessThan(1));
          expect(tester.widget<AcpMessageThread>(thread).followTail, isTrue);
          await tester.pump(const Duration(seconds: 4));
        });
      }
    }

    testWidgets('the prompt rail stays in reach in a gutter', (tester) async {
      const size = Size(2400, 800);
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _chat(
          FakeAcpSessionManager(sessions: [_longSession()]),
          media: const MediaQueryData(size: size),
        ),
      );
      await tester.pumpAndSettle();
      // Before the chat has ever scrolled.
      expect(promptRailRests(tester), isTrue);

      final thread = find.byType(AcpMessageThread);
      await tester.drag(thread, const Offset(0, 300));
      await tester.pumpAndSettle();
      expect(promptRailShows(tester), isTrue);

      // It fades again even away from the latest, and still leads there.
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(chatOffersLatest(tester), isTrue);
      expect(promptRailRests(tester), isTrue);
      await tester.tapAt(latestLine(tester));
      await tester.pumpAndSettle();
      expect(chatOffersLatest(tester), isFalse);
      expect(promptRailShows(tester), isTrue);
      await tester.pump(const Duration(seconds: 4));
      expect(promptRailRests(tester), isTrue);
    });

    testWidgets('the prompt rail fades once a fling has stopped', (
      tester,
    ) async {
      const size = Size(2400, 800);
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _chat(
          FakeAcpSessionManager(sessions: [_longSession(messages: 400)]),
          media: const MediaQueryData(size: size),
        ),
      );
      await tester.pumpAndSettle();
      final thread = find.byType(AcpMessageThread);
      final position = tester
          .widget<AcpMessageThread>(thread)
          .controller!
          .position;
      await tester.fling(thread, const Offset(0, 300), 8000);
      var flung = Duration.zero;
      while (position.isScrollingNotifier.value) {
        expect(
          promptRailShows(tester),
          isTrue,
          reason: '$flung into the fling',
        );
        // Long strides up to near the rail's three seconds, then short ones.
        // The first short one only starts the fling's clock.
        final ms = flung.inMilliseconds;
        final step = Duration(milliseconds: ms > 0 && ms < 2600 ? 200 : 50);
        await tester.pump(step);
        flung += step;
      }
      // Longer than the rail stays up after a scroll.
      expect(flung, greaterThan(const Duration(seconds: 3)));

      await tester.pump(const Duration(milliseconds: 2800));
      expect(promptRailShows(tester), isTrue);
      await tester.pump(const Duration(milliseconds: 300));
      expect(promptRailRests(tester), isTrue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('the prompt rail makes way for search', (tester) async {
      await tester.pumpWidget(
        _chat(FakeAcpSessionManager(sessions: [_longSession()])),
      );
      await tester.pumpAndSettle();
      await tester.drag(find.byType(AcpMessageThread), const Offset(0, 300));
      await tester.pumpAndSettle();
      expect(promptRail.hitTestable(), findsOneWidget);

      // Neither the scroll just before nor one while searching keeps it up.
      await tester.tap(findTooltip('Search chat'));
      await tester.pumpAndSettle();
      expect(promptRail, findsNothing);
      await tester.drag(find.byType(AcpMessageThread), const Offset(0, 60));
      await tester.pumpAndSettle();
      expect(promptRail, findsNothing);

      await tester.tap(findTooltip('Close search'));
      await tester.pumpAndSettle();
      expect(promptRail.hitTestable(), findsOneWidget);
    });

    testWidgets('search waits for the session instead of opening later', (
      tester,
    ) async {
      final manager = FakeAcpSessionManager();
      final actions = AcpChatActionsController();
      await tester.pumpWidget(
        _chat(manager, embedded: true, chatActions: actions),
      );
      await tester.pump();
      actions.openSearch();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Nothing to search yet.'), findsOneWidget);

      manager.emit(AcpSessionManagerState(sessions: [_session()]));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(AcpTranscriptSearchBar), findsNothing);
      expect(find.byType(AcpComposer), findsOneWidget);
    });

    testWidgets('Android back closes the search bar first', (tester) async {
      await tester.pumpWidget(
        _chat(FakeAcpSessionManager(sessions: [_session()])),
      );
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Search chat'));
      await tester.pumpAndSettle();
      expect(find.byType(AcpTranscriptSearchBar), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(AcpTranscriptSearchBar), findsNothing);
      expect(find.byType(AgentChatScreen), findsOneWidget);
    });
  });
}
