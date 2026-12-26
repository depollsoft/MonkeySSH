// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart' show TextInputClient;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/snippet_repository.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/domain/services/acp_auth_browser_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart';
import 'package:monkeyssh/presentation/widgets/acp_auth_method_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_sign_in_terminal.dart';
import 'package:monkeyssh/presentation/widgets/keyboard_toolbar.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';
import 'package:monkeyssh/presentation/widgets/terminal_pinch_zoom_gesture_handler.dart';
import 'package:monkeyssh/presentation/widgets/terminal_text_input_handler.dart';
import 'package:xterm/xterm.dart' show CellOffset;

import '../helpers/mocks.dart';
import '../helpers/tooltip_finder.dart';

final class _FakeSignInProcess implements AcpSignInProcess {
  final outputController = StreamController<List<int>>.broadcast();
  final exit = Completer<int?>();
  final List<List<int>> written = <List<int>>[];
  final List<(int, int)> resizes = <(int, int)>[];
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
  void close() {
    closed = true;
    if (!exit.isCompleted) exit.complete(null);
  }

  void emit(String text) => outputController.add(utf8.encode(text));
}

final _launch = AcpTerminalAuthLaunch.forMethod(
  hostId: 1,
  providerId: 'builtin:copilot-cli',
  providerLabel: 'Copilot CLI',
  method: const AcpAuthMethod(
    id: 'terminal-login',
    name: 'Log in from the terminal',
    type: AcpAuthMethod.terminalType,
    description: 'Follow the prompts to finish signing in.',
    args: ['--login'],
  ),
  launchArgv: const ['copilot', '--acp'],
  workingDirectory: '/repo',
);

