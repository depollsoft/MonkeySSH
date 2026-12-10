// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart' as d;
import 'package:monkeyssh/domain/models/acp_updates.dart' as d;
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_unread_tracker.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/models/acp_unread.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/shortcuts/app_shortcut_scope.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call_group.dart';
import 'package:monkeyssh/presentation/widgets/acp_unread_digest_bar.dart';

import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';

class _MockSshService extends Mock implements SshService {}

class _MockLaunchPreferences extends Mock
    implements HostCliLaunchPreferencesService {}

Widget _app(Widget child) => MaterialApp(
  theme: FluttyTheme.dark,
  home: MediaQuery(
    data: const MediaQueryData(size: Size(400, 800), disableAnimations: true),
    child: Scaffold(body: child),
  ),
);

Widget _chat(
  FakeAcpSessionManager manager,
  AcpLastSeenRegistry registry, {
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
      acpLastSeenRegistryProvider.overrideWithValue(registry),
    ],
    child: MaterialApp(
      builder: appShortcuts
          ? (context, child) => AppShortcutsHost(child: child!)
          : null,
      home: MediaQuery(
        data: const MediaQueryData(size: Size(390, 800)),
        child: AgentChatScreen(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          attachmentActionsBuilder: (_, _) =>
              const AcpComposerAttachmentActions(),
          connectOnMount: false,
        ),
      ),
    ),
  );
}

d.AcpMessageEntry _message(d.AcpMessageRole role, int order, String text) =>
    d.AcpMessageEntry(
      role: role,
      order: order,
      content: [AcpTextContent(text)],
    );

List<d.AcpTimelineEntry> _seenEntries() => [
  for (var i = 0; i < 30; i++)
    _message(
      i.isEven ? d.AcpMessageRole.user : d.AcpMessageRole.agent,
      i,
      i.isEven ? 'Prompt $i' : 'Reply $i\n\nwith a second paragraph',
    ),
];

String _longReply(String heading) =>
    '$heading\n\n${List.filled(24, 'Detailed unread paragraph line.').join('\n\n')}';

/// The digest bar's text, with the non-breaking spaces after counts read as
/// plain spaces.
String _shownDigest(WidgetTester tester) => tester
    .widget<Text>(find.byKey(const ValueKey('acp-unread-digest-text')))
    .data!
    .replaceAll('\u00A0', ' ');

