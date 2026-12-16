import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/services/acp_attachment_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_composer_controller.dart';
import 'package:monkeyssh/presentation/models/incoming_share.dart';

import '../support/fake_acp_session_manager.dart';

void main() {
  group('incoming shares', () {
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
        final tiny = IncomingShare.decode({
          'name': 'a.png',
          'bytes': Uint8List(1),
        }).attachment!;
        expect(composer.appendShare('', tiny), isTrue);
        expect(composer.appendShare('caption', tiny), isFalse);
        expect(composer.text, 'draft');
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
