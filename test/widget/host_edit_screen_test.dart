// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/drift.dart' show InvalidDataException, Value;
import 'package:flutter/services.dart'
    show LogicalKeyboardKey, MissingPluginException;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_worktree.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/models/port_proxy_name.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_themes.dart' as themes;
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/app_permission_service.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/telemetry_service.dart';
import 'package:monkeyssh/domain/services/wifi_network_service.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/screens/host_edit_screen.dart';
import 'package:monkeyssh/presentation/widgets/agent_tool_icon.dart';
import 'package:monkeyssh/presentation/widgets/host_agent_features_section.dart';
import 'package:monkeyssh/presentation/widgets/terminal_theme_picker.dart';

import '../helpers/host_edit_fixture.dart';
import '../helpers/tooltip_finder.dart';

Host _testHost({
  required int id,
  required String label,
  required bool autoConnectRequiresConfirmation,
  String? password,
  int? keyId,
  String? autoConnectCommand,
  int? autoConnectSnippetId,
  String? tmuxSessionName,
  String? tmuxWorkingDirectory,
  String? tmuxExtraFlags,
  String? remoteMuxBackend,
  String? terminalThemeLightId,
  String? terminalThemeDarkId,
  String? terminalFontFamily,
}) => Host(
  id: id,
  label: label,
  hostname: 'imported.example.com',
  port: 22,
  username: 'root',
  password: password,
  keyId: keyId,
  isFavorite: false,
  createdAt: DateTime(2024),
  updatedAt: DateTime(2024),
  autoConnectCommand: autoConnectCommand,
  autoConnectSnippetId: autoConnectSnippetId,
  autoConnectRequiresConfirmation: autoConnectRequiresConfirmation,
  autoForwardPorts: false,
  tmuxSessionName: tmuxSessionName,
  tmuxWorkingDirectory: tmuxWorkingDirectory,
  tmuxExtraFlags: tmuxExtraFlags,
  remoteMuxBackend: remoteMuxBackend,
  terminalThemeLightId: terminalThemeLightId,
  terminalThemeDarkId: terminalThemeDarkId,
  terminalFontFamily: terminalFontFamily,
  sortOrder: 0,
  notifyAgentAttention: true,
  notifyAgentFinished: true,
  notifyWindowAlerts: true,
  notifyShellNotifications: true,
  pushWhenClosed: true,
  agentHandoff: false,
  agentOrchestrator: false,
  connectOnLaunch: false,
  requirePostQuantum: false,
);

Snippet _testSnippet({
  required int id,
  required String name,
  required String command,
}) => Snippet(
  id: id,
  name: name,
  command: command,
  autoExecute: false,
  createdAt: DateTime(2024),
  usageCount: 0,
  sortOrder: 0,
);

class _MockMonetizationService extends Mock implements MonetizationService {}

class _MockAgentLaunchPresetService extends Mock
    implements AgentLaunchPresetService {}

const _proMonetizationState = MonetizationState(
  billingAvailability: MonetizationBillingAvailability.available,
  entitlements: MonetizationEntitlements.pro(),
  offers: [],
  debugUnlockAvailable: false,
  debugUnlocked: false,
);

MonetizationService _buildProMonetizationService() {
  final service = _MockMonetizationService();
  when(() => service.currentState).thenReturn(_proMonetizationState);
  when(() => service.canUseFeature(MonetizationFeature.hostSpecificThemes))
      .thenAnswer((_) async => true);
  when(() => service.states)
      .thenAnswer((_) => Stream.value(_proMonetizationState));
  when(() => service.canUseFeature(MonetizationFeature.autoConnectAutomation))
      .thenAnswer((_) async => true);
  when(() => service.canUseFeature(MonetizationFeature.agentLaunchPresets))
      .thenAnswer((_) async => true);
  // ignore: unnecessary_lambdas
  when(() => service.initialize()).thenAnswer((_) => Future<void>.value());
  return service;
}

class _FixedWifiNetworkService extends WifiNetworkService {
  _FixedWifiNetworkService(this.permission, {this.reply, this.ssid});

  final WifiPermissionStatus permission;
  final String? ssid;

  /// When set, requestPermission returns this instead of [permission].
  final Future<WifiPermissionStatus>? reply;

  @override
  Future<WifiPermissionStatus> requestPermission() async => reply ?? permission;

  @override
  Future<String?> getCurrentSsid() async => ssid;
}

/// The permissions channel was never registered (a build bug).
class _MissingChannelWifiNetworkService extends WifiNetworkService {
  @override
  Future<WifiPermissionStatus> requestPermission() async =>
      throw MissingPluginException('No implementation found');
}

class _CapturingTestConnectionSshService extends SshService {
  _CapturingTestConnectionSshService({
    super.hostRepository,
    super.keyRepository,
    super.wifiNetworkService,
  });

  SshConnectionConfig? capturedConfig;

  @override
  Future<SshConnectionResult> connect(
    SshConnectionConfig config, {
    ConnectionProgressCallback? onProgress,
    bool isJumpHost = false,
    SshConnectionCancellationToken? cancellationToken,
  }) async {
    capturedConfig = config;
    return const SshConnectionResult(success: false, error: 'captured');
  }
}

class _RecordingTelemetryService extends TelemetryService {
  _RecordingTelemetryService()
    : super(
        status: TelemetryServiceStatus.disabledByBuild,
        collectionEnabled: false,
        diagnosticsLogger: const NoopDiagnosticsLogger(),
      );

  final nonFatalErrors = <Object>[];

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required bool fatal,
    bool absorbed = false,
  }) async {
    if (!fatal) nonFatalErrors.add(error);
  }
}

class _RecordingAppPermissionService extends AppPermissionService {
  int openAppSettingsCalls = 0;

  @override
  Future<bool> openAppSettings() async {
    openAppSettingsCalls++;
    return true;
  }
}

/// Also saves the jump host the edited host goes through.
class _BastionHostRepository extends FakeHostRepository {
  _BastionHostRepository({
    required super.host,
    required super.database,
    required super.encryptionService,
  });

  static final _bastion = _testHost(
    id: 2,
    label: 'Bastion',
    autoConnectRequiresConfirmation: false,
  );

  @override
  Future<Host?> getById(int id) async =>
      id == _bastion.id ? _bastion : super.getById(id);

  @override
  Stream<List<Host>> watchAll() =>
      super.watchAll().map((hosts) => [...hosts, _bastion]);
}

class _RejectingHostRepository extends FakeHostRepository {
  _RejectingHostRepository({
    required super.host,
    required super.database,
    required super.encryptionService,
    required this.saveError,
    required this.unreadablePassword,
    this.saveDelay,
  });

  final Exception? saveError;
  final bool unreadablePassword;

  /// Real async gap before the save resolves, so a frame can be pumped while
  /// the save is in flight.
  final Duration? saveDelay;

  @override
  bool hasUnreadablePassword(int hostId) => unreadablePassword;

  @override
  Future<int> insert(HostsCompanion host) async {
    if (saveDelay case final delay?) await Future<void>.delayed(delay);
    if (saveError case final error?) throw error;
    return super.insert(host);
  }
}

Future<({FakeHostRepository hostRepository})> _pumpHostCreateScreen(
  WidgetTester tester, {
  bool hasPro = false,
  Exception? saveError,
  Duration? saveDelay,
  bool unreadablePassword = false,
  List<Snippet> snippets = const [],
  String? savedHostSession,
}) async {
  final fixture = HostEditFixture(
    host: _testHost(
      id: 1,
      label: 'Unused Host',
      autoConnectRequiresConfirmation: false,
      tmuxSessionName: savedHostSession,
    ),
  );
  final hostRepository = _RejectingHostRepository(
    host: fixture.host,
    database: fixture.database,
    encryptionService: fixture.encryptionService,
    saveError: saveError,
    saveDelay: saveDelay,
    unreadablePassword: unreadablePassword,
  );
  final presetService = _MockAgentLaunchPresetService();
  when(() => presetService.getPresetForHost(any()))
      .thenAnswer((_) async => null);
  when(() => presetService.setPresetForHost(any(), any()))
      .thenAnswer((_) async {});
  when(() => presetService.deletePresetForHost(any())).thenAnswer((_) async {});

  await fixture.setSurfaceSize(tester);
  await fixture.pump(
    tester,
    createHost: !unreadablePassword,
    snippets: snippets,
    hostRepository: hostRepository,
    overrides: [
      if (hasPro) ...[
        monetizationServiceProvider.overrideWithValue(
          _buildProMonetizationService(),
        ),
        monetizationStateProvider.overrideWith(
          (ref) => Stream.value(_proMonetizationState),
        ),
      ],
      agentLaunchPresetServiceProvider.overrideWithValue(presetService),
    ],
  );
  return (hostRepository: hostRepository);
}

Future<void> _fillRequiredHostFields(WidgetTester tester) async {
  await tester.enterText(find.byKey(const Key('host-label-field')), 'New Host');
  await tester.enterText(
    find.byKey(const Key('host-hostname-field')),
    'new.example.com',
  );
  await tester.enterText(find.byKey(const Key('host-username-field')), 'root');
}

