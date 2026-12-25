// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/app.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/domain/services/host_key_prompt_handler_provider.dart';
import 'package:monkeyssh/domain/services/host_key_verification.dart';
import 'package:monkeyssh/presentation/screens/terminal_screen.dart';

import 'live_ssh_terminal_helpers.dart';

const _sshPort = String.fromEnvironment('FLUTTY_TMUX_BAR_SSH_PORT');
const _sshUser = String.fromEnvironment('FLUTTY_TMUX_BAR_SSH_USER');
const _sshPrivateKeyBase64 = String.fromEnvironment(
  'FLUTTY_TMUX_BAR_SSH_KEY_B64',
);
const _sshPublicKeyBase64 = String.fromEnvironment(
  'FLUTTY_TMUX_BAR_SSH_PUB_B64',
);
const _tmuxSessionName = String.fromEnvironment(
  'FLUTTY_TMUX_BAR_SESSION',
  defaultValue: 'MonkeySSH',
);

/// Launches the app with one tmux host from the `FLUTTY_TMUX_BAR_*` defines,
/// opens its terminal and returns the tmux handle bar.
Future<Finder> openTmuxBarHost(
  WidgetTester tester, {
  required String label,
  String? workingDirectory,
  List<Override> overrides = const [],
}) async {
  expect(_sshPort, isNotEmpty);
  expect(_sshUser, isNotEmpty);
  expect(_sshPrivateKeyBase64, isNotEmpty);
  expect(_sshPublicKeyBase64, isNotEmpty);

  await tester.binding.setSurfaceSize(const Size(430, 932));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  if (Platform.isAndroid) {
    await IntegrationTestWidgetsFlutterBinding.instance
        .convertFlutterSurfaceToImage();
  }

  final container = ProviderContainer(
    overrides: [
      hostKeyPromptHandlerProvider.overrideWithValue(
        (_) async => HostKeyTrustDecision.trust,
      ),
      ...overrides,
    ],
  );
  addTearDown(container.dispose);

  final db = container.read(databaseProvider);
  await db.customStatement('DELETE FROM known_hosts;');
  await db.customStatement('DELETE FROM hosts;');
  await db.customStatement('DELETE FROM ssh_keys;');

  final keyId = await container
      .read(keyRepositoryProvider)
      .insert(
        SshKeysCompanion.insert(
          name: '$label key',
          keyType: 'ed25519',
          publicKey: utf8.decode(base64Decode(_sshPublicKeyBase64)),
          privateKey: utf8.decode(base64Decode(_sshPrivateKeyBase64)),
        ),
      );
  final hostId = await container
      .read(hostRepositoryProvider)
      .insert(
        HostsCompanion.insert(
          label: label,
          hostname: deviceReachableHost,
          port: Value(int.parse(_sshPort)),
          username: _sshUser,
          keyId: Value(keyId),
          autoConnectRequiresConfirmation: const Value(false),
          tmuxSessionName: const Value(_tmuxSessionName),
          tmuxWorkingDirectory: Value.absentIfNull(workingDirectory),
        ),
      );

  await tester.pumpWidget(
    UncontrolledProviderScope(container: container, child: const FluttyApp()),
  );
  await tester.pumpAndSettle(const Duration(seconds: 2));

  final hostRow = find.byKey(ValueKey('home-host-$hostId'));
  await pumpUntilFound(tester, hostRow);
  await tester.tap(hostRow);
  await tester.pump();

  await pumpUntilFound(
    tester,
    find.byType(TerminalScreen),
    timeout: const Duration(seconds: 20),
  );
  final handleBar = find.byKey(const ValueKey<String>('tmux-handle-bar'));
  await pumpUntilFound(tester, handleBar);
  await tester.pumpAndSettle(const Duration(seconds: 1));
  return handleBar;
}
