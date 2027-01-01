// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:ui' show PointerDeviceKind, SemanticsAction, Tristate;

import 'package:flutter/gestures.dart'
    show kLongPressTimeout, kSecondaryMouseButton;
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/acp_attachment_service.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/presentation/controllers/acp_composer_controller.dart';
import 'package:monkeyssh/presentation/controllers/system_keyboard_visibility_controller.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_floating_surface.dart';
import 'package:monkeyssh/presentation/widgets/terminal_menu_style.dart';
import 'package:xterm/xterm.dart';

import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';

class _FakeConnector extends Fake implements AcpBridgeConnector {}

class _FakeRecent extends Fake implements AcpRecentSessionsService {}

class _UploadStub implements AcpAttachmentUploader {
  _UploadStub({this.gate, this.started});

  final Completer<void>? gate;
  final Completer<void>? started;

  @override
  Future<AcpUploadedAttachment> upload({
    required String originalName,
    required String mimeType,
    required Stream<List<int>> stream,
    required int? totalBytes,
    required int maxBytes,
    required int attachmentIndex,
    required int attachmentCount,
    required AcpAttachmentCancellationToken cancellationToken,
    void Function(AcpAttachmentUploadProgress progress)? onProgress,
  }) async {
    await stream.drain<void>();
    if (started case final completer? when !completer.isCompleted) {
      completer.complete();
    }
    if (gate case final blocker?) {
      await blocker.future;
    }
    return AcpUploadedAttachment(
      remotePath: '/uploads/$originalName',
      displayName: originalName,
      sizeBytes: totalBytes ?? 0,
      mimeType: mimeType,
    );
  }
}

class _RecordingManager extends AcpSessionManager {
  _RecordingManager()
    : super(
        connector: _FakeConnector(),
        recentSessions: _FakeRecent(),
        isProUnlocked: () => true,
      );

  int promptCount = 0;
  int cancelCount = 0;
  List<AcpContentBlock>? lastPrompt;

  @override
  Future<AcpPromptResult> prompt(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) async {
    promptCount++;
    lastPrompt = List<AcpContentBlock>.of(content);
    return const AcpPromptResult(stopReason: AcpStopReason.endTurn);
  }

  @override
  Future<void> cancelPrompt(AcpSessionKey key) async {
    cancelCount++;
  }
}

AcpSessionKey _key() => AcpSessionKey.of(
  hostId: 1,
  providerId: 'copilot',
  bridgeId: 'bridge',
  acpSessionId: 'session',
);

AcpSessionState _session({
  AcpSessionKey? key,
  AcpPromptStatus promptStatus = AcpPromptStatus.idle,
  int activeTurnToken = 0,
  List<AcpAvailableCommand> commands = const <AcpAvailableCommand>[],
  AcpPromptCapabilities promptCapabilities = const AcpPromptCapabilities(),
  bool supportsSteering = false,
}) {
  final now = DateTime(2026);
  return AcpSessionState(
    key: key ?? _key(),
    providerLabel: 'Copilot',
    cwd: '/home',
    status: AcpConnectionStatus.ready,
    createdAt: now,
    lastActivityAt: now,
    promptStatus: promptStatus,
    activeTurnToken: activeTurnToken,
    availableCommands: commands,
    initialization: AcpInitializeResult(
      protocolVersion: 1,
      agentCapabilities: AcpAgentCapabilities(prompt: promptCapabilities),
      meta: supportsSteering ? const {'steering': true} : const {},
    ),
  );
}

Future<void> _pump(
  WidgetTester tester,
  AcpComposerController controller, {
  AcpComposerAttachmentActions actions = const AcpComposerAttachmentActions(),
  ThemeData? theme,
  Size size = const Size(400, 800),
  FakeViewPadding? padding,
  FakeViewPadding? viewInsets,
  TextScaler? textScaler,
  Widget? controls,
  AcpComposerFocusController? focusController,
  bool enterSends = false,
  void Function(
    AcpSessionKey key,
    String localMessageId, {
    int? expectedTurnToken,
  })?
  onSteerQueuedPrompt,
  void Function(AcpSessionKey key, String localMessageId)?
  onSteerFallbackToQueue,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  if (padding != null) {
    tester.view.padding = padding;
    addTearDown(tester.view.resetPadding);
  }
  if (viewInsets != null) {
    tester.view.viewInsets = viewInsets;
    addTearDown(tester.view.resetViewInsets);
  }
  await tester.pumpWidget(
    MaterialApp(
      theme: theme ?? ThemeData.dark(useMaterial3: true),
      builder: textScaler == null
          ? null
          : (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: textScaler),
              child: child!,
            ),
      home: Scaffold(
        body: Column(
          children: [
            const Expanded(child: SizedBox.expand()),
            AcpComposer(
              controller: controller,
              attachmentActions: actions,
              focusController: focusController,
              controls: controls,
              enterSends: enterSends,
              onSteerQueuedPrompt: onSteerQueuedPrompt,
              onSteerFallbackToQueue: onSteerFallbackToQueue,
            ),
          ],
        ),
      ),
    ),
  );
}

AcpComposerController _makeController(
  _RecordingManager manager, {
  AcpSessionState? session,
  AcpAttachmentPreparationService preparationService =
      const AcpAttachmentPreparationService(),
}) => AcpComposerController(
  manager: manager,
  sessionKey: _key(),
  preparationService: preparationService,
  initialSession: session ?? _session(),
);

