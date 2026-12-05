// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/services/acp_provider_service.dart';
import 'package:monkeyssh/domain/services/acp_registry_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/screens/acp_custom_providers_screen.dart';

import '../helpers/tooltip_finder.dart';

Map<String, Object?> _widgetRegistryPayload() => <String, Object?>{
  'version': '1.0.0',
  'agents': <Object?>[
    <String, Object?>{
      'id': 'fast-agent',
      'name': 'fast-agent',
      'version': '0.10.66',
      'description': 'Multi-provider Python ACP agent',
      'repository': 'https://github.com/evalstate/fast-agent',
      'authors': ['EvalState'],
      'license': 'Apache 2.0',
      'distribution': <String, Object?>{
        'uvx': <String, Object?>{
          'package': 'fast-agent-acp==0.10.66',
          'args': ['-x'],
          'env': <String, Object?>{'FAST_AGENT_MODEL': 'codexplan'},
        },
      },
    },
    <String, Object?>{
      'id': 'claude-acp',
      'name': 'Claude Agent',
      'version': '0.114.0',
      'description': "ACP wrapper for Anthropic's Claude",
      'repository': 'https://github.com/agentclientprotocol/claude-agent-acp',
      'authors': ['Anthropic', 'Zed Industries'],
      'license': 'proprietary',
      'distribution': <String, Object?>{
        'npx': <String, Object?>{
          'package': '@agentclientprotocol/claude-agent-acp@0.114.0',
        },
        'binary': <String, Object?>{
          'darwin-aarch64': <String, Object?>{
            'archive': 'https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.114.0/claude-agent-acp-darwin-arm64.zip',
            'cmd': './claude-agent-acp',
            'sha256': 'd4067e15c865a7a1fdd0025bfd1623201378b7eae678402e2393c5a6a11aa508',
          },
          'linux-x86_64': <String, Object?>{
            'archive': 'https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.114.0/claude-agent-acp-linux-x64.tar.gz',
            'cmd': './claude-agent-acp',
            'sha256': '330fdfdccb85218f0d301589cb0743a40685578092b7fc67e21601bc6a017ad1',
          },
          'windows-x86_64': <String, Object?>{
            'archive': 'https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.114.0/claude-agent-acp-windows-x64.zip',
            'cmd': './claude-agent-acp.exe',
            'sha256': '330fdfdccb85218f0d301589cb0743a40685578092b7fc67e21601bc6a017ad1',
          },
        },
      },
    },
  ],
};

