// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/app/host_key_prompt.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/host_key_verification.dart';

import '../../helpers/host_key_blob.dart';

void registerHostKeyPromptTests() {
  group('host_key_prompt', () {
    group('createHostKeyPromptHandler', () {
      testWidgets('fails closed for unknown hosts without a navigator', (
        tester,
      ) async {
        final handler = createHostKeyPromptHandler();

        await expectLater(
          handler(
            HostKeyVerificationRequest(
              presentedHostKey: ed25519VerifiedHostKey(
                'headless.example.com',
                22,
                [1, 2, 3],
              ),
              existingKnownHost: null,
            ),
          ),
          throwsA(
            isA<HostKeyVerificationException>().having(
              (error) => error.message,
              'message',
              allOf(
                contains('Host key verification is required'),
                contains('trust prompt could not be shown'),
              ),
            ),
          ),
        );
      });

      testWidgets('fails closed for changed hosts without a navigator', (
        tester,
      ) async {
        final currentKey = ed25519VerifiedHostKey('changed.example.com', 22, [
          4,
          5,
          6,
        ]);
        final replacementKey = ed25519VerifiedHostKey(
          'changed.example.com',
          22,
          [7, 8, 9],
        );
        final handler = createHostKeyPromptHandler();

        await expectLater(
          handler(
            HostKeyVerificationRequest(
              presentedHostKey: replacementKey,
              existingKnownHost: KnownHost(
                id: 1,
                hostname: currentKey.hostname,
                port: currentKey.port,
                keyType: currentKey.keyType,
                fingerprint: currentKey.fingerprint,
                hostKey: currentKey.encodedHostKey,
                firstSeen: DateTime(2026),
                lastSeen: DateTime(2026),
              ),
            ),
          ),
          throwsA(
            isA<HostKeyVerificationException>().having(
              (error) => error.message,
              'message',
              allOf(
                contains('host key for changed.example.com:22 changed'),
                contains('trust prompt could not be shown'),
              ),
            ),
          ),
        );
      });
    });
  });
}
