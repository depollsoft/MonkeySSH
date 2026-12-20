// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_peer.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_client_capability_service.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/screens/acp_quick_selectors.dart';

import '../../helpers/acp_test_fakes.dart';

Future<void> _pump() => pumpAcpEventLoop();

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 2),
  Duration poll = const Duration(milliseconds: 2),
}) async {
  final deadline = DateTime.now().add(timeout);
  await _pump();
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(poll);
  }
}

final class _GatedRemoteFileSystem implements AcpRemoteFileSystem {
  final Completer<void> canonicalizeStarted = Completer<void>();
  final Completer<void> canonicalizeGate = Completer<void>();

  @override
  Future<String> canonicalizeExistingPath(String path) async => path;

  @override
  Future<String> canonicalizeWritePath(String path) async {
    if (!canonicalizeStarted.isCompleted) {
      canonicalizeStarted.complete();
    }
    await canonicalizeGate.future;
    return path;
  }

  @override
  Future<Uint8List> read(String path, {required int maxBytes}) async =>
      Uint8List(0);

  @override
  Future<void> write(String path, Uint8List bytes) async {}
}

final class _NoopTerminalExecutor implements AcpTerminalExecutor {
  @override
  Future<AcpTerminalProcess> start(String command) =>
      Future<AcpTerminalProcess>.error(UnimplementedError());
}

