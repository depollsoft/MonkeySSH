// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/acp_writer_lease.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_attachment_service.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/presentation/controllers/acp_composer_controller.dart';
import 'package:monkeyssh/presentation/controllers/acp_turn_recovery.dart';

import '../../support/fake_acp_session_manager.dart';

class _ThrowingUploader implements AcpAttachmentUploader {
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
  }) => throw StateError('unexpected uploader failure');
}

class _GatedUploader implements AcpAttachmentUploader {
  _GatedUploader({this.gate});

  final Completer<void>? gate;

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
    onProgress?.call(
      AcpAttachmentUploadProgress(
        attachmentIndex: attachmentIndex,
        attachmentCount: attachmentCount,
        bytesTransferred: 5,
        totalBytes: 10,
      ),
    );
    if (gate != null) {
      await gate!.future;
    }
    if (cancellationToken.isCancelled) {
      throw const AcpAttachmentException(
        AcpAttachmentFailure.cancelled,
        'cancelled',
      );
    }
    await stream.drain<void>();
    return AcpUploadedAttachment(
      remotePath: '/uploads/$originalName',
      displayName: originalName,
      sizeBytes: totalBytes ?? 0,
      mimeType: mimeType,
    );
  }
}

/// The agent answered `session/prompt` with an error: a confirmed failure.
const _agentError = AcpRemoteException(code: -32603, message: 'Internal error');

/// Completes every prompt with [stopReason] instead of `end_turn`.
/// Completes the nth prompt with the nth of [stopReasons], repeating the
/// last one, instead of `end_turn`.
class _StoppingAcpSessionManager extends RecordingAcpSessionManager {
  _StoppingAcpSessionManager(this.stopReasons);

  List<AcpStopReason> stopReasons;
  var _calls = 0;

  @override
  Future<AcpPromptResult> prompt(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) async {
    final reason = stopReasons[_calls.clamp(0, stopReasons.length - 1)];
    _calls++;
    await super.prompt(key, content, onQueued: onQueued);
    return AcpPromptResult(stopReason: reason);
  }
}

/// Leaves every prompt running until the test settles it.
class _HeldPromptsAcpSessionManager extends RecordingAcpSessionManager {
  final turns = <Completer<AcpPromptResult>>[];

  @override
  Future<AcpPromptResult> prompt(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) {
    prompts.add(List<AcpContentBlock>.of(content));
    final turn = Completer<AcpPromptResult>();
    turns.add(turn);
    return turn.future;
  }
}

/// A session that sends an edited prompt as soon as the edit is saved, and
/// says so before the save returns.
class _SendsOnReplaceManager extends QueuedAcpSessionManager {
  void Function()? onReplaced;

  @override
  bool replaceQueuedPrompt(
    AcpSessionKey key,
    String localMessageId,
    List<AcpContentBlock> content,
  ) {
    final replaced = super.replaceQueuedPrompt(key, localMessageId, content);
    if (replaced) {
      queued.remove(localMessageId);
      onReplaced?.call();
    }
    return replaced;
  }
}

AcpSessionKey _key() => AcpSessionKey.of(
  hostId: 1,
  providerId: 'copilot',
  bridgeId: 'bridge',
  acpSessionId: 'session',
);

AcpSessionState _session({
  AcpConnectionStatus status = AcpConnectionStatus.ready,
  AcpPromptStatus promptStatus = AcpPromptStatus.idle,
  bool image = false,
  bool embeddedContext = false,
  List<AcpAvailableCommand> commands = const <AcpAvailableCommand>[],
}) {
  final now = DateTime(2026);
  return AcpSessionState(
    key: _key(),
    providerLabel: 'Copilot',
    cwd: '/home',
    status: status,
    createdAt: now,
    lastActivityAt: now,
    promptStatus: promptStatus,
    availableCommands: commands,
    initialization: AcpInitializeResult(
      protocolVersion: 1,
      agentCapabilities: AcpAgentCapabilities(
        prompt: AcpPromptCapabilities(
          image: image,
          embeddedContext: embeddedContext,
        ),
      ),
    ),
  );
}

/// A new session whose agent is still setting it up: it has no id yet, and
/// no capabilities until `initialize` answers.
AcpSessionState _setupSession({
  AcpConnectionStatus status = AcpConnectionStatus.initializing,
  bool initialized = false,
  bool image = false,
}) {
  final now = DateTime(2026);
  return AcpSessionState(
    key: AcpSessionKey.of(
      hostId: 1,
      providerId: 'copilot',
      bridgeId: 'bridge',
      acpSessionId: '',
    ),
    providerLabel: 'Copilot',
    cwd: '/home',
    status: status,
    createdAt: now,
    lastActivityAt: now,
    initialization: initialized
        ? AcpInitializeResult(
            protocolVersion: 1,
            agentCapabilities: AcpAgentCapabilities(
              prompt: AcpPromptCapabilities(image: image),
            ),
          )
        : null,
  );
}

AcpComposerController _controller(
  RecordingAcpSessionManager manager, {
  AcpAttachmentPreparationService? preparation,
  AcpAttachmentUploader? Function()? uploaderBuilder,
  AcpSessionState? session,
}) => AcpComposerController(
  manager: manager,
  sessionKey: _key(),
  preparationService: preparation ?? const AcpAttachmentPreparationService(),
  uploaderBuilder: uploaderBuilder,
  initialSession: session ?? _session(),
);

Uint8List _png() => Uint8List.fromList(<int>[
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  ...List<int>.filled(32, 0),
]);

