// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client_capability_service.dart';
import 'package:monkeyssh/domain/services/acp_history_load_worker.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

import '../../helpers/acp_test_fakes.dart';

/// Delivers decoded frames so a test can mark bridge replay, and records the
/// notifications the client sends, which [FakeAcpTransport] does not keep.
class _FramedTransport extends FakeAcpTransport implements AcpDecodedTransport {
  _FramedTransport({super.onRequest})
    : super(agentCapabilities: const {'loadSession': true}) {
    // The byte view is unused, but closing it waits for a listener.
    incoming.listen((_) {});
  }

  final _frames = StreamController<AcpDecodedFrame>(sync: true);
  final cancels = <String>[];

  /// Whether [push] marks frames as replayed by the bridge.
  bool replaying = false;

  @override
  Stream<AcpDecodedFrame> get incomingFrames => _frames.stream;

  @override
  void push(Map<String, Object?> message) {
    if (closed) return;
    final encoded = jsonEncode(message);
    _frames.add(
      AcpDecodedFrame(
        message: AcpJson.immutableObject(
          (jsonDecode(encoded) as Map).cast<String, Object?>(),
        ),
        byteLength: encoded.length,
        isReplay: replaying,
      ),
    );
  }

  @override
  Future<void> write(List<int> bytes) {
    final message = jsonDecode(utf8.decode(bytes).trim()) as Map;
    if (message['method'] == 'session/cancel') {
      cancels.add((message['params'] as Map)['sessionId'] as String);
    }
    return super.write(bytes);
  }

  @override
  Future<void> close() async {
    await super.close();
    // Completes only once a listener sees done, which may never subscribe.
    unawaited(_frames.close());
  }
}

class _NoFiles implements AcpRemoteFileSystem {
  @override
  Future<String> canonicalizeExistingPath(String path) async => path;

  @override
  Future<String> canonicalizeWritePath(String path) async => path;

  @override
  Future<Uint8List> read(String path, {required int maxBytes}) =>
      throw const AcpClientCapabilityException('Missing file');

  @override
  Future<void> write(String path, Uint8List bytes) async {}
}

class _NoTerminals implements AcpTerminalExecutor {
  @override
  Future<AcpTerminalProcess> start(String command) =>
      throw UnimplementedError();
}

Future<void> _pump() => pumpAcpEventLoop();

