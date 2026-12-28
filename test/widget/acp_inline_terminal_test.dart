// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart' as domain;
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_composer_controller.dart';
import 'package:monkeyssh/presentation/controllers/acp_inline_terminal_controller.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_terminal.dart';
import 'package:monkeyssh/presentation/widgets/keyboard_toolbar.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';
import 'package:xterm/xterm.dart';

import '../helpers/mocks.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';
import '../support/memory_settings_service.dart';

class _FakeConnector extends Fake implements AcpBridgeConnector {}

class _FakeRecent extends Fake implements AcpRecentSessionsService {}

class _RecordingManager extends AcpSessionManager {
  _RecordingManager()
    : super(
        connector: _FakeConnector(),
        recentSessions: _FakeRecent(),
        isProUnlocked: () => true,
      );

  int promptCount = 0;

  @override
  Future<AcpPromptResult> prompt(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) async {
    promptCount++;
    return const AcpPromptResult(stopReason: AcpStopReason.endTurn);
  }
}

final class _FakeInlineProcess implements AcpInlineTerminalProcess {
  final outputController = StreamController<List<int>>.broadcast();
  final exit = Completer<int?>();
  final written = <List<int>>[];
  final resizes = <(int, int)>[];
  bool stopped = false;
  bool closed = false;

  @override
  Stream<List<int>> get output => outputController.stream;

  @override
  Future<int?> get exitStatus => exit.future;

  @override
  void write(List<int> bytes) => written.add(bytes);

  @override
  void resize(int columns, int rows) => resizes.add((columns, rows));

  @override
  void stop() {
    stopped = true;
    close();
  }

  @override
  void close() {
    closed = true;
    if (!exit.isCompleted) exit.complete(null);
  }

  void emit(String text) => outputController.add(utf8.encode(text));

  String get writtenText =>
      utf8.decode(written.expand((chunk) => chunk).toList());
}

const _onePixelPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

AcpSessionKey _key() => AcpSessionKey.of(
  hostId: 1,
  providerId: 'copilot',
  bridgeId: 'bridge',
  acpSessionId: 'session',
);

AcpSessionState _session({
  AcpPromptStatus promptStatus = AcpPromptStatus.idle,
}) {
  final now = DateTime(2026);
  return AcpSessionState(
    key: _key(),
    providerLabel: 'Copilot',
    cwd: '/repo',
    status: AcpConnectionStatus.ready,
    createdAt: now,
    lastActivityAt: now,
    promptStatus: promptStatus,
  );
}

