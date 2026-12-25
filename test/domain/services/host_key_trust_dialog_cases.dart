// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/host_key_verification.dart';
import 'package:monkeyssh/presentation/widgets/host_key_trust_dialog.dart';

import '../../helpers/host_key_blob.dart';

void registerHostKeyTrustDialogTests() {
  group('host_key_trust_dialog', () {
    group('showHostKeyTrustDialog', () {
      testWidgets('returns trust for an unknown host', (tester) async {
        final request = HostKeyVerificationRequest(
          presentedHostKey: ed25519VerifiedHostKey('unknown.example.com', 22, [
            1,
            2,
            3,
          ]),
          existingKnownHost: null,
        );
        final decision = await _openDialog(tester, request);
        expect(find.text('Verify host identity'), findsOneWidget);
        expect(find.text('Trust host'), findsOneWidget);

        await tester.tap(find.text('Trust host'));
        await tester.pumpAndSettle();

        expect(decision(), HostKeyTrustDecision.trust);
      });

      testWidgets('shows previous key details for replacements', (
        tester,
      ) async {
        final currentKey = ed25519VerifiedHostKey('changed.example.com', 22, [
          4,
          5,
          6,
        ]);
        final request = HostKeyVerificationRequest(
          presentedHostKey: ed25519VerifiedHostKey('changed.example.com', 22, [
            7,
            8,
            9,
          ]),
          existingKnownHost: KnownHost(
            id: 1,
            hostname: 'changed.example.com',
            port: 22,
            keyType: currentKey.keyType,
            fingerprint: currentKey.fingerprint,
            hostKey: currentKey.encodedHostKey,
            firstSeen: DateTime(2024),
            lastSeen: DateTime(2024),
          ),
        );
        final decision = await _openDialog(tester, request);
        expect(find.text('Host key changed'), findsOneWidget);
        expect(find.text('Previously trusted'), findsOneWidget);
        expect(find.text('Replace trusted key'), findsOneWidget);

        await tester.tap(find.text('Replace trusted key'));
        await tester.pumpAndSettle();

        expect(decision(), HostKeyTrustDecision.replace);
      });
    });
  });
}

/// Opens the dialog for [request] and returns a reader for the user's answer.
Future<HostKeyTrustDecision Function()> _openDialog(
  WidgetTester tester,
  HostKeyVerificationRequest request,
) async {
  late HostKeyTrustDecision decision;
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              decision = await showHostKeyTrustDialog(
                context: context,
                request: request,
              );
            },
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
  return () => decision;
}
