// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/services/acp_provider_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/screens/acp_custom_providers_screen.dart';

import '../helpers/tap_visible.dart';
import '../helpers/tooltip_finder.dart';
import '../helpers/unmount.dart';
import '../support/custom_providers_screen.dart';

void main() {
  late AppDatabase db;
  late FakeClipboard clipboard;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    clipboard = FakeClipboard();
  });
  tearDown(() => db.close());

  testWidgets('settings tile opens the custom agent list', (tester) async {
    await pumpCustomProvidersScreen(
      tester,
      db,
      home: const Scaffold(body: AcpCustomProvidersSettingsTile()),
    );
    await tester.tap(find.text('Custom agents'));
    await tester.pumpAndSettle();
    expect(find.text('Custom Agents'), findsOneWidget);
    expect(find.text('no custom agents'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('adding an agent shows its exact command and fingerprint, and '
      'it runs only after approval', (tester) async {
    final service = await pumpCustomProvidersScreen(tester, db);

    await tester.tap(find.text('Add custom agent'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('custom-agent-label')),
      'Goose',
    );
    await tester.enterText(
      find.byKey(const ValueKey('custom-agent-command')),
      'goose',
    );
    await tester.enterText(
      find.byKey(const ValueKey('custom-agent-arguments')),
      'acp\n--with-builtin\ndeveloper tools',
    );
    await tester.enterText(
      find.byKey(const ValueKey('custom-agent-environment')),
      'GOOSE_PROVIDER, OPENAI_API_KEY',
    );
    await tapVisible(tester, find.byKey(const ValueKey('custom-agent-save')));

    final expected = AcpCustomProviderDefinition.create(
      id: 'goose',
      label: 'Goose',
      launchCommand: AcpLaunchCommand(
        executable: 'goose',
        arguments: const ['acp', '--with-builtin', 'developer tools'],
      ),
      environmentVariableNames: const ['GOOSE_PROVIDER', 'OPENAI_API_KEY'],
    );
    expect(find.text('approve agent'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('custom-agent-review-command')),
        matching: find.text("goose acp --with-builtin 'developer tools'"),
      ),
      findsOneWidget,
    );
    expect(
      find.text(formatAcpFingerprintForDisplay(expected.fingerprint)),
      findsOneWidget,
    );
    expect(find.text('GOOSE_PROVIDER  OPENAI_API_KEY'), findsOneWidget);
    expect(
      (await tester.runAsync(service.listCustomProviders))!
          .single
          .isCommandApproved,
      isFalse,
    );

    await tapVisible(
      tester,
      find.byKey(const ValueKey('custom-agent-approve')),
    );

    expect(find.text('approve agent'), findsNothing);
    expect(find.text('Goose'), findsOneWidget);
    expect(find.text('approved'), findsOneWidget);
    final stored = (await tester.runAsync(service.listCustomProviders))!;
    expect(stored.single.isCommandApproved, isTrue);
    expect(stored.single.fingerprint, expected.fingerprint);
    await unmount(tester);
  });

  testWidgets('command fields never rewrite dashes or quotes, and the '
      'editor previews the exact argv', (tester) async {
    await pumpCustomProvidersScreen(tester, db);

    await tester.tap(find.text('Add custom agent'));
    await tester.pumpAndSettle();
    for (final key in const [
      'custom-agent-command',
      'custom-agent-arguments',
      'custom-agent-environment',
    ]) {
      final field = tester.widget<TextField>(
        find.descendant(
          of: find.byKey(ValueKey(key)),
          matching: find.byType(TextField),
        ),
      );
      // iOS smart punctuation would turn `--acp` into `—acp`.
      expect(field.smartDashesType, SmartDashesType.disabled, reason: key);
      expect(field.smartQuotesType, SmartQuotesType.disabled, reason: key);
    }

    final preview = find.byKey(const ValueKey('custom-agent-command-preview'));
    expect(preview, findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('custom-agent-command')),
      'gemini',
    );
    await tester.enterText(
      find.byKey(const ValueKey('custom-agent-arguments')),
      '--experimental-acp\n\n trailing ',
    );
    await tester.pump();
    expect(
      tester.widget<Text>(preview).data,
      "gemini --experimental-acp '' ' trailing '",
    );

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    final importField = tester.widget<TextField>(
      find.byKey(const ValueKey('custom-agent-import-text')),
    );
    expect(importField.smartDashesType, SmartDashesType.disabled);
    expect(importField.smartQuotesType, SmartQuotesType.disabled);
    await unmount(tester);
  });

  testWidgets('changing an approved command requires approval again', (
    tester,
  ) async {
    final settings = SettingsService(db);
    final service = AcpCustomProviderService(settings);
    await tester.runAsync(() async {
      final created = await service.create(
        label: 'Goose',
        launchCommand: AcpLaunchCommand(
          executable: 'goose',
          arguments: const ['acp'],
        ),
      );
      await service.approve(
        created.id,
        reviewedFingerprint: created.fingerprint,
      );
    });
    await pumpCustomProvidersScreen(tester, db);
    expect(find.text('approved'), findsOneWidget);

    await tester.tap(find.text('Goose'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('custom-agent-arguments')),
      'acp\n--yolo',
    );
    await tapVisible(tester, find.byKey(const ValueKey('custom-agent-save')));

    expect(find.text('approve agent'), findsOneWidget);
    expect(
      find.text('This agent changed since you last approved it.'),
      findsOneWidget,
    );
    await tapVisible(tester, find.text('Not now'));

    expect(find.text('needs approval'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, 'Review'), findsOneWidget);
    final stored = (await tester.runAsync(service.listCustomProviders))!;
    expect(stored.single.isCommandApproved, isFalse);
    await unmount(tester);
  });

  testWidgets('saving keeps empty and padded arguments exactly', (
    tester,
  ) async {
    final service = AcpCustomProviderService(SettingsService(db));
    await tester.runAsync(
      () => service.create(
        label: 'Goose',
        launchCommand: AcpLaunchCommand(
          executable: 'goose',
          arguments: const ['acp', '', ' padded '],
        ),
      ),
    );
    await pumpCustomProvidersScreen(tester, db);

    await tester.tap(find.text('Goose'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('custom-agent-label')),
      'Goose CLI',
    );
    await tapVisible(tester, find.byKey(const ValueKey('custom-agent-save')));
    await tapVisible(tester, find.text('Not now'));

    var stored = (await tester.runAsync(service.listCustomProviders))!.single;
    expect(stored.label, 'Goose CLI');
    expect(stored.launchCommand.arguments, ['acp', '', ' padded ']);

    // Typed arguments keep their spaces too.
    await tester.tap(find.text('Goose CLI'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('custom-agent-arguments')),
      'acp\n --flag \n\n',
    );
    await tapVisible(tester, find.byKey(const ValueKey('custom-agent-save')));
    await tapVisible(tester, find.text('Not now'));

    stored = (await tester.runAsync(service.listCustomProviders))!.single;
    expect(stored.launchCommand.arguments, ['acp', ' --flag ']);
    await unmount(tester);
  });

  testWidgets('approving from the editor updates its banner at once', (
    tester,
  ) async {
    final service = AcpCustomProviderService(SettingsService(db));
    await tester.runAsync(
      () => service.create(
        label: 'Goose',
        launchCommand: AcpLaunchCommand(executable: 'goose'),
      ),
    );
    await pumpCustomProvidersScreen(tester, db);
    await tester.tap(find.text('Goose'));
    await tester.pumpAndSettle();
    expect(find.text('Needs approval before it can run.'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Review'));
    await tester.pumpAndSettle();
    await tapVisible(
      tester,
      find.byKey(const ValueKey('custom-agent-approve')),
    );

    expect(find.text('Needs approval before it can run.'), findsNothing);
    expect(
      find.text(
        'Approved. Any change, including the name, needs approval again.',
      ),
      findsOneWidget,
    );
    await unmount(tester);
  });

  testWidgets('says why an agent moved off a reserved ID', (tester) async {
    final settings = SettingsService(db);
    final approved = AcpCustomProviderDefinition.create(
      id: 'opencode-mine',
      label: 'OpenCode',
      launchCommand: AcpLaunchCommand(
        executable: 'opencode',
        arguments: const ['acp'],
      ),
    ).approve();
    await tester.runAsync(
      () => settings.setString(
        SettingKeys.acpCustomProviders,
        jsonEncode([
          {...approved.toJson(), 'id': 'opencode'},
        ]),
      ),
    );
    await pumpCustomProvidersScreen(tester, db);

    expect(find.text('id changed · needs approval'), findsOneWidget);
    await tester.tap(find.text('OpenCode'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('A built-in agent now uses the ID "opencode"'),
      findsOneWidget,
    );
    expect(find.text('id: custom-opencode'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('imported agents wait for approval', (tester) async {
    final service = await pumpCustomProvidersScreen(tester, db);
    clipboard.text = jsonEncode({
      'format': acpCustomProviderExportFormat,
      'version': 1,
      'agents': [
        {
          'id': 'kimi',
          'label': 'Kimi',
          'command': ['kimi', 'acp'],
          'environmentVariables': ['MOONSHOT_API_KEY'],
          // Imports never trust an approval, whatever they claim.
          'approval': {
            'commandFingerprint': 'f' * 64,
            'approvedAt': '2026-01-01T00:00:00Z',
          },
        },
      ],
    });

    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('custom-agent-import')));
    await tester.pumpAndSettle();

    expect(
      find.text('Imported 1 agent. Review each one before it can run.'),
      findsOneWidget,
    );
    expect(find.text('Kimi'), findsOneWidget);
    expect(find.text('needs approval'), findsOneWidget);
    final stored = (await tester.runAsync(service.listCustomProviders))!;
    expect(stored.single.isCommandApproved, isFalse);
    await unmount(tester);
  });

  testWidgets('import shows why a document was rejected', (tester) async {
    await pumpCustomProvidersScreen(tester, db);
    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('custom-agent-import-text')),
      jsonEncode({
        'id': 'kimi',
        'label': 'Kimi',
        'command': ['kimi', 'acp'],
        'environmentVariables': {'MOONSHOT_API_KEY': 'sk-secret'},
      }),
    );
    await tester.tap(find.byKey(const ValueKey('custom-agent-import')));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('List environment variables by name only'),
      findsOneWidget,
    );
    await unmount(tester);
  });

  testWidgets('export copies definitions without approvals or values', (
    tester,
  ) async {
    final service = AcpCustomProviderService(SettingsService(db));
    late AcpCustomProviderDefinition created;
    await tester.runAsync(() async {
      created = await service.create(
        label: 'Goose',
        launchCommand: AcpLaunchCommand(
          executable: 'goose',
          arguments: const ['acp'],
        ),
        environmentVariableNames: ['OPENAI_API_KEY'],
      );
      await service.approve(
        created.id,
        reviewedFingerprint: created.fingerprint,
      );
    });
    await pumpCustomProvidersScreen(tester, db);

    await tester.tap(findTooltip('More actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export all'));
    await tester.pumpAndSettle();

    expect(clipboard.text, isNotNull);
    expect(clipboard.text, contains('OPENAI_API_KEY'));
    expect(clipboard.text, isNot(contains('approval')));
    expect(clipboard.text, isNot(contains(created.fingerprint)));
    expect(
      find.textContaining('Environment variables are listed by name only'),
      findsOneWidget,
    );
    await unmount(tester);
  });

  testWidgets('deleting asks first and removes the agent', (tester) async {
    final service = AcpCustomProviderService(SettingsService(db));
    await tester.runAsync(
      () => service.create(
        label: 'Goose',
        launchCommand: AcpLaunchCommand(executable: 'goose'),
      ),
    );
    await pumpCustomProvidersScreen(tester, db);

    await tester.tap(find.text('Goose'));
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(find.text('no custom agents'), findsOneWidget);
    await unmount(tester);
  });

  test('argv display quotes only what needs quoting', () {
    expect(
      formatAcpArgvForDisplay(const [
        '/usr/local/bin/goose',
        'acp',
        '--name=dev',
        'two words',
        "it's",
        '',
        r'$HOME',
      ]),
      r"/usr/local/bin/goose acp --name=dev 'two words' 'it'\''s' '' '$HOME'",
    );
    expect(formatAcpFingerprintForDisplay('0123456789'), '0123 4567 89');
    expect(parseAcpArgumentLines('a\n\n b \r\n\n'), ['a', '', ' b ']);
  });
}