/// Registers tests for a chat attached from several devices at once.
void registerDomainServicesAcpSessionManagerSharedAttachTests() {
  group('acp_session_manager_shared_attach', () {
    late AppDatabase database;
    late FakeAcpBridgeConnector connector;
    late AcpSessionManager manager;
    late List<Object> promptIds;
    var turnsInFlight = 0;
    var statusReadsFail = false;
    // Set when the bridge names its busy sessions; this chat is never one.
    var otherChatBusy = false;
    void Function(FakeAcpTransport wire)? onInitialize;
    void Function(FakeAcpTransport wire)? onLoad;
    void Function(FakeAcpTransport wire)? afterLoad;

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      turnsInFlight = 0;
      statusReadsFail = false;
      otherChatBusy = false;
      onInitialize = null;
      onLoad = null;
      afterLoad = null;
      promptIds = <Object>[];
      connector = FakeAcpBridgeConnector(
        metadataBuilder: (bridgeId) {
          if (statusReadsFail) throw StateError('status unavailable');
          return fakeAcpBridgeMetadata(
            bridgeId,
            inFlightTurnCount: otherChatBusy ? 1 : turnsInFlight,
            inFlightSessionRefs: otherChatBusy ? const {} : null,
          );
        },
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (wire, id, method, _) {
            if (method == 'initialize') {
              onInitialize?.call(wire);
            }
            if (method == 'session/load') {
              onLoad?.call(wire);
              if (afterLoad case final after?) {
                wire.reply(id, const <String, Object?>{});
                after(wire);
                return true;
              }
            }
            if (method != 'session/prompt') return false;
            // The test ends this device's turns itself.
            promptIds.add(id);
            return true;
          },
        ),
      );
      manager = AcpSessionManager(
        connector: connector,
        recentSessions: AcpRecentSessionsService(SettingsService(database)),
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
        detachedTurnPollInterval: const Duration(milliseconds: 5),
      );
      addTearDown(() async {
        await manager.dispose();
        await database.close();
      });
    });

    Future<AcpSessionKey> start() async {
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/repo',
      );
      await _pump();
      return (result as AcpSessionLaunchStarted).key;
    }

    FakeAcpTransport wireOf(AcpSessionKey key) =>
        connector.transports[key.bridgeId]!;

    AcpSessionState stateOf(AcpSessionKey key) =>
        manager.state.byKeyValue(key.value)!;

    Future<void> reopen(AcpSessionKey key) async {
      await manager.detachSession(key);
      await manager.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/repo',
      );
      await _pump();
    }

    List<AcpMessageEntry> userMessages(AcpSessionKey key) => [
      for (final entry in stateOf(
        key,
      ).timeline.entries.whereType<AcpMessageEntry>())
        if (entry.role == AcpMessageRole.user) entry,
    ];

    void peerPrompt(
      AcpSessionKey key,
      String text, {
      FakeAcpTransport? on,
      String requestId = 'prompt-phone',
    }) => (on ?? wireOf(key)).notify(kAcpPeerPromptMethod, {
      'sessionId': key.acpSessionId,
      'requestId': requestId,
      'prompt': [
        {'type': 'text', 'text': text},
        {
          'type': 'resource_link',
          'uri': 'file:///repo/notes.md',
          'name': 'notes.md',
        },
      ],
    });

    test('a prompt another device sent shows in the chat, which is busy '
        'until that turn ends', () async {
      final key = await start();
      turnsInFlight = 1;
      peerPrompt(key, 'from the phone');
      await _pump();

      final shown = stateOf(key).timeline.entries
          .whereType<AcpMessageEntry>()
          .single;
      expect(shown.role, AcpMessageRole.user);
      expect(
        shown.content.whereType<AcpTextContent>().single.text,
        'from the phone',
      );
      expect(shown.content.whereType<AcpResourceLinkContent>(), hasLength(1));
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);

      // No response for that request arrives here; the bridge says when
      // the turn is over.
      turnsInFlight = 0;
      await _waitUntil(() => stateOf(key).promptStatus == AcpPromptStatus.idle);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test('a prompt too large to announce shows nothing, and the chat is '
        'busy until its turn ends', () async {
      final key = await start();
      turnsInFlight = 1;
      wireOf(key).notify(kAcpPeerPromptMethod, {
        'sessionId': key.acpSessionId,
        'requestId': 'prompt-phone',
        'prompt': const <Object?>[],
      });
      await _pump();
      expect(stateOf(key).timeline.entries, isEmpty);
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);

      turnsInFlight = 0;
      await _waitUntil(() => stateOf(key).promptStatus == AcpPromptStatus.idle);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test("another chat's turn on the same bridge does not keep this one "
        'busy', () async {
      final key = await start();
      // The bridge counts a turn, and says it is not this chat's.
      otherChatBusy = true;
      peerPrompt(key, 'from the phone');
      await _pump();
      await _waitUntil(() => stateOf(key).promptStatus == AcpPromptStatus.idle);
      expect(userMessages(key), hasLength(1));
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test("another device's prompt does not cost this one's prompt its "
        'echo', () async {
      final key = await start();
      final wire = wireOf(key);
      final sent = manager.prompt(key, const [AcpTextContent('start')]);
      await _pump();
      peerPrompt(key, 'and also this');
      await _pump();
      // The agent names the first prompt only now, after the other arrived.
      wire.notify('session/update', {
        'sessionId': key.acpSessionId,
        'update': {
          'sessionUpdate': 'user_message',
          'messageId': 'remote-1',
          'content': [
            {'type': 'text', 'text': 'start'},
          ],
        },
      });
      await _pump();
      expect(userMessages(key), hasLength(2));

      wire.reply(promptIds.single, const {'stopReason': 'end_turn'});
      await sent;
    });

    test('a steer the agent declined leaves the conversation', () async {
      final key = await start();
      turnsInFlight = 1;
      peerPrompt(key, 'kept', requestId: 'steer-1');
      peerPrompt(key, 'declined', requestId: 'steer-2');
      await _pump();
      expect(userMessages(key), hasLength(2));

      // The other device sends it again later, as a prompt of its own.
      wireOf(key).notify(kAcpPeerPromptWithdrawnMethod, {
        'sessionId': key.acpSessionId,
        'requestId': 'steer-2',
      });
      await _pump();
      expect(
        userMessages(key).single.content
            .whereType<AcpTextContent>()
            .single
            .text,
        'kept',
      );
      turnsInFlight = 0;
    });

    test('a steer declined while the conversation loaded is not shown '
        'after it', () async {
      final key = await start();
      onLoad = (wire) {
        peerPrompt(key, 'declined', on: wire, requestId: 'steer-1');
        wire.notify(kAcpPeerPromptWithdrawnMethod, {
          'sessionId': key.acpSessionId,
          'requestId': 'steer-1',
        });
      };
      await reopen(key);
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(userMessages(key), isEmpty);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test('a prompt another device sent another session is ignored', () async {
      final key = await start();
      wireOf(key).notify(kAcpPeerPromptMethod, {
        'sessionId': 'another-session',
        'requestId': 'prompt-phone',
        'prompt': [
          {'type': 'text', 'text': 'not for this chat'},
        ],
      });
      await _pump();
      expect(stateOf(key).timeline.entries, isEmpty);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test("another device's prompt that outlasts this one's turn keeps the "
        'chat busy', () async {
      final key = await start();
      final wire = wireOf(key);
      final sent = manager.prompt(key, const [AcpTextContent('start')]);
      await _pump();
      // The other device stops this turn and starts its own.
      turnsInFlight = 1;
      peerPrompt(key, 'do this instead');
      await _pump();
      wire.reply(promptIds.single, const {'stopReason': 'cancelled'});
      await sent;
      await _pump();
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);

      turnsInFlight = 0;
      await _waitUntil(() => stateOf(key).promptStatus == AcpPromptStatus.idle);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test("another device's steer of this one's turn ends with that "
        'turn', () async {
      final key = await start();
      final wire = wireOf(key);
      final sent = manager.prompt(key, const [AcpTextContent('start')]);
      await _pump();
      peerPrompt(key, 'and also this');
      await _pump();
      expect(
        stateOf(key).timeline.entries.whereType<AcpMessageEntry>(),
        hasLength(2),
      );

      wire.reply(promptIds.single, const {'stopReason': 'end_turn'});
      await sent;
      await _pump();
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
      expect(stateOf(key).lastStopReason, AcpStopReason.endTurn);
    });

    test("a queued prompt waits for another device's turn that outlasts "
        "this one's", () async {
      final key = await start();
      final wire = wireOf(key);
      final first = manager.prompt(key, const [AcpTextContent('start')]);
      await _pump();
      final second = manager.prompt(key, const [AcpTextContent('next')]);
      await _pump();
      expect(promptIds, hasLength(1));
      // The other device stops this turn and starts its own.
      turnsInFlight = 1;
      peerPrompt(key, 'do this instead');
      await _pump();
      wire.reply(promptIds.single, const {'stopReason': 'cancelled'});
      await first;
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(promptIds, hasLength(1));
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);

      turnsInFlight = 0;
      await _waitUntil(() => promptIds.length == 2);
      expect(promptIds, hasLength(2));
      wire.reply(promptIds.last, const {'stopReason': 'end_turn'});
      await second;
      await _pump();
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test("a queued prompt follows another device's steer that ended with "
        "this one's turn", () async {
      final key = await start();
      final wire = wireOf(key);
      final first = manager.prompt(key, const [AcpTextContent('start')]);
      await _pump();
      final second = manager.prompt(key, const [AcpTextContent('next')]);
      peerPrompt(key, 'and also this');
      await _pump();
      wire.reply(promptIds.single, const {'stopReason': 'end_turn'});
      await first;
      await _pump();
      expect(promptIds, hasLength(2));
      wire.reply(promptIds.last, const {'stopReason': 'end_turn'});
      await second;
    });

    test("another device's prompt keeps the chat busy when the bridge "
        'cannot say whether its turn still runs', () async {
      final key = await start();
      final wire = wireOf(key);
      final sent = manager.prompt(key, const [AcpTextContent('start')]);
      await _pump();
      turnsInFlight = 1;
      peerPrompt(key, 'do this instead');
      await _pump();
      statusReadsFail = true;
      wire.reply(promptIds.single, const {'stopReason': 'cancelled'});
      await sent;
      await _pump();
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);

      // Asked again until it answers.
      statusReadsFail = false;
      turnsInFlight = 0;
      await _waitUntil(() => stateOf(key).promptStatus == AcpPromptStatus.idle);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test('a prompt another device sent while this one loaded the '
        'conversation shows once it has', () async {
      final key = await start();
      onLoad = (wire) {
        turnsInFlight = 1;
        peerPrompt(key, 'from the phone', on: wire);
      };
      await reopen(key);

      expect(
        userMessages(key).single.content
            .whereType<AcpTextContent>()
            .single
            .text,
        'from the phone',
      );
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);

      turnsInFlight = 0;
      await _waitUntil(() => stateOf(key).promptStatus == AcpPromptStatus.idle);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test('a prompt the loaded conversation already has is not shown '
        'twice', () async {
      final key = await start();
      onLoad = (wire) {
        turnsInFlight = 1;
        peerPrompt(key, 'from the phone', on: wire);
        wire.notify('session/update', {
          'sessionId': key.acpSessionId,
          'update': {
            'sessionUpdate': 'user_message_chunk',
            'content': {'type': 'text', 'text': 'from the phone'},
          },
        });
      };
      await reopen(key);
      await _pump();

      expect(userMessages(key), hasLength(1));
      // The turn it started still runs.
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);

      turnsInFlight = 0;
      await _waitUntil(() => stateOf(key).promptStatus == AcpPromptStatus.idle);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test('a prompt sent after the conversation loaded shows, though the '
        'last one loaded reads the same', () async {
      final key = await start();
      onLoad = (wire) => wire.notify('session/update', {
        'sessionId': key.acpSessionId,
        'update': {
          'sessionUpdate': 'user_message_chunk',
          'content': {'type': 'text', 'text': 'continue'},
        },
      });
      afterLoad = (wire) {
        turnsInFlight = 1;
        peerPrompt(key, 'continue', on: wire);
      };
      await reopen(key);
      await _pump();

      expect(userMessages(key), hasLength(2));
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);

      turnsInFlight = 0;
      await _waitUntil(() => stateOf(key).promptStatus == AcpPromptStatus.idle);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test('a permission another device answered is dropped '
        'unanswered', () async {
      final key = await start();
      final wire = wireOf(key)
        ..requestPermission(key.acpSessionId, id: 'permission-1');
      await _pump();
      expect(stateOf(key).pendingPermissions, hasLength(1));

      wire.notify(kAcpPeerRequestResolvedMethod, {'requestId': 'permission-1'});
      await _pump();
      expect(stateOf(key).pendingPermissions, isEmpty);
      // The bridge already has the other device's answer.
      expect(wire.responses.containsKey('permission-1'), isFalse);
    });

    test('mid-turn attach restores model, mode, and config selectors from '
        'primed bridge session setup without calling session/load', () async {
      const bridgeId = 'bridge-mcp-antigravity';
      const sessionId = 'agy-session-1';
      connector
        ..sharesAttach = true
        ..availableBridges.add(bridgeId);
      turnsInFlight = 1;
      onInitialize = (wire) {
        // A stale retained config_option_update arrives right before the
        // authoritative monkeyssh/session/setup in the same synchronous burst;
        // deferred session-update pumping must not overwrite setup.
        wire
          ..notify('session/update', {
            'sessionId': sessionId,
            'update': {
              'sessionUpdate': 'config_option_update',
              'configOptions': [
                {
                  'id': 'model',
                  'name': 'Model',
                  'category': 'model',
                  'type': 'select',
                  'currentValue': 'claude-opus-4',
                  'options': [
                    {'value': 'gemini-3-pro', 'name': 'Gemini 3 Pro'},
                    {'value': 'claude-opus-4', 'name': 'Claude Opus 4'},
                  ],
                },
              ],
            },
          })
          ..notify(kAcpBridgeSessionSetupMethod, {
            'sessionId': sessionId,
            'modes': {
              'currentModeId': 'agent',
              'availableModes': [
                {'id': 'agent', 'name': 'Agent'},
                {'id': 'plan', 'name': 'Plan'},
              ],
            },
            'models': {
              'currentModelId': 'gemini-3-pro',
              'availableModels': [
                {'modelId': 'gemini-3-pro', 'name': 'Gemini 3 Pro'},
                {'modelId': 'claude-opus-4', 'name': 'Claude Opus 4'},
              ],
            },
            'configOptions': [
              {
                'id': 'model',
                'name': 'Model',
                'category': 'model',
                'type': 'select',
                'currentValue': 'gemini-3-pro',
                'options': [
                  {'value': 'gemini-3-pro', 'name': 'Gemini 3 Pro'},
                  {'value': 'claude-opus-4', 'name': 'Claude Opus 4'},
                ],
              },
              {
                'id': 'approval_mode',
                'name': 'Approval',
                'category': 'mode',
                'type': 'select',
                'currentValue': 'yolo',
                'options': [
                  {'value': 'ask', 'name': 'Ask'},
                  {'value': 'yolo', 'name': 'YOLO'},
                ],
              },
            ],
            'availableCommands': [
              {'name': 'compact', 'description': 'Compact context'},
            ],
          });
      };

      final result = await manager.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.antigravity,
        bridgeId: bridgeId,
        acpSessionId: sessionId,
        cwd: '/repo',
        permissionPolicy: AcpPermissionPolicy.yolo,
      );
      await _pump();

      final key = (result as AcpSessionLaunchStarted).key;
      final session = stateOf(key);
      expect(wireOf(key).methods, isNot(contains('session/load')));
      expect(session.modelState?.currentModelId, 'gemini-3-pro');
      expect(session.modeState?.currentModeId, 'agent');
      expect(session.configOptions, hasLength(2));
      expect(session.availableCommands.map((c) => c.name), contains('compact'));

      final selectors = buildAcpQuickSelectors(
        session,
        providerId: AcpBuiltinProviderIds.antigravity,
        setConfigOption: (_, _) async {},
        setModel: (_) async {},
        setMode: (_) async {},
      );
      expect(selectors.map((s) => s.label), contains('Model'));
      expect(
        selectors.firstWhere((s) => s.label == 'Model').currentValue,
        'gemini-3-pro',
      );

      // Live setup updates from peer option changes stay in sync.
      wireOf(key).notify(kAcpBridgeSessionSetupMethod, {
        'sessionId': sessionId,
        'models': {
          'currentModelId': 'claude-opus-4',
          'availableModels': [
            {'modelId': 'gemini-3-pro', 'name': 'Gemini 3 Pro'},
            {'modelId': 'claude-opus-4', 'name': 'Claude Opus 4'},
          ],
        },
        'configOptions': [
          {
            'id': 'model',
            'name': 'Model',
            'category': 'model',
            'type': 'select',
            'currentValue': 'claude-opus-4',
            'options': [
              {'value': 'gemini-3-pro', 'name': 'Gemini 3 Pro'},
              {'value': 'claude-opus-4', 'name': 'Claude Opus 4'},
            ],
          },
        ],
      });
      await _pump();
      expect(stateOf(key).modelState?.currentModelId, 'claude-opus-4');

      // Omitted configOptions preserves current options, whereas an explicit
      // empty configOptions list clears them.
      wireOf(key).notify(kAcpBridgeSessionSetupMethod, {
        'sessionId': sessionId,
        'availableCommands': [
          {'name': 'help', 'description': 'Help'},
        ],
      });
      await _pump();
      expect(stateOf(key).configOptions, hasLength(1));

      wireOf(key).notify(kAcpBridgeSessionSetupMethod, {
        'sessionId': sessionId,
        'configOptions': const <Object?>[],
      });
      await _pump();
      expect(stateOf(key).configOptions, isEmpty);
      turnsInFlight = 0;
    });

    test('shared-attach mid-turn reconnect honors YOLO permission policy for '
        'requests replayed during initialize', () async {
      const bridgeId = 'bridge-mcp-yolo';
      const sessionId = 'agy-yolo-1';
      connector
        ..sharesAttach = true
        ..availableBridges.add(bridgeId);
      turnsInFlight = 1;
      onInitialize = (wire) {
        wire.requestPermission(sessionId, id: 'perm-during-init');
      };

      final result = await manager.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.antigravity,
        bridgeId: bridgeId,
        acpSessionId: sessionId,
        cwd: '/repo',
        permissionPolicy: AcpPermissionPolicy.yolo,
      );
      await _pump();

      final key = (result as AcpSessionLaunchStarted).key;
      expect(stateOf(key).pendingPermissions, isEmpty);
      final response = wireOf(key).responses['perm-during-init'];
      expect(response, isNotNull);
      final outcome =
          ((response!['result']! as Map)['outcome']! as Map)['optionId'];
      expect(outcome, 'allow');
      turnsInFlight = 0;
    });

    test(
      'shared-attach mid-turn reconnect syncs YOLO policy to primed subagents '
      'while respecting explicit ask overrides',
      () async {
        const bridgeId = 'bridge-mcp-subagents';
        const rootSessionId = 'agy-root-1';
        const inheritedChildId = 'agy-child-inherited';
        const askChildId = 'agy-child-ask';
        connector
          ..sharesAttach = true
          ..availableBridges.add(bridgeId);
        turnsInFlight = 1;
        onInitialize = (wire) {
          wire
            ..notify('session/update', {
              'sessionId': rootSessionId,
              'update': {
                'sessionUpdate': 'subagent_update',
                'sessionId': inheritedChildId,
                'title': 'Inherited child',
                'status': 'running',
              },
            })
            ..notify('session/update', {
              'sessionId': rootSessionId,
              'update': {
                'sessionUpdate': 'subagent_update',
                'sessionId': askChildId,
                'title': 'Ask child',
                'status': 'running',
                '_meta': {
                  'monkeyssh': {'permissionPolicy': 'ask'},
                },
              },
            });
        };

        final result = await manager.reconnectSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.antigravity,
          bridgeId: bridgeId,
          acpSessionId: rootSessionId,
          cwd: '/repo',
          permissionPolicy: AcpPermissionPolicy.yolo,
        );
        await _pump();

        final key = (result as AcpSessionLaunchStarted).key;
        final wire = wireOf(key)
          ..requestPermission(inheritedChildId, id: 'perm-child-inherited')
          ..requestPermission(askChildId, id: 'perm-child-ask');
        await _pump();

        // Inherited child auto-approved under parent YOLO policy.
        expect(wire.responses.containsKey('perm-child-inherited'), isTrue);
        // Explicit ask override still surfaces for manual approval.
        expect(wire.responses.containsKey('perm-child-ask'), isFalse);
        expect(
          stateOf(key).pendingPermissions.map((p) => p.sessionId),
          contains(askChildId),
        );
        turnsInFlight = 0;
      },
    );

    test('shared-attach reconnect after detach keeps honoring YOLO permission '
        'policy on the fresh capability service', () async {
      connector.sharesAttach = true;
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.antigravity,
        cwd: '/repo',
        permissionPolicy: AcpPermissionPolicy.yolo,
      );
      await _pump();
      final key = (result as AcpSessionLaunchStarted).key;
      expect(stateOf(key).permissionPolicy, AcpPermissionPolicy.yolo);

      // Detach and reconnect the existing session controller, creating a fresh
      // bridge attachment and capability service.
      await manager.detachSession(key);
      await manager.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.antigravity,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/repo',
        permissionPolicy: AcpPermissionPolicy.yolo,
      );
      await _pump();

      wireOf(key)
          .requestPermission(key.acpSessionId, id: 'perm-after-reconnect');
      await _pump();
      expect(stateOf(key).pendingPermissions, isEmpty);
      expect(wireOf(key).responses.containsKey('perm-after-reconnect'), isTrue);
    });

    test(
      'shared-attach mid-turn reconnect with autoAcceptEdits does not bump '
      'policy revision while async edit path validation is in flight',
      () async {
        const bridgeId = 'bridge-mcp-auto-edits';
        const sessionId = 'agy-auto-edits-1';
        final gatedFs = _GatedRemoteFileSystem();
        connector
          ..sharesAttach = true
          ..availableBridges.add(bridgeId)
          ..capabilityBinding = AcpHostCapabilityBinding(
            fileSystem: gatedFs,
            terminalExecutor: _NoopTerminalExecutor(),
          );
        turnsInFlight = 1;
        onInitialize = (wire) {
          wire.request('perm-edit-in-flight', 'session/request_permission', {
            'sessionId': sessionId,
            'toolCall': {
              'toolCallId': 'edit-1',
              'kind': 'edit',
              'title': 'Edit file',
              'locations': [
                {'path': '/repo/lib/app.dart'},
              ],
            },
            'options': const [
              {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            ],
          });
        };

        final result = await manager.reconnectSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.antigravity,
          bridgeId: bridgeId,
          acpSessionId: sessionId,
          cwd: '/repo',
          permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
        );
        await gatedFs.canonicalizeStarted.future;
        // initialize (and post-initialize _syncPermissionPolicies) has already
        // finished; now let the in-flight SFTP canonicalization resolve.
        gatedFs.canonicalizeGate.complete();
        await _pump();

        final key = (result as AcpSessionLaunchStarted).key;
        expect(stateOf(key).pendingPermissions, isEmpty);
        final response = wireOf(key).responses['perm-edit-in-flight'];
        expect(response, isNotNull);
        final outcome =
            ((response!['result']! as Map)['outcome']! as Map)['optionId'];
        expect(outcome, 'allow');
        turnsInFlight = 0;
      },
    );
  });
}