void registerAcpUnreadWidgetTests() {
  group('unread since you left', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    testWidgets('the thread draws the divider above its entry and jumps', (
      tester,
    ) async {
      final entries = <AcpTimelineEntry>[
        for (var i = 0; i < 20; i++)
          AcpAssistantMessageEntry(
            id: 'agent-$i',
            markdown: 'Reply $i\n\nfiller paragraph',
          ),
      ];
      final controller = ScrollController();
      addTearDown(controller.dispose);
      Widget thread(int jumpSerial) => _app(
        SizedBox(
          height: 360,
          child: AcpMessageThread(
            entries: entries,
            controller: controller,
            unreadDivider: const AcpThreadUnreadDivider(
              entryIndex: 5,
              earlierHistoryUnavailable: false,
            ),
            unreadJumpSerial: jumpSerial,
          ),
        ),
      );
      await tester.pumpWidget(thread(0));
      await tester.pump();
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      expect(find.text('unread since you left'), findsNothing);

      await tester.pumpWidget(thread(1));
      await tester.pumpAndSettle();
      final divider = find.text('unread since you left');
      expect(divider, findsOneWidget);
      final top = tester.getTopLeft(divider).dy;
      expect(top, greaterThanOrEqualTo(0));
      expect(top, lessThan(120));
      // The divider sits directly above the first unread entry.
      expect(tester.getTopLeft(find.text('Reply 5')).dy, greaterThan(top));
    });

    testWidgets(
      'splits consecutive tool calls across the unread divider and reports the last grouped entry as seen',
      (tester) async {
        final entries = <AcpTimelineEntry>[
          for (var i = 0; i < 4; i++)
            AcpToolCallEntry(
              id: 'tool-$i',
              toolCall: AcpToolCall(
                id: 'tool-$i',
                title: 'Read file $i',
                kind: AcpToolKind.read,
                status: AcpToolStatus.completed,
              ),
            ),
        ];
        (int, String)? lastSeen;
        await tester.pumpWidget(
          _app(
            AcpMessageThread(
              entries: entries,
              unreadDivider: const AcpThreadUnreadDivider(
                entryIndex: 2,
                earlierHistoryUnavailable: false,
              ),
              onLastVisibleEntryChanged: (entryIndex, rowEntryId) =>
                  lastSeen = (entryIndex, rowEntryId),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(AcpToolCallGroupView), findsNWidgets(2));
        expect(find.text('unread since you left'), findsOneWidget);
        final groups = tester
            .widgetList<AcpToolCallGroupView>(find.byType(AcpToolCallGroupView))
            .toList();
        expect(groups[0].entries.map((e) => e.id), ['tool-0', 'tool-1']);
        expect(groups[1].entries.map((e) => e.id), ['tool-2', 'tool-3']);
        final dividerY = tester
            .getTopLeft(find.text('unread since you left'))
            .dy;
        final firstGroupY = tester.getTopLeft(find.byWidget(groups[0])).dy;
        final secondGroupY = tester.getTopLeft(find.byWidget(groups[1])).dy;
        expect(firstGroupY, lessThan(dividerY));
        expect(dividerY, lessThan(secondGroupY));
        expect(lastSeen, (3, 'tool-3'));
      },
    );

    testWidgets('the fallback divider says history is not available', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          const AcpMessageThread(
            entries: [AcpAssistantMessageEntry(id: 'a', markdown: 'x')],
            unreadDivider: AcpThreadUnreadDivider(
              entryIndex: 0,
              earlierHistoryUnavailable: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('earlier history not available'), findsOneWidget);
    });

    testWidgets('the divider label wraps at large text sizes', (tester) async {
      tester.view
        ..physicalSize = const Size(320, 640)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark,
          home: const MediaQuery(
            data: MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(3),
              disableAnimations: true,
            ),
            child: Scaffold(
              body: AcpMessageThread(
                entries: [AcpAssistantMessageEntry(id: 'a', markdown: 'x')],
                unreadDivider: AcpThreadUnreadDivider(
                  entryIndex: 0,
                  earlierHistoryUnavailable: true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final label = find.text('earlier history not available');
      expect(label, findsOneWidget);
      expect(tester.getSize(label).width, lessThanOrEqualTo(320 * 0.7));
    });

    testWidgets('the digest bar reads out the digest with 48 pt targets', (
      tester,
    ) async {
      var jumped = false;
      var dismissed = false;
      await tester.pumpWidget(
        _app(
          AcpUnreadDigestBar(
            state: const AcpUnreadState(
              dividerEntryIndex: 3,
              earlierHistoryUnavailable: false,
              digest: AcpUnreadDigest(
                replies: 2,
                toolCalls: {AcpToolKind.edit: 1},
                reportedFileChanges: 1,
              ),
            ),
            onJump: () => jumped = true,
            onDismiss: () => dismissed = true,
          ),
        ),
      );
      expect(
        _shownDigest(tester),
        'Since you left: 2 replies · 1 tool call (1 edit) · '
        '1 reported file change',
      );
      final jump = find.byKey(const ValueKey('acp-unread-jump'));
      expect(tester.getSize(jump).height, greaterThanOrEqualTo(48));
      await tester.tap(jump);
      await tester.tap(findTooltip('Dismiss'));
      expect(jumped, isTrue);
      expect(dismissed, isTrue);
    });

    testWidgets('the digest bar explains an unknown gap', (tester) async {
      await tester.pumpWidget(
        _app(
          AcpUnreadDigestBar(
            state: const AcpUnreadState(
              dividerEntryIndex: 0,
              earlierHistoryUnavailable: true,
              digest: null,
            ),
            onJump: () {},
            onDismiss: () {},
          ),
        ),
      );
      expect(
        find.text('Can’t tell what changed since you left.'),
        findsOneWidget,
      );
      // The divider is at the top of what is loaded, so the action says so.
      expect(find.text('Top'), findsOneWidget);
      expect(findTooltip('Jump to the oldest loaded message'), findsOne);
    });

    Widget sizedBar(
      AcpUnreadDigest digest, {
      required double width,
      double textScale = 1,
    }) => MaterialApp(
      theme: FluttyTheme.dark,
      home: MediaQuery(
        data: MediaQueryData(
          size: Size(width, 800),
          textScaler: TextScaler.linear(textScale),
        ),
        child: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: width,
              child: AcpUnreadDigestBar(
                state: AcpUnreadState(
                  dividerEntryIndex: 3,
                  earlierHistoryUnavailable: false,
                  digest: digest,
                ),
                onJump: () {},
                onDismiss: () {},
              ),
            ),
          ),
        ),
      ),
    );

    const busy = AcpUnreadDigest(
      replies: 2,
      toolCalls: {AcpToolKind.edit: 2, AcpToolKind.execute: 2},
      reportedFileChanges: 2,
    );

    testWidgets(
      'on a phone the floating digest pill makes the body the jump target',
      (tester) async {
        await tester.pumpWidget(
          sizedBar(const AcpUnreadDigest(replies: 2), width: 390),
        );
        expect(find.text('Jump'), findsNothing);
        final jump = find.byKey(const ValueKey('acp-unread-jump'));
        expect(jump, findsOneWidget);
        expect(findTooltip('Jump to first unread'), findsOneWidget);
        expect(tester.getSize(jump).height, greaterThanOrEqualTo(48));
        final icon = tester.getRect(
          find.byIcon(Icons.keyboard_double_arrow_up),
        );
        final text = tester.getRect(
          find.byKey(const ValueKey('acp-unread-digest-text')),
        );
        final dismiss = tester.getRect(findTooltip('Dismiss'));
        expect(icon.right, lessThan(text.left));
        expect(dismiss.left, greaterThanOrEqualTo(text.right));
      },
    );

    testWidgets('the digest drops its tool breakdown before it truncates', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(sizedBar(busy, width: 560));
      final text = find.byKey(const ValueKey('acp-unread-digest-text'));
      expect(
        _shownDigest(tester),
        'Since you left: 2 replies · 4 tool calls · 2 reported file changes',
      );
      // A count stays on the line of what it counts.
      expect(tester.widget<Text>(text).data, contains('2\u00A0replies'));
      // Screen readers still get the breakdown.
      expect(
        find.bySemanticsLabel(
          'Since you left: 2 replies · 4 tool calls (2 edit, 2 run) · '
          '2 reported file changes',
        ),
        findsOneWidget,
      );
      semantics.dispose();
    });

    testWidgets(
      'at a large text size the digest pill wraps without truncating',
      (tester) async {
        await tester.pumpWidget(sizedBar(busy, width: 390, textScale: 2));
        expect(tester.takeException(), isNull);
        final text = find.byKey(const ValueKey('acp-unread-digest-text'));
        final shown = tester.widget<Text>(text).data!;
        // Nothing is cut off: the file changes, last in the line, still show.
        expect(_shownDigest(tester), endsWith('2 reported file changes'));
        final painter = TextPainter(
          text: TextSpan(text: shown, style: tester.widget<Text>(text).style),
          textDirection: TextDirection.ltr,
          textScaler: const TextScaler.linear(2),
          maxLines: tester.widget<Text>(text).maxLines,
        )..layout(maxWidth: tester.getSize(text).width);
        expect(painter.didExceedMaxLines, isFalse);
        painter.dispose();
        final jump = find.byKey(const ValueKey('acp-unread-jump'));
        expect(tester.getSize(jump).height, greaterThanOrEqualTo(48));
        expect(
          tester.getSize(findTooltip('Dismiss')).height,
          greaterThanOrEqualTo(48),
        );
      },
    );

    testWidgets(
      'at 320 pt and 2x text a partial digest stacks without truncating',
      (tester) async {
        var jumped = false;
        var dismissed = false;
        const partial = AcpUnreadDigest(
          replies: 2,
          toolCalls: {AcpToolKind.edit: 2, AcpToolKind.execute: 2},
          failedToolCalls: 1,
          reportedFileChanges: 2,
          pendingRequests: 1,
          sessionError: true,
          partial: true,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(320, 800),
                textScaler: TextScaler.linear(2),
              ),
              child: Scaffold(
                body: Align(
                  alignment: Alignment.topCenter,
                  child: SizedBox(
                    width: 296,
                    child: AcpUnreadDigestBar(
                      state: const AcpUnreadState(
                        dividerEntryIndex: 0,
                        earlierHistoryUnavailable: true,
                        digest: partial,
                      ),
                      onJump: () => jumped = true,
                      onDismiss: () => dismissed = true,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        final text = find.byKey(const ValueKey('acp-unread-digest-text'));
        final textWidget = tester.widget<Text>(text);
        final shown = textWidget.data!;
        expect(_shownDigest(tester), contains('1 request waiting'));
        expect(_shownDigest(tester), endsWith('2 reported file changes'));
        final painter = TextPainter(
          text: TextSpan(text: shown, style: textWidget.style),
          textDirection: TextDirection.ltr,
          textScaler: const TextScaler.linear(2),
          maxLines: textWidget.maxLines,
        )..layout(maxWidth: tester.getSize(text).width);
        expect(painter.didExceedMaxLines, isFalse);
        painter.dispose();

        final jump = find.byKey(const ValueKey('acp-unread-jump'));
        final dismiss = findTooltip('Dismiss');
        expect(find.text('Top'), findsOneWidget);
        expect(tester.getSize(jump).height, greaterThanOrEqualTo(48));
        expect(tester.getSize(dismiss).height, greaterThanOrEqualTo(48));
        // Actions stack below the text rather than squeezing it.
        expect(
          tester.getTopLeft(jump).dy,
          greaterThanOrEqualTo(tester.getBottomLeft(text).dy),
        );
        await tester.tap(jump);
        await tester.tap(dismiss);
        expect(jumped, isTrue);
        expect(dismissed, isTrue);

        // Even inside a short viewport (e.g. landscape with keyboard open),
        // the stacked card scrolls its message rather than clipping actions.
        jumped = false;
        dismissed = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(320, 180),
                textScaler: TextScaler.linear(2),
                disableAnimations: true,
              ),
              child: Scaffold(
                body: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 296,
                      maxHeight: 140,
                    ),
                    child: AcpUnreadDigestBar(
                      state: const AcpUnreadState(
                        dividerEntryIndex: 0,
                        earlierHistoryUnavailable: true,
                        digest: partial,
                      ),
                      onJump: () => jumped = true,
                      onDismiss: () => dismissed = true,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        final constrainedSurface = tester.getRect(
          find.byKey(const ValueKey('acp-unread-digest-surface')),
        );
        expect(constrainedSurface.height, lessThanOrEqualTo(140));
        expect(
          tester.getRect(jump).bottom,
          lessThanOrEqualTo(constrainedSurface.bottom),
        );
        expect(
          tester.getRect(dismiss).bottom,
          lessThanOrEqualTo(constrainedSurface.bottom),
        );
        await tester.tap(jump);
        await tester.tap(dismiss);
        expect(jumped, isTrue);
        expect(dismissed, isTrue);

        // Ultra-short transient heights (e.g. mid keyboard animation in
        // landscape) scroll cleanly without a RenderFlex overflow.
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(320, 120),
                textScaler: TextScaler.linear(2),
                disableAnimations: true,
              ),
              child: Scaffold(
                body: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 296,
                      maxHeight: 40,
                    ),
                    child: AcpUnreadDigestBar(
                      state: const AcpUnreadState(
                        dividerEntryIndex: 0,
                        earlierHistoryUnavailable: true,
                        digest: partial,
                      ),
                      onJump: () {},
                      onDismiss: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('returning to a chat shows the divider and digest; jumping '
        'lands on the first unread item', (tester) async {
      final registry = AcpLastSeenRegistry();
      final source = Object();
      final before = fakeAcpSession(
        timeline: d.AcpTimeline(entries: _seenEntries(), source: source),
      );
      final first = FakeAcpSessionManager(sessions: [before]);
      await tester.pumpWidget(_chat(first, registry));
      await tester.pumpAndSettle();
      expect(find.byType(AcpUnreadDigestBar), findsNothing);
      // Leaving the chat records where the user got to.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();

      final after = before.copyWith(
        timeline: d.AcpTimeline(
          source: source,
          entries: [
            ..._seenEntries(),
            d.AcpToolCallEntry(
              toolCallId: 'edit-1',
              order: 30,
              title: 'Edit main.dart',
              toolKind: d.AcpToolKind.edit,
              status: d.AcpToolStatus.completed,
              content: const [
                d.AcpToolDiff(path: 'lib/main.dart', newText: 'x'),
              ],
            ),
            _message(d.AcpMessageRole.agent, 31, 'First unread reply'),
            for (var i = 32; i < 50; i++)
              _message(d.AcpMessageRole.agent, i, 'Later $i\n\nmore text'),
          ],
        ),
      );
      final second = FakeAcpSessionManager(sessions: [after]);
      await tester.pumpWidget(_chat(second, registry));
      await tester.pumpAndSettle();

      final digest = find.byKey(const ValueKey('acp-unread-digest-text'));
      expect(digest, findsOneWidget);
      expect(
        _shownDigest(tester),
        'Since you left: 1 reply · 1 tool call (1 edit) · '
        '1 reported file change',
      );
      expect(find.text('unread since you left'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('acp-unread-jump')));
      await tester.pumpAndSettle();
      expect(find.byType(AcpUnreadDigestBar), findsNothing);
      final divider = find.text('unread since you left');
      expect(divider, findsOneWidget);
      final transcript = tester.getRect(find.byType(AcpMessageThread));
      final dividerRect = tester.getRect(divider);
      final firstUnread = tester.getRect(find.text('Edit main.dart'));
      // The divider and the first unread row sit on screen, below the
      // pinned prompt summary (44 pt) at the top of the transcript.
      expect(dividerRect.top, greaterThanOrEqualTo(transcript.top + 44));
      expect(firstUnread.top, greaterThan(dividerRect.top));
      expect(firstUnread.bottom, lessThan(transcript.top + 200));
    });

    testWidgets(
      'the floating digest pill hides when the divider is on screen and '
      'reappears when scrolled below it',
      (tester) async {
        final registry = AcpLastSeenRegistry();
        final source = Object();
        final before = fakeAcpSession(
          timeline: d.AcpTimeline(
            entries: [_message(d.AcpMessageRole.user, 0, 'Go')],
            source: source,
          ),
        );
        registry.record(fakeAcpKey(), before.timeline);
        final shortAfter = before.copyWith(
          timeline: d.AcpTimeline(
            source: source,
            entries: [
              _message(d.AcpMessageRole.user, 0, 'Go'),
              _message(d.AcpMessageRole.agent, 1, 'Short reply'),
            ],
          ),
        );
        await tester.pumpWidget(
          _chat(FakeAcpSessionManager(sessions: [shortAfter]), registry),
        );
        await tester.pumpAndSettle();
        // Divider is already in view, so the floating top pill stays hidden.
        expect(find.text('unread since you left'), findsOneWidget);
        expect(find.byType(AcpUnreadDigestBar), findsNothing);

        // Unmount before opening a separate long-unread visit so the thread
        // starts freshly at the tail with the divider above the viewport.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        final tallRegistry = AcpLastSeenRegistry()
          ..record(fakeAcpKey(), before.timeline);
        final tallAfter = before.copyWith(
          timeline: d.AcpTimeline(
            source: source,
            entries: [
              _message(d.AcpMessageRole.user, 0, 'Go'),
              _message(d.AcpMessageRole.agent, 1, _longReply('First unread')),
            ],
          ),
        );
        await tester.pumpWidget(
          _chat(FakeAcpSessionManager(sessions: [tallAfter]), tallRegistry),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AcpUnreadDigestBar), findsOneWidget);
        // The divider may still sit in the scroll view's cache extent above
        // the viewport, so check its visible geometry rather than mount state.
        final threadTop = tester.getRect(find.byType(AcpMessageThread)).top;
        final offscreenDivider = find.text('unread since you left');
        if (offscreenDivider.evaluate().isNotEmpty) {
          expect(
            tester.getRect(offscreenDivider).bottom,
            lessThanOrEqualTo(threadTop + 48),
          );
        }

        await tester.drag(find.byType(AcpMessageThread), const Offset(0, 1200));
        await tester.pumpAndSettle();
        final visibleDivider = find.text('unread since you left');
        expect(visibleDivider, findsOneWidget);
        expect(
          tester.getRect(visibleDivider).top,
          greaterThanOrEqualTo(threadTop),
        );
        expect(find.byType(AcpUnreadDigestBar), findsNothing);

        await tester.drag(
          find.byType(AcpMessageThread),
          const Offset(0, -1200),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AcpUnreadDigestBar), findsOneWidget);
      },
    );

    testWidgets('dismissing hides the digest but keeps the divider', (
      tester,
    ) async {
      final registry = AcpLastSeenRegistry();
      final source = Object();
      final before = fakeAcpSession(
        timeline: d.AcpTimeline(
          entries: [_message(d.AcpMessageRole.user, 0, 'Go')],
          source: source,
        ),
      );
      registry.record(fakeAcpKey(), before.timeline);
      final after = before.copyWith(
        timeline: d.AcpTimeline(
          source: source,
          entries: [
            _message(d.AcpMessageRole.user, 0, 'Go'),
            _message(d.AcpMessageRole.agent, 1, _longReply('Went')),
          ],
        ),
      );
      await tester.pumpWidget(
        _chat(FakeAcpSessionManager(sessions: [after]), registry),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AcpUnreadDigestBar), findsOneWidget);
      await tester.tap(findTooltip('Dismiss'));
      await tester.pumpAndSettle();
      expect(find.byType(AcpUnreadDigestBar), findsNothing);
      await tester.drag(find.byType(AcpMessageThread), const Offset(0, 1200));
      await tester.pumpAndSettle();
      expect(find.text('unread since you left'), findsOneWidget);
    });

    testWidgets('the keyboard reaches Jump from the composer', (tester) async {
      final registry = AcpLastSeenRegistry();
      final source = Object();
      final before = fakeAcpSession(
        timeline: d.AcpTimeline(
          entries: [_message(d.AcpMessageRole.user, 0, 'Go')],
          source: source,
        ),
      );
      registry.record(fakeAcpKey(), before.timeline);
      final after = before.copyWith(
        timeline: d.AcpTimeline(
          source: source,
          entries: [
            _message(d.AcpMessageRole.user, 0, 'Go'),
            _message(d.AcpMessageRole.agent, 1, _longReply('Went')),
          ],
        ),
      );
      await tester.pumpWidget(
        _chat(
          FakeAcpSessionManager(sessions: [after]),
          registry,
          appShortcuts: true,
        ),
      );
      await tester.pumpAndSettle();
      final jump = find.byKey(const ValueKey('acp-unread-jump'));
      expect(jump, findsOneWidget);
      bool focusOnJump() {
        final focused = FocusManager.instance.primaryFocus?.context;
        final target = jump.evaluate().single;
        if (focused == null) return false;
        if (identical(focused, target)) return true;
        var inside = false;
        focused.visitAncestorElements((element) {
          inside = identical(element, target);
          return !inside;
        });
        return inside;
      }

      await tester.tap(find.byKey(const ValueKey('acp-composer-field')));
      await tester.pump();
      // Back from the composer: the pill's ✕, then Jump.
      for (var i = 0; i < 6 && !focusOnJump(); i++) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pump();
      }
      expect(focusOnJump(), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(AcpUnreadDigestBar), findsNothing);
      expect(find.text('unread since you left'), findsOneWidget);
    });

    testWidgets('a divider that comes back does not replay an old Jump', (
      tester,
    ) async {
      final entries = <AcpTimelineEntry>[
        for (var i = 0; i < 20; i++)
          AcpAssistantMessageEntry(
            id: 'agent-$i',
            markdown: 'Reply $i\n\nfiller paragraph',
          ),
      ];
      final controller = ScrollController();
      addTearDown(controller.dispose);
      Widget thread(AcpThreadUnreadDivider? divider, int serial, {Key? key}) =>
          _app(
            SizedBox(
              height: 360,
              child: AcpMessageThread(
                key: key,
                entries: entries,
                controller: controller,
                unreadDivider: divider,
                unreadJumpSerial: serial,
              ),
            ),
          );
      const divider = AcpThreadUnreadDivider(
        entryIndex: 5,
        earlierHistoryUnavailable: false,
      );
      await tester.pumpWidget(thread(null, 0));
      await tester.pump();
      await tester.pumpWidget(thread(divider, 1));
      await tester.pumpAndSettle();
      // The divider goes away (the user sent a prompt), they scroll to the
      // end, and a later visit brings a divider back.
      await tester.pumpWidget(thread(null, 1));
      await tester.pump();
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      final bottom = controller.offset;
      await tester.pumpWidget(thread(divider, 1));
      await tester.pump();
      await tester.pump();
      expect(controller.offset, bottom);

      // A transcript rebuilt from scratch without a divider (a rotation
      // across the wide breakpoint, Reconnect) does not replay it either.
      await tester.pumpWidget(thread(null, 1, key: const ValueKey('remount')));
      await tester.pump();
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      final remountedBottom = controller.offset;
      await tester.pumpWidget(
        thread(divider, 1, key: const ValueKey('remount')),
      );
      await tester.pump();
      await tester.pump();
      expect(controller.offset, remountedBottom);
    });

    testWidgets('the digest live region keeps one label as counts grow', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      Widget bar(int replies) => _app(
        AcpUnreadDigestBar(
          state: AcpUnreadState(
            dividerEntryIndex: 2,
            earlierHistoryUnavailable: false,
            digest: AcpUnreadDigest(replies: replies),
          ),
          onJump: () {},
          onDismiss: () {},
        ),
      );
      await tester.pumpWidget(bar(1));
      final live = find.byKey(const ValueKey('acp-unread-digest'));
      final first = tester.getSemantics(live);
      expect(first.label, 'Unread since you left');
      expect(first.flagsCollection.isLiveRegion, isTrue);
      await tester.pumpWidget(bar(2));
      expect(tester.getSemantics(live).label, 'Unread since you left');
      // The counts are still readable, in their own node.
      expect(
        find.bySemanticsLabel('Since you left: 2 replies'),
        findsOneWidget,
      );
      semantics.dispose();
    });

    testWidgets('a request with no row to jump to offers no Jump', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          AcpUnreadDigestBar(
            state: const AcpUnreadState(
              dividerEntryIndex: null,
              earlierHistoryUnavailable: false,
              digest: AcpUnreadDigest(pendingRequests: 1),
            ),
            onJump: () {},
            onDismiss: () {},
          ),
        ),
      );
      expect(_shownDigest(tester), 'Since you left: 1 request waiting');
      expect(find.byKey(const ValueKey('acp-unread-jump')), findsNothing);
      final dismiss = tester.getSize(findTooltip('Dismiss'));
      expect(dismiss.width, greaterThanOrEqualTo(48));
      expect(dismiss.height, greaterThanOrEqualTo(48));
    });

    testWidgets('the divider arriving keeps an expanded tool card open', (
      tester,
    ) async {
      final entries = <AcpTimelineEntry>[
        AcpToolCallEntry(
          id: 'tool',
          toolCall: AcpToolCall(
            id: 'tool',
            title: 'Run build',
            status: AcpToolStatus.completed,
            rawOutput: 'build output line',
          ),
        ),
      ];
      Widget thread(AcpThreadUnreadDivider? divider) =>
          _app(AcpMessageThread(entries: entries, unreadDivider: divider));
      await tester.pumpWidget(thread(null));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Run build'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('build output line', findRichText: true),
        findsWidgets,
      );
      await tester.pumpWidget(
        thread(
          const AcpThreadUnreadDivider(
            entryIndex: 0,
            earlierHistoryUnavailable: false,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('unread since you left'), findsOneWidget);
      expect(
        find.textContaining('build output line', findRichText: true),
        findsWidgets,
      );
    });

    testWidgets('the thread reports the last entry on screen', (tester) async {
      final entries = <AcpTimelineEntry>[
        for (var i = 0; i < 40; i++)
          AcpAssistantMessageEntry(
            id: 'agent-$i',
            markdown: 'Reply $i\n\nfiller paragraph',
          ),
      ];
      final controller = ScrollController();
      addTearDown(controller.dispose);
      int? lastVisible;
      String? lastRowId;
      await tester.pumpWidget(
        _app(
          AcpMessageThread(
            entries: entries,
            controller: controller,
            onLastVisibleEntryChanged: (index, rowId) {
              lastVisible = index;
              lastRowId = rowId;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      controller.jumpTo(0);
      await tester.pumpAndSettle();
      expect(lastVisible, isNotNull);
      expect(lastVisible, lessThan(20));
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(lastVisible, 39);
      expect(lastRowId, 'agent-39');
    });

    testWidgets('a subagent summary is one visible row', (tester) async {
      final entries = <AcpTimelineEntry>[
        AcpUserPromptEntry(id: 'prompt', parts: const [AcpTextPart('Go')]),
        AcpSubagentTranscriptEntry(
          id: 'subagent-helper',
          launchToolCallId: 'helper',
          entries: [
            for (var i = 0; i < 40; i++)
              AcpAssistantMessageEntry(
                id: 'nested-$i',
                markdown: 'Nested $i\n\nfiller paragraph',
                parentToolCallId: 'helper',
              ),
          ],
        ),
      ];
      final controller = ScrollController();
      addTearDown(controller.dispose);
      int? lastVisible;
      String? lastRowId;
      await tester.pumpWidget(
        _app(
          AcpMessageThread(
            entries: entries,
            controller: controller,
            onLastVisibleEntryChanged: (index, rowId) {
              lastVisible = index;
              lastRowId = rowId;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      controller.jumpTo(0);
      await tester.pumpAndSettle();
      expect(lastVisible, 1);
      expect(lastRowId, 'subagent-helper');
    });

    testWidgets(
      'the thread reports the last visible child tool inside an expanded group',
      (tester) async {
        final entries = <AcpTimelineEntry>[
          for (var i = 0; i < 18; i++)
            AcpToolCallEntry(
              id: 't-$i',
              toolCall: AcpToolCall(
                id: 't-$i',
                title: 'Read file $i',
                status: AcpToolStatus.completed,
                rawInput: 'path: lib/file_$i.dart',
              ),
            ),
        ];
        final controller = ScrollController();
        addTearDown(controller.dispose);
        int? lastVisible;
        String? lastRowId;
        await tester.pumpWidget(
          _app(
            SizedBox(
              height: 300,
              child: AcpMessageThread(
                entries: entries,
                controller: controller,
                onLastVisibleEntryChanged: (index, rowId) {
                  lastVisible = index;
                  lastRowId = rowId;
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        // Collapsed group fits on screen, so its summary covers the whole run.
        expect(lastVisible, 17);
        expect(lastRowId, 't-17');

        await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
        await tester.pumpAndSettle();
        controller.jumpTo(0);
        await tester.pumpAndSettle();
        // Expanded group extends past the 300px viewport: report the last
        // visible child row, not the off-screen final tool of the group.
        expect(lastVisible, isNotNull);
        expect(lastVisible, lessThan(17));
        expect(lastRowId, 't-$lastVisible');

        final topLastVisible = lastVisible!;
        controller.jumpTo(controller.position.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(lastVisible, greaterThan(topLastVisible));
        expect(lastVisible, 17);
        expect(lastRowId, 't-17');
      },
    );

    testWidgets(
      'expanded batched group does not report unmounted tools when scrolled to show-more',
      (tester) async {
        final entries = <AcpTimelineEntry>[
          for (var i = 0; i < 25; i++)
            AcpToolCallEntry(
              id: 't-$i',
              toolCall: AcpToolCall(
                id: 't-$i',
                title: 'Read file $i',
                status: AcpToolStatus.completed,
                rawInput: 'path: lib/file_$i.dart',
              ),
            ),
        ];
        final controller = ScrollController();
        addTearDown(controller.dispose);
        int? lastVisible;
        String? lastRowId;
        await tester.pumpWidget(
          _app(
            SizedBox(
              height: 300,
              child: AcpMessageThread(
                entries: entries,
                controller: controller,
                onLastVisibleEntryChanged: (index, rowId) {
                  lastVisible = index;
                  lastRowId = rowId;
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
        await tester.pumpAndSettle();
        controller.jumpTo(controller.position.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(lastVisible, 19);
        expect(lastRowId, 't-19');

        await tester.tap(
          find.byKey(const ValueKey('acp-tool-group-show-more')),
        );
        await tester.pumpAndSettle();
        controller.jumpTo(controller.position.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(lastVisible, 24);
        expect(lastRowId, 't-24');
      },
    );

    group('presence', () {
      var now = DateTime(2026, 10, 9, 12);
      setUp(() {
        now = DateTime(2026, 10, 9, 12);
        acpChatPresenceClock = () => now;
      });
      tearDown(() => acpChatPresenceClock = DateTime.now);

      Future<List<String>> pumpPresence(WidgetTester tester) async {
        final events = <String>[];
        final navigatorKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navigatorKey,
            home: AcpChatPresence(
              onAway: () => events.add('away'),
              onBack: ({required left, required hidden}) => events.add(
                '${left ? 'left' : 'back'}${hidden ? ' hidden' : ''}',
              ),
              child: const Text('chat'),
            ),
          ),
        );
        return events;
      }

      testWidgets('a page pushed over the chat for long enough is leaving', (
        tester,
      ) async {
        final events = await pumpPresence(tester);
        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        unawaited(
          navigator.push(
            MaterialPageRoute<void>(builder: (_) => const Text('files')),
          ),
        );
        await tester.pumpAndSettle();
        expect(events, ['away']);
        now = now.add(kAcpChatMinimumAbsence);
        navigator.pop();
        await tester.pumpAndSettle();
        expect(events, ['away', 'left']);
      });

      testWidgets('a quick menu or sheet over the chat is not leaving', (
        tester,
      ) async {
        final events = await pumpPresence(tester);
        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        unawaited(
          navigator.push(
            MaterialPageRoute<void>(builder: (_) => const Text('menu')),
          ),
        );
        await tester.pumpAndSettle();
        now = now.add(const Duration(seconds: 3));
        navigator.pop();
        await tester.pumpAndSettle();
        expect(events, ['away', 'back']);
      });

      testWidgets('hiding the app counts once it lasts long enough', (
        tester,
      ) async {
        final events = await pumpPresence(tester);
        void lifecycle(List<AppLifecycleState> states) {
          for (final state in states) {
            tester.binding.handleAppLifecycleStateChanged(state);
          }
        }

        lifecycle([AppLifecycleState.inactive, AppLifecycleState.hidden]);
        // A system file picker returns within seconds.
        now = now.add(const Duration(seconds: 8));
        lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]);
        expect(events, ['away', 'back hidden']);

        lifecycle([
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]);
        now = now.add(const Duration(minutes: 5));
        lifecycle([
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]);
        expect(events, ['away', 'back hidden', 'away', 'left hidden']);
      });
    });

    testWidgets('the digest steps aside while search is open', (tester) async {
      final registry = AcpLastSeenRegistry();
      final builder = d.AcpTimelineBuilder()
        ..appendLocalUserPrompt(const [AcpTextContent('Go')]);
      final before = fakeAcpSession(timeline: builder.snapshot());
      registry.record(fakeAcpKey(), before.timeline);
      builder.apply(
        d.AcpContentChunkUpdate(
          kind: 'agent_message_chunk',
          content: AcpTextContent(_longReply('Went')),
        ),
      );
      final manager = FakeAcpSessionManager(
        sessions: [before.copyWith(timeline: builder.snapshot())],
      );
      await tester.pumpWidget(_chat(manager, registry));
      await tester.pumpAndSettle();
      expect(find.byType(AcpUnreadDigestBar), findsOneWidget);

      await tester.tap(findTooltip('Search chat'));
      await tester.pumpAndSettle();
      expect(findTooltip('Close search'), findsOneWidget);
      expect(find.byType(AcpUnreadDigestBar), findsNothing);

      await tester.tap(findTooltip('Close search'));
      await tester.pumpAndSettle();
      expect(find.byType(AcpUnreadDigestBar), findsOneWidget);
      // Only the pill stepped aside; jumping still finds the divider.
      await tester.tap(find.byKey(const ValueKey('acp-unread-jump')));
      await tester.pumpAndSettle();
      expect(find.text('unread since you left'), findsOneWidget);
    });

    testWidgets('sending a prompt from the chat clears the divider', (
      tester,
    ) async {
      final registry = AcpLastSeenRegistry();
      final builder = d.AcpTimelineBuilder()
        ..appendLocalUserPrompt(const [AcpTextContent('Go')]);
      final before = fakeAcpSession(timeline: builder.snapshot());
      registry.record(fakeAcpKey(), before.timeline);
      builder.apply(
        d.AcpContentChunkUpdate(
          kind: 'agent_message_chunk',
          content: AcpTextContent(_longReply('Went')),
        ),
      );
      final manager = FakeAcpSessionManager(
        sessions: [before.copyWith(timeline: builder.snapshot())],
      );
      await tester.pumpWidget(_chat(manager, registry));
      await tester.pumpAndSettle();
      expect(find.byType(AcpUnreadDigestBar), findsOneWidget);

      builder.appendLocalUserPrompt(const [AcpTextContent('And now?')]);
      manager.emit(
        AcpSessionManagerState(
          sessions: [before.copyWith(timeline: builder.snapshot())],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AcpUnreadDigestBar), findsNothing);
      await tester.drag(find.byType(AcpMessageThread), const Offset(0, 1200));
      await tester.pumpAndSettle();
      expect(find.text('unread since you left'), findsNothing);
    });

    testWidgets('coming back to the app after a while shows what arrived', (
      tester,
    ) async {
      var now = DateTime(2026, 10, 9, 12);
      acpChatPresenceClock = () => now;
      addTearDown(() => acpChatPresenceClock = DateTime.now);
      final source = Object();
      AcpSessionState session(int replies) => fakeAcpSession(
        timeline: d.AcpTimeline(
          source: source,
          entries: [
            _message(d.AcpMessageRole.user, 0, 'Go'),
            for (var i = 1; i <= replies; i++)
              _message(d.AcpMessageRole.agent, i, _longReply('Reply $i')),
          ],
        ),
      );
      final manager = FakeAcpSessionManager(sessions: [session(1)]);
      await tester.pumpWidget(_chat(manager, AcpLastSeenRegistry()));
      await tester.pumpAndSettle();
      expect(find.byType(AcpUnreadDigestBar), findsNothing);

      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      manager.emit(AcpSessionManagerState(sessions: [session(3)]));
      await tester.pump();
      now = now.add(const Duration(minutes: 2));
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pumpAndSettle();
      expect(_shownDigest(tester), 'Since you left: 1 reply');
    });

    testWidgets('what a suspended app receives once it is shown is unread', (
      tester,
    ) async {
      var now = DateTime(2026, 10, 15, 12);
      acpChatPresenceClock = () => now;
      addTearDown(() => acpChatPresenceClock = DateTime.now);
      final source = Object();
      AcpSessionState session(int replies) => fakeAcpSession(
        timeline: d.AcpTimeline(
          source: source,
          entries: [
            _message(d.AcpMessageRole.user, 0, 'Go'),
            for (var i = 1; i <= replies; i++)
              _message(d.AcpMessageRole.agent, i, _longReply('Reply $i')),
          ],
        ),
      );
      final manager = FakeAcpSessionManager(sessions: [session(1)]);
      await tester.pumpWidget(_chat(manager, AcpLastSeenRegistry()));
      await tester.pumpAndSettle();

      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      // iOS suspends the app: nothing reaches it while it is hidden.
      now = now.add(const Duration(minutes: 5));
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pumpAndSettle();
      expect(find.byType(AcpUnreadDigestBar), findsNothing);

      // Buffered output arrives just after the app is shown.
      now = now.add(const Duration(seconds: 1));
      manager.emit(AcpSessionManagerState(sessions: [session(3)]));
      await tester.pumpAndSettle();
      expect(_shownDigest(tester), 'Since you left: 1 reply');
      await tester.tap(find.byKey(const ValueKey('acp-unread-jump')));
      await tester.pumpAndSettle();
      expect(find.text('unread since you left'), findsOneWidget);
    });
  });
}
