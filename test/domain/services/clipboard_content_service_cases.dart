// ignore_for_file: public_member_api_docs

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/clipboard_content_service.dart';

void registerClipboardContentServiceTests() {
  group('clipboard_content_service', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    const clipboardChannel = MethodChannel(
      'xyz.depollsoft.monkeyssh/clipboard_content',
    );

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(clipboardChannel, null);
    });

    group('ClipboardContentService', () {
      test(
        'readContentUri returns name and bytes from the platform channel',
        () async {
          final expectedBytes = Uint8List.fromList([1, 2, 3]);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(clipboardChannel, (call) async {
                if (call.method == 'readContentUri') {
                  return <Object?, Object?>{
                    'name': 'image.png',
                    'bytes': expectedBytes,
                  };
                }
                return null;
              });

          const service = ClipboardContentService();
          final result = await service.readContentUri(
            'content://com.example/image.png',
          );

          expect(result.name, 'image.png');
          expect(result.bytes, expectedBytes);
        },
      );

      test('readContentUri throws when response is not a map', () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(clipboardChannel, (call) async {
              if (call.method == 'readContentUri') {
                return 'unexpected-string';
              }
              return null;
            });

        const service = ClipboardContentService();
        await expectLater(
          service.readContentUri('content://com.example/file.txt'),
          throwsA(
            isA<PlatformException>().having(
              (e) => e.code,
              'code',
              'invalid_clipboard_content',
            ),
          ),
        );
      });

      test(
        'readContentUri throws when response map is missing fields',
        () async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(clipboardChannel, (call) async {
                if (call.method == 'readContentUri') {
                  return <Object?, Object?>{'name': 'file.txt'};
                }
                return null;
              });

          const service = ClipboardContentService();
          await expectLater(
            service.readContentUri('content://com.example/file.txt'),
            throwsA(
              isA<PlatformException>().having(
                (e) => e.code,
                'code',
                'invalid_clipboard_content',
              ),
            ),
          );
        },
      );
    });

    group('clipboardContentServiceProvider', () {
      test('provider yields a ClipboardContentService by default', () {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final service = container.read(clipboardContentServiceProvider);

        expect(service, isA<ClipboardContentService>());
      });
    });
  });
}
