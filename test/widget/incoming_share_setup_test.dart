import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/auth_lifecycle_controller.dart';
import 'package:monkeyssh/app/host_key_prompt.dart';
import 'package:monkeyssh/app/incoming_share_bridge.dart';
import 'package:monkeyssh/app/router.dart';
import 'package:monkeyssh/app/routes.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/repositories/port_forward_repository.dart';
import 'package:monkeyssh/data/repositories/snippet_repository.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/services/acp_concurrency_policy.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/hidden_agent_tools.dart';
import 'package:monkeyssh/domain/services/host_key_verification.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/screens/host_edit_screen.dart';
import 'package:monkeyssh/presentation/screens/sftp_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_concurrency_choice.dart';
import 'package:monkeyssh/presentation/widgets/acp_launch_routes.dart';
import 'package:monkeyssh/presentation/widgets/connection_attempt_dialog.dart';
import 'package:monkeyssh/presentation/widgets/incoming_share.dart';
import 'package:monkeyssh/presentation/widgets/incoming_share_picker.dart';

import '../helpers/host_edit_fixture.dart';
import '../helpers/mocks.dart' show MockSshService, MockSshSession;
import '../helpers/test_fixtures.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';
import '../support/memory_settings_service.dart';

class _Auth extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.unlocked;

  void unlock() => state = AuthState.unlocked;
}

class _Hosts extends FakeHostRepository {
  _Hosts(HostEditFixture fixture, this.hosts)
    : super(
        host: fixture.host,
        database: fixture.database,
        encryptionService: fixture.encryptionService,
      );

  final List<Host> hosts;
  final updates = StreamController<List<Host>>.broadcast();

  @override
  Stream<List<Host>> watchAll() async* {
    yield List.of(hosts);
    yield* updates.stream;
  }

  @override
  Future<int> insert(HostsCompanion host) async {
    final id = await super.insert(host);
    hosts.add(
      testHost(id: id, label: host.label.value, hostname: host.hostname.value),
    );
    updates.add(List.of(hosts));
    return id;
  }
}

class _DelayedConnection extends ActiveSessionsNotifier {
  final result = Completer<SshConnectionResult>();
  final holds = <int>[];
  SshConnectionCancellationToken? token;
  Object _owner = Object();
  @override
  bool cancelConnectionAttempt(int hostId) =>
      fail('Must not cancel the whole host');

  @override
  Object connectionProgressOwner(int hostId) => _owner;

  void failNewerAttempt(int hostId) {
    _owner = Object();
    reportConnectionAttemptError(hostId, 'New attempt failed');
  }

  @override
  void holdAutomaticForwardingUntilStarted(int hostId) => holds.add(hostId);

  @override
  int? getPreferredConnectionForHost(int hostId) => null;

  @override
  Map<int, SshConnectionState> build() => {};

  @override
  Future<SshConnectionResult> connect(
    int hostId, {
    SshConnectionCancellationToken? cancellationToken,
    bool forceNew = false,
    bool useHostThemeOverrides = true,
  }) {
    token = cancellationToken;
    return result.future;
  }
}

class _Flow {
  _Flow({this.withHost = false, this.recents = const []});
  final List<AcpRecentSessionRef> recents;
  late final FakeAcpSessionManager manager;
  final bool withHost;
  final auth = _Auth();
  final items = <FutureOr<Map<String, Object>>>[];
  int pulls = 0;
  late final _Hosts hosts;
  late final GoRouter router;