/// Registers manager tests for stopping subagents and their live state.
void registerDomainServicesAcpSessionManagerSubagentTests() {
  group('acp_session_manager subagents', () {
    late AppDatabase database;
    late AcpRecentSessionsService recents;

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      recents = AcpRecentSessionsService(SettingsService(database));
    });

    tearDown(() async => database.close());

    ({
      AcpSessionManager manager,
      FakeAcpBridgeConnector connector,
      _FramedTransport Function(String bridgeId) wire,
    })
    build({
      FutureOr<bool> Function(
        FakeAcpTransport,
        Object,
        String,
        Map<String, Object?>,
      )?
      onRequest,
    }) {
      final connector = FakeAcpBridgeConnector(
        transportFactory: (_, _, _, {required takeOver}) =>
            _FramedTransport(onRequest: onRequest),
        capabilityBinding: AcpHostCapabilityBinding(
          fileSystem: _NoFiles(),
          terminalExecutor: _NoTerminals(),
        ),
      );
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: recents,
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
      );
      addTearDown(manager.dispose);
      return (
        manager: manager,
        connector: connector,
        wire: (bridgeId) => connector.transports[bridgeId]! as _FramedTransport,
      );
    }

    Future<AcpSessionKey> start(AcpSessionManager manager) async {
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/repo',
      );
      expect(result, isA<AcpSessionLaunchStarted>());
      return (result as AcpSessionLaunchStarted).key;
    }

    void announce(
      FakeAcpTransport wire,
      String parent,
      String child,
      Map<String, Object?> patch,
    ) => wire.notify('session/update', {
      'sessionId': parent,
      'update': {
        'sessionUpdate': 'subagent_update',
        'sessionId': child,
        ...patch,
      },
    });

    test(
      'keeps the description and replaces capabilities as a whole',
      () async {
        final (:manager, :connector, :wire) = build();
        final key = await start(manager);
        final transport = wire(key.bridgeId);
        AcpChildActivity? child() =>
            manager.state.byKeyValue(key.value)!.childStates['child'];

        announce(transport, key.acpSessionId, 'child', {
          'title': 'probe subagent',
          'description': 'general-purpose',
          'capabilities': {'cancel': <String, Object?>{}},
          'state': {'state': 'running'},
        });
        await _pump();
        expect(child(), (
          status: 'running',
          title: 'probe subagent',
          description: 'general-purpose',
          canCancel: true,
          stopping: false,
        ));

        // Omitted fields keep their values.
        announce(transport, key.acpSessionId, 'child', {'title': 'Renamed'});
        await _pump();
        expect(child()?.canCancel, isTrue);
        expect(child()?.description, 'general-purpose');

        for (final (capabilities, expected) in <(Object?, bool)>[
          (<String, Object?>{}, false),
          ({'cancel': <String, Object?>{}}, true),
          ({'cancel': null}, false),
          ({'cancel': true}, false),
          (null, false),
        ]) {
          announce(transport, key.acpSessionId, 'child', {
            'capabilities': capabilities,
          });
          await _pump();
          expect(child()?.canCancel, expected, reason: '$capabilities');
        }
        announce(transport, key.acpSessionId, 'child', {'description': null});
        await _pump();
        expect(child()?.description, isNull);
        expect(child()?.title, 'Renamed');
      },
    );

    test(
      'stop cancels only the child and stays stopping until it is idle',
      () async {
        final (:manager, :connector, :wire) = build();
        final key = await start(manager);
        final transport = wire(key.bridgeId);
        AcpSessionState state() => manager.state.byKeyValue(key.value)!;
        announce(transport, key.acpSessionId, 'child', {
          'title': 'probe subagent',
          'capabilities': {'cancel': <String, Object?>{}},
          'state': {'state': 'running'},
        });
        await _pump();
        transport.requestPermission('child', id: 'child-ask');
        await _pump();
        expect(state().pendingPermissions.single.sessionId, 'child');

        await manager.cancelSubagent(key, 'child');
        await _pump();
        expect(transport.cancels, ['child']);
        expect(state().childStates['child']?.stopping, isTrue);
        expect(state().promptStatus, AcpPromptStatus.idle);
        expect(
          (transport.responses['child-ask']?['result'] as Map?)?['outcome'],
          {'outcome': 'cancelled'},
        );

        // Already stopping: no second notification.
        await manager.cancelSubagent(key, 'child');
        // A report that it still needs the user keeps the stop pending.
        announce(transport, key.acpSessionId, 'child', {
          'state': {'state': 'requires_action'},
        });
        await _pump();
        expect(transport.cancels, ['child']);
        expect(state().childStates['child']?.stopping, isTrue);

        announce(transport, key.acpSessionId, 'child', {
          'state': {'state': 'idle', 'stopReason': 'cancelled'},
        });
        await _pump();
        expect(state().childStates['child']?.status, 'idle');
        expect(state().childStates['child']?.stopping, isFalse);

        // Working again after more delegation, it can be stopped again, and the
        // root's own cancel still targets only the root.
        announce(transport, key.acpSessionId, 'child', {
          'state': {'state': 'running'},
        });
        await _pump();
        await manager.cancelPrompt(key);
        expect(transport.cancels, ['child', key.acpSessionId]);
        expect(state().childStates['child']?.status, 'running');
        expect(state().childStates['child']?.stopping, isFalse);
      },
    );

    test(
      'stop is never sent without an advertised cancel on working child',
      () async {
        final (:manager, :connector, :wire) = build();
        final key = await start(manager);
        final transport = wire(key.bridgeId);
        announce(transport, key.acpSessionId, 'plain', {
          'state': {'state': 'running'},
        });
        announce(transport, key.acpSessionId, 'idle', {
          'capabilities': {'cancel': <String, Object?>{}},
          'state': {'state': 'idle'},
        });
        await _pump();
        await manager.cancelSubagent(key, 'plain');
        await manager.cancelSubagent(key, 'idle');
        await manager.cancelSubagent(key, 'unknown');
        await _pump();
        expect(transport.cancels, isEmpty);
      },
    );

    test('replayed or loaded capabilities never permit a stop', () async {
      final (:manager, :connector, :wire) = build(
        onRequest: (transport, id, method, _) {
          if (method != 'session/load') return false;
          announce(transport, 'root', 'old', {
            'title': 'Earlier worker',
            'capabilities': {'cancel': <String, Object?>{}},
            'state': {'state': 'running'},
          });
          transport.reply(id, {});
          announce(transport, 'root', 'current', {
            'capabilities': {'cancel': <String, Object?>{}},
            'state': {'state': 'running'},
          });
          return true;
        },
      );
      final result = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        acpSessionId: 'root',
        cwd: '/repo',
      );
      final key = (result as AcpSessionLaunchStarted).key;
      await _pump();
      final transport = wire(key.bridgeId);
      AcpSessionState state() => manager.state.byKeyValue(key.value)!;
      expect(state().childStates.keys, ['current']);
      expect(state().childStates['current']?.canCancel, isTrue);

      transport.replaying = true;
      announce(transport, 'root', 'replayed', {
        'capabilities': {'cancel': <String, Object?>{}},
        'state': {'state': 'running'},
      });
      await _pump();
      expect(state().childStates.containsKey('replayed'), isFalse);

      await manager.cancelSubagent(key, 'old');
      await manager.cancelSubagent(key, 'replayed');
      expect(transport.cancels, isEmpty);
      await manager.cancelSubagent(key, 'current');
      expect(transport.cancels, ['current']);
    });

    test('a reconnect hides child activity until the bridge reports it '
        'current again', () async {
      final (:manager, :connector, :wire) = build();
      final key = await start(manager);
      final transport = wire(key.bridgeId);
      // The connector owns and closes this controller.
      // ignore: close_sinks
      final states = connector.stateControllers.single;
      AcpSessionState state() => manager.state.byKeyValue(key.value)!;
      void transportState(MonkeyMuxAcpTransportStatus status) => states.add(
        MonkeyMuxAcpTransportState(
          status: status,
          bridgeId: key.bridgeId,
          lastDeliveredSequence: 4,
        ),
      );
      announce(transport, key.acpSessionId, 'child', {
        'title': 'probe subagent',
        'capabilities': {'cancel': <String, Object?>{}},
        'state': {'state': 'running'},
      });
      await _pump();
      expect(state().childStates['child']?.canCancel, isTrue);

      transportState(MonkeyMuxAcpTransportStatus.reconnecting);
      await _pump();
      expect(state().status, AcpConnectionStatus.reconnecting);
      expect(state().childStates, isEmpty);
      await manager.cancelSubagent(key, 'child');
      expect(transport.cancels, isEmpty);

      transportState(MonkeyMuxAcpTransportStatus.connected);
      await _pump();
      // Output replayed from before the drop is history: its running state
      // and cancel do not come back.
      transport.replaying = true;
      announce(transport, key.acpSessionId, 'child', {
        'capabilities': {'cancel': <String, Object?>{}},
        'state': {'state': 'running'},
      });
      await _pump();
      expect(state().status, AcpConnectionStatus.ready);
      expect(state().childStates, isEmpty);

      // The bridge's unsequenced association snapshot is current.
      transport.replaying = false;
      announce(transport, key.acpSessionId, 'child', {
        'capabilities': {'cancel': <String, Object?>{}},
        'state': {'state': 'running'},
      });
      await _pump();
      expect(state().childStates['child']?.status, 'running');
      expect(state().childStates['child']?.canCancel, isTrue);
      await manager.cancelSubagent(key, 'child');
      expect(transport.cancels, ['child']);
    });

    test('a reopened chat keeps the bridge snapshot of a running subagent '
        'through session setup', () async {
      final (:manager, :connector, :wire) = build();
      final key = await start(manager);
      await _pump();
      await manager.detachSession(key);
      await _pump();
      // The bridge primes its association snapshot of children that are
      // still running as the client reattaches, before session setup.
      var primed = false;
      final watch = manager.states.listen((aggregate) {
        final session = aggregate.byKeyValue(key.value);
        if (primed ||
            session == null ||
            !session.attached ||
            session.status != AcpConnectionStatus.connecting) {
          return;
        }
        primed = true;
        wire(key.bridgeId).notify('session/update', {
          'sessionId': key.acpSessionId,
          'update': {
            'sessionUpdate': 'subagent_update',
            'sessionId': 'child',
            'title': 'probe subagent',
            'capabilities': {'cancel': <String, Object?>{}},
            'state': {'state': 'running'},
          },
        });
      });
      addTearDown(watch.cancel);
      final result = await manager.reconnectSession(
        hostId: key.hostId,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/repo',
      );
      expect(result, isA<AcpSessionLaunchStarted>());
      await _pump();
      expect(primed, isTrue);
      final state = manager.state.byKeyValue(key.value)!;
      expect(state.status, AcpConnectionStatus.ready);
      expect(state.childStates['child']?.status, 'running');
      expect(state.childStates['child']?.canCancel, isTrue);
    });

    test('a subagent announced with the session/new response keeps its live '
        'state', () async {
      final (:manager, connector: _, wire: _) = build(
        onRequest: (transport, id, method, params) {
          if (method != 'session/new') return false;
          // The response and the child's announcement share one read.
          transport
            ..push({
              'jsonrpc': '2.0',
              'id': id,
              'result': {'sessionId': 'early-session'},
            })
            ..notify('session/update', {
              'sessionId': 'early-session',
              'update': {
                'sessionUpdate': 'subagent_update',
                'sessionId': 'child',
                'title': 'probe subagent',
                'capabilities': {'cancel': <String, Object?>{}},
                'state': {'state': 'running'},
              },
            });
          return true;
        },
      );
      final key = await start(manager);
      await _pump();
      expect(key.acpSessionId, 'early-session');
      final state = manager.state.byKeyValue(key.value)!;
      expect(state.childStates['child']?.status, 'running');
      expect(state.childStates['child']?.canCancel, isTrue);
    });

    test('resumed session preserves subagent names on post-load state-only '
        'updates, even after timeline trimming', () async {
      final (:manager, connector: _, wire: _) = build(
        onRequest: (transport, id, method, _) {
          if (method != 'session/load') return false;
          // Early subagent launched before >500 entries so its announcement is
          // evicted from the bounded timeline during load.
          announce(transport, 'root', 'early', {
            'title': 'Audit auth',
            'description': 'Explore',
            'state': {'state': 'running'},
          });
          const trimmed = AcpTimelineLimits();
          for (var i = 0; i < trimmed.maxEntries + 10; i++) {
            transport.notify('session/update', {
              'sessionId': 'root',
              'update': {
                'sessionUpdate': 'agent_message_chunk',
                'messageId': 'msg-$i',
                'content': {'type': 'text', 'text': 'step $i'},
              },
            });
          }
          // Recent subagent still inside the bounded timeline window.
          announce(transport, 'root', 'recent', {
            'title': 'Write tests',
            'description': 'general-purpose',
            'state': {'state': 'running'},
          });
          // End-of-load historical state-only updates (like claude-agent-acp
          // RfdSubagentReplay.finish()).
          announce(transport, 'root', 'recent', {
            'state': {'state': 'idle', 'stopReason': 'completed'},
          });
          announce(transport, 'root', 'early', {
            'state': {'state': 'idle', 'stopReason': 'completed'},
          });
          transport.reply(id, {});
          // Post-load live currentStates() sends state-only updates without
          // repeating title or description.
          announce(transport, 'root', 'early', {
            'state': {'state': 'idle', 'stopReason': 'completed'},
          });
          announce(transport, 'root', 'recent', {
            'state': {'state': 'idle', 'stopReason': 'completed'},
          });
          return true;
        },
      );
      final result = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        acpSessionId: 'root',
        cwd: '/repo',
      );
      final key = (result as AcpSessionLaunchStarted).key;
      await _pump();
      final state = manager.state.byKeyValue(key.value)!;
      expect(state.childStates['early'], (
        status: 'idle',
        title: 'Audit auth',
        description: 'Explore',
        canCancel: false,
        stopping: false,
      ));
      expect(state.childStates['recent'], (
        status: 'idle',
        title: 'Write tests',
        description: 'general-purpose',
        canCancel: false,
        stopping: false,
      ));
      expect(state.timeline.childLabels['early'], (
        title: 'Audit auth',
        description: 'Explore',
      ));
      // The trimmed subagent was not re-dumped as a nameless row at the end.
      expect(
        state.timeline.entries.whereType<AcpActivityRecord>().where(
          (r) => r.kind == 'child' && r.id == 'early',
        ),
        isEmpty,
      );
    });

    test('resumed session loaded on worker preserves subagent names on '
        'post-load state-only updates', () async {
      final (:manager, :connector, wire: _) = build(
        onRequest: (transport, id, method, _) {
          if (method != 'session/load') return false;
          transport.reply(id, {});
          announce(transport, 'root', 'early', {
            'state': {'state': 'idle', 'stopReason': 'completed'},
          });
          return true;
        },
      );
      connector.beginHistoryLoad =
          ({
            required sessionId,
            required loadRequestId,
            required maxFrameBytes,
            required childParents,
            required toolCallDefaults,
            required onTimeline,
            required onChildSession,
          }) {
            expect(onChildSession('root', 'early'), isTrue);
            final built =
                AcpTimelineBuilder(
                    limits: const AcpTimelineLimits(maxEntries: 2),
                  )
                  ..apply(
                    AcpActivityUpdate({
                      'sessionUpdate': 'subagent_update',
                      'sessionId': 'early',
                      'title': 'Worker subagent',
                      'description': 'Explore',
                    }),
                  )
                  ..apply(
                    AcpSessionUpdate.fromJson({
                      'sessionUpdate': 'agent_message_chunk',
                      'messageId': 'm1',
                      'content': {'type': 'text', 'text': 'one'},
                    }),
                  )
                  ..apply(
                    AcpSessionUpdate.fromJson({
                      'sessionUpdate': 'agent_message_chunk',
                      'messageId': 'm2',
                      'content': {'type': 'text', 'text': 'two'},
                    }),
                  );
            onTimeline(built, 3);
            return _CompletedHistoryLoad();
          };
      final result = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        acpSessionId: 'root',
        cwd: '/repo',
      );
      final key = (result as AcpSessionLaunchStarted).key;
      await _pump();
      final state = manager.state.byKeyValue(key.value)!;
      expect(state.childStates['early'], (
        status: 'idle',
        title: 'Worker subagent',
        description: 'Explore',
        canCancel: false,
        stopping: false,
      ));
    });

    test(
      'a reconnect keeps a subagent name when the live snapshot omits it',
      () async {
        final (:manager, :connector, :wire) = build();
        final key = await start(manager);
        final transport = wire(key.bridgeId);
        // The connector owns and closes this controller.
        // ignore: close_sinks
        final states = connector.stateControllers.single;
        announce(transport, key.acpSessionId, 'child', {
          'title': 'probe subagent',
          'description': 'Explore',
          'capabilities': {'cancel': <String, Object?>{}},
          'state': {'state': 'running'},
        });
        await _pump();
        states.add(
          MonkeyMuxAcpTransportState(
            status: MonkeyMuxAcpTransportStatus.reconnecting,
            bridgeId: key.bridgeId,
            lastDeliveredSequence: 2,
          ),
        );
        await _pump();
        states.add(
          MonkeyMuxAcpTransportState(
            status: MonkeyMuxAcpTransportStatus.connected,
            bridgeId: key.bridgeId,
            lastDeliveredSequence: 2,
          ),
        );
        await _pump();
        announce(transport, key.acpSessionId, 'child', {
          'state': {'state': 'idle'},
        });
        await _pump();
        expect(manager.state.byKeyValue(key.value)!.childStates['child'], (
          status: 'idle',
          title: 'probe subagent',
          description: 'Explore',
          canCancel: false,
          stopping: false,
        ));
      },
    );

    test('a failed load error followed by a state-only update in the same '
        'read does not promote staged replay labels', () async {
      var failLoad = false;
      final (:manager, connector: _, :wire) = build(
        onRequest: (transport, id, method, _) {
          if (method != 'session/load' || !failLoad) return false;
          announce(transport, 'root', 'child', {
            'title': 'Stale replay title',
            'description': 'Stale role',
          });
          // Error response and live state-only update arrive together before
          // `_loadExistingSession`'s `finally` runs.
          transport.push({
            'jsonrpc': '2.0',
            'id': id,
            'error': {'code': -32603, 'message': 'load failed'},
          });
          announce(transport, 'root', 'child', {
            'state': {'state': 'idle'},
          });
          return true;
        },
      );
      final result = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        acpSessionId: 'root',
        cwd: '/repo',
      );
      final key = (result as AcpSessionLaunchStarted).key;
      await _pump();
      final transport = wire(key.bridgeId);
      announce(transport, 'root', 'child', {
        'title': 'Live title',
        'description': 'Explore',
        'state': {'state': 'running'},
      });
      await _pump();
      await manager.detachSession(key);
      await _pump();
      // Reconnecting clears childStates while the controller still retains the
      // live labels; a failing load must keep them intact.
      failLoad = true;
      final reconnected = await manager.reconnectSession(
        hostId: key.hostId,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/repo',
      );
      expect(reconnected, isA<AcpSessionLaunchFailed>());
      await _pump();
      // A subsequent state-only update after reconnect still resolves the live
      // label rather than the discarded replay label.
      failLoad = false;
      final recovered = await manager.reconnectSession(
        hostId: key.hostId,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/repo',
      );
      expect(recovered, isA<AcpSessionLaunchStarted>());
      await _pump();
      announce(wire(key.bridgeId), 'root', 'child', {
        'state': {'state': 'idle'},
      });
      await _pump();
      expect(manager.state.byKeyValue(key.value)!.childStates['child'], (
        status: 'idle',
        title: 'Live title',
        description: 'Explore',
        canCancel: false,
        stopping: false,
      ));
    });

    test(
      'cuts a long subagent title before an emoji, not through it',
      () async {
        final (:manager, connector: _, :wire) = build();
        final key = await start(manager);
        announce(wire(key.bridgeId), key.acpSessionId, 'child', {
          'title': '${'x' * 254}😀 and more',
          'state': {'state': 'running'},
        });
        await _pump();

        final state = manager.state.byKeyValue(key.value)!;
        expect(state.childStates['child']?.title, '${'x' * 254}…');
      },
    );

    test(
      'idle subagent_update clears lingering liveTools for that child only',
      () async {
        final (:manager, connector: _, :wire) = build();
        final result = await manager.resumeProviderSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          acpSessionId: 'root',
          cwd: '/repo',
        );
        final key = (result as AcpSessionLaunchStarted).key;
        await _pump();
        final transport = wire(key.bridgeId);

        announce(transport, 'root', 'handoff-12345678-t1', {
          'title': 'Codex · Review',
          'state': {'state': 'running'},
        });
        announce(transport, 'root', 'other-child', {
          'title': 'Other worker',
          'state': {'state': 'running'},
        });
        transport
          ..push({
            'jsonrpc': '2.0',
            'method': 'session/update',
            'params': {
              'sessionId': 'handoff-12345678-t1',
              'update': {
                'sessionUpdate': 'tool_call',
                'toolCallId': 'unfinished',
                'title': 'Run check',
                'status': 'in_progress',
              },
            },
          })
          ..push({
            'jsonrpc': '2.0',
            'method': 'session/update',
            'params': {
              'sessionId': 'other-child',
              'update': {
                'sessionUpdate': 'tool_call',
                'toolCallId': 'still-running',
                'title': 'Keep watching',
                'status': 'in_progress',
              },
            },
          });
        await _pump();
        final handoffToolId = acpScopedToolId(
          'handoff-12345678-t1',
          'unfinished',
        );
        final otherToolId = acpScopedToolId('other-child', 'still-running');
        expect(
          manager.state.byKeyValue(key.value)!.liveTools.keys,
          containsAll([handoffToolId, otherToolId]),
        );

        announce(transport, 'root', 'handoff-12345678-t1', {
          'state': {'state': 'idle', 'stopReason': 'end_turn'},
        });
        await _pump();

        final updated = manager.state.byKeyValue(key.value)!;
        expect(updated.childStates['handoff-12345678-t1']?.status, 'idle');
        expect(updated.liveTools.containsKey(handoffToolId), isFalse);
        expect(updated.liveTools.containsKey(otherToolId), isTrue);
      },
    );

    test(
      'unannounced subagent on a single-session bridge follows live parent '
      'permission policy toggles and provider permission mode updates',
      () async {
        const modeOptions = <Map<String, Object?>>[
          {
            'id': 'mode',
            'name': 'Mode',
            'category': 'mode',
            'type': 'select',
            'currentValue': 'default',
            'options': [
              {'value': 'default', 'name': 'Default'},
              {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
            ],
          },
        ];
        final (:manager, connector: _, :wire) = build(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 'root',
                'configOptions': modeOptions,
              });
              return true;
            }
            if (method == 'session/set_config_option') {
              final val = params['value']! as String;
              transport.reply(id, {
                'configOptions': [
                  {...modeOptions.single, 'currentValue': val},
                ],
              });
              return true;
            }
            return false;
          },
        );
        final key = await start(manager);
        final transport = wire(key.bridgeId);

        // Toggle parent from Ask -> YOLO via provider permission mode; an
        // unannounced subagent permission request must auto-approve instead of
        // inheriting the stale constructor Ask policy.
        await manager.setConfigOption(
          key,
          configId: 'mode',
          value: 'bypassPermissions',
        );
        await _pump();

        final yoloReqId = transport.sendServerRequest(
          'session/request_permission',
          {
            'sessionId': 'unannounced-child-1',
            'toolCall': {
              'toolCallId': 'tc-yolo',
              'title': 'Run command',
              'kind': 'execute',
            },
            'options': [
              {'optionId': 'allow', 'kind': 'allow_once', 'name': 'Allow'},
              {'optionId': 'reject', 'kind': 'reject_once', 'name': 'Reject'},
            ],
          },
        );
        await _pump();
        expect(
          ((transport.responses[yoloReqId]?['result'] as Map?)?['outcome']
              as Map?)?['optionId'],
          'allow',
        );
        expect(
          manager.state.byKeyValue(key.value)!.pendingPermissions,
          isEmpty,
        );

        // Downgrade parent back to default (Ask); the next unannounced child
        // permission request must NOT auto-approve, and surfaces once admitted.
        await manager.setConfigOption(key, configId: 'mode', value: 'default');
        await _pump();

        final askReqId = transport.sendServerRequest(
          'session/request_permission',
          {
            'sessionId': 'unannounced-child-2',
            'toolCall': {
              'toolCallId': 'tc-ask',
              'title': 'Run command',
              'kind': 'execute',
            },
            'options': [
              {'optionId': 'allow', 'kind': 'allow_once', 'name': 'Allow'},
              {'optionId': 'reject', 'kind': 'reject_once', 'name': 'Reject'},
            ],
          },
        );
        await _pump();
        expect(transport.responses[askReqId], isNull);

        announce(transport, 'root', 'unannounced-child-2', {
          'title': 'Subagent 2',
          'state': {'state': 'running'},
        });
        await _pump();
        final pending = manager.state.byKeyValue(key.value)!.pendingPermissions;
        expect(pending, hasLength(1));
        expect(pending.single.sessionId, 'unannounced-child-2');
      },
    );

    test(
      'reconciles max(dedicated, mode) policy for subagents and enforces '
      'readOnly subagent overrides by denying writes and allowing read prompts',
      () async {
        const dualOptions = <Map<String, Object?>>[
          {
            'id': 'approval_policy',
            'name': 'Approval',
            'category': 'permissions',
            'type': 'select',
            'currentValue': 'ask',
            'options': [
              {'value': 'ask', 'name': 'Ask'},
              {'value': 'yolo', 'name': 'YOLO'},
            ],
          },
          {
            'id': 'mode',
            'name': 'Mode',
            'category': 'mode',
            'type': 'select',
            'currentValue': 'default',
            'options': [
              {'value': 'default', 'name': 'Default'},
              {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
            ],
          },
        ];
        final currentOptions = [
          for (final opt in dualOptions) Map<String, Object?>.of(opt),
        ];
        final (:manager, connector: _, :wire) = build(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 'root',
                'configOptions': currentOptions,
              });
              return true;
            }
            if (method == 'session/set_config_option') {
              final cid = params['configId']! as String;
              final val = params['value']! as String;
              for (final opt in currentOptions) {
                if (opt['id'] == cid) opt['currentValue'] = val;
              }
              transport.reply(id, {'configOptions': currentOptions});
              return true;
            }
            return false;
          },
        );
        final key = await start(manager);
        final transport = wire(key.bridgeId);

        // Switching mode=bypassPermissions while approval_policy stays ask
        // reconciles to YOLO so subagents inherit YOLO.
        await manager.setConfigOption(
          key,
          configId: 'mode',
          value: 'bypassPermissions',
        );
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.permissionPolicy,
          AcpPermissionPolicy.yolo,
        );

        final yoloChildReq = transport.sendServerRequest(
          'session/request_permission',
          {
            'sessionId': 'normal-subagent',
            'toolCall': {
              'toolCallId': 'tc-sub-yolo',
              'title': 'Edit file',
              'kind': 'edit',
            },
            'options': [
              {'optionId': 'allow', 'kind': 'allow_once', 'name': 'Allow'},
              {'optionId': 'reject', 'kind': 'reject_once', 'name': 'Reject'},
            ],
          },
        );
        await _pump();
        expect(
          ((transport.responses[yoloChildReq]?['result'] as Map?)?['outcome']
              as Map?)?['optionId'],
          'allow',
        );

        // Announce a readOnly subagent under the YOLO parent.
        announce(transport, 'root', 'ro-subagent', {
          'title': 'Read-only reviewer',
          'state': {'state': 'running'},
          '_meta': {
            'monkeyssh': {'permissionPolicy': 'readOnly'},
          },
        });
        await _pump();

        // 1. Edit permission request on the readOnly subagent is auto-denied.
        final editReq = transport.sendServerRequest(
          'session/request_permission',
          {
            'sessionId': 'ro-subagent',
            'toolCall': {
              'toolCallId': 'tc-ro-edit',
              'title': 'Edit file',
              'kind': 'edit',
            },
            'options': [
              {'optionId': 'allow', 'kind': 'allow_once', 'name': 'Allow'},
              {'optionId': 'reject', 'kind': 'reject_once', 'name': 'Reject'},
            ],
          },
        );
        await _pump();
        expect(
          ((transport.responses[editReq]?['result'] as Map?)?['outcome']
              as Map?)?['optionId'],
          'reject',
        );

        // 2. Command subject on the readOnly subagent without reject_once is cancelled.
        final cmdReq = transport.sendServerRequest(
          'session/request_permission',
          {
            'sessionId': 'ro-subagent',
            'subject': {
              'type': 'command',
              'toolCallId': 'tc-ro-cmd',
              'command': 'rm -rf /tmp/x',
            },
            'options': [
              {'optionId': 'allow', 'kind': 'allow_once', 'name': 'Allow'},
            ],
          },
        );
        await _pump();
        expect(
          ((transport.responses[cmdReq]?['result'] as Map?)?['outcome']
              as Map?)?['outcome'],
          'cancelled',
        );

        // 3. Clean read permission request on the readOnly subagent surfaces to the user
        //    (never auto-approved or auto-denied on client side).
        final readReq = transport.sendServerRequest(
          'session/request_permission',
          {
            'sessionId': 'ro-subagent',
            'toolCall': {
              'toolCallId': 'tc-ro-read',
              'title': 'Read file',
              'kind': 'read',
            },
            'options': [
              {'optionId': 'allow', 'kind': 'allow_once', 'name': 'Allow'},
              {'optionId': 'reject', 'kind': 'reject_once', 'name': 'Reject'},
            ],
          },
        );
        await _pump();
        expect(transport.responses[readReq], isNull);
        expect(
          manager.state
              .byKeyValue(key.value)!
              .pendingPermissions
              .map((p) => p.sessionId),
          ['ro-subagent'],
        );
      },
    );
  });
}

class _CompletedHistoryLoad implements AcpHistoryLoad {
  @override
  Future<void> finish() async {}
}
