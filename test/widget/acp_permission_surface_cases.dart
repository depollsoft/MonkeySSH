// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart' as session;
import 'package:monkeyssh/domain/models/acp_tool_subject.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/presentation/widgets/acp_permission_surface.dart';

Future<void> _pump(
  WidgetTester tester,
  List<AcpPermissionPrompt> prompts,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: AcpPermissionSurface(prompts: prompts)),
    ),
  );
}

void registerAcpPermissionSurfaceTests() {
  group('acp_permission_surface', () {
    testWidgets('renders exact option ids and resolves once', (tester) async {
      final selected = <String>[];
      final gate = Completer<void>();
      final prompt = AcpToolPermissionPrompt(
        stableKey: 'k1',
        title: 'Allow this action?',
        options: const [
          AcpPermissionOption(
            id: 'opt-allow',
            name: 'Allow',
            kind: AcpPermissionOptionKind.allowOnce,
          ),
          AcpPermissionOption(
            id: 'opt-always',
            name: 'Always allow',
            kind: AcpPermissionOptionKind.allowAlways,
          ),
          AcpPermissionOption(
            id: 'opt-reject',
            name: 'Reject',
            kind: AcpPermissionOptionKind.rejectOnce,
          ),
        ],
        onSelect: (id) async {
          selected.add(id);
          await gate.future;
        },
        onCancel: () async {},
      );
      await _pump(tester, [prompt]);

      expect(find.text('Allow'), findsOneWidget);
      expect(find.text('Reject'), findsOneWidget);
      expect(find.text('More'), findsOneWidget);
      expect(find.text('Always allow'), findsNothing);
      expect(
        find.ancestor(
          of: find.text('Allow'),
          matching: find.byType(FilledButton),
        ),
        findsOneWidget,
      );
      expect(
        find.ancestor(
          of: find.text('Reject'),
          matching: find.byType(OutlinedButton),
        ),
        findsOneWidget,
      );

      // Persistent permission options live behind More to prevent accidental
      // thumb slips next to Allow once.
      await tester.tap(find.text('More'));
      await tester.pumpAndSettle();
      expect(find.text('Always allow'), findsOneWidget);
      expect(find.text('Cancel request'), findsOneWidget);
      // The first system Back only closes the menu. It does not answer
      // the request or pop the conversation.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Cancel request'), findsNothing);
      expect(find.text('More'), findsOneWidget);
      expect(selected, isEmpty);
      await tester.tap(find.text('More'));
      await tester.pumpAndSettle();
      expect(find.text('Always allow'), findsOneWidget);
      // Close the menu before tapping Allow.
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Allow'));
      await tester.pump();
      // Buttons are disabled while resolving, preventing duplicate resolution.
      await tester.tap(find.text('Allow'), warnIfMissed: false);
      await tester.pump();
      expect(selected, ['opt-allow']);

      gate.complete();
      await tester.pumpAndSettle();
    });

    testWidgets('other action failures keep their error path', (tester) async {
      final prompt = AcpToolPermissionPrompt(
        stableKey: 'broken',
        title: 'Allow this action?',
        options: const [
          AcpPermissionOption(
            id: 'opt-allow',
            name: 'Allow',
            kind: AcpPermissionOptionKind.allowOnce,
          ),
        ],
        onSelect: (_) async => throw Exception('remote write failed'),
        onCancel: () async {},
      );
      await _pump(tester, [prompt]);

      // The failure is not absorbed by the surface: it reaches the test
      // harness as an uncaught error, the same route production reports it.
      final reported = <FlutterErrorDetails>[];
      final previousReporter = reportTestException;
      reportTestException = (details, _) => reported.add(details);
      try {
        await tester.tap(find.text('Allow'));
        await tester.pump();
      } finally {
        reportTestException = previousReporter;
      }

      expect(
        reported.map((details) => details.exception.toString()),
        contains(contains('remote write failed')),
      );
      expect(
        find.text('The agent is no longer waiting for this request.'),
        findsNothing,
      );
    });

    testWidgets('an answer without a connection says so and leaves the card '
        'for later', (tester) async {
      var connected = false;
      final answers = <String>[];
      await _pump(tester, [
        AcpToolPermissionPrompt(
          stableKey: 'away',
          title: 'Allow this action?',
          options: const [
            AcpPermissionOption(
              id: 'opt-allow',
              name: 'Allow',
              kind: AcpPermissionOptionKind.allowOnce,
            ),
          ],
          onSelect: (option) async => connected
              ? answers.add(option)
              : throw const AcpConnectionClosedException(),
          onCancel: () async {},
        ),
      ]);

      await tester.tap(find.text('Allow'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(
        find.text('Not connected. Answer again when the chat is back.'),
        findsOneWidget,
      );

      connected = true;
      await tester.tap(find.text('Allow'));
      await tester.pump();
      expect(answers, ['opt-allow']);
    });

    testWidgets('a vanished session is reported instead of thrown', (
      tester,
    ) async {
      final prompt = AcpToolPermissionPrompt(
        stableKey: 'gone',
        title: 'Allow this action?',
        options: const [
          AcpPermissionOption(
            id: 'opt-allow',
            name: 'Allow',
            kind: AcpPermissionOptionKind.allowOnce,
          ),
        ],
        onSelect: (_) async =>
            throw StateError('No ACP session for the requested key.'),
        onCancel: () async {},
      );
      await _pump(tester, [prompt]);

      await tester.tap(find.text('Allow'));
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(
        find.text('The agent is no longer waiting for this request.'),
        findsOneWidget,
      );
      // The card is usable again once the failure is reported.
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNotNull,
      );
    });

    testWidgets(
      'expands long commands so users inspect full text before approval',
      (tester) async {
        const longCommand =
            'git push origin fix/ssh-reconnect-backoff-and-verify-remote-session-id-before-reattach --force-with-lease';
        final prompt = AcpToolPermissionPrompt(
          stableKey: 'long-cmd',
          title: 'Allow Run shell command?',
          locationLine: 'mac-studio · …/MonkeySSH',
          contextLine: longCommand,
          options: const [
            AcpPermissionOption(
              id: 'opt-allow',
              name: 'Allow once',
              kind: AcpPermissionOptionKind.allowOnce,
            ),
            AcpPermissionOption(
              id: 'opt-reject',
              name: 'Reject once',
              kind: AcpPermissionOptionKind.rejectOnce,
            ),
          ],
          onSelect: (_) async {},
          onCancel: () async {},
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 340,
                child: AcpPermissionSurface(prompts: [prompt]),
              ),
            ),
          ),
        );

        expect(find.text('mac-studio · …/MonkeySSH'), findsOneWidget);
        expect(find.text('Show full command'), findsOneWidget);
        await tester.tap(find.text('Show full command'));
        await tester.pump();
        expect(find.text('Hide full command'), findsOneWidget);
        expect(find.byType(SelectableText), findsOneWidget);
      },
    );

    testWidgets('write prompt shows metadata but hides content by default', (
      tester,
    ) async {
      var approved = false;
      final prompt = AcpWritePermissionPrompt(
        stableKey: 'w1',
        fileName: 'main.dart',
        contentBytes: 42,
        onApprove: () async => approved = true,
        onReject: () async {},
        revealContent: () => 'secret body',
      );
      await _pump(tester, [prompt]);

      expect(find.text('Write to main.dart'), findsOneWidget);
      expect(find.text('42 bytes'), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text('Approve write'),
          matching: find.byType(FilledButton),
        ),
        findsOneWidget,
      );
      expect(
        find.ancestor(
          of: find.text('Reject write'),
          matching: find.byType(TextButton),
        ),
        findsOneWidget,
      );
      // Content is not displayed until explicitly revealed.
      expect(find.text('secret body'), findsNothing);

      await tester.tap(find.text('Review changes'));
      await tester.pump();
      expect(find.text('secret body'), findsOneWidget);

      await tester.tap(find.text('Approve write'));
      await tester.pump();
      expect(approved, isTrue);
    });

    testWidgets('maps a session-manager pending permission to a tool prompt', (
      tester,
    ) async {
      final selected = <String>[];
      final pending = session.AcpPendingPermission(
        requestKey: 'req-1',
        sessionId: 'sess',
        toolCallId: 'tool-1',
        options: const [
          AcpPermissionOption(
            id: 'allow-once',
            name: 'Allow once',
            kind: AcpPermissionOptionKind.allowOnce,
          ),
        ],
        requestedAt: DateTime(2026),
      );
      final prompt = acpToolPromptFromSession(
        pending,
        toolTitle: 'Write settings',
        onSelect: (id) async => selected.add(id),
        onCancel: () async {},
      );
      expect(prompt.stableKey, 'session:sess:req-1');
      await _pump(tester, [prompt]);

      expect(find.text('Allow Write settings?'), findsOneWidget);
      // The title is not repeated as the context line.
      expect(find.text('Write settings'), findsNothing);
      expect(find.text('Allow once'), findsOneWidget);
      await tester.tap(find.text('Allow once'));
      await tester.pump();
      expect(selected, ['allow-once']);
    });

    testWidgets('prefers the title and subject carried by the request', (
      tester,
    ) async {
      final pending = session.AcpPendingPermission(
        requestKey: 'req-2',
        sessionId: 'sess',
        toolCallId: 'tool-2',
        options: const [
          AcpPermissionOption(
            id: 'allow-once',
            name: 'Allow once',
            kind: AcpPermissionOptionKind.allowOnce,
          ),
        ],
        requestedAt: DateTime(2026),
        title: 'Run shell command',
        toolKind: AcpToolKind.execute,
        subject: 'rm -rf build',
      );
      final prompt = acpToolPromptFromSession(
        pending,
        toolTitle: 'Stale timeline title',
        onSelect: (_) async {},
        onCancel: () async {},
      );
      await _pump(tester, [prompt]);

      expect(find.text('Allow Run shell command?'), findsOneWidget);
      expect(find.text('rm -rf build'), findsOneWidget);
      expect(find.textContaining('Stale timeline title'), findsNothing);
      expect(find.textContaining('tool-2'), findsNothing);
    });

    testWidgets('leads with the reason and keeps the command under it', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final pending = session.AcpPendingPermission(
        requestKey: 'req-3',
        sessionId: 'sess',
        toolCallId: 'tool-3',
        options: const [
          AcpPermissionOption(
            id: 'allow-once',
            name: 'Allow once',
            kind: AcpPermissionOptionKind.allowOnce,
          ),
        ],
        requestedAt: DateTime(2026),
        // Claude Code titles a shell call with the command itself.
        title: 'git push --force origin main',
        toolKind: AcpToolKind.execute,
        subject: 'git push --force origin main',
      );
      final prompt = acpToolPromptFromSession(
        pending,
        reason: '  Publish the\nrelease branch ',
        onSelect: (_) async {},
        onCancel: () async {},
      );
      await _pump(tester, [prompt]);

      final headline = find.text('Publish the release branch');
      final command = find.text('git push --force origin main');
      expect(headline, findsOneWidget);
      // The command shows once, under the headline, at full contrast.
      expect(command, findsOneWidget);
      expect(
        tester.getTopLeft(command).dy,
        greaterThan(tester.getTopLeft(headline).dy),
      );
      final context = tester.element(command);
      expect(
        tester.widget<Text>(command).style?.color,
        Theme.of(context).colorScheme.onSurface,
      );
      expect(find.textContaining('Allow git push'), findsNothing);
      expect(
        find.bySemanticsLabel(
          RegExp(
            r'^Publish the release branch, git push --force origin main\b',
          ),
        ),
        findsOneWidget,
      );
      semantics.dispose();
    });

    test('a reason that repeats the title keeps the question form', () {
      final prompt = acpToolPromptFromSession(
        session.AcpPendingPermission(
          requestKey: 'req-4',
          sessionId: 'sess',
          toolCallId: 'tool-4',
          options: const [],
          requestedAt: DateTime(2026),
          title: 'Write settings',
        ),
        reason: 'Write settings',
        onSelect: (_) async {},
        onCancel: () async {},
      );
      expect(prompt.title, 'Allow Write settings?');
      expect(prompt.toolLine, isNull);
    });

    test('agent titles are put on one bounded line', () {
      expect(
        acpPermissionTitleText('  Run\n\n  the   tests  '),
        'Run the tests',
      );
      expect(acpPermissionTitleText(' \n '), isNull);
      expect(acpPermissionTitleText(null), isNull);
      final long = acpPermissionTitleText('x' * 5000)!;
      expect(long.runes.length, kAcpPermissionTitleMaxCharacters);
      expect(long, endsWith('…'));
      // Emoji are counted and cut by code point, never split.
      final emoji = acpPermissionTitleText('😀' * 200)!;
      expect(emoji.runes.length, kAcpPermissionTitleMaxCharacters);
      expect(
        emoji.runes.every((rune) => rune == 0x1F600 || rune == 0x2026),
        isTrue,
      );
    });

    testWidgets(
      'expands unabridged multiline command carried through acpToolPromptFromSession',
      (tester) async {
        const fullCommand =
            'echo step 1\nrm -rf /tmp/staging\ncurl -X POST https://example.test/deploy';
        const toolCall = AcpToolCallUpdate(
          toolCallId: 'tool-multi',
          title: 'Run shell command',
          toolKind: AcpToolKind.execute,
          rawInput: {'command': fullCommand},
        );
        final pending = session.AcpPendingPermission(
          requestKey: 'req-multi',
          sessionId: 'sess',
          toolCallId: 'tool-multi',
          options: const [
            AcpPermissionOption(
              id: 'allow-once',
              name: 'Allow once',
              kind: AcpPermissionOptionKind.allowOnce,
            ),
          ],
          requestedAt: DateTime(2026),
          title: toolCall.title,
          toolKind: toolCall.toolKind,
          subject: acpToolCallSubject(toolCall),
          fullSubject: acpToolCallFullSubject(toolCall),
        );
        final prompt = acpToolPromptFromSession(
          pending,
          onSelect: (_) async {},
          onCancel: () async {},
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 340,
                child: AcpPermissionSurface(prompts: [prompt]),
              ),
            ),
          ),
        );

        expect(find.text('echo step 1 …'), findsOneWidget);
        expect(find.text('Show full command'), findsOneWidget);

        await tester.tap(find.text('Show full command'));
        await tester.pumpAndSettle();

        expect(find.text(fullCommand), findsOneWidget);
        expect(find.text('Hide full command'), findsOneWidget);
      },
    );

    testWidgets(
      'promotes persistent-only rules to primary buttons when one-time options are absent',
      (tester) async {
        final selected = <String>[];
        await _pump(tester, [
          AcpToolPermissionPrompt(
            stableKey: 'session:s:persist-only',
            title: 'Allow Run shell command?',
            options: const [
              AcpPermissionOption(
                id: 'allow-always',
                name: 'Always allow',
                kind: AcpPermissionOptionKind.allowAlways,
              ),
              AcpPermissionOption(
                id: 'reject-always',
                name: 'Always reject',
                kind: AcpPermissionOptionKind.rejectAlways,
              ),
            ],
            onSelect: (id) async => selected.add(id),
            onCancel: () async {},
          ),
        ]);

        // When no allow_once/reject_once exists, up to 2 options are promoted
        // so the primary row is not empty.
        expect(find.text('Always allow'), findsOneWidget);
        expect(find.text('Always reject'), findsOneWidget);
        expect(find.text('More'), findsOneWidget);

        await tester.tap(find.text('Always allow'));
        await tester.pumpAndSettle();
        expect(selected, ['allow-always']);
      },
    );

    testWidgets(
      'offers disclosure when a title-duplicated command overflows a narrow width',
      (tester) async {
        const command =
            'git push origin fix/ssh-reconnect-backoff --force-with-lease --verbose';
        final pending = session.AcpPendingPermission(
          requestKey: 'req-narrow-title',
          sessionId: 'sess',
          toolCallId: 'tool-narrow',
          options: const [
            AcpPermissionOption(
              id: 'allow-once',
              name: 'Allow once',
              kind: AcpPermissionOptionKind.allowOnce,
            ),
          ],
          requestedAt: DateTime(2026),
          title: command,
          toolKind: AcpToolKind.execute,
          subject: command,
          fullSubject: command,
        );
        final prompt = acpToolPromptFromSession(
          pending,
          onSelect: (_) async {},
          onCancel: () async {},
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 240,
                child: AcpPermissionSurface(prompts: [prompt]),
              ),
            ),
          ),
        );

        expect(find.text('Show full command'), findsOneWidget);
        await tester.tap(find.text('Show full command'));
        await tester.pumpAndSettle();
        expect(find.byType(SelectableText), findsOneWidget);
        expect(
          tester.widget<SelectableText>(find.byType(SelectableText)).data,
          command,
        );
      },
    );
  });
}
