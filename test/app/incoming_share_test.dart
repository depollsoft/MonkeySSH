import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/services/acp_attachment_service.dart';
import 'package:monkeyssh/domain/services/acp_photo_copies.dart';
import 'package:monkeyssh/presentation/controllers/acp_composer_controller.dart';
import 'package:monkeyssh/presentation/models/incoming_share.dart';

import '../support/fake_acp_session_manager.dart';

void main() {
  group('incoming shares', () {
    test(
      'share preview bounds even one large grapheme and keeps its payload',
      () {
        final cluster = 'x${'\u0301' * 10000}';
        final item = IncomingShare.decode({'text': 'ok $cluster'});
        expect(item.summary, 'ok…');
        expect(item.text, 'ok $cluster');
        expect(IncomingShare.decode({'text': cluster}).summary, 'Shared text');
      },
    );

    test('limits bytes and rejects paths and composer control types', () {
      for (final name in [
        '..',
        '../oops',
        r'..\oops',
        'C:bad',
        '\u202eexe',
        'a\n',
      ]) {
        expect(
          () => IncomingShare.decode({'name': name, 'bytes': Uint8List(1)}),
          throwsFormatException,
          reason: name,
        );
      }
      expect(
        () => IncomingShare.decode({'text': 'é' * 32769}),
        throwsFormatException,
      );
      expect(
        () => IncomingShare.decode({
          'name': 'photo.png',
          'bytes': Uint8List(kAcpAttachmentImageDisplayMaxBytes + 1),
        }),
        throwsFormatException,
      );
      final item = IncomingShare.decode({
        'name': 'data',
        'bytes': Uint8List(1),
        'mime': kAcpPastedTextMimeType,
      });
      expect(item.attachment!.isPastedText, isFalse);
    });

    test('summaries bound spoken text and hide private URL components', () {
      String preview(String text) =>
          IncomingShare.decode({'text': text}).summary;
      expect(
        preview('https://example.org/private?code=demo#test'),
        'example.org',
      );
      expect(
        preview('See (https://example.org/private?key=secret)'),
        'Shared link',
      );
      expect(preview('More\nHTTPS://example.org/private'), 'Shared link');
      expect(preview('mailto:demo@example.org?body=private'), 'Shared link');
      expect(preview('data:text/plain,private'), 'Shared link');
      expect(
        preview('Contact (mailto:demo@example.org?body=private)'),
        'Shared link',
      );
      expect(preview('See [data:text/plain,private]'), 'Shared link');
      expect(preview('春' * 6000), '${'春' * 80}…');
      expect(preview('\u202eabc\u2067'), 'abc');
    });

    test('normalizes screenshot times to portable file names', () {
      expect(
        IncomingShare.decode({
          'name': ' Screen 12:34.png ',
          'bytes': Uint8List(1),
        }).attachment?.name,
        'Screen 12_34.png',
      );
    });

    test(
      'only a confirmed reconnect can move an agent share to a new bridge',
      () {
        AcpSessionKey key(String id, {String bridge = 'b', int host = 3}) =>
            AcpSessionKey.of(
              hostId: host,
              providerId: 'agent',
              bridgeId: bridge,
              acpSessionId: id,
            );
        expect(ShareDestination.agent(key('')).matches(key('ready')), isFalse);
        final target = ShareDestination.agent(key('ready'));
        expect(target.matches(key('ready')), isTrue);
        final newBridge = key('ready', bridge: 'other');
        expect(target.matches(newBridge), isFalse);
        expect(
          target.reconnected(key('ready'), newBridge)?.matches(newBridge),
          isTrue,
        );
        expect(target.reconnected(key('ready'), key('sibling')), isNull);
        expect(target.reconnected(key('other'), newBridge), isNull);
        expect(target.matches(key('ready', host: 4)), isFalse);
        expect(
          ShareDestination.agent(key('ready')).matches(key('other')),
          isFalse,
        );
      },
    );

    test(
      'incompatible or over-limit shares leave the whole existing draft intact',
      () {
        final manager = FakeAcpSessionManager();
        addTearDown(manager.dispose);
        final composer = AcpComposerController(
          manager: manager,
          sessionKey: fakeAcpKey(),
          initialSession: fakeAcpSession(),
          preparationService: const AcpAttachmentPreparationService(
            limits: AcpAttachmentLimits(maxTotalBytes: 5, maxCount: 2),
          ),
        )..setText('draft');
        addTearDown(composer.dispose);
        final image = IncomingShare.decode({
          'name': 'screen.png',
          'bytes': Uint8List(3),
        }).attachment!;
        expect(composer.appendShare('caption', image), isFalse);
        expect(composer.attachments, isEmpty);
        composer.updateSession(
          fakeAcpSession(
            capabilities: const AcpAgentCapabilities(
              prompt: AcpPromptCapabilities(image: true),
            ),
          ),
        );
        expect(composer.appendShare('', image), isTrue);
        expect(composer.appendShare('caption', image), isFalse);
        expect(composer.text, 'draft');
        expect(composer.attachments.single.candidate, same(image));
        expect(AcpPhotoCopies.workOn(image), isNotNull);
        final tiny = IncomingShare.decode({
          'name': 'a.png',
          'bytes': Uint8List(1),
        }).attachment!;
        expect(composer.appendShare('', tiny), isTrue);
        expect(composer.appendShare('caption', tiny), isFalse);
        expect(composer.text, 'draft');
      },
    );

    test(
      'a photo counts in full for an agent that takes no pictures',
      () async {
        final photo = AcpMemoryAttachmentCandidate(
          name: 'a.jpg',
          bytes: Uint8List(400000)
            ..setAll(0, img.encodeJpg(img.Image(width: 700, height: 700))),
        );
        for (final (limits, problem) in const [
          (AcpAttachmentLimits(maxTotalBytes: 400001), 'make room'),
          (AcpAttachmentLimits(maxEmbeddedBytes: 300000), 'too large'),
        ]) {
          final manager = FakeAcpSessionManager();
          addTearDown(manager.dispose);
          final composer = AcpComposerController(
            manager: manager,
            sessionKey: fakeAcpKey(),
            initialSession: fakeAcpSession(
              capabilities: const AcpAgentCapabilities(
                prompt: AcpPromptCapabilities(embeddedContext: true),
              ),
            ),
            preparationService: AcpAttachmentPreparationService(limits: limits),
          )..addAttachment(photo, photo: true);
          addTearDown(composer.dispose);
          await AcpPhotoCopies.workOn(photo);
          expect(composer.attachments.single.sent, isNot(same(photo)));
          final file = AcpMemoryAttachmentCandidate(
            name: 'a.bin',
            bytes: Uint8List(2),
          );
          expect(composer.sharedDraftProblem(file), contains(problem));
        }
      },
    );

    test('combined base64 bytes keep an oversized incoming blob pending', () {
      final manager = FakeAcpSessionManager();
      addTearDown(manager.dispose);
      final composer = AcpComposerController(
        manager: manager,
        sessionKey: fakeAcpKey(),
        initialSession: fakeAcpSession(
          capabilities: const AcpAgentCapabilities(
            prompt: AcpPromptCapabilities(embeddedContext: true),
          ),
        ),
        uploaderBuilder: () => fail('Share admission must never upload'),
      )..setText('Existing draft');
      addTearDown(composer.dispose);
      AcpMemoryAttachmentCandidate blob(String name) =>
          AcpMemoryAttachmentCandidate(
            name: name,
            bytes: Uint8List(400 * 1024),
          );
      final first = blob('first.bin');
      final second = blob('second.bin');
      // The raw pair fits 900 KiB. Its two base64 resources do not.
      expect(composer.addAttachment(first), isTrue);
      expect(composer.sharedDraftProblem(second), contains('too large'));
      expect(composer.appendShare('new caption', second), isFalse);
      expect(composer.text, 'Existing draft');
      expect(composer.attachments.single.candidate, same(first));
      expect(
        composer.attachments.single.fallback,
        AcpAttachmentFallback.reject,
      );
      expect(manager.sentPrompts, isEmpty);
    });

    test('share preflight reserves UTF-8 text and paste chips but not native images or remote links', () async {
      final manager = FakeAcpSessionManager();
      addTearDown(manager.dispose);
      final composer = AcpComposerController(
        manager: manager,
        sessionKey: fakeAcpKey(),
        preparationService: const AcpAttachmentPreparationService(
          limits: AcpAttachmentLimits(maxTotalEmbeddedBytes: 14),
        ),
        initialSession: fakeAcpSession(
          capabilities: const AcpAgentCapabilities(
            prompt: AcpPromptCapabilities(image: true, embeddedContext: true),
          ),
        ),
      )..setText('a');
      addTearDown(composer.dispose);
      expect(composer.addPastedText('b'), isTrue);
      expect(
        composer.addAttachment(
          AcpAttachmentCandidate.memory(
            name: 'image.png',
            bytes: Uint8List(100),
          ),
        ),
        isTrue,
      );
      expect(
        composer.addAttachment(
          const AcpRemoteFileAttachmentCandidate(
            name: 'readme.txt',
            remotePath: '/docs/readme.txt',
            sizeBytes: 100,
          ),
        ),
        isTrue,
      );
      final file = AcpMemoryAttachmentCandidate(
        name: 'report.bin',
        bytes: Uint8List(4),
      );
      // 'a\n\né' is 5 UTF-8 bytes, the paste is 1 and the blob is 8 on the wire.
      expect(composer.appendShare('é!', file), isFalse);
      expect(composer.text, 'a');
      expect(composer.attachments, hasLength(3));
      expect(composer.appendShare('é', file), isTrue);
      expect(composer.appendShare('more', null), isFalse);
      expect(composer.text, 'a\n\né');
      expect(manager.sentPrompts, isEmpty);
      // Edits made after admission must still pass Send's live budget.
      composer.setText('a\n\né!');
      expect(await composer.send(), isFalse);
      expect(
        composer.error?.attachmentFailure,
        AcpAttachmentFailure.inlineSizeLimit,
      );
      expect(composer.attachments.last.fallback, AcpAttachmentFallback.reject);
      expect(composer.error?.isUploadRecoverable, isFalse);
      composer.enableRemoteUploadFallback();
      expect(composer.attachments.last.fallback, AcpAttachmentFallback.reject);
      expect(
        composer.draftSnapshot.attachments.last.candidate.inlineOnly,
        isTrue,
      );
      expect(await composer.send(), isFalse);
      expect(composer.error?.isUploadRecoverable, isFalse);
      expect(manager.sentPrompts, isEmpty);
      composer.setText('a\n\né');
      expect(await composer.send(), isTrue);
      final blocks = manager.sentPrompts.single;
      expect((blocks.first as AcpTextContent).text, 'a\n\né');
      expect((blocks[1] as AcpTextContent).text, 'b');
      expect(blocks[2], isA<AcpImageContent>());
      expect(blocks[3], isA<AcpResourceLinkContent>());
      expect(blocks.last, isA<AcpResourceContent>());
    });

    test('share preflight counts an existing local file without reading its stream', () {
      final manager = FakeAcpSessionManager();
      addTearDown(manager.dispose);
      final composer = AcpComposerController(
        manager: manager,
        sessionKey: fakeAcpKey(),
        initialSession: fakeAcpSession(
          capabilities: const AcpAgentCapabilities(
            prompt: AcpPromptCapabilities(embeddedContext: true),
          ),
        ),
      );
      addTearDown(composer.dispose);
      final local = AcpAttachmentCandidate.localFile(
        name: 'existing.txt',
        sizeBytes: 700 * 1024,
        openRead: () => fail('Only Send may read local files'),
      );
      expect(composer.addAttachment(local), isTrue);
      final file = AcpMemoryAttachmentCandidate(
        name: 'incoming.txt',
        bytes: Uint8List(210 * 1024),
      );
      expect(composer.appendShare('', file), isFalse);
      expect(composer.attachments.single.candidate, same(local));
      expect(manager.sentPrompts, isEmpty);
    });

    test(
      'video remains outside the draft even when EBML is sniffed as audio',
      () {
        final manager = FakeAcpSessionManager();
        addTearDown(manager.dispose);
        final composer = AcpComposerController(
          manager: manager,
          sessionKey: fakeAcpKey(),
          initialSession: fakeAcpSession(
            capabilities: const AcpAgentCapabilities(
              prompt: AcpPromptCapabilities(audio: true, embeddedContext: true),
            ),
          ),
          uploaderBuilder: () => fail('Uploading requires a separate choice'),
        )..setText('Keep me');
        addTearDown(composer.dispose);
        final header = Uint8List.fromList([
          0x1A,
          0x45,
          0xDF,
          0xA3,
          0x9F,
          0x42,
          0x86,
          0x81,
        ]);
        for (final (name, mime) in [
          ('movie.webm', 'video/webm'),
          ('recording.mkv', 'video/webm'),
          ('attachment', 'video/webm'),
          ('attachment', 'application/octet-stream'),
          ('attachment', ''),
          ('capture.bin', 'application/octet-stream'),
        ]) {
          final file = IncomingShare.decode({
            'name': name,
            'mime': mime,
            'bytes': header,
          }).attachment!;
          expect(
            composer.sharedDraftProblem(file),
            contains('SFTP'),
            reason: name,
          );
          expect(composer.appendShare('caption', file), isFalse);
          expect(composer.attachments, isEmpty);
          expect(composer.text, 'Keep me');
          expect(manager.sentPrompts, isEmpty);
        }
        for (final (name, mime) in [
          ('recording.weba', 'application/octet-stream'),
          ('recording', 'audio/webm'),
        ]) {
          final audio = IncomingShare.decode({
            'name': name,
            'mime': mime,
            'bytes': header,
          }).attachment!;
          expect(composer.sharedDraftProblem(audio), isNull);
        }
      },
    );

    test(
      'unopened local text reserves JSON escapes alongside native images',
      () {
        const size = 768 * 1024;
        for (final memory in [false, true]) {
          final manager = FakeAcpSessionManager();
          addTearDown(manager.dispose);
          final composer = AcpComposerController(
            manager: manager,
            sessionKey: fakeAcpKey(),
            initialSession: fakeAcpSession(
              capabilities: const AcpAgentCapabilities(
                prompt: AcpPromptCapabilities(
                  image: true,
                  embeddedContext: true,
                ),
              ),
            ),
            uploaderBuilder: () => fail('No fallback upload'),
          )..setText('Keep me');
          addTearDown(composer.dispose);
          final text = memory
              ? AcpAttachmentCandidate.memory(
                  name: 'existing.txt',
                  bytes: Uint8List(size)..fillRange(0, size, 65),
                )
              : AcpAttachmentCandidate.localFile(
                  name: 'existing.txt',
                  sizeBytes: size,
                  openRead: () => fail('Preflight opened a stream'),
                );
          expect(composer.addAttachment(text), isTrue);
          final photo = AcpMemoryAttachmentCandidate(
            name: 'photo.png',
            bytes: Uint8List(6 * 1024 * 1024),
          );
          expect(composer.addAttachment(photo), isTrue);
          // 16 MiB of base64 and up to 4.5 MiB of JSON escapes.
          expect(composer.appendShare('caption', photo), memory);
          if (!memory) {
            expect(composer.text, 'Keep me');
            expect(composer.attachments, hasLength(2));
          }
          expect(manager.sentPrompts, isEmpty);
        }
      },
    );

    test(
      'a file too large for an empty draft offers explicit SFTP selection',
      () {
        final manager = FakeAcpSessionManager();
        addTearDown(manager.dispose);
        final composer = AcpComposerController(
          manager: manager,
          sessionKey: fakeAcpKey(),
          initialSession: fakeAcpSession(
            capabilities: const AcpAgentCapabilities(
              prompt: AcpPromptCapabilities(embeddedContext: true),
            ),
          ),
          uploaderBuilder: () => fail('No upload without a destination'),
        );
        addTearDown(composer.dispose);
        final file = IncomingShare.decode({
          'name': 'large.txt',
          'bytes': Uint8List(kAcpAttachmentMaxEmbeddedBytes + 1),
        }).attachment!;
        expect(composer.sharedDraftProblem(file), contains('SFTP'));
        expect(composer.appendShare('', file), isFalse);
        expect(composer.attachments, isEmpty);
        expect(manager.sentPrompts, isEmpty);
      },
    );

    test('encoded prompt budget keeps the second shared image pending', () {
      final manager = FakeAcpSessionManager();
      addTearDown(manager.dispose);
      final composer = AcpComposerController(
        manager: manager,
        sessionKey: fakeAcpKey(),
      )..setText('Existing draft');
      addTearDown(composer.dispose);
      composer.updateSession(
        fakeAcpSession(
          capabilities: const AcpAgentCapabilities(
            prompt: AcpPromptCapabilities(image: true),
          ),
        ),
      );
      final file = IncomingShare.decode({
        'name': 'image.png',
        'bytes': Uint8List(8 * 1024 * 1024),
      }).attachment!;
      expect(composer.appendShare('', file), isTrue);
      expect(composer.sharedDraftProblem(file), contains('too large'));
      expect(composer.appendShare('caption', file), isFalse);
      expect(composer.attachments, hasLength(1));
      expect(composer.text, 'Existing draft');
    });

    test('a non-UTF-8 text share stays available for SFTP without editing the draft', () {
      final manager = FakeAcpSessionManager();
      addTearDown(manager.dispose);
      final composer = AcpComposerController(
        manager: manager,
        sessionKey: fakeAcpKey(),
        initialSession: fakeAcpSession(
          capabilities: const AcpAgentCapabilities(
            prompt: AcpPromptCapabilities(embeddedContext: true),
          ),
        ),
      )..setText('original');
      addTearDown(composer.dispose);
      final file = IncomingShare.decode({
        'name': 'legacy.txt',
        'bytes': Uint8List.fromList([0x61, 0xff]),
      }).attachment!;
      expect(composer.sharedDraftProblem(file), contains('UTF-8'));
      expect(composer.appendShare('caption', file), isFalse);
      expect(composer.text, 'original');
      expect(composer.attachments, isEmpty);
      expect(file.bytes, [0x61, 0xff]);
    });

    for (final prefix in ['!', '!!']) {
      test('shared $prefix text stays literal through explicit Send', () async {
        final manager = FakeAcpSessionManager();
        addTearDown(manager.dispose);
        final composer = AcpComposerController(
          manager: manager,
          sessionKey: fakeAcpKey(),
          initialSession: fakeAcpSession(),
          onShellCommand: (_, {required bool sendToAgent}) =>
              fail('A share must never run a shell command'),
        );
        addTearDown(composer.dispose);
        final shared = '${prefix}date';
        final pending = '${prefix}pending';
        composer.setText(pending);
        expect(composer.isShellCommandMode, isTrue);
        expect(composer.appendShare(shared, null), isFalse);
        expect(composer.text, pending);

        composer.setText('');
        expect(composer.appendShare(shared, null), isTrue);
        expect(composer.isShellCommandMode, isFalse);
        expect(composer.text, 'Shared text\n$shared');
        expect(manager.sentPrompts, isEmpty);
        expect(await composer.send(), isTrue);
        final sent = manager.sentPrompts.single.single as AcpTextContent;
        expect(sent.text, 'Shared text\n$shared');
      });
    }
  });
}