  Future<void> pump(
    WidgetTester tester, {
    _DelayedConnection? connection,
    String? staleId,
    SshService? reconnectOver,
    List<Host>? savedHosts,
    AcpPromptCapabilities prompt = const AcpPromptCapabilities(image: true),
  }) async {
    final fixture = HostEditFixture(host: testHost());
    hosts = _Hosts(
      fixture,
      savedHosts ?? [if (withHost) testHost(id: 2, label: 'Orchard')],
    );
    // A failed navigation assertion can leave a covered route's stream
    // paused until the widget binding tears it down.
    addTearDown(() {
      unawaited(hosts.updates.close());
    });
    manager = FakeAcpSessionManager(
      recents: recents,
      sessions: [
        fakeAcpSession(
          key: fakeAcpKey(hostId: 2),
          title: 'Repair the build',
          status: reconnectOver == null
              ? AcpConnectionStatus.ready
              : AcpConnectionStatus.detached,
          capabilities: AcpAgentCapabilities(prompt: prompt),
        ),
        fakeAcpSession(
          key: fakeAcpKey(hostId: 99),
          title: 'Deleted host session',
        ),
      ],
    );
    addTearDown(manager.dispose);
    const channel = MethodChannel('xyz.depollsoft.monkeyssh/incoming_share');
    final messenger = tester.binding.defaultBinaryMessenger
      ..setMockMethodCallHandler(channel, (_) async {
        pulls++;
        return items.isEmpty ? null : items.removeAt(0);
      });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    router = GoRouter(
      navigatorKey: appNavigatorKey,
      routes: [
        GoRoute(path: '/', builder: (_, _) => const Scaffold()),
        GoRoute(
          path: '/hosts/add',
          name: Routes.hostAdd,
          builder: (_, _) => const HostEditScreen(),
        ),
        GoRoute(
          path: '/sftp/:hostId',
          name: Routes.sftp,
          builder: (_, state) => connection == null
              ? const Scaffold()
              : SftpScreen(
                  hostId: 2,
                  shareId: staleId ?? incomingShareId(state.extra),
                ),
        ),
        GoRoute(
          path: '/terminal/:hostId',
          name: Routes.terminal,
          builder: (context, state) {
            final key = fakeAcpKey(
              hostId: int.parse(state.pathParameters['hostId']!),
            );
            return AgentChatScreen(
              hostId: key.hostId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              providerId: key.providerId,
              connectOnMount: reconnectOver != null,
              initialShare: IncomingShareScope.maybeOf(context)?.reconnect,
              attachmentActionsBuilder: (_, _) =>
                  const AcpComposerAttachmentActions(),
            );
          },
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authStateProvider.overrideWith(() => auth),
          dateTimeNowProvider.overrideWithValue(tester.binding.clock.now),
          if (reconnectOver != null)
            sshServiceProvider.overrideWithValue(reconnectOver),
          if (connection != null)
            activeSessionsProvider.overrideWith(() => connection),
          routerProvider.overrideWithValue(router),
          databaseProvider.overrideWithValue(fixture.database),
          hostRepositoryProvider.overrideWithValue(hosts),
          settingsServiceProvider.overrideWithValue(MemorySettingsService()),
          acpSessionManagerProvider.overrideWithValue(manager),
          monetizationServiceProvider.overrideWithValue(
            createMockMonetizationService(),
          ),
          monetizationStateProvider.overrideWith(
            (_) => Stream.value(freeMonetizationState),
          ),
          keyRepositoryProvider.overrideWithValue(
            FakeKeyRepository(
              database: fixture.database,
              encryptionService: fixture.encryptionService,
            ),
          ),
          snippetRepositoryProvider.overrideWithValue(
            FakeSnippetRepository(snippets: [], database: fixture.database),
          ),
          portForwardRepositoryProvider.overrideWithValue(
            FakePortForwardRepository(database: fixture.database),
          ),
        ],
        child: MaterialApp.router(
          theme: FluttyTheme.light,
          routerConfig: router,
          builder: (_, child) => IncomingShareBridge(child: child!),
        ),
      ),
    );
    await _transition(tester);
  }
}

