// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_late_picture.dart';
import 'package:monkeyssh/domain/models/acp_peer.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_saved_chat.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_copilot_event_bridge.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_saved_chat_store.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

import '../../helpers/acp_test_fakes.dart';

const _provider = AcpBuiltinProviderIds.claudeAgent;

/// One numbered output of a bridge. A prompt has an [author], the app run
/// that sent it, and is told to every other.
typedef _Output = ({
  String method,
  Map<String, Object?> params,
  Object? author,
});

/// A bridge that outlives the app, as MonkeyMux has them: it numbers its
/// output and sends whoever attaches what they do not have yet.
class _Bridge {
  _Bridge(this.id, {this.providerId = _provider});

  final String id;
  final String providerId;
  final output = <_Output>[];
  DateTime startedAt = DateTime(2026, 12, 24, 8);

  /// The first output still kept.
  int retainedFrom = 1;

  /// Another device that has the input to itself.
  MonkeyMuxAcpLeaseHolder? holder;
  int turnsInFlight = 0;
  _Attachment? attached;

  /// Whether the agent has the chat's session open.
  bool sessionOpen = true;

  /// Whether the agent refuses to open it.
  bool refuses = false;

  /// Whether the agent refuses to send the conversation again.
  bool refusesLoad = false;

  MonkeyMuxAcpBridgeMetadata get metadata => MonkeyMuxAcpBridgeMetadata(
    id: id,
    providerId: providerId,
    provider: 'Claude Code',
    commandHash: 'hash',
    state: MonkeyMuxAcpProviderState.running,
    clientCount: 0,
    pendingRequestCount: 0,
    inFlightTurnCount: turnsInFlight,
    lastActivity: DateTime(2026, 12, 24, 9),
    startedAt: startedAt,
    nextSequence: output.length,
    sessionId: 'session-1',
    writer: holder,
  );

  void emit(String method, Map<String, Object?> params, {Object? author}) {
    output.add((method: method, params: params, author: author));
    attached?.deliver(output.length);
  }

  void update(Map<String, Object?> update, {String session = 'session-1'}) =>
      emit('session/update', {'sessionId': session, 'update': update});

  void says(String text, {String? id}) => update({
    'sessionUpdate': 'agent_message_chunk',
    'messageId': ?id,
    'content': {'type': 'text', 'text': text},
  });

  /// Ends what the agent does without a prompt.
  void rests() => update(const {
    'sessionUpdate': 'usage_update',
    'used': 5,
    'size': 10,
    'cost': {'amount': 1, 'currency': 'USD'},
  });
}

class _Attachment {
  _Attachment(this.bridge, this.run, this.resumedFrom)
    : delivered = resumedFrom;

  final _Bridge bridge;
  final Object run;
  final int resumedFrom;
  int delivered;

  /// What the bridge said of itself as it took this device in.
  MonkeyMuxAcpBridgeMetadata? greeting;
  final states = StreamController<MonkeyMuxAcpTransportState>.broadcast();
  final errors = StreamController<MonkeyMuxAcpBridgeException>.broadcast();
  late final FakeAcpTransport wire = FakeAcpTransport(
    agentCapabilities: const {
      'loadSession': true,
      'sessionCapabilities': {
        'resume': <String, Object?>{},
        'archive': <String, Object?>{},
      },
    },
    onRequest: (wire, id, method, params) async {
      switch (method) {
        case 'initialize':
          return !await _attaching;
        case 'session/resume' when bridge.refuses:
          wire.replyError(id, -32000, 'No');
          return true;
        case 'session/prompt':
          prompts.add(id);
          bridge
            ..turnsInFlight = 1
            ..emit(kAcpPeerPromptMethod, {
              'sessionId': params['sessionId'],
              'requestId': '$id',
              'prompt': params['prompt'],
            }, author: run);
          return true;
        case 'session/load' when bridge.refusesLoad:
          wire.replyError(id, -32000, 'No');
          return true;
        case 'session/load':
          // The agent's own copy of the conversation.
          for (final output in bridge.output.where((o) => o.author == null)) {
            wire.notify(output.method, output.params);
          }
          return false;
      }
      return false;
    },
  );
  final prompts = <Object>[];

  /// The bridge's greeting and replay, which come before any answer. Whether
  /// the bridge took this device in.
  late final Future<bool> _attaching = Future.delayed(
    const Duration(milliseconds: 5),
    _attach,
  );

  Future<bool> _attach() async {
    if (bridge.holder case final holder?) {
      states.add(
        MonkeyMuxAcpTransportState(
          status: MonkeyMuxAcpTransportStatus.heldElsewhere,
          bridgeId: bridge.id,
          lastDeliveredSequence: delivered,
          writer: MonkeyMuxAcpRemoteWriter(
            label: holder.label,
            lastActiveAt: holder.lastActiveAt,
            leaseLost: false,
          ),
        ),
      );
      return false;
    }
    greeting = bridge.metadata;
    if (resumedFrom > 0 && bridge.retainedFrom > resumedFrom + 1) {
      errors.add(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.replayOverflow,
          'gone',
        ),
      );
      await Future<void>.delayed(Duration.zero);
    }
    bridge.attached = this;
    for (
      var sequence = delivered + 1;
      sequence <= bridge.output.length;
      sequence++
    ) {
      if (sequence >= bridge.retainedFrom) deliver(sequence);
    }
    wire.notify(kAcpBridgeSessionSetupMethod, const {
      'sessionId': 'session-1',
      'result': <String, Object?>{},
    });
    return true;
  }

  void deliver(int sequence) {
    delivered = sequence;
    final output = bridge.output[sequence - 1];
    if (output.author != run) wire.notify(output.method, output.params);
  }
}