/// Registers tests from acp_composer_controller_test.dart.
void registerPresentationControllersAcpComposerControllerTests() {
  group('acp_composer_controller', () {
    test('cannot send without content or when disconnected', () {
      final manager = RecordingAcpSessionManager();
      final controller = _controller(manager);
      addTearDown(controller.dispose);
      expect(controller.canSend, isFalse);

      controller.setText('hello');
      expect(controller.canSend, isTrue);

      controller.updateSession(
        _session(status: AcpConnectionStatus.reconnecting),
      );
      expect(controller.canSend, isFalse);
    });

    test('queues a draft while a new session is being set up', () async {
      final manager = RecordingAcpSessionManager();
      final controller = _controller(manager, session: _setupSession())
        ..setText('start on this');
      addTearDown(controller.dispose);

      expect(controller.isSessionReady, isFalse);
      expect(controller.queuesUntilReady, isTrue);
      expect(controller.canSend, isTrue);
      expect(await controller.send(), isTrue);
      expect(controller.text, isEmpty);
      expect(
        (manager.prompts.single.single as AcpTextContent).text,
        'start on this',
      );
    });

    test('holds attachments during setup until the agent says what it '
        'accepts', () {
      final manager = RecordingAcpSessionManager();
      final controller = _controller(manager, session: _setupSession());
      addTearDown(controller.dispose);
      var notified = 0;
      controller
        ..addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'shot.png',
            bytes: _png(),
            mimeType: 'image/png',
          ),
        )
        ..addListener(() => notified++);
      expect(controller.canSend, isFalse);

      controller.updateSession(_setupSession(initialized: true));
      expect(notified, 1);
      expect(controller.canSend, isTrue);
    });

    test('takes a prompt back with its attachments when a failed setup '
        'returns it', () async {
      var claims = 0;
      final manager = RecordingAcpSessionManager()
        ..throwOnPrompt = AcpPromptReturnedException(() {
          claims++;
          return true;
        });
      final controller = _controller(
        manager,
        session: _setupSession(initialized: true, image: true),
      )..setText('look at this');
      addTearDown(controller.dispose);
      controller.addAttachment(
        AcpAttachmentCandidate.memory(
          name: 'shot.png',
          bytes: _png(),
          mimeType: 'image/png',
        ),
      );

      expect(await controller.send(), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(claims, 1);
      expect(controller.text, 'look at this');
      expect(controller.attachments.single.candidate.name, 'shot.png');
    });

    test('leaves a returned prompt the chat already took', () async {
      final manager = RecordingAcpSessionManager()
        ..throwOnPrompt = AcpPromptReturnedException(() => false);
      final controller = _controller(manager, session: _setupSession())
        ..setText('already back');
      addTearDown(controller.dispose);

      expect(await controller.send(), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(controller.text, isEmpty);
    });

    test('does not queue for a session that is reconnecting or needs '
        'sign-in', () {
      final manager = RecordingAcpSessionManager();
      final controller = _controller(
        manager,
        session: _session(status: AcpConnectionStatus.connecting),
      )..setText('hello');
      addTearDown(controller.dispose);
      expect(controller.queuesUntilReady, isFalse);
      expect(controller.canSend, isFalse);

      controller.updateSession(
        _setupSession(status: AcpConnectionStatus.authenticationRequired),
      );
      expect(controller.canSend, isFalse);
    });

    test('successful send snapshots atomically, clears on queue, and permits '
        'the next draft', () async {
      final manager = RecordingAcpSessionManager();
      final controller = _controller(manager, session: _session(image: true))
        ..setText('do the thing');
      addTearDown(controller.dispose);
      controller.addAttachment(
        AcpAttachmentCandidate.memory(
          name: 'shot.png',
          bytes: _png(),
          mimeType: 'image/png',
        ),
      );

      final gate = Completer<void>();
      manager.promptGate = gate;
      expect(await controller.send(), isTrue);

      expect(controller.text, isEmpty);
      expect(controller.attachments, isEmpty);
      expect(controller.isEditable, isTrue);
      controller
        ..updateSession(
          _session(image: true, promptStatus: AcpPromptStatus.streaming),
        )
        ..setText('follow up');
      expect(controller.text, 'follow up');
      expect(controller.canSend, isTrue);

      final content = manager.prompts.single;
      expect(content.first, isA<AcpTextContent>());
      expect((content.first as AcpTextContent).text, 'do the thing');
      expect(content[1], isA<AcpImageContent>());
      gate.complete();
      await Future<void>.delayed(Duration.zero);
    });

    test(
      'unexpected preparation failure preserves an editable draft',
      () async {
        final manager = RecordingAcpSessionManager();
        final controller = _controller(
          manager,
          uploaderBuilder: _ThrowingUploader.new,
        )..setText('keep this draft');
        addTearDown(controller.dispose);
        controller
          ..addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'shot.png',
              bytes: _png(),
              mimeType: 'image/png',
            ),
          )
          ..enableRemoteUploadFallback();

        expect(await controller.send(), isFalse);
        expect(controller.text, 'keep this draft');
        expect(controller.attachments, hasLength(1));
        expect(controller.isEditable, isTrue);
        expect(controller.error?.message, contains('could not be prepared'));
        expect(manager.prompts, isEmpty);
      },
    );

    test(
      'preserves mixed attachment ordering in the prepared content',
      () async {
        final manager = RecordingAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(image: true, embeddedContext: true),
        );
        addTearDown(controller.dispose);
        controller
          ..addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'a.png',
              bytes: _png(),
              mimeType: 'image/png',
            ),
          )
          ..addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'b.txt',
              bytes: Uint8List.fromList('hello'.codeUnits),
              mimeType: 'text/plain',
            ),
          );

        expect(await controller.send(), isTrue);
        final content = manager.prompts.single;
        expect(content[0], isA<AcpImageContent>());
        expect(content[1], isA<AcpResourceContent>());
      },
    );

    test(
      'restores queued input and surfaces a send error when submission fails',
      () async {
        final manager = RecordingAcpSessionManager()
          ..throwOnPrompt = _agentError;
        final controller = _controller(manager)..setText('keep me');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(controller.text, 'keep me');
        expect(controller.error?.kind, AcpComposerErrorKind.send);
        expect(controller.activity, AcpComposerActivity.idle);
      },
    );

    test(
      'returns an unsent prompt when another device takes the chat',
      () async {
        final manager = RecordingAcpSessionManager()
          ..throwOnPrompt = const AcpInputHeldElsewhereException(
            delivery: AcpInputDelivery.notSent,
          );
        final controller = _controller(manager)..setText('keep me');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(controller.text, 'keep me');
        expect(controller.error?.message, contains('Another device'));
        expect(controller.turnRecovery, isNull);

        // Read-only, nothing can be resent from this device.
        controller.updateSession(
          _session(status: AcpConnectionStatus.detached),
        );
        expect(controller.canRetryFailedPrompt, isFalse);
        // After taking the chat back, the prompt never ran, so it can be.
        controller.updateSession(_session());
        expect(controller.canRetryFailedPrompt, isTrue);
      },
    );

    test(
      'keeps a delivered prompt out of the draft when the chat moves',
      () async {
        final manager = RecordingAcpSessionManager()
          ..throwOnPrompt = const AcpInputHeldElsewhereException(
            delivery: AcpInputDelivery.delivered,
          );
        final controller = _controller(manager)..setText('already running');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);
        // The turn keeps running for the other device; offering it again would
        // invite a duplicate.
        expect(controller.text, isEmpty);
        expect(controller.error, isNull);
        expect(controller.turnRecovery, isNull);
        expect(controller.canRetryFailedPrompt, isFalse);
      },
    );

    test(
      'returns a prompt that may not have been sent with that warning',
      () async {
        final manager = RecordingAcpSessionManager()
          ..throwOnPrompt = const AcpInputHeldElsewhereException(
            delivery: AcpInputDelivery.unknown,
          );
        final controller = _controller(manager)..setText('maybe sent');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(controller.text, 'maybe sent');
        expect(controller.error?.message, contains('may not have been sent'));
        // It may have run, so it is not resent as is with one tap.
        expect(controller.canRetryFailedPrompt, isFalse);
      },
    );

    test(
      'a parked restore keeps the reason another device took the chat',
      () async {
        final manager = RecordingAcpSessionManager();
        final promptGate = Completer<void>();
        final uploadGate = Completer<void>();
        manager
          ..promptGate = promptGate
          ..throwOnPrompt = const AcpInputHeldElsewhereException(
            delivery: AcpInputDelivery.notSent,
          );
        final controller = _controller(
          manager,
          preparation: const AcpAttachmentPreparationService(
            limits: AcpAttachmentLimits(maxEmbeddedBytes: 1),
          ),
          uploaderBuilder: () => _GatedUploader(gate: uploadGate),
          session: _session(embeddedContext: true),
        )..setText('first');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        controller
          ..setText('second')
          ..addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'big.txt',
              bytes: Uint8List.fromList('hello world'.codeUnits),
              mimeType: 'text/plain',
            ),
          )
          ..enableRemoteUploadFallback();
        final second = controller.send();
        await Future<void>.delayed(Duration.zero);
        promptGate.complete();
        await Future<void>.delayed(Duration.zero);
        uploadGate.complete();
        expect(await second, isTrue);

        expect(controller.text, 'first');
        expect(controller.error?.message, contains('Another device took'));
      },
    );

    test(
      'the take-over reason wins over a refusal parked ahead of it',
      () async {
        final manager = _HeldPromptsAcpSessionManager();
        final uploadGate = Completer<void>();
        final controller = _controller(
          manager,
          preparation: const AcpAttachmentPreparationService(
            limits: AcpAttachmentLimits(maxEmbeddedBytes: 1),
          ),
          uploaderBuilder: () => _GatedUploader(gate: uploadGate),
          session: _session(embeddedContext: true),
        );
        addTearDown(controller.dispose);

        controller.setText('first');
        expect(await controller.send(), isTrue);
        controller.setText('second');
        expect(await controller.send(), isTrue);
        controller
          ..setText('third')
          ..addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'big.txt',
              bytes: Uint8List.fromList('hello world'.codeUnits),
              mimeType: 'text/plain',
            ),
          )
          ..enableRemoteUploadFallback();
        final third = controller.send();
        await Future<void>.delayed(Duration.zero);
        // Both fail while the third send is still uploading, so they park.
        manager.turns[0].completeError(_agentError);
        manager.turns[1].completeError(
          const AcpInputHeldElsewhereException(
            delivery: AcpInputDelivery.notSent,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        uploadGate.complete();
        expect(await third, isTrue);

        expect(controller.text, 'first\n\nsecond');
        expect(controller.error?.message, contains('Another device took'));
      },
    );

    test(
      'a prompt refused after a parked restore comes back after it',
      () async {
        final manager = RecordingAcpSessionManager();
        final firstGate = Completer<void>();
        final secondGate = Completer<void>();
        final uploadGate = Completer<void>();
        manager
          ..promptGate = firstGate
          ..throwOnPrompt = _agentError;
        final controller = _controller(
          manager,
          preparation: const AcpAttachmentPreparationService(
            limits: AcpAttachmentLimits(maxEmbeddedBytes: 1),
          ),
          uploaderBuilder: () => _GatedUploader(gate: uploadGate),
          session: _session(embeddedContext: true),
        )..setText('first');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        controller
          ..setText('second')
          ..addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'big.txt',
              bytes: Uint8List.fromList('hello world'.codeUnits),
              mimeType: 'text/plain',
            ),
          )
          ..enableRemoteUploadFallback();
        final second = controller.send();
        await Future<void>.delayed(Duration.zero);
        expect(controller.activity, AcpComposerActivity.preparing);

        // The first prompt is refused while the second is uploading, so its
        // restore is parked; then the second is refused too.
        firstGate.complete();
        await Future<void>.delayed(Duration.zero);
        manager.promptGate = secondGate;
        uploadGate.complete();
        expect(await second, isTrue);
        expect(controller.text, 'first');
        secondGate.complete();
        await Future<void>.delayed(Duration.zero);

        expect(controller.text, 'first\n\nsecond');
        expect(controller.attachments.map((a) => a.name), ['big.txt']);
      },
    );

    test(
      'restores every rejected draft parked behind a preparing send',
      () async {
        final manager = RecordingAcpSessionManager();
        final promptGate = Completer<void>();
        final uploadGate = Completer<void>();
        manager
          ..promptGate = promptGate
          ..throwOnPrompt = _agentError;
        final controller = _controller(
          manager,
          preparation: const AcpAttachmentPreparationService(
            limits: AcpAttachmentLimits(maxEmbeddedBytes: 1),
          ),
          uploaderBuilder: () => _GatedUploader(gate: uploadGate),
          session: _session(embeddedContext: true),
        )..setText('first');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        controller.setText('second');
        expect(await controller.send(), isTrue);
        controller
          ..setText('third')
          ..addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'big.txt',
              bytes: Uint8List.fromList('hello world'.codeUnits),
              mimeType: 'text/plain',
            ),
          )
          ..enableRemoteUploadFallback();
        final third = controller.send();
        await Future<void>.delayed(Duration.zero);
        expect(controller.activity, AcpComposerActivity.preparing);

        // Both queued prompts are rejected while the third is still uploading.
        promptGate.complete();
        await Future<void>.delayed(Duration.zero);
        uploadGate.complete();
        expect(await third, isTrue);

        expect(controller.text, 'first\n\nsecond');
        expect(controller.attachments, isEmpty);
        expect(controller.error?.kind, AcpComposerErrorKind.send);
      },
    );

    test(
      'session snapshots notify only when composer-visible state changes',
      () {
        final manager = RecordingAcpSessionManager();
        final controller = _controller(manager);
        addTearDown(controller.dispose);
        var notifications = 0;
        controller
          ..addListener(() => notifications++)
          ..updateSession(_session());
        expect(notifications, 0);

        controller.updateSession(
          _session(promptStatus: AcpPromptStatus.streaming),
        );
        expect(notifications, 1);
        expect(controller.activity, AcpComposerActivity.streaming);

        controller.updateSession(
          _session(status: AcpConnectionStatus.reconnecting),
        );
        expect(notifications, 2);

        controller.updateSession(_session(image: true));
        expect(notifications, 3);
        expect(controller.promptCapabilities.image, isTrue);
      },
    );

    test('cancel while streaming cancels the turn', () async {
      final manager = RecordingAcpSessionManager();
      final controller = _controller(
        manager,
        session: _session(promptStatus: AcpPromptStatus.streaming),
      );
      addTearDown(controller.dispose);
      expect(controller.activity, AcpComposerActivity.streaming);
      expect(controller.canCancel, isTrue);
      await controller.cancel();
      expect(manager.cancelCount, 1);
    });

    test('rejects oversize and over-count attachments before accepting', () {
      final manager = RecordingAcpSessionManager();
      final controller = _controller(
        manager,
        preparation: const AcpAttachmentPreparationService(
          limits: AcpAttachmentLimits(maxCount: 1),
        ),
      );
      addTearDown(controller.dispose);

      expect(
        controller.addAttachment(
          AcpAttachmentCandidate.remoteFile(
            name: 'huge.bin',
            remotePath: '/huge.bin',
            sizeBytes: controller.limits.maxFileBytes + 1,
          ),
        ),
        isFalse,
      );
      expect(controller.attachments, isEmpty);

      controller.clearError();
      expect(
        controller.addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'ok.txt',
            bytes: Uint8List.fromList(<int>[1, 2, 3]),
          ),
        ),
        isTrue,
      );
      expect(
        controller.addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'second.txt',
            bytes: Uint8List.fromList(<int>[4]),
          ),
        ),
        isFalse,
      );
      expect(controller.attachments, hasLength(1));
    });

    group('slash commands', () {
      test('activates and inserts a command', () {
        final manager = RecordingAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(
            commands: [
              const AcpAvailableCommand(name: 'deploy', description: 'Deploy'),
            ],
          ),
        )..setText('/dep');
        addTearDown(controller.dispose);

        expect(controller.isSlashActive, isTrue);
        expect(controller.slashCommands.single.name, 'deploy');

        controller.selectSlashCommand(controller.slashCommands.single);
        expect(controller.text, '/deploy ');
        expect(controller.isSlashActive, isFalse);
      });

      test('reflects dynamically reloaded commands', () {
        final manager = RecordingAcpSessionManager();
        final controller = _controller(manager)..setText('/b');
        addTearDown(controller.dispose);
        expect(controller.slashCommands, isEmpty);

        controller.updateSession(
          _session(
            commands: [
              const AcpAvailableCommand(name: 'build', description: 'Build'),
            ],
          ),
        );
        expect(controller.slashCommands.single.name, 'build');
      });

      const resume = AcpAvailableCommand(
        name: 'resume',
        description: 'Switch this chat to an earlier session',
      );

      test('offers client commands first and in place of an agent command '
          'with the same name', () {
        final manager = RecordingAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(
            commands: [
              const AcpAvailableCommand(name: 'review', description: 'Review'),
              const AcpAvailableCommand(name: 'resume', description: 'Agent'),
            ],
          ),
        )..setClientCommands(const [resume], (_, _) {});
        addTearDown(controller.dispose);

        controller.setText('/');
        expect(controller.slashCommands, hasLength(2));
        expect(controller.slashCommands.first, same(resume));
        expect(controller.slashCommands.last.name, 'review');

        controller.setText('/res');
        expect(controller.slashCommands.single, same(resume));
      });

      test('choosing a client command runs it and clears the token', () {
        final manager = RecordingAcpSessionManager();
        final ran = <String>[];
        final controller = _controller(manager)
          ..setClientCommands(const [resume], (command, arguments) {
            expect(arguments, isEmpty);
            ran.add(command.name);
          })
          ..setText('/res Review', caret: '/res'.length);
        addTearDown(controller.dispose);

        controller.selectSlashCommand(controller.slashCommands.single);

        expect(ran, ['resume']);
        expect(controller.text, isEmpty);
        expect(controller.isSlashActive, isFalse);
        expect(manager.prompts, isEmpty);
      });

      test(
        'sending a client command runs it instead of prompting the agent',
        () async {
          final manager = RecordingAcpSessionManager();
          final ran = <String>[];
          final controller = _controller(manager)
            ..setClientCommands(const [
              resume,
            ], (command, arguments) => ran.add('${command.name} $arguments'))
            ..setText('  /resume\t My session  ');
          addTearDown(controller.dispose);

          expect(controller.keepPasteInline(controller.text), isTrue);
          expect(controller.keepPasteInline('/resumeall later'), isFalse);
          expect(await controller.send(), isTrue);

          expect(ran, ['resume My session']);
          expect(controller.text, isEmpty);
          expect(manager.prompts, isEmpty);
        },
      );

      test(
        'a client command with an attachment runs and keeps the attachment',
        () async {
          final manager = RecordingAcpSessionManager();
          final ran = <String>[];
          final controller =
              _controller(manager, session: _session(image: true))
                ..setClientCommands(const [
                  resume,
                ], (command, _) => ran.add(command.name))
                ..setText('/resume')
                ..addAttachment(
                  AcpAttachmentCandidate.memory(
                    name: 'shot.png',
                    bytes: _png(),
                    mimeType: 'image/png',
                  ),
                );
          addTearDown(controller.dispose);

          expect(await controller.send(), isTrue);

          expect(ran, ['resume']);
          expect(manager.prompts, isEmpty);
          expect(controller.text, isEmpty);
          expect(controller.attachments, hasLength(1));
        },
      );

      test('sending pauses while the chat hands over to another session', () {
        final manager = RecordingAcpSessionManager();
        final controller = _controller(manager)..setText('next prompt');
        addTearDown(controller.dispose);
        expect(controller.canSend, isTrue);

        controller.sendingPaused = true;
        expect(controller.canSend, isFalse);

        controller.sendingPaused = false;
        expect(controller.canSend, isTrue);
        expect(controller.text, 'next prompt');
      });

      test(
        'pausing sending during attachment preparation aborts submission and '
        'keeps the draft',
        () async {
          final manager = RecordingAcpSessionManager();
          final uploadGate = Completer<void>();
          final controller =
              _controller(
                  manager,
                  uploaderBuilder: () => _GatedUploader(gate: uploadGate),
                )
                ..setText('keep for handoff')
                ..addAttachment(
                  AcpAttachmentCandidate.memory(
                    name: 'shot.png',
                    bytes: _png(),
                    mimeType: 'image/png',
                  ),
                )
                ..enableRemoteUploadFallback();
          addTearDown(controller.dispose);

          final firstSend = controller.send();
          await Future<void>.delayed(Duration.zero);
          expect(controller.activity, AcpComposerActivity.preparing);

          // Pausing cancels preparation and clears upload errors while keeping
          // the draft intact.
          controller.sendingPaused = true;
          uploadGate.complete();
          expect(await firstSend, isFalse);
          expect(manager.prompts, isEmpty);
          expect(controller.text, 'keep for handoff');
          expect(controller.attachments, hasLength(1));
          expect(controller.error, isNull);

          // Even when preparation finishes normally after sending was paused
          // and resumed (for example, a failed handoff), the stale send must
          // not submit to the old session.
          controller.sendingPaused = false;
          final streamStarted = Completer<void>();
          final streamGate = Completer<void>();
          final secondController =
              _controller(manager, session: _session(embeddedContext: true))
                ..setText('stale prepare')
                ..addAttachment(
                  AcpAttachmentCandidate.localFile(
                    name: 'note.txt',
                    mimeType: 'text/plain',
                    sizeBytes: 5,
                    openRead: () async* {
                      streamStarted.complete();
                      await streamGate.future;
                      yield const <int>[104, 101, 108, 108, 111];
                    },
                  ),
                );
          addTearDown(secondController.dispose);

          final secondSend = secondController.send();
          await streamStarted.future;
          secondController
            ..sendingPaused = true
            ..sendingPaused = false;
          streamGate.complete();

          expect(await secondSend, isFalse);
          expect(manager.prompts, isEmpty);
          expect(secondController.text, 'stale prepare');
          expect(secondController.attachments, hasLength(1));
          expect(secondController.error, isNull);
        },
      );

      test(
        'a longer word or a removed client command still reaches the agent',
        () async {
          final manager = RecordingAcpSessionManager();
          final ran = <String>[];
          final controller = _controller(manager)
            ..setClientCommands(const [
              resume,
            ], (command, _) => ran.add(command.name))
            ..setText('/resumeall now');
          addTearDown(controller.dispose);

          expect(await controller.send(), isTrue);
          controller
            ..setClientCommands(const [], (command, _) => ran.add(command.name))
            ..setText('/resume');
          expect(controller.slashCommands, isEmpty);
          expect(await controller.send(), isTrue);

          expect(ran, isEmpty);
          expect(
            [
              for (final prompt in manager.prompts)
                (prompt.single as AcpTextContent).text,
            ],
            ['/resumeall now', '/resume'],
          );
        },
      );

      test('autocompletes and inserts agent commands mid-prompt', () async {
        final manager = RecordingAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(
            commands: const [
              AcpAvailableCommand(name: 'deploy', description: 'Deploy'),
              AcpAvailableCommand(name: 'review', description: 'Review'),
            ],
          ),
        )..setText('Please /dep and check tests', caret: 'Please /dep'.length);
        addTearDown(controller.dispose);

        expect(controller.isSlashActive, isTrue);
        expect(controller.slashCommands.single.name, 'deploy');

        controller.selectSlashCommand(controller.slashCommands.single);
        expect(controller.text, 'Please /deploy and check tests');
        expect(controller.caret, 'Please /deploy '.length);
        expect(controller.isSlashActive, isFalse);

        expect(await controller.send(), isTrue);
        expect(
          (manager.prompts.single.single as AcpTextContent).text,
          'Please /deploy and check tests',
        );
      });

      test('scopes client commands to the start of the prompt and keeps '
          'same-named agent commands usable mid-prompt', () async {
        final manager = RecordingAcpSessionManager();
        final ran = <String>[];
        const agentResume = AcpAvailableCommand(
          name: 'resume',
          description: 'Agent resume',
        );
        final controller =
            _controller(
              manager,
              session: _session(commands: const [agentResume]),
            )..setClientCommands(const [
              resume,
            ], (command, _) => ran.add(command.name));
        addTearDown(controller.dispose);

        // Leading whitespace still resolves to the client command.
        controller.setText('  /res');
        expect(controller.slashCommands.single, same(resume));

        // Mid-prompt excludes the client command so the draft is never wiped,
        // while allowing the agent's own command to insert as text.
        controller.setText('please /res');
        expect(controller.slashCommands.single, same(agentResume));

        // Direct selection of the client command instance mid-prompt is ignored,
        // both while the slash picker is open and after it is dismissed.
        controller.selectSlashCommand(resume);
        expect(ran, isEmpty);
        expect(controller.text, 'please /res');

        controller
          ..dismissSlash()
          ..selectSlashCommand(resume);
        expect(ran, isEmpty);
        expect(controller.text, 'please /res');

        controller.selectSlashCommand(agentResume);
        expect(controller.text, 'please /resume ');
        expect(ran, isEmpty);

        expect(await controller.send(), isTrue);
        expect(ran, isEmpty);
        expect(
          (manager.prompts.single.single as AcpTextContent).text,
          'please /resume',
        );
      });

      test('suppresses slash autocomplete in shell mode and non-collapsed '
          'selections', () {
        final manager = RecordingAcpSessionManager();
        final controller =
            _controller(
                manager,
                session: _session(
                  commands: const [
                    AcpAvailableCommand(name: 'deploy', description: 'Deploy'),
                  ],
                ),
              )
              ..setShellCommandHandler((_, {required sendToAgent}) => true)
              ..setText('!ls /dep');
        addTearDown(controller.dispose);

        expect(controller.isShellCommandMode, isTrue);
        expect(controller.isSlashActive, isFalse);

        controller.setText('please /dep', selectionCollapsed: false);
        expect(controller.isSlashActive, isFalse);
        expect(controller.isSelectionCollapsed, isFalse);

        controller.setText('please /dep');
        expect(controller.isSlashActive, isTrue);
        expect(controller.isSelectionCollapsed, isTrue);
      });

      test('does not activate inside a multi-slash path or match mid-prompt '
          'tokens by description alone', () {
        final manager = RecordingAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(
            commands: const [
              AcpAvailableCommand(name: 'deploy', description: 'Deploy'),
              AcpAvailableCommand(
                name: 'model',
                description: 'Choose model options',
              ),
            ],
          ),
        );
        addTearDown(controller.dispose);

        controller.setText('open /dep/file.log', caret: 'open /dep'.length);
        expect(controller.isSlashActive, isFalse);

        controller.setText('note //comment', caret: 'note /'.length);
        expect(controller.isSlashActive, isFalse);

        // Description matching still works at the start of the prompt.
        controller.setText('/opt');
        expect(controller.slashCommands.map((c) => c.name), ['model']);

        // Mid-prompt tokens only match command names so ordinary words like
        // `/opt` do not hijack Enter for an unrelated command.
        controller.setText('check /opt');
        expect(controller.isSlashActive, isFalse);
      });
    });

    test('reports upload progress on the affected attachment', () async {
      final manager = RecordingAcpSessionManager();
      final gate = Completer<void>();
      final controller = _controller(
        manager,
        preparation: const AcpAttachmentPreparationService(
          limits: AcpAttachmentLimits(maxEmbeddedBytes: 1),
        ),
        uploaderBuilder: () => _GatedUploader(gate: gate),
        session: _session(embeddedContext: true),
      );
      addTearDown(controller.dispose);
      controller
        ..addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'big.txt',
            bytes: Uint8List.fromList('hello world'.codeUnits),
            mimeType: 'text/plain',
          ),
        )
        ..enableRemoteUploadFallback();

      final future = controller.send();
      await Future<void>.delayed(Duration.zero);
      expect(
        controller.attachments.single.status,
        AcpComposerAttachmentStatus.uploading,
      );
      expect(controller.attachments.single.progress, closeTo(0.5, 0.01));

      gate.complete();
      expect(await future, isTrue);
    });

    test(
      'cancelling during preparation retains input without an error',
      () async {
        final manager = RecordingAcpSessionManager();
        final gate = Completer<void>();
        final controller = _controller(
          manager,
          preparation: const AcpAttachmentPreparationService(
            limits: AcpAttachmentLimits(maxEmbeddedBytes: 1),
          ),
          uploaderBuilder: () => _GatedUploader(gate: gate),
          session: _session(embeddedContext: true),
        )..setText('draft');
        addTearDown(controller.dispose);
        controller
          ..addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'big.txt',
              bytes: Uint8List.fromList('hello world'.codeUnits),
              mimeType: 'text/plain',
            ),
          )
          ..enableRemoteUploadFallback();

        final future = controller.send();
        await Future<void>.delayed(Duration.zero);
        await controller.cancel();
        await Future<void>.delayed(Duration.zero);
        expect(controller.isEditable, isTrue);
        expect(await future, isFalse);
        expect(controller.text, 'draft');
        expect(controller.attachments, hasLength(1));
        expect(controller.error, isNull);
        await controller.cancel();
        expect(manager.cancelCount, 0);
        expect(manager.prompts, isEmpty);
        // Retrying cannot start a pile of uploads while this one is stuck.
        for (var i = 0; i < 3; i++) {
          expect(await controller.send(), isFalse);
        }
        controller.removeAttachment(controller.attachments.single.id);
        controller.setText('next');
        expect(controller.canSend, isTrue);
        controller.addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'second.txt',
            bytes: Uint8List.fromList([65]),
            mimeType: 'text/plain',
          ),
        );
        expect(controller.canSend, isFalse);
        gate.completeError(StateError('late upload failure'));
        await Future<void>.delayed(Duration.zero);
        expect(controller.error, isNull);
        expect(controller.text, 'next');
        expect(controller.attachments.single.candidate.name, 'second.txt');
        expect(await controller.send(), isTrue);
        expect(manager.prompts, hasLength(1));
      },
    );

    test('stop waiting for a local file without sending it later', () async {
      final manager = RecordingAcpSessionManager();
      final controller = _controller(
        manager,
        session: _session(embeddedContext: true),
      )..setText('keep this');
      addTearDown(controller.dispose);
      final source = StreamController<List<int>>();
      controller.addAttachment(
        AcpAttachmentCandidate.localFile(
          name: 'notes.txt',
          openRead: () => source.stream,
          sizeBytes: 4,
          mimeType: 'text/plain',
        ),
      );
      final pending = controller.send();
      source.add('test'.codeUnits);
      await Future<void>.delayed(Duration.zero);
      await controller.cancel();
      await Future<void>.delayed(Duration.zero);
      expect(controller.isEditable, isTrue);
      expect(await pending, isFalse);
      controller.removeAttachment(controller.attachments.single.id);
      controller.setText('new message');
      expect(await controller.send(), isTrue);
      await source.close();
      await Future<void>.delayed(Duration.zero);
      expect(
        (manager.prompts.single.single as AcpTextContent).text,
        'new message',
      );
      expect(controller.error, isNull);
    });

    test(
      'accepts a new draft while the submitted snapshot is active',
      () async {
        final manager = RecordingAcpSessionManager();
        final gate = Completer<void>();
        manager.promptGate = gate;
        final controller = _controller(manager)..setText('snapshot');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        expect(controller.isEditable, isTrue);
        controller
          ..updateSession(_session(promptStatus: AcpPromptStatus.streaming))
          ..setText('post-snapshot edit');
        expect(
          controller.addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'x.txt',
              bytes: Uint8List.fromList(<int>[1]),
            ),
          ),
          isTrue,
        );
        expect(controller.text, 'post-snapshot edit');
        expect(controller.attachments, hasLength(1));

        gate.complete();
        await Future<void>.delayed(Duration.zero);
        expect(controller.text, 'post-snapshot edit');
      },
    );

    test('does not mutate or notify after dispose mid-send', () async {
      final manager = RecordingAcpSessionManager();
      final gate = Completer<void>();
      manager.promptGate = gate;
      final controller = _controller(manager)..setText('hi');
      var notifications = 0;
      controller.addListener(() => notifications++);

      final future = controller.send();
      await Future<void>.delayed(Duration.zero);
      final countBeforeDispose = notifications;
      controller.dispose();
      gate.complete();

      // Completing the awaited prompt after dispose must not notify listeners
      // (which would throw on a disposed ChangeNotifier) or clear state.
      expect(await future, isTrue);
      expect(notifications, countBeforeDispose);
    });

    group('failed and stopped turns', () {
      test(
        'a confirmed failure restores the draft and offers a retry',
        () async {
          final manager = RecordingAcpSessionManager()
            ..throwOnPrompt = _agentError;
          final controller = _controller(manager)..setText('run the tests');
          addTearDown(controller.dispose);

          expect(await controller.send(), isTrue);
          await Future<void>.delayed(Duration.zero);
          expect(controller.text, 'run the tests');
          expect(controller.canRetryFailedPrompt, isTrue);
          expect(controller.turnRecovery, isNull);

          manager.throwOnPrompt = null;
          expect(await controller.retryFailedPrompt(), isTrue);
          await Future<void>.delayed(Duration.zero);
          expect(manager.prompts, hasLength(2));
          expect(
            (manager.prompts.last.single as AcpTextContent).text,
            'run the tests',
          );
          expect(controller.text, isEmpty);
          expect(controller.canRetryFailedPrompt, isFalse);
          expect(controller.error, isNull);
        },
      );

      test('a full local queue counts as a confirmed failure', () async {
        final manager = RecordingAcpSessionManager()
          ..throwOnPrompt = const AcpPromptQueueFullException();
        final controller = _controller(manager)..setText('later');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(controller.text, 'later');
        expect(controller.canRetryFailedPrompt, isTrue);
      });

      for (final (name, error) in <(String, Object)>[
        ('a closed connection', const AcpConnectionClosedException()),
        (
          'a timeout',
          AcpRequestTimeoutException(1, 'session/prompt', Duration.zero),
        ),
        ('an unknown error', StateError('lost')),
      ]) {
        test(
          '$name keeps the prompt out of the draft and offers no retry',
          () async {
            final manager = RecordingAcpSessionManager()..throwOnPrompt = error;
            final controller = _controller(manager)..setText('deploy');
            addTearDown(controller.dispose);

            expect(await controller.send(), isTrue);
            await Future<void>.delayed(Duration.zero);
            expect(controller.text, isEmpty);
            expect(controller.error, isNull);
            expect(controller.canRetryFailedPrompt, isFalse);
            expect(
              controller.turnRecovery?.kind,
              AcpTurnRecoveryKind.unconfirmed,
            );

            controller.editLastPrompt();
            expect(controller.text, 'deploy');
            expect(controller.turnRecovery, isNull);
            expect(manager.prompts, hasLength(1));
          },
        );
      }

      test(
        'every prompt whose answer was lost can be edited, oldest first',
        () async {
          final manager = RecordingAcpSessionManager();
          final gate = Completer<void>();
          manager
            ..promptGate = gate
            ..throwOnPrompt = const AcpConnectionClosedException();
          final controller = _controller(manager)..setText('first');
          addTearDown(controller.dispose);

          expect(await controller.send(), isTrue);
          controller.setText('second');
          expect(await controller.send(), isTrue);
          controller.setText('typed since');
          gate.complete();
          await Future<void>.delayed(Duration.zero);

          expect(controller.turnRecovery?.drafts, hasLength(2));
          controller.editLastPrompt();
          expect(controller.text, 'first\n\nsecond\n\ntyped since');
        },
      );

      test('a stopped last turn offers its prompt back for editing', () async {
        final manager = _StoppingAcpSessionManager([AcpStopReason.cancelled]);
        final controller = _controller(
          manager,
          session: _session(embeddedContext: true),
        )..setText('refactor it');
        addTearDown(controller.dispose);
        controller.addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'notes.txt',
            bytes: Uint8List.fromList('notes'.codeUnits),
          ),
        );

        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(controller.text, isEmpty);
        expect(controller.turnRecovery?.kind, AcpTurnRecoveryKind.cancelled);
        expect(controller.canRetryFailedPrompt, isFalse);

        controller.editLastPrompt();
        expect(controller.text, 'refactor it');
        expect(controller.attachments.single.name, 'notes.txt');
        expect(controller.turnRecovery, isNull);
      });

      test('only the latest submission offers a stopped prompt', () async {
        // The first prompt is stopped, but a newer one was sent after it.
        final manager = _StoppingAcpSessionManager([
          AcpStopReason.cancelled,
          AcpStopReason.endTurn,
        ]);
        final gate = Completer<void>();
        manager.promptGate = gate;
        final controller = _controller(manager)..setText('first');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        controller.setText('second');
        expect(await controller.send(), isTrue);
        gate.complete();
        await Future<void>.delayed(Duration.zero);

        expect(controller.turnRecovery, isNull);
      });

      test('sending a new prompt or dismissing clears the offer', () async {
        final manager = _StoppingAcpSessionManager([AcpStopReason.cancelled]);
        final controller = _controller(manager)..setText('one');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(controller.turnRecovery, isNotNull);
        controller.dismissTurnRecovery();
        expect(controller.turnRecovery, isNull);

        manager.stopReasons = [AcpStopReason.endTurn];
        controller.setText('two');
        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(controller.turnRecovery, isNull);
      });
    });

    group('prompt failure outcomes', () {
      test(
        'a prompt that was never sent returns to the draft with Retry',
        () async {
          final manager = RecordingAcpSessionManager()
            ..throwOnPrompt = const AcpPromptNotSentException();
          final controller = _controller(manager)..setText('queued work');
          addTearDown(controller.dispose);

          expect(await controller.send(), isTrue);
          await Future<void>.delayed(Duration.zero);
          expect(controller.text, 'queued work');
          expect(controller.canRetryFailedPrompt, isTrue);
          expect(controller.turnRecovery, isNull);
        },
      );

      test(
        'an agent error after the turn started offers Edit, not Retry',
        () async {
          final manager = RecordingAcpSessionManager()
            ..throwOnPrompt = const AcpPromptFailedMidTurnException(
              _agentError,
            );
          final controller = _controller(manager)..setText('migrate');
          addTearDown(controller.dispose);

          expect(await controller.send(), isTrue);
          await Future<void>.delayed(Duration.zero);
          expect(controller.text, isEmpty);
          expect(controller.canRetryFailedPrompt, isFalse);
          expect(
            controller.turnRecovery?.kind,
            AcpTurnRecoveryKind.failedMidTurn,
          );
          controller.editLastPrompt();
          expect(controller.text, 'migrate');
        },
      );

      test('a lost prompt survives sending another one', () async {
        final manager = RecordingAcpSessionManager()
          ..throwOnPrompt = const AcpConnectionClosedException();
        final controller = _controller(manager)..setText('deploy');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);

        manager.throwOnPrompt = null;
        controller.setText('continue');
        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);

        expect(controller.turnRecovery?.kind, AcpTurnRecoveryKind.unconfirmed);
        expect(controller.turnRecovery?.drafts.single.text, 'deploy');
      });

      test(
        'a lost answer is withdrawn once its reattached turn finishes',
        () async {
          final manager = RecordingAcpSessionManager()
            ..throwOnPrompt = const AcpConnectionClosedException();
          final controller = _controller(
            manager,
            session: _session(promptStatus: AcpPromptStatus.streaming),
          )..setText('long build');
          addTearDown(controller.dispose);
          expect(await controller.send(), isTrue);
          await Future<void>.delayed(Duration.zero);
          expect(controller.turnRecovery, isNotNull);

          // The failing turn's own settling is not a reattached turn finishing.
          controller.updateSession(_session());
          expect(controller.turnRecovery, isNotNull);
          controller.updateSession(
            _session(
              status: AcpConnectionStatus.detached,
              promptStatus: AcpPromptStatus.streaming,
            ),
          );
          expect(controller.turnRecovery, isNotNull);
          controller.updateSession(
            _session(promptStatus: AcpPromptStatus.streaming),
          );
          expect(controller.turnRecovery, isNotNull);
          controller.updateSession(_session());
          expect(controller.turnRecovery, isNull);
        },
      );

      group('when a reattached lost turn ends', () {
        Future<AcpComposerController> twoLost() async {
          final manager = RecordingAcpSessionManager()
            ..throwOnPrompt = const AcpConnectionClosedException();
          final controller = _controller(
            manager,
            session: _session(promptStatus: AcpPromptStatus.streaming),
          )..setText('older X');
          addTearDown(controller.dispose);
          expect(await controller.send(), isTrue);
          await Future<void>.delayed(Duration.zero);
          controller.setText('newer A');
          expect(await controller.send(), isTrue);
          await Future<void>.delayed(Duration.zero);
          expect(controller.turnRecovery?.drafts, hasLength(2));
          // Reattach: the host is still running A's turn.
          controller
            ..updateSession(
              _session(
                status: AcpConnectionStatus.detached,
                promptStatus: AcpPromptStatus.streaming,
              ),
            )
            ..updateSession(_session(promptStatus: AcpPromptStatus.streaming));
          return controller;
        }

        List<String>? offered(AcpComposerController controller) =>
            controller.turnRecovery?.drafts.map((draft) => draft.text).toList();

        test('only its own draft is withdrawn', () async {
          final controller = await twoLost();
          controller.updateSession(_session());
          expect(offered(controller), ['older X']);
        });

        test('stopping it keeps every draft', () async {
          final controller = await twoLost();
          controller
            ..updateSession(_session(promptStatus: AcpPromptStatus.cancelling))
            ..updateSession(_session());
          expect(offered(controller), ['older X', 'newer A']);
        });

        test('a relaunch onto another session keeps every draft', () async {
          final controller = await twoLost();
          final relaunched = _session().copyWith(
            key: AcpSessionKey.of(
              hostId: 1,
              providerId: 'copilot',
              bridgeId: 'new-bridge',
              acpSessionId: 'session',
            ),
          );
          controller.updateSession(relaunched);
          expect(offered(controller), ['older X', 'newer A']);
        });
      });

      test('several prompts that never left come back in send order', () async {
        final manager = RecordingAcpSessionManager();
        final gate = Completer<void>();
        manager
          ..promptGate = gate
          ..throwOnPrompt = const AcpPromptNotSentException();
        final controller = _controller(manager)..setText('B');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        controller.setText('C');
        expect(await controller.send(), isTrue);
        gate.complete();
        await Future<void>.delayed(Duration.zero);
        expect(controller.text, 'B\n\nC');
      });

      test('a prompt left in the host\'s queue when its chat closed does '
          'not come back', () async {
        final manager = RecordingAcpSessionManager();
        final gate = Completer<void>();
        manager
          ..promptGate = gate
          ..throwOnPrompt = const AcpPromptStaysQueuedException();
        final controller = _controller(manager)..setText('B');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        gate.complete();
        await Future<void>.delayed(Duration.zero);
        // The host still sends it: restoring it would send it twice.
        expect(controller.text, isEmpty);
        expect(controller.error, isNull);
        expect(controller.turnRecovery, isNull);
      });

      test('a prompt refused at once still comes back after an earlier one '
          'refused later', () async {
        final manager = RecordingAcpSessionManager();
        final gate = Completer<void>();
        manager
          ..promptGate = gate
          ..throwOnPrompt = const AcpPromptNotSentException();
        final controller = _controller(manager)..setText('B');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        // C overflows the local queue and is refused before B fails.
        manager
          ..promptGate = null
          ..throwOnPrompt = const AcpPromptQueueFullException();
        controller.setText('C');
        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(controller.text, 'C');

        manager.throwOnPrompt = const AcpPromptNotSentException();
        gate.complete();
        await Future<void>.delayed(Duration.zero);
        expect(controller.text, 'B\n\nC');
        expect(controller.canRetryFailedPrompt, isTrue);
      });

      test('lost prompts are offered in send order', () async {
        final manager = RecordingAcpSessionManager();
        final gate = Completer<void>();
        manager
          ..promptGate = gate
          ..throwOnPrompt = const AcpConnectionClosedException();
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('first');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        manager.promptGate = null;
        controller.setText('second');
        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);
        gate.complete();
        await Future<void>.delayed(Duration.zero);
        expect(controller.turnRecovery?.drafts.map((draft) => draft.text), [
          'first',
          'second',
        ]);
      });

      test('removing an attachment between refused prompts is safe', () async {
        final manager = RecordingAcpSessionManager();
        final firstGate = Completer<void>();
        final secondGate = Completer<void>();
        manager
          ..promptGate = firstGate
          ..throwOnPrompt = const AcpPromptNotSentException();
        final controller = _controller(
          manager,
          session: _session(embeddedContext: true),
        )..setText('B');
        addTearDown(controller.dispose);
        controller.addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'b.txt',
            bytes: Uint8List.fromList('notes'.codeUnits),
            mimeType: 'text/plain',
          ),
        );
        expect(await controller.send(), isTrue);
        manager.promptGate = secondGate;
        controller.setText('C');
        expect(await controller.send(), isTrue);

        // B is refused and restored, then the user removes its attachment
        // before C is refused too.
        firstGate.complete();
        await Future<void>.delayed(Duration.zero);
        expect(controller.text, 'B');
        controller.removeAttachment(controller.attachments.single.id);
        secondGate.complete();
        await Future<void>.delayed(Duration.zero);

        expect(controller.text, 'B\n\nC');
        expect(controller.attachments, isEmpty);
      });

      test('refused prompts with too many attachments together are not '
          'offered for retry', () async {
        final manager = RecordingAcpSessionManager();
        final gate = Completer<void>();
        manager
          ..promptGate = gate
          ..throwOnPrompt = const AcpPromptNotSentException();
        final controller = _controller(
          manager,
          preparation: const AcpAttachmentPreparationService(
            limits: AcpAttachmentLimits(maxCount: 1),
          ),
          session: _session(embeddedContext: true),
        );
        addTearDown(controller.dispose);
        AcpAttachmentCandidate file(String name) =>
            AcpAttachmentCandidate.memory(
              name: name,
              bytes: Uint8List.fromList('notes'.codeUnits),
              mimeType: 'text/plain',
            );
        controller
          ..setText('A')
          ..addAttachment(file('a.txt'));
        expect(await controller.send(), isTrue);
        controller
          ..setText('B')
          ..addAttachment(file('b.txt'));
        expect(await controller.send(), isTrue);
        gate.complete();
        await Future<void>.delayed(Duration.zero);

        // Each prompt fitted alone; together they do not, so Retry would fail.
        expect(controller.text, 'A\n\nB');
        expect(controller.attachments.map((a) => a.name), ['a.txt', 'b.txt']);
        expect(controller.canRetryFailedPrompt, isFalse);
        expect(controller.error?.kind, AcpComposerErrorKind.attachment);

        controller.removeAttachment(controller.attachments.last.id);
        expect(controller.error?.kind, AcpComposerErrorKind.send);
        expect(controller.canRetryFailedPrompt, isTrue);
      });

      test('editing keeps prompts whose attachments would not fit', () async {
        final manager = RecordingAcpSessionManager()
          ..throwOnPrompt = const AcpConnectionClosedException();
        final controller = _controller(
          manager,
          preparation: const AcpAttachmentPreparationService(
            limits: AcpAttachmentLimits(maxCount: 2),
          ),
          session: _session(embeddedContext: true),
        )..setText('with files');
        addTearDown(controller.dispose);
        AcpAttachmentCandidate file(String name) =>
            AcpAttachmentCandidate.memory(
              name: name,
              bytes: Uint8List.fromList('notes'.codeUnits),
              mimeType: 'text/plain',
            );
        controller
          ..addAttachment(file('a.txt'))
          ..addAttachment(file('b.txt'));
        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(controller.turnRecovery, isNotNull);

        controller
          ..addAttachment(file('c.txt'))
          ..editLastPrompt();
        expect(controller.turnRecovery, isNotNull);
        expect(controller.attachments, hasLength(1));
        expect(controller.error?.kind, AcpComposerErrorKind.attachment);

        controller
          ..removeAttachment(controller.attachments.single.id)
          ..editLastPrompt();
        expect(controller.turnRecovery, isNull);
        expect(controller.attachments.map((a) => a.name), ['a.txt', 'b.txt']);
        expect(controller.text, 'with files');
        expect(controller.error, isNull);
      });

      test('a stopped prompt joins an earlier lost one on offer', () async {
        final manager = _StoppingAcpSessionManager([AcpStopReason.cancelled])
          ..throwOnPrompt = const AcpConnectionClosedException();
        final controller = _controller(manager)..setText('lost one');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);

        manager.throwOnPrompt = null;
        controller.setText('stopped one');
        expect(await controller.send(), isTrue);
        await Future<void>.delayed(Duration.zero);

        final recovery = controller.turnRecovery!;
        expect(recovery.kind, AcpTurnRecoveryKind.unconfirmed);
        expect(recovery.drafts.map((draft) => draft.text), [
          'lost one',
          'stopped one',
        ]);
      });
    });

    group('queued prompt cancel and in-place edit', () {
      test('cancelling a queued prompt removes it quietly without error or '
          'restoring text', () async {
        final manager = QueuedAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('queued follow up');
        addTearDown(controller.dispose);

        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;
        controller.setText('typing next draft');

        expect(controller.cancelQueuedPrompt(queuedId), isTrue);
        await Future<void>.delayed(Duration.zero);

        expect(manager.queued, isEmpty);
        expect(controller.text, 'typing next draft');
        expect(controller.error, isNull);
        expect(controller.turnRecovery, isNull);
      });

      test('editing a queued prompt replaces it in-place, stashes and restores '
          'the unsent draft, and updates turn recovery', () async {
        final manager = QueuedAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(
            promptStatus: AcpPromptStatus.streaming,
            embeddedContext: true,
          ),
        );
        addTearDown(controller.dispose);

        final att = AcpAttachmentCandidate.memory(
          name: 'spec.txt',
          bytes: Uint8List.fromList('hello'.codeUnits),
          mimeType: 'text/plain',
        );
        controller
          ..setText('original queued')
          ..addAttachment(att);
        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;
        expect(manager.promptCount, 1);

        // User starts typing another unsent draft before deciding to edit.
        controller.setText('unrelated draft');
        expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
        expect(controller.isEditingQueuedPrompt, isTrue);
        expect(controller.editingQueuedMessageId, queuedId);
        expect(manager.editingId, queuedId);
        expect(controller.text, 'original queued');
        expect(controller.attachments.map((a) => a.name), ['spec.txt']);
        // draftSnapshot still exposes the stashed unsent draft.
        expect(controller.draftSnapshot.text, 'unrelated draft');

        // Edit the queued text and save; it replaces the old queued message
        // instead of calling prompt() again.
        controller.setText('edited queued');
        expect(await controller.send(), isTrue);
        expect(manager.promptCount, 1);
        expect(manager.replacements, hasLength(1));
        expect(manager.replacements.single.id, queuedId);
        expect(
          manager.replacements.single.content
              .whereType<AcpTextContent>()
              .single
              .text,
          'edited queued',
        );
        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(manager.editingId, isNull);
        // The stashed draft is restored cleanly.
        expect(controller.text, 'unrelated draft');
        expect(controller.attachments, isEmpty);

        // If the replaced prompt later ends as cancelled mid-turn, recovery
        // offers the edited text, not the stale original.
        manager.queued[queuedId]!.completer.complete(
          const AcpPromptResult(stopReason: AcpStopReason.cancelled),
        );
        await Future<void>.delayed(Duration.zero);
        expect(controller.turnRecovery?.drafts.single.text, 'edited queued');
      });

      test('cancelling edit restores the stashed draft and releases the edit '
          'hold', () async {
        final manager = QueuedAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('queued one');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;

        controller.setText('my draft');
        expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
        controller
          ..setText('discarded edit')
          ..cancelEditingQueuedPrompt();

        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(manager.editingId, isNull);
        expect(manager.endedEditingIds, [queuedId]);
        expect(manager.replacements, isEmpty);
        expect(controller.text, 'my draft');
      });

      test('cancelling the queued prompt being edited exits edit mode and '
          'restores the stashed draft', () async {
        final manager = QueuedAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('queued one');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;

        controller.setText('my draft');
        expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
        expect(controller.cancelQueuedPrompt(queuedId), isTrue);
        await Future<void>.delayed(Duration.zero);

        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(controller.text, 'my draft');
        expect(controller.error, isNull);
      });

      test('disposing while editing releases the edit hold', () async {
        final manager = QueuedAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('queued one');
        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;

        expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
        controller.dispose();
        expect(manager.editingId, isNull);
        expect(manager.endedEditingIds, [queuedId]);
      });

      test('editing a queued prompt not sent by this composer preserves '
          'non-text blocks', () async {
        final manager = QueuedAcpSessionManager();
        const image = AcpImageContent(data: 'AQ==', mimeType: 'image/png');
        const externalId = 'local-user-external';
        manager.queued[externalId] = (
          content: const [AcpTextContent('from elsewhere'), image],
          completer: Completer<AcpPromptResult>(),
        );
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        );
        addTearDown(controller.dispose);

        expect(controller.beginEditingQueuedPrompt(externalId), isTrue);
        expect(controller.text, 'from elsewhere');
        controller.setText('updated text');
        expect(await controller.send(), isTrue);

        expect(manager.replacements, hasLength(1));
        expect(manager.replacements.single.content, hasLength(2));
        expect(
          (manager.replacements.single.content[0] as AcpTextContent).text,
          'updated text',
        );
        expect(manager.replacements.single.content[1], same(image));
      });

      test('leading ! does not trigger shell mode while editing a queued '
          'prompt', () async {
        final manager = QueuedAcpSessionManager();
        var shellRan = false;
        final controller = AcpComposerController(
          manager: manager,
          sessionKey: _key(),
          initialSession: _session(promptStatus: AcpPromptStatus.streaming),
          onShellCommand: (_, {required sendToAgent}) {
            shellRan = true;
            return true;
          },
        )..setText('queued one');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;

        expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
        controller.setText('!not a shell command');
        expect(controller.isShellCommandMode, isFalse);
        expect(await controller.send(), isTrue);
        expect(shellRan, isFalse);
        expect(
          (manager.replacements.single.content.single as AcpTextContent).text,
          '!not a shell command',
        );
      });

      test('client slash commands are excluded from the picker and blocked '
          'while editing a queued prompt', () async {
        final manager = QueuedAcpSessionManager();
        var clientRan = false;
        const resume = AcpAvailableCommand(
          name: 'resume',
          description: 'Resume session',
        );
        const review = AcpAvailableCommand(
          name: 'review',
          description: 'Review diff',
        );
        final controller =
            _controller(
                manager,
                session: _session(
                  promptStatus: AcpPromptStatus.streaming,
                  commands: const [review],
                ),
              )
              ..setClientCommands(const [resume], (_, _) => clientRan = true)
              ..setText('queued one');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;

        expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
        controller.setText('/re');
        expect(controller.slashCommands.map((c) => c.name), ['review']);

        // Direct selection of a client command is also blocked in edit mode.
        controller.selectSlashCommand(resume);
        expect(clientRan, isFalse);
        expect(controller.text, '/re');
        expect(controller.isEditingQueuedPrompt, isTrue);

        // Agent slash commands still insert normally.
        controller.selectSlashCommand(review);
        expect(controller.text, '/review ');
        expect(controller.isEditingQueuedPrompt, isTrue);
      });

      test('an unrelated refused prompt restores into the stashed draft '
          'without polluting the queued edit buffer', () async {
        final manager = QueuedAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(
            promptStatus: AcpPromptStatus.streaming,
            embeddedContext: true,
          ),
        );
        addTearDown(controller.dispose);

        final fileA = AcpAttachmentCandidate.memory(
          name: 'a.txt',
          bytes: Uint8List.fromList('alpha'.codeUnits),
          mimeType: 'text/plain',
        );
        controller
          ..setText('active A')
          ..addAttachment(fileA);
        expect(await controller.send(), isTrue);
        final idA = manager.queued.keys.first;

        controller.setText('queued B');
        expect(await controller.send(), isTrue);
        final idB = manager.queued.keys.last;

        // User starts typing an unrelated draft, then edits queued B.
        controller.setText('typed later');
        expect(controller.beginEditingQueuedPrompt(idB), isTrue);
        controller.setText('queued B edited');

        // Active prompt A is refused while user is editing B.
        manager.queued
            .remove(idA)!
            .completer
            .completeError(const AcpPromptNotSentException());
        await Future<void>.delayed(Duration.zero);

        // B's edit buffer stays untouched; A is restored into the stashed
        // draft ahead of the typed draft.
        expect(controller.text, 'queued B edited');
        expect(controller.attachments, isEmpty);
        expect(controller.draftSnapshot.text, 'active A\n\ntyped later');
        expect(
          controller.draftSnapshot.attachments.map((a) => a.candidate.name),
          ['a.txt'],
        );

        // Saving B replaces B cleanly and surfaces A + typed draft + retry.
        expect(await controller.send(), isTrue);
        expect(
          (manager.replacements.single.content.single as AcpTextContent).text,
          'queued B edited',
        );
        expect(controller.text, 'active A\n\ntyped later');
        expect(controller.attachments.map((a) => a.name), ['a.txt']);
        expect(controller.error?.kind, AcpComposerErrorKind.send);
        expect(controller.canRetryFailedPrompt, isTrue);

        // Re-editing B and cancelling still preserves A + typed draft.
        expect(controller.beginEditingQueuedPrompt(idB), isTrue);
        controller.cancelEditingQueuedPrompt();
        expect(controller.text, 'active A\n\ntyped later');
        expect(controller.attachments.map((a) => a.name), ['a.txt']);
      });

      test('writer takeover while Save edit prepares attachments retains the '
          'recovered edits and stashed draft', () async {
        final manager = QueuedAcpSessionManager();
        final uploadGate = Completer<void>();
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
          uploaderBuilder: () => _GatedUploader(gate: uploadGate),
        )..setText('queued B');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        final idB = manager.queued.keys.single;

        controller.setText('stashed draft');
        expect(controller.beginEditingQueuedPrompt(idB), isTrue);
        final file = AcpAttachmentCandidate.memory(
          name: 'report.bin',
          bytes: Uint8List.fromList([1, 2, 3, 4]),
          mimeType: 'application/octet-stream',
        );
        controller
          ..setText('edited B')
          ..addAttachment(file)
          ..enableRemoteUploadFallback();

        final saveFuture = controller.send();
        await Future<void>.delayed(Duration.zero);
        expect(
          controller.attachments.single.status,
          AcpComposerAttachmentStatus.uploading,
        );
        expect(controller.attachments.single.progress, 0.5);

        // Another device takes the chat while Save edit awaits upload.
        manager.queued
            .remove(idB)!
            .completer
            .completeError(
              const AcpInputHeldElsewhereException(
                delivery: AcpInputDelivery.notSent,
              ),
            );
        await Future<void>.delayed(Duration.zero);

        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(controller.text, 'edited B\n\nstashed draft');
        expect(controller.attachments.map((a) => a.name), ['report.bin']);
        expect(
          controller.attachments.single.status,
          AcpComposerAttachmentStatus.ready,
        );
        expect(controller.attachments.single.progress, isNull);
        expect(controller.error?.message, contains('Another device'));

        // Preparation now finishes; it must NOT clear the recovered draft or
        // leave stale upload progress behind.
        uploadGate.complete();
        expect(await saveFuture, isFalse);
        expect(controller.text, 'edited B\n\nstashed draft');
        expect(controller.attachments.map((a) => a.name), ['report.bin']);
        expect(
          controller.attachments.single.status,
          AcpComposerAttachmentStatus.ready,
        );
        expect(controller.attachments.single.progress, isNull);
        expect(controller.error?.message, contains('Another device'));
      });

      test('writer takeover preserves edits for an untracked queued prompt '
          'from a reopened chat', () async {
        final manager = QueuedAcpSessionManager();
        const externalId = 'monkeyssh-user-reopened';
        manager.queued[externalId] = (
          content: const [AcpTextContent('from previous composer')],
          completer: Completer<AcpPromptResult>(),
        );
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('stashed draft');
        addTearDown(controller.dispose);

        expect(controller.beginEditingQueuedPrompt(externalId), isTrue);
        controller.setText('edited after reopen');

        // Another device takes input, removing the queued prompt from the
        // session timeline.
        manager.queued.remove(externalId);
        controller.updateSession(
          _session(status: AcpConnectionStatus.detached).copyWith(
            attached: false,
            transportState: const MonkeyMuxAcpTransportState(
              bridgeId: 'bridge',
              status: MonkeyMuxAcpTransportStatus.heldElsewhere,
              lastDeliveredSequence: 0,
            ),
          ),
        );

        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(controller.text, 'edited after reopen\n\nstashed draft');
        expect(controller.error?.message, contains('Another device'));
        expect(controller.canRetryFailedPrompt, isFalse);
      });

      // The session as it is once the host has sent the queued prompt
      // [messageId]: in the conversation, no longer waiting.
      AcpSessionState sent(String messageId, String text) =>
          _session(promptStatus: AcpPromptStatus.streaming).copyWith(
            timeline: AcpTimeline(
              entries: [
                AcpMessageEntry(
                  role: AcpMessageRole.user,
                  order: 0,
                  messageId: messageId,
                  content: [AcpTextContent(text)],
                ),
              ],
            ),
          );

      test('a queued prompt the host sent while it was open here leaves '
          'edit mode, and what the user changed stays in the draft', () async {
        final manager = QueuedAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('queued one');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;

        controller.setText('my draft');
        expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
        // Nothing has been sent yet: the prompt still waits.
        controller
          ..setText('queued one, changed')
          ..updateSession(
            _session(promptStatus: AcpPromptStatus.streaming).copyWith(
              editingQueuedMessageId: queuedId,
              timeline: AcpTimeline(
                // The turn it waits behind.
                entries: [
                  AcpMessageEntry(
                    role: AcpMessageRole.user,
                    order: 0,
                    messageId: 'monkeyssh-user-earlier',
                    content: const [AcpTextContent('earlier')],
                  ),
                ],
                queuedPrompts: [
                  AcpMessageEntry(
                    role: AcpMessageRole.user,
                    order: 0,
                    messageId: queuedId,
                    queued: true,
                    content: const [AcpTextContent('queued one')],
                  ),
                ],
              ),
            ),
          );
        expect(controller.isEditingQueuedPrompt, isTrue);
        expect(controller.text, 'queued one, changed');

        manager
          ..queued.remove(queuedId)
          ..editingId = null;
        controller.updateSession(sent(queuedId, 'queued one'));

        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(controller.text, 'queued one, changed\n\nmy draft');
        expect(controller.error?.message, contains('could no longer'));

        // The edit is a draft like any other: sending it queues a new
        // prompt, and replaces nothing.
        expect(await controller.send(), isTrue);
        expect(manager.replacements, isEmpty);
        expect(
          (manager.prompts.last.single as AcpTextContent).text,
          'queued one, changed\n\nmy draft',
        );
      });

      test('a queued prompt the host sent while it was open here, and that '
          'the user had not changed, is not kept as a draft', () async {
        final manager = QueuedAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('queued one');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;

        controller.setText('my draft');
        expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
        manager
          ..queued.remove(queuedId)
          ..editingId = null;
        controller.updateSession(sent(queuedId, 'queued one'));

        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(controller.text, 'my draft');
        expect(controller.error, isNull);
      });

      test('a prompt queued on another device, sent by the host while it '
          'was open here, leaves what the user changed in the draft', () async {
        final manager = QueuedAcpSessionManager();
        const externalId = 'monkeyssh-user-q-elsewhere';
        manager.queued[externalId] = (
          content: const [AcpTextContent('from the other device')],
          completer: Completer<AcpPromptResult>(),
        );
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('my draft');
        addTearDown(controller.dispose);

        expect(controller.beginEditingQueuedPrompt(externalId), isTrue);
        controller.setText('from the other device, changed');
        manager
          ..queued.remove(externalId)
          ..editingId = null;
        controller.updateSession(sent(externalId, 'from the other device'));

        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(controller.text, 'from the other device, changed\n\nmy draft');
        expect(controller.error?.message, contains('could no longer'));
      });

      test('saving an edit to a prompt that was sent meanwhile keeps the '
          'edit as a draft', () async {
        final manager = QueuedAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('queued one');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;

        controller.setText('my draft');
        expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
        controller.setText('queued one, changed');
        // Sent, and the session has yet to say so.
        manager.queued.remove(queuedId);

        expect(await controller.send(), isFalse);
        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(controller.text, 'queued one, changed\n\nmy draft');
        expect(controller.error?.message, contains('could no longer'));
        expect(manager.replacements, isEmpty);
      });

      test('an edit the session sends as it is saved is not taken for a '
          'prompt sent before the edit', () async {
        final manager = _SendsOnReplaceManager();
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('queued one');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;

        controller.setText('my draft');
        expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
        controller.setText('queued one, changed');
        manager.onReplaced = () =>
            controller.updateSession(sent(queuedId, 'queued one, changed'));

        expect(await controller.send(), isTrue);
        expect(manager.replacements, hasLength(1));
        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(controller.text, 'my draft');
        expect(controller.error, isNull);

        // The same of a prompt this composer did not queue.
        const externalId = 'monkeyssh-user-q-elsewhere';
        manager.queued[externalId] = (
          content: const [AcpTextContent('from the other device')],
          completer: Completer<AcpPromptResult>(),
        );
        expect(controller.beginEditingQueuedPrompt(externalId), isTrue);
        controller.setText('from the other device, changed');
        manager.onReplaced = () => controller.updateSession(
          sent(externalId, 'from the other device, changed'),
        );
        expect(await controller.send(), isTrue);
        expect(manager.replacements, hasLength(2));
        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(controller.text, 'my draft');
        expect(controller.error, isNull);

        // A save that is over no longer stands in the way: the host sends
        // the next prompt while it is open.
        manager.onReplaced = null;
        controller.setText('queued three');
        expect(await controller.send(), isTrue);
        final thirdId = manager.queued.keys.single;
        expect(controller.beginEditingQueuedPrompt(thirdId), isTrue);
        controller.setText('queued three, changed');
        manager.queued.remove(thirdId);
        controller.updateSession(sent(thirdId, 'queued three'));
        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(controller.text, 'queued three, changed');
      });

      test('a file added to a queued prompt the host then sent stays in the '
          'draft with it', () async {
        final manager = QueuedAcpSessionManager();
        final controller = _controller(
          manager,
          session: _session(promptStatus: AcpPromptStatus.streaming),
        )..setText('queued one');
        addTearDown(controller.dispose);
        expect(await controller.send(), isTrue);
        final queuedId = manager.queued.keys.single;

        expect(controller.beginEditingQueuedPrompt(queuedId), isTrue);
        controller.addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'report.bin',
            bytes: Uint8List.fromList([1, 2, 3, 4]),
            mimeType: 'application/octet-stream',
          ),
        );
        manager.queued.remove(queuedId);
        controller.updateSession(sent(queuedId, 'queued one'));

        expect(controller.isEditingQueuedPrompt, isFalse);
        expect(controller.text, 'queued one');
        expect(controller.attachments.map((a) => a.name), ['report.bin']);
        expect(controller.error?.message, contains('could no longer'));
      });
    });
  });
}