/// Registers tests from acp_composer_test.dart.
void registerWidgetAcpComposerTests() {
  group('acp_composer', () {
    test('share admission honors only an existing upload approval and waits for Send', () async {
      final manager = _RecordingManager();
      addTearDown(manager.dispose);
      final uploaded = Completer<void>();
      var reads = 0;
      final composer = AcpComposerController(
        manager: manager,
        sessionKey: _key(),
        initialSession: _session(
          promptCapabilities: const AcpPromptCapabilities(image: true),
        ),
        uploaderBuilder: () => _UploadStub(started: uploaded),
      )..setText('Before');
      addTearDown(composer.dispose);
      final video = AcpAttachmentCandidate.localFile(
        name: 'prior.webm',
        mimeType: 'video/webm',
        sizeBytes: 3,
        openRead: () {
          reads++;
          return Stream.value([1, 2, 3]);
        },
      );
      expect(composer.addAttachment(video), isTrue);
      expect(composer.appendShare('after', null), isFalse);
      composer.enableRemoteUploadFallback();
      final incoming = AcpMemoryAttachmentCandidate(
        name: 'incoming.webm',
        mimeType: 'video/webm',
        bytes: Uint8List(4),
      );
      expect(composer.appendShare('', incoming), isFalse);
      expect(composer.appendShare('after', null), isTrue);
      expect(
        composer.appendShare(
          '',
          AcpMemoryAttachmentCandidate(
            name: 'image.png',
            mimeType: 'image/png',
            bytes: Uint8List(8),
          ),
        ),
        isTrue,
      );
      expect(
        composer.attachments.first.fallback,
        AcpAttachmentFallback.remoteUpload,
      );
      expect(composer.attachments.last.fallback, AcpAttachmentFallback.reject);
      expect(reads, 0);
      expect(uploaded.isCompleted, isFalse);
      expect(manager.promptCount, 0);
      expect(await composer.send(), isTrue);
      expect(uploaded.isCompleted, isTrue);
      expect(manager.promptCount, 1);
      expect(
        manager.lastPrompt!.whereType<AcpResourceLinkContent>(),
        hasLength(1),
      );
      expect(manager.lastPrompt!.last, isA<AcpImageContent>());
    });

    testWidgets('send is disabled empty and enabled after typing', (
      tester,
    ) async {
      final manager = _RecordingManager();
      final controller = _makeController(manager);
      addTearDown(controller.dispose);
      await _pump(tester, controller);

      expect(controller.canSend, isFalse);
      await tester.enterText(find.byType(TextField), 'hi');
      await tester.pump();
      expect(controller.canSend, isTrue);

      await tester.tap(find.bySemanticsLabel('Send'));
      await tester.pumpAndSettle();
      expect(manager.promptCount, 1);
    });

    InlineSpan draftSpan(WidgetTester tester) => tester
        .state<EditableTextState>(find.byType(EditableText))
        .renderEditable
        .text!;

    TextStyle? styleOf(InlineSpan span, String word) {
      final start = span.toPlainText().indexOf(word);
      expect(start, isNonNegative, reason: word);
      return span.getSpanForPosition(TextPosition(offset: start))?.style;
    }

    testWidgets(
      'Markdown hints leave the prompt editable and send its source',
      (tester) async {
        final manager = _RecordingManager();
        final controller = _makeController(manager);
        addTearDown(controller.dispose);
        await _pump(tester, controller);
        const source =
            '## Review\n🙂 **bold** _italic_ ~~retired~~ `code` [docs](a.md)';
        await tester.enterText(find.byType(TextField), source);
        await tester.pump();
        final span = draftSpan(tester);
        expect(span.toPlainText(), source);
        expect(styleOf(span, 'Review')?.fontWeight, FontWeight.bold);
        expect(styleOf(span, 'bold')?.fontWeight, FontWeight.bold);
        expect(styleOf(span, 'italic')?.fontStyle, FontStyle.italic);
        expect(
          styleOf(span, 'retired')?.decoration,
          TextDecoration.lineThrough,
        );
        expect(
          styleOf(span, 'code')?.fontFamily,
          FluttyTheme.monoStyle.fontFamily,
        );
        expect(
          styleOf(span, 'docs')?.color,
          Theme.of(tester.element(find.byType(TextField))).colorScheme.primary,
        );

        final field = tester
            .widget<TextField>(find.byType(TextField))
            .controller!;
        final start = source.indexOf('bold');
        field.selection = TextSelection(
          baseOffset: start,
          extentOffset: start + 4,
        );
        await tester.pump();
        expect(field.selection.textInside(field.text), 'bold');
        expect(controller.text, source);
        await tester.tap(find.bySemanticsLabel('Send'));
        await tester.pumpAndSettle();
        expect((manager.lastPrompt!.single as AcpTextContent).text, source);
      },
    );

    testWidgets('Markdown keeps composing text underlined while editing', (
      tester,
    ) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      await _pump(tester, controller);
      await tester.enterText(find.byType(TextField), '**typing');
      await tester.pump();
      expect(
        styleOf(draftSpan(tester), 'typing')?.fontWeight,
        isNot(FontWeight.bold),
      );
      const value = TextEditingValue(
        text: '**typing**',
        selection: TextSelection.collapsed(offset: 8),
        composing: TextRange(start: 5, end: 8),
      );
      tester.testTextInput.updateEditingValue(value);
      await tester.pump();
      final span = draftSpan(tester);
      expect(span.toPlainText(), value.text);
      expect(styleOf(span, 'typ')?.fontWeight, FontWeight.bold);
      expect(styleOf(span, 'typ')?.decoration, isNot(TextDecoration.underline));
      expect(styleOf(span, 'ing')?.decoration, TextDecoration.underline);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.value,
        value,
      );
      tester.testTextInput.updateEditingValue(
        value.copyWith(composing: TextRange.empty),
      );
      await tester.pump();
      expect(
        styleOf(draftSpan(tester), 'ing')?.decoration,
        isNot(TextDecoration.underline),
      );
    });

    testWidgets(
      'Markdown ignores escapes, identifiers, code and shell commands',
      (tester) async {
        final controller = _makeController(_RecordingManager())
          ..setShellCommandHandler((_, {required sendToAgent}) => true);
        addTearDown(controller.dispose);
        await _pump(tester, controller);
        const source =
            r'\*literal\* foo_bar_baz `**raw**`'
            '\n'
            '```dart\n**fenced**\n````\n__strong__';
        await tester.enterText(find.byType(TextField), source);
        await tester.pump();
        final span = draftSpan(tester);
        expect(span.toPlainText(), source);
        expect(styleOf(span, 'literal')?.fontStyle, isNot(FontStyle.italic));
        expect(styleOf(span, 'bar')?.fontStyle, isNot(FontStyle.italic));
        for (final word in ['raw', 'fenced']) {
          expect(styleOf(span, word)?.fontWeight, isNot(FontWeight.bold));
          expect(
            styleOf(span, word)?.fontFamily,
            FluttyTheme.monoStyle.fontFamily,
          );
        }
        expect(styleOf(span, 'strong')?.fontWeight, FontWeight.bold);
        controller.setText('!echo **literal**');
        await tester.pump();
        expect(controller.isShellCommandMode, isTrue);
        expect(
          styleOf(draftSpan(tester), 'literal')?.fontWeight,
          isNot(FontWeight.bold),
        );
      },
    );

    testWidgets(
      'Markdown preserves blank lines, nested styles and very long drafts',
      (tester) async {
        const draft = '\n\n***nested***\r\n\n` &amp; `\n';
        final controller = _makeController(_RecordingManager())..setText(draft);
        addTearDown(controller.dispose);
        await _pump(tester, controller);
        final span = draftSpan(tester);
        expect(span.toPlainText(), draft);
        expect(styleOf(span, 'nested')?.fontStyle, FontStyle.italic);
        expect(styleOf(span, 'nested')?.fontWeight, FontWeight.bold);

        final long = '**huge** ${'word ' * 2000}';
        controller.setText(long);
        await tester.pump();
        expect(draftSpan(tester).toPlainText(), long);
        expect(
          styleOf(draftSpan(tester), 'huge')?.fontWeight,
          isNot(FontWeight.bold),
        );
      },
    );

    for (final oversizedImage in [false, true]) {
      testWidgets(
        '${oversizedImage ? 'oversized image' : 'unsupported arbitrary file'} '
        'immediately offers private upload',
        (tester) async {
          final manager = _RecordingManager();
          final controller =
              _makeController(
                manager,
                session: _session().copyWith(
                  initialization: const AcpInitializeResult(
                    protocolVersion: 1,
                    agentCapabilities: AcpAgentCapabilities(
                      prompt: AcpPromptCapabilities(image: true),
                    ),
                  ),
                ),
                preparationService: const AcpAttachmentPreparationService(
                  limits: AcpAttachmentLimits(maxImageBytes: 2),
                ),
              )..addAttachment(
                AcpAttachmentCandidate.memory(
                  name: oversizedImage ? 'large.png' : 'notes.bin',
                  bytes: Uint8List.fromList(const [1, 2, 3]),
                  mimeType: oversizedImage
                      ? 'image/png'
                      : 'application/octet-stream',
                ),
              );
          addTearDown(controller.dispose);
          await _pump(tester, controller);

          await tester.tap(find.bySemanticsLabel('Send'));
          await tester.pumpAndSettle();

          expect(
            controller.error?.attachmentFailure,
            oversizedImage
                ? AcpAttachmentFailure.imageSizeLimit
                : AcpAttachmentFailure.unsupportedCapability,
          );
          expect(find.text('Upload to the server?'), findsOneWidget);
          expect(find.widgetWithText(FilledButton, 'Upload'), findsOneWidget);
          expect(manager.promptCount, 0);
        },
      );
    }

    testWidgets('Stop releases the field before the upload closes', (
      tester,
    ) async {
      final started = Completer<void>();
      final gate = Completer<void>();
      final manager = RecordingAcpSessionManager();
      final controller =
          AcpComposerController(
              manager: manager,
              sessionKey: _key(),
              initialSession: _session(),
              uploaderBuilder: () => _UploadStub(gate: gate, started: started),
            )
            ..setText('with a file')
            ..addAttachment(
              AcpAttachmentCandidate.memory(
                name: 'notes.txt',
                bytes: Uint8List.fromList('abc'.codeUnits),
                mimeType: 'text/plain',
              ),
            )
            ..enableRemoteUploadFallback();
      addTearDown(controller.dispose);
      await _pump(tester, controller);
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Send'));
      await tester.pump();
      expect(started.isCompleted, isTrue);
      expect(tester.widget<TextField>(find.byType(TextField)).readOnly, isTrue);
      await tester.tap(findTooltip('Stop active turn'));
      await tester.pump();
      final field = find.byType(TextField);
      expect(tester.widget<TextField>(field).readOnly, isFalse);
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Remove notes.txt'));
      await tester.pumpAndSettle();
      await tester.enterText(field, 'send this');
      await tester.pump();
      await tester.tap(findTooltip('Send'));
      await tester.pump();
      expect(manager.promptCount, 1);
      await tester.enterText(field, 'new draft');
      gate.complete();
      await tester.pumpAndSettle();
      expect(manager.promptCount, 1);
      expect(
        (manager.prompts.single.single as AcpTextContent).text,
        'send this',
      );
      expect(controller.text, 'new draft');
      expect(controller.error, isNull);
    });

    testWidgets('streaming with an empty draft uses one primary Stop control', (
      tester,
    ) async {
      final manager = _RecordingManager();
      final controller = _makeController(
        manager,
        session: _session(promptStatus: AcpPromptStatus.streaming),
      );
      addTearDown(controller.dispose);
      await _pump(tester, controller);

      expect(findTooltip('Stop active turn'), findsOneWidget);
      expect(findTooltip('Queue message'), findsNothing);
      await tester.tap(findTooltip('Stop active turn'));
      await tester.pump();
      expect(manager.cancelCount, 1);
    });

    testWidgets('Cmd/Ctrl+Enter sends from a hardware keyboard', (
      tester,
    ) async {
      final manager = _RecordingManager();
      final controller = _makeController(manager)..setText('ship it');
      addTearDown(controller.dispose);
      await _pump(tester, controller);
      await tester.tap(find.byType(TextField));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();

      expect(manager.promptCount, 1);
    });

    testWidgets('plain Enter leaves sending to Cmd/Ctrl+Enter by default', (
      tester,
    ) async {
      final manager = _RecordingManager();
      final controller = _makeController(manager)..setText('ship it');
      addTearDown(controller.dispose);
      await _pump(tester, controller);
      await tester.tap(find.byType(TextField));

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(manager.promptCount, 0);
    });

    group('with Enter set to send', () {
      testWidgets('plain Enter sends once, even when held', (tester) async {
        final manager = _RecordingManager();
        final controller = _makeController(manager)..setText('ship it');
        addTearDown(controller.dispose);
        await _pump(tester, controller, enterSends: true);
        await tester.tap(find.byType(TextField));

        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        controller.setText('next draft');
        await tester.pump();
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        expect(manager.promptCount, 1);
        expect(controller.text, 'next draft');
      });

      testWidgets('numpad Enter sends', (tester) async {
        final manager = _RecordingManager();
        final controller = _makeController(manager)..setText('ship it');
        addTearDown(controller.dispose);
        await _pump(tester, controller, enterSends: true);
        await tester.tap(find.byType(TextField));

        await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
        await tester.pumpAndSettle();

        expect(manager.promptCount, 1);
      });

      for (final modifier in [
        LogicalKeyboardKey.shiftLeft,
        LogicalKeyboardKey.altLeft,
      ]) {
        testWidgets('${modifier.keyLabel} + Enter adds a line at the caret', (
          tester,
        ) async {
          final manager = _RecordingManager();
          final controller = _makeController(manager)
            ..setText('ship it', caret: 4);
          addTearDown(controller.dispose);
          await _pump(tester, controller, enterSends: true);
          await tester.tap(find.byType(TextField));
          controller.setText('ship it', caret: 4);
          await tester.pump();

          await tester.sendKeyDownEvent(modifier);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.sendKeyUpEvent(modifier);
          await tester.pumpAndSettle();

          expect(manager.promptCount, 0);
          expect(controller.text, 'ship\n it');
          expect(controller.caret, 5);
        });
      }

      testWidgets('Cmd/Ctrl+Enter still sends', (tester) async {
        final manager = _RecordingManager();
        final controller = _makeController(manager)..setText('ship it');
        addTearDown(controller.dispose);
        await _pump(tester, controller, enterSends: true);
        await tester.tap(find.byType(TextField));

        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pumpAndSettle();

        expect(manager.promptCount, 1);
      });

      testWidgets('Enter on an empty draft adds no line', (tester) async {
        final manager = _RecordingManager();
        final controller = _makeController(manager);
        addTearDown(controller.dispose);
        await _pump(tester, controller, enterSends: true);
        await tester.tap(find.byType(TextField));

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        expect(manager.promptCount, 0);
        expect(controller.text, isEmpty);
      });

      testWidgets('Enter accepts the open slash picker instead of sending', (
        tester,
      ) async {
        final manager = _RecordingManager();
        final controller = _makeController(
          manager,
          session: _session(
            commands: const [
              AcpAvailableCommand(name: 'debug', description: 'Debug'),
            ],
          ),
        );
        addTearDown(controller.dispose);
        await _pump(tester, controller, enterSends: true);
        await tester.tap(find.byType(TextField));
        await tester.enterText(find.byType(TextField), '/');
        await tester.pump();

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();

        expect(controller.text, '/debug ');
        expect(manager.promptCount, 0);
      });

      testWidgets('Shift+Enter adds a line past an open slash picker', (
        tester,
      ) async {
        final manager = _RecordingManager();
        final controller = _makeController(
          manager,
          session: _session(
            commands: const [
              AcpAvailableCommand(name: 'debug', description: 'Debug'),
            ],
          ),
        );
        addTearDown(controller.dispose);
        await _pump(tester, controller, enterSends: true);
        await tester.tap(find.byType(TextField));
        await tester.enterText(find.byType(TextField), '/de');
        await tester.pump();
        expect(controller.isSlashActive, isTrue);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pump();

        expect(controller.text, '/de\n');
        expect(manager.promptCount, 0);
      });
    });

    testWidgets(
      'Enter with the on-screen Ctrl armed sends instead of a newline',
      (tester) async {
        final manager = _RecordingManager();
        final controller = _makeController(manager)..setText('ship it');
        addTearDown(controller.dispose);
        var armed = true;
        var consumed = 0;
        final focus = AcpComposerFocusController()
          ..isSendModifierArmed = (() => armed)
          ..consumeSendModifier = () {
            consumed++;
            armed = false;
          };
        await _pump(tester, controller, focusController: focus);
        await tester.tap(find.byType(TextField));

        // The system keyboard's Enter arrives as a newline in the field.
        await tester.enterText(find.byType(TextField), 'ship it\n');
        await tester.pumpAndSettle();
        expect(manager.promptCount, 1);
        expect(consumed, 1);
        expect(find.text('ship it\n'), findsNothing);

        // The toolbar's own Enter key, with Ctrl armed again, sends too; the
        // toolbar consumes its modifier itself.
        controller.setText('and this');
        armed = true;
        focus.sendSpecialKey(TerminalKey.enter);
        await tester.pumpAndSettle();
        expect(manager.promptCount, 2);
        expect(consumed, 1);

        // Without the modifier, Enter is a newline.
        controller.setText('line');
        armed = false;
        focus.sendSpecialKey(TerminalKey.enter);
        await tester.pumpAndSettle();
        expect(manager.promptCount, 2);
        expect(controller.text, 'line\n');
      },
    );

    testWidgets(
      'slash picker appears and touch selection inserts the command',
      (tester) async {
        final controller = _makeController(
          _RecordingManager(),
          session: _session(
            commands: const [
              AcpAvailableCommand(
                name: 'deploy',
                description: 'Deploy the build',
              ),
            ],
          ),
        );
        addTearDown(controller.dispose);
        await _pump(tester, controller);

        final fieldFinder = find.byType(TextField);
        await tester.tap(fieldFinder);
        await tester.showKeyboard(fieldFinder);
        final editableBefore = tester.element(find.byType(EditableText));
        await tester.enterText(fieldFinder, '/');
        await tester.pump();
        expect(tester.element(find.byType(EditableText)), same(editableBefore));
        expect(tester.testTextInput.isVisible, isTrue);
        expect(
          tester
              .widget<EditableText>(find.byType(EditableText))
              .focusNode
              .hasFocus,
          isTrue,
        );

        FocusManager.instance.primaryFocus?.unfocus();
        controller.setText('/dep');
        await tester.pump();
        await tester.pump();
        expect(
          tester
              .widget<EditableText>(find.byType(EditableText))
              .focusNode
              .hasFocus,
          isTrue,
        );
        expect(find.text('/deploy'), findsOneWidget);
        expect(find.text('Deploy the build'), findsOneWidget);

        await tester.tap(find.text('/deploy'));
        await tester.pump();
        expect(controller.text, '/deploy ');
        expect(find.text('Deploy the build'), findsNothing);
      },
    );

    testWidgets('a session update with unchanged text does not reopen the '
        'keyboard over an active slash query', (tester) async {
      const commands = [
        AcpAvailableCommand(name: 'deploy', description: 'Deploy the build'),
      ];
      final controller = _makeController(
        _RecordingManager(),
        session: _session(commands: commands),
      );
      addTearDown(controller.dispose);
      await _pump(tester, controller);

      final fieldFinder = find.byType(TextField);
      await tester.tap(fieldFinder);
      await tester.enterText(fieldFinder, '/dep');
      await tester.pump();
      expect(find.text('Deploy the build'), findsOneWidget);

      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      controller.updateSession(
        _session(commands: commands, promptStatus: AcpPromptStatus.streaming),
      );
      await tester.pump();
      await tester.pump();

      expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .focusNode
            .hasFocus,
        isFalse,
      );
      expect(find.text('Deploy the build'), findsOneWidget);
    });

    testWidgets('a large paste that cannot become a chip stays in the field', (
      tester,
    ) async {
      final controller =
          _makeController(
            _RecordingManager(),
            preparationService: const AcpAttachmentPreparationService(
              limits: AcpAttachmentLimits(maxCount: 1),
            ),
          )..addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'a.txt',
              bytes: Uint8List.fromList('x'.codeUnits),
            ),
          );
      addTearDown(controller.dispose);
      await _pump(tester, controller);
      final pasted = List.generate(24, (index) => 'line $index').join('\n');

      await tester.enterText(find.byType(TextField), pasted);
      await tester.pump();

      expect(controller.attachments, hasLength(1));
      expect(controller.text, pasted);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        pasted,
      );
      expect(controller.error?.kind, AcpComposerErrorKind.attachment);
    });

    testWidgets('uses the proportional body style for prompt input', (
      tester,
    ) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      await _pump(tester, controller);

      final fieldFinder = find.byType(TextField);
      final field = tester.widget<TextField>(fieldFinder);
      final bodyFamily = Theme.of(tester.element(fieldFinder))
          .textTheme
          .bodyMedium
          ?.fontFamily;
      expect(field.style?.fontFamily, bodyFamily);
      expect(field.style?.fontFamily, isNot(FluttyTheme.monoStyle.fontFamily));
    });

    testWidgets('keyboard arrow + enter selects a slash command', (
      tester,
    ) async {
      final controller = _makeController(
        _RecordingManager(),
        session: _session(
          commands: const [
            AcpAvailableCommand(name: 'build', description: 'Build'),
            AcpAvailableCommand(name: 'debug', description: 'Debug'),
          ],
        ),
      );
      addTearDown(controller.dispose);
      await _pump(tester, controller);

      await tester.tap(find.byType(TextField));
      await tester.enterText(find.byType(TextField), '/');
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      expect(controller.text, '/debug ');
    });

    testWidgets('keyboard arrows + tab complete the highlighted command', (
      tester,
    ) async {
      final controller = _makeController(
        _RecordingManager(),
        session: _session(
          commands: const [
            AcpAvailableCommand(name: 'build', description: 'Build'),
            AcpAvailableCommand(name: 'debug', description: 'Debug'),
            AcpAvailableCommand(name: 'deploy', description: 'Deploy'),
          ],
        ),
      );
      addTearDown(controller.dispose);
      await _pump(tester, controller);

      await tester.tap(find.byType(TextField));
      await tester.enterText(find.byType(TextField), '/');
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();

      expect(controller.text, '/debug ');
      expect(controller.isSlashActive, isFalse);
    });

    testWidgets('toolbar arrows, tab and enter drive the slash picker', (
      tester,
    ) async {
      final manager = _RecordingManager();
      final controller = _makeController(
        manager,
        session: _session(
          commands: const [
            AcpAvailableCommand(name: 'build', description: 'Build'),
            AcpAvailableCommand(name: 'debug', description: 'Debug'),
            AcpAvailableCommand(name: 'deploy', description: 'Deploy'),
          ],
        ),
      );
      addTearDown(controller.dispose);
      final focus = AcpComposerFocusController()
        ..isSendModifierArmed = (() => false);
      await _pump(tester, controller, focusController: focus);

      await tester.tap(find.byType(TextField));
      await tester.enterText(find.byType(TextField), '/');
      await tester.pump();

      // Up wraps from the first command to the last, Down moves back.
      focus.sendSpecialKey(TerminalKey.arrowUp);
      await tester.pump();
      focus.sendSpecialKey(TerminalKey.arrowUp);
      await tester.pump();
      focus.sendSpecialKey(TerminalKey.arrowDown);
      await tester.pump();
      expect(controller.text, '/');
      focus.sendSpecialKey(TerminalKey.tab);
      await tester.pump();
      expect(controller.text, '/deploy ');
      expect(controller.isSlashActive, isFalse);

      // Enter accepts too.
      await tester.enterText(find.byType(TextField), '/');
      await tester.pump();
      focus.sendSpecialKey(TerminalKey.arrowDown);
      await tester.pump();
      focus.sendSpecialKey(TerminalKey.enter);
      await tester.pump();
      expect(controller.text, '/debug ');
      expect(manager.promptCount, 0);

      // With the picker closed, Tab is text again.
      focus.sendSpecialKey(TerminalKey.tab);
      await tester.pump();
      expect(controller.text, '/debug \t');
    });

    testWidgets(
      'mid-prompt slash picker completes at the caret without clobbering text',
      (tester) async {
        final controller = _makeController(
          _RecordingManager(),
          session: _session(
            commands: const [
              AcpAvailableCommand(
                name: 'deploy',
                description: 'Deploy the build',
              ),
              AcpAvailableCommand(
                name: 'review',
                description: 'Review changes',
              ),
            ],
          ),
        );
        addTearDown(controller.dispose);
        await _pump(tester, controller);

        final fieldFinder = find.byType(TextField);
        await tester.tap(fieldFinder);
        await tester.enterText(fieldFinder, 'Please /dep');
        await tester.pump();
        expect(find.text('/deploy'), findsOneWidget);

        await tester.tap(find.text('/deploy'));
        await tester.pump();
        expect(controller.text, 'Please /deploy ');
        expect(controller.caret, 'Please /deploy '.length);
        expect(find.text('Deploy the build'), findsNothing);

        // Moving the caret back onto an earlier slash token reopens the picker
        // and replaces only that token.
        tester
            .widget<TextField>(fieldFinder)
            .controller!
            .value = const TextEditingValue(
          text: 'Use /rev then /deploy',
          selection: TextSelection.collapsed(offset: 8),
        );
        await tester.pump();
        expect(find.text('/review'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(controller.text, 'Use /review then /deploy');
        expect(controller.caret, 'Use /review '.length);
      },
    );

    testWidgets(
      'hardware enter yields to active IME composition before accepting slash '
      'autocomplete',
      (tester) async {
        final controller = _makeController(
          _RecordingManager(),
          session: _session(
            commands: const [
              AcpAvailableCommand(
                name: 'deploy',
                description: 'Deploy the build',
              ),
            ],
          ),
        );
        addTearDown(controller.dispose);
        await _pump(tester, controller);

        final fieldFinder = find.byType(TextField);
        await tester.tap(fieldFinder);
        await tester.pump();

        final textController = tester.widget<TextField>(fieldFinder).controller!
          ..value = const TextEditingValue(
            text: 'Use /de',
            selection: TextSelection.collapsed(offset: 7),
            composing: TextRange(start: 4, end: 7),
          );
        await tester.pump();
        expect(controller.isSlashActive, isTrue);

        // Enter while composing must not swallow the key to accept `/deploy`.
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(controller.text, 'Use /de');

        // Once composition commits, hardware Enter accepts the command.
        textController.value = const TextEditingValue(
          text: 'Use /de',
          selection: TextSelection.collapsed(offset: 7),
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(controller.text, 'Use /deploy ');
      },
    );

    testWidgets(
      'toolbar end collapses a backward selection when reopening the slash '
      'picker',
      (tester) async {
        final controller = _makeController(
          _RecordingManager(),
          session: _session(
            commands: const [
              AcpAvailableCommand(
                name: 'deploy',
                description: 'Deploy the build',
              ),
            ],
          ),
        );
        addTearDown(controller.dispose);
        final focus = AcpComposerFocusController();
        await _pump(tester, controller, focusController: focus);

        final fieldFinder = find.byType(TextField);
        await tester.tap(fieldFinder);
        await tester.pump();

        final textController = tester.widget<TextField>(fieldFinder).controller!
          ..value = const TextEditingValue(
            text: 'Use /dep',
            selection: TextSelection(baseOffset: 8, extentOffset: 5),
          );
        await tester.pump();
        expect(controller.isSlashActive, isFalse);
        expect(textController.selection.isCollapsed, isFalse);

        focus.sendSpecialKey(TerminalKey.end);
        await tester.pump();
        expect(
          textController.selection,
          const TextSelection.collapsed(offset: 8),
        );
        expect(controller.isSlashActive, isTrue);
        expect(find.text('/deploy'), findsOneWidget);
      },
    );

    group('side chat during a turn', () {
      late QueuedAcpSessionManager manager;
      late AcpComposerController controller;
      late List<String> questions;

      setUp(() {
        manager = QueuedAcpSessionManager();
        addTearDown(manager.dispose);
        questions = [];
        controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(
            promptStatus: AcpPromptStatus.streaming,
            supportsSteering: true,
          ),
          onSideChat: (question) async {
            questions.add(question);
            return true;
          },
        );
        addTearDown(controller.dispose);
      });

      testWidgets('Enter submits a bare /ask in one press', (tester) async {
        await _pump(tester, controller, enterSends: true);
        await tester.enterText(find.byType(TextField), '/ask');
        await tester.pump();

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();

        expect(questions, ['']);
        expect(manager.promptCount, 0);
      });

      testWidgets('/ask opens without replacing an existing queue entry', (
        tester,
      ) async {
        controller.setText('Next task');
        await controller.send();
        final id = manager.queued.keys.single;
        await _pump(tester, controller);
        expect(controller.beginEditingQueuedPrompt(id), isTrue);
        await tester.enterText(find.byType(TextField), '/ask Why?');
        await tester.pump();

        await tester.tap(findTooltip('Ask in side chat'));
        await tester.pump();

        expect(questions, ['Why?']);
        expect(manager.queued.keys, [id]);
        expect(manager.replacements, isEmpty);
        expect(controller.editingQueuedMessageId, id);
        expect(controller.text, '/ask Why?');
      });

      test(
        'an unavailable side chat never falls back to the main queue',
        () async {
          final composer = AcpComposerController(
            manager: manager,
            sessionKey: _key(),
            initialSession: _session(promptStatus: AcpPromptStatus.streaming),
          )..setText('/ask Why?');
          addTearDown(composer.dispose);

          expect(await composer.send(), isFalse);
          expect(composer.canSteerDraft, isFalse);
          expect(manager.queued, isEmpty);
          expect(composer.text, '/ask Why?');
        },
      );

      testWidgets('/ask leaves staged files for the main chat', (tester) async {
        await _pump(tester, controller);
        final file = AcpAttachmentCandidate.memory(
          name: 'notes.txt',
          bytes: Uint8List.fromList([65]),
          mimeType: 'text/plain',
        );
        controller.addAttachment(file);
        await tester.enterText(find.byType(TextField), '/ask Why?');
        await tester.pump();

        await tester.tap(findTooltip('Ask in side chat'));
        await tester.pump();

        expect(questions, ['Why?']);
        expect(manager.promptCount, 0);
        expect(controller.text, isEmpty);
        expect(controller.attachments.single.candidate, same(file));
      });

      testWidgets('a pasted /ask never joins the main queue', (tester) async {
        await _pump(tester, controller);
        final question = 'Why?\n${'line\n' * kAcpLargePasteThresholdLines}';
        await tester.enterText(find.byType(TextField), '/ask $question');
        await tester.pump();

        expect(controller.canSteerDraft, isFalse);
        expect(findTooltip('Queue message'), findsNothing);
        await tester.tap(findTooltip('Ask in side chat'));
        await tester.pump();

        expect(manager.promptCount, 0);
        expect(questions, [question.trim()]);
      });

      testWidgets('toolbar paste after /ask stays part of the question', (
        tester,
      ) async {
        final focus = AcpComposerFocusController();
        await _pump(tester, controller, focusController: focus);
        await tester.enterText(find.byType(TextField), '/ask ');
        final question = 'x' * kAcpLargePasteThresholdChars;
        focus.pasteText(question);
        await tester.pump();

        await tester.tap(findTooltip('Ask in side chat'));
        await tester.pump();

        expect(questions, [question]);
        expect(manager.promptCount, 0);
      });
    });

    testWidgets('large system paste becomes a removable text chip', (
      tester,
    ) async {
      final manager = _RecordingManager();
      final controller = _makeController(manager);
      addTearDown(controller.dispose);
      await _pump(tester, controller);
      final pasted = List.generate(24, (index) => 'line $index').join('\n');

      await tester.enterText(find.byType(TextField), pasted);
      await tester.pump();

      expect(controller.text, isEmpty);
      expect(controller.attachments, hasLength(1));
      expect(controller.attachments.single.isPastedText, isTrue);
      expect(find.text('Pasted text · 24 lines'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Send'));
      await tester.pumpAndSettle();
      expect(manager.lastPrompt, hasLength(1));
      expect(manager.lastPrompt!.single, isA<AcpTextContent>());
      expect((manager.lastPrompt!.single as AcpTextContent).text, pasted);
    });

    testWidgets('focus controller collapses extended-keyboard large paste', (
      tester,
    ) async {
      final controller = _makeController(_RecordingManager());
      final focusController = AcpComposerFocusController();
      addTearDown(controller.dispose);
      await _pump(tester, controller, focusController: focusController);

      focusController.pasteText('x' * kAcpLargePasteThresholdChars);
      await tester.pump();

      expect(controller.text, isEmpty);
      expect(controller.attachments.single.isPastedText, isTrue);
    });

    testWidgets('focus controller attaches extended-keyboard clipboard image', (
      tester,
    ) async {
      final controller = _makeController(_RecordingManager());
      final focusController = AcpComposerFocusController();
      addTearDown(controller.dispose);
      await _pump(tester, controller, focusController: focusController);

      focusController.pasteImage(Uint8List.fromList(const [137, 80, 78, 71]));
      await tester.pump();

      expect(controller.attachments, hasLength(1));
      expect(controller.attachments.single.isImage, isTrue);
      expect(controller.attachments.single.name, 'Pasted image.png');
    });

    testWidgets('Android keyboard rich image becomes an attachment', (
      tester,
    ) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      await _pump(tester, controller);
      final field = tester.widget<TextField>(find.byType(TextField));

      field.contentInsertionConfiguration!.onContentInserted(
        KeyboardInsertedContent(
          mimeType: 'image/png',
          uri: 'content://keyboard/image',
          data: Uint8List.fromList(const [137, 80, 78, 71]),
        ),
      );
      await tester.pump();

      expect(controller.attachments, hasLength(1));
      expect(controller.attachments.single.isImage, isTrue);
      expect(controller.attachments.single.name, 'Pasted image.png');
    });

    testWidgets('add menu adds an attachment shown in the strip', (
      tester,
    ) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      final actions = AcpComposerAttachmentActions(
        pickFiles: (_) async => [
          AcpAttachmentCandidate.memory(
            name: 'notes.txt',
            bytes: Uint8List.fromList('hello'.codeUnits),
            mimeType: 'text/plain',
          ),
        ],
      );
      await _pump(tester, controller, actions: actions);

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Choose file'));
      await tester.pumpAndSettle();

      expect(controller.attachments, hasLength(1));
      expect(find.text('notes.txt'), findsOneWidget);

      await tester.tap(findTooltip('Remove notes.txt'));
      await tester.pump();
      expect(controller.attachments, isEmpty);
    });

    testWidgets('a failing picker shows an attachment error', (tester) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      final actions = AcpComposerAttachmentActions(
        pickFiles: (_) async => throw PlatformException(code: 'already_active'),
      );
      await _pump(tester, controller, actions: actions);

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Choose file'));
      await tester.pumpAndSettle();

      expect(controller.attachments, isEmpty);
      expect(controller.error?.kind, AcpComposerErrorKind.attachment);
      expect(
        find.text('Could not add the attachment. Try again.'),
        findsOneWidget,
      );
    });

    testWidgets('offers audio files only to audio-capable agents', (
      tester,
    ) async {
      final manager = _RecordingManager();
      final withoutAudio = _makeController(manager);
      addTearDown(withoutAudio.dispose);
      var audioPicks = 0;
      final actions = AcpComposerAttachmentActions(
        pickFiles: (_) async => const [],
        pickAudio: (_) async {
          audioPicks++;
          return [
            AcpAttachmentCandidate.memory(
              name: 'memo.mp3',
              bytes: Uint8List.fromList(const [0x49, 0x44, 0x33, 4]),
            ),
          ];
        },
      );
      await _pump(tester, withoutAudio, actions: actions);
      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      expect(find.text('Choose file'), findsOneWidget);
      expect(find.text('Audio file'), findsNothing);
      await tester.tapAt(const Offset(200, 100));
      await tester.pumpAndSettle();

      final withAudio = _makeController(
        manager,
        session: _session(
          promptCapabilities: const AcpPromptCapabilities(audio: true),
        ),
      );
      addTearDown(withAudio.dispose);
      await _pump(tester, withAudio, actions: actions);
      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Audio file'));
      await tester.pumpAndSettle();

      expect(audioPicks, 1);
      expect(withAudio.attachments.single.isAudio, isTrue);
      expect(find.text('memo.mp3'), findsOneWidget);
      expect(find.byIcon(Icons.audio_file_outlined), findsOneWidget);
    });

    testWidgets('an audio-only picker leaves the add button disabled without '
        'audio support', (tester) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      await _pump(
        tester,
        controller,
        actions: AcpComposerAttachmentActions(pickAudio: (_) async => const []),
      );

      final button = tester.widget<IconButton>(
        find.ancestor(
          of: find.byKey(const ValueKey('acp-add-button-visual')),
          matching: find.byType(IconButton),
        ),
      );
      expect(button.onPressed, isNull);
    });

    testWidgets('oversize audio offers the explicit upload fallback', (
      tester,
    ) async {
      final manager = _RecordingManager();
      final controller = _makeController(
        manager,
        session: _session(
          promptCapabilities: const AcpPromptCapabilities(audio: true),
        ),
        preparationService: const AcpAttachmentPreparationService(
          limits: AcpAttachmentLimits(maxAudioBytes: 4),
        ),
      );
      addTearDown(controller.dispose);
      await _pump(tester, controller);
      controller.addAttachment(
        AcpAttachmentCandidate.memory(
          name: 'long.mp3',
          bytes: Uint8List.fromList(const [0x49, 0x44, 0x33, 4, 0, 0, 0, 0]),
        ),
      );

      expect(await controller.send(), isFalse);
      await tester.pump();

      expect(manager.promptCount, 0);
      expect(
        controller.error?.attachmentFailure,
        AcpAttachmentFailure.audioSizeLimit,
      );
      expect(controller.error?.isUploadRecoverable, isTrue);
      expect(
        find.text('Audio clips can be up to 4 bytes to send inline.'),
        findsOneWidget,
      );
      expect(find.text('Upload'), findsOneWidget);
    });

    testWidgets('error banner surfaces a dismissable message', (tester) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      await _pump(tester, controller);

      controller.addAttachment(
        const AcpAttachmentCandidate.remoteFile(
          name: 'huge.bin',
          remotePath: '/huge.bin',
          sizeBytes: 500 * 1024 * 1024,
        ),
      );
      await tester.pump();
      expect(find.text('That file is too large to attach.'), findsOneWidget);

      await tester.tap(findTooltip('Dismiss error'));
      await tester.pump();
      expect(find.text('That file is too large to attach.'), findsNothing);
    });

    testWidgets('renders in light and dark themes and wide layout', (
      tester,
    ) async {
      for (final theme in [
        ThemeData.light(useMaterial3: true),
        ThemeData.dark(useMaterial3: true),
      ]) {
        final controller = _makeController(_RecordingManager());
        addTearDown(controller.dispose);
        await _pump(
          tester,
          controller,
          theme: theme,
          size: const Size(1200, 800),
        );
        expect(tester.takeException(), isNull);
        expect(find.byType(AcpComposer), findsOneWidget);
      }
    });

    testWidgets('uses compact circles in a shorter composer toolbar', (
      tester,
    ) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      await _pump(
        tester,
        controller,
        actions: AcpComposerAttachmentActions(pickFiles: (_) async => const []),
      );

      expect(
        tester.getSize(find.byKey(const ValueKey('acp-add-button-visual'))),
        const Size.square(38),
      );
      final primary = tester.widget<IconButton>(
        find.byKey(const ValueKey('acp-primary-button-visual')),
      );
      expect(primary.style?.minimumSize?.resolve({}), const Size.square(38));
      expect(
        tester.getSize(find.byKey(const ValueKey('acp-primary-button-visual'))),
        const Size.square(44),
      );
      expect(
        tester
            .getSize(find.byKey(const ValueKey('acp-composer-toolbar')))
            .height,
        48,
      );
    });

    testWidgets('rebinds to a replacement controller in didUpdateWidget', (
      tester,
    ) async {
      final controllerA = _makeController(_RecordingManager())
        ..setText('from A');
      final controllerB = _makeController(_RecordingManager())
        ..setText('from B');
      addTearDown(controllerA.dispose);
      addTearDown(controllerB.dispose);

      await _pump(tester, controllerA);
      expect(find.text('from A'), findsOneWidget);

      await _pump(tester, controllerB);
      await tester.pump();
      expect(find.text('from B'), findsOneWidget);

      // Edits now flow to the new controller, not the detached old one.
      await tester.enterText(find.byType(TextField), 'edited');
      await tester.pump();
      expect(controllerB.text, 'edited');
      expect(controllerA.text, 'from A');
    });

    testWidgets('keeps editing and queue controls available while streaming', (
      tester,
    ) async {
      final controller = _makeController(
        _RecordingManager(),
        session: _session(promptStatus: AcpPromptStatus.streaming),
      )..setText('steer next');
      addTearDown(controller.dispose);
      await _pump(
        tester,
        controller,
        actions: AcpComposerAttachmentActions(pickFiles: (_) async => const []),
      );

      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.readOnly, isFalse);
      expect(findTooltip('Add to prompt'), findsOneWidget);
      expect(findTooltip('Queue message'), findsOneWidget);
      expect(findTooltip('Stop active turn'), findsOneWidget);
    });

    Future<TestGesture> holdQueueMenu(WidgetTester tester) async {
      final queue = findTooltip('Queue message');
      final gesture = await tester.startGesture(tester.getCenter(queue));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 1));
      await tester.pump();
      return gesture;
    }

    Future<TestGesture> swipeUpQueueMenu(
      WidgetTester tester, {
      double dy = -30,
    }) async {
      final queue = findTooltip('Queue message');
      final gesture = await tester.startGesture(tester.getCenter(queue));
      await gesture.moveBy(Offset(0, dy));
      await tester.pump();
      return gesture;
    }

    Future<void> chooseSendOptionByHold(
      WidgetTester tester,
      String label, {
      bool settle = true,
    }) async {
      final gesture = await holdQueueMenu(tester);
      await gesture.moveTo(tester.getCenter(find.text(label)));
      await tester.pump();
      await gesture.up();
      if (settle) {
        await tester.pumpAndSettle();
      } else {
        await tester.pump();
      }
    }

    testWidgets(
      'long press offers queue and steer options without sending until selected',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final manager = QueuedAcpSessionManager();
        final controller =
            AcpComposerController(
                manager: manager,
                sessionKey: _key(),
                initialSession: _session(
                  promptStatus: AcpPromptStatus.streaming,
                  supportsSteering: true,
                ),
              )
              ..setText('change direction')
              ..addPastedText('attached context');
        addTearDown(controller.dispose);
        final focus = AcpComposerFocusController();
        final steered = <(AcpSessionKey, String, int?)>[];
        await _pump(
          tester,
          controller,
          focusController: focus,
          onSteerQueuedPrompt: (key, id, {expectedTurnToken}) =>
              steered.add((key, id, expectedTurnToken)),
        );

        await tester.tap(find.byType(TextField));
        await tester.pumpAndSettle();
        expect(focus.hasFocus, isTrue);
        final queue = findTooltip('Queue message');
        expect(
          find.byKey(const ValueKey('acp-primary-menu-indicator')),
          findsOneWidget,
        );
        final node = tester.getSemantics(
          find.bySemanticsLabel('Queue message'),
        );
        expect(
          node.getSemanticsData().hasAction(SemanticsAction.longPress),
          isTrue,
        );

        node.owner!.performAction(node.id, SemanticsAction.longPress);
        await tester.pumpAndSettle();
        expect(find.text('Queue message'), findsOneWidget);
        expect(find.text('Steer now'), findsOneWidget);
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();
        expect(find.text('Steer now'), findsNothing);
        expect(manager.promptCount, 0);
        expect(controller.text, 'change direction');

        await tester.tap(
          queue,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        expect(find.text('Queue message'), findsOneWidget);
        expect(find.text('Steer now'), findsOneWidget);
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        final gesture = await holdQueueMenu(tester);
        final queueOption = find.text('Queue message');
        final steerOption = find.text('Steer now');
        expect(queueOption, findsOneWidget);
        expect(steerOption, findsOneWidget);
        expect(
          tester.getBottomLeft(steerOption).dy,
          lessThan(tester.getTopLeft(queue).dy),
        );
        expect(
          tester.getCenter(queueOption).dy,
          lessThan(tester.getCenter(steerOption).dy),
          reason: 'Steer now sits nearest the button for a short upward swipe',
        );
        expect(manager.promptCount, 0);
        expect(controller.text, 'change direction');
        expect(focus.hasFocus, isTrue);

        await gesture.moveTo(tester.getCenter(steerOption));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('Steer now'), findsNothing);
        expect(manager.promptCount, 1);
        expect(steered, [(_key(), manager.queued.keys.single, 0)]);
        expect(
          manager.lastPrompt!.whereType<AcpTextContent>().map(
            (block) => block.text,
          ),
          ['change direction', 'attached context'],
        );
        expect(controller.text, isEmpty);
        expect(focus.hasFocus, isTrue);
        semantics.dispose();
      },
    );

    testWidgets(
      'swiping up or holding from queue can choose either queue or steer',
      (tester) async {
        final manager = QueuedAcpSessionManager();
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(
            promptStatus: AcpPromptStatus.streaming,
            activeTurnToken: 5,
            supportsSteering: true,
          ),
        )..setText('first');
        addTearDown(controller.dispose);
        final steered = <(AcpSessionKey, String, int?)>[];
        await _pump(
          tester,
          controller,
          onSteerQueuedPrompt: (key, id, {expectedTurnToken}) =>
              steered.add((key, id, expectedTurnToken)),
        );

        // Swipe up without holding opens immediately and selects Steer now.
        var gesture = await swipeUpQueueMenu(tester);
        expect(find.text('Queue message'), findsOneWidget);
        expect(find.text('Steer now'), findsOneWidget);
        await gesture.moveTo(tester.getCenter(find.text('Steer now')));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();

        expect(manager.promptCount, 1);
        expect(steered, [(_key(), manager.queued.keys.single, 5)]);

        // Swipe up and slide further up to Queue message queues without steer.
        controller.setText('second');
        await tester.pump();
        gesture = await swipeUpQueueMenu(tester);
        await gesture.moveTo(tester.getCenter(find.text('Queue message')));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();

        expect(manager.promptCount, 2);
        expect(steered, hasLength(1));

        // Hold and slide to Queue message queues without steering.
        controller.setText('third');
        await tester.pump();
        await chooseSendOptionByHold(tester, 'Queue message');
        expect(manager.promptCount, 3);
        expect(steered, hasLength(1));

        // Right-click menu can also pick Queue message directly.
        controller.setText('fourth');
        await tester.pump();
        await tester.tap(
          findTooltip('Queue message'),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Queue message'));
        await tester.pumpAndSettle();
        expect(manager.promptCount, 4);
        expect(steered, hasLength(1));
      },
    );

    testWidgets(
      'releasing in place, lifting off the menu, cancelling, or swiping down '
      'sends nothing',
      (tester) async {
        final manager = QueuedAcpSessionManager();
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(
            promptStatus: AcpPromptStatus.streaming,
            supportsSteering: true,
          ),
        )..setText('keep me');
        addTearDown(controller.dispose);
        final steered = <String>[];
        await _pump(
          tester,
          controller,
          onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
        );

        // Long press released in place closes without sending.
        var gesture = await holdQueueMenu(tester);
        expect(find.text('Steer now'), findsOneWidget);
        await gesture.up();
        await tester.pump();
        expect(find.text('Steer now'), findsNothing);
        expect(manager.promptCount, 0);
        expect(steered, isEmpty);

        // Long press cancelled while over Steer now sends nothing.
        gesture = await holdQueueMenu(tester);
        await gesture.moveTo(tester.getCenter(find.text('Steer now')));
        await tester.pump();
        await gesture.cancel();
        await tester.pump();
        expect(find.text('Steer now'), findsNothing);
        expect(manager.promptCount, 0);

        // Swipe lifting above the menu without a prior move cancels.
        final swipeOff = await tester.createGesture(pointer: 9);
        await swipeOff.down(tester.getCenter(findTooltip('Queue message')));
        await swipeOff.moveBy(const Offset(0, -30));
        await tester.pump();
        final steerCenter = tester.getCenter(find.text('Steer now'));
        await swipeOff.moveTo(steerCenter);
        await tester.pump();
        await tester.sendEventToBinding(
          PointerUpEvent(pointer: 9, position: Offset(steerCenter.dx, 4)),
        );
        await tester.pump();
        expect(find.text('Steer now'), findsNothing);
        expect(manager.promptCount, 0);

        // Swiping down neither opens the menu nor sends.
        final downSwipe = await tester.startGesture(
          tester.getCenter(findTooltip('Queue message')),
        );
        await downSwipe.moveBy(const Offset(0, 30));
        await tester.pump();
        expect(find.text('Steer now'), findsNothing);
        await downSwipe.up();
        await tester.pump();
        expect(manager.promptCount, 0);
        expect(controller.text, 'keep me');
      },
    );

    testWidgets(
      'send options menu ticks haptics on open, row changes, and release',
      (tester) async {
        final haptics = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'HapticFeedback.vibrate') {
                haptics.add(call.arguments as String);
              }
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null),
        );

        final manager = QueuedAcpSessionManager();
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(
            promptStatus: AcpPromptStatus.streaming,
            supportsSteering: true,
          ),
        )..setText('tick test');
        addTearDown(controller.dispose);
        await _pump(
          tester,
          controller,
          onSteerQueuedPrompt: (_, _, {expectedTurnToken}) {},
        );

        final gesture = await holdQueueMenu(tester);
        await gesture.moveTo(tester.getCenter(find.text('Steer now')));
        await tester.pump();
        await gesture.moveTo(tester.getCenter(find.text('Queue message')));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();

        expect(haptics, [
          'HapticFeedbackType.mediumImpact',
          'HapticFeedbackType.selectionClick',
          'HapticFeedbackType.selectionClick',
          'HapticFeedbackType.lightImpact',
        ]);
      },
    );

    testWidgets(
      'send options menu opens beside the button when it cannot fit above',
      (tester) async {
        final manager = QueuedAcpSessionManager();
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(
            promptStatus: AcpPromptStatus.streaming,
            supportsSteering: true,
          ),
        )..setText('landscape');
        addTearDown(controller.dispose);
        final steered = <String>[];
        await _pump(
          tester,
          controller,
          size: const Size(844, 120),
          onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
        );

        final queueRect = tester.getRect(findTooltip('Queue message'));
        var gesture = await holdQueueMenu(tester);
        final menuRect = tester.getRect(
          find.byKey(const ValueKey('acp-send-options-menu')),
        );
        expect(menuRect.overlaps(queueRect), isFalse);
        expect(menuRect.top, greaterThanOrEqualTo(0));
        expect(menuRect.bottom, lessThanOrEqualTo(120));

        // Released in place, the finger was never over the menu.
        await gesture.up();
        await tester.pump();
        expect(manager.promptCount, 0);
        expect(find.text('Steer now'), findsNothing);

        // Sliding sideways onto Steer now still chooses it.
        gesture = await holdQueueMenu(tester);
        await gesture.moveTo(tester.getCenter(find.text('Steer now')));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(steered, [manager.queued.keys.single]);
      },
    );

    testWidgets(
      'send options menu fits narrower side space or declines without '
      'overlapping the button',
      (tester) async {
        final manager = QueuedAcpSessionManager();
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(
            promptStatus: AcpPromptStatus.streaming,
            supportsSteering: true,
          ),
        )..setText('narrow');
        addTearDown(controller.dispose);
        final steered = <String>[];
        await _pump(
          tester,
          controller,
          size: const Size(240, 120),
          onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
        );

        final queueRect = tester.getRect(findTooltip('Queue message'));
        var gesture = await holdQueueMenu(tester);
        final menuFinder = find.byKey(const ValueKey('acp-send-options-menu'));
        expect(menuFinder, findsOneWidget);
        final menuRect = tester.getRect(menuFinder);
        expect(menuRect.overlaps(queueRect), isFalse);
        expect(
          menuRect.left,
          greaterThanOrEqualTo(TerminalMenuStyles.screenMargin),
        );
        expect(
          menuRect.right,
          lessThanOrEqualTo(queueRect.left - TerminalMenuStyles.cascadeGap),
        );
        expect(
          menuRect.top,
          greaterThanOrEqualTo(TerminalMenuStyles.screenMargin),
        );
        expect(
          menuRect.bottom,
          lessThanOrEqualTo(120 - TerminalMenuStyles.screenMargin),
        );

        // Stationary hold-and-release cancels instead of firing Steer now.
        await gesture.up();
        await tester.pump();
        expect(manager.promptCount, 0);
        expect(steered, isEmpty);
        expect(menuFinder, findsNothing);

        // Sliding sideways onto Steer now still chooses it.
        gesture = await holdQueueMenu(tester);
        await gesture.moveTo(tester.getCenter(find.text('Steer now')));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(steered, [manager.queued.keys.single]);

        // When neither above nor either side can fit without overlapping, the
        // menu declines to open and releasing in place does not send.
        controller.setText('too cramped');
        await _pump(
          tester,
          controller,
          size: const Size(180, 100),
          onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
        );
        gesture = await holdQueueMenu(tester);
        expect(menuFinder, findsNothing);
        await gesture.up();
        await tester.pump();
        expect(manager.promptCount, 1);
        expect(steered, hasLength(1));

        await tester.tap(
          findTooltip('Queue message'),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await tester.pump();
        expect(menuFinder, findsNothing);
      },
    );

    testWidgets('send options menu respects safe-area and keyboard insets', (
      tester,
    ) async {
      final manager = QueuedAcpSessionManager();
      final controller = AcpComposerController(
        manager: manager,
        sessionKey: _key(),
        initialSession: _session(
          promptStatus: AcpPromptStatus.streaming,
          supportsSteering: true,
        ),
      )..setText('insets');
      addTearDown(controller.dispose);
      final steered = <String>[];
      await _pump(
        tester,
        controller,
        size: const Size(400, 176),
        padding: const FakeViewPadding(top: 47),
        onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
      );

      final queueRect = tester.getRect(findTooltip('Queue message'));
      var gesture = await holdQueueMenu(tester);
      final menuFinder = find.byKey(const ValueKey('acp-send-options-menu'));
      expect(menuFinder, findsOneWidget);
      var menuRect = tester.getRect(menuFinder);
      expect(menuRect.overlaps(queueRect), isFalse);
      expect(
        menuRect.top,
        greaterThanOrEqualTo(47 + TerminalMenuStyles.screenMargin),
      );
      expect(
        menuRect.bottom,
        lessThanOrEqualTo(176 - TerminalMenuStyles.screenMargin),
      );
      await gesture.up();
      await tester.pump();

      // With keyboard viewInsets at the bottom and a right safe inset, the
      // menu stays above the keyboard and inside the right safe edge.
      await _pump(
        tester,
        controller,
        size: const Size(400, 476),
        padding: const FakeViewPadding(top: 47, right: 84),
        viewInsets: const FakeViewPadding(bottom: 300),
        onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
      );
      final insetQueueRect = tester.getRect(findTooltip('Queue message'));
      gesture = await holdQueueMenu(tester);
      expect(menuFinder, findsOneWidget);
      menuRect = tester.getRect(menuFinder);
      expect(menuRect.overlaps(insetQueueRect), isFalse);
      expect(
        menuRect.top,
        greaterThanOrEqualTo(47 + TerminalMenuStyles.screenMargin),
      );
      expect(
        menuRect.bottom,
        lessThanOrEqualTo(476 - 300 - TerminalMenuStyles.screenMargin),
      );
      expect(
        menuRect.right,
        lessThanOrEqualTo(400 - 84 - TerminalMenuStyles.screenMargin),
      );
      await gesture.moveTo(tester.getCenter(find.text('Steer now')));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(steered, [manager.queued.keys.single]);
    });

    testWidgets(
      'send options menu preserves accessibility text scaling and drag '
      'hit-testing',
      (tester) async {
        final manager = QueuedAcpSessionManager();
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(
            promptStatus: AcpPromptStatus.streaming,
            supportsSteering: true,
          ),
        )..setText('large text');
        addTearDown(controller.dispose);
        final steered = <String>[];
        await _pump(
          tester,
          controller,
          textScaler: const TextScaler.linear(2),
          onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
        );

        var gesture = await holdQueueMenu(tester);
        final steerText = find.text('Steer now');
        final queueText = find.text('Queue message');
        expect(steerText, findsOneWidget);
        expect(queueText, findsOneWidget);
        expect(
          MediaQuery.textScalerOf(tester.element(steerText)).scale(14),
          28.0,
        );
        final queueRowRect = tester.getRect(
          find.byKey(const ValueKey('acp-send-option-queue')),
        );
        final steerRowRect = tester.getRect(
          find.byKey(const ValueKey('acp-send-option-steer')),
        );
        expect(queueRowRect.height, greaterThan(TerminalMenuStyles.itemHeight));
        expect(steerRowRect.height, greaterThan(TerminalMenuStyles.itemHeight));

        await gesture.moveTo(steerRowRect.center);
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(steered, [manager.queued.keys.single]);

        controller.setText('large queue');
        await tester.pump();
        gesture = await holdQueueMenu(tester);
        final updatedQueueRow = tester.getRect(
          find.byKey(const ValueKey('acp-send-option-queue')),
        );
        await gesture.moveTo(updatedQueueRow.center);
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(manager.promptCount, 2);
        expect(steered, hasLength(1));
      },
    );

    testWidgets('tapping queue still queues without steering', (tester) async {
      final manager = QueuedAcpSessionManager();
      final controller = AcpComposerController(
        manager: manager,
        sessionKey: _key(),
        initialSession: _session(
          promptStatus: AcpPromptStatus.streaming,
          supportsSteering: true,
        ),
      )..setText('follow up');
      addTearDown(controller.dispose);
      final steered = <String>[];
      await _pump(
        tester,
        controller,
        onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
      );

      await tester.tap(findTooltip('Queue message'));
      await tester.pumpAndSettle();
      expect(manager.promptCount, 1);
      expect(manager.queued, hasLength(1));
      expect(steered, isEmpty);
    });

    testWidgets('confirmed attachment upload keeps the steering choice', (
      tester,
    ) async {
      final manager = QueuedAcpSessionManager();
      final controller =
          AcpComposerController(
            manager: manager,
            sessionKey: _key(),
            initialSession: _session(
              promptStatus: AcpPromptStatus.streaming,
              activeTurnToken: 3,
              promptCapabilities: const AcpPromptCapabilities(image: true),
              supportsSteering: true,
            ),
            preparationService: const AcpAttachmentPreparationService(
              limits: AcpAttachmentLimits(maxImageBytes: 2),
            ),
            uploaderBuilder: _UploadStub.new,
          )..addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'large.png',
              bytes: Uint8List.fromList(const [1, 2, 3]),
              mimeType: 'image/png',
            ),
          );
      addTearDown(controller.dispose);
      final steered = <(String, int?)>[];
      await _pump(
        tester,
        controller,
        onSteerQueuedPrompt: (_, id, {expectedTurnToken}) =>
            steered.add((id, expectedTurnToken)),
      );

      await chooseSendOptionByHold(tester, 'Steer now');
      expect(find.text('Upload to the server?'), findsOneWidget);
      expect(manager.promptCount, 0);

      await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
      await tester.pumpAndSettle();
      expect(manager.promptCount, 1);
      expect(manager.lastPrompt!.single, isA<AcpResourceLinkContent>());
      expect(steered, [(manager.queued.keys.single, 3)]);
    });

    testWidgets('steering availability follows the session and draft', (
      tester,
    ) async {
      final session = _session(
        promptStatus: AcpPromptStatus.streaming,
        supportsSteering: true,
      );
      final controller = AcpComposerController(
        manager: QueuedAcpSessionManager(),
        sessionKey: _key(),
        initialSession: session,
      )..setText('follow up');
      addTearDown(controller.dispose);
      final semantics = tester.ensureSemantics();
      await _pump(
        tester,
        controller,
        onSteerQueuedPrompt: (_, _, {expectedTurnToken}) {},
      );

      bool canOpenOptions() => tester
          .getSemantics(find.bySemanticsLabel('Queue message'))
          .getSemanticsData()
          .hasAction(SemanticsAction.longPress);
      expect(canOpenOptions(), isTrue);
      controller.updateSession(session.copyWith(steeringMessageId: 'other'));
      await tester.pump();
      expect(canOpenOptions(), isFalse);
      controller.updateSession(session.copyWith(attached: false));
      await tester.pump();
      expect(canOpenOptions(), isFalse);
      controller.updateSession(
        session.copyWith(
          initialization: const AcpInitializeResult(protocolVersion: 1),
        ),
      );
      await tester.pump();
      expect(canOpenOptions(), isTrue);
      controller.updateSession(
        session.copyWith(
          initialization: const AcpInitializeResult(
            protocolVersion: 2,
            isV2: true,
          ),
        ),
      );
      await tester.pump();
      expect(canOpenOptions(), isTrue);
      controller.updateSession(
        session.copyWith(promptStatus: AcpPromptStatus.cancelling),
      );
      await tester.pump();
      expect(canOpenOptions(), isFalse);
      final now = DateTime(2026);
      controller.updateSession(
        AcpSessionState(
          key: _key(),
          providerLabel: 'Copilot',
          cwd: '/home',
          status: AcpConnectionStatus.ready,
          createdAt: now,
          lastActivityAt: now,
          promptStatus: AcpPromptStatus.streaming,
        ),
      );
      await tester.pump();
      expect(canOpenOptions(), isFalse);
      controller.updateSession(session);
      await tester.pump();
      expect(canOpenOptions(), isTrue);

      controller
        ..setClientCommands(const [
          AcpAvailableCommand(name: 'resume', description: 'Resume'),
        ], (_, _) {})
        ..setText('/resume');
      await tester.pump();
      expect(canOpenOptions(), isFalse);
      controller.setText('/agent-command');
      await tester.pump();
      expect(canOpenOptions(), isTrue);

      controller
        ..setShellCommandHandler((_, {required sendToAgent}) => true)
        ..setText('!pwd');
      await tester.pump();
      final shell = tester.getSemantics(find.bySemanticsLabel('Run command'));
      expect(
        shell.getSemanticsData().hasAction(SemanticsAction.longPress),
        isFalse,
      );
      semantics.dispose();
    });

    testWidgets('an open steer menu disables its action when the turn ends', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final session = _session(
        promptStatus: AcpPromptStatus.streaming,
        supportsSteering: true,
      );
      final manager = QueuedAcpSessionManager();
      final controller = AcpComposerController(
        manager: manager,
        sessionKey: _key(),
        initialSession: session,
      )..setText('follow up');
      addTearDown(controller.dispose);
      final steered = <String>[];
      await _pump(
        tester,
        controller,
        onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
      );

      // Drag mode: releasing over Steer now after the turn ends does nothing.
      var gesture = await holdQueueMenu(tester);
      final steerOption = find.byKey(const ValueKey('acp-send-option-steer'));
      expect(steerOption, findsOneWidget);

      controller.updateSession(
        session.copyWith(promptStatus: AcpPromptStatus.idle),
      );
      await tester.pump();
      await gesture.moveTo(tester.getCenter(steerOption));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(manager.promptCount, 0);
      expect(steered, isEmpty);
      expect(controller.text, 'follow up');

      // Drag mode: if a new turn starts before the interrupted press lifts,
      // release still cancels instead of steering the new turn.
      controller.updateSession(session.copyWith(activeTurnToken: 1));
      await tester.pump();
      gesture = await holdQueueMenu(tester);
      controller.updateSession(
        session.copyWith(promptStatus: AcpPromptStatus.idle),
      );
      await tester.pump();
      controller.updateSession(session.copyWith(activeTurnToken: 2));
      await tester.pump();
      await gesture.moveTo(tester.getCenter(steerOption));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(manager.promptCount, 0);
      expect(steered, isEmpty);
      expect(controller.text, 'follow up');

      // Sticky mode: Steer now disables live when the turn ends.
      controller.updateSession(session);
      await tester.pump();
      await tester.tap(
        findTooltip('Queue message'),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      expect(steerOption, findsOneWidget);

      controller.updateSession(
        session.copyWith(promptStatus: AcpPromptStatus.idle),
      );
      await tester.pumpAndSettle();
      final steerData = tester
          .getSemantics(find.bySemanticsLabel('Steer now'))
          .getSemanticsData();
      expect(steerData.flagsCollection.isEnabled, Tristate.isFalse);
      await tester.tap(steerOption);
      await tester.pumpAndSettle();
      expect(manager.promptCount, 0);
      expect(steered, isEmpty);
      expect(controller.text, 'follow up');
      semantics.dispose();
    });

    testWidgets(
      'holding queue when the turn ends before timeout does not send',
      (tester) async {
        final session = _session(
          promptStatus: AcpPromptStatus.streaming,
          supportsSteering: true,
        );
        final manager = QueuedAcpSessionManager();
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: session,
        )..setText('hold without sending');
        addTearDown(controller.dispose);
        await _pump(
          tester,
          controller,
          onSteerQueuedPrompt: (_, _, {expectedTurnToken}) {},
        );

        final queue = findTooltip('Queue message');
        final holdPastTimeout = await tester.startGesture(
          tester.getCenter(queue),
        );
        await tester.pump(const Duration(milliseconds: 200));
        controller.updateSession(
          session.copyWith(promptStatus: AcpPromptStatus.idle),
        );
        await tester.pump();
        await tester.pump(kLongPressTimeout);
        await holdPastTimeout.up();
        await tester.pumpAndSettle();

        expect(manager.promptCount, 0);
        expect(controller.text, 'hold without sending');
        expect(find.text('Steer now'), findsNothing);

        // Releasing before the long-press timeout after eligibility drops
        // mid-hold must also keep the draft unsent.
        controller.updateSession(session);
        await tester.pump();
        final shortHold = await tester.startGesture(tester.getCenter(queue));
        await tester.pump(const Duration(milliseconds: 100));
        controller.updateSession(
          session.copyWith(promptStatus: AcpPromptStatus.idle),
        );
        await tester.pump();
        await shortHold.up();
        await tester.pumpAndSettle();

        expect(manager.promptCount, 0);
        expect(controller.text, 'hold without sending');

        // A subsequent intentional tap on Send still submits normally.
        await tester.tap(findTooltip('Send'));
        await tester.pumpAndSettle();
        expect(manager.promptCount, 1);
      },
    );

    testWidgets(
      'slow steer leaves the message queued when another turn starts',
      (tester) async {
        // Turn changes during a gated upload after confirmation.
        final started = Completer<void>();
        final gate = Completer<void>();
        final sessionA = _session(
          promptStatus: AcpPromptStatus.streaming,
          activeTurnToken: 1,
          promptCapabilities: const AcpPromptCapabilities(image: true),
          supportsSteering: true,
        );
        final manager = QueuedAcpSessionManager();
        final controller =
            AcpComposerController(
              manager: manager,
              sessionKey: _key(),
              initialSession: sessionA,
              preparationService: const AcpAttachmentPreparationService(
                limits: AcpAttachmentLimits(maxImageBytes: 2),
              ),
              uploaderBuilder: () => _UploadStub(gate: gate, started: started),
            )..addAttachment(
              AcpAttachmentCandidate.memory(
                name: 'large.png',
                bytes: Uint8List.fromList(const [1, 2, 3]),
                mimeType: 'image/png',
              ),
            );
        addTearDown(controller.dispose);
        final steered = <String>[];
        final fallbacks = <(AcpSessionKey, String)>[];
        await _pump(
          tester,
          controller,
          onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
          onSteerFallbackToQueue: (key, id) => fallbacks.add((key, id)),
        );

        await chooseSendOptionByHold(tester, 'Steer now');
        expect(find.text('Upload to the server?'), findsOneWidget);

        await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
        await tester.pump();
        await started.future;

        // Turn A finishes and queued prompt B becomes the active turn.
        controller.updateSession(
          sessionA.copyWith(
            promptStatus: AcpPromptStatus.streaming,
            activeTurnToken: 2,
          ),
        );
        await tester.pump();
        gate.complete();
        await tester.pumpAndSettle();

        expect(manager.promptCount, 1);
        expect(manager.queued, hasLength(1));
        expect(steered, isEmpty);
        expect(fallbacks, [(sessionA.key, manager.queued.keys.single)]);
        expect(controller.attachments, isEmpty);

        // Turn changes while the upload confirmation dialog is open.
        controller.addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'second.png',
            bytes: Uint8List.fromList(const [1, 2, 3]),
            mimeType: 'image/png',
          ),
        );
        await tester.pump();
        await chooseSendOptionByHold(tester, 'Steer now');
        expect(find.text('Upload to the server?'), findsOneWidget);

        controller.updateSession(
          sessionA.copyWith(
            promptStatus: AcpPromptStatus.streaming,
            activeTurnToken: 3,
          ),
        );
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
        await tester.pumpAndSettle();

        final queuedIds = manager.queued.keys.toList();
        expect(manager.promptCount, 2);
        expect(steered, isEmpty);
        expect(fallbacks, [
          (sessionA.key, queuedIds[0]),
          (sessionA.key, queuedIds[1]),
        ]);
      },
    );

    testWidgets(
      'slow steer preserves the draft when sending pauses during upload',
      (tester) async {
        final started = Completer<void>();
        final gate = Completer<void>();
        final sessionA = _session(
          promptStatus: AcpPromptStatus.streaming,
          activeTurnToken: 1,
          promptCapabilities: const AcpPromptCapabilities(image: true),
          supportsSteering: true,
        );
        final manager = QueuedAcpSessionManager();
        final controller =
            AcpComposerController(
                manager: manager,
                sessionKey: _key(),
                initialSession: sessionA,
                preparationService: const AcpAttachmentPreparationService(
                  limits: AcpAttachmentLimits(maxImageBytes: 2),
                ),
                uploaderBuilder: () =>
                    _UploadStub(gate: gate, started: started),
              )
              ..setText('keep across handoff')
              ..addAttachment(
                AcpAttachmentCandidate.memory(
                  name: 'large.png',
                  bytes: Uint8List.fromList(const [1, 2, 3]),
                  mimeType: 'image/png',
                ),
              );
        addTearDown(controller.dispose);
        final steered = <String>[];
        final fallbacks = <(AcpSessionKey, String)>[];
        await _pump(
          tester,
          controller,
          onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
          onSteerFallbackToQueue: (key, id) => fallbacks.add((key, id)),
        );

        await chooseSendOptionByHold(tester, 'Steer now');
        await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
        await tester.pump();
        await started.future;

        // Turn ends and agent handoff pauses sending before the upload settles.
        controller
          ..updateSession(sessionA.copyWith(promptStatus: AcpPromptStatus.idle))
          ..sendingPaused = true;
        await tester.pump();
        gate.complete();
        await tester.pumpAndSettle();

        expect(manager.promptCount, 0);
        expect(steered, isEmpty);
        expect(fallbacks, isEmpty);
        expect(controller.text, 'keep across handoff');
        expect(controller.attachments, hasLength(1));
        expect(controller.error, isNull);
      },
    );

    testWidgets('slow steer preserves the draft when the session rebinds', (
      tester,
    ) async {
      // Session rebinds during a gated upload.
      final started = Completer<void>();
      final gate = Completer<void>();
      final sessionA = _session(
        promptStatus: AcpPromptStatus.streaming,
        activeTurnToken: 1,
        promptCapabilities: const AcpPromptCapabilities(image: true),
        supportsSteering: true,
      );
      final replacementKey = AcpSessionKey.of(
        hostId: 1,
        providerId: 'copilot',
        bridgeId: 'bridge-2',
        acpSessionId: 'session-2',
      );
      final sessionB = _session(
        key: replacementKey,
        promptStatus: AcpPromptStatus.streaming,
        activeTurnToken: 1,
        promptCapabilities: const AcpPromptCapabilities(image: true),
        supportsSteering: true,
      );
      final manager = QueuedAcpSessionManager();
      final controller =
          AcpComposerController(
              manager: manager,
              sessionKey: _key(),
              initialSession: sessionA,
              preparationService: const AcpAttachmentPreparationService(
                limits: AcpAttachmentLimits(maxImageBytes: 2),
              ),
              uploaderBuilder: () => _UploadStub(gate: gate, started: started),
            )
            ..setText('for session 1')
            ..addAttachment(
              AcpAttachmentCandidate.memory(
                name: 'large.png',
                bytes: Uint8List.fromList(const [1, 2, 3]),
                mimeType: 'image/png',
              ),
            );
      addTearDown(controller.dispose);
      final steered = <String>[];
      await _pump(
        tester,
        controller,
        onSteerQueuedPrompt: (_, id, {expectedTurnToken}) => steered.add(id),
      );

      await chooseSendOptionByHold(tester, 'Steer now');
      await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
      await tester.pump();
      await started.future;

      controller.rebindSession(replacementKey, session: sessionB);
      await tester.pump();
      gate.complete();
      await tester.pumpAndSettle();

      expect(manager.promptCount, 0);
      expect(steered, isEmpty);
      expect(controller.text, 'for session 1');
      expect(controller.attachments, hasLength(1));
      expect(controller.error, isNull);

      // Session rebinds while the upload confirmation dialog is open.
      final thirdKey = AcpSessionKey.of(
        hostId: 1,
        providerId: 'copilot',
        bridgeId: 'bridge-3',
        acpSessionId: 'session-3',
      );
      final sessionC = _session(
        key: thirdKey,
        promptStatus: AcpPromptStatus.streaming,
        activeTurnToken: 1,
        promptCapabilities: const AcpPromptCapabilities(image: true),
        supportsSteering: true,
      );
      controller.addAttachment(
        AcpAttachmentCandidate.memory(
          name: 'second.png',
          bytes: Uint8List.fromList(const [1, 2, 3]),
          mimeType: 'image/png',
        ),
      );
      await tester.pump();
      await chooseSendOptionByHold(tester, 'Steer now');
      expect(find.text('Upload to the server?'), findsOneWidget);

      controller.rebindSession(thirdKey, session: sessionC);
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Upload'));
      await tester.pumpAndSettle();

      expect(manager.promptCount, 0);
      expect(steered, isEmpty);
      expect(controller.text, 'for session 1');
      expect(controller.attachments, hasLength(2));
      expect(controller.error, isNull);
    });

    testWidgets(
      'keyboard context-menu keys navigate send options and restore focus on '
      'escape',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final manager = QueuedAcpSessionManager();
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(
            promptStatus: AcpPromptStatus.streaming,
            activeTurnToken: 4,
            supportsSteering: true,
          ),
        )..setText('steer by keyboard');
        addTearDown(controller.dispose);
        final steered = <(AcpSessionKey, String, int?)>[];
        await _pump(
          tester,
          controller,
          onSteerQueuedPrompt: (key, id, {expectedTurnToken}) =>
              steered.add((key, id, expectedTurnToken)),
        );

        final primaryButton = tester.widget<IconButton>(
          find.byKey(const ValueKey('acp-primary-button-visual')),
        );
        final buttonFocus = primaryButton.focusNode!..requestFocus();
        await tester.pumpAndSettle();
        expect(buttonFocus.hasFocus, isTrue);

        // Context Menu key opens the menu with Steer now highlighted.
        await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
        await tester.pumpAndSettle();
        final steerFinder = find.byKey(const ValueKey('acp-send-option-steer'));
        final queueFinder = find.byKey(const ValueKey('acp-send-option-queue'));
        expect(steerFinder, findsOneWidget);
        expect(queueFinder, findsOneWidget);
        expect(buttonFocus.hasFocus, isFalse);
        expect(
          tester
              .getSemantics(find.bySemanticsLabel('Steer now'))
              .getSemanticsData()
              .flagsCollection
              .isSelected,
          Tristate.isTrue,
        );

        // ArrowUp moves highlight to Queue message; ArrowDown moves back.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        expect(
          tester
              .getSemantics(find.bySemanticsLabel('Steer now'))
              .getSemanticsData()
              .flagsCollection
              .isSelected,
          Tristate.isFalse,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        expect(
          tester
              .getSemantics(find.bySemanticsLabel('Steer now'))
              .getSemanticsData()
              .flagsCollection
              .isSelected,
          Tristate.isTrue,
        );

        // Escape dismisses without queueing and restores focus to Queue.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(steerFinder, findsNothing);
        expect(buttonFocus.hasFocus, isTrue);
        expect(manager.promptCount, 0);
        expect(controller.text, 'steer by keyboard');

        // Shift+F10 opens the menu and Enter invokes Steer now.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.f10);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(steerFinder, findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(manager.promptCount, 1);
        expect(steered, [(_key(), manager.queued.keys.single, 4)]);
        expect(controller.text, isEmpty);

        // Shift+F10 + ArrowUp + NumpadEnter invokes Queue message without
        // steering.
        controller.setText('queue by keyboard');
        await tester.pump();
        buttonFocus.requestFocus();
        await tester.pumpAndSettle();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.f10);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
        await tester.pumpAndSettle();
        expect(steerFinder, findsNothing);
        expect(manager.promptCount, 2);
        expect(steered, hasLength(1));

        // Context Menu + NumpadEnter invokes Steer now.
        controller.setText('steer by numpad enter');
        await tester.pump();
        buttonFocus.requestFocus();
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
        await tester.pumpAndSettle();
        expect(steerFinder, findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
        await tester.pumpAndSettle();
        expect(steerFinder, findsNothing);
        expect(manager.promptCount, 3);
        expect(steered, hasLength(2));
        semantics.dispose();
      },
    );

    testWidgets(
      'custom semantics actions dismiss an open sticky send options menu',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final manager = QueuedAcpSessionManager();
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(
            promptStatus: AcpPromptStatus.streaming,
            activeTurnToken: 7,
            supportsSteering: true,
          ),
        )..setText('steer via custom action');
        addTearDown(controller.dispose);
        final steered = <(AcpSessionKey, String, int?)>[];
        await _pump(
          tester,
          controller,
          onSteerQueuedPrompt: (key, id, {expectedTurnToken}) =>
              steered.add((key, id, expectedTurnToken)),
        );

        final menuFinder = find.byKey(const ValueKey('acp-send-options-menu'));
        final barrierFinder = find.byKey(
          const ValueKey('acp-send-options-barrier'),
        );
        final steerActionId = CustomSemanticsAction.getIdentifier(
          const CustomSemanticsAction(label: 'Steer now'),
        );
        final queueActionId = CustomSemanticsAction.getIdentifier(
          const CustomSemanticsAction(label: 'Queue message'),
        );

        var buttonNode = tester.getSemantics(
          find.bySemanticsLabel('Queue message'),
        );
        buttonNode.owner!.performAction(
          buttonNode.id,
          SemanticsAction.longPress,
        );
        await tester.pumpAndSettle();
        expect(menuFinder, findsOneWidget);
        expect(barrierFinder, findsOneWidget);

        buttonNode.owner!.performAction(
          buttonNode.id,
          SemanticsAction.customAction,
          steerActionId,
        );
        await tester.pumpAndSettle();
        expect(menuFinder, findsNothing);
        expect(barrierFinder, findsNothing);
        expect(manager.promptCount, 1);
        expect(steered, [(_key(), manager.queued.keys.single, 7)]);
        expect(controller.text, isEmpty);

        // Repeat with the Queue message custom action while the picker is open.
        controller.setText('queue via custom action');
        await tester.pump();
        buttonNode = tester.getSemantics(
          find.bySemanticsLabel('Queue message'),
        );
        buttonNode.owner!.performAction(
          buttonNode.id,
          SemanticsAction.longPress,
        );
        await tester.pumpAndSettle();
        expect(menuFinder, findsOneWidget);
        expect(barrierFinder, findsOneWidget);

        buttonNode.owner!.performAction(
          buttonNode.id,
          SemanticsAction.customAction,
          queueActionId,
        );
        await tester.pumpAndSettle();
        expect(menuFinder, findsNothing);
        expect(barrierFinder, findsNothing);
        expect(manager.promptCount, 2);
        expect(steered, hasLength(1));
        expect(controller.text, isEmpty);
        semantics.dispose();
      },
    );

    testWidgets(
      'escape dismisses a right-click send options menu without stealing '
      'editor focus',
      (tester) async {
        final manager = QueuedAcpSessionManager();
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(
            promptStatus: AcpPromptStatus.streaming,
            supportsSteering: true,
          ),
        )..setText('ordinary draft');
        addTearDown(controller.dispose);
        final focus = AcpComposerFocusController();
        await _pump(
          tester,
          controller,
          focusController: focus,
          onSteerQueuedPrompt: (_, _, {expectedTurnToken}) {},
        );

        await tester.tap(find.byType(TextField));
        await tester.pumpAndSettle();
        expect(focus.hasFocus, isTrue);

        await tester.tap(
          findTooltip('Queue message'),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        expect(find.text('Steer now'), findsOneWidget);
        expect(focus.hasFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('Steer now'), findsNothing);
        expect(focus.hasFocus, isTrue);
        expect(manager.promptCount, 0);
        expect(controller.text, 'ordinary draft');
      },
    );

    testWidgets(
      'primary button exposes native focus semantics alongside activation actions',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final session = _session(
          promptStatus: AcpPromptStatus.streaming,
          supportsSteering: true,
        );
        final controller = AcpComposerController(
          manager: QueuedAcpSessionManager(),
          sessionKey: _key(),
          initialSession: session,
        )..setText('focusable');
        addTearDown(controller.dispose);
        await _pump(
          tester,
          controller,
          onSteerQueuedPrompt: (_, _, {expectedTurnToken}) {},
        );

        final buttonFocus = tester
            .widget<IconButton>(
              find.byKey(const ValueKey('acp-primary-button-visual')),
            )
            .focusNode!;
        await tester.tap(find.byType(TextField));
        await tester.pumpAndSettle();
        expect(
          tester
              .getSemantics(find.bySemanticsLabel('Queue message'))
              .getSemanticsData()
              .flagsCollection
              .isFocused,
          Tristate.isFalse,
        );
        while (!buttonFocus.hasFocus) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
        }

        final queueData = tester
            .getSemantics(find.bySemanticsLabel('Queue message'))
            .getSemanticsData();
        expect(queueData.flagsCollection.isButton, isTrue);
        expect(queueData.flagsCollection.isFocused, Tristate.isTrue);
        expect(queueData.hasAction(SemanticsAction.focus), isTrue);
        expect(queueData.hasAction(SemanticsAction.tap), isTrue);
        expect(queueData.hasAction(SemanticsAction.longPress), isTrue);

        // Non-steerable Send also reports focus state and tap without longPress.
        controller.updateSession(_session());
        await tester.pump();
        final sendData = tester
            .getSemantics(find.bySemanticsLabel('Send'))
            .getSemanticsData();
        expect(sendData.flagsCollection.isButton, isTrue);
        expect(sendData.flagsCollection.isFocused, Tristate.isTrue);
        expect(sendData.hasAction(SemanticsAction.focus), isTrue);
        expect(sendData.hasAction(SemanticsAction.tap), isTrue);
        expect(sendData.hasAction(SemanticsAction.longPress), isFalse);
        semantics.dispose();
      },
    );

    testWidgets('shows editing queued message banner and saves in-place', (
      tester,
    ) async {
      final manager = QueuedAcpSessionManager();
      final controller = AcpComposerController(
        manager: manager,
        sessionKey: _key(),
        initialSession: _session(promptStatus: AcpPromptStatus.streaming),
      )..setText('first queued');
      addTearDown(controller.dispose);
      expect(await controller.send(), isTrue);
      final queuedId = manager.queued.keys.single;
      controller.setText('stashed draft');

      await _pump(tester, controller);
      expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
      await tester.pump();

      expect(find.text('Editing queued message'), findsOneWidget);
      expect(findTooltip('Cancel edit'), findsOneWidget);
      expect(findTooltip('Save edit'), findsOneWidget);
      expect(findTooltip('Stop active turn'), findsOneWidget);
      expect(find.text('first queued'), findsOneWidget);

      // Clearing text while editing keeps Save edit (disabled) instead of
      // turning the primary button into Stop active turn.
      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      expect(findTooltip('Save edit'), findsOneWidget);
      expect(findTooltip('Stop active turn'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'replaced queued');
      await tester.pump();
      await tester.tap(findTooltip('Save edit'));
      await tester.pump();

      expect(find.text('Editing queued message'), findsNothing);
      expect(manager.promptCount, 1);
      expect(manager.replacements, hasLength(1));
      expect(
        (manager.replacements.single.content.single as AcpTextContent).text,
        'replaced queued',
      );
      expect(controller.text, 'stashed draft');
    });

    testWidgets('Escape cancels editing a queued message', (tester) async {
      final manager = QueuedAcpSessionManager();
      final controller = AcpComposerController(
        manager: manager,
        sessionKey: _key(),
        initialSession: _session(promptStatus: AcpPromptStatus.streaming),
      )..setText('queued msg');
      addTearDown(controller.dispose);
      expect(await controller.send(), isTrue);
      final queuedId = manager.queued.keys.single;
      controller.setText('unsent');

      await _pump(tester, controller);
      expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
      await tester.pump();
      expect(find.text('Editing queued message'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.text('Editing queued message'), findsNothing);
      expect(controller.isEditingQueuedPrompt, isFalse);
      expect(controller.text, 'unsent');
    });

    testWidgets('adds no extra keyboard inset padding under a Scaffold', (
      tester,
    ) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(viewInsets: const EdgeInsets.only(bottom: 250)),
              child: Scaffold(
                body: Column(
                  children: [
                    const Expanded(child: SizedBox.expand()),
                    AcpComposer(controller: controller),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      final paddings = tester.widgetList<Padding>(
        find.descendant(
          of: find.byType(AcpComposer),
          matching: find.byType(Padding),
        ),
      );
      final doublePadded = paddings.any(
        (padding) => padding.padding.resolve(TextDirection.ltr).bottom >= 250,
      );
      expect(doublePadded, isFalse);
    });

    testWidgets('add menu opens above the plus button', (tester) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      await _pump(
        tester,
        controller,
        actions: AcpComposerAttachmentActions(
          pickPhotos: (_) async => const [],
          pickFiles: (_) async => const [],
          pickRemoteFiles: (_) async => const [],
        ),
      );

      final addButton = findTooltip('Add to prompt');
      await tester.tap(addButton);
      await tester.pumpAndSettle();

      expect(find.text('Snippet'), findsNothing);
      expect(find.text('Photo or video'), findsOneWidget);
      expect(find.text('Choose file'), findsOneWidget);
      expect(find.text('Remote file (SFTP)'), findsOneWidget);

      final buttonRect = tester.getRect(
        find.ancestor(
          of: find.byKey(const ValueKey('acp-add-button-visual')),
          matching: find.byType(IconButton),
        ),
      );
      final menuRect = tester.getRect(
        find.widgetWithText(MenuItemButton, 'Remote file (SFTP)'),
      );
      expect(buttonRect.top - menuRect.bottom, closeTo(8, 0.1));
      expect(menuRect.left, closeTo(buttonRect.left, 0.1));
      expect(find.byType(BottomSheet), findsNothing);
    });

    testWidgets('focus promotes the unified surface border to the accent', (
      tester,
    ) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      await _pump(tester, controller);

      final surface = find.byKey(const ValueKey('acp-composer-surface'));
      final context = tester.element(surface);
      final scheme = Theme.of(context).colorScheme;
      BoxDecoration decoration() =>
          tester.widget<DecoratedBox>(surface).decoration as BoxDecoration;

      expect(
        decoration().border?.top.color,
        resolveAcpFloatingBorderColor(scheme),
      );
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();
      expect(decoration().border?.top.color, scheme.primary);
    });

    testWidgets('input and actions share one upward-growing composer surface', (
      tester,
    ) async {
      final controller = _makeController(_RecordingManager())..setText('send');
      addTearDown(controller.dispose);
      await _pump(
        tester,
        controller,
        controls: const SizedBox(
          key: ValueKey('test-composer-controls'),
          height: 44,
          child: Text('Model: Sonnet'),
        ),
      );
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();

      final sendFinder = find.ancestor(
        of: find.byIcon(Icons.arrow_upward_rounded),
        matching: find.byType(IconButton),
      );

      final surface = find.byKey(const ValueKey('acp-composer-surface'));
      expect(surface, findsOneWidget);
      expect(
        find.ancestor(of: find.byType(TextField), matching: surface),
        findsOneWidget,
      );
      expect(
        find.ancestor(
          of: find.byKey(const ValueKey('test-composer-controls')),
          matching: surface,
        ),
        findsOneWidget,
      );
      expect(find.ancestor(of: sendFinder, matching: surface), findsOneWidget);
      expect(
        tester.getTopLeft(sendFinder).dy,
        greaterThan(tester.getTopLeft(find.byType(TextField)).dy),
      );
    });

    testWidgets('multiline input grows upward while toolbar stays anchored', (
      tester,
    ) async {
      final controller = _makeController(_RecordingManager());
      addTearDown(controller.dispose);
      await _pump(tester, controller, size: const Size(360, 700));
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();

      final surface = find.byKey(const ValueKey('acp-composer-surface'));
      final send = findTooltip('Send');
      final initialSurface = tester.getRect(surface);
      final initialSendBottom = tester.getBottomLeft(send).dy;

      await tester.enterText(
        find.byType(TextField),
        'one\ntwo\nthree\nfour\nfive',
      );
      await tester.pump();

      final expandedSurface = tester.getRect(surface);
      expect(expandedSurface.height, greaterThan(initialSurface.height));
      expect(expandedSurface.top, lessThan(initialSurface.top));
      expect(tester.getBottomLeft(send).dy, closeTo(initialSendBottom, 0.1));
      expect(tester.takeException(), isNull);
    });

    for (final (key, caret, expected) in [
      (TerminalKey.arrowLeft, 3, 'abXc'),
      (TerminalKey.arrowRight, 1, 'abXc'),
      (TerminalKey.home, 2, 'Xabc'),
      (TerminalKey.end, 1, 'abcX'),
      (null, 0, 'aX'),
    ]) {
      testWidgets(
        '${key ?? 'ordinary selection'} preserves the field caret before insertion',
        (tester) async {
          final controller = _makeController(_RecordingManager());
          final focusController = AcpComposerFocusController();
          addTearDown(controller.dispose);
          await _pump(tester, controller, focusController: focusController);
          await tester.enterText(find.byType(TextField), 'abc');
          final field = tester
              .widget<TextField>(find.byType(TextField))
              .controller!;
          if (key != null) {
            field.selection = TextSelection.collapsed(offset: caret);
            focusController.sendSpecialKey(key);
            await tester.pump();
            expect(field.selection.baseOffset, controller.caret);
          } else {
            for (final selection in [
              const TextSelection(baseOffset: 1, extentOffset: 3),
              const TextSelection(baseOffset: 3, extentOffset: 1),
            ]) {
              field.selection = selection;
              controller.updateSession(_session());
              await tester.pump();
              expect(field.selection, selection);
            }
          }
          focusController.insertText('X');
          await tester.pump();
          expect(field.text, expected);
          expect(controller.text, expected);
        },
      );
    }

    for (final (name, character) in [
      ('emoji', '😀'),
      ('joined emoji', '👩‍👩‍👧'),
      ('combining mark', 'e\u0301'),
    ]) {
      testWidgets('toolbar arrows step over a whole $name', (tester) async {
        final controller = _makeController(_RecordingManager());
        final focusController = AcpComposerFocusController();
        addTearDown(controller.dispose);
        await _pump(tester, controller, focusController: focusController);
        await tester.enterText(find.byType(TextField), 'a${character}b');
        final field = tester
            .widget<TextField>(find.byType(TextField))
            .controller!;

        focusController
          ..sendSpecialKey(TerminalKey.arrowLeft)
          ..sendSpecialKey(TerminalKey.arrowLeft);
        await tester.pump();
        expect(field.selection.baseOffset, 1);
        focusController.insertText('X');
        await tester.pump();
        expect(controller.text, 'aX${character}b');

        focusController.sendSpecialKey(TerminalKey.arrowRight);
        await tester.pump();
        focusController.insertText('Y');
        await tester.pump();
        expect(controller.text, 'aX${character}Yb');
      });
    }

    group('folding', () {
      final surface = find.byKey(const ValueKey('acp-composer-surface'));
      final add = find.ancestor(
        of: find.byKey(const ValueKey('acp-add-button-visual')),
        matching: find.byType(IconButton),
      );
      final send = findTooltip('Send');
      const controlsKey = ValueKey('test-composer-controls');
      const controls = SizedBox(
        key: controlsKey,
        height: 44,
        child: Text('Model: Sonnet'),
      );
      TextField field(WidgetTester tester) =>
          tester.widget<TextField>(find.byType(TextField));

      testWidgets('folds to add, one line and send until focused', (
        tester,
      ) async {
        final controller = _makeController(_RecordingManager())
          ..setText('first line\nsecond line');
        final focusController = AcpComposerFocusController();
        addTearDown(controller.dispose);
        await _pump(
          tester,
          controller,
          actions: AcpComposerAttachmentActions(
            pickFiles: (_) async => const [],
          ),
          controls: controls,
          focusController: focusController,
        );

        // One 52 px row inside a 1.5 px border inset, showing the draft on one line.
        expect(tester.getSize(surface).height, 55);
        expect(field(tester).maxLines, 1);
        expect(find.byKey(controlsKey).hitTestable(), findsNothing);
        final addRect = tester.getRect(add);
        final sendRect = tester.getRect(send);
        expect(sendRect.center.dy, closeTo(addRect.center.dy, 0.1));
        // The folded line sits between the buttons, so a tap there focuses.
        final fieldRect = tester.getRect(find.byType(TextField));
        expect(fieldRect.left, lessThan(addRect.right));
        expect(fieldRect.right, greaterThan(sendRect.left));

        await tester.tapAt(
          Offset((addRect.right + sendRect.left) / 2, addRect.center.dy),
        );
        await tester.pump();
        expect(focusController.hasFocus, isTrue);
        expect(field(tester).maxLines, isNull);
        await tester.pumpAndSettle();

        expect(tester.getSize(surface).height, greaterThan(55 + 48));
        expect(find.byKey(controlsKey).hitTestable(), findsOneWidget);
        // Add and send never move: the editor opens upward above them.
        expect(tester.getRect(add), addRect);
        expect(tester.getRect(send), sendRect);

        focusController.dismissKeyboard();
        await tester.pump();
        // Multiline until it has finished folding, so it does not jump.
        expect(field(tester).maxLines, isNull);
        await tester.pumpAndSettle();
        expect(tester.getSize(surface).height, 55);
        expect(field(tester).maxLines, 1);
        expect(tester.getRect(add), addRect);
        expect(tester.getRect(send), sendRect);
      });

      testWidgets('folded, the add button counts what is attached', (
        tester,
      ) async {
        final controller = _makeController(
          _RecordingManager(),
          session: _session(
            promptCapabilities: const AcpPromptCapabilities(image: true),
          ),
        );
        addTearDown(controller.dispose);
        controller.addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'shot.png',
            bytes: Uint8List.fromList(const [1, 2, 3]),
            mimeType: 'image/png',
          ),
        );
        await _pump(
          tester,
          controller,
          actions: AcpComposerAttachmentActions(
            pickFiles: (_) async => const [],
          ),
        );

        final count = find.byKey(const ValueKey('acp-attachment-count'));
        final strip = find.byKey(const ValueKey('acp-attachments'));
        expect(count, findsOneWidget);
        expect(find.bySemanticsLabel('1 attachment'), findsOneWidget);
        expect(strip.hitTestable(), findsNothing);

        await tester.tap(find.byType(TextField));
        await tester.pumpAndSettle();
        expect(count, findsNothing);
        expect(strip.hitTestable(), findsOneWidget);
      });

      testWidgets(
        'a menu opened from a control keeps it open and delivers the choice',
        (tester) async {
          final controller = _makeController(_RecordingManager());
          final focusController = AcpComposerFocusController();
          addTearDown(controller.dispose);
          String? chosen;
          await _pump(
            tester,
            controller,
            focusController: focusController,
            controls: Align(
              alignment: AlignmentDirectional.centerStart,
              child: PopupMenuButton<String>(
                onSelected: (value) => chosen = value,
                itemBuilder: (context) => const [
                  PopupMenuItem(value: 'opus', child: Text('Opus')),
                ],
                child: const Text('Model'),
              ),
            ),
          );
          await tester.tap(find.byType(TextField));
          await tester.pumpAndSettle();
          final openHeight = tester.getSize(surface).height;

          await tester.tap(find.text('Model'));
          await tester.pumpAndSettle();
          // The menu's route has focus, but the composer gets it back.
          expect(focusController.hasFocus, isFalse);
          expect(tester.getSize(surface).height, openHeight);

          await tester.tap(find.text('Opus'));
          await tester.pumpAndSettle();
          expect(chosen, 'opus');
          expect(focusController.hasFocus, isTrue);
          expect(tester.getSize(surface).height, openHeight);
        },
      );

      testWidgets('focus moving from the field to a control keeps it open', (
        tester,
      ) async {
        final controller = _makeController(_RecordingManager());
        addTearDown(controller.dispose);
        final pillFocus = FocusNode(debugLabel: 'pill');
        addTearDown(pillFocus.dispose);
        await _pump(
          tester,
          controller,
          controls: Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              focusNode: pillFocus,
              onPressed: () {},
              child: const Text('Model'),
            ),
          ),
        );
        await tester.tap(find.byType(TextField));
        await tester.pumpAndSettle();
        final openHeight = tester.getSize(surface).height;

        // A hardware keyboard's Tab moves focus to a pill.
        pillFocus.requestFocus();
        await tester.pumpAndSettle();
        expect(pillFocus.hasFocus, isTrue);
        expect(tester.getSize(surface).height, openHeight);
      });

      testWidgets('large text grows the folded row instead of cutting it', (
        tester,
      ) async {
        final controller = _makeController(_RecordingManager())
          ..setText('draft');
        addTearDown(controller.dispose);
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await _pump(tester, controller);

        // 15.5 pt at 2x with a 1.45 line is 44.95 px, plus 4 px each side
        // and the 1.5 px border inset.
        expect(tester.getSize(surface).height, closeTo(44.95 + 8 + 3, 0.01));
        final line = tester.getRect(find.byType(EditableText));
        final box = tester.getRect(surface);
        expect(line.height, closeTo(44.95, 0.5));
        expect(line.top, greaterThanOrEqualTo(box.top));
        expect(line.bottom, lessThanOrEqualTo(box.bottom));

        controller.addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'notes.txt',
            bytes: Uint8List.fromList(const [1]),
            mimeType: 'text/plain',
          ),
        );
        await tester.pump();
        final badge = find.byKey(const ValueKey('acp-attachment-count'));
        final count = find.descendant(of: badge, matching: find.text('1'));
        expect(
          tester.getRect(badge).height,
          greaterThan(tester.getRect(count).height),
        );
      });

      testWidgets('Reduce Motion opens and folds it without animating', (
        tester,
      ) async {
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        final controller = _makeController(_RecordingManager());
        final focusController = AcpComposerFocusController();
        addTearDown(controller.dispose);
        await _pump(tester, controller, focusController: focusController);

        // Full height on the frame focus arrives, with no frames between.
        focusController.requestFocus();
        await tester.pump();
        expect(tester.getSize(surface).height, 107);

        focusController.dismissKeyboard();
        await tester.pump();
        expect(tester.getSize(surface).height, 55);
      });

      testWidgets('a desktop keeps the full composer without focus', (
        tester,
      ) async {
        final controller = _makeController(_RecordingManager());
        addTearDown(controller.dispose);
        await _pump(tester, controller, controls: controls);

        expect(tester.getSize(surface).height, 107);
        expect(field(tester).maxLines, isNull);
        expect(find.byKey(controlsKey).hitTestable(), findsOneWidget);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      testWidgets('showKeyboard reopens the keyboard over a focused composer', (
        tester,
      ) async {
        final controller = _makeController(_RecordingManager());
        var focusChanges = 0;
        final focusController = AcpComposerFocusController()
          ..onFocusChanged = () => focusChanges++;
        addTearDown(controller.dispose);
        await _pump(tester, controller, focusController: focusController);

        await tester.tap(find.byType(TextField));
        await tester.pump();
        expect(tester.testTextInput.isVisible, isTrue);
        expect(focusChanges, 1);

        // Android's Back closes the keyboard and leaves focus where it was.
        await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
        expect(tester.testTextInput.isVisible, isFalse);
        expect(focusController.hasFocus, isTrue);

        // Focus it already has changes nothing.
        focusController.requestFocus();
        await tester.pump();
        expect(tester.testTextInput.isVisible, isFalse);

        focusController.showKeyboard();
        await tester.pump();
        expect(tester.testTextInput.isVisible, isTrue);
        expect(focusChanges, 1);

        focusController.dismissKeyboard();
        await tester.pump();
        expect(focusChanges, 2);
      });

      testWidgets(
        'collapses an empty composer when the system keyboard is dismissed',
        (tester) async {
          final keyboard = SystemKeyboardVisibilityController.instance
            ..debugSetVisible(visible: false);
          addTearDown(() => keyboard.debugSetVisible(visible: null));
          final controller = _makeController(_RecordingManager());
          final focusController = AcpComposerFocusController();
          addTearDown(controller.dispose);
          await _pump(tester, controller, focusController: focusController);

          await tester.tap(find.byType(TextField));
          await tester.pumpAndSettle();
          expect(focusController.hasFocus, isTrue);
          expect(tester.getSize(surface).height, greaterThan(55));

          keyboard.debugSetVisible(visible: true);
          await tester.pump();
          expect(focusController.hasFocus, isTrue);

          // Dismissing the soft keyboard with no content folds the composer.
          keyboard.debugSetVisible(visible: false);
          await tester.pumpAndSettle();
          expect(focusController.hasFocus, isFalse);
          expect(tester.getSize(surface).height, 55);
        },
      );

      testWidgets(
        'collapses an empty composer when view insets drop without platform '
        'visibility',
        (tester) async {
          final keyboard = SystemKeyboardVisibilityController.instance
            ..debugSetVisible(visible: null);
          addTearDown(() {
            keyboard.debugSetVisible(visible: null);
            tester.view.resetViewInsets();
          });
          final controller = _makeController(_RecordingManager());
          final focusController = AcpComposerFocusController();
          addTearDown(controller.dispose);
          await _pump(tester, controller, focusController: focusController);

          await tester.tap(find.byType(TextField));
          tester.view.viewInsets = const FakeViewPadding(bottom: 300);
          await tester.pumpAndSettle();
          expect(focusController.hasFocus, isTrue);
          expect(tester.getSize(surface).height, greaterThan(55));

          tester.view.viewInsets = FakeViewPadding.zero;
          await tester.pumpAndSettle();
          expect(focusController.hasFocus, isFalse);
          expect(tester.getSize(surface).height, 55);
        },
      );

      testWidgets(
        'keeps the composer expanded on keyboard dismiss when it has content',
        (tester) async {
          final keyboard = SystemKeyboardVisibilityController.instance
            ..debugSetVisible(visible: false);
          addTearDown(() => keyboard.debugSetVisible(visible: null));
          final controller = _makeController(_RecordingManager());
          final focusController = AcpComposerFocusController();
          addTearDown(controller.dispose);
          await _pump(tester, controller, focusController: focusController);

          await tester.tap(find.byType(TextField));
          await tester.pumpAndSettle();
          final openHeight = tester.getSize(surface).height;
          keyboard.debugSetVisible(visible: true);
          await tester.pump();

          await tester.enterText(find.byType(TextField), 'keep me');
          await tester.pump();
          keyboard.debugSetVisible(visible: false);
          await tester.pumpAndSettle();
          expect(focusController.hasFocus, isTrue);
          expect(tester.getSize(surface).height, openHeight);

          // Attachments count as content even with empty text.
          keyboard.debugSetVisible(visible: true);
          await tester.pump();
          controller
            ..setText('')
            ..addAttachment(
              AcpAttachmentCandidate.memory(
                name: 'notes.txt',
                bytes: Uint8List.fromList(const [1, 2, 3]),
                mimeType: 'text/plain',
              ),
            );
          await tester.pumpAndSettle();
          keyboard.debugSetVisible(visible: false);
          await tester.pumpAndSettle();
          expect(focusController.hasFocus, isTrue);
          expect(tester.getSize(surface).height, greaterThan(55));
        },
      );

      testWidgets(
        'keeps an empty composer expanded on keyboard dismiss while a selector '
        'or add menu is open',
        (tester) async {
          final keyboard = SystemKeyboardVisibilityController.instance
            ..debugSetVisible(visible: false);
          addTearDown(() => keyboard.debugSetVisible(visible: null));
          final controller = _makeController(_RecordingManager());
          final focusController = AcpComposerFocusController();
          addTearDown(controller.dispose);
          await _pump(
            tester,
            controller,
            focusController: focusController,
            actions: AcpComposerAttachmentActions(
              pickFiles: (_) async => const [],
            ),
            controls: Builder(
              builder: (context) {
                final scope = AcpComposerSelectorScope.maybeOf(context);
                return Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: MenuAnchor(
                    childFocusNode: TerminalMenuStyles.anchorFocusNode,
                    onOpen: scope?.onSelectorOpened,
                    onClose: scope?.onSelectorClosed,
                    menuChildren: [
                      MenuItemButton(
                        requestFocusOnHover: false,
                        onPressed: () {},
                        child: const Text('Opus'),
                      ),
                    ],
                    builder: (context, menu, _) => InkWell(
                      onTap: () => menu.isOpen ? menu.close() : menu.open(),
                      child: const Padding(
                        padding: EdgeInsets.all(8),
                        child: Text('Model'),
                      ),
                    ),
                  ),
                );
              },
            ),
          );

          await tester.tap(find.byType(TextField));
          await tester.pumpAndSettle();
          final openHeight = tester.getSize(surface).height;
          keyboard.debugSetVisible(visible: true);
          await tester.pump();

          // Open a selector menu, then dismiss the keyboard: stays expanded.
          await tester.tap(find.text('Model'));
          await tester.pumpAndSettle();
          expect(focusController.hasFocus, isTrue);
          keyboard.debugSetVisible(visible: false);
          await tester.pumpAndSettle();
          expect(focusController.hasFocus, isTrue);
          expect(tester.getSize(surface).height, openHeight);
          expect(find.text('Opus'), findsOneWidget);

          // Close the selector, reopen the keyboard, then test the add menu.
          await tester.tap(find.text('Opus'));
          await tester.pumpAndSettle();
          keyboard.debugSetVisible(visible: true);
          await tester.pump();

          await tester.tap(findTooltip('Add to prompt'));
          await tester.pumpAndSettle();
          keyboard.debugSetVisible(visible: false);
          await tester.pumpAndSettle();
          expect(focusController.hasFocus, isTrue);
          expect(tester.getSize(surface).height, openHeight);
          expect(find.text('Choose file'), findsOneWidget);

          // Close the add menu, reopen and dismiss keyboard: now it collapses.
          await tester.tap(findTooltip('Add to prompt'));
          await tester.pumpAndSettle();
          keyboard.debugSetVisible(visible: true);
          await tester.pump();
          keyboard.debugSetVisible(visible: false);
          await tester.pumpAndSettle();
          expect(focusController.hasFocus, isFalse);
          expect(tester.getSize(surface).height, 55);
        },
      );
    });
  });
}
