// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart' as d;
import 'package:monkeyssh/domain/models/acp_updates.dart'
    show AcpPromptSuggestion, AcpSessionUpdate;
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/models/acp_fork_points.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_entry_actions.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_ongoing_activity_bar.dart';

import '../helpers/mocks.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';

Widget _chat(FakeAcpSessionManager manager) {
  final ssh = MockSshService();
  final preferences = MockHostCliLaunchPreferencesService();
  when(() => ssh.getSessionsForHost(any())).thenReturn(const <SshSession>[]);
  when(() => preferences.getPreferencesForHost(any()))
      .thenAnswer((_) async => const HostCliLaunchPreferences());
  final key = fakeAcpKey();
  return ProviderScope(
    overrides: [
      acpSessionManagerProvider.overrideWithValue(manager),
      sshServiceProvider.overrideWithValue(ssh),
      hostAgentFeaturesProvider.overrideWith(
        (_, _) => Stream.value(const HostAgentFeatures()),
      ),
      hostCliLaunchPreferencesServiceProvider.overrideWithValue(preferences),
    ],
    child: MaterialApp(
      theme: FluttyTheme.dark,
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

Future<FakeAcpSessionManager> _pumpChat(
  WidgetTester tester,
  AcpSessionState session,
) async {
  FluttyTheme.debugUseSystemFonts = true;
  final manager = FakeAcpSessionManager(sessions: [session]);
  addTearDown(() {
    manager.dispose();
    FluttyTheme.debugUseSystemFonts = false;
  });
  await tester.pumpWidget(_chat(manager));
  await tester.pumpAndSettle();
  return manager;
}

AcpPromptSuggestion _suggestion(String text) =>
    AcpPromptSuggestion(prompt: [AcpTextContent(text)]);

Finder get _field => find.descendant(
  of: find.byType(AcpComposer),
  matching: find.byType(TextField),
);

String _draft(WidgetTester tester) =>
    tester.widget<TextField>(_field).controller!.text;

Finder _chip(String text) =>
    find.widgetWithText(ActionChip, text, skipOffstage: false);

d.AcpTimeline _timelineWithCursor({required bool fork, bool rewind = false}) {
  final builder = d.AcpTimelineBuilder();
  for (final update in [
    {
      'sessionUpdate': 'user_message_chunk',
      'messageId': 'u1',
      'content': {'type': 'text', 'text': 'Refactor the parser'},
    },
    {
      'sessionUpdate': 'agent_message_chunk',
      'messageId': 'a1',
      'content': {'type': 'text', 'text': 'Done.'},
    },
    {
      'sessionUpdate': 'cursor_update',
      'cursorId': 'before:u1',
      'anchor': {
        'type': 'user_message',
        'messageId': 'u1',
        'position': 'before',
      },
      'capabilities': {
        if (fork) 'fork': <String, Object?>{},
        if (rewind) 'rewind': <String, Object?>{},
      },
    },
  ]) {
    builder.apply(AcpSessionUpdate.fromJson(update));
  }
  return builder.snapshot();
}

/// Registers prompt suggestion chip and fork-at-cursor widget tests.
void registerWidgetAcpSuggestionsCursorsTests() {
  group('prompt suggestion chips', () {
    testWidgets('fill an empty composer without sending', (tester) async {
      final manager = await _pumpChat(
        tester,
        fakeAcpSession().copyWith(
          promptSuggestions: [
            _suggestion('Run the test suite'),
            _suggestion('Open a PR'),
          ],
        ),
      );

      // Shown over the folded composer.
      expect(_chip('Run the test suite'), findsOneWidget);
      expect(_chip('Open a PR'), findsOneWidget);

      await tester.tap(_chip('Run the test suite'));
      await tester.pumpAndSettle();
      expect(_draft(tester), 'Run the test suite');
      expect(manager.sentPrompts, isEmpty);
      // The draft hides them, and clearing it brings them back.
      expect(_chip('Open a PR'), findsNothing);

      await tester.enterText(_field, '');
      await tester.pumpAndSettle();
      expect(_chip('Open a PR'), findsOneWidget);

      // Typing into the open composer hides them again.
      await tester.enterText(_field, 'Something else');
      await tester.pumpAndSettle();
      expect(find.byType(ActionChip), findsNothing);
    });

    testWidgets('stay above the open composer while it is empty', (
      tester,
    ) async {
      await _pumpChat(
        tester,
        fakeAcpSession().copyWith(
          promptSuggestions: [_suggestion('Run the test suite')],
        ),
      );
      await tester.tap(_field);
      await tester.pumpAndSettle();
      expect(_chip('Run the test suite'), findsOneWidget);
      expect(
        tester.getBottomLeft(_chip('Run the test suite')).dy,
        lessThanOrEqualTo(tester.getTopLeft(find.byType(AcpComposer)).dy),
      );
    });

    testWidgets('sit above the running box, which stays on the composer', (
      tester,
    ) async {
      final session = fakeAcpSession();
      await _pumpChat(
        tester,
        session.copyWith(
          promptSuggestions: [_suggestion('Run the test suite')],
          liveTools: {
            'run-1': AcpLiveTool(
              sessionId: session.key.acpSessionId,
              status: 'pending',
              title: 'Wait for checks',
            ),
          },
        ),
      );
      final chip = _chip('Run the test suite');
      final running = find.byType(AcpOngoingActivityBar);
      final box = tester.getRect(running);
      expect(tester.getRect(chip).bottom, lessThanOrEqualTo(box.top));
      expect(
        box.bottom,
        lessThanOrEqualTo(tester.getTopLeft(find.byType(AcpComposer)).dy),
      );

      // Hiding the chips leaves the box where it was.
      await tester.tap(_field);
      await tester.pumpAndSettle();
      final gap =
          tester.getTopLeft(find.byType(AcpComposer)).dy -
          tester.getBottomLeft(running).dy;
      await tester.enterText(_field, 'Something else');
      await tester.pumpAndSettle();
      expect(chip, findsNothing);
      expect(
        tester.getTopLeft(find.byType(AcpComposer)).dy -
            tester.getBottomLeft(running).dy,
        gap,
      );
    });

    testWidgets('hide while a prompt is running', (tester) async {
      await _pumpChat(
        tester,
        fakeAcpSession(promptStatus: AcpPromptStatus.streaming)
            .copyWith(promptSuggestions: [_suggestion('Run the test suite')]),
      );
      expect(find.byType(ActionChip), findsNothing);
    });

    testWidgets('add a suggested file link as an attachment', (tester) async {
      await _pumpChat(
        tester,
        fakeAcpSession().copyWith(
          promptSuggestions: [
            const AcpPromptSuggestion(
              prompt: [
                AcpTextContent('Add tests for '),
                AcpResourceLinkContent(
                  name: 'parser.rs',
                  uri: 'file:///repo/src/parser.rs',
                ),
              ],
            ),
            // A link the composer cannot hold is not offered at all.
            const AcpPromptSuggestion(
              prompt: [
                AcpTextContent('Read '),
                AcpResourceLinkContent(
                  name: 'spec',
                  uri: 'https://example.com/spec',
                ),
              ],
            ),
          ],
        ),
      );
      expect(find.byType(ActionChip), findsOneWidget);
      await tester.tap(_chip('Add tests for'));
      await tester.pumpAndSettle();
      expect(_draft(tester), 'Add tests for');
      expect(find.text('parser.rs'), findsOneWidget);
    });

    testWidgets('never offers a suggestion whose file is too large to attach', (
      tester,
    ) async {
      await _pumpChat(
        tester,
        fakeAcpSession().copyWith(
          promptSuggestions: [
            const AcpPromptSuggestion(
              prompt: [
                AcpTextContent('Summarize '),
                AcpResourceLinkContent(
                  name: 'dump.bin',
                  uri: 'file:///repo/dump.bin',
                  size: 251 * 1024 * 1024,
                ),
              ],
            ),
          ],
        ),
      );
      // A prompt that would lose its file is not offered at all, so it can
      // never be sent without it.
      expect(find.byType(ActionChip), findsNothing);
    });

    testWidgets('never offers files that together exceed the send limit', (
      tester,
    ) async {
      await _pumpChat(
        tester,
        fakeAcpSession().copyWith(
          promptSuggestions: [
            const AcpPromptSuggestion(
              prompt: [
                AcpTextContent('Compare '),
                AcpResourceLinkContent(
                  name: 'a.bin',
                  uri: 'file:///repo/a.bin',
                  size: 200 * 1024 * 1024,
                ),
                AcpResourceLinkContent(
                  name: 'b.bin',
                  uri: 'file:///repo/b.bin',
                  size: 200 * 1024 * 1024,
                ),
                AcpResourceLinkContent(
                  name: 'c.bin',
                  uri: 'file:///repo/c.bin',
                  size: 200 * 1024 * 1024,
                ),
              ],
            ),
          ],
        ),
      );
      // Each file fits, but together they exceed what one prompt can send.
      expect(find.byType(ActionChip), findsNothing);
    });

    testWidgets('a screen reader can choose a suggestion', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pumpChat(
        tester,
        fakeAcpSession().copyWith(
          promptSuggestions: [
            const AcpPromptSuggestion(
              prompt: [AcpTextContent('Run the tests')],
            ),
          ],
        ),
      );
      final chip = find.bySemanticsLabel('Suggested prompt: Run the tests');
      expect(
        tester
            .getSemantics(chip)
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isTrue,
      );
      tester.semantics.tap(
        find.semantics.byLabel('Suggested prompt: Run the tests'),
      );
      await tester.pumpAndSettle();
      expect(_draft(tester), 'Run the tests');
      semantics.dispose();
    });
  });

  group('edit a sent message', () {
    Future<void> openCorner(WidgetTester tester) async {
      await tester.tap(find.byKey(const ValueKey('acp-entry-corner')).first);
      await tester.pumpAndSettle();
    }

    Future<FakeAcpSessionManager> pump(
      WidgetTester tester, {
      AcpPromptStatus promptStatus = AcpPromptStatus.idle,
    }) => _pumpChat(
      tester,
      fakeAcpSession(
        timeline: _timelineWithCursor(fork: false, rewind: true),
        promptStatus: promptStatus,
      ),
    );

    testWidgets('confirms, rewinds and fills the composer', (tester) async {
      final manager = await pump(tester);
      await openCorner(tester);
      await tester.tap(findTooltip('Edit message'));
      await tester.pumpAndSettle();
      expect(find.text('Edit this message?'), findsOneWidget);
      expect(manager.rewindCursorIds, isEmpty);

      await tester.tap(find.widgetWithText(FilledButton, 'Edit message'));
      await tester.pumpAndSettle();
      expect(manager.rewindCursorIds, ['before:u1']);
      expect(_draft(tester), 'Refactor the parser');
    });

    testWidgets('changes nothing when cancelled', (tester) async {
      final manager = await pump(tester);
      await openCorner(tester);
      await tester.tap(findTooltip('Edit message'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(manager.rewindCursorIds, isEmpty);
    });

    testWidgets('says why when the agent cannot go back', (tester) async {
      final manager = await pump(tester);
      for (final mayHaveRemoved in [false, true]) {
        manager.onRewind = () async => (
          error: const AcpSessionError(
            kind: AcpSessionErrorKind.protocol,
            message: 'Not possible.',
          ),
          mayHaveRemoved: mayHaveRemoved,
        );
        await openCorner(tester);
        await tester.tap(findTooltip('Edit message'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Edit message'));
        await tester.pumpAndSettle();
        expect(find.text('Not possible.'), findsOneWidget);
        // The message may be gone from the chat without a word.
        expect(_draft(tester), mayHaveRemoved ? 'Refactor the parser' : '');
        ScaffoldMessenger.of(tester.element(find.text('Not possible.')))
            .removeCurrentSnackBar();
        await tester.pumpAndSettle();
      }
    });

    testWidgets('keeps the text when the chat closes meanwhile', (
      tester,
    ) async {
      final manager = await pump(tester);
      final answer = Completer<AcpRewindResult>();
      manager.onRewind = () => answer.future;
      await openCorner(tester);
      await tester.tap(findTooltip('Edit message'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Edit message'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      answer.complete((error: null, mayHaveRemoved: true));
      await tester.pump();
      final returned = manager.returnedPrompts.values.single.single.single;
      expect((returned as AcpTextContent).text, 'Refactor the parser');
    });

    testWidgets('is not offered while a turn runs', (tester) async {
      FluttyTheme.debugUseSystemFonts = true;
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            timeline: _timelineWithCursor(fork: false, rewind: true),
            promptStatus: AcpPromptStatus.streaming,
          ),
        ],
      );
      addTearDown(() {
        manager.dispose();
        FluttyTheme.debugUseSystemFonts = false;
      });
      await tester.pumpWidget(_chat(manager));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const ValueKey('acp-entry-corner')).first);
      await tester.pump(const Duration(milliseconds: 300));
      expect(findTooltip('Copy message'), findsOneWidget);
      expect(findTooltip('Edit message'), findsNothing);
    });
  });

  group('fork at a cursor', () {
    testWidgets('offers the cursor on its message and forks there', (
      tester,
    ) async {
      final manager = await _pumpChat(
        tester,
        fakeAcpSession(
          capabilities: fakeAcpForkCapabilities(),
          timeline: _timelineWithCursor(fork: true),
        ),
      );
      // The prompt's corner opens its actions.
      await tester.tap(find.byKey(const ValueKey('acp-entry-corner')).first);
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Fork before this message'));
      await tester.pumpAndSettle();
      expect(manager.forkCursorIds, ['before:u1']);
    });

    testWidgets('hides cursors that do not grant fork', (tester) async {
      await _pumpChat(
        tester,
        fakeAcpSession(
          capabilities: fakeAcpForkCapabilities(),
          timeline: _timelineWithCursor(fork: false),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('acp-entry-corner')).first);
      await tester.pumpAndSettle();
      expect(findTooltip('Copy message'), findsOneWidget);
      expect(findTooltip('Fork before this message'), findsNothing);
    });

    testWidgets('hides cursors when the agent cannot fork', (tester) async {
      await _pumpChat(
        tester,
        fakeAcpSession(timeline: _timelineWithCursor(fork: true)),
      );
      await tester.tap(find.byKey(const ValueKey('acp-entry-corner')).first);
      await tester.pumpAndSettle();
      expect(findTooltip('Copy message'), findsOneWidget);
      expect(findTooltip('Fork before this message'), findsNothing);
    });

    testWidgets('a tool run shows no corner', (tester) async {
      FluttyTheme.debugUseSystemFonts = true;
      addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
      AcpToolCallEntry tool(String id) => AcpToolCallEntry(
        id: id,
        toolCall: AcpToolCall(
          id: id,
          title: 'Read $id',
          status: AcpToolStatus.completed,
        ),
      );
      AcpForkPoint point(String cursor, AcpForkSide side) =>
          AcpForkPoint(cursorId: cursor, side: side, noun: 'tool call');
      final forked = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.light,
          home: Scaffold(
            body: AcpMessageThread(
              entries: [tool('t1'), tool('t2'), tool('t3')],
              entryActions: AcpEntryActions(
                forkPoints: {
                  't1': [point('c-before', AcpForkSide.before)],
                  // Between two tool calls of the run: not offered.
                  't2': [point('c-middle', AcpForkSide.after)],
                  't3': [point('c-after', AcpForkSide.after)],
                },
                onFork: (point) => forked.add(point.cursorId),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Tool rows show no corner; forks live on the messages around them.
      expect(find.byKey(const ValueKey('acp-entry-corner')), findsNothing);
      expect(find.byIcon(Icons.history_rounded), findsNothing);
      expect(forked, isEmpty);
    });
  });

  group('entry actions in the chat', () {
    testWidgets('Copy puts the reply on the clipboard and confirms it', (
      tester,
    ) async {
      String? clipboard;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboard = (call.arguments as Map)['text'] as String?;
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
      await _pumpChat(
        tester,
        fakeAcpSession(timeline: _timelineWithCursor(fork: false)),
      );
      // The prompt's corner comes first, the reply's second.
      await tester.tap(find.byKey(const ValueKey('acp-entry-corner')).last);
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Copy message'));
      await tester.pumpAndSettle();
      expect(clipboard, 'Done.');
      expect(find.text('Message copied'), findsOneWidget);
    });
  });
}