Future<void> _openAlertControls(WidgetTester tester, Finder customize) async {
  // Finish the focused field's reveal before moving the form to the switch.
  tester.binding.focusManager.primaryFocus?.unfocus();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await Scrollable.ensureVisible(tester.element(customize), alignment: 0.5);
  await tester.pump();
  await tester.tap(find.text('Customize').hitTestable());
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _selectStartupMode(WidgetTester tester, String label) async {
  final formScroll = find.byType(Scrollable).first;
  final startupModeField = find.byKey(const Key('host-startup-mode-field'));
  await tester.scrollUntilVisible(
    startupModeField,
    200,
    scrollable: formScroll,
  );
  await tester.ensureVisible(startupModeField);
  await tester.tap(startupModeField);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(find.text(label).last, warnIfMissed: false);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _tapBottomSave(
  WidgetTester tester, {
  Duration duration = const Duration(milliseconds: 600),
}) async {
  final saveButton = find.byKey(
    const Key('host-save-button'),
    skipOffstage: false,
  );
  await tester.scrollUntilVisible(
    saveButton,
    200,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.ensureVisible(saveButton);
  tester.widget<FilledButton>(saveButton).onPressed!();
  await tester.pump();
  await tester.pump(duration);
  await tester.pump();
}

bool _textFieldHasFocus(WidgetTester tester, Key fieldKey) {
  final editableText = tester.widget<EditableText>(
    find.descendant(
      of: find.byKey(fieldKey),
      matching: find.byType(EditableText),
    ),
  );
  return editableText.focusNode.hasFocus;
}

String _fieldText(WidgetTester tester, Key fieldKey) {
  final editableText = tester.widget<EditableText>(
    find.descendant(
      of: find.byKey(fieldKey),
      matching: find.byType(EditableText),
    ),
  );
  return editableText.controller.text;
}

void main() {
  setUpAll(() {
    registerFallbackValue(const AgentLaunchPreset(tool: AgentLaunchTool.codex));
  });

  group('HostEditScreen', () {
    group('editing a missing host', () {
      late HostEditFixture fixture;
      late HostRepository repository;

      setUp(() {
        fixture = HostEditFixture(
          host: _testHost(
            id: 1,
            label: 'Original',
            autoConnectRequiresConfirmation: false,
          ),
        );
        repository = HostRepository(
          fixture.database,
          fixture.encryptionService,
        );
      });

      testWidgets('a stale edit link never offers a blank form', (
        tester,
      ) async {
        await fixture.pump(tester, hostRepository: repository);

        expect(find.textContaining('no longer exists'), findsOneWidget);
        expect(find.byKey(const Key('host-label-field')), findsNothing);
        expect(
          find.byKey(const Key('host-save-button'), skipOffstage: false),
          findsNothing,
        );
        await tester.pageBack();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(HostEditScreen), findsNothing);
      });

      testWidgets('deletion during an edit keeps the unsaved draft', (
        tester,
      ) async {
        final db = fixture.database;
        await db.into(db.hosts).insert(fixture.host);
        await fixture.pump(tester, hostRepository: repository);
        expect(find.text('Original'), findsOneWidget);
        await tester.enterText(
          find.byKey(const Key('host-label-field')),
          'Edited',
        );
        expect(await db.delete(db.hosts).go(), 1);
        await _tapBottomSave(tester);

        expect(find.textContaining('no longer exists'), findsOneWidget);
        expect(find.text('Host updated'), findsNothing);
        expect(find.text('Edited', skipOffstage: false), findsOneWidget);
        expect(await repository.getAll(), isEmpty);
        await tester.pageBack();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Discard changes?'), findsOneWidget);
      });
    });

    testWidgets(
      'scrolls to the first base field and summarizes validation errors',
      (tester) async {
        final harness = await _pumpHostCreateScreen(tester);

        await _tapBottomSave(tester);

        expect(find.text('Fix label to save this host'), findsOneWidget);
        expect(find.text('Please enter a label'), findsOneWidget);
        expect(
          _textFieldHasFocus(tester, const Key('host-label-field')),
          isTrue,
        );
        expect(harness.hostRepository.insertedHost, isNull);
      },
    );

    testWidgets('prompts to re-enter an unreadable saved password', (
      tester,
    ) async {
      await _pumpHostCreateScreen(tester, unreadablePassword: true);
      expect(
        find.text('Saved password could not be read. Re-enter it to connect.'),
        findsOneWidget,
      );
      final passwordField = tester.widget<TextFormField>(
        find.ancestor(
          of: find.text('Password (optional)'),
          matching: find.byType(TextFormField),
        ),
      );
      expect(passwordField.controller!.text, isEmpty);
      expect(tester.takeException(), isNull);
    });

    for (final field in ['label', 'hostname', 'username']) {
      testWidgets('rejects an oversized $field before persistence', (
        tester,
      ) async {
        final harness = await _pumpHostCreateScreen(tester);
        await _fillRequiredHostFields(tester);
        final fieldKey = Key('host-$field-field');
        await tester.enterText(find.byKey(fieldKey), 'a' * 255 + ' ');

        await _tapBottomSave(tester);

        final label = '${field[0].toUpperCase()}${field.substring(1)}';
        expect(
          find.text('$label must be 255 characters or fewer'),
          findsWidgets,
        );
        expect(_textFieldHasFocus(tester, fieldKey), isTrue);
        expect(harness.hostRepository.insertedHost, isNull);
        expect(tester.takeException(), isNull);

        // The database boundary is inclusive, and correcting the input works.
        await tester.enterText(find.byKey(fieldKey), 'a' * 255);
        await _tapBottomSave(tester);
        expect(harness.hostRepository.insertedHost, isNotNull);
      });
    }

    testWidgets('saves the hostname and username without stray spaces', (
      tester,
    ) async {
      final harness = await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      final hostname = find.byKey(const Key('host-hostname-field'));
      await tester.enterText(hostname, '  ');
      await tester.enterText(
        find.byKey(const Key('host-username-field')),
        'root ',
      );

      await _tapBottomSave(tester);
      expect(find.text('Please enter a hostname'), findsOneWidget);
      expect(harness.hostRepository.insertedHost, isNull);

      await tester.enterText(hostname, ' new.example.com ');
      await _tapBottomSave(tester);
      final saved = harness.hostRepository.insertedHost!;
      expect(saved.hostname.value, 'new.example.com');
      expect(saved.username.value, 'root');
    });

    for (final error in <Exception>[
      InvalidDataException('invalid stored data'),
      const FormatException('invalid saved credential'),
    ]) {
      testWidgets(
        'shows save validation for ${error.runtimeType} without reporting a framework error',
        (tester) async {
          final harness = await _pumpHostCreateScreen(tester, saveError: error);
          await _fillRequiredHostFields(tester);

          await _tapBottomSave(tester);

          expect(tester.takeException(), isNull);
          expect(find.byType(HostEditScreen), findsOneWidget);
          expect(harness.hostRepository.insertedHost, isNull);
          expect(
            find.text(
              error is InvalidDataException
                  ? 'Couldn’t save this host. Check the field values and try again.'
                  : 'Couldn’t read the saved credentials. Re-enter the password or import the SSH key again.',
            ),
            findsOneWidget,
          );
          final saveButton = tester.widget<FilledButton>(
            find.byKey(const Key('host-save-button')),
          );
          expect(saveButton.onPressed, isNotNull);
        },
      );
    }

    testWidgets('post-quantum SSH is opt-in and saved with the host', (
      tester,
    ) async {
      final harness = await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      final toggle = find.byKey(const Key('host-require-pq-switch'));
      await tester.scrollUntilVisible(
        toggle,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      await tester.tap(toggle);
      await tester.pump();
      expect(
        find.textContaining('keyboard-interactive login are off'),
        findsOneWidget,
      );
      await _tapBottomSave(tester);
      expect(
        harness.hostRepository.insertedHost!.requirePostQuantum.value,
        isTrue,
      );
    });

    testWidgets('saves connect when the app opens', (tester) async {
      final harness = await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      final switchFinder = find.byKey(
        const Key('host-connect-on-launch-switch'),
      );
      await tester.scrollUntilVisible(
        switchFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(switchFinder);
      await tester.pump();
      await _tapBottomSave(tester);

      expect(
        harness.hostRepository.insertedHost!.connectOnLaunch.value,
        isTrue,
      );
    });

    testWidgets('saves automatic forwarding and a custom proxy domain', (
      tester,
    ) async {
      final harness = await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      final switchFinder = find.byKey(
        const Key('host-auto-forward-ports-switch'),
      );
      await tester.scrollUntilVisible(
        switchFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(switchFinder);
      await tester.pump();

      final proxyNameField = find.byKey(
        const Key('host-port-proxy-name-field'),
      );
      expect(proxyNameField, findsOneWidget);
      await tester.enterText(proxyNameField, 'my.dev');
      await _tapBottomSave(tester);

      final insertedHost = harness.hostRepository.insertedHost;
      expect(insertedHost, isNotNull);
      expect(insertedHost!.autoForwardPorts.value, isTrue);
      expect(insertedHost.portProxyName.value, 'my.dev');
    });

    testWidgets('does not promise an unresolved generated proxy name', (
      tester,
    ) async {
      await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      final switchFinder = find.byKey(
        const Key('host-auto-forward-ports-switch'),
      );
      await tester.scrollUntilVisible(
        switchFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(switchFinder);
      await tester.pump();

      final proxyNameField = find.byKey(
        const Key('host-port-proxy-name-field'),
      );
      InputDecoration proxyNameDecoration() => tester
          .widget<InputDecorator>(
            find.descendant(
              of: proxyNameField,
              matching: find.byType(InputDecorator),
            ),
          )
          .decoration;
      expect(proxyNameDecoration().hintText, isNull);
      expect(
        proxyNameDecoration().helperText,
        'Leave blank to generate a unique name from the host label.',
      );
    });

    testWidgets('focuses an invalid automatic proxy domain on save', (
      tester,
    ) async {
      final harness = await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      final switchFinder = find.byKey(
        const Key('host-auto-forward-ports-switch'),
      );
      await tester.scrollUntilVisible(
        switchFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(switchFinder);
      await tester.pump();
      await tester.enterText(
        find.byKey(const Key('host-port-proxy-name-field')),
        '-invalid',
      );

      await _tapBottomSave(tester);

      expect(find.text('Fix proxy domain to save this host'), findsOneWidget);
      expect(
        _textFieldHasFocus(tester, const Key('host-port-proxy-name-field')),
        isTrue,
      );
      expect(harness.hostRepository.insertedHost, isNull);
    });

    testWidgets(
      'keeps the form mounted while saving so a proxy-name conflict can be '
      'focused',
      (tester) async {
        final harness = await _pumpHostCreateScreen(
          tester,
          saveError: PortProxyNameConflictException('my.dev'),
          saveDelay: const Duration(milliseconds: 50),
        );
        await _fillRequiredHostFields(tester);
        final switchFinder = find.byKey(
          const Key('host-auto-forward-ports-switch'),
        );
        await tester.scrollUntilVisible(
          switchFinder,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(switchFinder);
        await tester.pump();
        const proxyNameKey = Key('host-port-proxy-name-field');
        await tester.enterText(find.byKey(proxyNameKey), 'my.dev');

        final saveButton = find.byKey(
          const Key('host-save-button'),
          skipOffstage: false,
        );
        await tester.scrollUntilVisible(
          saveButton,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        tester.widget<FilledButton>(saveButton).onPressed!();
        await tester.pump();

        // The save is in flight: the form must still be on screen.
        expect(find.byKey(proxyNameKey), findsOneWidget);

        // Let the save resolve, then the snackbar and scroll animations run.
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));

        expect(
          find.textContaining('Choose a different proxy domain.'),
          findsOneWidget,
        );
        expect(_textFieldHasFocus(tester, proxyNameKey), isTrue);
        expect(harness.hostRepository.insertedHost, isNull);
      },
    );

    testWidgets('warns before leaving with unsaved host changes', (
      tester,
    ) async {
      await _pumpHostCreateScreen(tester);

      await tester.enterText(
        find.byKey(const Key('host-label-field')),
        'Unsaved Host',
      );
      await tester.pump();
      await tester.pageBack();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('Discard changes?'), findsOneWidget);

      await tester.tap(find.text('Keep editing'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(HostEditScreen), findsOneWidget);

      await tester.pageBack();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Discard'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(seconds: 2));

      expect(find.byType(HostEditScreen), findsNothing);
    });

    testWidgets('lets long host guidance text wrap', (tester) async {
      await _pumpHostCreateScreen(tester, hasPro: true);

      await _selectStartupMode(tester, 'Launch coding agent');

      final backendField = tester
          .widget<DropdownButtonFormField<RemoteMuxBackend>>(
            find.byKey(const Key('host-agent-mux-backend-field')),
          );
      expect(backendField.decoration.helperMaxLines, greaterThan(1));

      final agentSessionField = tester.widget<TextField>(
        find.descendant(
          of: find.byKey(const Key('host-agent-tmux-session-field')),
          matching: find.byType(TextField),
        ),
      );
      expect(agentSessionField.decoration!.helperMaxLines, greaterThan(1));
    });

    testWidgets('shows explicit MonkeyMux and tmux startup choices', (
      tester,
    ) async {
      await _pumpHostCreateScreen(tester, hasPro: true);

      final startupModeField = find.byKey(const Key('host-startup-mode-field'));
      await tester.scrollUntilVisible(
        startupModeField,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(startupModeField);
      await tester.tap(startupModeField);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('MonkeyMux'), findsOneWidget);
      expect(find.text('tmux'), findsOneWidget);
      expect(find.text('Automatic windows'), findsNothing);
    });

    testWidgets('retains tmux session config when switching to coding agent', (
      tester,
    ) async {
      await _pumpHostCreateScreen(tester, hasPro: true);
      await _fillRequiredHostFields(tester);
      await _selectStartupMode(tester, 'tmux');

      await tester.enterText(
        find.byKey(const Key('host-tmux-session-field')),
        'workspace',
      );
      await tester.enterText(
        find.byKey(const Key('host-tmux-working-directory-field')),
        '~/src/app',
      );
      await tester.enterText(
        find.byKey(const Key('host-tmux-extra-flags-field')),
        '-x 160',
      );
      await tester.pump();

      await _selectStartupMode(tester, 'Launch coding agent');

      expect(
        _fieldText(tester, const Key('host-agent-tmux-session-field')),
        'workspace',
      );
      expect(
        _fieldText(tester, const Key('host-agent-working-directory-field')),
        '~/src/app',
      );
      // The agent tmux flags field only renders when the carried-over tmux
      // backend is applied, so its presence and value confirm both.
      expect(
        find.byKey(const Key('host-agent-tmux-extra-flags-field')),
        findsOneWidget,
      );
      expect(
        _fieldText(tester, const Key('host-agent-tmux-extra-flags-field')),
        '-x 160',
      );
    });

    testWidgets(
      'retains coding agent session config when switching to tmux startup',
      (tester) async {
        await _pumpHostCreateScreen(tester, hasPro: true);
        await _fillRequiredHostFields(tester);
        await _selectStartupMode(tester, 'Launch coding agent');

        await tester.enterText(
          find.byKey(const Key('host-agent-tmux-session-field')),
          'agent-workspace',
        );
        await tester.enterText(
          find.byKey(const Key('host-agent-working-directory-field')),
          '~/src/agent',
        );
        await tester.pump();

        await _selectStartupMode(tester, 'tmux');

        expect(
          _fieldText(tester, const Key('host-tmux-session-field')),
          'agent-workspace',
        );
        expect(
          _fieldText(tester, const Key('host-tmux-working-directory-field')),
          '~/src/agent',
        );
      },
    );

    testWidgets('does not overwrite existing coding agent values on switch', (
      tester,
    ) async {
      await _pumpHostCreateScreen(tester, hasPro: true);
      await _fillRequiredHostFields(tester);

      await _selectStartupMode(tester, 'Launch coding agent');
      await tester.enterText(
        find.byKey(const Key('host-agent-tmux-session-field')),
        'agent-session',
      );
      await tester.pump();

      await _selectStartupMode(tester, 'tmux');
      await tester.enterText(
        find.byKey(const Key('host-tmux-session-field')),
        'tmux-session',
      );
      await tester.pump();

      await _selectStartupMode(tester, 'Launch coding agent');

      expect(
        _fieldText(tester, const Key('host-agent-tmux-session-field')),
        'agent-session',
      );
    });

    for (final mode in ['MonkeyMux', 'tmux', 'Plain SSH']) {
      testWidgets('$mode projects suggest a name, reject duplicates and save', (
        tester,
      ) async {
        Future<void> advance() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
        }

        final harness = await _pumpHostCreateScreen(tester);
        await _fillRequiredHostFields(tester);
        if (mode != 'Plain SSH') await _selectStartupMode(tester, mode);
        await tester.ensureVisible(find.text('Add project'));
        await tester.tap(find.text('Add project'));
        await advance();
        const name = Key('project-workspace');
        const path = Key('project-directory');
        await tester.enterText(find.byKey(path), '~/src/web client/');
        expect(_fieldText(tester, name), 'web-client');
        if (mode != 'Plain SSH') {
          await tester.enterText(find.byKey(name), 'new-host');
          await tester.tap(find.widgetWithText(FilledButton, 'Add project'));
          await advance();
          expect(
            find.text('This project is already on this host'),
            findsOneWidget,
          );
        }
        await tester.enterText(find.byKey(name), 'web');
        await tester.tap(find.widgetWithText(FilledButton, 'Add project'));
        await advance();
        await tester.ensureVisible(find.text('web'));
        await tester.tap(find.text('web'));
        await advance();
        await tester.enterText(find.byKey(path), '~/src/frontend');
        await tester.tap(find.widgetWithText(FilledButton, 'Done'));
        await advance();
        await _tapBottomSave(tester);
        final saved = harness.hostRepository.insertedHost!;
        expect(
          saved.tmuxSessionName.value,
          mode == 'Plain SSH' ? null : 'new-host',
        );
        expect(decodeHostProjects(saved.projectDirectories.value), [
          const HostProject(name: 'web', directory: '~/src/frontend'),
        ]);
      });
    }

    testWidgets(
      'switching to tmux requires fixing incompatible project names',
      (tester) async {
        final harness = await _pumpHostCreateScreen(tester);
        await _fillRequiredHostFields(tester);
        await tester.ensureVisible(find.text('Add project'));
        await tester.tap(find.text('Add project'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.enterText(
          find.byKey(const Key('project-directory')),
          '/src/v1.2',
        );
        await tester.enterText(
          find.byKey(const Key('project-workspace')),
          'v1.2',
        );
        await tester.tap(find.widgetWithText(FilledButton, 'Add project'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _selectStartupMode(tester, 'tmux');
        await _tapBottomSave(tester);
        expect(harness.hostRepository.insertedHost, isNull);
        expect(find.textContaining('Rename “v1.2”'), findsOneWidget);
      },
    );

    testWidgets(
      'project theme selection and reset are independent of the primary workspace',
      (tester) async {
        final harness = await _pumpHostCreateScreen(tester, hasPro: true);
        await _fillRequiredHostFields(tester);
        await _selectStartupMode(tester, 'MonkeyMux');
        Future<void> settle() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump();
        }

        Future<void> tap(Finder finder) async {
          await tester.ensureVisible(finder);
          await tester.tap(finder);
          await settle();
        }

        Future<void> choose(String label) async {
          await tap(find.text(label));
          tester
              .widget<TerminalThemePicker>(find.byType(TerminalThemePicker))
              .onThemeSelected(
                label == 'Light theme'
                    ? themes.TerminalThemes.solarizedLight
                    : themes.TerminalThemes.dracula,
              );
          await settle();
        }

        await tap(find.text('Add project'));
        await tester.enterText(
          find.byKey(const Key('project-directory')),
          '/src/test',
        );
        await tap(find.text('Project theme'));
        await choose('Light theme');
        await tap(findTooltip('Reset to default').last);
        await choose('Dark theme');
        await tap(find.widgetWithText(FilledButton, 'Add project'));
        await tap(find.text('Default project theme'));
        await choose('Light theme');
        await _tapBottomSave(tester);
        final saved = harness.hostRepository.insertedHost!;
        final settings = decodeHostProjectSettings(
          saved.projectDirectories.value,
        );
        expect(settings.primary, (
          light: themes.TerminalThemes.solarizedLight.id,
          dark: null,
        ));
        expect(settings.entries.single.themes, (
          light: null,
          dark: themes.TerminalThemes.dracula.id,
        ));
        expect(saved.terminalThemeLightId.value, isNull);
        expect(saved.terminalThemeDarkId.value, isNull);
      },
    );

    testWidgets('choosing MonkeyMux names the workspace after the label', (
      tester,
    ) async {
      await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      await _selectStartupMode(tester, 'MonkeyMux');
      final session = find.byKey(const Key('host-tmux-session-field'));
      expect(find.text('MonkeyMux workspace name'), findsOneWidget);
      expect(
        tester.widget<TextFormField>(session).controller!.text,
        'new-host',
      );

      // It follows the label until the user types a name of their own.
      await tester.enterText(
        find.byKey(const Key('host-label-field')),
        'Build Box',
      );
      await tester.pump();
      expect(
        tester.widget<TextFormField>(session).controller!.text,
        'build-box',
      );
      await tester.enterText(session, 'mine');
      await tester.enterText(
        find.byKey(const Key('host-label-field')),
        'Other',
      );
      await tester.pump();
      expect(tester.widget<TextFormField>(session).controller!.text, 'mine');
    });

    testWidgets('the suggested workspace follows the destination too', (
      tester,
    ) async {
      // The saved host uses `new-host` on imported.example.com:22.
      await _pumpHostCreateScreen(tester, savedHostSession: 'new-host');
      await tester.enterText(
        find.byKey(const Key('host-label-field')),
        'New Host',
      );
      await _selectStartupMode(tester, 'MonkeyMux');
      final session = find.byKey(const Key('host-tmux-session-field'));
      String name() => tester.widget<TextFormField>(session).controller!.text;
      expect(name(), 'new-host');

      await tester.enterText(
        find.byKey(const Key('host-hostname-field')),
        'imported.example.com',
      );
      await tester.pump();
      expect(name(), 'new-host-2');

      await tester.enterText(find.byKey(const Key('host-port-field')), '2222');
      await tester.pump();
      expect(name(), 'new-host');
    });

    testWidgets('draft mute uses the current name and waits for Save', (
      tester,
    ) async {
      await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      await tester.enterText(
        find.byKey(const Key('host-label-field')),
        'Renamed box',
      );
      tester.binding.focusManager.primaryFocus?.unfocus();
      Future<void> advance() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump();
      }

      await advance();
      final mute = find.text('Mute this host');
      await tester.ensureVisible(mute);
      await advance();
      await tester.tap(mute.hitTestable());
      await advance();
      expect(find.text('Mute Renamed box?'), findsOneWidget);
      await tester.tap(find.text('1 hour'));
      await advance();
      expect(find.textContaining('Save to mute until'), findsOneWidget);
      expect(find.textContaining('Muted until'), findsNothing);
      await tester.ensureVisible(find.text('Unmute'));
      await advance();
      await tester.tap(find.text('Unmute'));
      await advance();
      expect(find.textContaining('Save to mute'), findsNothing);
      expect(find.textContaining('Save to unmute'), findsNothing);
      expect(mute, findsOneWidget);
    });

    testWidgets(
      'saved mute stays in effect until the narrow Edit Host form is saved',
      (tester) async {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(320, 820);
        tester.platformDispatcher.textScaleFactorTestValue = 1.6;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final fixture = HostEditFixture(
          host:
              _testHost(
                id: 1,
                label: 'Dev box',
                autoConnectRequiresConfirmation: false,
                tmuxSessionName: 'demo',
                remoteMuxBackend: 'monkeyMux',
              ).copyWith(
                notificationsMutedUntilMs: Value(
                  DateTime.now()
                      .add(const Duration(hours: 1))
                      .millisecondsSinceEpoch,
                ),
              ),
        );
        await fixture.pump(tester);
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.textContaining('Muted until'), findsOneWidget);
        final unmute = find.text('Unmute');
        await Scrollable.ensureVisible(tester.element(unmute), alignment: .5);
        await tester.pump();
        await tester.tap(unmute.hitTestable());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Save to unmute this host.'), findsOneWidget);
        expect(fixture.hostRepository.updatedHost, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('notifications offer only what the startup choice can raise', (
      tester,
    ) async {
      await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      final section = find.byKey(const Key('host-notifications-section'));
      Finder row(String kind) => find.descendant(
        of: section,
        matching: find.byKey(ValueKey('host-notify-$kind')),
      );

      // A plain shell: shell notifications, and what MonkeyMux would add.
      final customize = find.byKey(const ValueKey('host-notify-customize'));
      expect(row('shellNotifications'), findsNothing);
      await _openAlertControls(tester, customize);
      expect(row('shellNotifications'), findsOneWidget);
      expect(row('windowAlerts'), findsNothing);
      expect(row('agentAttention'), findsNothing);
      expect(
        find.byKey(const ValueKey('host-notify-monkeymux-note')),
        findsOneWidget,
      );

      await _selectStartupMode(tester, 'tmux');
      expect(row('windowAlerts'), findsOneWidget);
      expect(row('agentAttention'), findsNothing);

      await _selectStartupMode(tester, 'MonkeyMux');
      for (final kind in [
        'agentAttention',
        'agentFinished',
        'windowAlerts',
        'shellNotifications',
      ]) {
        expect(row(kind), findsOneWidget, reason: kind);
      }
      expect(
        find.byKey(const ValueKey('host-notify-monkeymux-note')),
        findsNothing,
      );
    });

    testWidgets('Use MonkeyMux switches a plain-shell host and names its '
        'workspace', (tester) async {
      await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      final use = find.byKey(const ValueKey('host-notify-use-monkeymux'));
      await tester.scrollUntilVisible(
        use,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(use);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        tester
            .widget<TextFormField>(
              find.byKey(const Key('host-tmux-session-field')),
            )
            .controller!
            .text,
        'new-host',
      );
      expect(find.text('Only when you need me'), findsOneWidget);
    });

    testWidgets('a turned-off notification kind is saved on the host', (
      tester,
    ) async {
      final harness = await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      final customize = find.byKey(const ValueKey('host-notify-customize'));
      await _openAlertControls(tester, customize);
      final shell = find.byKey(
        const ValueKey('host-notify-shellNotifications'),
      );
      await tester.scrollUntilVisible(
        shell,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(shell);
      await tester.pump();
      await _tapBottomSave(tester);
      final inserted = harness.hostRepository.insertedHost!;
      expect(inserted.notifyShellNotifications.value, isFalse);
      expect(inserted.notifyWindowAlerts.value, isTrue);
    });

    testWidgets(
      'agent handoff and workspace orchestrator default off and persist per host',
      (tester) async {
        final harness = await _pumpHostCreateScreen(tester);
        await _fillRequiredHostFields(tester);
        await _selectStartupMode(tester, 'MonkeyMux');

        final handoff = find.byKey(const ValueKey('host-agent-handoff'));
        final orchestrator = find.byKey(
          const ValueKey('host-agent-orchestrator'),
        );
        await tester.scrollUntilVisible(
          handoff,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(handoff);
        await tester.pump();
        expect(tester.widget<SwitchListTile>(handoff).value, isFalse);
        await tester.tap(handoff);
        await tester.pump();

        await tester.scrollUntilVisible(
          orchestrator,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(orchestrator);
        await tester.pump();
        expect(tester.widget<SwitchListTile>(orchestrator).value, isFalse);
        const scope =
            'All workspaces on this remote account use the setting from the '
            'last device or app installation to connect.';
        expect(
          tester.getSemantics(orchestrator).getSemanticsData().label,
          allOf(
            startsWith('Workspace orchestrator'),
            contains('create, read, prompt, and close windows'),
            endsWith(scope),
          ),
        );
        await tester.tap(orchestrator);
        await tester.pump();
        expect(tester.widget<SwitchListTile>(orchestrator).value, isTrue);

        await _tapBottomSave(tester);
        final inserted = harness.hostRepository.insertedHost!;
        expect(inserted.agentHandoff.value, isTrue);
        expect(inserted.agentOrchestrator.value, isTrue);
      },
    );

    testWidgets(
      'narrow agents group keeps the scope and keyboard order at large text',
      (tester) async {
        tester.view
          ..physicalSize = const Size(320, 740)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        tester.platformDispatcher.textScaleFactorTestValue = 1.6;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        var features = const HostAgentFeatures();
        var useMonkeyMux = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: StatefulBuilder(
                  builder: (context, setState) => HostAgentFeaturesSection(
                    sessionKind: HostSessionKind.shell,
                    features: features,
                    onChanged: (next) => setState(() => features = next),
                    onUseMonkeyMux: () => useMonkeyMux = true,
                  ),
                ),
              ),
            ),
          ),
        );
        final orchestrator = find.byKey(
          const ValueKey('host-agent-orchestrator'),
        );
        final scope = find.textContaining(
          'All workspaces on this remote account',
        );
        for (final (tile, label) in [
          (find.byKey(const ValueKey('host-agent-handoff')), 'Agent handoff'),
          (orchestrator, 'Workspace orchestrator'),
        ]) {
          expect(tester.getSize(tile).height, greaterThanOrEqualTo(48));
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pumpAndSettle();
          expect(Focus.of(tester.element(find.text(label))).hasFocus, isTrue);
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(features.agentOrchestrator, isTrue);
        expect(features.agentHandoff, isFalse);
        expect(scope, findsOneWidget);
        expect(
          tester.getSemantics(orchestrator).getSemanticsData().label,
          endsWith(tester.widget<Text>(scope).data!),
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(useMonkeyMux, isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'agents section shows MonkeyMux note when host does not use MonkeyMux',
      (tester) async {
        await _pumpHostCreateScreen(tester);
        await _fillRequiredHostFields(tester);
        final note = find.byKey(const ValueKey('host-agents-monkeymux-note'));
        await tester.scrollUntilVisible(
          note,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(note, findsOneWidget);

        await _selectStartupMode(tester, 'MonkeyMux');
        expect(note, findsNothing);
      },
    );

    testWidgets('scrolls to missing tmux session when saving tmux startup', (
      tester,
    ) async {
      final harness = await _pumpHostCreateScreen(tester);
      await _fillRequiredHostFields(tester);
      await _selectStartupMode(tester, 'tmux');
      // The suggested name is cleared, as a user might.
      await tester.enterText(
        find.byKey(const Key('host-tmux-session-field')),
        '',
      );

      await _tapBottomSave(tester);

      expect(
        find.text('Fix tmux session name to save this host'),
        findsOneWidget,
      );
      expect(find.text('Enter a tmux session name'), findsOneWidget);
      expect(
        _textFieldHasFocus(tester, const Key('host-tmux-session-field')),
        isTrue,
      );
      expect(harness.hostRepository.insertedHost, isNull);
    });

    testWidgets(
      'scrolls to missing custom command when saving custom startup',
      (tester) async {
        final harness = await _pumpHostCreateScreen(tester, hasPro: true);
        await _fillRequiredHostFields(tester);
        await _selectStartupMode(tester, 'Run custom command');

        await _tapBottomSave(tester);

        expect(
          find.text('Fix custom command to save this host'),
          findsOneWidget,
        );
        expect(
          find.text('Enter a command or choose "Plain SSH"'),
          findsOneWidget,
        );
        expect(
          _textFieldHasFocus(
            tester,
            const Key('host-auto-connect-command-field'),
          ),
          isTrue,
        );
        expect(harness.hostRepository.insertedHost, isNull);
      },
    );

    testWidgets('keeps the custom command after a look at the agent startup', (
      tester,
    ) async {
      await _pumpHostCreateScreen(tester, hasPro: true);
      await _selectStartupMode(tester, 'Run custom command');
      const command = Key('host-auto-connect-command-field');
      await tester.enterText(find.byKey(command), 'htop');

      await _selectStartupMode(tester, 'Launch coding agent');
      await _selectStartupMode(tester, 'Run custom command');

      expect(_fieldText(tester, command), 'htop');
    });

    testWidgets('shows one selected coding agent icon in closed dropdown', (
      tester,
    ) async {
      await _pumpHostCreateScreen(tester, hasPro: true);
      await _selectStartupMode(tester, 'Launch coding agent');

      final agentField = find.byKey(const Key('host-agent-tool-field'));
      await tester.ensureVisible(agentField);
      await tester.tap(agentField);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(
        find.widgetWithText(DropdownMenuItem<AgentLaunchTool>, 'Copilot CLI'),
      );
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        find.descendant(of: agentField, matching: find.byType(AgentToolIcon)),
        findsOneWidget,
      );
    });

    testWidgets('scrolls to missing snippet when saving snippet startup', (
      tester,
    ) async {
      final harness = await _pumpHostCreateScreen(
        tester,
        hasPro: true,
        snippets: [
          _testSnippet(id: 7, name: 'Bootstrap', command: 'bootstrap.sh'),
        ],
      );
      await _fillRequiredHostFields(tester);
      await _selectStartupMode(tester, 'Run saved snippet');

      await _tapBottomSave(tester);

      expect(
        find.text('Choose a startup snippet to save this host'),
        findsOneWidget,
      );
      expect(
        find.text('Choose a snippet or select "Plain SSH"'),
        findsOneWidget,
      );
      expect(harness.hostRepository.insertedHost, isNull);
    });

    for (final keys in [false, true]) {
      testWidgets('warns that auto-connect types key tokens, keys=$keys', (
        tester,
      ) async {
        final fixture = HostEditFixture(
          host: _testHost(
            id: 1,
            label: 'Agent Host',
            autoConnectSnippetId: 7,
            autoConnectRequiresConfirmation: false,
          ),
        );
        await fixture.setSurfaceSize(tester);
        await fixture.pump(
          tester,
          snippets: [
            _testSnippet(
              id: 7,
              name: 'Start agent',
              command: keys ? 'claude{key:enter}' : r'echo \{key:enter}',
            ),
          ],
        );

        expect(
          find.byKey(
            const ValueKey('auto-connect-key-snippet-warning'),
            skipOffstage: false,
          ),
          keys ? findsOneWidget : findsNothing,
        );
      });
    }

    testWidgets(
      'preserves imported auto-connect review when saving unrelated edits',
      (tester) async {
        final fixture = HostEditFixture(
          host: _testHost(
            id: 1,
            label: 'Imported Host',
            autoConnectCommand: 'tmux attach',
            autoConnectSnippetId: 7,
            autoConnectRequiresConfirmation: true,
          ),
        );
        await fixture.setSurfaceSize(tester);
        final hostRepository = fixture.hostRepository;

        await fixture.pump(
          tester,
          snippets: [
            _testSnippet(id: 7, name: 'Attach tmux', command: 'tmux attach'),
          ],
          overrides: [
            monetizationStateProvider.overrideWith(
              (ref) => Stream.value(
                const MonetizationState(
                  billingAvailability:
                      MonetizationBillingAvailability.available,
                  entitlements: MonetizationEntitlements.pro(),
                  offers: [],
                  debugUnlockAvailable: false,
                  debugUnlocked: false,
                ),
              ),
            ),
          ],
        );

        await tester.enterText(
          find.byKey(const Key('host-label-field')),
          'Reviewed Host',
        );

        await _tapBottomSave(
          tester,
          duration: const Duration(milliseconds: 300),
        );

        expect(hostRepository.updatedHost, isNotNull);
        expect(hostRepository.updatedHost!.label, 'Reviewed Host');
        expect(hostRepository.updatedHost!.autoConnectCommand, 'tmux attach');
        expect(hostRepository.updatedHost!.autoConnectSnippetId, 7);
        expect(
          hostRepository.updatedHost!.autoConnectRequiresConfirmation,
          isTrue,
        );
      },
    );

    testWidgets('saves tmux startup without a custom command', (tester) async {
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Imported Host',
          autoConnectRequiresConfirmation: false,
          tmuxSessionName: 'old-workspace',
          remoteMuxBackend: RemoteMuxBackend.tmux.storageValue,
        ),
      );
      await fixture.setSurfaceSize(tester);
      final hostRepository = fixture.hostRepository;

      await fixture.pump(tester);

      await tester.enterText(
        find.byKey(const Key('host-tmux-session-field')),
        'workspace',
      );
      await tester.enterText(
        find.byKey(const Key('host-tmux-working-directory-field')),
        '~/src/app',
      );
      await tester.enterText(
        find.byKey(const Key('host-tmux-extra-flags-field')),
        '-f ~/.tmux.conf',
      );

      await _tapBottomSave(tester, duration: const Duration(milliseconds: 300));

      expect(hostRepository.updatedHost, isNotNull);
      expect(hostRepository.updatedHost!.autoConnectCommand, isNull);
      expect(hostRepository.updatedHost!.autoConnectSnippetId, isNull);
      expect(
        hostRepository.updatedHost!.autoConnectRequiresConfirmation,
        isFalse,
      );
      expect(hostRepository.updatedHost!.tmuxSessionName, 'workspace');
      expect(hostRepository.updatedHost!.tmuxWorkingDirectory, '~/src/app');
      expect(hostRepository.updatedHost!.tmuxExtraFlags, '-f ~/.tmux.conf');
    });

    testWidgets(
      'adds the tmux status bar command when the checkbox is enabled',
      (tester) async {
        final fixture = HostEditFixture(
          host: _testHost(
            id: 1,
            label: 'Imported Host',
            autoConnectRequiresConfirmation: false,
            tmuxSessionName: 'old-workspace',
            remoteMuxBackend: RemoteMuxBackend.tmux.storageValue,
          ),
        );
        await fixture.setSurfaceSize(tester);
        final hostRepository = fixture.hostRepository;

        await fixture.pump(tester);

        await tester.enterText(
          find.byKey(const Key('host-tmux-session-field')),
          'workspace',
        );
        await tester.enterText(
          find.byKey(const Key('host-tmux-extra-flags-field')),
          '-f ~/.tmux.conf',
        );
        final statusBarCheckbox = tester.widget<CheckboxListTile>(
          find.byKey(const Key('host-tmux-disable-status-bar-checkbox')),
        );
        statusBarCheckbox.onChanged!(true);
        await tester.pump();

        await _tapBottomSave(
          tester,
          duration: const Duration(milliseconds: 300),
        );

        expect(hostRepository.updatedHost, isNotNull);
        expect(
          hostRepository.updatedHost!.tmuxExtraFlags,
          r'-f ~/.tmux.conf \; set status off',
        );
      },
    );

    testWidgets('loads an existing tmux status bar command into the checkbox', (
      tester,
    ) async {
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Imported Host',
          autoConnectRequiresConfirmation: false,
          tmuxSessionName: 'workspace',
          tmuxExtraFlags: r'-f ~/.tmux.conf \; set status off',
          remoteMuxBackend: RemoteMuxBackend.tmux.storageValue,
        ),
      );
      await fixture.setSurfaceSize(tester);
      final hostRepository = fixture.hostRepository;

      await fixture.pump(tester);

      final extraFlagsField = tester.widget<TextFormField>(
        find.byKey(const Key('host-tmux-extra-flags-field')),
      );
      final statusBarCheckbox = tester.widget<CheckboxListTile>(
        find.byKey(const Key('host-tmux-disable-status-bar-checkbox')),
      );

      expect(extraFlagsField.controller!.text, '-f ~/.tmux.conf');
      expect(statusBarCheckbox.value, isTrue);

      await _tapBottomSave(tester, duration: const Duration(milliseconds: 300));

      expect(hostRepository.updatedHost, isNotNull);
      expect(
        hostRepository.updatedHost!.tmuxExtraFlags,
        r'-f ~/.tmux.conf \; set status off',
      );
    });

    testWidgets(
      'shows and saves the tmux status bar checkbox for agent startup',
      (tester) async {
        final fixture = HostEditFixture(
          host: _testHost(
            id: 1,
            label: 'Agent Host',
            autoConnectRequiresConfirmation: false,
          ),
        );
        await fixture.setSurfaceSize(tester);
        final hostRepository = fixture.hostRepository;

        final presetService = _MockAgentLaunchPresetService();
        const preset = AgentLaunchPreset(
          tool: AgentLaunchTool.codex,
          tmuxSessionName: 'agent-session',
          tmuxExtraFlags: '-x 160 -y 48',
        );
        when(() => presetService.getPresetForHost(1))
            .thenAnswer((_) async => preset);
        when(() => presetService.setPresetForHost(1, any()))
            .thenAnswer((_) async {});
        when(() => presetService.deletePresetForHost(1))
            .thenAnswer((_) async {});

        await fixture.pump(
          tester,
          overrides: [
            monetizationStateProvider.overrideWith(
              (ref) => Stream.value(_proMonetizationState),
            ),

            agentLaunchPresetServiceProvider.overrideWithValue(presetService),
          ],
        );

        expect(find.byKey(const Key('host-agent-tool-field')), findsOneWidget);
        expect(find.byKey(const Key('host-tmux-session-field')), findsNothing);
        expect(
          find.byKey(const Key('host-agent-tmux-extra-flags-field')),
          findsOneWidget,
        );
        expect(
          tester
              .widget<TextFormField>(
                find.byKey(const Key('host-agent-tmux-extra-flags-field')),
              )
              .controller!
              .text,
          '-x 160 -y 48',
        );

        await tester.enterText(
          find.byKey(const Key('host-agent-tmux-extra-flags-field')),
          '-x 200 -y 60',
        );
        await tester.pump();
        expect(
          find.textContaining(
            "tmux new-session -A -s 'agent-session' -x 200 -y 60",
            findRichText: true,
          ),
          findsOneWidget,
        );
        final checkboxFinder = find.byKey(
          const Key('host-agent-disable-status-bar-checkbox'),
        );
        expect(checkboxFinder, findsOneWidget);
        final checkbox = tester.widget<CheckboxListTile>(checkboxFinder);
        expect(checkbox.value, isFalse);

        checkbox.onChanged!(true);
        await tester.pump();

        await _tapBottomSave(
          tester,
          duration: const Duration(milliseconds: 300),
        );

        expect(hostRepository.updatedHost, isNotNull);
        expect(
          hostRepository.updatedHost!.autoConnectCommand,
          contains(r'\; set status off'),
        );
        final savedPreset =
            verify(() => presetService.setPresetForHost(1, captureAny()))
                    .captured
                    .single
                as AgentLaunchPreset;
        expect(savedPreset.tmuxDisableStatusBar, isTrue);
        expect(savedPreset.tmuxSessionName, 'agent-session');
        expect(savedPreset.tmuxExtraFlags, '-x 200 -y 60');
      },
    );

    testWidgets(
      'defaults agent startup to MonkeyMux and hides tmux-only options',
      (tester) async {
        await _pumpHostCreateScreen(tester, hasPro: true);

        await _selectStartupMode(tester, 'Launch coding agent');

        final backendField = find.byKey(
          const Key('host-agent-mux-backend-field'),
        );
        expect(backendField, findsOneWidget);
        expect(find.text('MonkeyMux workspace (optional)'), findsOneWidget);
        expect(
          find.byKey(const Key('host-agent-disable-status-bar-checkbox')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('host-agent-tmux-extra-flags-field')),
          findsNothing,
        );

        await tester.tap(backendField);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('tmux').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('tmux session (optional)'), findsOneWidget);
        expect(
          find.byKey(const Key('host-agent-disable-status-bar-checkbox')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('host-agent-tmux-extra-flags-field')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'uses the host CLI yolo mode setting in generated agent commands',
      (tester) async {
        final fixture = HostEditFixture(
          host: _testHost(
            id: 1,
            label: 'Agent Host',
            autoConnectRequiresConfirmation: false,
          ),
        );
        await fixture.setSurfaceSize(tester);
        final hostRepository = fixture.hostRepository;
        final database = fixture.database;

        final presetService = _MockAgentLaunchPresetService();
        const preset = AgentLaunchPreset(tool: AgentLaunchTool.codex);
        when(() => presetService.getPresetForHost(1))
            .thenAnswer((_) async => preset);
        when(() => presetService.setPresetForHost(1, any()))
            .thenAnswer((_) async {});
        when(() => presetService.deletePresetForHost(1))
            .thenAnswer((_) async {});

        await fixture.pump(
          tester,
          overrides: [
            monetizationStateProvider.overrideWith(
              (ref) => Stream.value(_proMonetizationState),
            ),

            agentLaunchPresetServiceProvider.overrideWithValue(presetService),
          ],
        );

        final yoloFinder = find.byKey(const Key('host-cli-yolo-mode-checkbox'));
        expect(yoloFinder, findsOneWidget);
        expect(tester.widget<CheckboxListTile>(yoloFinder).value, isFalse);

        await tester.scrollUntilVisible(
          yoloFinder,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(yoloFinder);
        await tester.tap(yoloFinder);
        await tester.pump();

        expect(
          find.textContaining('codex --yolo', findRichText: true),
          findsOneWidget,
        );

        await _tapBottomSave(
          tester,
          duration: const Duration(milliseconds: 300),
        );

        expect(hostRepository.updatedHost, isNotNull);
        expect(
          hostRepository.updatedHost!.autoConnectCommand,
          contains('--yolo'),
        );
        final savedPreferences = await HostCliLaunchPreferencesService(
          SettingsService(database),
        ).getPreferencesForHost(1);
        expect(savedPreferences.startInYoloMode, isTrue);
      },
    );

    testWidgets(
      'saves worktree settings and the initial prompt on the preset',
      (tester) async {
        final fixture = HostEditFixture(
          host: _testHost(
            id: 1,
            label: 'Agent Host',
            autoConnectRequiresConfirmation: false,
          ),
        );
        await fixture.setSurfaceSize(tester);

        final presetService = _MockAgentLaunchPresetService();
        const preset = AgentLaunchPreset(
          tool: AgentLaunchTool.codex,
          workingDirectory: '~/src/app',
          tmuxSessionName: 'agents',
          initialPrompt: 'Summarise the open tasks.',
        );
        when(() => presetService.getPresetForHost(1))
            .thenAnswer((_) async => preset);
        when(() => presetService.setPresetForHost(1, any()))
            .thenAnswer((_) async {});
        when(() => presetService.deletePresetForHost(1))
            .thenAnswer((_) async {});

        await fixture.pump(
          tester,
          overrides: [
            monetizationStateProvider.overrideWith(
              (ref) => Stream.value(_proMonetizationState),
            ),
            agentLaunchPresetServiceProvider.overrideWithValue(presetService),
          ],
        );

        expect(
          _fieldText(tester, const Key('host-agent-initial-prompt-field')),
          'Summarise the open tasks.',
        );
        final toggle = find.byKey(const Key('host-agent-worktree-switch'));
        await tester.ensureVisible(toggle);
        await tester.tap(toggle);
        await tester.pump();
        await tester.enterText(
          find.byKey(const Key('host-agent-worktree-base-field')),
          'origin/main',
        );
        await tester.pump();

        await _tapBottomSave(
          tester,
          duration: const Duration(milliseconds: 350),
        );

        final saved =
            verify(() => presetService.setPresetForHost(1, captureAny()))
                    .captured
                    .single
                as AgentLaunchPreset;
        expect(
          saved.worktree,
          const AgentWorktreeLaunchOptions(baseRef: 'origin/main'),
        );
        expect(saved.initialPrompt, 'Summarise the open tasks.');
        expect(saved.workingDirectory, '~/src/app');
      },
    );

    testWidgets('refuses to save a worktree branch template git rejects', (
      tester,
    ) async {
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Agent Host',
          autoConnectRequiresConfirmation: false,
        ),
      );
      await fixture.setSurfaceSize(tester);

      final presetService = _MockAgentLaunchPresetService();
      when(() => presetService.getPresetForHost(1)).thenAnswer(
        (_) async => const AgentLaunchPreset(
          tool: AgentLaunchTool.codex,
          workingDirectory: '~/src/app',
          tmuxSessionName: 'agents',
          worktree: AgentWorktreeLaunchOptions(),
        ),
      );
      when(() => presetService.setPresetForHost(1, any()))
          .thenAnswer((_) async {});
      when(() => presetService.deletePresetForHost(1)).thenAnswer((_) async {});

      await fixture.pump(
        tester,
        overrides: [
          monetizationStateProvider.overrideWith(
            (ref) => Stream.value(_proMonetizationState),
          ),
          agentLaunchPresetServiceProvider.overrideWithValue(presetService),
        ],
      );

      final branchField = find.byKey(
        const Key('host-agent-worktree-branch-field'),
      );
      await tester.ensureVisible(branchField);
      await tester.enterText(branchField, 'agent..{id}');
      await tester.pump();

      await _tapBottomSave(tester, duration: const Duration(milliseconds: 350));

      verifyNever(() => presetService.setPresetForHost(1, any()));
      expect(
        _textFieldHasFocus(
          tester,
          const Key('host-agent-worktree-branch-field'),
        ),
        isTrue,
      );
    });

    testWidgets('focuses the worktree field that needs fixing', (tester) async {
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Agent Host',
          autoConnectRequiresConfirmation: false,
        ),
      );
      await fixture.setSurfaceSize(tester);

      final presetService = _MockAgentLaunchPresetService();
      when(() => presetService.getPresetForHost(1)).thenAnswer(
        (_) async => const AgentLaunchPreset(
          tool: AgentLaunchTool.codex,
          workingDirectory: '~/src/app',
          tmuxSessionName: 'agents',
          worktree: AgentWorktreeLaunchOptions(),
        ),
      );
      when(() => presetService.setPresetForHost(1, any()))
          .thenAnswer((_) async {});
      when(() => presetService.deletePresetForHost(1)).thenAnswer((_) async {});

      await fixture.pump(
        tester,
        overrides: [
          monetizationStateProvider.overrideWith(
            (ref) => Stream.value(_proMonetizationState),
          ),
          agentLaunchPresetServiceProvider.overrideWithValue(presetService),
        ],
      );

      final baseField = find.byKey(const Key('host-agent-worktree-base-field'));
      await tester.ensureVisible(baseField);
      await tester.enterText(baseField, '--upload-pack=x');
      await tester.pump();

      await _tapBottomSave(tester, duration: const Duration(milliseconds: 350));

      verifyNever(() => presetService.setPresetForHost(1, any()));
      expect(
        _textFieldHasFocus(tester, const Key('host-agent-worktree-base-field')),
        isTrue,
      );
    });

    testWidgets('requires a workspace for a worktree preset', (tester) async {
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Agent Host',
          autoConnectRequiresConfirmation: false,
        ),
      );
      await fixture.setSurfaceSize(tester);

      final presetService = _MockAgentLaunchPresetService();
      when(() => presetService.getPresetForHost(1)).thenAnswer(
        (_) async => const AgentLaunchPreset(
          tool: AgentLaunchTool.codex,
          workingDirectory: '~/src/app',
          worktree: AgentWorktreeLaunchOptions(),
        ),
      );
      when(() => presetService.setPresetForHost(1, any()))
          .thenAnswer((_) async {});
      when(() => presetService.deletePresetForHost(1)).thenAnswer((_) async {});

      await fixture.pump(
        tester,
        overrides: [
          monetizationStateProvider.overrideWith(
            (ref) => Stream.value(_proMonetizationState),
          ),
          agentLaunchPresetServiceProvider.overrideWithValue(presetService),
        ],
      );

      // The workspace reads as required, above the worktree switch that
      // needs it, before any save attempt.
      expect(find.text('MonkeyMux workspace'), findsOneWidget);
      expect(find.text('MonkeyMux workspace (optional)'), findsNothing);
      expect(
        find.text(
          'Required for worktree launches, so reconnecting returns to the '
          'same worktree.',
        ),
        findsOneWidget,
      );
      expect(
        tester
            .getTopLeft(find.byKey(const Key('host-agent-tmux-session-field')))
            .dy,
        lessThan(
          tester
              .getTopLeft(find.byKey(const Key('host-agent-worktree-switch')))
              .dy,
        ),
      );

      await _tapBottomSave(tester, duration: const Duration(milliseconds: 350));

      verifyNever(() => presetService.setPresetForHost(1, any()));
      expect(
        _textFieldHasFocus(tester, const Key('host-agent-tmux-session-field')),
        isTrue,
      );
    });

    testWidgets('validates agent tmux flags before saving', (tester) async {
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Agent Host',
          autoConnectRequiresConfirmation: false,
        ),
      );
      await fixture.setSurfaceSize(tester);

      final presetService = _MockAgentLaunchPresetService();
      const preset = AgentLaunchPreset(
        tool: AgentLaunchTool.codex,
        tmuxSessionName: 'agent-session',
      );
      when(() => presetService.getPresetForHost(1))
          .thenAnswer((_) async => preset);
      when(() => presetService.setPresetForHost(1, any()))
          .thenAnswer((_) async {});
      when(() => presetService.deletePresetForHost(1)).thenAnswer((_) async {});

      await fixture.pump(
        tester,
        overrides: [
          monetizationStateProvider.overrideWith(
            (ref) => Stream.value(_proMonetizationState),
          ),

          agentLaunchPresetServiceProvider.overrideWithValue(presetService),
        ],
      );

      await tester.enterText(
        find.byKey(const Key('host-agent-tmux-extra-flags-field')),
        r'\; set status off',
      );
      await tester.pump();

      expect(
        find.text(
          r'tmux new-session flags cannot include tmux command separators like \;.',
        ),
        findsWidgets,
      );

      await _tapBottomSave(tester, duration: const Duration(milliseconds: 350));

      expect(
        find.text('Fix agent tmux flags to save this host'),
        findsOneWidget,
      );
      verifyNever(() => presetService.setPresetForHost(1, any()));
      expect(
        _textFieldHasFocus(
          tester,
          const Key('host-agent-tmux-extra-flags-field'),
        ),
        isTrue,
      );
    });

    testWidgets(
      'prefers an existing agent preset over legacy tmux startup fields',
      (tester) async {
        final fixture = HostEditFixture(
          host: _testHost(
            id: 1,
            label: 'Legacy Mixed Host',
            autoConnectRequiresConfirmation: false,
            tmuxSessionName: 'workspace',
          ),
        );
        await fixture.setSurfaceSize(tester);
        final hostRepository = fixture.hostRepository;

        final presetService = _MockAgentLaunchPresetService();
        const preset = AgentLaunchPreset(
          tool: AgentLaunchTool.codex,
          tmuxSessionName: 'agent-session',
          tmuxDisableStatusBar: true,
        );
        when(() => presetService.getPresetForHost(1))
            .thenAnswer((_) async => preset);
        when(() => presetService.setPresetForHost(1, any()))
            .thenAnswer((_) async {});
        when(() => presetService.deletePresetForHost(1))
            .thenAnswer((_) async {});

        await fixture.pump(
          tester,
          overrides: [
            monetizationStateProvider.overrideWith(
              (ref) => Stream.value(_proMonetizationState),
            ),

            agentLaunchPresetServiceProvider.overrideWithValue(presetService),
          ],
        );

        expect(find.byKey(const Key('host-agent-tool-field')), findsOneWidget);
        final checkboxFinder = find.byKey(
          const Key('host-agent-disable-status-bar-checkbox'),
        );
        expect(checkboxFinder, findsOneWidget);
        expect(tester.widget<CheckboxListTile>(checkboxFinder).value, isTrue);
        expect(find.byKey(const Key('host-tmux-session-field')), findsNothing);

        await _tapBottomSave(
          tester,
          duration: const Duration(milliseconds: 300),
        );

        expect(hostRepository.updatedHost, isNotNull);
        expect(
          hostRepository.updatedHost!.autoConnectCommand,
          contains(r'\; set status off'),
        );
        final savedPreset =
            verify(() => presetService.setPresetForHost(1, captureAny()))
                    .captured
                    .single
                as AgentLaunchPreset;
        expect(savedPreset.tmuxDisableStatusBar, isTrue);
        verifyNever(() => presetService.deletePresetForHost(1));
      },
    );

    testWidgets(
      'clears imported auto-connect review after replacing the command',
      (tester) async {
        final fixture = HostEditFixture(
          host: _testHost(
            id: 1,
            label: 'Imported Host',
            autoConnectCommand: 'tmux attach',
            autoConnectRequiresConfirmation: true,
          ),
        );
        final hostRepository = fixture.hostRepository;

        final monetizationService = _buildProMonetizationService();

        await fixture.pump(
          tester,
          overrides: [
            monetizationServiceProvider.overrideWithValue(monetizationService),
          ],
        );

        final formScroll = find.byType(Scrollable).first;
        await tester.scrollUntilVisible(
          find.byKey(const Key('host-auto-connect-command-field')),
          200,
          scrollable: formScroll,
        );
        await tester.enterText(
          find.byKey(const Key('host-auto-connect-command-field')),
          'tmux new -As MonkeySSH',
        );
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        await tester.scrollUntilVisible(
          find.text('Save Changes'),
          200,
          scrollable: formScroll,
        );
        final saveButton = find.byKey(
          const Key('host-save-button'),
          skipOffstage: false,
        );
        await tester.ensureVisible(saveButton);
        await tester.tap(saveButton, warnIfMissed: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(hostRepository.updatedHost, isNotNull);
        expect(
          hostRepository.updatedHost!.autoConnectCommand,
          'tmux new -As MonkeySSH',
        );
        expect(hostRepository.updatedHost!.autoConnectSnippetId, isNull);
        expect(
          hostRepository.updatedHost!.autoConnectRequiresConfirmation,
          isFalse,
        );
      },
    );

    testWidgets(
      'host actions stay in reach and address fields adapt without losing input',
      (tester) async {
        tester.view
          ..physicalSize = const Size(412, 884)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await _pumpHostCreateScreen(tester);
        await tester.binding.setSurfaceSize(null);
        await tester.pump();
        final host = find.byKey(const Key('host-hostname-field'));
        final port = find.byKey(const Key('host-port-field'));
        final save = find.byKey(const Key('host-save-button'));
        expect(tester.getRect(host).top, tester.getRect(port).top);
        expect(
          tester.getRect(host).right,
          lessThanOrEqualTo(tester.getRect(port).left),
        );
        await tester.enterText(host, 'build.example.org');
        tester.view.viewInsets = const FakeViewPadding(bottom: 300);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('Test Connection').hitTestable(), findsOneWidget);
        expect(save.hitTestable(), findsOneWidget);
        expect(tester.getRect(save).bottom, lessThanOrEqualTo(584));
        tester.view.physicalSize = const Size(320, 740);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(
          tester.getRect(port).top,
          greaterThanOrEqualTo(tester.getRect(host).bottom),
        );
        expect(find.text('build.example.org'), findsOneWidget);
        expect(save.hitTestable(), findsOneWidget);
      },
    );
    testWidgets(
      'dirty-state notifier: non-text state change (dropdown) marks form dirty',
      (tester) async {
        // Verify that UnsavedChangesGuard responds to non-text setStates that
        // call _updateDirtyState() – previously only Form.onChanged did this.
        await _pumpHostCreateScreen(tester);

        // Switch the startup mode dropdown (a pure non-text setState).
        await _selectStartupMode(tester, 'tmux');

        // Navigating back must trigger the discard dialog because startup mode
        // changed from the initial "Plain SSH" value.
        await tester.pageBack();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Discard changes?'), findsOneWidget);

        await tester.tap(find.text('Discard'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(seconds: 2));
        expect(find.byType(HostEditScreen), findsNothing);
      },
    );

    testWidgets(
      'dirty-state notifier: save resets dirty state so back-nav is clean',
      (tester) async {
        final harness = await _pumpHostCreateScreen(tester);

        await _fillRequiredHostFields(tester);
        await _tapBottomSave(tester);

        // After a successful save, host is inserted. The screen pops back.
        expect(harness.hostRepository.insertedHost, isNotNull);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pump(const Duration(seconds: 2));
        expect(find.byType(HostEditScreen), findsNothing);
      },
    );

    testWidgets('shows a remote forward from the server to this device', (
      tester,
    ) async {
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Forwarding Host',
          autoConnectRequiresConfirmation: false,
        ),
      );
      await fixture.setSurfaceSize(tester);
      await fixture.pump(
        tester,
        portForwards: [
          PortForward(
            id: 1,
            name: 'Webhook',
            hostId: 1,
            forwardType: 'remote',
            localHost: 'localhost',
            localPort: 3000,
            remoteHost: '0.0.0.0',
            remotePort: 9000,
            autoStart: true,
            createdAt: DateTime(2026),
          ),
        ],
      );

      final endpoint = find.text('R 0.0.0.0:9000 → localhost:3000');
      await tester.scrollUntilVisible(
        endpoint,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(endpoint, findsOneWidget);
    });

    testWidgets('keeps auto-run command read-only without Pro access', (
      tester,
    ) async {
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Imported Host',
          autoConnectCommand: 'tmux attach',
          autoConnectRequiresConfirmation: false,
        ),
      );
      await fixture.setSurfaceSize(tester);
      await fixture.pump(tester);
      await tester.scrollUntilVisible(
        find.byKey(const Key('host-auto-connect-command-field')),
        200,
        scrollable: find.byType(Scrollable).first,
      );

      final commandField = tester.widget<EditableText>(
        find.descendant(
          of: find.byKey(const Key('host-auto-connect-command-field')),
          matching: find.byType(EditableText),
        ),
      );
      expect(commandField.readOnly, isTrue);
    });

    testWidgets(
      'selects a host font and saves reset font and theme overrides',
      (tester) async {
        final fixture = HostEditFixture(
          host: _testHost(
            id: 1,
            label: 'Themed Host',
            autoConnectRequiresConfirmation: false,
            terminalThemeLightId: 'iterm2-monokai-pro',
            terminalThemeDarkId: 'iterm2-dracula',
            terminalFontFamily: 'monospace',
          ),
        );
        await fixture.setSurfaceSize(tester);
        final hostRepository = fixture.hostRepository;
        await fixture.pump(tester);

        // Expand Advanced tile
        final advancedTile = find.byKey(const Key('host-advanced-tile'));
        await tester.scrollUntilVisible(
          advancedTile,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(advancedTile);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // Scroll to the theme section
        await tester.scrollUntilVisible(
          find.text('terminal theme'),
          200,
          scrollable: find.byType(Scrollable).first,
        );

        // Verify monokai and dracula names are displayed
        expect(find.text('Monokai Pro'), findsOneWidget);
        expect(find.text('Dracula'), findsOneWidget);

        // Find the clear buttons and tap them. Since both tiles show a clear button,
        // we can find by Icon(Icons.clear). Let's verify we have 2 clear icons.
        final clearButtons = find.byIcon(Icons.clear);
        expect(clearButtons, findsNWidgets(3));

        // Tap the first one (Light theme clear button)
        await tester.tap(clearButtons.first);
        await tester.pump();

        // Verify light theme has been reset to "Use default"
        expect(find.text('Monokai Pro'), findsNothing);
        expect(find.text('Dracula'), findsOneWidget);

        // Tap the remaining clear button
        await tester.tap(find.byIcon(Icons.clear).first);
        await tester.pump();

        // Verify both are cleared
        expect(find.text('Dracula'), findsNothing);
        expect(find.text('Monokai Pro'), findsNothing);

        await tester.scrollUntilVisible(
          find.text('Terminal Font'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.text('Terminal Font'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('JetBrains Mono'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('JetBrains Mono'), findsOneWidget);
        await tester.tap(findTooltip('Reset to default'));
        await tester.pump();
        expect(find.text('JetBrains Mono'), findsNothing);

        // Tap save
        await _tapBottomSave(tester);

        // Verify database repositories received updated host with null themes
        expect(hostRepository.updatedHost, isNotNull);
        expect(hostRepository.updatedHost!.terminalThemeLightId, isNull);
        expect(hostRepository.updatedHost!.terminalThemeDarkId, isNull);
        expect(hostRepository.updatedHost!.terminalFontFamily, isNull);
      },
    );

    Future<HostEditFixture> pumpBehindJumpHost(
      WidgetTester tester, {
      required WifiNetworkService wifi,
      AppPermissionService? permissions,
      TelemetryService? telemetry,
    }) async {
      final jumpHost = _testHost(
        id: 2,
        label: 'Bastion',
        autoConnectRequiresConfirmation: false,
      );
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Behind Bastion',
          autoConnectRequiresConfirmation: false,
        ).copyWith(jumpHostId: const Value(2)),
      );
      await fixture.setSurfaceSize(tester);
      await fixture.pump(
        tester,
        overrides: [
          allHostsProvider.overrideWith(
            (ref) => Stream.value([fixture.host, jumpHost]),
          ),
          wifiNetworkServiceProvider.overrideWithValue(wifi),
          if (permissions != null)
            appPermissionServiceProvider.overrideWithValue(permissions),
          if (telemetry != null)
            telemetryServiceProvider.overrideWithValue(telemetry),
        ],
      );
      return fixture;
    }

    Future<Finder> tapAddCurrentWifi(WidgetTester tester) async {
      final addCurrent = find.byKey(const Key('skip-jump-add-current-ssid'));
      await tester.scrollUntilVisible(
        addCurrent,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(addCurrent);
      await tester.pump();
      return addCurrent;
    }

    final notice = find.byKey(const Key('skip-jump-wifi-notice'));
    final openSettings = find.byKey(const Key('skip-jump-open-settings'));

    for (final (permission, message, offersSettings) in [
      (
        WifiPermissionStatus.permanentlyDenied,
        'Location permission is off',
        true,
      ),
      (WifiPermissionStatus.denied, 'Location permission is needed', false),
      (WifiPermissionStatus.approximate, 'Precise location is off', true),
    ]) {
      testWidgets(
        '${offersSettings ? 'offers' : 'omits'} app settings when Wi-Fi '
        'location access is ${permission.name}',
        (tester) async {
          final permissions = _RecordingAppPermissionService();
          await pumpBehindJumpHost(
            tester,
            wifi: _FixedWifiNetworkService(permission),
            permissions: permissions,
          );

          await tapAddCurrentWifi(tester);
          await tester.pump();

          expect(
            find.descendant(of: notice, matching: find.textContaining(message)),
            findsOneWidget,
          );
          // Inline under the button, not a snackbar over Save Changes.
          expect(find.byType(SnackBar), findsNothing);
          if (!offersSettings) {
            expect(openSettings, findsNothing);
            return;
          }
          await tester.ensureVisible(openSettings);
          await tester.tap(openSettings);
          await tester.pump();

          expect(permissions.openAppSettingsCalls, 1);
          // Still there for a user who comes back without changing anything.
          expect(notice, findsOneWidget);
        },
      );
    }

    testWidgets('stops waiting on a location prompt that never answers', (
      tester,
    ) async {
      await pumpBehindJumpHost(
        tester,
        wifi: _FixedWifiNetworkService(
          WifiPermissionStatus.granted,
          reply: Completer<WifiPermissionStatus>().future,
        ),
      );

      final addCurrent = await tapAddCurrentWifi(tester);
      expect(tester.widget<OutlinedButton>(addCurrent).onPressed, isNull);

      await tester.pump(const Duration(seconds: 61));

      // No decision was made, so this is not the permission message.
      expect(
        find.textContaining('No answer from the location prompt'),
        findsOneWidget,
      );
      expect(find.textContaining('Location permission'), findsNothing);
      expect(tester.widget<OutlinedButton>(addCurrent).onPressed, isNotNull);
    });

    testWidgets('reports a missing permissions channel instead of failing '
        'silently', (tester) async {
      final telemetry = _RecordingTelemetryService();
      await pumpBehindJumpHost(
        tester,
        wifi: _MissingChannelWifiNetworkService(),
        telemetry: telemetry,
      );

      final addCurrent = await tapAddCurrentWifi(tester);
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: notice,
          matching: find.textContaining('not available in this build'),
        ),
        findsOneWidget,
      );
      expect(telemetry.nonFatalErrors, [isA<MissingPluginException>()]);
      expect(tester.widget<OutlinedButton>(addCurrent).onPressed, isNotNull);
    });

    testWidgets('clears the Wi-Fi notice once a network is added', (
      tester,
    ) async {
      await pumpBehindJumpHost(
        tester,
        wifi: _FixedWifiNetworkService(WifiPermissionStatus.granted),
      );

      await tapAddCurrentWifi(tester);
      await tester.pump();
      expect(
        find.textContaining('Could not detect the current Wi-Fi network'),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('skip-jump-add-manual-ssid')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final dialog = find.byType(AlertDialog);
      await tester.enterText(
        find.descendant(of: dialog, matching: find.byType(TextField)),
        'Office',
      );
      await tester.tap(find.descendant(of: dialog, matching: find.text('Add')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        find.byKey(const ValueKey('skip-jump-ssid-Office')),
        findsOneWidget,
      );
      expect(notice, findsNothing);
    });
  });

  group('Test Connection', () {
    Future<void> tapTestConnection(WidgetTester tester) async {
      final button = find.widgetWithText(OutlinedButton, 'Test Connection');
      await tester.scrollUntilVisible(
        button,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    testWidgets('passes Auto keys when SSH key is Auto and password is empty', (
      tester,
    ) async {
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Auto Key Host',
          autoConnectRequiresConfirmation: false,
        ),
      );
      final keyRepo = KeyRepository(
        fixture.database,
        fixture.encryptionService,
      );
      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'First Key',
          keyType: 'ed25519',
          publicKey: 'ssh-ed25519 FIRST',
          privateKey: 'first-private-key',
        ),
      );
      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Second Key',
          keyType: 'rsa',
          publicKey: 'ssh-rsa SECOND',
          privateKey: 'second-private-key',
        ),
      );
      final sshService = _CapturingTestConnectionSshService(
        hostRepository: fixture.hostRepository,
        keyRepository: keyRepo,
      );

      await fixture.setSurfaceSize(tester);
      await fixture.pump(
        tester,
        keyRepository: keyRepo,
        overrides: [sshServiceProvider.overrideWithValue(sshService)],
      );

      await tapTestConnection(tester);

      final config = sshService.capturedConfig;
      expect(config, isNotNull);
      expect(config!.password, isNull);
      expect(config.privateKey, isNull);
      expect(config.identityKeys?.map((key) => key.name).toList(), [
        'First Key',
        'Second Key',
      ]);
    });

    testWidgets('skips Auto keys when a password is present', (tester) async {
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Password Host',
          password: 'secret',
          autoConnectRequiresConfirmation: false,
        ),
      );
      final keyRepo = KeyRepository(
        fixture.database,
        fixture.encryptionService,
      );
      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Unused Auto Key',
          keyType: 'ed25519',
          publicKey: 'ssh-ed25519 UNUSED',
          privateKey: 'unused-private-key',
        ),
      );
      final sshService = _CapturingTestConnectionSshService(
        hostRepository: fixture.hostRepository,
        keyRepository: keyRepo,
      );

      await fixture.setSurfaceSize(tester);
      await fixture.pump(
        tester,
        keyRepository: keyRepo,
        overrides: [sshServiceProvider.overrideWithValue(sshService)],
      );

      await tapTestConnection(tester);

      final config = sshService.capturedConfig;
      expect(config, isNotNull);
      expect(config!.password, 'secret');
      expect(config.identityKeys, isNull);
    });

    for (final (ssid, viaJumpHost) in [('Office', false), ('Cafe', true)]) {
      testWidgets('on Wi-Fi $ssid takes the route a real connection would', (
        tester,
      ) async {
        final fixture = HostEditFixture(
          host:
              _testHost(
                id: 1,
                label: 'Behind Bastion',
                autoConnectRequiresConfirmation: false,
              ).copyWith(
                jumpHostId: const Value(2),
                skipJumpHostOnSsids: const Value('Office'),
              ),
        );
        final hosts = _BastionHostRepository(
          host: fixture.host,
          database: fixture.database,
          encryptionService: fixture.encryptionService,
        );
        final sshService = _CapturingTestConnectionSshService(
          hostRepository: hosts,
          wifiNetworkService: _FixedWifiNetworkService(
            WifiPermissionStatus.granted,
            ssid: ssid,
          ),
        );
        await fixture.setSurfaceSize(tester);
        await fixture.pump(
          tester,
          hostRepository: hosts,
          overrides: [sshServiceProvider.overrideWithValue(sshService)],
        );

        await tapTestConnection(tester);

        expect(
          sshService.capturedConfig!.jumpHost,
          viaJumpHost ? isNotNull : isNull,
        );
      });
    }

    testWidgets('uses explicit key instead of Auto keys when selected', (
      tester,
    ) async {
      final fixture = HostEditFixture(
        host: _testHost(
          id: 1,
          label: 'Explicit Key Host',
          keyId: 1,
          autoConnectRequiresConfirmation: false,
        ),
      );
      final keyRepo = KeyRepository(
        fixture.database,
        fixture.encryptionService,
      );
      final selectedKeyId = await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Pinned Key',
          keyType: 'ed25519',
          publicKey: 'ssh-ed25519 PINNED',
          privateKey: 'pinned-private-key',
        ),
      );
      expect(selectedKeyId, 1);
      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Other Key',
          keyType: 'rsa',
          publicKey: 'ssh-rsa OTHER',
          privateKey: 'other-private-key',
        ),
      );
      final sshService = _CapturingTestConnectionSshService(
        hostRepository: fixture.hostRepository,
        keyRepository: keyRepo,
      );

      await fixture.setSurfaceSize(tester);
      await fixture.pump(
        tester,
        keyRepository: keyRepo,
        overrides: [sshServiceProvider.overrideWithValue(sshService)],
      );

      await tapTestConnection(tester);

      final config = sshService.capturedConfig;
      expect(config, isNotNull);
      expect(config!.privateKey, 'pinned-private-key');
      expect(config.identityKeys, isNull);
    });

    testWidgets(
      'shows inline Retry buttons for failed keys, hosts, and snippets loads',
      (tester) async {
        final fixture = HostEditFixture(
          host: _testHost(
            id: 1,
            label: 'Retry Host',
            autoConnectRequiresConfirmation: false,
            autoConnectSnippetId: 1,
          ),
        );
        var keysAttempts = 0;
        var hostsAttempts = 0;
        var snippetsAttempts = 0;

        await fixture.setSurfaceSize(tester);
        await fixture.pump(
          tester,
          overrides: [
            monetizationServiceProvider.overrideWithValue(
              _buildProMonetizationService(),
            ),
            monetizationStateProvider.overrideWith(
              (ref) => Stream.value(_proMonetizationState),
            ),
            allKeysProvider.overrideWith((ref) {
              if (keysAttempts++ == 0) {
                return Stream<List<SshKey>>.error(StateError('keys failed'));
              }
              return Stream.value(const <SshKey>[]);
            }),
            allHostsProvider.overrideWith((ref) {
              if (hostsAttempts++ == 0) {
                return Stream<List<Host>>.error(StateError('hosts failed'));
              }
              return Stream.value(const <Host>[]);
            }),
            allSnippetsProvider.overrideWith((ref) {
              if (snippetsAttempts++ == 0) {
                return Stream<List<Snippet>>.error(
                  StateError('snippets failed'),
                );
              }
              return Stream.value(const <Snippet>[]);
            }),
          ],
        );

        expect(find.text('Error loading keys'), findsOneWidget);
        final keysRow = find.ancestor(
          of: find.text('Error loading keys'),
          matching: find.byType(Row),
        );
        final keysRetry = find.descendant(
          of: keysRow,
          matching: find.text('Retry'),
        );
        expect(keysRetry, findsOneWidget);
        await tester.ensureVisible(keysRetry);
        await tester.tap(keysRetry);
        await tester.pumpAndSettle();
        expect(find.text('Error loading keys'), findsNothing);
        expect(keysAttempts, 2);

        final mainScrollable = find.byType(Scrollable).first;
        await tester.scrollUntilVisible(
          find.text('Error loading snippets'),
          300,
          scrollable: mainScrollable,
        );
        final snippetsRow = find.ancestor(
          of: find.text('Error loading snippets'),
          matching: find.byType(Row),
        );
        final snippetsRetry = find.descendant(
          of: snippetsRow,
          matching: find.text('Retry'),
        );
        expect(snippetsRetry, findsOneWidget);
        await tester.ensureVisible(snippetsRetry);
        await tester.tap(snippetsRetry);
        await tester.pumpAndSettle();
        expect(find.text('Error loading snippets'), findsNothing);
        expect(snippetsAttempts, 2);

        await tester.scrollUntilVisible(
          find.byKey(const Key('host-advanced-tile')),
          300,
          scrollable: mainScrollable,
        );
        await tester.tap(find.byKey(const Key('host-advanced-tile')));
        await tester.pumpAndSettle();

        expect(find.text('Error loading hosts'), findsOneWidget);
        final hostsRow = find.ancestor(
          of: find.text('Error loading hosts'),
          matching: find.byType(Row),
        );
        final hostsRetry = find.descendant(
          of: hostsRow,
          matching: find.text('Retry'),
        );
        expect(hostsRetry, findsOneWidget);
        await tester.ensureVisible(hostsRetry);
        await tester.tap(hostsRetry);
        await tester.pumpAndSettle();
        expect(find.text('Error loading hosts'), findsNothing);
        expect(hostsAttempts, 2);
      },
    );
  });
}