// HostEditScreen has ongoing animations. Advance the navigation transition
// without waiting for the entire app to stop painting.
Future<void> _transition(WidgetTester tester) async {
  for (var frame = 0; frame < 8; frame++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Map<String, Object> _photo() => {'name': 'Orchard.png', 'bytes': Uint8List(3)};

void main() {
  setUp(() => FluttyTheme.debugUseSystemFonts = true);
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  testWidgets(
    'a staged photo survives host setup cancellation, lock and save exactly once',
    (tester) async {
      final flow = _Flow()..items.add(_photo());
      await flow.pump(tester);
      expect(find.text('add a host to continue'), findsOneWidget);
      expect(find.text('Orchard.png'), findsOneWidget);
      expect(find.text('New session'), findsNothing);
      expect(find.textContaining('SFTP'), findsNothing);
      expect(find.text('Deleted host session'), findsNothing);
      await tester.tap(find.text('Add Host'));
      await _transition(tester);
      expect(find.byType(HostEditScreen), findsOneWidget);
      expect(find.text('add a host to continue').hitTestable(), findsNothing);
      await tester.binding.handlePopRoute();
      await _transition(tester);
      expect(find.text('Orchard.png'), findsOneWidget);
      flow.auth.lockForAutoLock();
      await _transition(tester);
      expect(find.byType(IncomingSharePicker), findsNothing);
      flow.auth.unlock();
      await _transition(tester);
      await tester.tap(find.text('Add Host'));
      await _transition(tester);
      await tester.enterText(
        find.byKey(const Key('host-label-field')),
        'Orchard',
      );
      flow.auth.lockForAutoLock();
      await _transition(tester);
      flow.auth.unlock();
      await _transition(tester);
      expect(find.byType(HostEditScreen), findsOneWidget);
      expect(find.byType(IncomingSharePicker), findsNothing);
      await tester.enterText(
        find.byKey(const Key('host-hostname-field')),
        'orchard.example.org',
      );
      await tester.enterText(
        find.byKey(const Key('host-username-field')),
        'demo',
      );
      final save = find.byKey(
        const Key('host-save-button'),
        skipOffstage: false,
      );
      await tester.scrollUntilVisible(
        save,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(save);
      await tester.tap(save);
      await _transition(tester);
      expect(flow.hosts.insertedHost, isNotNull);
      expect(flow.pulls, 1);
      expect(find.byType(IncomingSharePicker), findsOneWidget);
      expect(find.text('Orchard.png'), findsOneWidget);
      expect(find.text('Repair the build'), findsOneWidget);
      expect(find.textContaining('Orchard · '), findsOneWidget);
      expect(find.text('Deleted host session'), findsNothing);
      await tester.tap(find.text('Repair the build'));
      await _transition(tester);
      final composer = tester
          .widget<AcpComposer>(find.byType(AcpComposer))
          .controller;
      expect(composer.attachments, isEmpty);
      expect(findTooltip('Change destination'), findsOneWidget);
      await tester.tap(find.text('Add to draft'));
      await _transition(tester);
      expect(composer.attachments.single.candidate.name, 'Orchard.png');
      expect(flow.manager.sentPrompts, isEmpty);
      expect(find.text('Host added'), findsNothing);
      expect(find.bySemanticsLabel('Send').hitTestable(), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Send'));
      await _transition(tester);
      expect(flow.manager.sentPrompts.single.single, isA<AcpImageContent>());
      expect(flow.manager.sentPromptKeys.single, fakeAcpKey(hostId: 2));
      await tester.pumpWidget(const SizedBox.shrink());
      expect(flow.pulls, 2);
      expect(find.byType(IncomingSharePicker), findsNothing);
    },
  );

  testWidgets(
    'a shared video stays staged until the user chooses another destination',
    (tester) async {
      final bytes = Uint8List.fromList([
        0x1A,
        0x45,
        0xDF,
        0xA3,
        0x9F,
        0x42,
        0x86,
        0x81,
      ]);
      final flow = _Flow(withHost: true)
        ..items.add({
          'name': 'capture.webm',
          'bytes': bytes,
          'text': 'Watch this',
        });
      await flow.pump(
        tester,
        prompt: const AcpPromptCapabilities(audio: true, embeddedContext: true),
      );
      await tester.tap(find.text('Repair the build'));
      await _transition(tester);
      final composer =
          tester.widget<AcpComposer>(find.byType(AcpComposer)).controller
            ..setText('Keep my draft');
      await _transition(tester);
      expect(find.text('Add to draft'), findsNothing);
      expect(findTooltip('Change destination'), findsNothing);
      final change = find.text('Change destination').hitTestable();
      expect(change, findsOneWidget);
      expect(find.textContaining('Choose SFTP'), findsOneWidget);
      IncomingShareScope pending() =>
          tester.widget<IncomingShareScope>(find.byType(IncomingShareScope));
      final original = pending().item;
      expect(original?.attachment?.bytes, bytes);
      expect(pending().destination?.upload, isFalse);
      expect(flow.manager.sentPrompts, isEmpty);
      await tester.tap(change);
      await _transition(tester);
      expect(find.text('capture.webm'), findsOneWidget);
      expect(pending().destination, isNull);
      await tester.tap(find.text('Upload file with SFTP…'));
      await _transition(tester);
      expect(pending().destination, isNull);
      await tester.tap(find.text('Orchard').last);
      await _transition(tester);
      expect(pending().destination?.upload, isTrue);
      expect(pending().item, same(original));
      expect(flow.pulls, 1);
      expect(flow.manager.sentPrompts, isEmpty);
      expect(composer.text, 'Keep my draft');
      expect(composer.attachments, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a delayed native reply cannot restart the share lifetime', (
    tester,
  ) async {
    final delayed = Completer<Map<String, Object>>();
    final next = Completer<Map<String, Object>>();
    final flow = _Flow()..items.addAll([delayed.future, next.future]);
    await flow.pump(tester);
    expect(flow.pulls, 1);
    await tester.pump(const Duration(seconds: 11));
    delayed.complete({'text': 'expired share', 'remainingMs': 10000});
    await _transition(tester);
    expect(find.byType(IncomingSharePicker), findsNothing);
    expect(flow.pulls, 2);

    // The next reply still has time to be reviewed, but the time in transit
    // must also count toward its expiry.
    await tester.pump(const Duration(seconds: 6));
    next.complete({'text': 'fresh share', 'remainingMs': 10000});
    await _transition(tester);
    expect(find.text('fresh share'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await _transition(tester);
    expect(find.byType(IncomingSharePicker), findsNothing);
    expect(flow.manager.sentPrompts, isEmpty);
  });

  testWidgets(
    'no-host link hides private URL components and expires during setup',
    (tester) async {
      final flow = _Flow()
        ..items.add({
          'text': 'https://demo@example.org/path?q=private#fragment',
          'remainingMs': 15000,
        });
      await flow.pump(tester);
      expect(find.text('example.org'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      expect(find.textContaining('terminal'), findsNothing);
      await tester.tap(find.text('Add Host'));
      await _transition(tester);
      await tester.pump(const Duration(seconds: 16));
      await _transition(tester);
      expect(find.byType(HostEditScreen), findsOneWidget);
      await tester.binding.handlePopRoute();
      await _transition(tester);
      expect(find.byType(IncomingSharePicker), findsNothing);
    },
  );

  testWidgets(
    'a stale Files page cannot claim another handoff for the same host',
    (tester) async {
      final connection = _DelayedConnection();
      final flow = _Flow(withHost: true)..items.add(_photo());
      await flow.pump(tester, connection: connection, staleId: 'previous');
      await tester.tap(find.text('Upload file with SFTP…'));
      await _transition(tester);
      await tester.tap(find.text('Orchard'));
      await _transition(tester);
      expect(find.textContaining('Share no longer available'), findsOneWidget);
      expect(find.byType(IncomingShareBar), findsNothing);
      expect(connection.holds, isEmpty);
      expect(connection.token, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    },
  );

  for (final lock in [true, false]) {
    testWidgets(
      'share ${lock ? "lock" : "expiry"} dismisses only the automatic chat reconnect',
      (tester) async {
        final ssh = MockSshService();
        final session = MockSshSession();
        when(() => session.connectionId).thenReturn(7);
        when(() => session.hostId).thenReturn(2);
        when(() => ssh.getSessionsForHost(2)).thenReturn([session]);
        final flow = _Flow(withHost: true)
          ..items.add({..._photo(), 'remainingMs': 10000});
        await flow.pump(tester, reconnectOver: ssh);
        flow.manager.reconnectSessionResult = AcpSessionLaunchBlocked(
          AcpConcurrencyRequiresChoice(
            blockingSessionKeys: [fakeAcpKey(hostId: 99).value],
          ),
        );
        await tester.tap(find.text('Repair the build'));
        await _transition(tester);
        final choice = find.text('Stop and continue free');
        expect(choice, findsOneWidget);
        final wanted = flow.manager.reconnectStillWanted.single!;
        expect(wanted(), isTrue);
        final other = showDialog<void>(
          context: tester.element(choice),
          builder: (_) => const AlertDialog(title: Text('Independent dialog')),
        );
        if (lock) {
          flow.auth.lockForAutoLock();
        } else {
          await tester.pump(const Duration(seconds: 11));
        }
        await _transition(tester);
        expect(wanted(), isFalse);
        expect(find.text('Independent dialog'), findsOneWidget);
        await tester.binding.handlePopRoute();
        await _transition(tester);
        await other;
        expect(choice, findsNothing);
        expect(flow.manager.reconnects, hasLength(1));
        expect(flow.manager.sentPrompts, isEmpty);
        if (lock) {
          flow.auth.unlock();
          await _transition(tester);
          expect(find.byType(IncomingSharePicker), findsOneWidget);
          await tester.tap(find.text('Discard'));
          await _transition(tester);
        }
        expect(find.byType(IncomingSharePicker), findsNothing);
        await tester.tap(find.text('Reconnect').hitTestable().first);
        await _transition(tester);
        expect(choice, findsOneWidget);
        expect(flow.manager.reconnectStillWanted.last, isNull);
        expect(flow.manager.reconnects, hasLength(2));
        expect(
          flow.manager.reconnectReplaceKeys.every((keys) => keys.isEmpty),
          isTrue,
        );
        verifyNever(() => ssh.disconnect(7));
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('Android Back from host selection preserves the staged share', (
    tester,
  ) async {
    final flow = _Flow(withHost: true)..items.add(_photo());
    await flow.pump(tester);
    final action = find.text('Upload file with SFTP…');
    await tester.tap(action);
    await _transition(tester);
    expect(find.text('Back to agents'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await _transition(tester);
    expect(action, findsOneWidget);
    expect(find.text('Orchard.png'), findsOneWidget);
    await tester.tap(action);
    await _transition(tester);
    await tester.tap(find.text('Discard'));
    await _transition(tester);
    expect(find.byType(IncomingSharePicker), findsNothing);
    expect(flow.manager.sentPrompts, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Files cancel targets only the pending share connection', (
    tester,
  ) async {
    final connection = _DelayedConnection();
    final flow = _Flow(withHost: true)..items.add(_photo());
    await flow.pump(tester, connection: connection);
    await tester.tap(find.text('Upload file with SFTP…'));
    await _transition(tester);
    await tester.tap(find.text('Orchard'));
    await _transition(tester);
    final token = connection.token!;
    await tester.tap(find.text('Cancel connection'));
    expect(token.isCancelled, isTrue);
    connection.result.complete(const SshConnectionResult.userCancelled());
    await _transition(tester);
    expect(
      tester
          .widget<IncomingShareScope>(find.byType(IncomingShareScope))
          .item
          ?.attachment
          ?.name,
      'Orchard.png',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets(
    'expiry cancels the initial Files connection before host trust can complete',
    (tester) async {
      final connection = _DelayedConnection();
      final flow = _Flow(withHost: true)
        ..items.add({..._photo(), 'remainingMs': 10000});
      await flow.pump(tester, connection: connection);
      await tester.tap(find.text('Upload file with SFTP…'));
      await _transition(tester);
      await tester.tap(find.text('Orchard'));
      await _transition(tester);
      expect(connection.holds, isEmpty);
      expect(connection.token!.deferAutomaticForwarding, isTrue);
      final token = connection.token!;
      expect(token.isCancelled, isFalse);
      final decision = createHostKeyPromptHandler()(
        HostKeyVerificationRequest(
          presentedHostKey: VerifiedHostKey(
            hostname: 'demo.example.org',
            port: 22,
            keyType: 'ssh-ed25519',
            hostKeyBytes: Uint8List(32),
          ),
          existingKnownHost: null,
          cancellation: token.cancelled,
        ),
      );
      await _transition(tester);
      expect(find.text('Verify host identity'), findsOneWidget);
      await tester.pump(const Duration(seconds: 11));
      await _transition(tester);
      expect(token.isCancelled, isTrue);
      expect(await decision, HostKeyTrustDecision.reject);
      expect(find.byType(AlertDialog), findsNothing);
      // Cancel is still visible until the transport acknowledges expiry.
      connection.failNewerAttempt(2);
      await tester.tap(find.text('Cancel connection'));
      expect(
        connection.getConnectionAttempt(2)?.latestMessage,
        'New attempt failed',
      );
      connection.result.complete(
        const SshConnectionResult(success: true, connectionId: 7),
      );
      await _transition(tester);
      expect(find.text('Upload here'), findsNothing);
      expect(flow.manager.sentPrompts, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'a newer same-host failure cannot replace the pending share dialog’s Cancel action',
    (tester) async {
      final connection = _DelayedConnection();
      final flow = _Flow(withHost: true)..items.add(_photo());
      await flow.pump(tester, connection: connection);
      final picker = find.byType(IncomingSharePicker);
      final host = flow.hosts.hosts.single;
      SshConnectionResult? result;
      final form = showAcpLaunchSheet<void>(
        tester.element(picker),
        register: tester.widget<IncomingSharePicker>(picker).onSessionSheet,
        builder: (_) => Consumer(
          builder: (context, ref, _) => TextButton(
            onPressed: () async {
              result = await connectToHostWithProgressDialog(
                context,
                ref,
                host,
              );
            },
            child: const Text('Connect for share'),
          ),
        ),
      );
      await _transition(tester);
      await tester.tap(find.text('Connect for share'));
      await _transition(tester);
      connection.failNewerAttempt(host.id);
      await _transition(tester);
      expect(find.text('New attempt failed'), findsNothing);
      expect(find.text('Cancel'), findsOneWidget);
      expect(find.text('Close'), findsNothing);
      await tester.tap(find.text('Cancel'));
      expect(connection.token!.isCancelled, isTrue);
      connection.result.complete(const SshConnectionResult.userCancelled());
      await _transition(tester);
      expect(result?.cancelled, isTrue);
      expect(
        connection.getConnectionAttempt(host.id)?.latestMessage,
        'New attempt failed',
      );
      await tester.binding.handlePopRoute();
      await _transition(tester);
      await form;
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final expires in [false, true]) {
    testWidgets(
      'share ${expires ? "expiry" : "lock"} cancels trust and preserves the fresh picker after late success',
      (tester) async {
        final connection = _DelayedConnection();
        final flow = _Flow(withHost: true)
          ..items.add({..._photo(), 'remainingMs': 15000});
        await flow.pump(tester, connection: connection);
        final picker = find.byType(IncomingSharePicker);
        final register = tester
            .widget<IncomingSharePicker>(picker)
            .onSessionSheet;
        SshConnectionResult? result;
        var allowConnection = false;
        final form = showAcpLaunchSheet<void>(
          tester.element(picker),
          register: (route, {onRevoke}) =>
              (allowConnection || route is! DialogRoute<void>) &&
              register(route, onRevoke: onRevoke),
          builder: (_) => Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () async {
                result = await connectToHostWithProgressDialog(
                  context,
                  ref,
                  flow.hosts.hosts.single,
                );
              },
              child: const Text('Start connection'),
            ),
          ),
        );
        await _transition(tester);
        await tester.tap(find.text('Start connection'));
        await _transition(tester);
        expect(result?.cancelled, isTrue);
        expect(connection.holds, isEmpty);
        expect(find.byType(AlertDialog), findsNothing);
        result = null;
        allowConnection = true;
        await tester.tap(find.text('Start connection'));
        await _transition(tester);
        expect(result, isNull);
        expect(connection.holds, isEmpty);
        expect(connection.token!.deferAutomaticForwarding, isTrue);
        expect(find.text('Connecting to Orchard'), findsOneWidget);
        expect(connection.token?.isCancelled, isFalse);
        final decision = createHostKeyPromptHandler()(
          HostKeyVerificationRequest(
            presentedHostKey: VerifiedHostKey(
              hostname: 'orchard.example.org',
              port: 22,
              keyType: 'ssh-ed25519',
              hostKeyBytes: Uint8List(32),
            ),
            existingKnownHost: null,
            cancellation: connection.token!.cancelled,
          ),
        );
        await _transition(tester);
        expect(find.text('Verify host identity'), findsOneWidget);
        if (expires) {
          await tester.pump(const Duration(seconds: 16));
        } else {
          flow.auth.lockForAutoLock();
        }
        expect(connection.token?.isCancelled, isTrue);
        await _transition(tester);
        expect(find.byType(AlertDialog), findsNothing);
        expect(await decision, HostKeyTrustDecision.reject);
        expect(find.text('Start connection'), findsNothing);
        expect(picker, findsNothing);
        expect(appNavigatorKey.currentState!.canPop(), isFalse);
        await form;
        if (expires) {
          flow.items.add({'text': 'Another share'});
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
        } else {
          flow.auth.unlock();
        }
        await _transition(tester);
        expect(picker, findsOneWidget);
        connection.result.complete(
          const SshConnectionResult(success: true, connectionId: 7),
        );
        await _transition(tester);
        expect(result?.cancelled, isTrue);
        expect(picker, findsOneWidget);
        expect(
          find.text(expires ? 'Another share' : 'Orchard.png'),
          findsOneWidget,
        );
        expect(flow.pulls, expires ? 3 : 1);
        await tester.tap(find.text('Discard'));
        await _transition(tester);
        expect(picker, findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'share expiry removes owned launch choices only, even before build',
    (tester) async {
      final flow = _Flow(withHost: true)
        ..items.add({..._photo(), 'remainingMs': 10000});
      await flow.pump(tester);
      final picker = find.byType(IncomingSharePicker);
      final register = tester
          .widget<IncomingSharePicker>(picker)
          .onSessionSheet;
      final context = tester.element(picker);
      final form = showAcpLaunchSheet<void>(
        context,
        register: register,
        builder: (_) => const Text('session form'),
      );
      await _transition(tester);
      final choice = showAcpConcurrencyChoice(
        tester.element(find.text('session form')),
        decision: AcpConcurrencyRequiresChoice(
          blockingSessionKeys: [fakeAcpKey(hostId: 2).value],
        ),
        managerState: flow.manager.state,
      );
      final unrelated = showDialog<void>(
        context: context,
        builder: (_) => const AlertDialog(title: Text('Other dialog')),
      );
      await tester.pump(const Duration(seconds: 11));
      await _transition(tester);
      expect(find.text('Other dialog'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await _transition(tester);
      await unrelated;
      expect(find.text('session form'), findsNothing);
      expect(find.text('one native chat on free'), findsNothing);
      expect(picker, findsNothing);
      expect(appNavigatorKey.currentState!.canPop(), isFalse);
      await form;
      expect(await choice, isNull);
      expect(
        register(
          DialogRoute<void>(
            context: appNavigatorKey.currentContext!,
            builder: (_) => const SizedBox.shrink(),
          ),
        ),
        isFalse,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('hiding an agent filters only its recent share suggestions', (
    tester,
  ) async {
    final flow = _Flow(
      recents: [
        for (final id in [2, 3])
          AcpRecentSessionRef(
            hostId: id,
            providerId: AcpBuiltinProviderIds.copilotCli,
            bridgeId: 'old-$id',
            acpSessionId: 'session-$id',
            title: 'Resume on host $id',
            createdAt: DateTime(2026),
            lastActivityAt: DateTime(2026),
          ),
      ],
    )..items.add(_photo());
    await flow.pump(tester, savedHosts: [testHost(id: 2), testHost(id: 3)]);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(IncomingSharePicker)),
      listen: false,
    );
    final tools = container.read(hiddenAgentToolsProvider(2).notifier);
    expect(find.text('Resume on host 2'), findsOneWidget);
    await tools.setHidden(AgentLaunchTool.copilotCli, hidden: true);
    await _transition(tester);
    expect(find.text('Resume on host 2'), findsNothing);
    expect(find.text('Resume on host 3'), findsOneWidget);
    expect(find.text('Repair the build'), findsOneWidget);
    await tools.setHidden(AgentLaunchTool.copilotCli, hidden: false);
    await _transition(tester);
    expect(find.text('Resume on host 2'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'duplicate host labels show endpoints and distinguish matching recent sessions',
    (tester) async {
      final flow = _Flow(
        recents: [
          for (final id in [2, 3, 4])
            AcpRecentSessionRef(
              hostId: id,
              providerId: 'builtin:copilot-cli',
              bridgeId: 'old-$id',
              acpSessionId: 'session-$id',
              title: 'Review checkout',
              createdAt: DateTime(2026),
              lastActivityAt: DateTime(2026, 12, 13, 9, 40),
            ),
        ],
      )..items.add(_photo());
      await flow.pump(
        tester,
        savedHosts: [
          for (final id in [2, 3, 4])
            testHost(
              id: id,
              label: 'Orchard',
              username: 'demo',
              hostname: id == 2 ? 'build.example.org' : 'stage.example.org',
            ),
        ],
      );
      expect(find.text('build.example.org'), findsNWidgets(2));
      expect(find.text('stage.example.org'), findsNWidgets(2));
      final times = tester
          .widgetList<Text>(find.textContaining('Recent · '))
          .map((t) => t.data!)
          .toSet();
      expect(times, hasLength(3));
      expect(times.where((line) => line.contains('#')), hasLength(2));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'identical recent titles expose distinct activity and host identity',
    (tester) async {
      final flow = _Flow(
        withHost: true,
        recents: [
          for (final hour in [8, 9, 10])
            AcpRecentSessionRef(
              hostId: 2,
              providerId: 'builtin:copilot-cli',
              bridgeId: 'old-$hour',
              acpSessionId: 'session-$hour',
              title: 'Review checkout',
              createdAt: DateTime(2026),
              lastActivityAt: DateTime(
                2026,
                12,
                13,
                hour == 10 ? 9 : hour,
                0,
                hour,
              ),
            ),
        ],
      )..items.add(_photo());
      await flow.pump(tester);
      expect(find.text('Review checkout'), findsNWidgets(3));
      final times = tester
          .widgetList<Text>(find.textContaining('Recent · '))
          .map((text) => text.data)
          .toSet();
      expect(times, hasLength(3));
      expect(times.where((line) => line!.contains('#')), hasLength(2));
      expect(find.textContaining('Orchard · '), findsNWidgets(4));
      await tester.ensureVisible(find.text('Discard'));
      await tester.tap(find.text('Discard'));
      await _transition(tester);
    },
  );

  for (final locked in [false, true]) {
    testWidgets(
      'upload finishes once while ${locked ? "locked" : "inactive"}',
      (tester) async {
        final flow = _Flow(withHost: true)
          ..items.addAll([
            _photo(),
            {'text': 'next item'},
          ]);
        await flow.pump(tester);
        await tester.tap(find.text('Upload file with SFTP…'));
        await _transition(tester);
        await tester.tap(find.text('Orchard'));
        await _transition(tester);
        final share = tester.widget<IncomingShareScope>(
          find.byType(IncomingShareScope),
        );
        final pending = Completer<void>();
        var writes = 0;
        final result = share.upload!(() {
          writes++;
          return pending.future;
        });
        expect(
          await share.upload!(() async {
            writes++;
          }),
          isFalse,
        );
        if (locked) {
          flow.auth.lockForAutoLock();
        } else {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
        }
        await _transition(tester);
        pending.complete();
        await _transition(tester);
        expect(await result, !locked);
        expect(flow.pulls, 1);
        expect(writes, 1);
        if (locked) {
          flow.auth.unlock();
        } else {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
        }
        await _transition(tester);
        expect(find.text('Orchard.png'), findsNothing);
        expect(find.text('next item'), findsOneWidget);
        expect(flow.pulls, 2);
        await tester.tap(find.text('Discard'));
        await _transition(tester);
      },
    );
  }
}
