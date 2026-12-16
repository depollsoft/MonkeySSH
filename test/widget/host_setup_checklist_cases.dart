// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/host_setup_checklist_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/providers/host_setup_checklist_providers.dart';
import 'package:monkeyssh/presentation/widgets/host_setup_checklist.dart';
import 'package:monkeyssh/presentation/widgets/key_install_sheet.dart';

import '../helpers/mocks.dart';

class _Sessions extends ActiveSessionsNotifier {
  _Sessions(this.connected);

  Map<int, int> connected;

  void dropConnections() {
    connected = {};
    state = {};
  }

  /// Replaces every connection with [connectionId] for [hostId].
  void reconnect(int connectionId, int hostId) {
    connected = {connectionId: hostId};
    state = {connectionId: SshConnectionState.connected};
  }

  @override
  Map<int, SshConnectionState> build() => {
    for (final connectionId in connected.keys)
      connectionId: SshConnectionState.connected,
  };

  @override
  List<int> getConnectionsForHost(int hostId) => [
    for (final entry in connected.entries)
      if (entry.value == hostId) entry.key,
  ];

  @override
  ConnectionAttemptStatus? getConnectionAttempt(int hostId) => null;
}

class _DelayedProgressStore extends HostSetupChecklistStore {
  _DelayedProgressStore(super.settings);

  final save = Completer<void>();

  @override
  Future<void> markDone(int hostId, Set<HostSetupStep> steps) async {
    await save.future;
    await super.markDone(hostId, steps);
  }
}

class _SeededProbes extends HostSetupProbeResultsNotifier {
  _SeededProbes(this.seed);

  final Map<int, HostSetupProbeResult> seed;

  @override
  Map<int, HostSetupProbeResult> build() => seed;
}

class _FakeSshService extends SshService {
  _FakeSshService(this.hostId, {this.connected = const {}});

  final int hostId;
  final Map<int, int> connected;

  @override
  SshSession? getSession(int connectionId) {
    final session = MockSshSession();
    when(() => session.connectionId).thenReturn(connectionId);
    when(() => session.hostId).thenReturn(hostId);
    return session;
  }

  @override
  List<SshSession> getSessionsForHost(int hostId) => [
    for (final entry in connected.entries)
      if (entry.value == hostId) getSession(entry.key)!,
  ];
}