/// The host, as one run of the app sees it.
class _Connector extends FakeAcpBridgeConnector {
  _Connector(this.bridges)
    : super(metadataBuilder: (id) => bridges[id]!.metadata) {
    availableBridges.addAll(bridges.keys);
  }

  final Map<String, _Bridge> bridges;
  final attachments = <_Attachment>[];
  bool shares = true;

  /// How large the bridges say the conversations are.
  int replayedBytes = 0;

  /// Answers requests for parts of the conversation, if the bridges take them.
  Future<String> Function()? history;

  /// Answers requests for pictures, if the bridges hold them back.
  Future<String> Function(Map<String, Object?> request)? pictures;

  /// Runs once the bridge was looked up and before the app attaches to it.
  void Function()? beforeConnect;

  /// Whether a bridge can be stopped.
  bool stops = true;

  /// How long a chat takes to stop listening to its bridge.
  Duration? unsubscribing;

  @override
  Future<void> stopBridge(
    int hostId,
    String bridgeId, {
    bool waitForExit = false,
    bool Function()? cancelled,
  }) async {
    if (!stops) throw StateError('unreachable');
    await super.stopBridge(hostId, bridgeId);
    bridges.remove(bridgeId);
  }

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) {
    beforeConnect?.call();
    beforeConnect = null;
    final bridge = bridges[bridgeId]!;
    if (takeOver) bridge.holder = null;
    final attachment = _Attachment(bridge, this, lastAcknowledgedSequence);
    attachments.add(attachment);
    unawaited(attachment._attaching);
    final client = AcpClient(AcpJsonRpcConnection(transport: attachment.wire));
    return AcpBridgeSession(
      client: client,
      readStatus: () async => bridge.metadata,
      transportStates: attachment.states.stream,
      transportErrors: switch (unsubscribing) {
        null => attachment.errors.stream,
        final wait => Stream.multi(
          (listener) => listener.onCancel = () => Future<void>.delayed(wait),
        ),
      },
      handshakeMetadata: () => attachment.greeting,
      lastDeliveredSequence: () => attachment.delivered,
      deliveredWholeConversation: (_) =>
          attachment.resumedFrom == 0 && bridge.retainedFrom == 1,
      agentHasOpen: (_) => bridge.sessionOpen,
      replayedBytes: (_) => replayedBytes,
      waitForReplay: () => attachment._attaching,
      sharesAttach: () => shares,
      pagesHistory: () => history != null || pictures != null,
      sendsRewoundHistory: () => history != null,
      sendsLatePictures: () => pictures != null,
      requestHistory: (request) =>
          request['op'] == 'picture' ? pictures!(request) : history!(),
      isTransportConnected: () => identical(bridge.attached, attachment),
      onClose: () async {
        if (identical(bridge.attached, attachment)) bridge.attached = null;
        await client.close();
        await attachment.states.close();
        await attachment.errors.close();
      },
    );
  }
}

/// A store that can be held up once it has read a chat.
class _Store extends AcpSavedChatStore {
  _Store(super._secrets, {super.baseDirectory});

  Completer<void>? reading;
  Completer<void>? release;

  @override
  Stream<AcpReopenedChat> readHost(int hostId) =>
      super.readHost(hostId).asyncMap((chat) async {
        reading?.complete();
        await release?.future;
        return chat;
      });
}