Future<AcpCustomProviderService> _pumpScreen(
  WidgetTester tester,
  AppDatabase db, {
  required AcpRegistryService registryService,
}) async {
  tester.view.physicalSize = const Size(430, 932);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final settings = SettingsService(db);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        settingsServiceProvider.overrideWithValue(settings),
        acpRegistryServiceProvider.overrideWithValue(registryService),
      ],
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        home: const AcpCustomProvidersScreen(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return AcpCustomProviderService(settings);
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(Duration.zero);
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  late AppDatabase db;
  String? clipboardText;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    clipboardText = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboardText =
                (call.arguments as Map<Object?, Object?>)['text'] as String?;
          }
          if (call.method == 'Clipboard.getData') {
            return <String, Object?>{'text': clipboardText};
          }
          return null;
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    await db.close();
  });

  testWidgets(
    'browses registry, searches, shows distribution pills & already-added badge, and requires SHA-256 approval',
    (tester) async {
      final settings = SettingsService(db);
      final customService = AcpCustomProviderService(settings);
      await tester.runAsync(
        () => customService.create(
          label: 'Claude Agent',
          launchCommand: AcpLaunchCommand(
            executable: 'npx',
            arguments: const [
              '--yes',
              '@agentclientprotocol/claude-agent-acp@0.114.0',
            ],
          ),
        ),
      );

      final registryService = AcpRegistryService(
        client: MockClient(
          (_) async => http.Response(jsonEncode(_widgetRegistryPayload()), 200),
        ),
      );
      await _pumpScreen(tester, db, registryService: registryService);

      // Open via AppBar tooltip action when list is non-empty.
      await tester.tap(findTooltip('Browse ACP Registry'));
      await tester.pumpAndSettle();

      expect(find.text('acp registry'), findsOneWidget);
      expect(find.text('fast-agent'), findsOneWidget);
      expect(find.text('Claude Agent'), findsAtLeastNWidgets(1));
      expect(find.text('uvx'), findsOneWidget);
      expect(find.text('npx'), findsOneWidget);
      expect(find.text('Binary'), findsOneWidget);
      expect(find.text('SHA-256 verified'), findsOneWidget);
      expect(find.text('Already added'), findsOneWidget);

      // Filter by author.
      await tester.enterText(
        find.byKey(const ValueKey('acp-registry-search')),
        'EvalState',
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('acp-registry-agent-fast-agent')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('acp-registry-agent-claude-acp')),
        findsNothing,
      );

      // Search with no results shows empty state + Clear search.
      await tester.enterText(
        find.byKey(const ValueKey('acp-registry-search')),
        'nonexistent-agent-xyz',
      );
      await tester.pumpAndSettle();
      expect(find.text('no matching agents'), findsOneWidget);
      await tester.tap(find.text('Clear search'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('acp-registry-agent-fast-agent')),
        findsOneWidget,
      );

      // Select fast-agent (uvx) and configure -> editor -> SHA-256 review sheet.
      await tester.tap(
        find.byKey(const ValueKey('acp-registry-agent-fast-agent')),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('acp-registry-launch-preview')),
          matching: find.text('uvx fast-agent-acp==0.10.66 -x'),
        ),
        findsOneWidget,
      );
      expect(find.text('FAST_AGENT_MODEL'), findsOneWidget);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('acp-registry-configure')),
      );

      // Editor opens prefilled for a NEW agent (Save and Review, never pre-approved).
      expect(find.text('Add Custom Agent'), findsOneWidget);
      expect(find.text('Save and Review'), findsOneWidget);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('custom-agent-save')),
      );

      // SHA-256 approval sheet opens and agent is still unapproved until user taps Approve.
      expect(find.text('approve agent'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('custom-agent-review-command')),
          matching: find.text('uvx fast-agent-acp==0.10.66 -x'),
        ),
        findsOneWidget,
      );
      final beforeApprove = (await tester.runAsync(
        customService.listCustomProviders,
      ))!;
      final fastStored = beforeApprove.firstWhere(
        (d) => d.label == 'fast-agent',
      );
      expect(fastStored.isCommandApproved, isFalse);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('custom-agent-approve')),
      );
      final afterApprove = (await tester.runAsync(
        customService.listCustomProviders,
      ))!;
      expect(
        afterApprove
            .firstWhere((d) => d.label == 'fast-agent')
            .isCommandApproved,
        isTrue,
      );
      await _unmount(tester);
    },
  );

  testWidgets(
    'supports binary distribution platform picker, copyable verified install command, and custom path',
    (tester) async {
      final registryService = AcpRegistryService(
        client: MockClient(
          (_) async => http.Response(jsonEncode(_widgetRegistryPayload()), 200),
        ),
      );
      await _pumpScreen(tester, db, registryService: registryService);

      // Open from empty state action.
      await tester.tap(find.text('Browse ACP Registry'));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey('acp-registry-agent-claude-acp')),
      );
      await tester.pumpAndSettle();

      // Switch from npx to Binary distribution.
      await tester.tap(find.text('Binary'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('acp-registry-platform-darwin-aarch64')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('acp-registry-platform-linux-x86_64')),
        findsOneWidget,
      );
      expect(find.textContaining('SHA-256 verified archive:'), findsOneWidget);

      // Executable path starts blank (never prefilled with literal ~/...).
      final pathField = tester.widget<TextField>(
        find.byKey(const ValueKey('acp-registry-binary-path')),
      );
      expect(pathField.controller?.text, isEmpty);

      // Trying to proceed with ~/... shows an inline validation error.
      await tester.enterText(
        find.byKey(const ValueKey('acp-registry-binary-path')),
        '~/.local/share/monkeyssh/acp-registry/claude-acp/0.114.0/claude-agent-acp',
      );
      await tester.pumpAndSettle();
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('acp-registry-configure')),
      );
      expect(find.textContaining('instead of a ~/ path'), findsOneWidget);

      // Select windows-x86_64 and verify PowerShell installer is shown.
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('acp-registry-platform-windows-x86_64')),
      );
      expect(find.text('Host install command (PowerShell)'), findsOneWidget);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('acp-registry-copy-install')),
      );
      expect(clipboardText, contains('Expand-Archive'));
      expect(clipboardText, contains('Get-FileHash'));

      // Select linux-x86_64 and copy install command.
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('acp-registry-platform-linux-x86_64')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('acp-registry-copy-install')),
      );
      expect(clipboardText, isNotNull);
      expect(
        clipboardText,
        contains("curl --proto '=https' --proto-redir '=https'"),
      );
      expect(clipboardText, contains('tar -xzf'));
      expect(
        clipboardText,
        contains(
          '330fdfdccb85218f0d301589cb0743a40685578092b7fc67e21601bc6a017ad1',
        ),
      );
      expect(find.text('Copied install command'), findsOneWidget);

      // Customize installed binary path with keyboard visible (bottom viewInset)
      // and proceed to editor with zero overflow.
      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();

      const resolvedPath =
          '/home/alice/.local/share/monkeyssh/acp-registry/claude-acp/0.114.0/claude-agent-acp';
      await tester.enterText(
        find.byKey(const ValueKey('acp-registry-binary-path')),
        resolvedPath,
      );
      await tester.pumpAndSettle();
      final configureButton = find.byKey(
        const ValueKey('acp-registry-configure'),
      );
      final buttonBottom = tester.getBottomLeft(configureButton).dy;
      expect(buttonBottom, lessThanOrEqualTo(932 - 320));
      await _tapVisible(tester, configureButton);

      expect(find.text('Add Custom Agent'), findsOneWidget);
      expect(find.text(resolvedPath), findsAtLeastNWidgets(1));
      await _unmount(tester);
    },
  );

  testWidgets('shows loading, error+retry, and refresh states cleanly', (
    tester,
  ) async {
    var attempts = 0;
    final gate = Completer<void>();
    final registryService = AcpRegistryService(
      client: MockClient((_) async {
        attempts += 1;
        if (attempts == 1) {
          await gate.future;
          return http.Response('error', 503);
        }
        return http.Response(jsonEncode(_widgetRegistryPayload()), 200);
      }),
    );
    await _pumpScreen(tester, db, registryService: registryService);

    await tester.tap(find.text('Browse ACP Registry'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(attempts, 1);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('couldn’t load registry'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(
      find.byKey(const ValueKey('acp-registry-agent-fast-agent')),
      findsOneWidget,
    );

    // Explicit refresh button bypasses cache.
    await tester.tap(findTooltip('Refresh registry'));
    await tester.pumpAndSettle();
    expect(attempts, 3);
    await _unmount(tester);
  });
}
