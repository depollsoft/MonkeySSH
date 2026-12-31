// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/authorized_key_install_service.dart';
import 'package:monkeyssh/presentation/widgets/public_key_share_sheet.dart';

const _publicKey =
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICyzmuYFVXnOvGclmhCuS6X1QWypbVXqzlWgC5mOZJyp';

SshKey _key({String publicKey = _publicKey}) => SshKey(
  id: 1,
  name: 'Phone key',
  keyType: 'ssh-ed25519',
  publicKey: publicKey,
  privateKey: 'PRIVATE-KEY-MATERIAL',
  createdAt: DateTime(2026),
);

/// Registers tests from public_key_share_sheet_test.dart.
void registerWidgetPublicKeyShareSheetTests() {
  group('public_key_share_sheet', () {
    late List<String> clipboard;

    setUp(() {
      clipboard = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboard.add((call.arguments as Map)['text'] as String);
            }
            return null;
          });
    });

    tearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    Future<void> pump(
      WidgetTester tester,
      SshKey key, {
      bool forWindowsHost = false,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PublicKeyShareSheet(
              sshKey: key,
              forWindowsHost: forWindowsHost,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('shows a QR code and copies the key and command', (
      tester,
    ) async {
      await pump(tester, _key());

      expect(
        find.bySemanticsLabel('QR code of the public key Phone key'),
        findsOneWidget,
      );
      expect(find.text('$_publicKey Phone-key'), findsOneWidget);
      expect(find.text('Share Install Command'), findsOneWidget);

      // The sheet covers the page's snackbars, so its buttons confirm.
      final copied = find.descendant(
        of: find.byType(PublicKeyShareSheet),
        matching: find.text('Copied'),
      );
      await tester.tap(find.text('Copy Key'));
      await tester.pump();
      expect(copied, findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(copied, findsNothing);
      await tester.tap(find.text('Copy Command'));
      await tester.pump();
      expect(copied, findsOneWidget);

      expect(clipboard, [
        '$_publicKey Phone-key',
        buildManualAuthorizedKeyCommand('$_publicKey Phone-key'),
      ]);
      expect(clipboard.join(), isNot(contains('PRIVATE')));
    });

    testWidgets('shares the full hybrid public line and install command', (
      tester,
    ) async {
      final pair = OpenSSHMlDsa44Ed25519KeyPair.generate('test');
      final public =
          '${pair.type} ${base64Encode(pair.toPublicKey().encode())}';
      await pump(tester, _key(publicKey: public).copyWith(keyType: pair.type));
      final line = '$public Phone-key';
      expect(find.text(line), findsOneWidget);
      for (final label in ['Copy Key', 'Copy Command']) {
        final button = find.text(label);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
      }
      expect(clipboard, [line, buildManualAuthorizedKeyCommand(line)]);
    });

    testWidgets('an unrecognized key still offers a copy but no command', (
      tester,
    ) async {
      await pump(tester, _key(publicKey: 'ssh-unknown AAAA'));
      expect(find.text('ssh-unknown AAAA'), findsOneWidget);
      expect(find.text('Share Install Command'), findsNothing);
      expect(find.text('Copy Command'), findsNothing);
    });

    testWidgets('Windows host hides POSIX install commands and shares key', (
      tester,
    ) async {
      await pump(tester, _key(), forWindowsHost: true);

      expect(
        find.textContaining('administrators_authorized_keys'),
        findsOneWidget,
      );
      expect(find.text('Share Install Command'), findsNothing);
      expect(find.text('Copy Command'), findsNothing);
      expect(find.text('Share Key'), findsOneWidget);

      await tester.tap(find.text('Copy Key'));
      await tester.pump();
      expect(clipboard, ['$_publicKey Phone-key']);
    });
  });
}