void main() {
  group('composer leading ! shell mode', () {
    testWidgets(
      'subtly shifts composer UI while leading ! is present and runs directly',
      (tester) async {
        final manager = _RecordingManager();
        final ranCommands = <String>[];
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(),
          onShellCommand: (command, {required sendToAgent}) {
            ranCommands.add(command);
            return true;
          },
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: Column(
                children: [
                  const Expanded(child: SizedBox.expand()),
                  AcpComposer(
                    controller: controller,
                    collapsesWhenUnfocused: false,
                    controls: const Text('Model picker'),
                  ),
                ],
              ),
            ),
          ),
        );

        final surfaceFinder = find.byKey(
          const ValueKey('acp-composer-surface'),
        );
        final normalSurface = tester.widget<DecoratedBox>(surfaceFinder);
        final normalColor = (normalSurface.decoration as BoxDecoration).color;
        expect(
          find.byKey(const ValueKey('acp-shell-mode-indicator')),
          findsNothing,
        );
        expect(find.text('Model picker'), findsOneWidget);

        // Typing `!` alone enters shell mode with a subtle visual shift and
        // disables Run until a command follows.
        await tester.enterText(find.byType(TextField), '!');
        await tester.pump();
        expect(controller.isShellCommandMode, isTrue);
        expect(controller.canSend, isFalse);
        expect(
          find.byKey(const ValueKey('acp-shell-mode-indicator')),
          findsOneWidget,
        );
        expect(find.text('Send output to agent'), findsOneWidget);
        await tester.enterText(find.byType(TextField), '!!  ');
        await tester.pump();
        expect(controller.canSend, isFalse);
        expect(find.text('Keep in chat only'), findsOneWidget);
        await tester.enterText(find.byType(TextField), '!!git status');
        await tester.pump();
        expect(controller.shellCommandText, 'git status');
        await tester.tap(find.text('Keep in chat only'));
        await tester.pump();
        expect(controller.text, '!git status');
        expect(controller.caret, controller.text.length);
        expect(findTooltip('Run command'), findsOneWidget);

        final shellSurface = tester.widget<DecoratedBox>(surfaceFinder);
        final shellDecoration = shellSurface.decoration as BoxDecoration;
        expect(shellDecoration.color, isNot(normalColor));

        // Typing a command after `!` enables Run command.
        await tester.enterText(find.byType(TextField), '!git status');
        await tester.pump();
        expect(controller.canSend, isTrue);
        expect(controller.shellCommandText, 'git status');

        // Staged attachments stay untouched when running a `!` command.
        controller.addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'note.txt',
            bytes: Uint8List.fromList(utf8.encode('hello')),
            mimeType: 'text/plain',
          ),
        );
        await tester.pump();

        await tester.tap(find.bySemanticsLabel('Run command'));
        await tester.pump();

        expect(ranCommands, ['git status']);
        expect(manager.promptCount, 0);
        expect(controller.text, isEmpty);
        expect(controller.isShellCommandMode, isFalse);
        expect(controller.attachments, hasLength(1));
        expect(
          find.byKey(const ValueKey('acp-shell-mode-indicator')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'can run ! command while agent turn is streaming without cancelling turn',
      (tester) async {
        final manager = _RecordingManager();
        final ranCommands = <String>[];
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(promptStatus: AcpPromptStatus.streaming),
          onShellCommand: (command, {required sendToAgent}) {
            ranCommands.add(command);
            return true;
          },
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: Column(
                children: [
                  const Expanded(child: SizedBox.expand()),
                  AcpComposer(
                    controller: controller,
                    collapsesWhenUnfocused: false,
                  ),
                ],
              ),
            ),
          ),
        );

        await tester.enterText(find.byType(TextField), '!ls');
        await tester.pump();

        expect(findTooltip('Stop active turn'), findsOneWidget);
        expect(findTooltip('Run command'), findsOneWidget);

        await tester.tap(find.bySemanticsLabel('Run command'));
        await tester.pump();

        expect(ranCommands, ['ls']);
        expect(manager.promptCount, 0);
      },
    );

    testWidgets(
      'keeps large pasted ! scripts and suffixes inline instead of collapsing to attachments',
      (tester) async {
        final manager = _RecordingManager();
        final ranCommands = <String>[];
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(),
          onShellCommand: (command, {required sendToAgent}) {
            ranCommands.add(command);
            return true;
          },
        );
        final focusController = AcpComposerFocusController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: Column(
                children: [
                  const Expanded(child: SizedBox.expand()),
                  AcpComposer(
                    controller: controller,
                    focusController: focusController,
                    collapsesWhenUnfocused: false,
                  ),
                ],
              ),
            ),
          ),
        );

        final longScript =
            '!${List<String>.generate(25, (i) => 'echo line $i').join('\n')}';

        // Direct field paste of a 25-line `!` script stays inline.
        await tester.enterText(find.byType(TextField), longScript);
        await tester.pump();
        expect(controller.attachments, isEmpty);
        expect(controller.isShellCommandMode, isTrue);
        expect(controller.text, longScript);

        // Toolbar paste of a 25-line `!` script into an empty field stays inline.
        controller.setText('');
        await tester.pump();
        focusController.pasteText(longScript);
        await tester.pump();
        expect(controller.attachments, isEmpty);
        expect(controller.isShellCommandMode, isTrue);
        expect(controller.text, longScript);

        // Pasting a 25-line suffix onto an existing `!` draft stays inline.
        controller.setText('!cat <<EOF\n');
        await tester.pump();
        final longSuffix = List<String>.generate(
          25,
          (i) => 'row $i',
        ).join('\n');
        focusController.pasteText(longSuffix);
        await tester.pump();
        expect(controller.attachments, isEmpty);
        expect(controller.isShellCommandMode, isTrue);
        expect(controller.text, '!cat <<EOF\n$longSuffix');
      },
    );
  });

  group('AcpInlineTerminalCard', () {
    testWidgets('displays live output, focuses on tap, forwards keyboard & toolbar input, '
        'and supports stop/restart/expand', (tester) async {
      final processes = <_FakeInlineProcess>[];
      final session = AcpInlineTerminalSession(
        id: 'inline-term-1',
        command: 'python3',
        cwd: '/repo',
        fallbackStartDelay: Duration.zero,
        start:
            ({required command, required columns, required rows, cwd}) async {
              final proc = _FakeInlineProcess();
              processes.add(proc);
              return proc;
            },
      );
      addTearDown(session.dispose);

      final focusController = AcpComposerFocusController();
      final toolbarController = KeyboardToolbarController();
      focusController.keyboardToolbarController = toolbarController;
      addTearDown(toolbarController.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark,
          home: Scaffold(
            body: AcpInlineTerminalCard(
              entry: session.toTimelineEntry(),
              session: session,
              focusController: focusController,
              keyboardToolbarController: toolbarController,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(processes, hasLength(1));
      expect(find.byType(MonkeyTerminalView), findsOneWidget);
      expect(find.text('Tap to type'), findsOneWidget);
      expect(focusController.hasInlineTerminalFocus, isFalse);

      // Emit output from remote PTY.
      processes.first.emit('ready> ');
      await tester.pump();
      expect(session.plainTextSnapshot(), 'ready>');

      // Give the miniature terminal focus by tapping inside it.
      await tester.tap(find.byType(MonkeyTerminalView));
      await tester.pump();

      expect(
        find.byKey(const ValueKey('acp-inline-terminal-focused-badge')),
        findsOneWidget,
      );
      expect(focusController.hasInlineTerminalFocus, isTrue);
      expect(focusController.hasFocus, isTrue);

      // Typing via hardware key events goes directly to the PTY process.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(processes.first.writtenText, contains('hi'));

      // Toolbar input, Alt+Enter (ESC CR), & Ctrl+C via focusController
      // delegate to the focused inline terminal, and activeInlineTerminal
      // exposes the focused terminal for embedded toolbar menus.
      expect(focusController.activeInlineTerminal, same(session.terminal));
      toolbarController.toggleAlt();
      focusController.sendSpecialKey(TerminalKey.enter);
      await tester.pump();
      expect(processes.first.writtenText, contains('\x1b\r'));

      toolbarController.toggleCtrl();
      focusController.insertText('c');
      await tester.pump();
      expect(processes.first.writtenText, contains('\x03'));

      // Header action buttons meet the 44x44 minimum touch target.
      expect(tester.getSize(findTooltip('Stop command')), const Size(44, 44));

      // Expand / compact height toggle works.
      final animatedBefore = tester.widget<AnimatedContainer>(
        find.byType(AnimatedContainer),
      );
      expect(
        animatedBefore.constraints?.minHeight,
        kAcpInlineTerminalCompactHeight,
      );
      await tester.tap(findTooltip('Expand terminal'));
      await tester.pumpAndSettle();
      final animatedAfter = tester.widget<AnimatedContainer>(
        find.byType(AnimatedContainer),
      );
      expect(
        animatedAfter.constraints?.minHeight,
        kAcpInlineTerminalExpandedHeight,
      );

      // Stop ends the command and shows stopped badge + Run again.
      await tester.tap(findTooltip('Stop command'));
      await tester.pump();
      expect(processes.first.stopped, isTrue);
      expect(find.text('stopped'), findsOneWidget);
      expect(findTooltip('Run again'), findsOneWidget);
      expect(focusController.hasInlineTerminalFocus, isFalse);

      // Run again spawns a new interactive process.
      await tester.tap(findTooltip('Run again'));
      await tester.pump();
      expect(processes, hasLength(2));
      expect(session.isInteractive, isTrue);

      // Exiting with status 0 displays exit 0 badge.
      processes[1].exit.complete(0);
      await processes[1].outputController.close();
      await tester.pump();
      expect(find.text('exit 0'), findsOneWidget);
    });

    group('once the command settles', () {
      late List<_FakeInlineProcess> processes;
      late AcpInlineTerminalSession session;

      Future<void> pumpCard(
        WidgetTester tester, {
        ValueNotifier<double>? width,
      }) async {
        processes = <_FakeInlineProcess>[];
        session = AcpInlineTerminalSession(
          id: 'inline-fit',
          command: 'ls',
          fallbackStartDelay: Duration.zero,
          start:
              ({required command, required columns, required rows, cwd}) async {
                final proc = _FakeInlineProcess();
                processes.add(proc);
                return proc;
              },
        );
        addTearDown(session.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: ValueListenableBuilder<double>(
                  valueListenable: width ?? ValueNotifier<double>(800),
                  builder: (context, width, child) =>
                      SizedBox(width: width, child: child),
                  child: AcpInlineTerminalCard(
                    entry: session.toTimelineEntry(),
                    session: session,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      Future<void> finish(
        WidgetTester tester,
        _FakeInlineProcess process,
      ) async {
        process.exit.complete(0);
        await process.outputController.close();
        await tester.pump();
        await tester.pumpAndSettle();
      }

      Finder viewport() =>
          find.byKey(const ValueKey('acp-inline-terminal-viewport-inline-fit'));

      Finder divider() => find.descendant(
        of: find.byType(AcpInlineTerminalCard),
        matching: find.byType(Divider),
      );

      double lineHeight(WidgetTester tester) => tester
          .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
          .renderTerminal
          .lineHeight;

      testWidgets('shrinks to short output and disappears without output', (
        tester,
      ) async {
        await pumpCard(tester);
        expect(
          tester.getSize(viewport()).height,
          kAcpInlineTerminalCompactHeight,
        );

        processes.single.emit('one\r\ntwo\r\n');
        await tester.pump();
        // Still running: the box keeps its full height.
        expect(
          tester.getSize(viewport()).height,
          kAcpInlineTerminalCompactHeight,
        );

        await finish(tester, processes.single);
        expect(find.text('exit 0'), findsOneWidget);
        expect(tester.getSize(viewport()).height, 2 * lineHeight(tester) + 12);
        expect(findTooltip('Expand terminal'), findsNothing);
        expect(divider(), findsOneWidget);

        // Running again restores the full box while the command runs.
        await tester.tap(findTooltip('Run again'));
        await tester.pumpAndSettle();
        expect(processes, hasLength(2));
        expect(
          tester.getSize(viewport()).height,
          kAcpInlineTerminalCompactHeight,
        );
        expect(findTooltip('Expand terminal'), findsOneWidget);

        await finish(tester, processes.last);
        expect(tester.getSize(viewport()).height, 0);
        expect(divider(), findsNothing);
        expect(findTooltip('Expand terminal'), findsNothing);
        expect(findTooltip('Run again'), findsOneWidget);
      });

      testWidgets('keeps the full box when output fills it', (tester) async {
        await pumpCard(tester);
        processes.single.emit(
          List<String>.generate(40, (i) => 'line $i').join('\r\n'),
        );
        await tester.pump();
        await finish(tester, processes.single);

        expect(
          tester.getSize(viewport()).height,
          kAcpInlineTerminalCompactHeight,
        );
        expect(findTooltip('Expand terminal'), findsOneWidget);
        expect(divider(), findsOneWidget);
      });

      testWidgets('counts inverse and underlined spaces as output', (
        tester,
      ) async {
        await pumpCard(tester);
        processes.single.emit('\x1b[7m   \x1b[0m\r\n\r\n\x1b[4m   \x1b[0m');
        await tester.pump();
        await finish(tester, processes.single);

        expect(tester.getSize(viewport()).height, 3 * lineHeight(tester) + 12);
      });

      testWidgets('refits when a resize rewraps the output', (tester) async {
        final width = ValueNotifier<double>(400);
        addTearDown(width.dispose);
        Future<void> resizeTo(double value) async {
          width.value = value;
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          await tester.pumpAndSettle();
        }

        await pumpCard(tester, width: width);
        processes.single.emit('x' * (session.terminal.viewWidth + 5));
        await tester.pump();
        await finish(tester, processes.single);
        expect(tester.getSize(viewport()).height, 2 * lineHeight(tester) + 12);

        await resizeTo(800);
        expect(tester.getSize(viewport()).height, lineHeight(tester) + 12);

        // Rewrapping onto two rows scrolls the first into scrollback, so the
        // card goes back to the full box instead of clipping to one row.
        await resizeTo(400);
        expect(
          tester.getSize(viewport()).height,
          kAcpInlineTerminalCompactHeight,
        );
        expect(findTooltip('Expand terminal'), findsOneWidget);
      });

      testWidgets('keeps the full box while an image is placed', (
        tester,
      ) async {
        await pumpCard(tester);
        await tester.runAsync(() async {
          // Written straight to the terminal so the image decodes in real
          // async rather than in the test's fake zone.
          session.terminal.write(
            '\x1b_Ga=T,f=100,c=4,r=2;$_onePixelPngBase64\x1b\\',
          );
          for (var waited = 0; waited < 2000; waited += 20) {
            if (session.terminal.graphics.hasPlacements) break;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
        expect(session.terminal.graphics.hasPlacements, isTrue);
        await finish(tester, processes.single);

        expect(session.settledOutputRows, isNull);
        expect(
          tester.getSize(viewport()).height,
          kAcpInlineTerminalCompactHeight,
        );
      });

      testWidgets('keeps the full box while an image is still decoding', (
        tester,
      ) async {
        await pumpCard(tester);
        // Outside runAsync the decode cannot finish, so the command exits with
        // the image still pending.
        processes.single.emit(
          '\x1b_Ga=T,f=100,c=4,r=2;$_onePixelPngBase64\x1b\\',
        );
        await tester.pump();
        await finish(tester, processes.single);

        expect(session.terminal.graphics.hasPlacements, isFalse);
        expect(session.settledOutputRows, isNull);
        expect(
          tester.getSize(viewport()).height,
          kAcpInlineTerminalCompactHeight,
        );
      });

      testWidgets('keeps the terminal rows while Run again grows the box', (
        tester,
      ) async {
        await pumpCard(tester);
        final rows = session.terminal.viewHeight;
        processes.single.emit('one\r\ntwo\r\n');
        await tester.pump();
        await finish(tester, processes.single);
        expect(tester.getSize(viewport()).height, 2 * lineHeight(tester) + 12);

        await tester.tap(findTooltip('Run again'));
        for (var frame = 0; frame < 15; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          expect(session.terminal.viewHeight, rows);
        }
        await tester.pumpAndSettle();
        expect(session.terminal.viewHeight, rows);
        expect(
          processes.last.resizes.map((size) => size.$2),
          everyElement(rows),
        );
        expect(
          tester.getSize(viewport()).height,
          kAcpInlineTerminalCompactHeight,
        );
      });
    });
  });

  group('AgentChatScreen inline ! terminal end-to-end', () {
    testWidgets(
      'runs !command inline in the chat transcript and accepts interactive typing',
      (tester) async {
        final key = fakeAcpKey();
        final now = DateTime(2026);
        // The trailing space is escaped and part of the final argument.
        const script = r"  read name && printf '<%s>\n' foo\ ";
        final initial = AcpSessionState(
          key: key,
          providerLabel: 'Copilot',
          cwd: '/repo/app',
          status: AcpConnectionStatus.ready,
          createdAt: now,
          lastActivityAt: now,
          timeline: domain.AcpTimeline(
            entries: [
              domain.AcpMessageEntry(
                role: domain.AcpMessageRole.agent,
                order: 0,
                content: const [AcpTextContent('```bash\n$script\n```')],
              ),
            ],
          ),
        );
        final manager = FakeAcpSessionManager(sessions: [initial]);
        addTearDown(manager.dispose);

        final ssh = MockSshService();
        final launchPrefs = MockHostCliLaunchPreferencesService();
        when(() => ssh.getSessionsForHost(any())).thenReturn(const []);
        when(() => launchPrefs.getPreferencesForHost(any()))
            .thenAnswer((_) async => const HostCliLaunchPreferences());

        final launches = <({String command, String? cwd})>[];
        final processes = <_FakeInlineProcess>[];

        final settings = MemorySettingsService();
        final secrets = SecretEncryptionService.forTesting();
        Widget openChat() => ProviderScope(
          overrides: [
            settingsServiceProvider.overrideWithValue(settings),
            secretEncryptionServiceProvider.overrideWithValue(secrets),
            acpSessionManagerProvider.overrideWithValue(manager),
            sshServiceProvider.overrideWithValue(ssh),
            hostAgentFeaturesProvider.overrideWith(
              (_, _) => Stream.value(const HostAgentFeatures()),
            ),
            hostCliLaunchPreferencesServiceProvider.overrideWithValue(
              launchPrefs,
            ),
          ],
          child: MaterialApp(
            theme: FluttyTheme.dark,
            home: AgentChatScreen(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              attachmentActionsBuilder: (_, _) =>
                  const AcpComposerAttachmentActions(),
              inlineTerminalStarter:
                  ({
                    required command,
                    required columns,
                    required rows,
                    cwd,
                  }) async {
                    launches.add((command: command, cwd: cwd));
                    final proc = _FakeInlineProcess();
                    processes.add(proc);
                    return proc;
                  },
            ),
          ),
        );
        await tester.pumpWidget(openChat());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final field = find.byKey(const ValueKey('acp-composer-field'));
        await tester.tap(findTooltip('Run this'));
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(field).controller!.text, '!$script');
        expect(launches, isEmpty);

        expect(
          find.byKey(const ValueKey('acp-shell-mode-indicator')),
          findsOneWidget,
        );

        // Run the command directly.
        await tester.tap(find.bySemanticsLabel('Run command'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));

        expect(manager.sentPrompts, isEmpty);
        expect(launches, [(command: script, cwd: '/repo/app')]);
        expect(processes, hasLength(1));
        expect(find.byType(AcpInlineTerminalCard), findsOneWidget);
        expect(find.byType(MonkeyTerminalView), findsOneWidget);

        // Stream output, tap to focus, and type interactively.
        processes.first.emit('Name? ');
        await tester.pump();

        await tester.tap(find.byType(MonkeyTerminalView));
        await tester.pump();
        expect(
          find.byKey(const ValueKey('acp-inline-terminal-focused-badge')),
          findsOneWidget,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(processes.first.writtenText, contains('a'));

        processes.first.emit('\r\n\x1b[32mDone\x1b[0m');
        processes.first.exit.complete(0);
        await processes.first.outputController.close();
        await tester.pump();
        expect(find.text('exit 0'), findsOneWidget);
        expect(manager.sentPromptKeys, [key]);
        final text = (manager.sentPrompts.single.single as AcpTextContent).text;
        expect(text, contains('read name'));
        expect(text, contains('Name?'));
        expect(text, contains('Done'));
        expect(text, isNot(contains('\x1b')));
        expect(find.text('Sent to agent'), findsOneWidget);

        await tester.tap(field);
        await tester.pumpAndSettle();
        await tester.enterText(field, '!!pwd');
        await tester.pump();
        await tester.tap(find.bySemanticsLabel('Run command'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));
        expect(launches.last.command, 'pwd');
        processes.last.emit('private output');
        processes.last.exit.complete(1);
        await processes.last.outputController.close();
        await tester.pumpAndSettle();
        expect(manager.sentPrompts, hasLength(1));
        expect(find.text('Only in this chat'), findsOneWidget);

        await tester.tap(findTooltip('Run again without sending'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));
        expect(launches, hasLength(3));
        expect(launches.last.command, 'pwd');
        processes.last.emit('new output');
        processes.last.exit.complete(0);
        await processes.last.outputController.close();
        await tester.pumpAndSettle();
        expect(manager.sentPrompts, hasLength(1));
        expect(find.text('Only in this chat'), findsNWidgets(2));

        // A fresh provider scope has no retained terminals, only encrypted rows.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(openChat());
        await tester.pumpAndSettle();
        expect(find.text('Sent to agent'), findsOneWidget);
        expect(find.text('Only in this chat'), findsNWidgets(2));
        final restored = tester.widgetList<MonkeyTerminalView>(
          find.byType(MonkeyTerminalView),
        );
        expect(
          restored.map(
            (view) => view.terminal.buffer.lines[0].getText().trim(),
          ),
          ['Name?', 'private output', 'new output'],
        );
        expect(launches, hasLength(3));
        expect(manager.sentPrompts, hasLength(1));
      },
    );

    test('preserves UTF-16 surrogate pairs across budgeted inline terminal parse slices', () async {
      final process = _FakeInlineProcess();
      final session = AcpInlineTerminalSession(
        id: 'inline-surrogate',
        command: 'printf emoji',
        cwd: '/tmp',
        startedAt: DateTime(2026),
        start: ({
          required command,
          required columns,
          required rows,
          cwd,
        }) async => process,
      );
      addTearDown(session.dispose);

      unawaited(session.ensureStarted(columns: 80, rows: 12));
      await Future<void>.delayed(Duration.zero);

      // Place a surrogate-pair emoji right across the 16,384-code-unit slice
      // boundary (16,383 ASCII chars + 2-unit emoji + trailing marker).
      final payload = '${'a' * 16383}😀DONE\r\n';
      process.emit(payload);
      process.exit.complete(0);
      await process.outputController.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final snapshot = session.plainTextSnapshot();
      expect(snapshot, contains('😀DONE'));
    });
  });
}