/// An installer whose install fails the way a dropped SSH channel does.
class _FailingInstaller implements MonkeyMuxInstallerService {
  @override
  Future<MonkeyMuxInstallation> ensureInstalled(
    SshSession session, {
    SshExecPriority priority = SshExecPriority.low,
    MonkeyMuxInstallConfirmation? confirmInstall,
    MonkeyMuxInstallation? Function()? reuseInstallation,
  }) async =>
      // dartssh2's errors are neither Exception nor Error.
      // ignore: only_throw_errors
      throw SSHStateError('SSH connection closed');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PendingInstall implements MonkeyMuxInstallerService {
  final attempts = <Completer<MonkeyMuxInstallation>>[];
  final connectionIds = <int>[];

  @override
  Future<MonkeyMuxInstallation> ensureInstalled(
    SshSession session, {
    SshExecPriority priority = SshExecPriority.low,
    MonkeyMuxInstallConfirmation? confirmInstall,
    MonkeyMuxInstallation? Function()? reuseInstallation,
  }) {
    connectionIds.add(session.connectionId);
    final attempt = Completer<MonkeyMuxInstallation>();
    attempts.add(attempt);
    return attempt.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _freeState = MonetizationState(
  billingAvailability: MonetizationBillingAvailability.available,
  entitlements: MonetizationEntitlements.free(),
  offers: [],
  debugUnlockAvailable: false,
  debugUnlocked: false,
);

Host _host({int? keyId, String? password = 'secret'}) => Host(
  id: 3,
  label: 'gpu-box',
  hostname: 'gpu.example.com',
  port: 22,
  username: 'me',
  password: password,
  keyId: keyId,
  isFavorite: false,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  lastConnectedAt: DateTime(2026, 10),
  autoConnectRequiresConfirmation: false,
  autoForwardPorts: false,
  sortOrder: 0,
  notifyAgentAttention: true,
  notifyAgentFinished: true,
  notifyWindowAlerts: true,
  notifyShellNotifications: true,
  pushWhenClosed: true,
  agentHandoff: false,
  agentOrchestrator: false,
);

/// Registers tests from host_setup_checklist_test.dart.
void registerWidgetHostSetupChecklistTests() {
  group('host_setup_checklist', () {
    late AppDatabase db;

    setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
    tearDown(() => db.close());

    Future<void> pump(
      WidgetTester tester, {
      required Host host,
      required Widget child,
      Map<int, int> connected = const {},
      Map<int, int>? liveSessions,
      HostSetupProber? prober,
      HostSetupChecklistStore? store,
      Map<int, HostSetupProbeResult>? probes,
      MonkeyMuxInstallerService? installer,
      MonetizationState monetization = _freeState,
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            allHostsProvider.overrideWith((ref) => Stream.value([host])),
            activeSessionsProvider.overrideWith(() => _Sessions(connected)),
            sshServiceProvider.overrideWithValue(
              _FakeSshService(host.id, connected: liveSessions ?? connected),
            ),
            monetizationStateProvider.overrideWith(
              (ref) => Stream.value(monetization),
            ),
            if (installer != null)
              monkeyMuxInstallerServiceProvider.overrideWithValue(installer),
            if (store != null)
              hostSetupChecklistStoreProvider.overrideWithValue(store),
            if (prober != null)
              hostSetupProberProvider.overrideWithValue(prober),
            if (probes != null)
              hostSetupProbeResultsProvider.overrideWith(
                () => _SeededProbes(probes),
              ),
          ],
          child: MaterialApp(
            home: Scaffold(body: Center(child: child)),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('a password host starts the sheet at key login', (
      tester,
    ) async {
      final host = _host();
      await pump(
        tester,
        host: host,
        child: const HostSetupChecklistSheet(hostId: 3),
      );

      expect(find.text('host setup'), findsOneWidget);
      expect(find.text('gpu-box · 0 of 4 done'), findsOneWidget);
      expect(find.text('Set Up Key Login'), findsOneWidget);
      expect(find.bySemanticsLabel('Key login: next'), findsOneWidget);
      expect(
        find.bySemanticsLabel('MonkeyMux: connect to check'),
        findsOneWidget,
      );
      expect(find.bySemanticsLabel('Agent sign-in: to do'), findsOneWidget);
    });

    testWidgets('a host hidden by an older version opens and probes', (
      tester,
    ) async {
      // Older versions showed the checklist on host rows until hidden, and
      // a hidden host skipped its probes. Opening it from the menu is a
      // request to see it.
      await tester.runAsync(
        () => SettingsService(
          db,
        ).setString(SettingKeys.hostSetupChecklist, '{"3":{"dismissed":true}}'),
      );
      var probes = 0;
      final host = _host(keyId: 1, password: null);
      await pump(
        tester,
        host: host,
        connected: {7: host.id},
        prober: HostSetupProber(
          probeMonkeyMux: (_) async {
            probes++;
            return false;
          },
          probeAgents: (_) async => true,
        ),
        child: const HostSetupChecklistSheet(hostId: 3),
      );

      expect(probes, 1);
      expect(find.text('Install MonkeyMux'), findsOneWidget);
      expect(find.text('Hide Checklist for This Host'), findsNothing);
    });

    testWidgets('the agent step says Pro only to users without it', (
      tester,
    ) async {
      final host = _host(keyId: 1, password: null);
      const probes = {
        3: HostSetupProbeResult(
          connectionId: 7,
          monkeyMuxInstalled: true,
          agentsDetected: false,
        ),
      };
      await pump(
        tester,
        host: host,
        connected: {7: host.id},
        probes: probes,
        child: const HostSetupChecklistSheet(hostId: 3),
      );
      expect(find.text('Open Agent Management (Pro)'), findsOneWidget);
    });

    testWidgets('the agent step drops the Pro tag for Pro users', (
      tester,
    ) async {
      final host = _host(keyId: 1, password: null);
      await pump(
        tester,
        host: host,
        connected: {7: host.id},
        probes: const {
          3: HostSetupProbeResult(
            connectionId: 7,
            monkeyMuxInstalled: true,
            agentsDetected: false,
          ),
        },
        monetization: _freeState.copyWith(
          entitlements: const MonetizationEntitlements.pro(),
        ),
        child: const HostSetupChecklistSheet(hostId: 3),
      );
      expect(find.text('Open Agent Management'), findsOneWidget);
      expect(find.text('Open Agent Management (Pro)'), findsNothing);
    });

    for (final pro in [false, true]) {
      testWidgets('agent actions stay above optional key setup (pro=$pro)', (
        tester,
      ) async {
        final host = _host();
        await pump(
          tester,
          host: host,
          connected: {7: host.id},
          probes: {
            host.id: const HostSetupProbeResult(
              connectionId: 7,
              monkeyMuxInstalled: true,
              agentsDetected: false,
            ),
          },
          monetization: pro
              ? _freeState.copyWith(
                  entitlements: const MonetizationEntitlements.pro(),
                )
              : _freeState,
          child: HostSetupChecklistSheet(hostId: host.id, forAgentChat: true),
        );
        final divider = tester.getTopLeft(find.byType(Divider)).dy;
        final stepBottom = tester.getBottomLeft(find.text('Coding agent')).dy;
        final management = find.text(
          pro ? 'Open Agent Management' : 'Open Agent Management (Pro)',
        );
        final check = find.text('Check again');
        for (final action in [management, check]) {
          expect(tester.getTopLeft(action).dy, greaterThan(stepBottom));
          expect(tester.getBottomLeft(action).dy, lessThan(divider));
        }
        expect(
          tester.getTopLeft(find.text('Set up SSH key (optional)')).dy,
          greaterThan(divider),
        );
        expect(
          find.ancestor(
            of: pro ? management : check,
            matching: find.byType(FilledButton),
          ),
          findsOneWidget,
        );
      });
    }

    for (final route in ['disconnected', 'replaced', 'selected replacement']) {
      testWidgets('a pending install reports failure when SSH is $route', (
        tester,
      ) async {
        final host = _host();
        final live = {(route == 'selected replacement' ? 8 : 7): host.id};
        final installer = _PendingInstall();
        await pump(
          tester,
          host: host,
          connected: {7: host.id},
          liveSessions: live,
          prober: HostSetupProber(
            probeMonkeyMux: (_) async => false,
            probeAgents: (_) async => true,
          ),
          installer: installer,
          child: HostSetupChecklistSheet(hostId: host.id, forAgentChat: true),
        );
        final install = find.widgetWithText(FilledButton, 'Install MonkeyMux');
        final container = ProviderScope.containerOf(tester.element(install));
        final sessions =
            container.read(activeSessionsProvider.notifier) as _Sessions;
        await tester.tap(install);
        await tester.pumpAndSettle();
        expect(installer.connectionIds, [live.keys.single]);
        live.clear();
        if (route == 'disconnected') {
          sessions.dropConnections();
        } else {
          live[8] = host.id;
          sessions.reconnect(8, host.id);
        }
        await tester.pumpAndSettle();
        installer.attempts.single.completeError(
          const MonkeyMuxInstallException('Helper upload failed.'),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('Helper upload failed.'), findsOneWidget);
        if (route == 'disconnected') {
          expect(find.textContaining('Reconnect'), findsOneWidget);
          expect(install, findsNothing);
          live[8] = host.id;
          sessions.reconnect(8, host.id);
          await tester.pumpAndSettle();
          expect(find.textContaining('Helper upload failed.'), findsNothing);
        } else {
          expect(
            find.textContaining('previous SSH connection'),
            route == 'replaced' ? findsOneWidget : findsNothing,
          );
        }
        if (route == 'replaced') {
          // A later channel with the very same missing step is unrelated.
          live
            ..clear()
            ..[9] = host.id;
          sessions.reconnect(9, host.id);
          await tester.pumpAndSettle();
          expect(find.textContaining('Helper upload failed.'), findsNothing);
        }
        await tester.tap(install);
        await tester.pumpAndSettle();
        expect(installer.connectionIds.last, live.keys.single);
        expect(find.textContaining('Helper upload failed.'), findsNothing);
        installer.attempts.last.complete(
          const MonkeyMuxInstallation(
            executablePath: '/test',
            platform: 'linux-amd64',
            version: 'test',
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Start Agent Chat'), findsOneWidget);
        expect(find.textContaining('Helper upload failed.'), findsNothing);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets(
      'the public step runner handles expected failures without a sheet',
      (tester) async {
        final host = _host();
        await pump(
          tester,
          host: host,
          connected: {7: host.id},
          installer: _FailingInstaller(),
          child: Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () =>
                  runHostSetupStep(context, ref, host, HostSetupStep.monkeyMux),
              child: const Text('Install'),
            ),
          ),
        );
        await tester.tap(find.text('Install'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          find.textContaining('Couldn’t install MonkeyMux'),
          findsOneWidget,
        );
      },
    );

    testWidgets('an SSH error while installing MonkeyMux is reported', (
      tester,
    ) async {
      final host = _host(keyId: 1, password: null);
      await pump(
        tester,
        host: host,
        connected: {7: host.id},
        probes: {
          host.id: const HostSetupProbeResult(
            connectionId: 7,
            monkeyMuxInstalled: false,
            agentsDetected: true,
          ),
        },
        installer: _FailingInstaller(),
        prober: HostSetupProber(
          probeMonkeyMux: (_) async => true,
          probeAgents: (_) async => true,
        ),
        child: const HostSetupChecklistSheet(hostId: 3),
      );

      await tester.tap(find.text('Install MonkeyMux'));
      await tester.pumpAndSettle();

      expect(
        find.text(
          'Couldn’t install MonkeyMux. Check the connection and try again.',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HostSetupChecklistSheet)),
      );
      (container.read(activeSessionsProvider.notifier) as _Sessions).reconnect(
        8,
        host.id,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Couldn’t install'), findsNothing);
      expect(find.text('Start Agent Chat'), findsOneWidget);
    });

    testWidgets('an agent chat started anywhere completes the sign-in step', (
      tester,
    ) async {
      final host = _host(keyId: 1, password: null);
      await tester.runAsync(
        () => HostSetupChecklistStore(SettingsService(db))
            .markDone(host.id, {HostSetupStep.monkeyMux, HostSetupStep.agents}),
      );
      await pump(
        tester,
        host: host,
        child: const HostSetupChecklistSheet(hostId: 3),
      );
      expect(find.bySemanticsLabel('Agent sign-in: next'), findsOneWidget);
      expect(find.textContaining('You’re connected over SSH'), findsNothing);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(HostSetupChecklistSheet)),
      );
      await tester.runAsync(
        () => container
            .read(acpRecentSessionsServiceProvider)
            .record(
              AcpRecentSessionRef(
                hostId: host.id,
                providerId: 'claude',
                bridgeId: 'bridge',
                acpSessionId: 'session',
                createdAt: DateTime(2026, 10),
                lastActivityAt: DateTime(2026, 10),
              ),
            ),
      );
      await tester.pumpAndSettle();

      expect(find.bySemanticsLabel('Agent signed in: done'), findsOneWidget);
      expect(
        find.text('All set. This host is ready for agents.'),
        findsOneWidget,
      );
    });

    testWidgets(
      'chat setup waits for both probes even after sign-in, then retries',
      (tester) async {
        final host = _host();
        await tester.runAsync(
          () =>
              HostSetupChecklistStore(SettingsService(db))
                  .markDone(host.id, {HostSetupStep.agentSignIn}),
        );
        final initial = Completer<bool?>();
        final retry = Completer<bool?>();
        var attempts = 0;
        await pump(
          tester,
          host: host,
          connected: {7: host.id},
          prober: HostSetupProber(
            probeMonkeyMux: (_) async => true,
            probeAgents: (_) => ++attempts == 1 ? initial.future : retry.future,
          ),
          child: Theme(
            data: FluttyTheme.light,
            child: HostSetupChecklistSheet(hostId: host.id, forAgentChat: true),
          ),
        );
        final ready = find.text('All set. This host is ready for agents.');
        expect(ready, findsNothing);
        expect(find.text('Checking this host…'), findsOneWidget);
        expect(find.text('gpu-box · 1 of 3 done'), findsOneWidget);
        expect(find.text('Set up SSH key (optional)'), findsOneWidget);
        initial.complete(null);
        await tester.pumpAndSettle();
        expect(ready, findsNothing);
        final failure = find.text(
          'Couldn’t check installed agents. Try again.',
        );
        expect(find.byIcon(Icons.error_outline), findsOneWidget);
        final theme = Theme.of(tester.element(failure));
        final surface = theme.bottomSheetTheme.backgroundColor!;
        final ink = tester.widget<Text>(failure).style!.color!;
        expect(ink, theme.colorScheme.onSurface);
        expect(
          contrastRatio(Color.alphaBlend(ink, surface), surface),
          greaterThanOrEqualTo(4.5),
        );
        expect(find.text('gpu-box · 2 of 3 done'), findsOneWidget);
        await tester.tap(find.text('Check again'));
        await tester.pumpAndSettle();
        expect(attempts, 2);
        expect(ready, findsNothing);
        expect(find.text('Checking this host…'), findsOneWidget);
        retry.complete(true);
        await tester.pumpAndSettle();
        expect(ready, findsOneWidget);
        expect(find.text('gpu-box · 3 of 3 done'), findsOneWidget);
        expect(find.text('Check again'), findsNothing);
        expect(find.text('Set up SSH key (optional)'), findsOneWidget);
      },
    );

    testWidgets('Check again works while the previous result is saving', (
      tester,
    ) async {
      final host = _host();
      final settings = SettingsService(db);
      await tester.runAsync(
        () => HostSetupChecklistStore(settings).markDone(host.id, {
          HostSetupStep.monkeyMux,
          HostSetupStep.agentSignIn,
        }),
      );
      final store = _DelayedProgressStore(settings);
      var attempts = 0;
      await pump(
        tester,
        host: host,
        connected: {7: host.id},
        store: store,
        prober: HostSetupProber(
          probeMonkeyMux: (_) async => true,
          probeAgents: (_) async => ++attempts == 1 ? null : true,
        ),
        child: HostSetupChecklistSheet(hostId: host.id, forAgentChat: true),
      );
      expect(
        find.text('Couldn’t check installed agents. Try again.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Check again'));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      store.save.complete();
      await tester.pumpAndSettle();
      expect(find.text('gpu-box · 3 of 3 done'), findsOneWidget);
      expect(find.text('Checking this host…'), findsNothing);
      expect(attempts, 2);
    });

    testWidgets(
      'chat progress excludes a completed key and requires a verified helper',
      (tester) async {
        final host = _host(keyId: 1, password: null);
        await tester.runAsync(
          () => HostSetupChecklistStore(SettingsService(db)).markDone(host.id, {
            HostSetupStep.agents,
            HostSetupStep.agentSignIn,
          }),
        );
        await pump(
          tester,
          host: host,
          connected: {7: host.id},
          probes: {
            host.id: const HostSetupProbeResult(
              connectionId: 7,
              agentsDetected: true,
            ),
          },
          child: HostSetupChecklistSheet(hostId: host.id, forAgentChat: true),
        );
        expect(find.text('Set up SSH key (optional)'), findsNothing);
        expect(find.text('gpu-box · 2 of 3 done'), findsOneWidget);
        expect(
          find.text('Couldn’t check MonkeyMux. Try again.'),
          findsOneWidget,
        );
        expect(find.text('Check again'), findsOneWidget);
        expect(
          find.text('All set. This host is ready for agents.'),
          findsNothing,
        );
      },
    );

    testWidgets(
      'a password login keeps the chat action above the safe area at large text',
      (tester) async {
        tester.view.physicalSize = const Size(320, 548);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final host = _host();
        await pump(
          tester,
          host: host,
          connected: {7: host.id},
          probes: {
            host.id: const HostSetupProbeResult(
              connectionId: 7,
              agentsDetected: true,
              monkeyMuxInstalled: true,
            ),
          },
          child: const MediaQuery(
            data: MediaQueryData(
              textScaler: TextScaler.linear(1.8),
              padding: EdgeInsets.only(bottom: 34),
            ),
            child: HostSetupChecklistSheet(hostId: 3, forAgentChat: true),
          ),
        );
        expect(find.text('sign in to an agent'), findsOneWidget);
        expect(find.text('gpu-box · 2 of 3 done'), findsOneWidget);
        final start = find.text('Start Agent Chat');
        expect(start.hitTestable(), findsOneWidget);
        expect(tester.getBottomLeft(start).dy, lessThan(548 - 34));
        final key = find.text('Set up SSH key (optional)');
        await tester.ensureVisible(key);
        await tester.pumpAndSettle();
        expect(start.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(key);
        await tester.pumpAndSettle();
        expect(find.byType(KeyInstallSheet), findsOneWidget);
      },
    );

    testWidgets('a key host waits for a connection to check the rest', (
      tester,
    ) async {
      final host = _host(keyId: 1, password: null);
      await pump(
        tester,
        host: host,
        child: const HostSetupChecklistSheet(hostId: 3),
      );
      expect(
        find.text('Connect to this host to check the remaining steps.'),
        findsOneWidget,
      );
    });

    testWidgets('probes a connected host once and shows the next step', (
      tester,
    ) async {
      var probes = 0;
      final host = _host(keyId: 1, password: null);
      await pump(
        tester,
        host: host,
        connected: {7: host.id},
        prober: HostSetupProber(
          probeMonkeyMux: (_) async {
            probes++;
            return false;
          },
          probeAgents: (_) async => true,
        ),
        child: const HostSetupChecklistSheet(hostId: 3),
      );
      await tester.pumpAndSettle();

      expect(probes, 1);
      expect(find.text('gpu-box · 2 of 4 done'), findsOneWidget);
      expect(find.text('Install MonkeyMux'), findsOneWidget);
      final states = await tester.runAsync(
        () => HostSetupChecklistStore(SettingsService(db)).load(),
      );
      expect(states![3]!.done, {HostSetupStep.agents});

      // Rebuilding does not probe the same connection again.
      await tester.pump();
      await tester.pumpAndSettle();
      expect(probes, 1);
    });

    testWidgets('a free user can retry a missing agent after reconnecting', (
      tester,
    ) async {
      final host = _host();
      final reconnect = Completer<bool?>();
      var probes = 0;
      await pump(
        tester,
        host: host,
        connected: {7: host.id},
        prober: HostSetupProber(
          probeMonkeyMux: (_) async => true,
          probeAgents: (_) async {
            probes++;
            if (probes == 2) return reconnect.future;
            return probes > 2;
          },
        ),
        child: HostSetupChecklistSheet(hostId: host.id, forAgentChat: true),
      );
      final retry = find.text('Check again');
      expect(retry, findsOneWidget);
      final container = ProviderScope.containerOf(tester.element(retry));
      final sessions =
          (container.read(activeSessionsProvider.notifier) as _Sessions)
            ..dropConnections();
      await tester.pumpAndSettle();
      expect(find.textContaining('Connect to this host'), findsOneWidget);
      expect(find.textContaining('Agent Management'), findsNothing);
      expect(retry, findsNothing);
      sessions.reconnect(8, host.id);
      await tester.pumpAndSettle();
      expect(find.text('Checking this host…'), findsOneWidget);
      expect(find.textContaining('Agent Management'), findsNothing);
      reconnect.complete(false);
      await tester.pumpAndSettle();
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(find.text('Start Agent Chat'), findsOneWidget);
      expect(probes, 3);
    });

    testWidgets('a reconnect probes again after a negative result', (
      tester,
    ) async {
      final probedConnections = <int>[];
      final host = _host(keyId: 1, password: null);
      final prober = HostSetupProber(
        probeMonkeyMux: (session) async {
          probedConnections.add(session.connectionId);
          return false;
        },
        probeAgents: (_) async => true,
      );
      await pump(
        tester,
        host: host,
        connected: {7: host.id},
        prober: prober,
        child: const HostSetupChecklistSheet(hostId: 3),
      );
      expect(probedConnections, [7]);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(HostSetupChecklistSheet)),
      );
      (container.read(activeSessionsProvider.notifier) as _Sessions).reconnect(
        8,
        host.id,
      );
      await tester.pumpAndSettle();
      expect(probedConnections, [7, 8]);
    });
  });
}
