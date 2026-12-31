import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/services/terminal_command_mark_tracker.dart';
import 'package:monkeyssh/presentation/widgets/mux_window_layout_controls.dart';
import 'package:monkeyssh/presentation/widgets/terminal_command_blocks_sheet.dart';
import 'package:monkeyssh/presentation/widgets/terminal_command_gutter.dart';

import '../../helpers/tooltip_finder.dart';

void main() {
  group('TerminalCommandGutterOverlay', () {
    testWidgets('renders markers with tooltips and invokes onSelectBlock', (
      tester,
    ) async {
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);
      TerminalCommandBlock? tapped;
      const blocks = [
        TerminalCommandBlock(
          id: 1,
          promptRow: 0,
          commandRow: 0,
          outputRow: 1,
          endRow: 2,
          command: 'cargo test',
          output: 'test failed',
          exitCode: 101,
        ),
        TerminalCommandBlock(
          id: 2,
          promptRow: 3,
          commandRow: 3,
          outputRow: 4,
          endRow: 4,
          command: 'ls',
          output: 'README.md',
          exitCode: 0,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 300,
              height: 400,
              child: TerminalCommandGutterOverlay(
                blocks: blocks,
                scrollController: scrollController,
                lineHeightResolver: () => 20,
                onSelectBlock: (block) => tapped = block,
              ),
            ),
          ),
        ),
      );

      expect(findTooltip('cargo test (exit 101)'), findsOneWidget);
      expect(findTooltip('ls'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('command-block-gutter-1')));
      await tester.pump();
      expect(tapped?.id, 1);
    });
  });

  group('showTerminalCommandBlockActionSheet', () {
    testWidgets('limits layout of long output while keeping its full text', (
      tester,
    ) async {
      final output = '${'a' * 4095}🍌${'b' * 20000}';
      final block = TerminalCommandBlock(
        id: 1,
        outputRow: 1,
        command: 'cat report.json',
        output: output,
      );
      TerminalCommandBlockAction? action;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  action = await showTerminalCommandBlockActionSheet(
                    context,
                    block: block,
                    canRerun: true,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      final preview = tester
          .widgetList<Text>(find.byType(Text))
          .singleWhere((text) => text.maxLines == 6);
      expect(preview.data!.length, lessThan(5000));
      expect(preview.data, endsWith('🍌'));
      expect(preview.semanticsLabel, output);
      await tester.ensureVisible(find.text('Copy Output'));
      await tester.tap(find.text('Copy Output'));
      await tester.pumpAndSettle();
      expect(action, TerminalCommandBlockAction.copyOutput);
      expect(block.output, output);
    });

    testWidgets('shows Fix with Agent for failed block and returns action', (
      tester,
    ) async {
      TerminalCommandBlockAction? chosen;
      const failedBlock = TerminalCommandBlock(
        id: 1,
        outputRow: 1,
        command: 'pytest',
        output: 'AssertionError: boom',
        exitCode: 1,
        workingDirectory: '/srv/project',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  chosen = await showTerminalCommandBlockActionSheet(
                    context,
                    block: failedBlock,
                    canRerun: true,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('Fix with Agent'), findsOneWidget);
      expect(find.text('Copy Output'), findsOneWidget);
      expect(find.text('Rerun'), findsOneWidget);
      expect(find.text('Save as Snippet'), findsOneWidget);
      expect(find.text('exit 1'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('command-block-action-escalate')),
      );
      await tester.pumpAndSettle();
      expect(chosen, TerminalCommandBlockAction.escalateToAgent);
    });

    testWidgets('shows Ask Agent for succeeded block', (tester) async {
      const okBlock = TerminalCommandBlock(
        id: 2,
        outputRow: 1,
        command: 'git log -1',
        output: 'commit abc123',
        exitCode: 0,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  showTerminalCommandBlockActionSheet(
                    context,
                    block: okBlock,
                    canRerun: true,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('Ask Agent'), findsOneWidget);
      expect(find.text('exit 0'), findsOneWidget);
    });
  });

  group('showTerminalEscalationTargetSheet', () {
    testWidgets('lists open chats and Start new Native Chat', (tester) async {
      TerminalEscalationTarget? picked;
      final now = DateTime.utc(2026, 12, 10);
      final session = AcpSessionState(
        key: AcpSessionKey.of(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          bridgeId: '0123456789abcdef0123456789abcdef',
          acpSessionId: 'sess-1',
        ),
        providerLabel: 'Claude Code',
        title: 'Debug CI',
        cwd: '/repo',
        status: AcpConnectionStatus.ready,
        createdAt: now,
        lastActivityAt: now,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  picked = await showTerminalEscalationTargetSheet(
                    context,
                    activeSessions: [session],
                    preferredCwd: '/repo',
                  );
                },
                child: const Text('Pick'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Pick'));
      await tester.pumpAndSettle();

      expect(find.text('Debug CI'), findsOneWidget);
      expect(find.text('Start new Native Chat'), findsOneWidget);

      await tester.tap(find.text('Debug CI'));
      await tester.pumpAndSettle();
      expect(
        picked,
        isA<TerminalEscalationExistingChat>().having(
          (e) => e.sessionKey,
          'sessionKey',
          session.key,
        ),
      );
    });
  });

  group('showMuxWindowContextMenu promote/demote items', () {
    testWidgets('shows Open in Native Chat enabled and disabled explanations', (
      tester,
    ) async {
      MuxWindowContextAction? chosen;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () async {
                    chosen = await showMuxWindowContextMenu(
                      context: context,
                      isPinned: false,
                      showOpenInNativeChat: true,
                      canOpenInNativeChat: true,
                    );
                  },
                  child: const Text('Menu'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Menu'));
      await tester.pumpAndSettle();
      expect(find.text('Open in Native Chat'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('mux-window-menu-open-native-chat')),
      );
      await tester.pumpAndSettle();
      expect(chosen, MuxWindowContextAction.openInNativeChat);
    });

    testWidgets('shows disabled explanation for Drop to Terminal', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () {
                    showMuxWindowContextMenu(
                      context: context,
                      isPinned: false,
                      showDropToTerminal: true,
                      dropToTerminalDisabledReason:
                          'Hermes does not support resuming in a terminal.',
                    );
                  },
                  child: const Text('Menu'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Menu'));
      await tester.pumpAndSettle();
      expect(find.text('Drop to Terminal'), findsOneWidget);
      expect(
        find.text('Hermes does not support resuming in a terminal.'),
        findsOneWidget,
      );
    });
  });

  group('showTerminalCommandBlockActionSheet rerun guards', () {
    testWidgets('disables rerun when command text was truncated', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  showTerminalCommandBlockActionSheet(
                    context,
                    block: const TerminalCommandBlock(
                      id: 9,
                      outputRow: 1,
                      command: 'echo very-long',
                      output: 'ok',
                      exitCode: 0,
                      isCommandTruncated: true,
                    ),
                    canRerun: true,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      final tile = tester.widget<ListTile>(
        find.byKey(const ValueKey('command-block-action-rerun')),
      );
      expect(tile.enabled, isFalse);
      expect(
        find.text('Command was truncated and cannot be rerun safely'),
        findsOneWidget,
      );
    });
  });
}
