import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/android_saf_export_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('xyz.depollsoft.monkeyssh/saf_export');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'copyFilesToTree forwards tree URI and parses per-file outcomes',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return [
          {'saved': true},
          {'saved': false, 'errorCode': 'write_failed'},
        ];
      });

      final treeUri = Uri.parse(
        'content://com.android.externalstorage.documents/tree/primary%3ADocuments',
      );
      const service = AndroidSafExportService();
      final outcomes = await service.copyFilesToTree(
        treeUri: treeUri,
        files: [
          File('/cache/sftp-export-1/a.txt'),
          File('/cache/sftp-export-1/b.pdf'),
        ],
      );

      expect(calls, hasLength(1));
      expect(calls.single.method, 'copyFilesToTree');
      expect(calls.single.arguments, {
        'treeUri': treeUri.toString(),
        'files': [
          {'sourcePath': '/cache/sftp-export-1/a.txt', 'fileName': 'a.txt'},
          {'sourcePath': '/cache/sftp-export-1/b.pdf', 'fileName': 'b.pdf'},
        ],
      });
      expect(outcomes, hasLength(2));
      expect(outcomes[0].saved, isTrue);
      expect(outcomes[0].errorCode, isNull);
      expect(outcomes[1].saved, isFalse);
      expect(outcomes[1].errorCode, 'write_failed');
    },
  );

  test('copyFilesToTree skips channel call when files is empty', () async {
    var called = false;
    messenger.setMockMethodCallHandler(channel, (_) async {
      called = true;
      return const <Object?>[];
    });

    const service = AndroidSafExportService();
    final outcomes = await service.copyFilesToTree(
      treeUri: Uri.parse(
        'content://com.android.externalstorage.documents/tree/primary%3ADocuments',
      ),
      files: const [],
    );

    expect(called, isFalse);
    expect(outcomes, isEmpty);
  });

  test('copyFilesToTree rejects malformed native responses', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => null);

    const service = AndroidSafExportService();
    await expectLater(
      service.copyFilesToTree(
        treeUri: Uri.parse(
          'content://com.android.externalstorage.documents/tree/primary%3ADocuments',
        ),
        files: [File('/cache/sftp-export-1/a.txt')],
      ),
      throwsA(
        isA<PlatformException>().having(
          (error) => error.code,
          'code',
          'invalid_saf_export_result',
        ),
      ),
    );
  });

  test('copyFilesToTree propagates platform errors', () async {
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'permission_denied');
    });

    const service = AndroidSafExportService();
    await expectLater(
      service.copyFilesToTree(
        treeUri: Uri.parse(
          'content://com.android.externalstorage.documents/tree/primary%3ADocuments',
        ),
        files: [File('/cache/sftp-export-1/a.txt')],
      ),
      throwsA(
        isA<PlatformException>().having(
          (error) => error.code,
          'code',
          'permission_denied',
        ),
      ),
    );
  });
}