Future<({List<_FakeSignInProcess> processes, bool? Function() result})> _open(
  WidgetTester tester,
) async {
  final processes = <_FakeSignInProcess>[];
  bool? result;
  var completed = false;
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => ElevatedButton(
          onPressed: () async {
            result = await showAcpSignInTerminal(
              context,
              launch: _launch,
              start:
                  ({
                    required columns,
                    required rows,
                    required cancelled,
                  }) async {
                    final process = _FakeSignInProcess();
                    processes.add(process);
                    return process;
                  },
            );
            completed = true;
          },
          child: const Text('open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  return (processes: processes, result: () => completed ? result : null);
}

/// Registers tests from acp_sign_in_terminal_test.dart.
void registerWidgetAcpSignInTerminalTests() {
  group('acp_sign_in_terminal', () {
    test('SSH sign-in keeps output sent before the terminal listens', () async {
      registerFallbackValue(const SSHPtyConfig());
      final session = MockSshSession();
      final channel = MockSSHSession();
      final stdout = StreamController<Uint8List>()
        ..add(
          Uint8List.fromList(utf8.encode('Open https://example.com/dev\n')),
        );
      when(() => channel.stdout).thenAnswer((_) => stdout.stream);
      when(() => channel.stderr).thenAnswer((_) => const Stream.empty());
      when(channel.close).thenAnswer((_) {});
      when(() => session.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => channel);

      final process = await startAcpSignInOverSsh(
        session,
        'login',
        columns: 80,
        rows: 24,
      );
      // The channel's buffered output is delivered before anything listens,
      // as it is while the sign-in screen is still awaiting the start.
      await pumpEventQueue();
      final received = <int>[];
      process.output.listen(received.addAll);
      await pumpEventQueue();

      expect(utf8.decode(received), 'Open https://example.com/dev\n');
      process.close();
      await stdout.close();
    });

    testWidgets(
      'share revocation reaches a pending terminal sign-in before route removal',
      (tester) async {
        VoidCallback? revoke;
        bool Function()? guard;
        final pending = Completer<AcpSignInProcess>();
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  await showAcpSignInTerminal(
                    context,
                    launch: _launch,
                    registerShareRoute: (route, {onRevoke}) {
                      revoke = onRevoke;
                      return true;
                    },
                    start:
                        ({
                          required columns,
                          required rows,
                          required cancelled,
                        }) {
                          guard = cancelled;
                          return pending.future;
                        },
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(guard!(), isFalse);
        revoke!();
        expect(guard!(), isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
        pending.completeError(StateError('revoked'));
        await tester.pump();
      },
    );

    testWidgets('a zero exit status closes the terminal as signed in', (
      tester,
    ) async {
      final opened = await _open(tester);
      final process = opened.processes.single;

      expect(find.text('Sign in to Copilot CLI'), findsOneWidget);
      expect(find.text('Log in from the terminal'), findsOneWidget);
      expect(
        find.text('Follow the prompts to finish signing in.'),
        findsOneWidget,
      );
      expect(find.text('sign-in running · tap to type'), findsOneWidget);
      expect(
        tester.getSemantics(find.text('sign-in running · tap to type')).label,
        'sign-in running · tap to type',
      );

      process.emit(
        'Open \x1b[4mhttps://example.com/device?code=AB12\x1b[0m.\r\n',
      );
      await tester.pump();
      expect(find.text('https://example.com/device?code=AB12'), findsOneWidget);

      process.exit.complete(0);
      await tester.pumpAndSettle();

      expect(opened.result(), isTrue);
      expect(find.text('Sign in to Copilot CLI'), findsNothing);
      expect(process.closed, isTrue);
    });

    test('opens only http(s) addresses with a host', () {
      expect(acpSignInWebLink('https://example.com/device'), isNotNull);
      expect(acpSignInWebLink('HTTP://example.com'), isNotNull);
      expect(acpSignInWebLink('custom:https://example.com'), isNull);
      expect(acpSignInWebLink('javascript:alert(1)//https://x'), isNull);
      expect(acpSignInWebLink('https:///no-host'), isNull);
      expect(acpSignInWebLink('file:///etc/passwd'), isNull);
    });

    testWidgets('a hyperlink to another scheme is not offered', (tester) async {
      final opened = await _open(tester);
      opened.processes.single.emit(
        '\x1b]8;;custom:https://example.com\x07Sign in\x1b]8;;\x07\r\n',
      );
      await tester.pump();
      expect(find.textContaining('custom:'), findsNothing);
      opened.processes.single.emit(
        '\x1b]8;;https://example.com/ok\x07Sign in\x1b]8;;\x07\r\n',
      );
      await tester.pump();
      expect(find.text('https://example.com/ok'), findsOneWidget);
      opened.processes.single.exit.complete(1);
      await tester.pump();
    });

    testWidgets('a non-zero exit stays open and can run again', (tester) async {
      final opened = await _open(tester);
      opened.processes.single.exit.complete(3);
      await tester.pump();

      expect(find.text('sign-in exited with status 3'), findsOneWidget);
      expect(opened.result(), isNull);

      await tester.tap(find.widgetWithText(TextButton, 'Run again'));
      await tester.pump();
      expect(opened.processes, hasLength(2));
      expect(opened.processes.first.closed, isTrue);

      await tester.tap(findTooltip('Cancel sign-in'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(opened.result(), isFalse);
      expect(opened.processes.last.closed, isTrue);
    });

    testWidgets('a process that cannot start reports it without crashing', (
      tester,
    ) async {
      bool? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result = await showAcpSignInTerminal(
                  context,
                  launch: _launch,
                  start:
                      ({required columns, required rows, required cancelled}) =>
                          Future<AcpSignInProcess>.error(
                            StateError('no channel'),
                          ),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(
        find.text('couldn’t open a terminal on this host'),
        findsOneWidget,
      );
      expect(find.widgetWithText(TextButton, 'Run again'), findsOneWidget);
      await tester.tap(findTooltip('Cancel sign-in'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(result, isFalse);
    });

    test('AcpSignInBrowserOscFilter extracts split frames and rejects wrong nonces', () {
      const nonce = 'fedcba9876543210fedcba9876543210';
      final filter = AcpSignInBrowserOscFilter(nonce);
      final urls = <Uri>[];

      const fullFrame =
          'before \x1b]$acpSignInBrowserOscPrefix$nonce;https://accounts.x.ai/oauth2/device?user_code=OK-1\x07 after';
      final visible = StringBuffer();
      for (var i = 0; i < fullFrame.length; i += 7) {
        final end = (i + 7).clamp(0, fullFrame.length);
        visible.write(
          filter.process(fullFrame.substring(i, end), onUrl: urls.add),
        );
      }
      visible.write(filter.flush());

      expect(visible.toString(), 'before  after');
      expect(urls, [
        Uri.parse('https://accounts.x.ai/oauth2/device?user_code=OK-1'),
      ]);

      // Wrong nonce or unsafe scheme must never trigger onUrl.
      urls.clear();
      filter.process(
        '\x1b]${acpSignInBrowserOscPrefix}wrongnonce000000;https://evil.example/x\x07'
        '\x1b]$acpSignInBrowserOscPrefix$nonce;javascript:alert(1)\x1b\\',
        onUrl: urls.add,
      );
      expect(urls, isEmpty);
    });

    testWidgets(
      'intercepted browser-open OSC auto-opens on device via browserSession',
      (tester) async {
        const nonce = '0123456789abcdef0123456789abcdef';
        final launched = <Uri>[];
        final browserSession = AcpAuthBrowserSession(
          urlLauncher: (uri, {required mode}) async {
            launched.add(uri);
            return true;
          },
          platform: TargetPlatform.iOS,
        );
        final process = _FakeSignInProcess();
        await tester.pumpWidget(
          MaterialApp(
            home: AcpSignInTerminalScreen(
              launch: _launch,
              browserNonce: nonce,
              createBrowserSession: () => browserSession,
              start: ({required columns, required rows}) async => process,
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        process.emit(
          '\x1b]$acpSignInBrowserOscPrefix$nonce;'
          'https://accounts.x.ai/oauth2/device?user_code=AUTO-1\x07',
        );
        await tester.pump();
        await tester.pump();

        expect(launched, [
          Uri.parse('https://accounts.x.ai/oauth2/device?user_code=AUTO-1'),
        ]);
        expect(
          find.text('https://accounts.x.ai/oauth2/device?user_code=AUTO-1'),
          findsOneWidget,
        );
        process.exit.complete(0);
        await tester.pump();
      },
    );

    testWidgets(
      'revoked share ignores sign-in browser frames before the next frame',
      (tester) async {
        const nonce = '0123456789abcdef0123456789abcdef';
        var revoked = false;
        final launched = <Uri>[];
        final browser = AcpAuthBrowserSession(
          urlLauncher: (uri, {required mode}) async {
            launched.add(uri);
            return true;
          },
        );
        final process = _FakeSignInProcess();
        await tester.pumpWidget(
          MaterialApp(
            home: AcpSignInTerminalScreen(
              launch: _launch,
              browserNonce: nonce,
              createBrowserSession: () => browser,
              cancelled: () => revoked,
              start: ({required columns, required rows}) async => process,
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        revoked = true;
        process.emit(
          '\x1b]$acpSignInBrowserOscPrefix$nonce;https://example.org/login\x07',
        );
        await tester.pump();
        expect(launched, isEmpty);
        expect(find.text('https://example.org/login'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Run again closes the previous browser session and uses a fresh one',
      (tester) async {
        const nonce = '0123456789abcdef0123456789abcdef';
        final processes = <_FakeSignInProcess>[];
        final sessions = <AcpAuthBrowserSession>[];
        final launchedBySession = <List<Uri>>[];

        await tester.pumpWidget(
          MaterialApp(
            home: AcpSignInTerminalScreen(
              launch: _launch,
              browserNonce: nonce,
              createBrowserSession: () {
                final launched = <Uri>[];
                launchedBySession.add(launched);
                final session = AcpAuthBrowserSession(
                  urlLauncher: (uri, {required mode}) async {
                    launched.add(uri);
                    return true;
                  },
                  platform: TargetPlatform.iOS,
                );
                sessions.add(session);
                return session;
              },
              start: ({required columns, required rows}) async {
                final process = _FakeSignInProcess();
                processes.add(process);
                return process;
              },
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(processes, hasLength(1));
        expect(sessions, hasLength(1));
        processes.first.emit(
          '\x1b]$acpSignInBrowserOscPrefix$nonce;'
          'https://accounts.x.ai/oauth2/device?user_code=TRY-1\x07',
        );
        await tester.pump();
        await tester.pump();
        expect(launchedBySession.first, [
          Uri.parse('https://accounts.x.ai/oauth2/device?user_code=TRY-1'),
        ]);

        // Simulate the 10-minute safety timer permanently closing session 1
        // before attempt 1 fails and the user taps Run again.
        await sessions.first.close();
        expect(sessions.first.isClosed, isTrue);
        processes.first.exit.complete(1);
        await tester.pump();

        await tester.tap(find.widgetWithText(TextButton, 'Run again'));
        await tester.pump();
        await tester.pump();

        expect(processes, hasLength(2));
        expect(sessions, hasLength(2));
        expect(sessions[1].isClosed, isFalse);

        const retryUrl = 'https://accounts.x.ai/oauth2/device?user_code=TRY-2';
        processes[1].emit(
          '\x1b]$acpSignInBrowserOscPrefix$nonce;$retryUrl\x07',
        );
        await tester.pump();
        await tester.pump();
        expect(launchedBySession[1], [Uri.parse(retryUrl)]);

        // Manual Open button also uses the fresh session.
        await tester.tap(find.widgetWithText(TextButton, 'Open'));
        await tester.pump();
        await tester.pump();
        expect(launchedBySession[1], [
          Uri.parse(retryUrl),
          Uri.parse(retryUrl),
        ]);

        // Retrying while the prior session is still open closes it first.
        processes[1].exit.complete(1);
        await tester.pump();
        await tester.tap(find.widgetWithText(TextButton, 'Run again'));
        await tester.pump();
        await tester.pump();

        expect(sessions[1].isClosed, isTrue);
        expect(sessions, hasLength(3));
        expect(sessions[2].isClosed, isFalse);

        processes[2].exit.complete(0);
        await tester.pump();
        expect(sessions[2].isClosed, isTrue);
      },
    );

    testWidgets(
      'uses normal mobile terminal IME, selection, zoom, and dynamic password detection',
      (tester) async {
        final process = _FakeSignInProcess();
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.iOS),
            home: AcpSignInTerminalScreen(
              launch: _launch,
              terminalTheme: TerminalThemes.dracula,
              fontFamily: 'JetBrains Mono',
              fontSize: 16,
              start: ({required columns, required rows}) async => process,
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        var imeHandler = tester.widget<TerminalTextInputHandler>(
          find.byType(TerminalTextInputHandler),
        );
        expect(imeHandler.sensitiveInput, isFalse);
        expect(imeHandler.resolveTextBeforeCursor, isNotNull);
        expect(imeHandler.controller, isNotNull);
        expect(imeHandler.tapToShowKeyboard, isTrue);

        final view = tester.widget<MonkeyTerminalView>(
          find.byType(MonkeyTerminalView),
        );
        expect(view.useSystemSelection, isTrue);
        expect(view.suppressLongPressDragSelection, isTrue);
        expect(view.textStyle.fontSize, 16);
        expect(find.byType(TerminalPinchZoomGestureHandler), findsOneWidget);
        expect(findTooltip('Show keyboard'), findsOneWidget);

        // Password prompts dynamically enable sensitiveInput, stay latched
        // across echoed masking characters, and clear on Enter.
        process.emit('Password: ');
        await tester.pump();
        await tester.pump();
        imeHandler = tester.widget<TerminalTextInputHandler>(
          find.byType(TerminalTextInputHandler),
        );
        expect(imeHandler.sensitiveInput, isTrue);

        process.emit('*');
        await tester.pump();
        await tester.pump();
        imeHandler = tester.widget<TerminalTextInputHandler>(
          find.byType(TerminalTextInputHandler),
        );
        expect(imeHandler.sensitiveInput, isTrue);

        process.emit('**');
        await tester.pump();
        await tester.pump();
        imeHandler = tester.widget<TerminalTextInputHandler>(
          find.byType(TerminalTextInputHandler),
        );
        expect(imeHandler.sensitiveInput, isTrue);

        imeHandler.terminal.onOutput?.call('\r');
        await tester.pump();
        await tester.pump();
        imeHandler = tester.widget<TerminalTextInputHandler>(
          find.byType(TerminalTextInputHandler),
        );
        expect(imeHandler.sensitiveInput, isFalse);

        // Moving to a new line or overwriting the same line in-place clears a
        // latched sensitive prompt.
        process.emit('\r\nPassphrase: ');
        await tester.pump();
        await tester.pump();
        expect(
          tester
              .widget<TerminalTextInputHandler>(
                find.byType(TerminalTextInputHandler),
              )
              .sensitiveInput,
          isTrue,
        );
        process.emit('\r\x1b[KEmail: ');
        await tester.pump();
        await tester.pump();
        expect(
          tester
              .widget<TerminalTextInputHandler>(
                find.byType(TerminalTextInputHandler),
              )
              .sensitiveInput,
          isFalse,
        );
      },
    );

    testWidgets(
      'the keyboard button follows a floating keyboard that the system closes',
      (tester) async {
        final process = _FakeSignInProcess();
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.iOS),
            home: AcpSignInTerminalScreen(
              launch: _launch,
              start: ({required columns, required rows}) async => process,
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.tap(findTooltip('Show keyboard'));
        await tester.pump();
        await tester.pump();
        expect(findTooltip('Hide keyboard'), findsOneWidget);

        (tester.state(find.byType(TerminalTextInputHandler)) as TextInputClient)
            .connectionClosed();
        expect(tester.binding.hasScheduledFrame, isTrue);
        await tester.pump();
        await tester.pump();

        expect(findTooltip('Show keyboard'), findsOneWidget);
      },
    );

    testWidgets(
      'revoked share stops delayed sign-in snippet input while still mounted',
      (tester) async {
        var revoked = false;
        final process = _FakeSignInProcess();
        const snippet = KeyboardToolbarSnippet(
          id: 1,
          name: 'Login',
          command: 'first{delay:500}second{key:enter}',
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.iOS),
            home: AcpSignInTerminalScreen(
              launch: _launch,
              snippets: const [snippet],
              snippetKeyTokensReady: true,
              cancelled: () => revoked,
              start: ({required columns, required rows}) async => process,
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        final toolbar = tester.widget<KeyboardToolbar>(
          find.byType(KeyboardToolbar),
        );
        unawaited(
          Future<void>.sync(() => toolbar.onSnippetPasteRequested!(snippet)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        String writes() =>
            utf8.decode(process.written.expand((chunk) => chunk).toList());
        expect(writes(), 'first');
        revoked = true;
        await tester.pump(const Duration(seconds: 1));
        expect(writes(), 'first');
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'expands snippet variables and executes key-sequence tokens from keyboard toolbar',
      (tester) async {
        final process = _FakeSignInProcess();
        const snippet = KeyboardToolbarSnippet(
          id: 1,
          name: 'Login code',
          command: '{{code}}{key:enter}',
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.iOS),
            home: AcpSignInTerminalScreen(
              launch: _launch,
              snippets: const [snippet],
              snippetKeyTokensReady: true,
              start: ({required columns, required rows}) async => process,
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        final toolbar = tester.widget<KeyboardToolbar>(
          find.byType(KeyboardToolbar),
        );
        unawaited(
          Future<void>.sync(() => toolbar.onSnippetPasteRequested!(snippet)),
        );
        await tester.pumpAndSettle();

        expect(find.text('Variables for "Login code"'), findsOneWidget);
        await tester.enterText(find.byType(TextFormField), '482910');
        await tester.tap(find.widgetWithText(FilledButton, 'Insert'));
        await tester.pumpAndSettle();

        final sent = utf8.decode(process.written.expand((b) => b).toList());
        expect(sent, '482910\r');
      },
    );

    testWidgets(
      'keeps cached snippet key tokens literal until keyTokensReady is verified',
      (tester) async {
        final process = _FakeSignInProcess();
        const legacySnippet = KeyboardToolbarSnippet(
          id: 1,
          name: 'Mongo index',
          command: 'db.c.createIndex({key:esc})',
        );
        final loaderCompleter =
            Completer<
              ({
                List<KeyboardToolbarSnippet> snippets,
                List<KeyboardToolbarSnippetFolder> folders,
                bool keyTokensReady,
              })
            >();
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.iOS),
            home: AcpSignInTerminalScreen(
              launch: _launch,
              snippets: const [legacySnippet],
              onLoadSnippets: () => loaderCompleter.future,
              start: ({required columns, required rows}) async => process,
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Selecting a cached snippet before readiness loads must paste the
        // literal text rather than sending ESC (\x1b).
        final toolbar = tester.widget<KeyboardToolbar>(
          find.byType(KeyboardToolbar),
        );
        unawaited(
          Future<void>.sync(
            () => toolbar.onSnippetPasteRequested!(legacySnippet),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          utf8.decode(process.written.expand((b) => b).toList()),
          'db.c.createIndex({key:esc})',
        );

        // Even if the lazy load fails, literal fallback remains preserved.
        process.written.clear();
        loaderCompleter.completeError(StateError('db read failed'));
        await tester.pumpAndSettle();
        unawaited(
          Future<void>.sync(
            () => toolbar.onSnippetPasteRequested!(legacySnippet),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          utf8.decode(process.written.expand((b) => b).toList()),
          'db.c.createIndex({key:esc})',
        );
      },
    );

    testWidgets(
      'runAcpTerminalSignIn checks SnippetRepository.keyTokensReady for cached snippets',
      (tester) async {
        registerFallbackValue(const SSHPtyConfig());
        registerFallbackValue(Uint8List(0));
        final snippetRepo = MockSnippetRepository();
        var keyTokensReady = false;
        final pendingRefresh = Completer<List<Snippet>>();
        addTearDown(() {
          if (!pendingRefresh.isCompleted) {
            pendingRefresh.complete(const <Snippet>[]);
          }
        });
        when(snippetRepo.keyTokensReady)
            .thenAnswer((_) async => keyTokensReady);
        when(snippetRepo.getAll).thenAnswer((_) => pendingRefresh.future);
        when(snippetRepo.getAllFolders)
            .thenAnswer((_) async => const <SnippetFolder>[]);
        const cachedSnippet = KeyboardToolbarSnippet(
          id: 1,
          name: 'Legacy literal',
          command: '{key:esc}',
        );

        final written = <List<int>>[];
        final session = MockSshSession();
        when(() => session.remoteIsWindows).thenReturn(false);
        when(() => session.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          _,
        ) async {
          final channel = MockSSHSession();
          final stdout = StreamController<Uint8List>.broadcast();
          final stderr = StreamController<Uint8List>.broadcast();
          final done = Completer<void>();
          addTearDown(() async {
            await stdout.close();
            await stderr.close();
          });
          when(() => channel.stdout).thenAnswer((_) => stdout.stream);
          when(() => channel.stderr).thenAnswer((_) => stderr.stream);
          when(() => channel.done).thenAnswer((_) => done.future);
          when(() => channel.exitCode).thenReturn(null);
          when(() => channel.resizeTerminal(any(), any())).thenReturn(null);
          when(() => channel.write(any())).thenAnswer((invocation) {
            written.add(
              List<int>.from(invocation.positionalArguments.first as Uint8List),
            );
          });
          when(channel.close).thenAnswer((_) {
            if (!done.isCompleted) done.complete();
          });
          return channel;
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepo),
            ],
            child: MaterialApp(
              theme: ThemeData(platform: TargetPlatform.iOS),
              home: Consumer(
                builder: (context, ref, _) {
                  ref.watch(snippetRepositoryProvider);
                  return Scaffold(
                    body: ElevatedButton(
                      onPressed: () {
                        unawaited(
                          runAcpTerminalSignIn(
                            context,
                            ref,
                            _launch,
                            session: session,
                            snippets: const [cachedSnippet],
                          ),
                        );
                      },
                      child: const Text('open'),
                    ),
                  );
                },
              ),
            ),
          ),
        );

        // Migration has not run yet, so keyTokensReady() is false even while
        // the lazy refresh is still pending.
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        final toolbar = tester.widget<KeyboardToolbar>(
          find.byType(KeyboardToolbar),
        );
        unawaited(
          Future<void>.sync(
            () => toolbar.onSnippetPasteRequested!(cachedSnippet),
          ),
        );
        await tester.pumpAndSettle();

        expect(utf8.decode(written.expand((b) => b).toList()), '{key:esc}');

        await tester.tap(findTooltip('Cancel sign-in'));
        await tester.pumpAndSettle();

        // Once migration is complete, cached snippets parse key tokens before
        // the background snippet refresh finishes.
        keyTokensReady = true;
        written.clear();
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        final migratedToolbar = tester.widget<KeyboardToolbar>(
          find.byType(KeyboardToolbar),
        );
        unawaited(
          Future<void>.sync(
            () => migratedToolbar.onSnippetPasteRequested!(cachedSnippet),
          ),
        );
        await tester.pumpAndSettle();

        expect(utf8.decode(written.expand((b) => b).toList()), '\x1b');
      },
    );

    testWidgets(
      'forwards mobile touch taps to mouse-tracking TUIs and OSC 133 prompts',
      (tester) async {
        final process = _FakeSignInProcess();
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.iOS),
            home: AcpSignInTerminalScreen(
              launch: _launch,
              start: ({required columns, required rows}) async => process,
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Enable SGR mouse tracking and verify a touch tap is forwarded.
        process.emit('\x1b[?1000h\x1b[?1006h');
        await tester.pump();
        await tester.pump();

        final terminalFinder = find.byType(MonkeyTerminalView);
        final tapPoint =
            tester.getTopLeft(terminalFinder) + const Offset(200, 120);
        await tester.tapAt(tapPoint);
        await tester.pump(const Duration(milliseconds: 400));

        final mouseSent = utf8.decode(
          process.written.expand((b) => b).toList(),
        );
        expect(mouseSent, contains('\x1b[<0;'));
        expect(mouseSent, contains('M'));
        expect(mouseSent, contains('m'));

        // Turn mouse tracking off and emit an OSC 133 clickable prompt; tapping
        // earlier on the prompt line sends cursor-left moves.
        process.written.clear();
        process.emit(
          '\x1b[?1000l\x1b[?1006l\x1b[2J\x1b[H'
          '\x1b]133;A;cl=line\x07\$ \x1b]133;B\x07abcdef',
        );
        await tester.pump();
        await tester.pump();

        final viewState = tester.state<MonkeyTerminalViewState>(terminalFinder);
        final render = viewState.renderTerminal;
        final cursorRow = viewState.widget.terminal.buffer.absoluteCursorY;
        final targetCell = render.localToGlobal(
          render.getOffset(CellOffset(2, cursorRow)) +
              render.cellSize.center(Offset.zero),
        );
        await tester.tapAt(targetCell);
        await tester.pump();

        final promptSent = utf8.decode(
          process.written.expand((b) => b).toList(),
        );
        expect(promptSent, '\x1b[D' * 6);
      },
    );

    testWidgets('tapping Done closes the process and resolves to true', (
      tester,
    ) async {
      final session = await _open(tester);
      expect(session.result(), isNull);

      await tester.tap(find.widgetWithText(TextButton, 'Done'));
      await tester.pumpAndSettle();

      expect(session.processes.single.closed, isTrue);
      expect(session.result(), isTrue);
    });

    testWidgets(
      'paints the terminal background all the way behind the keyboard',
      (tester) async {
        tester.view
          ..physicalSize = const Size(390, 844)
          ..devicePixelRatio = 1.0
          ..viewInsets = const FakeViewPadding(bottom: 300);
        addTearDown(() {
          tester.view
            ..resetPhysicalSize()
            ..resetDevicePixelRatio()
            ..resetViewInsets();
        });

        final process = _FakeSignInProcess();
        const scaffoldBg = Color(0xFFF8F9FC);
        const surfaceHigh = Color(0xFFEEF0F6);
        final lightTheme = ThemeData(
          platform: TargetPlatform.iOS,
          scaffoldBackgroundColor: scaffoldBg,
          colorScheme: const ColorScheme.light(
            surfaceContainerHigh: surfaceHigh,
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: lightTheme,
            home: AcpSignInTerminalScreen(
              launch: _launch,
              terminalTheme: TerminalThemes.dracula,
              start: ({required columns, required rows}) async => process,
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        final scaffoldFinder = find.byType(Scaffold);
        final scaffold = tester.widget<Scaffold>(scaffoldFinder);
        expect(scaffold.backgroundColor, TerminalThemes.dracula.background);
        expect(tester.getRect(scaffoldFinder).bottom, 844);

        final scaffoldMaterial = tester.widget<Material>(
          find
              .descendant(of: scaffoldFinder, matching: find.byType(Material))
              .first,
        );
        expect(scaffoldMaterial.color, TerminalThemes.dracula.background);
        expect(
          tester
              .getRect(
                find
                    .descendant(
                      of: scaffoldFinder,
                      matching: find.byType(Material),
                    )
                    .first,
              )
              .bottom,
          844,
        );

        // The description keeps its scaffold surface for readable contrast.
        final descriptionBox = tester.widget<ColoredBox>(
          find
              .ancestor(
                of: find.text('Follow the prompts to finish signing in.'),
                matching: find.byType(ColoredBox),
              )
              .first,
        );
        expect(descriptionBox.color, scaffoldBg);
      },
    );
  });
}