/// Registers tests of chats that continue from their saved copy.
void registerDomainServicesAcpSessionManagerSavedChatTests() {
  group('acp_session_manager_saved_chat', () {
    late AppDatabase database;
    late Directory directory;
    late SecretEncryptionService secrets;
    late Map<String, _Bridge> bridges;
    late _Bridge bridge;
    late _Connector host;
    late _Store store;
    late AcpSessionManager manager;
    late bool pro;
    final key = AcpSessionKey.of(
      hostId: 1,
      providerId: _provider,
      bridgeId: 'bridge',
      acpSessionId: 'session-1',
    );

    AcpSessionManager startApp({
      Duration delay = const Duration(minutes: 1),
      int memory = AcpSessionManager.defaultMaxDetachedTimelineBytes,
    }) {
      host = _Connector(bridges);
      store = _Store(secrets, baseDirectory: () async => directory);
      return manager = AcpSessionManager(
        connector: host,
        windowOrigin: (id) => (
          connectionId: id,
          backend: RemoteMuxBackend.monkeyMux,
          workspace: 'api',
          projectIdentity: 'work-id',
        ),
        recentSessions: AcpRecentSessionsService(SettingsService(database)),
        savedChats: store,
        savedChatDelay: delay,
        maxDetachedTimelineBytes: memory,
        isProUnlocked: () => pro,
        diagnostics: const NoopDiagnosticsLogger(),
        detachedTurnPollInterval: const Duration(milliseconds: 10),
      );
    }

    setUp(() async {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      directory = await Directory.systemTemp.createTemp('acp-saved-chat');
      secrets = SecretEncryptionService.forTesting();
      pro = true;
      bridge = _Bridge('bridge');
      bridges = {'bridge': bridge};
      startApp();
    });
    tearDown(() async {
      await manager.dispose();
      // Whatever is still being written.
      await store.read(key);
      await database.close();
      await directory.delete(recursive: true);
    });

    AcpSessionState state([AcpSessionKey? of]) =>
        manager.state.byKeyValue((of ?? key).value)!;

    List<String> conversation([AcpSessionKey? of]) => [
      for (final entry in state(
        of,
      ).timeline.entries.whereType<AcpMessageEntry>())
        '${entry.role.name}: ${entry.content.whereType<AcpTextContent>().map((block) => block.text).join()}',
    ];

    Future<AcpSessionLaunchResult> open({
      bool takeOver = false,
      bool autoApprove = false,
      Future<bool> Function()? verifyResume,
      AcpSessionKey? of,
    }) async {
      final result = await manager.reconnectSession(
        hostId: 1,
        providerId: (of ?? key).providerId,
        bridgeId: (of ?? key).bridgeId,
        acpSessionId: (of ?? key).acpSessionId,
        cwd: '/repo',
        takeOver: takeOver,
        autoApprovePermissions: autoApprove,
        verifyResume: verifyResume,
      );
      await pumpAcpEventLoop();
      return result;
    }

    AcpSessionState? showSaved() => manager.showSavedChat(
      hostId: 1,
      providerId: _provider,
      bridgeId: 'bridge',
      matches: (_) => true,
    );

    /// Leaves the chat saved as it is and starts the app again. A connection
    /// lost with the app is never closed by it.
    Future<void> restart() async {
      await manager.detachSession(key);
      await manager.dispose();
      await store.read(key);
      startApp();
    }

    /// A conversation this device has seen, in an app that was restarted.
    Future<void> saved() async {
      bridge
        ..says('Hello', id: 'one')
        ..update(const {'sessionUpdate': 'usage_update', 'used': 5, 'size': 10})
        ..says(' there', id: 'one');
      await open();
      await restart();
    }

    test('goes on from the copy with only what is new', () async {
      await saved();
      bridge.says('More', id: 'two');

      expect(await open(), isA<AcpSessionLaunchStarted>());

      final attachment = host.attachments.single;
      expect(attachment.resumedFrom, 3);
      // Neither the history nor the setup was asked for.
      expect(attachment.wire.methods, ['initialize']);
      expect(conversation(), ['agent: Hello there', 'agent: More']);
      expect(state().status, AcpConnectionStatus.ready);
      expect(state().usage?.used, 5);
      expect(state().providerLabel, 'Claude Code');
    });

    test('a copy of the end of a long chat still offers the rest', () async {
      bridge
        ..says('No longer kept', id: 'one')
        ..says('The end', id: 'two')
        ..retainedFrom = 2;
      host.replayedBytes = 3 * 1024 * 1024;
      await open();
      expect(state().earlierMessages, AcpEarlierMessages.onHost);
      await restart();
      bridge.says('More', id: 'three');
      await open();

      expect(host.attachments.single.resumedFrom, 2);
      expect(host.attachments.single.wire.methods, ['initialize']);
      expect(conversation(), ['agent: The end', 'agent: More']);
      expect(state().earlierMessages, AcpEarlierMessages.onHost);

      expect(manager.loadEarlierMessages(key), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(conversation(), [
        'agent: No longer kept',
        'agent: The end',
        'agent: More',
      ]);
      expect(state().earlierMessages, AcpEarlierMessages.none);
    });

    test('keeps no copy that has parts of the chat twice', () async {
      bridge
        ..says('The end', id: 'one')
        ..turnsInFlight = 1
        ..refusesLoad = true;
      host.replayedBytes = 3 * 1024 * 1024;
      await open();
      // What ran was a load, which sends all of it to this device too.
      bridge
        ..update(const {
          'sessionUpdate': 'user_message_chunk',
          'content': {'type': 'text', 'text': 'Hello'},
        })
        ..says('The end', id: 'two')
        ..turnsInFlight = 0;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(host.attachments.single.wire.methods, contains('session/load'));
      expect(state().promptStatus, AcpPromptStatus.idle);
      await restart();
      await manager.loadSavedChats(1);
      expect(showSaved(), isNull);
    });

    test(
      'saved chat with an expired bridge restarts in the chosen project',
      () async {
        await saved();
        await manager.loadSavedChats(1);
        expect(showSaved()?.key, key);
        host.availableBridges.clear();
        bridges['bridge-1'] = _Bridge('bridge-1');
        final result = await manager.reconnectSession(
          hostId: key.hostId,
          connectionId: 22,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        expect(result, isA<AcpSessionLaunchStarted>());
        expect(host.startOrigins.single?.connectionId, 22);
      },
    );

    test('shows the copy before the host is asked anything', () async {
      await saved();
      expect(showSaved(), isNull);
      await manager.loadSavedChats(1);

      final shown = showSaved()!;
      expect(shown.key, key);
      expect(shown.status, AcpConnectionStatus.detached);
      expect(shown.detachReason, AcpDetachReason.connectionLost);
      expect(conversation(), ['agent: Hello there']);
      expect(host.attachments, isEmpty);

      bridge.says('More', id: 'two');
      await open(autoApprove: true);
      expect(host.attachments.single.resumedFrom, 3);
      expect(conversation(), ['agent: Hello there', 'agent: More']);
      expect(state().permissionPolicy, AcpPermissionPolicy.yolo);
      expect(showSaved(), isNull);
    });

    test('a message goes on where the copy ends', () async {
      await saved();
      bridge.says(', you', id: 'one');
      await open();
      expect(conversation(), ['agent: Hello there, you']);
    });

    test('shows the prompts of the run before that were not saved', () async {
      await saved();
      await open();
      unawaited(
        manager
            .prompt(key, const [AcpTextContent('Do it')])
            .then((_) {}, onError: (Object _) {}),
      );
      await pumpAcpEventLoop();
      bridge.says('Doing', id: 'two');
      await pumpAcpEventLoop();
      expect(conversation().last, 'agent: Doing');
      // The app is killed while the turn runs. A copy made now would miss
      // how the turn ends, so the earlier one stands.
      await restart();
      bridge
        ..says(' it', id: 'two')
        ..turnsInFlight = 0;

      await open();
      expect(host.attachments.single.resumedFrom, 3);
      expect(conversation(), [
        'agent: Hello there',
        'user: Do it',
        'agent: Doing it',
      ]);
    });

    for (final restarts in [true, false]) {
      test('shows what the agent was asked meanwhile, '
          '${restarts ? 'after a restart' : 'after a detach'}', () async {
        if (restarts) {
          await saved();
        } else {
          bridge.says('Hello there', id: 'one');
          await open();
          await manager.detachSession(key);
        }
        const asked = {
          'sessionId': 'session-1',
          'prompt': [
            {'type': 'text', 'text': 'Carry on'},
          ],
        };
        bridge
          ..emit(kAcpHostPromptMethod, asked)
          ..says('Going on', id: 'two')
          ..emit(kAcpPeerPromptMethod, asked)
          ..says('And on', id: 'three');
        await open();
        expect(host.attachments.last.resumedFrom, restarts ? 3 : 1);
        expect(conversation(), [
          'agent: Hello there',
          'user: Carry on',
          'agent: Going on',
          'user: Carry on',
          'agent: And on',
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(state().promptStatus, AcpPromptStatus.idle);
      });
    }

    test('takes out what the host asked if the agent never got it', () async {
      await saved();
      const id = 'monkeymux-host-1';
      bridge
        ..emit(kAcpHostPromptMethod, const {
          'sessionId': 'session-1',
          'requestId': id,
          'prompt': [
            {'type': 'text', 'text': 'Carry on'},
          ],
        })
        ..emit(kAcpPeerPromptWithdrawnMethod, const {
          'sessionId': 'session-1',
          'requestId': id,
        });
      await open();
      expect(conversation(), ['agent: Hello there']);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(state().promptStatus, AcpPromptStatus.idle);
    });

    test('joins a turn that is running', () async {
      await saved();
      bridge
        ..turnsInFlight = 1
        ..says('Working', id: 'two');
      await open();
      expect(host.attachments.single.wire.methods, ['initialize']);
      expect(state().promptStatus, AcpPromptStatus.streaming);
      expect(conversation(), ['agent: Hello there', 'agent: Working']);
      bridge.turnsInFlight = 0;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(state().promptStatus, AcpPromptStatus.idle);
    });

    test('opens afresh when the bridge dropped output since', () async {
      await saved();
      await manager.loadSavedChats(1);
      showSaved();
      bridge
        ..says('Lost', id: 'two')
        ..says('Kept', id: 'three')
        ..retainedFrom = 5;

      final seen = <List<String>>[];
      final listening = manager.states.listen((_) => seen.add(conversation()));
      expect(await open(), isA<AcpSessionLaunchStarted>());
      await listening.cancel();

      expect([for (final a in host.attachments) a.resumedFrom], [3, 0]);
      const whole = ['agent: Hello there', 'agent: Lost', 'agent: Kept'];
      expect(conversation(), whole);
      expect(state().status, AcpConnectionStatus.ready);
      expect(state().warning, isNull);
      // The copy stayed on screen until then, with nothing after a gap.
      for (final shown in seen) {
        expect(shown, anyOf(equals(['agent: Hello there']), equals(whole)));
      }
    });

    test('goes on after a gap while a turn runs', () async {
      await saved();
      await manager.loadSavedChats(1);
      showSaved();
      bridge
        ..says('Lost', id: 'two')
        ..says('Kept', id: 'three')
        ..retainedFrom = 5
        ..turnsInFlight = 1;
      expect(await open(), isA<AcpSessionLaunchStarted>());
      expect(host.attachments.single.resumedFrom, 3);
      expect(state().promptStatus, AcpPromptStatus.streaming);
      expect(conversation(), ['agent: Hello there', 'agent: Kept']);

      // The agent sends what is missing once it has finished.
      bridge.turnsInFlight = 0;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await pumpAcpEventLoop();
      expect(host.attachments.single.wire.methods, contains('session/load'));
      expect(state().promptStatus, AcpPromptStatus.idle);
      expect(conversation(), [
        'agent: Hello there',
        'agent: Lost',
        'agent: Kept',
      ]);
    });

    test('goes on after a gap while a turn runs that just started', () async {
      await saved();
      host.beforeConnect = () => bridge
        ..says('Lost', id: 'two')
        ..says('Kept', id: 'three')
        ..retainedFrom = 5
        ..turnsInFlight = 1;
      expect(await open(), isA<AcpSessionLaunchStarted>());
      final attachment = host.attachments.single;
      expect(attachment.resumedFrom, 3);
      // An agent cannot open a session again while it works in it.
      expect(attachment.wire.methods, ['initialize']);
      expect(state().promptStatus, AcpPromptStatus.streaming);
      expect(conversation(), ['agent: Hello there', 'agent: Kept']);

      bridge.turnsInFlight = 0;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await pumpAcpEventLoop();
      expect(attachment.wire.methods, contains('session/load'));
      expect(state().promptStatus, AcpPromptStatus.idle);
      expect(conversation(), [
        'agent: Hello there',
        'agent: Lost',
        'agent: Kept',
      ]);
    });

    test('opens afresh when only a second try finds the gap', () async {
      await saved();
      bridge
        ..sessionOpen = false
        ..refuses = true;
      expect(await open(), isA<AcpSessionLaunchFailed>());
      bridge
        ..sessionOpen = true
        ..says('Lost', id: 'two')
        ..says('Kept', id: 'three')
        ..retainedFrom = 5;
      expect(await open(), isA<AcpSessionLaunchStarted>());
      expect([for (final a in host.attachments) a.resumedFrom], [3, 3, 0]);
      expect(conversation(), [
        'agent: Hello there',
        'agent: Lost',
        'agent: Kept',
      ]);
    });

    group('with a picture that comes after the words', () {
      final data = base64Encode(List.generate(60 * 1024, (i) => i * i % 256));
      final mark = {
        'hash': sha256.convert(utf8.encode(data)).toString(),
        'size': data.length,
      };
      final asked = <Map<String, Object?>>[];

      Future<String> answer(Map<String, Object?> request) async {
        final wanted = request['picture']! as Map<String, Object?>;
        asked.add(wanted);
        expect(request['sessionId'], 'session-1');
        expect(wanted['hash'], mark['hash']);
        final offset = wanted['offset']! as int;
        return base64Encode(
          gzip.encode(
            utf8.encode(
              jsonEncode({
                'picture': {
                  'data': data.substring(
                    offset,
                    offset + (wanted['limit']! as int),
                  ),
                },
              }),
            ),
          ),
        );
      }

      void sendsPicture() => bridge
        ..update({
          'sessionUpdate': 'tool_call',
          'toolCallId': 'shot',
          'title': 'Take a screenshot',
          'status': 'completed',
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'image',
                'mimeType': 'image/png',
                'data': '',
                AcpLatePicture.field: mark,
              },
            },
          ],
        })
        ..says('There it is', id: 'one');

      AcpImageContent image() {
        final call = state().timeline.entries
            .whereType<AcpToolCallEntry>()
            .single;
        return (call.content.single as AcpToolContentBlock).content
            as AcpImageContent;
      }

      /// Has [image] on screen for the rest of the test.
      AcpLatePicture show() {
        final picture = image().latePicture!..show();
        addTearDown(picture.hide);
        return picture;
      }

      Future<void> until(bool Function() done) async {
        for (var i = 0; i < 400 && !done(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(done(), isTrue);
      }

      setUp(asked.clear);

      test('a copy says what it lacks, and gets it once attached', () async {
        sendsPicture();
        host.pictures = (_) => Completer<String>().future;
        await open();
        expect(conversation(), ['agent: There it is']);
        final picture = show();
        await until(() => picture.isComing);
        await restart();
        expect(picture.isComing, isFalse);

        // Without a connection. Nothing waits for it, and what is there is no
        // picture.
        host.pictures = answer;
        await manager.loadSavedChats(1);
        expect(showSaved()?.key, key);
        final copy = show();
        await pumpAcpEventLoop();
        expect(copy, isNot(same(picture)));
        expect((copy.isMissing, copy.isComing), (true, false));
        expect(image().data, isEmpty);
        expect(image().toJson(), containsPair(AcpLatePicture.field, mark));
        expect(asked, isEmpty);

        await open();
        await until(() => image().data.isNotEmpty);
        expect(image().data, data);
        expect(host.attachments.single.resumedFrom, 2);

        // Now the copy has it.
        await restart();
        await manager.loadSavedChats(1);
        expect(showSaved()?.key, key);
        expect(image().data, data);
        expect(image().latePicture, isNull);
      });

      test('a chat opened anew takes the one it has', () async {
        sendsPicture();
        host.pictures = answer;
        await open();
        show();
        await until(() => image().data.isNotEmpty);
        await restart();
        await manager.loadSavedChats(1);
        expect(showSaved()?.key, key);
        host.pictures = answer;
        asked.clear();
        bridge
          ..startedAt = DateTime(2026, 12, 25)
          ..output.clear();
        sendsPicture();
        await open();
        expect(host.attachments.last.resumedFrom, 0);
        await until(() => image().data.isNotEmpty);
        expect(image().data, data);
        expect(asked, isEmpty);
      });

      test('keeps a cached picture past the first batch of replay', () async {
        sendsPicture();
        host.pictures = answer;
        await open();
        show();
        await until(() => image().data.isNotEmpty);
        await restart();
        await manager.loadSavedChats(1);
        expect(showSaved()?.key, key);
        host.pictures = answer;
        asked.clear();
        bridge
          ..startedAt = DateTime(2026, 12, 25)
          ..output.clear();
        // Replay yields several times before this tool result arrives.
        for (var i = 0; i < 600; i++) {
          bridge.says('Earlier message $i', id: 'earlier-$i');
        }
        sendsPicture();
        await open();
        expect(host.attachments.last.resumedFrom, 0);
        await until(() => image().data.isNotEmpty);
        expect(image().data, data);
        expect(asked, isEmpty);
      });

      for (final restartBeforeOpening in [false, true]) {
        test(
          'recovers a picture after detaching during the '
          '${restartBeforeOpening ? 'last piece and restarting' : 'first piece'}',
          () async {
            sendsPicture();
            final paused = Completer<void>();
            final release = Completer<void>();
            host.pictures = (request) async {
              final reply = await answer(request);
              final wanted = request['picture']! as Map<String, Object?>;
              final offset = wanted['offset']! as int;
              final end = offset + (wanted['limit']! as int);
              if (!paused.isCompleted &&
                  (restartBeforeOpening ? end == data.length : offset == 0)) {
                paused.complete();
                await release.future;
              }
              return reply;
            };
            await open();
            show();
            await paused.future;
            await manager.detachSession(key);
            release.complete();

            if (restartBeforeOpening) {
              // A late answer can reach memory after the copy was saved.
              await until(() => image().data.isNotEmpty);
              await restart();
              await manager.loadSavedChats(1);
              expect(showSaved()?.key, key);
              expect(conversation(), ['agent: There it is']);
              if (image().data.isEmpty) show();
            }
            host.pictures = answer;
            await open();
            await until(() => image().data.isNotEmpty);
            expect(image().data, data);
            expect(conversation(), ['agent: There it is']);

            // The next saved copy includes the recovered bytes.
            await restart();
            await manager.loadSavedChats(1);
            expect(showSaved()?.key, key);
            expect(image().data, data);
          },
        );
      }

      test('nothing is asked for in a chat that is not on screen', () async {
        sendsPicture();
        host.pictures = answer;
        await open();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(asked, isEmpty);
        expect(image().latePicture!.isMissing, isTrue);
      });

      test('an older bridge is asked for none', () async {
        sendsPicture();
        host.history = () async => '';
        await open();
        final picture = show();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect((picture.isMissing, picture.isComing), (true, false));
      });
    });

    test('ignores the copy of a bridge that restarted', () async {
      await saved();
      bridge
        ..startedAt = DateTime(2026, 12, 25)
        ..output.clear()
        ..says('New', id: 'one')
        ..says('er', id: 'one')
        ..says(' one', id: 'one')
        ..says('!', id: 'one');
      await open();
      expect(host.attachments.single.resumedFrom, 0);
      expect(conversation(), ['agent: Newer one!']);
    });

    test('ignores the copy when the bridge restarts under it', () async {
      await saved();
      await manager.loadSavedChats(1);
      showSaved();
      host.beforeConnect = () {
        bridge
          ..startedAt = DateTime(2026, 12, 25)
          ..output.clear();
        ['New', 'er', ' one', '!', '!'].forEach(bridge.says);
      };
      final seen = <String>{};
      final listening = manager.states.listen(
        (_) => seen.add(conversation().join('|')),
      );
      expect(await open(), isA<AcpSessionLaunchStarted>());
      await listening.cancel();
      expect([for (final a in host.attachments) a.resumedFrom], [3, 0]);
      expect(conversation(), ['agent: Newer one!!']);
      // Nothing of the new conversation was added to the old one.
      expect(
        seen,
        everyElement(anyOf('agent: Hello there', 'agent: Newer one!!')),
      );
    });

    for (final (name, shown, method, params) in [
      (
        'prompt of the host',
        ['agent: Newer one', 'user: Carry on'],
        kAcpHostPromptMethod,
        const <String, Object?>{
          'sessionId': 'session-1',
          'prompt': [
            {'type': 'text', 'text': 'Carry on'},
          ],
        },
      ),
      (
        'MCP app',
        ['agent: Newer one'],
        kMcpUiToolEventMethod,
        const <String, Object?>{
          'eventId': 'event-1',
          'sessionId': 'session-1',
          'serverId': 'server',
          'toolName': 'show_chart',
          'phase': 'result',
          'resourceUri': 'ui://server/chart',
        },
      ),
    ]) {
      test('adds no $name of a restarted bridge to the copy', () async {
        await saved();
        await manager.loadSavedChats(1);
        showSaved();
        host.beforeConnect = () {
          bridge
            ..startedAt = DateTime(2026, 12, 25)
            ..output.clear();
          ['New', 'er', ' one'].forEach(bridge.says);
          bridge.emit(method, params);
        };
        final copies = <int>{};
        final listening = manager.states.listen((_) {
          if (conversation().contains('agent: Hello there')) {
            copies.add(state().timeline.entries.length);
          }
        });
        expect(await open(), isA<AcpSessionLaunchStarted>());
        await listening.cancel();
        expect([for (final a in host.attachments) a.resumedFrom], [3, 0]);
        expect(conversation(), shown);
        expect(copies, {1});
      });
    }

    test('a second try notices that the bridge restarted', () async {
      await saved();
      bridge
        ..sessionOpen = false
        ..refuses = true;
      expect(await open(), isA<AcpSessionLaunchFailed>());
      // The agent is initialized by now and a turn it runs is joined as it
      // is, so nothing else waits for the bridge to say which one it is.
      bridge
        ..sessionOpen = true
        ..turnsInFlight = 1;
      host.beforeConnect = () {
        bridge
          ..startedAt = DateTime(2026, 12, 25)
          ..turnsInFlight = 0
          ..output.clear();
        ['New', 'er', ' one', '!', '!'].forEach(bridge.says);
      };
      expect(
        await open(verifyResume: () async => true),
        isA<AcpSessionLaunchStarted>(),
      );
      expect([for (final a in host.attachments) a.resumedFrom], [3, 3, 0]);
      expect(conversation(), ['agent: Newer one!!']);
    });

    test('shows the copy read-only while another device has it', () async {
      await saved();
      bridge.holder = MonkeyMuxAcpLeaseHolder(
        label: 'Phone',
        lastActiveAt: DateTime(2026, 12, 24, 9),
        stale: false,
      );
      await open();
      expect(state().remoteWriter?.label, 'Phone');
      expect(conversation(), ['agent: Hello there']);

      bridge.says('More', id: 'two');
      await open(takeOver: true);
      expect(host.attachments.last.resumedFrom, 0);
      expect(state().remoteWriter, isNull);
      expect(conversation(), ['agent: Hello there', 'agent: More']);
    });

    test('goes on after its connection is lost', () async {
      await saved();
      await open();
      host.attachments.single.states.add(
        const MonkeyMuxAcpTransportState(
          status: MonkeyMuxAcpTransportStatus.failed,
          bridgeId: 'bridge',
          lastDeliveredSequence: 3,
        ),
      );
      await pumpAcpEventLoop();
      bridge.says('More', id: 'two');
      await open();
      expect(host.attachments.last.resumedFrom, 3);
      expect(conversation(), ['agent: Hello there', 'agent: More']);
    });

    test('saves an idle chat, and again when there is more', () async {
      await manager.dispose();
      startApp(delay: const Duration(milliseconds: 30));
      bridge.says('Hello', id: 'one');
      await open();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect((await store.read(key))!.chat.sequence, 1);

      // Not again within the minute, but at the latest when it detaches.
      bridge
        ..says(' there', id: 'one')
        ..rests();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect((await store.read(key))!.chat.sequence, 1);
      await manager.detachSession(key);
      expect((await store.read(key))!.chat.sequence, 3);
    });

    test('saves what a rewind on another device left', () async {
      await manager.dispose();
      startApp(delay: Duration.zero);
      final left = Completer<String>();
      host
        ..history = (() => left.future)
        // Not saved before the answer comes.
        ..shares = false;
      bridge.says('Removed', id: 'two');
      await open();
      bridge.update(const {
        'sessionUpdate': 'session_rewound',
        'cursorId': 'out-of-sight',
      });
      await pumpAcpEventLoop();
      expect(conversation(), ['agent: Removed']);

      host.shares = true;
      left.complete(
        base64Encode(
          gzip.encode(
            utf8.encode(
              jsonEncode({
                'epoch': 2,
                'from': 4,
                'to': 5,
                'frames': [
                  {
                    'jsonrpc': '2.0',
                    'method': 'session/update',
                    'params': {
                      'sessionId': 'session-1',
                      'update': {
                        'sessionUpdate': 'agent_message_chunk',
                        'messageId': 'one',
                        'content': {'type': 'text', 'text': 'Left'},
                      },
                    },
                  },
                ],
              }),
            ),
          ),
        ),
      );
      for (var i = 0; i < 100 && await store.read(key) == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(conversation(), ['agent: Left']);
      expect((await store.read(key))?.chat.sequence, 2);

      await manager.dispose();
      startApp();
      await open();
      expect(conversation(), ['agent: Left']);
    });

    test('does not save what a restart would lose', () async {
      bridge.says('Hello', id: 'one');
      await open();
      final wire = host.attachments.single.wire
        ..requestPermission('session-1', id: 'ask');
      await pumpAcpEventLoop();
      if (state().pendingPermissions.isNotEmpty) {
        await manager.detachSession(key);
        expect(await store.read(key), isNull);
      } else {
        // Without a capability binding the request is declined at once.
        expect(wire.responses, contains('ask'));
      }
    });

    test('does not save a chat of a bridge that is not shared', () async {
      host.shares = false;
      bridge.says('Hello', id: 'one');
      await open();
      await manager.detachSession(key);
      expect(await store.read(key), isNull);
    });

    test('does not save a chat while its agent works by itself', () async {
      Future<void> expectSaved(int? sequence) async {
        await manager.detachSession(key);
        expect((await store.read(key))?.chat.sequence, sequence);
        await open();
      }

      void child(String state) => bridge.update({
        'sessionUpdate': 'subagent_update',
        'sessionId': 'child',
        'state': {'state': state},
      });

      bridge.says('Hello', id: 'one');
      await open();
      child('running');
      await pumpAcpEventLoop();
      expect(state().promptStatus, AcpPromptStatus.idle);
      expect(state().childStates['child']?.status, 'running');
      await expectSaved(null);

      child('running');
      await pumpAcpEventLoop();
      child('idle');
      await pumpAcpEventLoop();
      await expectSaved(bridge.output.length);

      final before = bridge.output.length;
      bridge.says('One more thing', id: 'two');
      await pumpAcpEventLoop();
      expect(state().backgroundWork.agentTurn, isTrue);
      await expectSaved(before);

      bridge
        ..says(' then', id: 'two')
        ..rests();
      await pumpAcpEventLoop();
      await expectSaved(bridge.output.length);
    });

    test('does not save a chat while a Copilot task runs', () async {
      final copilot = _Bridge(
        'copilot',
        providerId: AcpBuiltinProviderIds.copilotCli,
      );
      bridges[copilot.id] = copilot;
      host.availableBridges.add(copilot.id);
      final chat = AcpSessionKey.of(
        hostId: 1,
        providerId: copilot.providerId,
        bridgeId: copilot.id,
        acpSessionId: 'session-1',
      );
      Future<int?> savedAfter(String event) async {
        copilot.emit(kAcpCopilotSessionEventMethod, {
          'sessionId': 'session-1',
          'type': event,
          'data': const {'toolCallId': 'task'},
        });
        await pumpAcpEventLoop();
        await manager.detachSession(chat);
        final reopened = await store.read(chat);
        await open(of: chat);
        return reopened?.chat.sequence;
      }

      copilot.says('Hello', id: 'one');
      await open(of: chat);
      expect(await savedAfter('subagent.started'), isNull);
      expect(await savedAfter('subagent.completed'), copilot.output.length);
    });

    test('does not save again what the copy already has', () async {
      await saved();
      final file = directory.listSync(recursive: true).whereType<File>().single;
      final before = await file.readAsBytes();
      await open();
      await manager.detachSession(key);
      await store.read(key);
      expect(await file.readAsBytes(), before);

      await open();
      bridge
        ..says('More', id: 'two')
        ..rests();
      await pumpAcpEventLoop();
      await manager.detachSession(key);
      expect((await store.read(key))!.chat.sequence, 5);
    });

    test('does not show a copy once the app locks', () async {
      await saved();
      final opening = open();
      manager.setAppLocked(locked: true);
      expect(await opening, isA<AcpSessionLaunchStarted>());
      expect(host.attachments.single.resumedFrom, 0);
      manager.setAppLocked(locked: false);
    });

    test('reads and shows nothing while the app is locked', () async {
      await saved();
      await manager.loadSavedChats(1);
      manager.setAppLocked(locked: true);
      expect(showSaved(), isNull);
      await manager.loadSavedChats(1);
      manager.setAppLocked(locked: false);
      expect(showSaved(), isNull);
      await manager.loadSavedChats(1);
      expect(showSaved(), isNotNull);
    });

    test('a saved chat takes no more room than a live one', () async {
      await saved();
      pro = false;
      for (var index = 0; index < 8; index++) {
        final other = _Bridge('other-$index');
        bridges[other.id] = other;
        host.availableBridges.add(other.id);
        final result = await open(
          of: AcpSessionKey.of(
            hostId: 1,
            providerId: _provider,
            bridgeId: other.id,
            acpSessionId: 'session-1',
          ),
        );
        if (result is AcpSessionLaunchBlocked) break;
      }
      final before = manager.state.sessions.length;
      await manager.loadSavedChats(1);
      expect(showSaved(), isNull);
      expect(await open(), isA<AcpSessionLaunchBlocked>());
      expect(manager.state.sessions, hasLength(before));
    });

    test('a stopped or deleted chat leaves no copy', () async {
      await saved();
      await open();
      await manager.stopSession(key);
      expect(await store.read(key), isNull);

      bridges['bridge'] = bridge;
      host.availableBridges.add('bridge');
      await open();
      await restart();
      expect(await store.read(key), isNotNull);
      await open();
      await manager.deleteSession(key);
      expect(await store.read(key), isNull);
    });

    test('a chat is not saved again while it stops', () async {
      await manager.dispose();
      startApp(delay: const Duration(milliseconds: 100));
      host.unsubscribing = const Duration(milliseconds: 250);
      bridge.says('Hello', id: 'one');
      await open();
      await manager.stopSession(key);
      expect(await store.read(key), isNull);
    });

    for (final fromList in [true, false]) {
      test('a chat archived ${fromList ? 'from the list' : 'while open'} '
          'leaves no copy when its window cannot be stopped', () async {
        await saved();
        await open();
        host.stops = false;
        if (fromList) {
          await manager.archiveRemoteSession(key, key.acpSessionId);
        } else {
          await manager.archiveSession(key);
        }
        expect(host.attachments.last.wire.methods, contains('session/archive'));
        // Output that a chat is saved for, though this one is open still.
        bridge
          ..says('More', id: 'two')
          ..rests();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(state().attached, isTrue);
        await restart();
        await manager.loadSavedChats(1);
        expect(showSaved(), isNull);
      });
    }

    test('a deleted host leaves no copy that was read', () async {
      await saved();
      await manager.loadSavedChats(1);
      await manager.forgetHost(1);
      expect(showSaved(), isNull);
      expect(await store.read(key), isNull);
    });

    test('a deleted host leaves no copy that is being read', () async {
      await saved();
      store
        ..reading = Completer()
        ..release = Completer();
      final loading = manager.loadSavedChats(1);
      await store.reading!.future;
      await manager.forgetHost(1);
      store.release!.complete();
      await loading;
      expect(showSaved(), isNull);
    });

    test('opens a session again that ended meanwhile', () async {
      await saved();
      bridge.sessionOpen = false;
      await open();
      final attachment = host.attachments.single;
      expect(attachment.resumedFrom, 3);
      expect(attachment.wire.methods, ['initialize', 'session/resume']);
      expect(conversation(), ['agent: Hello there']);
    });

    test('a window closed before its chat is open leaves no copy', () async {
      await saved();
      await manager.loadSavedChats(1);
      await manager.releaseSessionsForClosingMuxWindow(
        hostId: 1,
        bridgeId: 'bridge',
      );
      expect(await store.read(key), isNull);
      expect(showSaved(), isNull);
    });

    test('a chat deleted while its copy is read is not shown', () async {
      await saved();
      store
        ..reading = Completer()
        ..release = Completer();
      final loading = manager.loadSavedChats(1);
      await store.reading!.future;
      await manager.deleteSession(key);
      store.release!.complete();
      await loading;
      expect(showSaved(), isNull);
    });

    test('saved chats of all hosts share one memory budget', () async {
      // Each takes about 2,000 bytes, most of them in a terminal whose tool
      // call is no longer kept.
      Future<void> save(int hostId, String bridgeId) async {
        final timeline = AcpTimelineBuilder()
          ..apply(
            AcpTerminalUpdate.fromJson({
              'terminalId': 'terminal',
              'output': {'data': base64Encode(utf8.encode('x' * 2000))},
            }),
          )
          ..apply(
            const AcpContentChunkUpdate(
              kind: 'agent_message_chunk',
              content: AcpTextContent('Hello'),
            ),
          );
        final now = DateTime(2026, 12, 24);
        await store.save(
          AcpSavedChat(
            state: AcpSessionState(
              key: AcpSessionKey.of(
                hostId: hostId,
                providerId: _provider,
                bridgeId: bridgeId,
                acpSessionId: 'session-1',
              ),
              providerLabel: 'Claude Code',
              cwd: '/repo',
              status: AcpConnectionStatus.detached,
              createdAt: now,
              lastActivityAt: now,
            ),
            sequence: 1,
            bridgeStartedAt: now,
          ),
          timeline.record()!,
        );
      }

      int shown(int hostId, List<String> bridgeIds) => bridgeIds
          .where(
            (bridgeId) =>
                manager.showSavedChat(
                  hostId: hostId,
                  providerId: _provider,
                  bridgeId: bridgeId,
                  matches: (_) => true,
                ) !=
                null,
          )
          .length;

      await manager.dispose();
      startApp(memory: 7000);
      for (final hostId in [1, 2]) {
        await save(hostId, 'a');
        await save(hostId, 'b');
      }
      await manager.loadSavedChats(1);
      expect(shown(1, ['a']), 1);
      // One of the first host's is on screen and the other is not yet.
      await manager.loadSavedChats(2);
      expect(shown(1, ['b']) + shown(2, ['a', 'b']), 2);
    });

    test('a chat deleted before it is open leaves no copy', () async {
      await saved();
      await manager.deleteSession(key);
      expect(await store.read(key), isNull);
    });

    test('brings back what the agent runs for the chat', () async {
      bridge
        ..says('Hello', id: 'one')
        ..update(const {
          'sessionUpdate': 'subagent_update',
          'sessionId': 'child',
          'title': 'Reader',
          'state': {'state': 'idle'},
        })
        ..update(const {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'child-1',
          'content': {'type': 'text', 'text': 'Reading'},
        }, session: 'child');
      await open();
      final before = state().timeline;
      await restart();
      await open();
      expect(state().timeline.childLabels, before.childLabels);
      expect(state().timeline.entries.length, before.entries.length);
      // The subagent's updates still belong to this chat.
      bridge.update(const {
        'sessionUpdate': 'agent_message_chunk',
        'messageId': 'child-2',
        'content': {'type': 'text', 'text': 'Done'},
      }, session: 'child');
      await pumpAcpEventLoop();
      expect(state().timeline.entries.length, before.entries.length + 1);
    });
  });
}
