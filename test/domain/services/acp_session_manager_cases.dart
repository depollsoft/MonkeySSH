// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_active_model.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_background_work.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/models/acp_late_picture.dart';
import 'package:monkeyssh/domain/models/acp_peer.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_activity.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/acp_usage_limit.dart';
import 'package:monkeyssh/domain/models/acp_writer_lease.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_client_capability_service.dart';
import 'package:monkeyssh/domain/services/acp_history_load_worker.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_telemetry.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_composer_controller.dart';
import 'package:monkeyssh/presentation/controllers/acp_turn_recovery.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart'
    as presentation;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';

import '../../helpers/acp_background_probe.dart';

/// In-memory ACP agent that responds to a real [AcpClient] over NDJSON bytes
/// and can push server-initiated notifications and permission requests.
class _FakeAcpServer implements AcpTransport {
  _FakeAcpServer({
    this.protocolV2 = false,
    this.supportsResume = true,
    this.supportsSteering = false,
    this.steeringAgentInfo,
    this.requireSteeringNegotiation = false,
    this.steeringReason,
    this.steeringErrorCode,
    this.failCancel = false,
    this.supportsLoad = true,
    this.authMethods = const <Map<String, Object?>>[],
    this.failNewSession = false,
    this.rejectInitialize = false,
    this.rejectResume = false,
    this.resumeInvalidParams,
    this.rejectLoadAlreadyLoaded = false,
    this.alreadyLoadedSessionId,
    this.newSessionErrorCode = -32000,
    this.newSessionErrorMessage = 'Session creation failed',
    this.newSessionErrorData,
    this.promptErrorMessage,
    this.replayTextOnLoad,
    this.replayTextOnResume,
    this.loadErrorMessage,
    this.onInitialize,
    this.replayUpdateCountOnLoad = 0,
    this.replayUpdatesOnLoad = const <Map<String, Object?>>[],
    this.loadResponseGate,
    this.newResponseGate,
    this.permissionIdOnLoad,
    this.permissionIdOnResume,
    this.supportsLogout = false,
    this.authenticated = false,
    this.authenticateErrorMessage,
    this.promptRequiresAuthentication = false,
    this.storedSessions,
  });

  /// Sessions answered by `session/list`; `null` leaves it unadvertised.
  final List<Map<String, Object?>>? storedSessions;

  /// `cwd` filter of each `session/list` request, in order.
  final List<String?> listedCwds = <String?>[];

  /// `(sessionId, cwd)` of each `session/load` request, in order.
  final List<(String, String)> loadRequests = <(String, String)>[];
  final resumedIds = <String>[];

  /// Session ids closed with `session/close`, in order.
  final List<String> closedSessions = <String>[];

  /// When true, `session/close` is recorded but never answered.
  bool holdClose = false;

  /// Called right after `session/fork` is answered.
  void Function()? onForkAnswered;

  final bool protocolV2;
  final bool supportsResume;
  final bool supportsSteering;
  final Map<String, Object?>? steeringAgentInfo;
  final bool requireSteeringNegotiation;
  final String? steeringReason;
  final int? steeringErrorCode;
  bool failCancel;
  Completer<void>? promptWriteGate;
  final steeringGate = Completer<String>();
  final steeringRequests = <Map<String, Object?>>[];
  final promptInputs = <Object?>[];
  final promptParams = <Map<String, Object?>>[];
  int _v2MessageCounter = 0;

  /// Advertises `agentCapabilities.auth.logout`.
  final bool supportsLogout;

  /// Whether `authenticate` succeeded (or the agent started signed in).
  bool authenticated;

  /// When set, `authenticate` fails with this message.
  final String? authenticateErrorMessage;

  /// When true, `session/prompt` fails with `auth_required` while signed out.
  final bool promptRequiresAuthentication;

  /// Optional gate holding the `authenticate` response.
  Completer<void>? authenticateGate;

  /// Method ids sent to `authenticate`, in order.
  final List<String> authenticatedMethodIds = <String>[];

  /// Params of the most recent `initialize` request.
  Map<String, Object?>? initializeParams;
  final bool supportsLoad;
  final List<Map<String, Object?>> authMethods;

  /// When true, `session/new` replies with a JSON-RPC error.
  final bool failNewSession;

  /// When true, `initialize` rejects the client metadata.
  final bool rejectInitialize;

  /// When true, `session/resume` rejects reconnect setup.
  final bool rejectResume;

  /// An invalid-params response to session/resume, including v2 history loads.
  final String? resumeInvalidParams;

  /// When true, `session/load` reports that the live session is already loaded.
  final bool rejectLoadAlreadyLoaded;

  /// Optional session id named by the already-loaded error response.
  final String? alreadyLoadedSessionId;

  /// When true, `session/delete` returns a provider error.
  bool failDelete = false;

  /// JSON-RPC error code returned when session creation is rejected.
  final int newSessionErrorCode;

  /// JSON-RPC error message returned when session creation is rejected.
  final String newSessionErrorMessage;

  /// JSON-RPC error `data` returned when session creation is rejected.
  final Object? newSessionErrorData;

  /// When set, session/prompt returns this remote error message.
  String? promptErrorMessage;
  int promptErrorCode = -32000;
  Object? promptErrorData;

  /// When set, a `session/load` pushes an agent message chunk with this text
  /// BEFORE replying, simulating synchronous history replay during the load.
  String? replayTextOnLoad;

  /// Optional history text synchronously replayed by `session/resume`.
  final String? replayTextOnResume;

  /// Fails a load after emitting its history, to exercise partial replay.
  String? loadErrorMessage;

  /// Simulates bridge history delivered during a new attachment's handshake.
  final void Function(_FakeAcpServer server)? onInitialize;

  /// Number of same-message content chunks synchronously replayed on load.
  final int replayUpdateCountOnLoad;

  /// Exact typed updates synchronously replayed after the generated burst.
  final List<Map<String, Object?>> replayUpdatesOnLoad;

  /// Holds the session/load response so reconnecting-state publication can be
  /// observed independently from provider history latency.
  Future<void>? loadResponseGate;

  /// Holds back only the answer to `session/load`, and no later request.
  Future<void>? loadAnswerGate;

  /// Holds back `session/resume`.
  Future<void>? resumeGate;

  /// Runs when the client cancels a request it made.
  void Function()? onCancelRequest;
  final Future<void>? newResponseGate;

  /// When set, a `session/load` pushes a permission request with this stable
  /// JSON-RPC id before replying, simulating a replayed pending permission.
  final String? permissionIdOnLoad;

  /// Stable permission request delivered during the first resumed setup call.
  final String? permissionIdOnResume;

  final _incoming = StreamController<List<int>>(sync: true);
  final List<String> methods = <String>[];
  final List<String> newSessionCwds = <String>[];
  final List<String> cancelledSessions = <String>[];

  /// `sessionId` of each `session/prompt` request, in order.
  final List<Object?> promptSessionIds = <Object?>[];
  final Map<Object, Object?> permissionResponses = <Object, Object?>{};
  final Queue<Object> _heldPromptIds = Queue<Object>();
  bool holdPrompts = false;

  /// What `session/set_config_option` is answered with, when set.
  List<Map<String, Object?>>? configOptionsAnswer;
  int _sessionCounter = 0;
  int _serverRequestId = 0;
  bool closed = false;

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  @override
  Future<void> write(List<int> bytes) async {
    final decoded = jsonDecode(utf8.decode(bytes).trim());
    final message = (decoded! as Map).cast<String, Object?>();
    final method = message['method'];
    final id = message['id'];

    if (method == null && id != null) {
      // A client response to one of our server requests.
      permissionResponses[id] = message['result'] ?? message['error'];
      return;
    }
    if (method is String) methods.add(method);

    if (id == null) {
      if (method == r'$/cancel_request') onCancelRequest?.call();
      if (method == 'session/cancel') {
        if (failCancel) {
          throw StateError('cancel transport failed');
        }
        final params = (message['params']! as Map).cast<String, Object?>();
        cancelledSessions.add(params['sessionId']! as String);
      }
      return;
    }

    switch (method) {
      case 'initialize':
        onInitialize?.call(this);
        initializeParams = (message['params']! as Map).cast<String, Object?>();
        if (rejectInitialize) {
          _replyError(id, -32602, 'Invalid params');
          break;
        }
        final clientMeta =
            (initializeParams?['clientCapabilities'] as Map?)?['_meta'] as Map?;
        final clientSteeringNegotiated = switch (clientMeta?['steering']) {
          {'supported': true} || true => true,
          _ => false,
        };
        final advertiseSteering =
            supportsSteering &&
            (!requireSteeringNegotiation || clientSteeringNegotiated);
        if (protocolV2) {
          _reply(id, {
            'protocolVersion': 2,
            'info':
                steeringAgentInfo ??
                const {
                  'name': '@agentclientprotocol/claude-agent-acp',
                  'title': 'Claude Code',
                  'version': '0.115.0',
                },
            if (advertiseSteering)
              '_meta': {
                'steering': {'supported': true},
              },
            'capabilities': {
              'session': {
                if (supportsLoad) 'load': <String, Object?>{},
                if (supportsResume) 'resume': <String, Object?>{},
                if (storedSessions != null) 'list': <String, Object?>{},
                'fork': <String, Object?>{},
                'close': <String, Object?>{},
                'delete': <String, Object?>{},
              },
            },
            if (authMethods.isNotEmpty) 'authMethods': authMethods,
          });
          break;
        }
        _reply(id, {
          'protocolVersion': 1,
          if (steeringAgentInfo != null)
            'agentInfo': steeringAgentInfo
          else if (supportsSteering)
            'agentInfo': {
              'name': '@agentclientprotocol/codex-acp',
              'version': '2.4.0',
            },
          if (advertiseSteering)
            '_meta': {
              'steering': {'supported': true},
            },
          'agentCapabilities': {
            'loadSession': supportsLoad,
            if (supportsLogout) 'auth': {'logout': <String, Object?>{}},
            'sessionCapabilities': {
              if (supportsResume) 'resume': <String, Object?>{},
              if (storedSessions != null) 'list': <String, Object?>{},
              'fork': <String, Object?>{},
              'close': <String, Object?>{},
              'delete': <String, Object?>{},
            },
          },
          if (authMethods.isNotEmpty) 'authMethods': authMethods,
        });
      case 'session/new':
        if (newResponseGate != null) await newResponseGate;
        final params = (message['params']! as Map).cast<String, Object?>();
        newSessionCwds.add(params['cwd']! as String);
        if ((authMethods.isNotEmpty && !authenticated) || failNewSession) {
          _replyError(
            id,
            newSessionErrorCode,
            newSessionErrorMessage,
            data: newSessionErrorData,
          );
        } else {
          _reply(id, {'sessionId': 'session-${++_sessionCounter}'});
        }
      case 'session/fork':
        final sessionId = 'fork-${++_sessionCounter}';
        _reply(id, {'sessionId': sessionId});
        onForkAnswered?.call();
      case 'session/resume':
        if (authMethods.isNotEmpty && !authenticated) {
          _replyError(id, -32000, 'Authentication required');
          break;
        }
        final params = (message['params']! as Map).cast<String, Object?>();
        final sessionId = params['sessionId'] as String? ?? '';
        resumedIds.add(sessionId);
        if (resumeGate != null) await resumeGate;
        if (resumeInvalidParams case final message?) {
          _replyError(id, -32602, message);
          break;
        }
        if (replayTextOnResume != null) {
          pushUpdate(sessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'resume-replay',
            'content': {'type': 'text', 'text': replayTextOnResume},
          });
        }
        if (permissionIdOnResume != null) {
          _pushPermission(permissionIdOnResume!, sessionId, 'replayed-tool');
        }
        if (rejectResume) {
          _replyError(id, -32603, 'Resume failed');
          break;
        }
        _reply(id, {
          'configOptions': [
            {
              'type': 'boolean',
              'id': 'reasoning',
              'name': 'Reasoning',
              'value': true,
            },
          ],
        });
      case 'session/list':
        final params = (message['params']! as Map).cast<String, Object?>();
        final cwd = params['cwd'] as String?;
        listedCwds.add(cwd);
        _reply(id, {
          'sessions': [
            for (final session
                in storedSessions ?? const <Map<String, Object?>>[])
              if (cwd == null || session['cwd'] == cwd) session,
          ],
        });
      case 'session/load':
        final params = (message['params']! as Map).cast<String, Object?>();
        final sessionId = params['sessionId'] as String? ?? '';
        loadRequests.add((sessionId, params['cwd'] as String? ?? ''));
        if (rejectLoadAlreadyLoaded) {
          final loadedId = alreadyLoadedSessionId ?? sessionId;
          _replyError(id, -32602, 'Session $loadedId is already loaded');
          break;
        }
        // Emit synchronous replay BEFORE replying to the load request.
        if (replayTextOnLoad != null) {
          pushUpdate(sessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'replay',
            'content': {'type': 'text', 'text': replayTextOnLoad},
          });
        }
        for (var index = 0; index < replayUpdateCountOnLoad; index++) {
          pushUpdate(sessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'replay-burst',
            'content': {'type': 'text', 'text': 'chunk-$index '},
          });
        }
        for (final update in replayUpdatesOnLoad) {
          pushUpdate(sessionId, update);
        }
        if (permissionIdOnLoad != null) {
          _pushPermission(permissionIdOnLoad!, sessionId, 'replay-tool');
        }
        if (loadResponseGate != null) await loadResponseGate;
        final answerGate = loadAnswerGate;
        if (answerGate != null) {
          final refusal = loadErrorMessage;
          unawaited(
            answerGate.then(
              (_) => refusal == null
                  ? _reply(id, <String, Object?>{})
                  : _replyError(id, -32603, refusal),
            ),
          );
          break;
        }
        if (loadErrorMessage != null) {
          _replyError(id, -32603, loadErrorMessage!);
          break;
        }
        _reply(id, <String, Object?>{});
      case 'authenticate':
        final params = (message['params']! as Map).cast<String, Object?>();
        authenticatedMethodIds.add(params['methodId']! as String);
        if (authenticateGate != null) await authenticateGate!.future;
        if (authenticateErrorMessage != null) {
          _replyError(id, -32603, authenticateErrorMessage!);
        } else {
          authenticated = true;
          _reply(id, <String, Object?>{});
        }
      case 'logout':
        authenticated = false;
        _reply(id, <String, Object?>{});
      case '_session/steering':
        steeringRequests.add(
          (message['params']! as Map).cast<String, Object?>(),
        );
        // Leave the write path available while the provider decides.
        unawaited(
          steeringGate.future.then((outcome) {
            if (steeringErrorCode case final code?) {
              _replyError(id, code, 'Steering error');
            } else {
              _reply(id, {
                'outcome': outcome,
                if (steeringReason != null) 'reason': steeringReason,
              });
            }
          }),
        );
      case 'session/prompt':
        final params = (message['params']! as Map).cast<String, Object?>();
        promptParams.add(params);
        promptInputs.add(params['prompt']);
        promptSessionIds.add(params['sessionId']);
        if (promptRequiresAuthentication && !authenticated) {
          _replyError(id, -32000, 'Authentication required');
        } else if (promptErrorMessage != null) {
          _replyError(
            id,
            promptErrorCode,
            promptErrorMessage!,
            data: promptErrorData,
          );
        } else if (holdPrompts) {
          _heldPromptIds.addLast(id);
          await promptWriteGate?.future;
        } else if (protocolV2) {
          final msgId = 'v2-msg-${++_v2MessageCounter}';
          final sid = params['sessionId'] as String? ?? '';
          _reply(id, {'messageId': msgId});
          pushUpdate(sid, {
            'sessionUpdate': 'state_update',
            'state': 'idle',
            'stopReason': 'end_turn',
          });
        } else {
          _reply(id, {'stopReason': 'end_turn'});
        }
      case 'session/set_config_option':
        _reply(id, {
          'configOptions':
              configOptionsAnswer ??
              [
                {
                  'type': 'boolean',
                  'id': 'reasoning',
                  'name': 'Reasoning',
                  'value': true,
                },
              ],
        });
      case 'session/close':
        final params = (message['params']! as Map).cast<String, Object?>();
        closedSessions.add(params['sessionId'] as String? ?? '');
        if (!holdClose) _reply(id, <String, Object?>{});
      case 'session/delete':
        if (failDelete) {
          _replyError(id, -32603, 'Delete failed');
        } else {
          _reply(id, <String, Object?>{});
        }
      default:
        _reply(id, <String, Object?>{});
    }
  }

  void completeNextPrompt({String stopReason = 'end_turn'}) {
    final id = _heldPromptIds.removeFirst();
    _reply(id, {'stopReason': stopReason});
  }

  /// Answers the oldest held ACP v2 prompt with an async insertion ack.
  String ackNextV2Prompt({String? messageId}) {
    final id = _heldPromptIds.removeFirst();
    final msgId = messageId ?? 'v2-msg-${++_v2MessageCounter}';
    _reply(id, {'messageId': msgId});
    return msgId;
  }

  /// Answers the oldest held ACP v2 prompt with an async insertion ack and
  /// emits a root `state_update` in the same transport chunk, before any
  /// microtask continuation can run between frames.
  String ackNextV2PromptAndPushV2State(
    String sessionId,
    String state, {
    String? messageId,
    String? stopReason,
  }) {
    final id = _heldPromptIds.removeFirst();
    final msgId = messageId ?? 'v2-msg-${++_v2MessageCounter}';
    _pushChunk([
      {
        'jsonrpc': '2.0',
        'id': id,
        'result': {'messageId': msgId},
      },
      {
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {
          'sessionId': sessionId,
          'update': {
            'sessionUpdate': 'state_update',
            'state': state,
            'stopReason': ?stopReason,
          },
        },
      },
    ]);
    return msgId;
  }

  /// Removes and returns the oldest held JSON-RPC prompt request ID.
  Object takeNextHeldPromptId() => _heldPromptIds.removeFirst();

  /// Emits multiple JSON-RPC frames in a single transport chunk.
  void pushRawChunk(List<Map<String, Object?>> messages) =>
      _pushChunk(messages);

  /// Answers the oldest held prompt with `-32800` (cancelled before insertion).
  void cancelNextHeldPrompt() {
    final id = _heldPromptIds.removeFirst();
    _replyError(id, -32800, 'Request cancelled');
  }

  /// Emits an ACP v2 root `state_update` notification.
  void pushV2State(
    String sessionId,
    String state, {
    String? stopReason,
    Map<String, Object?>? error,
  }) {
    pushUpdate(sessionId, {
      'sessionUpdate': 'state_update',
      'state': state,
      'stopReason': ?stopReason,
      'error': ?error,
    });
  }

  /// Answers the oldest held prompt with a JSON-RPC error.
  void failNextPrompt(String message) {
    final id = _heldPromptIds.removeFirst();
    _replyError(id, -32603, message);
  }

  int get heldPromptCount => _heldPromptIds.length;

  void pushUpdate(String sessionId, Map<String, Object?> update) {
    _push({
      'jsonrpc': '2.0',
      'method': 'session/update',
      'params': {'sessionId': sessionId, 'update': update},
    });
  }

  void pushNotification(String method, Map<String, Object?> params) {
    _push({'jsonrpc': '2.0', 'method': method, 'params': params});
  }

  /// Sends a permission request with an auto-allocated id and returns it.
  Object requestPermission(String sessionId, String toolCallId) {
    final id = 'srv-${++_serverRequestId}';
    _pushPermission(id, sessionId, toolCallId);
    return id;
  }

  void _pushPermission(String id, String sessionId, String toolCallId) {
    _push({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'session/request_permission',
      'params': {
        'sessionId': sessionId,
        'toolCall': {'toolCallId': toolCallId, 'title': 'Write file'},
        'options': [
          {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
          {'optionId': 'deny', 'name': 'Deny', 'kind': 'reject_once'},
        ],
      },
    });
  }

  /// Sends a server-to-client request with an auto-allocated id and returns
  /// that id. The client's eventual response lands in [permissionResponses].
  Object pushServerRequest(String method, Map<String, Object?> params) {
    final id = 'srv-${++_serverRequestId}';
    _push({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params});
    return id;
  }

  void _reply(Object? id, Object? result) =>
      _push({'jsonrpc': '2.0', 'id': id, 'result': result});

  void _replyError(Object? id, int code, String message, {Object? data}) =>
      _push({
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message, 'data': ?data},
      });

  void _push(Map<String, Object?> message) {
    if (closed) return;
    _incoming.add(utf8.encode('${jsonEncode(message)}\n'));
  }

  void _pushChunk(List<Map<String, Object?>> messages) {
    if (closed) return;
    final payload = messages.map((m) => '${jsonEncode(m)}\n').join();
    _incoming.add(utf8.encode(payload));
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    promptWriteGate?.complete();
    await _incoming.close();
  }
}

/// Records every telemetry call for assertions without needing Firebase.
class _RecordingTelemetrySink implements AcpTelemetrySink {
  final events = <String>[];

  @override
  void featureOpened() => events.add('featureOpened');

  @override
  void sessionOpened({
    required String providerCategory,
    required bool isReconnect,
  }) => events.add('sessionOpened:$providerCategory:$isReconnect');

  @override
  void sessionEnded({required String reason}) =>
      events.add('sessionEnded:$reason');

  @override
  void reconnectOutcome({required bool succeeded, String? failureCategory}) =>
      events.add('reconnectOutcome:$succeeded:${failureCategory ?? ''}');

  @override
  void attachmentSent({required String category, required int count}) =>
      events.add('attachmentSent:$category:$count');

  @override
  void permissionOutcome({required String outcome}) =>
      events.add('permissionOutcome:$outcome');

  @override
  void failure({required String category}) => events.add('failure:$category');
}

/// Minimal in-memory filesystem used to test capability-service wiring.
class _FakeCapabilityFileSystem implements AcpRemoteFileSystem {
  Future<void> Function()? beforeRead;
  final files = <String, Uint8List>{};
  final writes = <String, String>{};

  @override
  Future<String> canonicalizeExistingPath(String path) async => path;

  @override
  Future<String> canonicalizeWritePath(String path) async => path;

  @override
  Future<Uint8List> read(String path, {required int maxBytes}) async {
    await beforeRead?.call();
    final bytes = files[path];
    if (bytes == null) {
      throw const AcpClientCapabilityException('Missing file');
    }
    return bytes;
  }

  @override
  Future<void> write(String path, Uint8List bytes) async {
    writes[path] = utf8.decode(bytes);
  }
}

class _FakeCapabilityTerminalExecutor implements AcpTerminalExecutor {
  final processes = <_FakeCapabilityTerminalProcess>[];

  @override
  Future<AcpTerminalProcess> start(String command) async {
    final process = _FakeCapabilityTerminalProcess();
    processes.add(process);
    return process;
  }
}

class _FakeCapabilityTerminalProcess implements AcpTerminalProcess {
  final _exit = Completer<AcpTerminalExitStatus>();
  bool killed = false;

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  Future<AcpTerminalExitStatus> waitForExit() => _exit.future;

  @override
  Future<void> kill() async {
    killed = true;
    if (!_exit.isCompleted) {
      _exit.complete(const AcpTerminalExitStatus(signal: 'KILL'));
    }
  }
}

/// Fake connector that records bridge lifecycle calls and wires each bridge to
/// a controllable [_FakeAcpServer].
class _FakeConnector
    implements AcpBridgeConnector, AcpUnattachedBridgeStopConnector {
  _FakeConnector({this.serverFactory, this.capabilityBinding});

  /// Stands in for a transport that builds a load's history on a worker.
  AcpHistoryLoadStarter? beginHistoryLoad;

  _FakeAcpServer Function(int hostId, String bridgeId)? serverFactory;

  /// When set, returned for every [resolveCapabilityBinding] call, mirroring
  /// production wiring where the bridge attachment gets one same-host
  /// filesystem/terminal binding.
  final AcpHostCapabilityBinding? capabilityBinding;

  final List<String> startedBridges = <String>[];

  final startConnectionIds = <int?>[];

  /// The session each bridge start named, in order.
  final List<String?> startResumeSessionIds = <String?>[];

  /// The bridge that already runs a session a start names, as the host
  /// answers when another device's agent has it.
  String? Function(String sessionId)? bridgeRunningSession;
  List<String>? lastLaunchArgv;
  final List<String> stoppedBridges = <String>[];
  final Set<String> availableBridges = <String>{};
  final Map<String, _FakeAcpServer> servers = <String, _FakeAcpServer>{};
  List<MonkeyMuxAcpBridgeMetadata> remoteMetadata =
      const <MonkeyMuxAcpBridgeMetadata>[];
  final Map<String, StreamController<MonkeyMuxAcpTransportState>>
  transportStateControllers =
      <String, StreamController<MonkeyMuxAcpTransportState>>{};
  final Map<String, StreamController<MonkeyMuxAcpBridgeException>>
  transportErrorControllers =
      <String, StreamController<MonkeyMuxAcpBridgeException>>{};
  MonkeyMuxInstallConfirmation? lastListConfirmInstall;
  Future<void>? startGate;

  /// When set, `listBridges` waits for it.
  Future<void>? listGate;
  Exception? startError;
  Exception? stopError;
  int _bridgeCounter = 0;
  int bridgeStatusInFlightTurnCount = 0;
  bool skippedHistoricalReplay = false;

  /// Whether the bridge lets other devices attach beside this one.
  bool sharesAttach = false;

  /// Delivers what a bridge replays, once per connection that waits for it.
  Future<void> Function(_FakeAcpServer server)? waitForReplay;

  /// Whether the bridge says its replay held the whole conversation.
  bool deliveredWholeConversation = false;

  /// Whether the bridge says it has more than the end that it replayed.
  bool leftEarlierMessages = false;

  /// What the bridge answers about the conversation it keeps, if it does.
  Future<String> Function(AcpJsonMap request)? answerHistory;

  /// Whether the bridge says the agent has the session open.
  bool agentHasOpen = true;

  /// How large the bridge says the conversation it replayed was.
  int replayedBytes = 0;

  /// The same by session, for a bridge of several chats.
  Map<String, int>? replayedBytesOf;

  /// Runs as an attached client asks for the status, ahead of the answer.
  void Function()? onReadStatus;

  /// The turns each new connection's hello says are in flight.
  int? handshakeInFlightTurnCount;
  final Map<String, int> lastDeliveredSequences = <String, int>{};
  final Map<String, List<int>> connectionAcknowledgements =
      <String, List<int>>{};
  final List<bool> connectTakeOvers = <bool>[];

  /// Background-ingest switches per bridge, in order.
  final Map<String, List<bool>> backgroundIngest = <String, List<bool>>{};

  /// What each bridge was told this device has open, in order.
  final Map<String, List<Set<String>>> openSessions =
      <String, List<Set<String>>>{};

  /// How many requests the agent had been sent when the bridge was told.
  final Map<String, List<int>> openSessionsToldAfter = <String, List<int>>{};
  final Map<String, bool> isTransportConnectedByBridge = <String, bool>{};
  final List<({String bridgeId, bool resetAttempts})> reconnectNowCalls = [];
  bool reconnectNowResult = true;

  @override
  Future<MonkeyMuxAcpBridgeStartResult> startBridge({
    required int hostId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
    String? resumeSessionId,
    bool Function()? cancelled,
  }) async {
    if (startError case final error?) throw error;
    startConnectionIds.add(origin?.connectionId);
    startResumeSessionIds.add(resumeSessionId);
    if (resumeSessionId != null) {
      if (bridgeRunningSession?.call(resumeSessionId) case final running?) {
        return MonkeyMuxAcpBridgeStartResult(bridgeId: running, existing: true);
      }
    }
    final bridgeId = 'bridge-${++_bridgeCounter}';
    lastLaunchArgv = launchArgv;
    startedBridges.add(bridgeId);
    availableBridges.add(bridgeId);
    if (startGate != null) await startGate;
    return MonkeyMuxAcpBridgeStartResult(bridgeId: bridgeId);
  }

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listBridges(
    int hostId, {
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async {
    lastListConfirmInstall = confirmInstall;
    if (listGate != null) await listGate;
    if (remoteMetadata.isNotEmpty) {
      return remoteMetadata;
    }
    return [
      for (final bridgeId in availableBridges)
        MonkeyMuxAcpBridgeMetadata(
          id: bridgeId,
          provider: 'Copilot CLI',
          commandHash: 'hash',
          state: MonkeyMuxAcpProviderState.running,
          clientCount: 0,
          pendingRequestCount: 0,
          inFlightTurnCount: bridgeStatusInFlightTurnCount,
          lastActivity: DateTime.now(),
          startedAt: DateTime.now(),
          nextSequence: 1,
        ),
    ];
  }

  @override
  Future<String> resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  }) async {
    if (cwd == '~') {
      return '/home/test';
    }
    if (cwd.startsWith('~/')) {
      return '/home/test/${cwd.substring(2)}';
    }
    return cwd.startsWith('/') ? cwd : '/home/test/$cwd';
  }

  @override
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(
    int hostId,
    String bridgeId,
  ) async => MonkeyMuxAcpBridgeMetadata(
    id: bridgeId,
    provider: 'Copilot CLI',
    commandHash: 'hash',
    state: MonkeyMuxAcpProviderState.running,
    clientCount: 0,
    pendingRequestCount: 0,
    inFlightTurnCount: bridgeStatusInFlightTurnCount,
    lastActivity: DateTime.now(),
    startedAt: DateTime.now(),
    nextSequence: 1,
  );

  @override
  Future<void> stopBridge(
    int hostId,
    String bridgeId, {
    bool waitForExit = false,
    bool Function()? cancelled,
  }) async {
    stoppedBridges.add(bridgeId);
    if (stopError case final error?) throw error;
    await stopGate;
    availableBridges.remove(bridgeId);
  }

  /// Whether another device is attached to every bridge.
  bool attachedElsewhere = false;

  /// Bridges asked to stop if no client is attached.
  final List<String> askedToStopIfUnattached = <String>[];

  @override
  Future<bool> stopBridgeIfUnattached(int hostId, String bridgeId) async {
    askedToStopIfUnattached.add(bridgeId);
    if (attachedElsewhere) return false;
    await stopBridge(hostId, bridgeId);
    return true;
  }

  /// Holds each bridge stop until it completes.
  Future<void>? stopGate;

  AcpInputDelivery Function(String sessionId, Object requestId)?
  promptDeliveryByRequestId;

  StreamController<MonkeyMuxAcpTransportState> statesFor(String bridgeId) =>
      transportStateControllers[bridgeId]!;

  StreamController<MonkeyMuxAcpBridgeException> errorsFor(String bridgeId) =>
      transportErrorControllers[bridgeId]!;

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) {
    connectTakeOvers.add(takeOver);
    connectionAcknowledgements
        .putIfAbsent(bridgeId, () => <int>[])
        .add(lastAcknowledgedSequence);
    final server = serverFactory?.call(hostId, bridgeId) ?? _FakeAcpServer();
    servers[bridgeId] = server;
    final states = StreamController<MonkeyMuxAcpTransportState>.broadcast();
    final errors = StreamController<MonkeyMuxAcpBridgeException>.broadcast();
    transportStateControllers[bridgeId] = states;
    transportErrorControllers[bridgeId] = errors;
    final connection = AcpJsonRpcConnection(transport: server);
    final client = AcpClient(connection);
    Future<void>? replay;
    final handshakeInFlight = handshakeInFlightTurnCount;
    return AcpBridgeSession(
      client: client,
      readStatus: () {
        onReadStatus?.call();
        return bridgeStatus(hostId, bridgeId);
      },
      deliveredWholeConversation: (_) => deliveredWholeConversation,
      leftEarlierMessages: (_) => leftEarlierMessages,
      pagesHistory: () => answerHistory != null,
      requestHistory: (request) => answerHistory!(request),
      agentHasOpen: (_) => agentHasOpen,
      replayedBytes: (sessionId) => switch (replayedBytesOf) {
        final sizes? => sizes[sessionId] ?? 0,
        null => replayedBytes,
      },
      handshakeMetadata: () => handshakeInFlight == null
          ? null
          : MonkeyMuxAcpBridgeMetadata(
              id: bridgeId,
              provider: 'Copilot CLI',
              commandHash: 'hash',
              state: MonkeyMuxAcpProviderState.running,
              clientCount: 1,
              pendingRequestCount: 0,
              inFlightTurnCount: handshakeInFlight,
              lastActivity: DateTime.now(),
              startedAt: DateTime.now(),
              nextSequence: 1,
            ),
      transportStates: states.stream,
      transportErrors: errors.stream,
      skippedHistoricalReplay: () => skippedHistoricalReplay,
      sharesAttach: () => sharesAttach,
      lastDeliveredSequence: () => lastDeliveredSequences[bridgeId] ?? 0,
      promptDeliveryByRequestId: promptDeliveryByRequestId,
      isTransportConnected: () =>
          isTransportConnectedByBridge[bridgeId] ?? false,
      reconnectNow: ({bool resetAttempts = false}) {
        reconnectNowCalls.add((
          bridgeId: bridgeId,
          resetAttempts: resetAttempts,
        ));
        return reconnectNowResult;
      },
      waitForReplay: () async {
        try {
          await (replay ??= waitForReplay?.call(server));
        } on TimeoutException {
          replay = null;
          rethrow;
        }
      },
      setBackgroundIngest: ({required background}) => backgroundIngest
          .putIfAbsent(bridgeId, () => <bool>[])
          .add(background),
      setOpenSessions: (sessions) {
        openSessions.putIfAbsent(bridgeId, () => <Set<String>>[]).add(sessions);
        openSessionsToldAfter
            .putIfAbsent(bridgeId, () => <int>[])
            .add(server.methods.length);
      },
      beginHistoryLoad: beginHistoryLoad,
      onClose: () async {
        await client.close();
        await states.close();
        await errors.close();
      },
    );
  }

  @override
  Future<AcpHostCapabilityBinding?> resolveCapabilityBinding(
    int hostId,
  ) async => capabilityBinding;
}

/// Registers tests from acp_session_manager_test.dart.
void registerDomainServicesAcpSessionManagerTests() {
  group('acp_session_manager', () {
    late AppDatabase database;
    late SettingsService settings;
    late AcpRecentSessionsService recentSessions;
    late _FakeConnector connector;
    late AcpSessionManager manager;
    var isPro = false;

    late String activeWorkspace;
    AcpWindowOrigin windowOrigin(int id) => (
      connectionId: id,
      backend: RemoteMuxBackend.monkeyMux,
      workspace: activeWorkspace,
      projectIdentity: 'work-id',
    );

    AcpSessionManager buildManager({int? owner}) => AcpSessionManager(
      connector: connector,
      windowOrigin: windowOrigin,
      ownsWindow: (origin, key) =>
          origin.connectionId == owner &&
          connector.availableBridges.contains(key.bridgeId),
      recentSessions: recentSessions,
      isProUnlocked: () => isPro,
      diagnostics: const NoopDiagnosticsLogger(),
      detachedTurnPollInterval: const Duration(milliseconds: 10),
    );

    AcpSessionManager buildManagerWith(
      _FakeConnector custom, {
      AcpTelemetrySink telemetry = const NoopAcpTelemetrySink(),
      Duration abandonedLoadQuietLimit = const Duration(seconds: 15),
      Duration catchUpStep = const Duration(seconds: 2),
      Duration streamCoalesceInterval = const Duration(milliseconds: 16),
    }) {
      final built = AcpSessionManager(
        connector: custom,
        windowOrigin: windowOrigin,
        streamCoalesceInterval: streamCoalesceInterval,
        abandonedLoadQuietLimit: abandonedLoadQuietLimit,
        catchUpStep: catchUpStep,
        recentSessions: recentSessions,
        isProUnlocked: () => isPro,
        diagnostics: const NoopDiagnosticsLogger(),
        telemetry: telemetry,
        detachedTurnPollInterval: const Duration(milliseconds: 10),
      );
      addTearDown(built.dispose);
      return built;
    }

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      settings = SettingsService(database);
      recentSessions = AcpRecentSessionsService(settings);
      connector = _FakeConnector();
      activeWorkspace = 'work';
      isPro = false;
      manager = buildManager();
    });

    tearDown(() async {
      await manager.dispose();
      await database.close();
    });

    Future<AcpSessionKey> startCopilot({int hostId = 1}) async {
      final result = await manager.startNewSession(
        hostId: hostId,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/repo',
      );
      expect(result, isA<AcpSessionLaunchStarted>());
      return (result as AcpSessionLaunchStarted).key;
    }

    test(
      'project launches keep the connection for new and resumed chats',
      () async {
        isPro = true;
        await manager.startNewSession(
          hostId: 1,
          connectionId: 22,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
          providerLabelOverride: 'Work',
        );
        await manager.resumeProviderSession(
          hostId: 1,
          connectionId: 33,
          providerId: AcpBuiltinProviderIds.copilotCli,
          acpSessionId: 'existing',
          cwd: '/repo',
        );
        expect(connector.startConnectionIds, [22, 33]);
      },
    );

    for (final mux in [true, false]) {
      for (final expired in [true, false]) {
        test(
          'reopening a project updates a detached chat (mux=$mux, expired=$expired)',
          () async {
            await manager.dispose();
            var removed = false;
            manager = AcpSessionManager(
              connector: connector,
              windowOrigin: (id) => id == 11 && removed
                  ? null
                  : (
                      connectionId: id,
                      backend: mux ? RemoteMuxBackend.monkeyMux : null,
                      workspace: mux ? 'work' : null,
                      projectIdentity: 'work-id',
                    ),
              ownsWindow: (_, _) => false,
              recentSessions: recentSessions,
              isProUnlocked: () => true,
              diagnostics: const NoopDiagnosticsLogger(),
            );
            final started = await manager.startNewSession(
              hostId: 1,
              connectionId: 11,
              providerId: AcpBuiltinProviderIds.copilotCli,
              cwd: '/repo',
            );
            final key = (started as AcpSessionLaunchStarted).key;
            await manager.detachSession(key);
            removed = true;
            if (expired) connector.availableBridges.clear();
            final result = await manager.reconnectSession(
              hostId: key.hostId,
              connectionId: 22,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              cwd: '/repo',
            );
            if (mux && !expired) {
              // Even a matching project cannot claim another running bridge
              // without its confirmed native window.
              expect(result, isA<AcpSessionLaunchFailed>());
              expect(connector.stoppedBridges, isEmpty);
              return;
            }
            expect(result, isA<AcpSessionLaunchStarted>());
            if (!expired) {
              expect(
                await manager.restartAfterSignIn(key),
                isA<AcpSessionLaunchStarted>(),
              );
            }
            expect(connector.startConnectionIds, [11, 22]);
          },
        );
      }
    }

    test('ordinary MonkeyMux reconnect accepts a detached chat without a native window', () async {
      await manager.dispose();
      manager = AcpSessionManager(
        connector: connector,
        windowOrigin: (id) => (
          connectionId: id,
          backend: RemoteMuxBackend.monkeyMux,
          workspace: 'ordinary',
          projectIdentity: null,
        ),
        ownsWindow: (_, _) => false,
        recentSessions: recentSessions,
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
      );
      final key = await startCopilot();
      await manager.detachSession(key);
      final result = await manager.reconnectSession(
        hostId: key.hostId,
        connectionId: 22,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/repo',
      );
      expect(result, isA<AcpSessionLaunchStarted>());
      expect(
        await manager.restartAfterSignIn(key),
        isA<AcpSessionLaunchStarted>(),
      );
      expect(connector.startConnectionIds, [null, 22]);
    });

    for (final tracked in [false, true]) {
      test(
        'project window reconnect binds its live connection (tracked=$tracked)',
        () async {
          await manager.dispose();
          manager = buildManager(owner: 22);
          final started = await manager.startNewSession(
            hostId: 1,
            connectionId: 11,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          await manager.detachSession(key);
          if (!tracked) {
            await manager.dispose();
            manager = buildManager(owner: 22);
          }
          final reconnected = await manager.reconnectSession(
            hostId: key.hostId,
            connectionId: 22,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          expect(reconnected, isA<AcpSessionLaunchStarted>());
          // A different project's terminal cannot take ownership of a chat.
          manager.bindWindowConnection(key, 33);
          final restarted = await manager.restartAfterSignIn(key);
          expect(restarted, isA<AcpSessionLaunchStarted>());
          expect(connector.startConnectionIds, [11, 22]);
        },
      );
    }

    test(
      'project window reconnect rebinds a live chat only to its owner',
      () async {
        await manager.dispose();
        manager = buildManager(owner: 22);
        final session = await manager.startNewSession(
          hostId: 1,
          connectionId: 11,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (session as AcpSessionLaunchStarted).key;
        manager
          ..bindWindowConnection(key, 22)
          ..bindWindowConnection(key, 33);
        await manager.restartAfterSignIn(key);
        expect(connector.startConnectionIds, [11, 22]);
      },
    );

    test(
      'restarts the agent on a fresh bridge after a terminal sign-in',
      () async {
        final key = await startCopilot();
        await manager.prompt(key, const [AcpTextContent('hello')]);
        final restarted = await manager.restartAfterSignIn(key);

        expect(restarted, isA<AcpSessionLaunchStarted>());
        final next = (restarted as AcpSessionLaunchStarted).key;
        // Same conversation, new agent process: the old bridge stops and the
        // fresh one loads the session instead of creating another.
        expect(next.acpSessionId, key.acpSessionId);
        expect(next.bridgeId, isNot(key.bridgeId));
        expect(connector.stoppedBridges, [key.bridgeId]);
        expect(connector.startedBridges, hasLength(2));
        final server = connector.servers[next.bridgeId]!;
        expect(server.methods, contains('initialize'));
        expect(server.methods, contains('session/load'));
        expect(server.methods, isNot(contains('session/new')));
        expect(manager.state.byKeyValue(key.value), isNull);
        expect(manager.state.byKeyValue(next.value)!.isLive, isTrue);
        expect(manager.state.selectedKey, next.value);
      },
    );

    test('starts a fresh session on restart after sign-in when no messages were sent', () async {
      final key = await startCopilot();
      final stops = <AcpSessionKey>[];
      addTearDown(manager.sessionStops.listen(stops.add).cancel);
      final restarted = await manager.restartAfterSignIn(key);
      expect(stops, isEmpty);

      expect(restarted, isA<AcpSessionLaunchStarted>());
      final next = (restarted as AcpSessionLaunchStarted).key;
      expect(next.bridgeId, isNot(key.bridgeId));
      expect(connector.stoppedBridges, [key.bridgeId]);
      expect(connector.startedBridges, hasLength(2));
      final server = connector.servers[next.bridgeId]!;
      expect(server.methods, contains('initialize'));
      expect(server.methods, contains('session/new'));
      expect(server.methods, isNot(contains('session/load')));
      expect(manager.state.byKeyValue(key.value), isNull);
      expect(manager.state.byKeyValue(next.value)!.isLive, isTrue);
      expect(manager.state.selectedKey, next.value);
    });

    test(
      'stops a bridge for sign-in only when no live session uses it',
      () async {
        final key = await startCopilot();
        await manager.stopUnusedBridge(key);
        expect(connector.stoppedBridges, isEmpty);

        await manager.detachSession(key);
        await manager.stopUnusedBridge(key);
        expect(connector.stoppedBridges, [key.bridgeId]);
      },
    );

    group('a new session published while the agent sets it up', () {
      // Holds each bridge's session/new answer, by bridge id.
      late Map<String, Completer<void>> newSessionGates;
      late _FakeConnector gatedConnector;
      late AcpSessionManager gatedManager;
      late List<AcpSessionKey> published;

      void build({bool failNewSession = false}) {
        newSessionGates = <String, Completer<void>>{};
        gatedConnector = _FakeConnector(
          serverFactory: (_, bridgeId) => _FakeAcpServer(
            newResponseGate:
                (newSessionGates[bridgeId] = Completer<void>()).future,
            failNewSession: failNewSession,
          ),
        );
        gatedManager = buildManagerWith(gatedConnector);
        published = <AcpSessionKey>[];
      }

      void answerNewSession(AcpSessionKey key) =>
          newSessionGates[key.bridgeId]!.complete();

      Future<Future<AcpSessionLaunchResult>> launchUntilPublished() async {
        final before = published.length;
        final launching = gatedManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
          onSessionPublished: published.add,
        );
        for (var turn = 0; turn < 100 && published.length == before; turn++) {
          await _pump();
        }
        return launching;
      }

      Future<void> waitFor(bool Function() condition) async {
        for (var turn = 0; turn < 100 && !condition(); turn++) {
          await _pump();
        }
      }

      test('is tracked under a key without an id as soon as the bridge '
          'exists, and queues a prompt until session/new answers', () async {
        build();
        final launching = await launchUntilPublished();

        final provisional = published.single;
        expect(provisional.acpSessionId, isEmpty);
        expect(provisional.bridgeId, gatedConnector.startedBridges.single);
        final setup = gatedManager.state.byKeyValue(provisional.value)!;
        expect(setup.queuesPromptsDuringSetup, isTrue);
        expect(setup.isLive, isTrue);
        expect(gatedManager.state.selectedKey, provisional.value);

        final prompt = gatedManager.prompt(provisional, const [
          AcpTextContent('start on this'),
        ]);
        await _pump();
        final server = gatedConnector.servers[provisional.bridgeId]!;
        expect(server.methods, isNot(contains('session/prompt')));
        expect(
          gatedManager.state
              .byKeyValue(provisional.value)!
              .timeline
              .queuedPrompts,
          hasLength(1),
        );

        answerNewSession(provisional);
        final result = await launching;
        expect(result, isA<AcpSessionLaunchStarted>());
        final key = (result as AcpSessionLaunchStarted).key;
        expect(key.bridgeId, provisional.bridgeId);
        expect(key.acpSessionId, isNotEmpty);

        expect((await prompt).stopReason, AcpStopReason.endTurn);
        expect(server.promptSessionIds, [key.acpSessionId]);
        final ready = gatedManager.state.byKeyValue(key.value)!;
        expect(ready.status, AcpConnectionStatus.ready);
        expect(ready.queuesPromptsDuringSetup, isFalse);
        expect(gatedManager.state.byKeyValue(provisional.value), isNull);
        expect(gatedManager.state.selectedKey, key.value);
      });

      test('keeps the setup key reaching the named session', () async {
        build();
        final launching = await launchUntilPublished();
        final provisional = published.single;
        answerNewSession(provisional);
        final key = ((await launching) as AcpSessionLaunchStarted).key;

        // A composer still holding the setup key for a moment sends to the
        // same session.
        await gatedManager.prompt(provisional, const [AcpTextContent('late')]);
        final server = gatedConnector.servers[key.bridgeId]!;
        expect(server.promptSessionIds, [key.acpSessionId]);

        await gatedManager.stopSession(provisional);
        expect(gatedManager.state.byKeyValue(key.value), isNull);
        expect(gatedConnector.stoppedBridges, [key.bridgeId]);
      });

      test('a setup that fails leaves its bridge running when another '
          'device has joined it', () async {
        build(failNewSession: true);
        // A start on another device was answered with the bridge this one
        // started, and that device is attached to it.
        gatedConnector.attachedElsewhere = true;
        final launching = await launchUntilPublished();
        final provisional = published.single;
        answerNewSession(provisional);
        expect(await launching, isA<AcpSessionLaunchFailed>());
        // Only the host knows who is attached, so it is asked.
        expect(gatedConnector.askedToStopIfUnattached, [provisional.bridgeId]);
        expect(gatedConnector.stoppedBridges, isEmpty);
        expect(gatedManager.state.sessions, isEmpty);

        // With nobody else attached the bridge is stopped, as before.
        gatedConnector.attachedElsewhere = false;
        final again = await launchUntilPublished();
        answerNewSession(published.last);
        expect(await again, isA<AcpSessionLaunchFailed>());
        expect(gatedConnector.stoppedBridges, [published.last.bridgeId]);
      });

      test('hands a queued prompt back to the chat when setup fails, and '
          'retries without sending it', () async {
        var servers = 0;
        newSessionGates = <String, Completer<void>>{};
        gatedConnector = _FakeConnector(
          serverFactory: (_, bridgeId) => _FakeAcpServer(
            newResponseGate:
                (newSessionGates[bridgeId] = Completer<void>()).future,
            failNewSession: servers++ == 0,
          ),
        );
        gatedManager = buildManagerWith(gatedConnector);
        published = <AcpSessionKey>[];
        final launching = await launchUntilPublished();
        final provisional = published.single;
        final returned = expectLater(
          gatedManager.prompt(provisional, const [
            AcpTextContent('send me again'),
          ]),
          throwsA(isA<AcpPromptReturnedException>()),
        );

        answerNewSession(provisional);
        expect(await launching, isA<AcpSessionLaunchFailed>());
        await returned;
        expect(gatedManager.state.sessions, isEmpty);
        expect(gatedConnector.stoppedBridges, [provisional.bridgeId]);
        expect(
          gatedConnector.servers[provisional.bridgeId]!.methods,
          isNot(contains('session/prompt')),
        );
        expect(gatedManager.setupFailure(provisional)!.returnedPromptCount, 1);
        final handedBack = gatedManager.takeReturnedPrompts(provisional);
        expect(
          (handedBack.single.single as AcpTextContent).text,
          'send me again',
        );
        expect(gatedManager.takeReturnedPrompts(provisional), isEmpty);

        final retrying = gatedManager.retrySetup(
          provisional,
          onSessionPublished: published.add,
        );
        await waitFor(() => published.length == 2);
        answerNewSession(published.last);
        final key = ((await retrying) as AcpSessionLaunchStarted).key;
        await _pump();
        // The user sends it again from the composer; nothing is replayed.
        expect(gatedConnector.servers[key.bridgeId]!.promptSessionIds, isEmpty);
        expect(gatedManager.setupFailure(provisional), isNull);
      });

      test('a returned prompt its composer claims is not handed back '
          'again', () async {
        build(failNewSession: true);
        final launching = await launchUntilPublished();
        final provisional = published.single;
        final claimed = gatedManager
            .prompt(provisional, const [AcpTextContent('mine')])
            .then<bool>(
              (_) => false,
              onError: (Object error) =>
                  error is AcpPromptReturnedException && error.claim(),
            );

        answerNewSession(provisional);
        expect(await launching, isA<AcpSessionLaunchFailed>());
        expect(await claimed, isTrue);
        expect(gatedManager.takeReturnedPrompts(provisional), isEmpty);
      });

      test('does not remember the setup key as the last selection', () async {
        build();
        final launching = await launchUntilPublished();
        await gatedManager.selectSession(published.single);
        expect(await recentSessions.getLastSelected(), isNull);
        answerNewSession(published.single);
        await launching;
      });

      test('lets a second launch start while the first is set up, and keeps '
          'the second selected', () async {
        isPro = true; // Two live sessions need more than the free limit.
        build();
        final first = await launchUntilPublished();
        final second = await launchUntilPublished();
        expect(published, hasLength(2));
        expect(gatedConnector.startedBridges, hasLength(2));
        expect(gatedManager.state.selectedKey, published.last.value);

        answerNewSession(published.first);
        final firstKey = ((await first) as AcpSessionLaunchStarted).key;
        // The second session, opened after it, stays the selected one.
        expect(gatedManager.state.selectedKey, published.last.value);

        answerNewSession(published.last);
        final secondKey = ((await second) as AcpSessionLaunchStarted).key;
        expect(gatedManager.state.selectedKey, secondKey.value);
        expect(
          gatedManager.state.byKeyValue(firstKey.value)!.status,
          AcpConnectionStatus.ready,
        );
      });

      test('a stop during setup waits for it and stops the named '
          'session', () async {
        build();
        final launching = await launchUntilPublished();
        final provisional = published.single;
        var stopped = false;
        final stopping = gatedManager
            .stopSession(provisional)
            .then((_) => stopped = true);
        await _pump();
        expect(stopped, isFalse);
        expect(gatedConnector.stoppedBridges, isEmpty);

        answerNewSession(provisional);
        final key = ((await launching) as AcpSessionLaunchStarted).key;
        await stopping;
        expect(gatedManager.state.byKeyValue(key.value), isNull);
        expect(gatedConnector.stoppedBridges, [key.bridgeId]);
      });

      test('a detach during setup detaches the named session', () async {
        build();
        final launching = await launchUntilPublished();
        final provisional = published.single;
        final detaching = gatedManager.detachSession(provisional);

        answerNewSession(provisional);
        final key = ((await launching) as AcpSessionLaunchStarted).key;
        await detaching;
        expect(
          gatedManager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.detached,
        );
        expect(gatedConnector.stoppedBridges, isEmpty);
      });

      test('a prompt queued before a stop asked for during setup is never '
          'sent, and comes back', () async {
        build();
        final launching = await launchUntilPublished();
        final provisional = published.single;
        final notSent = expectLater(
          gatedManager.prompt(provisional, const [AcpTextContent('not now')]),
          throwsA(isA<AcpPromptNotSentException>()),
        );
        await _pump();
        final stopping = gatedManager.stopSession(provisional);

        answerNewSession(provisional);
        final key = ((await launching) as AcpSessionLaunchStarted).key;
        await stopping;
        await notSent;
        expect(gatedConnector.servers[key.bridgeId]!.promptSessionIds, isEmpty);
        expect(gatedConnector.stoppedBridges, [key.bridgeId]);
      });

      test('a prompt queued before a detach asked for during setup waits for '
          'the session to be opened again', () async {
        build();
        final launching = await launchUntilPublished();
        final provisional = published.single;
        var settled = false;
        final prompt = gatedManager
            .prompt(provisional, const [AcpTextContent('later')])
            .whenComplete(() => settled = true);
        await _pump();
        final detaching = gatedManager.detachSession(provisional);

        answerNewSession(provisional);
        final key = ((await launching) as AcpSessionLaunchStarted).key;
        await detaching;
        await _pump();
        final server = gatedConnector.servers[key.bridgeId]!;
        expect(server.promptSessionIds, isEmpty);
        expect(settled, isFalse);
        expect(
          gatedManager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.detached,
        );

        final reopened = await gatedManager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        expect(reopened, isA<AcpSessionLaunchStarted>());
        expect((await prompt).stopReason, AcpStopReason.endTurn);
        // Sent once, by the reattached connection.
        expect(server.promptSessionIds, isEmpty);
        expect(gatedConnector.servers[key.bridgeId]!.promptSessionIds, [
          key.acpSessionId,
        ]);
      });

      test('keeps a session the user chose again during setup '
          'selected', () async {
        isPro = true; // Two live sessions need more than the free limit.
        build();
        final first = await launchUntilPublished();
        answerNewSession(published.first);
        final firstKey = ((await first) as AcpSessionLaunchStarted).key;

        final second = await launchUntilPublished();
        expect(gatedManager.state.selectedKey, published.last.value);
        await gatedManager.selectSession(firstKey);

        answerNewSession(published.last);
        final secondKey = ((await second) as AcpSessionLaunchStarted).key;
        expect(gatedManager.state.selectedKey, firstKey.value);
        expect(
          gatedManager.state.byKeyValue(secondKey.value)!.status,
          AcpConnectionStatus.ready,
        );
      });

      test('reports the setup key moving to the named session', () async {
        build();
        final rekeys = <AcpSessionRekey>[];
        final subscription = gatedManager.sessionRekeys.listen(rekeys.add);
        addTearDown(subscription.cancel);
        final launching = await launchUntilPublished();
        answerNewSession(published.single);
        final key = ((await launching) as AcpSessionLaunchStarted).key;
        await _pump();

        expect(rekeys, [(from: published.single, to: key)]);
      });

      test('a setup ended by closing its window is not a failure, unless the '
          'window stays open', () async {
        build(failNewSession: true);
        final launching = await launchUntilPublished();
        final closed = published.single;
        final notSent = expectLater(
          gatedManager.prompt(closed, const [AcpTextContent('never mind')]),
          throwsA(isA<AcpPromptNotSentException>()),
        );
        gatedManager.closingMuxWindow(
          hostId: closed.hostId,
          bridgeId: closed.bridgeId,
        );
        answerNewSession(closed);
        expect(await launching, isA<AcpSessionLaunchFailed>());
        await notSent;
        expect(gatedManager.setupFailure(closed), isNull);
        expect(gatedManager.takeReturnedPrompts(closed), isEmpty);

        final relaunching = await launchUntilPublished();
        final kept = published.last;
        final keepOpen = gatedManager.closingMuxWindow(
          hostId: kept.hostId,
          bridgeId: kept.bridgeId,
        );
        keepOpen();
        answerNewSession(kept);
        expect(await relaunching, isA<AcpSessionLaunchFailed>());
        expect(gatedManager.setupFailure(kept), isNotNull);
      });

      test('closing a window whose agent never answers ends its setup '
          'without waiting for it', () async {
        build();
        final launching = await launchUntilPublished();
        final closed = published.single;
        final notSent = expectLater(
          gatedManager.prompt(closed, const [AcpTextContent('never mind')]),
          throwsA(isA<AcpPromptNotSentException>()),
        );
        await _pump();

        // session/new is never answered.
        await gatedManager
            .releaseSessionsForClosingMuxWindow(
              hostId: closed.hostId,
              bridgeId: closed.bridgeId,
            )
            .timeout(const Duration(seconds: 5));
        expect(await launching, isA<AcpSessionLaunchFailed>());
        await notSent;
        expect(gatedManager.state.sessions, isEmpty);
        expect(gatedManager.setupFailure(closed), isNull);
        expect(gatedManager.takeReturnedPrompts(closed), isEmpty);

        // The bridge id is free for whatever starts next on this host.
        final relaunching = await launchUntilPublished();
        answerNewSession(published.last);
        expect(await relaunching, isA<AcpSessionLaunchStarted>());
      });

      test('nothing queued is sent once its window is closing, even when '
          'setup finishes first, unless the window stays open', () async {
        build();
        final launching = await launchUntilPublished();
        final closing = published.single;
        final notSent = expectLater(
          gatedManager.prompt(closing, const [AcpTextContent('never mind')]),
          throwsA(isA<AcpPromptNotSentException>()),
        );
        await _pump();
        gatedManager.closingMuxWindow(
          hostId: closing.hostId,
          bridgeId: closing.bridgeId,
        );
        answerNewSession(closing);
        final key = ((await launching) as AcpSessionLaunchStarted).key;
        await _pump();
        final server = gatedConnector.servers[key.bridgeId]!;
        expect(server.promptSessionIds, isEmpty);

        await gatedManager.releaseSessionsForClosingMuxWindow(
          hostId: key.hostId,
          bridgeId: key.bridgeId,
        );
        await notSent;
        expect(server.promptSessionIds, isEmpty);

        final relaunching = await launchUntilPublished();
        final kept = published.last;
        final sent = gatedManager.prompt(kept, const [
          AcpTextContent('go ahead'),
        ]);
        await _pump();
        gatedManager.closingMuxWindow(
          hostId: kept.hostId,
          bridgeId: kept.bridgeId,
        )();
        answerNewSession(kept);
        final keptKey = ((await relaunching) as AcpSessionLaunchStarted).key;
        expect((await sent).stopReason, AcpStopReason.endTurn);
        expect(gatedConnector.servers[keptKey.bridgeId]!.promptSessionIds, [
          keptKey.acpSessionId,
        ]);
      });

      test('a retry with no chat open carries what was handed back to the '
          'new start', () async {
        var servers = 0;
        newSessionGates = <String, Completer<void>>{};
        gatedConnector = _FakeConnector(
          serverFactory: (_, bridgeId) => _FakeAcpServer(
            newResponseGate:
                (newSessionGates[bridgeId] = Completer<void>()).future,
            failNewSession: servers++ == 0,
          ),
        );
        gatedManager = buildManagerWith(gatedConnector);
        published = <AcpSessionKey>[];
        final rekeys = <AcpSessionRekey>[];
        final subscription = gatedManager.sessionRekeys.listen(rekeys.add);
        addTearDown(subscription.cancel);
        final launching = await launchUntilPublished();
        final failed = published.single;
        final returned = expectLater(
          gatedManager.prompt(failed, const [AcpTextContent('send me again')]),
          throwsA(isA<AcpPromptReturnedException>()),
        );
        answerNewSession(failed);
        expect(await launching, isA<AcpSessionLaunchFailed>());
        await returned;

        // The chat closed before Retry, so nothing follows the new start
        // but the manager.
        final retrying = gatedManager.retrySetup(failed);
        await waitFor(() => rekeys.isNotEmpty);
        final restarted = rekeys.single.to;
        expect(rekeys.single.from, failed);
        expect(restarted.bridgeId, isNot(failed.bridgeId));
        answerNewSession(restarted);
        final key = ((await retrying) as AcpSessionLaunchStarted).key;
        await _pump();

        expect(rekeys, [
          (from: failed, to: restarted),
          (from: restarted, to: key),
        ]);
        expect(gatedManager.takeReturnedPrompts(failed), isEmpty);
        expect(gatedManager.takeReturnedPrompts(restarted), isEmpty);
        expect(
          (gatedManager.takeReturnedPrompts(key).single.single
                  as AcpTextContent)
              .text,
          'send me again',
        );
      });

      test('a transport recovery during setup keeps a queued prompt waiting '
          'for session/new', () async {
        build();
        final launching = await launchUntilPublished();
        final provisional = published.single;
        final prompt = gatedManager.prompt(provisional, const [
          AcpTextContent('wait for it'),
        ]);
        await _pump();
        MonkeyMuxAcpTransportState transport(
          MonkeyMuxAcpTransportStatus status,
        ) => MonkeyMuxAcpTransportState(
          status: status,
          bridgeId: provisional.bridgeId,
          lastDeliveredSequence: 0,
        );
        gatedConnector.statesFor(provisional.bridgeId)
          ..add(transport(MonkeyMuxAcpTransportStatus.reconnecting))
          ..add(transport(MonkeyMuxAcpTransportStatus.connected));
        await _pump();

        final server = gatedConnector.servers[provisional.bridgeId]!;
        expect(server.methods, isNot(contains('session/prompt')));
        expect(
          gatedManager.state.byKeyValue(provisional.value)!.status,
          AcpConnectionStatus.initializing,
        );

        answerNewSession(provisional);
        final key = ((await launching) as AcpSessionLaunchStarted).key;
        await prompt;
        expect(server.promptSessionIds, [key.acpSessionId]);
      });

      test('a fork asked for during setup waits and forks the named '
          'session', () async {
        isPro = true; // The fork is a second live session.
        build();
        final launching = await launchUntilPublished();
        final provisional = published.single;
        final forking = gatedManager.forkSession(provisional);

        answerNewSession(provisional);
        final key = ((await launching) as AcpSessionLaunchStarted).key;
        final fork = await forking;
        expect(fork, isA<AcpSessionLaunchStarted>());
        expect((fork as AcpSessionLaunchStarted).key.bridgeId, key.bridgeId);
        expect(fork.key.acpSessionId, isNot(key.acpSessionId));
      });

      test('a failed setup is kept for its chat and can start again', () async {
        var servers = 0;
        final flaky = _FakeConnector(
          serverFactory: (_, _) =>
              _FakeAcpServer(failNewSession: servers++ == 0),
        );
        final target = buildManagerWith(flaky);
        final keys = <AcpSessionKey>[];
        final failed = await target.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
          onSessionPublished: keys.add,
        );
        expect(failed, isA<AcpSessionLaunchFailed>());
        final setupKey = keys.single;
        final failure = target.setupFailure(setupKey)!;
        expect(failure.providerLabel, isNotEmpty);
        expect(failure.error.message, isNotEmpty);
        expect(target.state.sessions, isEmpty);

        final retried = await target.retrySetup(
          setupKey,
          onSessionPublished: keys.add,
        );
        expect(retried, isA<AcpSessionLaunchStarted>());
        expect(target.setupFailure(setupKey), isNull);
        expect(keys, hasLength(2));
        expect(keys.last.bridgeId, isNot(setupKey.bridgeId));
        expect(flaky.startedBridges, hasLength(2));
        final key = (retried as AcpSessionLaunchStarted).key;
        expect(
          target.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.ready,
        );
        // A second tap after it started again finds nothing to retry.
        expect(
          await target.retrySetup(setupKey),
          isA<AcpSessionLaunchFailed>(),
        );
      });

      group('no slow session work holds up another window', () {
        Future<AcpSessionKey> started(AcpSessionManager target) async =>
            ((await target.startNewSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.copilotCli,
              cwd: '/repo',
            )) as AcpSessionLaunchStarted).key;

        test('a stored session loading on a new bridge', () async {
          isPro = true;
          final loadGate = Completer<void>();
          final slow = _FakeConnector(
            serverFactory: (_, _) =>
                _FakeAcpServer(loadResponseGate: loadGate.future),
          );
          final target = buildManagerWith(slow);
          // Released before dispose, so a regression fails instead of hanging.
          addTearDown(() => loadGate.isCompleted ? null : loadGate.complete());
          final resuming = target.resumeProviderSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            acpSessionId: 'stored-1',
            cwd: '/repo',
          );
          await waitFor(
            () => slow.servers.values.any(
              (server) => server.methods.contains('session/load'),
            ),
          );

          await started(target).timeout(const Duration(seconds: 2));

          loadGate.complete();
          expect(await resuming, isA<AcpSessionLaunchStarted>());
        });

        test('a detached session reattaching in place', () async {
          isPro = true;
          final loadGate = Completer<void>();
          var slowLoads = false;
          final slow = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(
              supportsResume: false,
              loadResponseGate: slowLoads ? loadGate.future : null,
            ),
          );
          final target = buildManagerWith(slow);
          addTearDown(() => loadGate.isCompleted ? null : loadGate.complete());
          final detached = await started(target);
          await target.detachSession(detached);
          slowLoads = true;
          final reattaching = target.reconnectSession(
            hostId: 1,
            providerId: detached.providerId,
            bridgeId: detached.bridgeId,
            acpSessionId: detached.acpSessionId,
            cwd: '/repo',
          );
          await waitFor(
            () => slow.servers[detached.bridgeId]!.methods.contains(
              'session/load',
            ),
          );

          await started(target).timeout(const Duration(seconds: 2));

          loadGate.complete();
          expect(await reattaching, isA<AcpSessionLaunchStarted>());
        });

        test('a bridge that is slow to start', () async {
          isPro = true;
          final startGate = Completer<void>();
          final slow = _FakeConnector();
          final target = buildManagerWith(slow);
          addTearDown(
            () => startGate.isCompleted ? null : startGate.complete(),
          );
          final detached = await started(target);
          await target.detachSession(detached);
          slow.startGate = startGate.future;
          final starting = target.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          await _pump();

          final reattached = await target
              .reconnectSession(
                hostId: 1,
                providerId: detached.providerId,
                bridgeId: detached.bridgeId,
                acpSessionId: detached.acpSessionId,
                cwd: '/repo',
              )
              .timeout(const Duration(seconds: 2));
          expect(reattached, isA<AcpSessionLaunchStarted>());

          startGate.complete();
          expect(await starting, isA<AcpSessionLaunchStarted>());
        });

        test('while a launch is starting, its slot counts against the free '
            'limit', () async {
          final startGate = Completer<void>();
          final slow = _FakeConnector()..startGate = startGate.future;
          final target = buildManagerWith(slow);
          final starting = target.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          await _pump();

          // The first launch cannot be stopped yet, so the second waits for
          // it instead of asking the user to stop it.
          AcpSessionLaunchResult? second;
          unawaited(
            target
                .startNewSession(
                  hostId: 1,
                  providerId: AcpBuiltinProviderIds.copilotCli,
                  cwd: '/repo',
                )
                .then((result) => second = result),
          );
          await _pump();
          expect(second, isNull);

          startGate.complete();
          final first = (await starting) as AcpSessionLaunchStarted;
          await waitFor(() => second != null);
          expect(second, isA<AcpSessionLaunchBlocked>());
          expect(
            (second! as AcpSessionLaunchBlocked).decision.blockingSessionKeys,
            [first.key.value],
          );
        });

        test('a bridge snapshot taken before a stop is not trusted', () async {
          final target = buildManagerWith(connector);
          final detached = await started(target);
          await target.detachSession(detached);
          final snapshot = (await connector.listBridges(1))
              .firstWhere((bridge) => bridge.id == detached.bridgeId);
          final stopGate = Completer<void>();
          connector.stopGate = stopGate.future;
          addTearDown(() => stopGate.isCompleted ? null : stopGate.complete());

          final stopping = target.stopSession(detached);
          await _pump();
          final reconnecting = target.reconnectSession(
            hostId: 1,
            providerId: detached.providerId,
            bridgeId: detached.bridgeId,
            acpSessionId: detached.acpSessionId,
            cwd: '/repo',
            knownRemoteBridge: snapshot,
          );
          stopGate.complete();
          await stopping;

          final reopened =
              ((await reconnecting) as AcpSessionLaunchStarted).key;
          expect(reopened.bridgeId, isNot(detached.bridgeId));
        });

        test('a failed reopen hands its prompt back and clears once the '
            'session reopens another way', () async {
          var rejectNext = false;
          final shared = _FakeConnector(
            serverFactory: (_, _) {
              final reject = rejectNext;
              rejectNext = false;
              return _FakeAcpServer(rejectInitialize: reject);
            },
          );
          final first = buildManagerWith(shared);
          final key = await started(first);
          // Another app run, which finds the bridge still running.
          final target = buildManagerWith(shared);
          rejectNext = true;
          late Future<void> held;
          final failed = await target.reconnectSession(
            hostId: 1,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
            onSessionPublished: (published) => held = expectLater(
              target.prompt(published, const [
                AcpTextContent('after the reopen'),
              ]),
              throwsA(isA<AcpPromptReturnedException>()),
            ),
          );
          expect(failed, isA<AcpSessionLaunchFailed>());
          await held;
          expect(target.setupFailure(key)!.returnedPromptCount, 1);
          expect(target.takeReturnedPrompts(key), hasLength(1));

          final reopened = await target.reconnectSession(
            hostId: 1,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          expect(reopened, isA<AcpSessionLaunchStarted>());
          expect(target.setupFailure(key), isNull);
          await _pump();
          expect(shared.servers[key.bridgeId]!.promptSessionIds, isEmpty);
        });

        test('a reopen ended by closing its window is not a failure', () async {
          var rejectNext = false;
          final shared = _FakeConnector(
            serverFactory: (_, _) {
              final reject = rejectNext;
              rejectNext = false;
              return _FakeAcpServer(rejectInitialize: reject);
            },
          );
          final key = await started(buildManagerWith(shared));
          final target = buildManagerWith(shared);
          rejectNext = true;
          late Future<void> notSent;
          final failed = await target.reconnectSession(
            hostId: 1,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
            onSessionPublished: (published) {
              notSent = expectLater(
                target.prompt(published, const [AcpTextContent('never mind')]),
                throwsA(isA<AcpPromptNotSentException>()),
              );
              // The user closes the window while its history loads.
              target.closingMuxWindow(hostId: 1, bridgeId: key.bridgeId);
            },
          );

          expect(failed, isA<AcpSessionLaunchFailed>());
          await notSent;
          expect(target.setupFailure(key), isNull);
          expect(target.takeReturnedPrompts(key), isEmpty);
        });

        test('a reconnect queued behind a stop of its bridge looks the '
            'bridge up again', () async {
          final target = buildManagerWith(connector);
          final detached = await started(target);
          await target.detachSession(detached);
          final stopGate = Completer<void>();
          connector.stopGate = stopGate.future;
          addTearDown(() => stopGate.isCompleted ? null : stopGate.complete());

          final stopping = target.stopSession(detached);
          await _pump();
          final reconnecting = target.reconnectSession(
            hostId: 1,
            providerId: detached.providerId,
            bridgeId: detached.bridgeId,
            acpSessionId: detached.acpSessionId,
            cwd: '/repo',
          );
          stopGate.complete();
          await stopping;

          // The stopped bridge is not reused: a fresh one resumes it.
          final reopened =
              ((await reconnecting) as AcpSessionLaunchStarted).key;
          expect(reopened.bridgeId, isNot(detached.bridgeId));
          expect(reopened.acpSessionId, detached.acpSessionId);
        });
      });

      test('disposing during setup fails the launch and stops its fresh '
          'bridge', () async {
        build();
        final launching = await launchUntilPublished();
        final provisional = published.single;
        final prompt = expectLater(
          gatedManager.prompt(provisional, const [AcpTextContent('lost')]),
          throwsA(isA<AcpPromptNotSentException>()),
        );

        await gatedManager.dispose();
        expect(await launching, isA<AcpSessionLaunchFailed>());
        await prompt;
        await waitFor(() => gatedConnector.stoppedBridges.isNotEmpty);
        expect(gatedConnector.stoppedBridges, [provisional.bridgeId]);
      });
    });

    test('toggles native YOLO for one live session at runtime', () async {
      final key = await startCopilot();
      final server = connector.servers[key.bridgeId]!;

      expect(
        manager.state.byKeyValue(key.value)!.autoApprovePermissions,
        isFalse,
      );
      await manager.setAutoApprovePermissions(key, enabled: true);
      expect(
        manager.state.byKeyValue(key.value)!.autoApprovePermissions,
        isTrue,
      );

      final approvedId = server.requestPermission(
        key.acpSessionId,
        'auto-approved-tool',
      );
      await _pump();
      expect(server.permissionResponses[approvedId], isNotNull);
      expect(manager.state.byKeyValue(key.value)!.pendingPermissions, isEmpty);

      await manager.setAutoApprovePermissions(key, enabled: false);
      expect(
        manager.state.byKeyValue(key.value)!.autoApprovePermissions,
        isFalse,
      );
      server.requestPermission(key.acpSessionId, 'ask-first-tool');
      await _pump();
      expect(
        manager.state.byKeyValue(key.value)!.pendingPermissions,
        hasLength(1),
      );
    });

    test('uses selected profile in the native session title', () async {
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        providerLabelOverride: 'Hermes · work',
        cwd: '/repo',
      );

      expect(result, isA<AcpSessionLaunchStarted>());
      final key = (result as AcpSessionLaunchStarted).key;
      expect(
        manager.state.byKeyValue(key.value)!.providerLabel,
        'Hermes · work',
      );
    });

    test('maps locked keychain to keychainLocked', () async {
      connector.startError = const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.keychainLocked,
        'Cursor Agent needs the Mac login keychain unlocked.',
      );

      final result = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.cursorAgent,
        cwd: '/repo',
      );

      expect(result, isA<AcpSessionLaunchFailed>());
      final error = (result as AcpSessionLaunchFailed).error;
      expect(error.kind, AcpSessionErrorKind.keychainLocked);
      expect(error.kind.requiresAuthentication, isTrue);
      expect(
        error.message,
        'Unlock the Mac login keychain to start this agent.',
      );
    });

    test(
      'maps bridge-stream keychainLocked errors to keychainLocked',
      () async {
        final started = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.cursorAgent,
          cwd: '/repo',
        ) as AcpSessionLaunchStarted;
        final key = started.key;

        connector
            .errorsFor(key.bridgeId)
            .add(
              const MonkeyMuxAcpBridgeException(
                MonkeyMuxAcpBridgeErrorKind.keychainLocked,
                'Keychain is locked.',
              ),
            );
        await _pump();
        final state = manager.state.byKeyValue(key.value)!;
        expect(state.error?.kind, AcpSessionErrorKind.keychainLocked);
        expect(state.error?.kind.requiresAuthentication, isTrue);
        expect(
          state.error?.message,
          'Unlock the Mac login keychain to start this agent.',
        );
      },
    );

    test(
      'resolves a tilde cwd before launching the bridge and ACP session',
      () async {
        final result = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '~/Code/project',
        );

        expect(result, isA<AcpSessionLaunchStarted>());
        final key = (result as AcpSessionLaunchStarted).key;
        expect(
          manager.state.byKeyValue(key.value)!.cwd,
          '/home/test/Code/project',
        );
        expect(connector.servers[key.bridgeId]!.newSessionCwds, [
          '/home/test/Code/project',
        ]);
      },
    );

    test(
      'maps an initialize rejection to an actionable protocol error',
      () async {
        final rejectingConnector = _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(rejectInitialize: true),
        );
        final rejectingManager = buildManagerWith(rejectingConnector);

        final result = await rejectingManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );

        expect(result, isA<AcpSessionLaunchFailed>());
        final failure = result as AcpSessionLaunchFailed;
        expect(failure.error.kind, AcpSessionErrorKind.protocol);
        expect(failure.error.message, contains('-32602'));
      },
    );

    test('marks only transient bridge failures retryable', () async {
      for (final testCase in <(MonkeyMuxAcpBridgeErrorKind, bool)>[
        (MonkeyMuxAcpBridgeErrorKind.sshChannel, true),
        (MonkeyMuxAcpBridgeErrorKind.closed, true),
        (MonkeyMuxAcpBridgeErrorKind.nonWriter, false),
        (MonkeyMuxAcpBridgeErrorKind.invalidFrame, false),
      ]) {
        final failingConnector = _FakeConnector()
          ..startError = MonkeyMuxAcpBridgeException(
            testCase.$1,
            'Bridge failed.',
          );
        final failingManager = buildManagerWith(failingConnector);

        final result = await failingManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );

        expect(result, isA<AcpSessionLaunchFailed>());
        expect(
          (result as AcpSessionLaunchFailed).error.retryable,
          testCase.$2,
          reason: testCase.$1.name,
        );
      }
    });

    test(
      'does not mistake a non-auth session error for required login',
      () async {
        final connector = _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(
            authMethods: const [
              {'id': 'copilot-login', 'name': 'Sign in'},
            ],
            newSessionErrorCode: -32603,
          ),
        );
        final localManager = buildManagerWith(connector);

        final result = await localManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );

        expect(result, isA<AcpSessionLaunchFailed>());
        final failure = result as AcpSessionLaunchFailed;
        expect(failure.error.kind, AcpSessionErrorKind.protocol);
        expect(failure.error.message, contains('-32603'));
      },
    );

    test(
      'shows the reason an agent put in error data behind a generic message',
      () async {
        Future<String> failureMessage({
          required String message,
          Object? data,
        }) async {
          final connector = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(
              failNewSession: true,
              newSessionErrorCode: -32603,
              newSessionErrorMessage: message,
              newSessionErrorData: data,
            ),
          );
          final result = await buildManagerWith(connector).startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.hermes,
            cwd: '/repo',
          );
          expect(result, isA<AcpSessionLaunchFailed>());
          final error = (result as AcpSessionLaunchFailed).error;
          expect(error.kind, AcpSessionErrorKind.protocol);
          return error.message;
        }

        // Hermes (Python ACP SDK) answers a gateway failure this way.
        expect(
          await failureMessage(
            message: 'Internal error',
            data: {
              'details': 'Gateway inaccessible:\n  service_manager_unavailable',
            },
          ),
          'The agent rejected the request (-32603): '
          'Gateway inaccessible: service_manager_unavailable',
        );
        // The Rust SDK carries the reason as a string.
        expect(
          await failureMessage(
            message: 'Internal error',
            data: 'auth file is unreadable',
          ),
          'The agent rejected the request (-32603): auth file is unreadable',
        );
        // A specific message is the agent's own wording; keep it.
        expect(
          await failureMessage(
            message: 'Session is busy',
            data: {'details': 'internal trace'},
          ),
          'The agent rejected the request (-32603): Session is busy',
        );
        // Without a usable reason the generic message is all there is.
        expect(
          await failureMessage(
            message: 'Internal error',
            data: {'details': ' '},
          ),
          'The agent rejected the request (-32603): Internal error',
        );
        expect(
          await failureMessage(message: '', data: {'unknown': 'shape'}),
          'The agent rejected the request (-32603).',
        );
      },
    );

    test('records a non-content recent-session reference', () async {
      final key = await startCopilot();
      final recents = await recentSessions.list();
      expect(recents, hasLength(1));
      final ref = recents.single;
      expect(ref.acpSessionId, key.acpSessionId);
      expect(ref.hostId, 1);
      expect(ref.cwd, '/repo');
      // No content keys are ever stored.
      expect(ref.toJson().containsKey('messages'), isFalse);
    });

    group('concurrency', () {
      test('free tier blocks a second live session across hosts', () async {
        final first = await startCopilot();
        final result = await manager.startNewSession(
          hostId: 2,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        expect(result, isA<AcpSessionLaunchBlocked>());
        final blocked = result as AcpSessionLaunchBlocked;
        expect(blocked.decision.blockingSessionKeys, [first.value]);
        // No second bridge is started when blocked.
        expect(connector.startedBridges, hasLength(1));
      });

      test(
        'detached remote window still blocks a second free session',
        () async {
          final first = await startCopilot();
          await manager.detachSession(first);

          final result = await manager.startNewSession(
            hostId: 2,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );

          expect(result, isA<AcpSessionLaunchBlocked>());
          expect(manager.liveSessionKeyValues, contains(first.value));
          expect(connector.availableBridges, contains(first.bridgeId));
        },
      );

      test('pro tier allows multiple live sessions', () async {
        isPro = true;
        await startCopilot();
        final result = await manager.startNewSession(
          hostId: 2,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        expect(result, isA<AcpSessionLaunchStarted>());
        expect(manager.liveSessionKeyValues, hasLength(2));
      });

      test(
        'replace stops the blocking session and continues for free',
        () async {
          final first = await startCopilot();
          final result = await manager.startNewSession(
            hostId: 2,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
            replace: [first],
          );
          expect(result, isA<AcpSessionLaunchStarted>());
          expect(connector.stoppedBridges, [first.bridgeId]);
          expect(manager.state.byKeyValue(first.value), isNull);
          expect(manager.liveSessionKeyValues, hasLength(1));
        },
      );

      test('a failed replace stop becomes a launch failure', () async {
        final first = await startCopilot();
        connector.stopError = Exception('SSH unavailable');

        final result = await manager.startNewSession(
          hostId: 2,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
          replace: [first],
        );

        expect(result, isA<AcpSessionLaunchFailed>());
        expect(manager.state.byKeyValue(first.value)?.isLive, isTrue);
        expect(manager.liveSessionKeyValues, hasLength(1));
      });
    });

    group('streaming normalization', () {
      test('merges message chunks and tool calls into the timeline', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        final id = key.acpSessionId;
        // The update pump can yield under load. Wait for the final notification,
        // rather than assuming all four updates are published within 20 ms.
        final updatesApplied = manager.states.firstWhere((state) {
          final timeline = state.byKeyValue(key.value)!.timeline;
          return timeline.entries.whereType<AcpToolCallEntry>().any(
            (entry) =>
                entry.toolCallId == 't1' && entry.status?.value == 'completed',
          );
        });
        // states yields its initial snapshot before subscribing to live updates.
        await pumpEventQueue();
        server
          ..pushUpdate(id, {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'm1',
            'content': {'type': 'text', 'text': 'Hel'},
          })
          ..pushUpdate(id, {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'm1',
            'content': {'type': 'text', 'text': 'lo'},
          })
          ..pushUpdate(id, {
            'sessionUpdate': 'tool_call',
            'toolCallId': 't1',
            'title': 'Read',
            'status': 'pending',
          })
          ..pushUpdate(id, {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 't1',
            'status': 'completed',
          });
        final updated = await updatesApplied.timeout(
          const Duration(seconds: 5),
        );
        final timeline = updated.byKeyValue(key.value)!.timeline;
        expect(timeline.entries, hasLength(2));
        final message = timeline.entries.whereType<AcpMessageEntry>().single;
        expect((message.content.single as AcpTextContent).text, 'Hello');
        final tool = timeline.entries.whereType<AcpToolCallEntry>().single;
        expect(tool.status, isNotNull);
        expect(tool.status!.value, 'completed');
      });

      test('publishes intermediate snapshots for live tool output bursts across yields', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        final id = key.acpSessionId;
        final observedOutputLengths = <int>[];
        final done = Completer<void>();
        final subscription = manager.states.listen((state) {
          final timeline = state.byKeyValue(key.value)?.timeline;
          if (timeline == null) return;
          for (final entry in timeline.entries.whereType<AcpToolCallEntry>()) {
            if (entry.toolCallId != 'burst-tool') continue;
            final len = entry.streamedTerminalOutput?.length ?? 0;
            if (len > 0 &&
                (observedOutputLengths.isEmpty ||
                    observedOutputLengths.last != len)) {
              observedOutputLengths.add(len);
            }
            if (entry.status == AcpToolStatus.completed && !done.isCompleted) {
              done.complete();
            }
          }
        });
        addTearDown(subscription.cancel);
        await pumpEventQueue();

        server.pushUpdate(id, {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'burst-tool',
          'title': 'Run build',
          'kind': 'execute',
          'status': 'in_progress',
        });
        // Push more than _sessionUpdateYieldBatch (64) updates so the pump
        // yields mid-burst and must publish intermediate live tool output.
        for (var i = 0; i < 80; i++) {
          server.pushUpdate(id, {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'burst-tool',
            'status': 'in_progress',
            '_meta': {
              'terminal_output': {
                'terminal_id': 'term-burst',
                'data': 'chunk-$i\n',
              },
            },
          });
        }
        server.pushUpdate(id, {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'burst-tool',
          'status': 'completed',
        });

        await done.future.timeout(const Duration(seconds: 5));
        expect(observedOutputLengths.length, greaterThanOrEqualTo(2));
        final finalTool = manager.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpToolCallEntry>()
            .firstWhere((entry) => entry.toolCallId == 'burst-tool');
        expect(finalTool.streamedTerminalOutput, contains('chunk-0\n'));
        expect(finalTool.streamedTerminalOutput, contains('chunk-79\n'));
        expect(finalTool.startedAt, isNotNull);
        expect(finalTool.completedAt, isNotNull);
      });

      test(
        'omits live tool timestamps when replaying history via session/load',
        () async {
          final replayConnector = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(
              supportsResume: false,
              replayUpdatesOnLoad: const [
                {
                  'sessionUpdate': 'tool_call',
                  'toolCallId': 'hist-tool',
                  'title': 'Old command',
                  'kind': 'execute',
                  'status': 'in_progress',
                },
                {
                  'sessionUpdate': 'tool_call_update',
                  'toolCallId': 'hist-tool',
                  'status': 'completed',
                },
              ],
            ),
          );
          replayConnector.availableBridges.add('replay-bridge');
          final replayManager = buildManagerWith(replayConnector);
          final launched = await replayManager.reconnectSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            bridgeId: 'replay-bridge',
            acpSessionId: 'hist-session',
            cwd: '/repo',
          );
          final key = (launched as AcpSessionLaunchStarted).key;
          final tool = replayManager.state
              .byKeyValue(key.value)!
              .timeline
              .entries
              .whereType<AcpToolCallEntry>()
              .single;
          expect(tool.toolCallId, 'hist-tool');
          expect(tool.status, AcpToolStatus.completed);
          expect(tool.startedAt, isNull);
          expect(tool.updatedAt, isNull);
          expect(tool.completedAt, isNull);
        },
      );

      group('output the attach replays ahead of a history load', () {
        test(
          'a share revoked during bridge replay sends no session load',
          () async {
            final gate = Completer<void>();
            final replay = Completer<_FakeAcpServer>();
            final remote = _FakeConnector()
              ..availableBridges.add('replay-bridge')
              ..waitForReplay = (server) {
                replay.complete(server);
                return gate.future;
              };
            final target = buildManagerWith(remote);
            var current = true;
            final opening = target.reconnectSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.copilotCli,
              bridgeId: 'replay-bridge',
              acpSessionId: 'hist-session',
              cwd: '/repo',
              stillWanted: () => current,
            );
            final server = await replay.future.timeout(
              const Duration(seconds: 5),
            );
            current = false;
            gate.complete();
            expect(await opening, isA<AcpSessionLaunchFailed>());
            expect(server.loadRequests, isEmpty);
            expect(remote.stoppedBridges, isEmpty);
          },
        );

        Future<AcpSessionState> reconnect({
          required List<Map<String, Object?>> loaded,
          void Function(_FakeAcpServer server)? andThen,
          void Function(_FakeAcpServer server)? whileLoading,
        }) async {
          final gate = Completer<void>();
          final connector =
              _FakeConnector(
                  serverFactory: (_, _) => _FakeAcpServer(
                    supportsResume: false,
                    loadResponseGate: gate.future,
                    replayUpdatesOnLoad: loaded,
                  ),
                )
                ..availableBridges.add('replay-bridge')
                ..waitForReplay = (server) async {
                  server
                    ..pushUpdate('hist-session', {
                      'sessionUpdate': 'agent_message_chunk',
                      'content': {'type': 'text', 'text': 'Replayed tail'},
                    })
                    ..pushUpdate('hist-session', {
                      'sessionUpdate': 'available_commands_update',
                      'availableCommands': [
                        {'name': 'review', 'description': 'Review code'},
                      ],
                    });
                  andThen?.call(server);
                };
          final loadManager = buildManagerWith(connector);
          final opening = loadManager.reconnectSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            bridgeId: 'replay-bridge',
            acpSessionId: 'hist-session',
            cwd: '/repo',
          );
          await _waitUntil(
            () =>
                connector.servers['replay-bridge']?.loadRequests.isNotEmpty ??
                false,
          );
          whileLoading?.call(connector.servers['replay-bridge']!);
          await _pump();
          gate.complete();
          final launched = await opening;
          final key = (launched as AcpSessionLaunchStarted).key;
          return loadManager.state.byKeyValue(key.value)!;
        }

        List<String> texts(AcpSessionState state) => [
          for (final entry in state.timeline.entries)
            ((entry as AcpMessageEntry).content.single as AcpTextContent).text,
        ];

        test('is replaced by the loaded conversation, state kept', () async {
          final state = await reconnect(
            loaded: const [
              {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'Loaded conversation'},
              },
            ],
          );
          expect(texts(state), ['Loaded conversation']);
          expect(state.availableCommands.single.name, 'review');
        });

        test('stays when the load brings no conversation', () async {
          final state = await reconnect(loaded: const []);
          expect(texts(state), ['Replayed tail']);
          expect(state.availableCommands.single.name, 'review');
        });

        test('is before what the host asks while the load runs', () async {
          final state = await reconnect(
            loaded: const [],
            whileLoading: (server) =>
                server.pushNotification(kAcpHostPromptMethod, const {
                  'sessionId': 'hist-session',
                  'requestId': 'request',
                  'prompt': [
                    {'type': 'text', 'text': 'Go on'},
                  ],
                }),
          );
          expect(texts(state), ['Replayed tail', 'Go on']);
        });

        for (final (loaded, shown) in [
          (<String>[], ['Replayed tail', 'Go on', 'Going on']),
          (['All of it'], ['All of it']),
        ]) {
          test('${loaded.isEmpty ? 'has' : 'gives way with'} what the host '
              'asked meanwhile', () async {
            final state = await reconnect(
              loaded: [
                for (final text in loaded)
                  {
                    'sessionUpdate': 'agent_message_chunk',
                    'content': {'type': 'text', 'text': text},
                  },
              ],
              andThen: (server) => server
                ..pushNotification(kAcpHostPromptMethod, const {
                  'sessionId': 'hist-session',
                  'requestId': 'request',
                  'prompt': [
                    {'type': 'text', 'text': 'Go on'},
                  ],
                })
                ..pushUpdate('hist-session', {
                  'sessionUpdate': 'agent_message_chunk',
                  'content': {'type': 'text', 'text': 'Going on'},
                }),
            );
            expect(texts(state), shown);
          });
        }
      });

      group('a chat the attach alone brings up to date', () {
        const session = 'hist-session';
        const setupCalls = ['session/load', 'session/resume', 'session/new'];

        // The bridge replays one message and the session's setup.
        _FakeConnector bridge({
          bool supportsResume = true,
          String replayed = 'From the bridge',
          bool setup = true,
        }) =>
            _FakeConnector(
                serverFactory: (_, _) => _FakeAcpServer(
                  supportsResume: supportsResume,
                  replayTextOnLoad: 'From the agent',
                ),
              )
              ..availableBridges.add('bridge')
              ..waitForReplay = (server) async {
                server.pushUpdate(session, {
                  'sessionUpdate': 'agent_message_chunk',
                  'content': {'type': 'text', 'text': replayed},
                });
                if (!setup) return;
                server.pushNotification(kAcpBridgeSessionSetupMethod, {
                  'sessionId': session,
                  'modes': {
                    'currentModeId': 'plan',
                    'availableModes': [
                      {'id': 'plan', 'name': 'Plan'},
                    ],
                  },
                });
              };

        Future<AcpSessionLaunchResult> attach(
          AcpSessionManager manager, {
          AcpSessionWorkspaceOptions? workspace,
          String acpSessionId = session,
          String cwd = '/repo',
        }) => manager.reconnectSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          bridgeId: 'bridge',
          acpSessionId: acpSessionId,
          cwd: cwd,
          workspace: workspace,
        );

        Future<AcpSessionKey> open(
          AcpSessionManager manager, {
          AcpSessionWorkspaceOptions? workspace,
        }) async => (await attach(
          manager,
          workspace: workspace,
        ) as AcpSessionLaunchStarted).key;

        List<String> texts(AcpSessionManager manager, AcpSessionKey key) => [
          for (final entry
              in manager.state
                  .byKeyValue(key.value)!
                  .timeline
                  .entries
                  .whereType<AcpMessageEntry>())
            entry.content
                .whereType<AcpTextContent>()
                .map((content) => content.text)
                .join(),
        ];

        List<String> asked(_FakeConnector connector) => [
          for (final method in connector.servers['bridge']!.methods)
            if (setupCalls.contains(method)) method,
        ];

        test('is not loaded when the bridge sent all of it', () async {
          final connector = bridge()..deliveredWholeConversation = true;
          final manager = buildManagerWith(connector);
          final key = await open(manager);

          expect(asked(connector), isEmpty);
          expect(texts(manager, key), ['From the bridge']);
          final state = manager.state.byKeyValue(key.value)!;
          expect(state.status, AcpConnectionStatus.ready);
          expect(state.promptStatus, AcpPromptStatus.idle);
          expect(state.modeState?.currentModeId, 'plan');

          await manager.prompt(key, const [AcpTextContent('next')]);
          expect(
            connector.servers['bridge']!.methods,
            contains('session/prompt'),
          );
        });

        test('is loaded when the bridge has only its end', () async {
          final connector = bridge();
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          expect(asked(connector), ['session/load']);
          expect(texts(manager, key), ['From the agent']);
        });

        test('is loaded when its session ended since', () async {
          final connector = bridge()
            ..deliveredWholeConversation = true
            ..agentHasOpen = false;
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          expect(asked(connector), ['session/load']);
          expect(texts(manager, key), ['From the agent']);
        });

        test('is loaded with a workspace chosen for it', () async {
          final connector = bridge()..deliveredWholeConversation = true;
          await open(
            buildManagerWith(connector),
            workspace: AcpSessionWorkspaceOptions(mcpServerIds: const []),
          );
          expect(asked(connector), ['session/load']);
        });

        test('is loaded over a connection another chat opened', () async {
          isPro = true;
          final connector = bridge()..deliveredWholeConversation = true;
          final manager = buildManagerWith(connector);
          await open(manager);
          await attach(manager, acpSessionId: 'sibling');
          expect(asked(connector), ['session/load']);
          expect(
            connector.servers['bridge']!.loadRequests.single.$1,
            'sibling',
          );
        });

        test('shows a turn that began after the bridge was listed', () async {
          final connector = bridge()
            ..deliveredWholeConversation = true
            ..skippedHistoricalReplay = true
            ..handshakeInFlightTurnCount = 1
            ..bridgeStatusInFlightTurnCount = 1;
          connector.remoteMetadata = [
            for (final listed in await connector.listBridges(1))
              MonkeyMuxAcpBridgeMetadata(
                id: listed.id,
                provider: listed.provider,
                commandHash: listed.commandHash,
                state: listed.state,
                clientCount: 0,
                pendingRequestCount: 0,
                inFlightTurnCount: 0,
                lastActivity: listed.lastActivity,
                startedAt: listed.startedAt,
                nextSequence: 1,
              ),
          ];
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          AcpSessionState state() => manager.state.byKeyValue(key.value)!;
          expect(state().status, AcpConnectionStatus.ready);
          expect(state().promptStatus, AcpPromptStatus.streaming);

          connector.bridgeStatusInFlightTurnCount = 0;
          await _waitUntil(() => state().promptStatus == AcpPromptStatus.idle);
          // The end of the turn reads the setup again, not the history.
          expect(asked(connector), isNot(contains('session/load')));
          expect(texts(manager, key), ['From the bridge']);
        });

        // What a chat asks the agent for when it reattaches.
        Future<(_FakeConnector, AcpSessionManager, AcpSessionKey)> reattach({
          bool setup = true,
          bool supportsResume = true,
          AcpSessionWorkspaceOptions? workspace,
          String cwd = '/repo',
          bool overflow = false,
          bool agentHasOpen = true,
        }) async {
          final connector = bridge(
            supportsResume: supportsResume,
            replayed: 'Before',
            setup: setup,
          )..deliveredWholeConversation = true;
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          await manager.detachSession(key);
          connector
            ..deliveredWholeConversation = false
            ..agentHasOpen = agentHasOpen
            ..waitForReplay = (server) async {
              if (overflow) {
                connector
                    .errorsFor('bridge')
                    .add(
                      const MonkeyMuxAcpBridgeException(
                        MonkeyMuxAcpBridgeErrorKind.replayOverflow,
                        'gap',
                      ),
                    );
                await _pump();
              }
              server.pushUpdate(session, {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': ' and after'},
              });
              if (setup) {
                server.pushNotification(kAcpBridgeSessionSetupMethod, {
                  'sessionId': session,
                  'modes': {
                    'currentModeId': 'code',
                    'availableModes': [
                      {'id': 'code', 'name': 'Code'},
                    ],
                  },
                });
              }
            };
          expect(
            await attach(manager, workspace: workspace, cwd: cwd),
            isA<AcpSessionLaunchStarted>(),
          );
          return (connector, manager, key);
        }

        for (final supportsResume in [true, false]) {
          test('takes what it missed and the setup from the bridge, '
              'resume=$supportsResume', () async {
            final (connector, manager, key) = await reattach(
              supportsResume: supportsResume,
            );
            expect(asked(connector), isEmpty);
            expect(texts(manager, key).join(), 'Before and after');
            final state = manager.state.byKeyValue(key.value)!;
            expect(state.status, AcpConnectionStatus.ready);
            expect(state.modeState?.currentModeId, 'code');
          });
        }

        test('is resumed when the bridge has no setup for it', () async {
          final (connector, _, _) = await reattach(setup: false);
          expect(asked(connector), ['session/resume']);
        });

        test('is resumed unless the bridge says its session is open', () async {
          final (connector, manager, key) = await reattach(agentHasOpen: false);
          expect(asked(connector), ['session/resume']);
          expect(texts(manager, key).join(), 'Before and after');
        });

        test('is resumed when its workspace changed', () async {
          final (connector, _, _) = await reattach(
            workspace: AcpSessionWorkspaceOptions(
              additionalDirectories: const ['/other'],
            ),
          );
          expect(asked(connector), ['session/resume']);
        });

        test('is resumed when its directory changed', () async {
          final (connector, manager, key) = await reattach(cwd: '/elsewhere');
          expect(asked(connector), ['session/resume']);
          expect(manager.state.byKeyValue(key.value)!.cwd, '/elsewhere');
        });

        test('is loaded when the bridge lost what it missed', () async {
          final (connector, manager, key) = await reattach(overflow: true);
          expect(asked(connector), ['session/load']);
          expect(texts(manager, key), ['From the agent']);
        });
      });

      group('a long conversation', () {
        const session = 'hist-session';

        Map<String, Object?> said(String text, {String by = 'agent'}) => {
          'sessionUpdate': '${by}_message_chunk',
          'content': {'type': 'text', 'text': text},
        };

        // More than a chat loads unasked. A single message is cut short.
        final large = [
          for (var i = 0; i < 40; i++) ...[
            said('question $i ${'x' * 32000}', by: 'user'),
            said('answer $i ${'x' * 32000}'),
          ],
        ];

        // The bridge replays the end of the conversation to each connection
        // that asks from the start, and nothing to one that goes on.
        _FakeConnector bridge({
          bool supportsResume = true,
          bool supportsLoad = true,
          bool rejectResume = false,
          Future<void>? loadGate,
          List<Map<String, Object?>> alsoOnLoad = const [],
        }) {
          late final _FakeConnector connector;
          return connector =
              _FakeConnector(
                  serverFactory: (_, _) => _FakeAcpServer(
                    supportsResume: supportsResume,
                    supportsLoad: supportsLoad,
                    rejectResume: rejectResume,
                    replayTextOnLoad: 'All of it',
                    replayUpdatesOnLoad: alsoOnLoad,
                    loadResponseGate: loadGate,
                  ),
                )
                ..availableBridges.add('bridge')
                ..replayedBytes = 3 * 1024 * 1024
                ..waitForReplay = (server) async {
                  final from = connector.connectionAcknowledgements['bridge']!;
                  if (from.last == 0) {
                    server.pushUpdate(
                      session,
                      said('The end, attach ${from.length}'),
                    );
                    connector.lastDeliveredSequences['bridge'] = 40;
                  }
                };
        }

        Future<AcpSessionLaunchResult> attach(
          AcpSessionManager manager, {
          String acpSessionId = session,
        }) => manager.reconnectSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          bridgeId: 'bridge',
          acpSessionId: acpSessionId,
          cwd: '/repo',
        );

        Future<AcpSessionKey> open(AcpSessionManager manager) async =>
            (await attach(manager) as AcpSessionLaunchStarted).key;

        List<String> textsOf(AcpSessionState state) => [
          for (final entry
              in state.timeline.entries.whereType<AcpMessageEntry>())
            entry.content
                .whereType<AcpTextContent>()
                .map((content) => content.text)
                .join(),
        ];

        // What the agent was asked for on the newest connection.
        List<String> asked(_FakeConnector connector) => [
          for (final method in connector.servers['bridge']!.methods)
            if (method == 'session/load' || method == 'session/resume') method,
        ];

        void losesOutput(_FakeConnector connector) => connector
            .errorsFor('bridge')
            .add(
              const MonkeyMuxAcpBridgeException(
                MonkeyMuxAcpBridgeErrorKind.replayOverflow,
                'gap',
              ),
            );

        AcpSessionState stateOf(AcpSessionManager manager) => manager
            .state
            .sessions
            .singleWhere((state) => state.key.acpSessionId == session);

        test('opens with the end that the bridge sent', () async {
          final connector = bridge();
          final manager = buildManagerWith(connector);
          await open(manager);
          final state = stateOf(manager);
          expect(asked(connector), ['session/resume']);
          expect(textsOf(state), ['The end, attach 1']);
          expect(state.status, AcpConnectionStatus.ready);
          expect(state.promptStatus, AcpPromptStatus.idle);
          expect(state.earlierMessages, AcpEarlierMessages.onHost);
          expect(state.warning, isNull);
        });

        test('needs nothing from an agent that cannot resume', () async {
          final connector = bridge(supportsResume: false);
          final manager = buildManagerWith(connector);
          await open(manager);
          expect(asked(connector), isEmpty);
          expect(textsOf(stateOf(manager)), ['The end, attach 1']);
          expect(stateOf(manager).status, AcpConnectionStatus.ready);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.onHost);
        });

        test('has the bridge send what came before', () async {
          // Not even an agent that can neither load nor resume is asked.
          final requests = <AcpJsonMap>[];
          final connector = bridge(supportsLoad: false, supportsResume: false)
            ..leftEarlierMessages = true
            ..answerHistory = (request) async {
              requests.add(request);
              return 'answer';
            };
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          expect(asked(connector), isEmpty);
          expect(textsOf(stateOf(manager)), ['The end, attach 1']);
          expect(stateOf(manager).status, AcpConnectionStatus.ready);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.onHost);
          expect(manager.pagesHistory(key), isTrue);
          expect(
            await manager.requestHistory(key, {'op': 'page', 'before': 3}),
            'answer',
          );
          expect(requests, [
            {'op': 'page', 'before': 3, 'sessionId': session},
          ]);

          await manager.detachSession(key);
          expect(manager.pagesHistory(key), isFalse);
          await expectLater(
            manager.requestHistory(key, {'op': 'index'}),
            throwsA(isA<AcpConnectionClosedException>()),
          );
          expect(requests, hasLength(1));
        });

        test('opens a long conversation without its agent', () async {
          final connector = bridge()
            ..leftEarlierMessages = true
            ..answerHistory = (_) async => 'answer';
          final manager = buildManagerWith(connector);
          await open(manager);
          expect(asked(connector), isEmpty);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.onHost);
          expect(stateOf(manager).warning, isNull);
        });

        test('offers nothing that its agent cannot load', () async {
          final connector = bridge(supportsLoad: false);
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          losesOutput(connector);
          await _pump();
          expect(textsOf(stateOf(manager)), ['The end, attach 1']);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.none);
          expect(manager.loadEarlierMessages(key), isFalse);
          await manager.detachSession(key);
          await attach(manager);
          expect(stateOf(manager).status, AcpConnectionStatus.ready);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.none);
        });

        for (final (why, connector) in [
          ('the agent refuses to resume it', bridge(rejectResume: true)),
          (
            'its agent cannot resume and may not have it open',
            bridge(supportsResume: false)..agentHasOpen = false,
          ),
          ('it is short', bridge()..replayedBytes = 1024 * 1024),
          (
            'only another chat of the bridge is long',
            bridge()
              ..replayedBytesOf = {session: 1024, 'fork': 3 * 1024 * 1024},
          ),
        ]) {
          test('is loaded when $why', () async {
            final manager = buildManagerWith(connector);
            await open(manager);
            final state = stateOf(manager);
            expect(asked(connector).last, 'session/load');
            expect(textsOf(state), ['All of it']);
            expect(state.earlierMessages, AcpEarlierMessages.none);
          });
        }

        test('is loaded over a connection another chat opened', () async {
          isPro = true;
          final connector = bridge();
          final manager = buildManagerWith(connector);
          await open(manager);
          await attach(manager, acpSessionId: 'sibling');
          expect(connector.servers['bridge']!.loadRequests, [
            ('sibling', '/repo'),
          ]);
        });

        test('loads the rest when asked, once', () async {
          final gate = Completer<void>();
          final connector = bridge(loadGate: gate.future);
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          expect(manager.loadEarlierMessages(key), isTrue);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.loading);
          expect(manager.loadEarlierMessages(key), isFalse);
          await _waitUntil(() => asked(connector).contains('session/load'));
          expect(textsOf(stateOf(manager)), ['The end, attach 1']);

          gate.complete();
          await _waitUntil(
            () => stateOf(manager).earlierMessages == AcpEarlierMessages.none,
          );
          expect(textsOf(stateOf(manager)), ['All of it']);
          expect(asked(connector), ['session/resume', 'session/load']);
          expect(manager.loadEarlierMessages(key), isFalse);
          await manager.prompt(key, const [AcpTextContent('next')]);
        });

        test('loads the rest once the agent is done', () async {
          final connector = bridge();
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          connector.bridgeStatusInFlightTurnCount = 1;
          expect(manager.loadEarlierMessages(key), isTrue);
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(asked(connector), ['session/resume']);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.loading);

          connector.bridgeStatusInFlightTurnCount = 0;
          await _waitUntil(
            () => stateOf(manager).earlierMessages == AcpEarlierMessages.none,
          );
          expect(textsOf(stateOf(manager)), ['All of it']);
        });

        test('offers the rest again when the load fails', () async {
          final connector = bridge();
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          connector.servers['bridge']!.loadErrorMessage = 'no';
          expect(manager.loadEarlierMessages(key), isTrue);
          await _waitUntil(
            () => stateOf(manager).earlierMessages == AcpEarlierMessages.onHost,
          );
          expect(textsOf(stateOf(manager)), ['The end, attach 1']);
          expect(stateOf(manager).status, AcpConnectionStatus.ready);
        });

        test('offers the rest again when asked too early', () async {
          final gate = Completer<void>();
          final connector = bridge()..bridgeStatusInFlightTurnCount = 1;
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          // What the end of a turn asks for by itself.
          connector.servers['bridge']!.resumeGate = gate.future;
          connector.bridgeStatusInFlightTurnCount = 0;
          await _waitUntil(() => asked(connector).isNotEmpty);
          expect(manager.loadEarlierMessages(key), isTrue);
          gate.complete();
          await _waitUntil(
            () => stateOf(manager).promptStatus == AcpPromptStatus.idle,
          );
          expect(asked(connector), ['session/resume']);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.onHost);
          expect(manager.loadEarlierMessages(key), isTrue);
          await _waitUntil(
            () => stateOf(manager).earlierMessages == AcpEarlierMessages.none,
          );
        });

        // Opens the chat while the bridge has a request of its session in
        // flight, which ends after [meanwhile].
        Future<(_FakeConnector, AcpSessionManager)> join(
          void Function(_FakeAcpServer server) meanwhile, {
          void Function(_FakeAcpServer server)? tail,
          void Function(_FakeAcpServer server)? last,
          bool whole = false,
        }) async {
          final connector = bridge()
            ..deliveredWholeConversation = whole
            ..handshakeInFlightTurnCount = 1
            ..bridgeStatusInFlightTurnCount = 1;
          final replay = connector.waitForReplay!;
          connector.waitForReplay = (server) async {
            tail?.call(server);
            await replay(server);
          };
          final manager = buildManagerWith(
            connector,
            // What comes [last] waits until something asks for it.
            streamCoalesceInterval: last == null
                ? const Duration(milliseconds: 16)
                : const Duration(minutes: 1),
          );
          await open(manager);
          expect(textsOf(stateOf(manager)), ['The end, attach 1']);
          expect(stateOf(manager).status, AcpConnectionStatus.ready);
          expect(stateOf(manager).promptStatus, AcpPromptStatus.streaming);
          expect(
            stateOf(manager).earlierMessages,
            whole ? AcpEarlierMessages.none : AcpEarlierMessages.onHost,
          );
          expect(asked(connector), isEmpty);
          meanwhile(connector.servers['bridge']!);
          await _pump();
          connector
            ..bridgeStatusInFlightTurnCount = 0
            ..onReadStatus = () {
              connector.onReadStatus = null;
              last?.call(connector.servers['bridge']!);
            };
          await _waitUntil(
            () => stateOf(manager).promptStatus == AcpPromptStatus.idle,
          );
          return (connector, manager);
        }

        test('is not loaded after a turn that ran when it opened', () async {
          final (connector, manager) = await join(
            (server) => server
              ..pushUpdate(session, const {
                'sessionUpdate': 'tool_call',
                'toolCallId': 'new',
                'title': 'New',
              })
              ..pushUpdate(session, said(' goes on')),
          );
          expect(asked(connector), ['session/resume']);
          expect(textsOf(stateOf(manager)).join(), contains(' goes on'));
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.onHost);
        });

        test('is not loaded after the agent echoed a prompt', () async {
          final (connector, manager) = await join(
            (server) => server
              ..pushNotification(kAcpPeerPromptMethod, const {
                'sessionId': session,
                'prompt': [
                  {'type': 'text', 'text': 'and this'},
                ],
              })
              ..pushUpdate(session, said('and this', by: 'user'))
              ..pushUpdate(session, said('Sure')),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(asked(connector), isNot(contains('session/load')));
          expect(textsOf(stateOf(manager)), [
            'The end, attach 1',
            'and this',
            'Sure',
          ]);
        });

        test('offers nothing when it came whole during a turn', () async {
          final (connector, manager) = await join((_) {}, whole: true);
          expect(asked(connector), ['session/resume']);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.none);
        });

        const finished = {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'old',
          'title': 'Old',
          'status': 'completed',
        };
        for (final (what, repeated) in [
          ('what the user said', said('Hello', by: 'user')),
          ('a tool call that had ended', finished),
        ]) {
          test('does not show twice what a load it joined replays, '
              'which begins with $what', () async {
            final (connector, manager) = await join(
              (server) => server
                ..pushUpdate(session, repeated)
                ..pushUpdate(session, said('The end, attach 1')),
              tail: (server) => server.pushUpdate(session, finished),
            );
            expect(asked(connector).last, 'session/load');
            expect(textsOf(stateOf(manager)), ['All of it']);
          });
        }

        test('does not show twice what a load it joined replays just before '
            'it ends', () async {
          final (connector, manager) = await join(
            (server) => server.pushUpdate(session, said(' goes on')),
            last: (server) => server
              ..pushUpdate(session, said('Hello', by: 'user'))
              ..pushUpdate(session, said('The end, attach 1')),
          );
          expect(asked(connector).last, 'session/load');
          expect(textsOf(stateOf(manager)), ['All of it']);
        });

        test('shows what comes just before the turn ends', () async {
          final (connector, manager) = await join(
            (server) => server.pushUpdate(session, said(' goes on')),
            last: (server) => server.pushUpdate(session, said(' and ends')),
          );
          expect(asked(connector), ['session/resume']);
          expect(textsOf(stateOf(manager)), [
            'The end, attach 1 goes on and ends',
          ]);
        });

        test('opens without the end when that takes too long', () async {
          final connector = bridge()
            ..bridgeStatusInFlightTurnCount = 1
            ..waitForReplay = (_) async => throw TimeoutException('slow');
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          expect(stateOf(manager).status, AcpConnectionStatus.ready);
          expect(stateOf(manager).promptStatus, AcpPromptStatus.streaming);

          // It has come by the time the connection drops.
          connector.lastDeliveredSequences['bridge'] = 40;
          connector.servers['bridge']!.pushUpdate(session, said('The end'));
          await _pump();
          await manager.detachSession(
            key,
            reason: AcpDetachReason.connectionLost,
          );
          connector
            ..bridgeStatusInFlightTurnCount = 0
            ..waitForReplay = null;
          await attach(manager);
          expect(stateOf(manager).status, AcpConnectionStatus.ready);
          expect(connector.connectionAcknowledgements['bridge'], [0, 40]);
          expect(asked(connector), ['session/resume']);
          expect(textsOf(stateOf(manager)), ['The end']);
        });

        test('is loaded when a load it joined replays before its end '
            'came', () async {
          final connector = bridge()
            ..handshakeInFlightTurnCount = 1
            ..bridgeStatusInFlightTurnCount = 1
            ..waitForReplay = (_) async => throw TimeoutException('slow');
          final manager = buildManagerWith(connector);
          await open(manager);
          connector.servers['bridge']!
            ..pushUpdate(session, said('Hello', by: 'user'))
            ..pushUpdate(session, said('The end'));
          await _pump();
          connector
            ..bridgeStatusInFlightTurnCount = 0
            ..waitForReplay = null;
          await _waitUntil(
            () => textsOf(stateOf(manager)).join() == 'All of it',
          );
          expect(asked(connector), ['session/load']);
        });

        test('is not asked for without end when that fails', () async {
          var waits = 0;
          final connector = bridge()
            ..handshakeInFlightTurnCount = 1
            ..bridgeStatusInFlightTurnCount = 1
            ..waitForReplay = (_) async {
              // Fails the test instead of hanging it.
              if (++waits > 20) return;
              throw TimeoutException('slow');
            };
          final manager = buildManagerWith(connector);
          await open(manager);
          connector.servers['bridge']!.pushUpdate(
            session,
            said('Hello', by: 'user'),
          );
          await _pump();
          connector.bridgeStatusInFlightTurnCount = 0;
          await _waitUntil(
            () => stateOf(manager).promptStatus == AcpPromptStatus.idle,
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(waits, lessThan(4));
          expect(stateOf(manager).status, AcpConnectionStatus.ready);
        });

        test('goes on after a gap and offers to load', () async {
          final connector = bridge();
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          losesOutput(connector);
          await Future<void>.delayed(const Duration(milliseconds: 50));
          connector.servers['bridge']!.pushUpdate(session, said(' and on'));
          await _pump();
          final state = stateOf(manager);
          expect(asked(connector), ['session/resume']);
          expect(textsOf(state), ['The end, attach 1 and on']);
          expect(state.earlierMessages, AcpEarlierMessages.onHost);
          expect(state.warning?.kind, AcpSessionErrorKind.replayOverflow);
          expect(state.warning?.message, contains('load earlier messages'));

          manager.loadEarlierMessages(key);
          await _waitUntil(
            () => stateOf(manager).earlierMessages == AcpEarlierMessages.none,
          );
          expect(textsOf(stateOf(manager)), ['All of it']);
          expect(stateOf(manager).warning, isNull);
        });

        test('that came whole offers to load once it has a gap', () async {
          final connector = bridge()
            ..deliveredWholeConversation = true
            ..waitForReplay = (server) async =>
                large.forEach((update) => server.pushUpdate(session, update));
          final manager = buildManagerWith(connector);
          await open(manager);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.none);
          losesOutput(connector);
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(asked(connector), isEmpty);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.onHost);
        });

        test('reopens from its end after a gap', () async {
          final connector = bridge();
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          await manager.setPermissionPolicy(key, AcpPermissionPolicy.yolo);
          losesOutput(connector);
          await _pump();
          await manager.detachSession(key);

          final shown = <List<String>>[];
          final replay = connector.waitForReplay!;
          connector.waitForReplay = (server) async {
            await replay(server);
            await _pump();
            shown.add(textsOf(stateOf(manager)));
            expect(
              stateOf(manager).status,
              isNot(AcpConnectionStatus.detached),
            );
          };
          await attach(manager);
          expect(connector.connectionAcknowledgements['bridge'], [0, 0]);
          expect(shown, [
            ['The end, attach 1'],
          ]);
          final state = stateOf(manager);
          expect(textsOf(state), ['The end, attach 2']);
          expect(asked(connector), ['session/resume']);
          expect(state.status, AcpConnectionStatus.ready);
          expect(state.earlierMessages, AcpEarlierMessages.onHost);
          expect(state.warning, isNull);
          expect(state.permissionPolicy, AcpPermissionPolicy.yolo);
          await manager.prompt(key, const [AcpTextContent('next')]);
        });

        test('reopens from its end with the pictures it has', () async {
          final data = base64Encode(
            List.generate(30 * 1024, (index) => index * index % 256),
          );
          final connector = bridge();
          final replay = connector.waitForReplay!;
          connector.waitForReplay = (server) async {
            final first =
                connector.connectionAcknowledgements['bridge']!.length == 1;
            server.pushUpdate(session, {
              'sessionUpdate': 'tool_call',
              'toolCallId': 'shot',
              'title': 'Shot',
              'status': 'completed',
              'content': [
                {
                  'type': 'content',
                  'content': {
                    'type': 'image',
                    'mimeType': 'image/png',
                    'data': first ? data : '',
                    if (!first)
                      AcpLatePicture.field: {
                        'hash': sha256.convert(utf8.encode(data)).toString(),
                        'size': data.length,
                      },
                  },
                },
              ],
            });
            await replay(server);
          };
          AcpImageContent picture(AcpSessionManager manager) =>
              (stateOf(manager).timeline.entries
                              .whereType<AcpToolCallEntry>()
                              .single
                              .content
                              .single
                          as AcpToolContentBlock)
                      .content
                  as AcpImageContent;

          final manager = buildManagerWith(connector);
          final key = await open(manager);
          expect(picture(manager).latePicture, isNull);
          losesOutput(connector);
          await _pump();
          await manager.detachSession(key);
          await attach(manager);
          expect(connector.connectionAcknowledgements['bridge'], [0, 0]);
          expect(picture(manager).latePicture, isNotNull);
          await _waitUntil(() => picture(manager).data.isNotEmpty);
          expect(picture(manager).data, data);
        });

        test('reopens from its end when a reattach finds a gap', () async {
          final connector = bridge();
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          await manager.detachSession(key);
          final replay = connector.waitForReplay!;
          connector.waitForReplay = (server) async {
            if (connector.connectionAcknowledgements['bridge']!.last > 0) {
              losesOutput(connector);
              await _pump();
              server.pushUpdate(session, said(' then more'));
            }
            await replay(server);
          };
          expect(await attach(manager), isA<AcpSessionLaunchStarted>());
          expect(connector.connectionAcknowledgements['bridge'], [0, 40, 0]);
          final state = stateOf(manager);
          expect(textsOf(state), ['The end, attach 3']);
          expect(asked(connector), ['session/resume']);
          expect(state.status, AcpConnectionStatus.ready);
          expect(state.warning, isNull);
        });

        test('reopens from its end while the agent works', () async {
          final connector = bridge();
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          losesOutput(connector);
          await _pump();
          await manager.detachSession(key);
          connector.bridgeStatusInFlightTurnCount = 1;
          await attach(manager);
          expect(textsOf(stateOf(manager)), ['The end, attach 2']);
          expect(stateOf(manager).promptStatus, AcpPromptStatus.streaming);
          expect(asked(connector), isEmpty);
          connector.servers['bridge']!.pushUpdate(session, said(' and on'));
          connector.bridgeStatusInFlightTurnCount = 0;
          await _waitUntil(
            () => stateOf(manager).promptStatus == AcpPromptStatus.idle,
          );
          expect(textsOf(stateOf(manager)), ['The end, attach 2 and on']);
          expect(asked(connector), ['session/resume']);
        });

        for (final works in [true, false]) {
          test('keeps its old copy when the bridge has only a short part '
              'and the agent ${works ? 'works' : 'is idle'}', () async {
            final connector = bridge();
            final manager = buildManagerWith(connector);
            final key = await open(manager);
            losesOutput(connector);
            await _pump();
            await manager.detachSession(key);
            connector
              ..replayedBytes = 1024
              ..bridgeStatusInFlightTurnCount = works ? 1 : 0;
            final shown = <String>{};
            final changes = manager.states.listen(
              (_) => shown.add(textsOf(stateOf(manager)).join('|')),
            );
            expect(await attach(manager), isA<AcpSessionLaunchStarted>());
            await changes.cancel();
            expect(shown, {'The end, attach 1'});
            expect(connector.connectionAcknowledgements['bridge'], [0, 0, 40]);
            expect(stateOf(manager).status, AcpConnectionStatus.ready);
            expect(stateOf(manager).earlierMessages, AcpEarlierMessages.onHost);

            connector.servers['bridge']!.pushUpdate(session, said(' and on'));
            connector.bridgeStatusInFlightTurnCount = 0;
            await _waitUntil(
              () => stateOf(manager).promptStatus == AcpPromptStatus.idle,
            );
            await _pump();
            expect(textsOf(stateOf(manager)), ['The end, attach 1 and on']);
            expect(asked(connector), ['session/resume']);

            // The next time it is tried again.
            await manager.detachSession(key);
            connector.replayedBytes = 3 * 1024 * 1024;
            await attach(manager);
            expect(textsOf(stateOf(manager)), ['The end, attach 4']);
          });
        }

        test('keeps its old copy when the reopening is cut off', () async {
          final connector = bridge();
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          losesOutput(connector);
          await _pump();
          await manager.detachSession(key);

          final replay = connector.waitForReplay!;
          connector.waitForReplay = (server) async {
            await replay(server);
            await _pump();
            throw const MonkeyMuxAcpBridgeException(
              MonkeyMuxAcpBridgeErrorKind.sshChannel,
              'lost',
            );
          };
          final shown = <String>{};
          final changes = manager.states.listen(
            (_) => shown.add(textsOf(stateOf(manager)).join('|')),
          );
          expect(await attach(manager), isA<AcpSessionLaunchFailed>());
          await changes.cancel();
          expect(shown, {'The end, attach 1'});
          expect(textsOf(stateOf(manager)), ['The end, attach 1']);
          expect(stateOf(manager).status, AcpConnectionStatus.failed);

          connector.waitForReplay = replay;
          await attach(manager);
          expect(connector.connectionAcknowledgements['bridge'], [0, 0, 0]);
          expect(textsOf(stateOf(manager)), ['The end, attach 3']);
        });

        test('reopens from its end after a load was cut off', () async {
          final gate = Completer<void>();
          addTearDown(gate.complete);
          final connector = bridge(loadGate: gate.future);
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          manager.loadEarlierMessages(key);
          await _waitUntil(() => asked(connector).contains('session/load'));
          await manager.detachSession(
            key,
            reason: AcpDetachReason.connectionLost,
          );
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.onHost);
          await attach(manager);
          expect(asked(connector), ['session/resume']);
          expect(textsOf(stateOf(manager)), ['The end, attach 2']);
        });

        test(
          'is loaded again after a cut-off load when a prompt waits',
          () async {
            final gate = Completer<void>();
            final connector = bridge(loadGate: gate.future);
            final manager = buildManagerWith(connector);
            final key = await open(manager);
            manager.loadEarlierMessages(key);
            await _waitUntil(() => asked(connector).contains('session/load'));
            await manager.detachSession(
              key,
              reason: AcpDetachReason.connectionLost,
            );
            final waiting = manager.prompt(key, const [
              AcpTextContent('later'),
            ]);
            gate.complete();
            // The rest of what the first load replays.
            final replay = connector.waitForReplay!;
            connector.waitForReplay = (server) async {
              await replay(server);
              server.pushUpdate(session, said('The end, attach 1'));
            };
            await attach(manager);
            await waiting;
            expect(connector.connectionAcknowledgements['bridge'], [0, 40]);
            expect(asked(connector), ['session/load']);
            expect(textsOf(stateOf(manager)), ['All of it', 'later']);
          },
        );

        for (final (who, method) in [
          ('the host', kAcpHostPromptMethod),
          ('another device', kAcpPeerPromptMethod),
        ]) {
          test('shows what $who asked while it opened', () async {
            final gate = Completer<void>();
            final connector = bridge();
            final replay = connector.waitForReplay!;
            Map<String, Object?> asks(String text) => {
              'sessionId': session,
              'requestId': text,
              'prompt': [
                {'type': 'text', 'text': text},
              ],
            };
            connector.waitForReplay = (server) async {
              server.resumeGate = gate.future;
              await replay(server);
            };
            final manager = buildManagerWith(connector);
            final opened = open(manager);
            await _waitUntil(() => connector.servers.isNotEmpty);
            await _waitUntil(() => asked(connector).isNotEmpty);
            connector.servers['bridge']!
              ..pushNotification(method, asks('Go on'))
              ..pushNotification(method, asks('Never sent'))
              ..pushNotification(kAcpPeerPromptWithdrawnMethod, const {
                'sessionId': session,
                'requestId': 'Never sent',
              })
              ..pushUpdate(session, said('Going on'));
            await _pump();
            gate.complete();
            await opened;
            await _pump();
            expect(asked(connector), ['session/resume']);
            expect(textsOf(stateOf(manager)), [
              'The end, attach 1',
              'Go on',
              'Going on',
            ]);
            await _waitUntil(
              () => stateOf(manager).promptStatus == AcpPromptStatus.idle,
            );
          });
        }

        for (final (who, method) in [
          ('the host', kAcpHostPromptMethod),
          ('another device', kAcpPeerPromptMethod),
        ]) {
          for (final (outcome, brought, error) in [
            ('brought nothing', null, null),
            ('was refused', null, 'no'),
            ('brought it', 'Ask 19', null),
          ]) {
            test('shows what $who asked during a load that $outcome', () async {
              final gate = Completer<void>();
              final connector = bridge();
              final manager = buildManagerWith(connector);
              final key = await open(manager);
              final server = connector.servers['bridge']!
                ..replayTextOnLoad = null
                ..loadAnswerGate = gate.future
                ..loadErrorMessage = error;
              expect(manager.loadEarlierMessages(key), isTrue);
              await _waitUntil(() => asked(connector).contains('session/load'));
              for (var index = 0; index < 20; index++) {
                server.pushNotification(method, {
                  'sessionId': session,
                  'requestId': 'request-$index',
                  'prompt': [
                    {'type': 'text', 'text': 'Ask $index'},
                  ],
                });
              }
              if (brought != null) {
                server.pushUpdate(session, {
                  'sessionUpdate': 'user_message_chunk',
                  'content': {'type': 'text', 'text': brought},
                });
              }
              await _pump();
              gate.complete();
              await _waitUntil(
                () =>
                    stateOf(manager).earlierMessages !=
                    AcpEarlierMessages.loading,
              );
              await _pump();
              if (brought != null) {
                expect(textsOf(stateOf(manager)), [brought]);
                return;
              }
              expect(textsOf(stateOf(manager)), [
                'The end, attach 1',
                for (var index = 0; index < 20; index++) 'Ask $index',
              ]);
              // The agent never got the last one.
              server.pushNotification(kAcpPeerPromptWithdrawnMethod, const {
                'sessionId': session,
                'requestId': 'request-19',
              });
              await _pump();
              expect(textsOf(stateOf(manager)).last, 'Ask 18');
            });
          }
        }

        test(
          'shows all of the many prompts that came while it opened',
          () async {
            final connector = bridge();
            final replay = connector.waitForReplay!;
            connector.waitForReplay = (server) async {
              await replay(server);
              for (var index = 0; index < 20; index++) {
                server.pushNotification(kAcpHostPromptMethod, {
                  'sessionId': session,
                  'requestId': 'request-$index',
                  'prompt': [
                    {'type': 'text', 'text': 'Ask $index'},
                  ],
                });
              }
              // Taken back though it is no longer held.
              server.pushNotification(kAcpPeerPromptWithdrawnMethod, const {
                'sessionId': session,
                'requestId': 'request-1',
              });
            };
            final manager = buildManagerWith(connector);
            await open(manager);
            await _pump();
            expect(textsOf(stateOf(manager)), [
              'The end, attach 1',
              for (var index = 0; index < 20; index++)
                if (index != 1) 'Ask $index',
            ]);
          },
        );

        for (final (left, rest) in [
          ('most', large),
          ('little', const <Map<String, Object?>>[]),
        ]) {
          test(
            'is not loaded again when its load brought $left of it',
            () async {
              final gate = Completer<void>();
              final connector = bridge(alsoOnLoad: rest);
              final manager = buildManagerWith(connector);
              final key = await open(manager);
              connector.servers['bridge']!.loadAnswerGate = gate.future;
              manager.loadEarlierMessages(key);
              await _waitUntil(() => asked(connector).contains('session/load'));
              for (final status in [
                MonkeyMuxAcpTransportStatus.reconnecting,
                MonkeyMuxAcpTransportStatus.connected,
              ]) {
                connector
                    .statesFor('bridge')
                    .add(
                      MonkeyMuxAcpTransportState(
                        status: status,
                        bridgeId: 'bridge',
                        lastDeliveredSequence: 40,
                      ),
                    );
              }
              losesOutput(connector);
              await _pump();
              gate.complete();
              await _waitUntil(
                () =>
                    stateOf(manager).earlierMessages ==
                    AcpEarlierMessages.onHost,
              );
              await Future<void>.delayed(const Duration(milliseconds: 50));
              expect(asked(connector), ['session/resume', 'session/load']);
              expect(
                stateOf(manager).earlierMessages,
                AcpEarlierMessages.onHost,
              );
              expect(
                stateOf(manager).warning?.kind,
                AcpSessionErrorKind.replayOverflow,
              );
            },
          );
        }

        test('keeps a waiting prompt instead of reopening', () async {
          final connector = bridge();
          final manager = buildManagerWith(connector);
          final key = await open(manager);
          losesOutput(connector);
          await _pump();
          await manager.detachSession(key);
          final waiting = manager.prompt(key, const [AcpTextContent('later')]);
          await attach(manager);
          await waiting;
          expect(connector.connectionAcknowledgements['bridge'], [0, 40]);
          expect(asked(connector), isNot(contains('session/load')));
          expect(textsOf(stateOf(manager)), contains('later'));
        });

        test('opens from its end again after its memory was freed', () async {
          isPro = true;
          final connector = bridge();
          final manager = AcpSessionManager(
            connector: connector,
            recentSessions: recentSessions,
            isProUnlocked: () => isPro,
            diagnostics: const NoopDiagnosticsLogger(),
            detachedTurnPollInterval: const Duration(milliseconds: 10),
            maxDetachedTimelineBytes: 1,
          );
          addTearDown(manager.dispose);
          final key = await open(manager);
          await manager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/other',
          );
          await manager.detachSession(key);
          expect(textsOf(stateOf(manager)), isEmpty);
          await attach(manager);
          expect(asked(connector), ['session/resume']);
          expect(textsOf(stateOf(manager)), ['The end, attach 2']);
          expect(stateOf(manager).timeline.overflowed, isFalse);
          expect(stateOf(manager).earlierMessages, AcpEarlierMessages.onHost);
        });

        for (final whole in [true, false]) {
          test('that came whole and was freed opens from what the bridge sent, '
              'which is ${whole ? 'all of it' : 'its end'}', () async {
            isPro = true;
            final connector = bridge()..deliveredWholeConversation = true;
            final replay = connector.waitForReplay!;
            connector.waitForReplay = (server) async {
              for (final update in large) {
                server.pushUpdate(session, update);
              }
            };
            final manager = AcpSessionManager(
              connector: connector,
              recentSessions: recentSessions,
              isProUnlocked: () => isPro,
              diagnostics: const NoopDiagnosticsLogger(),
              detachedTurnPollInterval: const Duration(milliseconds: 10),
              maxDetachedTimelineBytes: 1,
            );
            addTearDown(manager.dispose);
            final key = await open(manager);
            expect(stateOf(manager).earlierMessages, AcpEarlierMessages.none);
            await manager.startNewSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.copilotCli,
              cwd: '/other',
            );
            await manager.detachSession(key);
            expect(textsOf(stateOf(manager)), isEmpty);
            connector
              ..deliveredWholeConversation = whole
              ..waitForReplay = replay;
            await attach(manager);
            expect(asked(connector), isNot(contains('session/load')));
            expect(textsOf(stateOf(manager)), ['The end, attach 2']);
            expect(
              stateOf(manager).earlierMessages,
              whole ? AcpEarlierMessages.none : AcpEarlierMessages.onHost,
            );
          });
        }
      });

      group('a history load built on a worker', () {
        AcpTimelineBuilder workerTimeline() =>
            AcpTimelineBuilder(recordTimestamps: false)..apply(
              AcpSessionUpdate.fromJson(const {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'Built on the worker'},
              }),
              createSnapshot: false,
            );

        Future<AcpSessionState> load(
          _FakeConnector connector, {
          required AcpTimelineBuilder? handedOver,
          int absorbedCount = 1,
          void Function(Map<Symbol, Object?> arguments)? onStart,
          void Function(AcpSessionManager manager)? onManager,
          FutureOr<void> Function(AcpHistoryChildHandler ask)? whileLoading,
        }) async {
          connector.availableBridges.add('replay-bridge');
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
                onStart?.call({
                  #sessionId: sessionId,
                  #loadRequestId: loadRequestId,
                  #maxFrameBytes: maxFrameBytes,
                  #childParents: childParents,
                });
                return _FakeHistoryLoad(() async {
                  await whileLoading?.call(onChildSession);
                  onTimeline(handedOver, absorbedCount);
                });
              };
          final loadManager = buildManagerWith(connector);
          onManager?.call(loadManager);
          final launched = await loadManager.reconnectSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            bridgeId: 'replay-bridge',
            acpSessionId: 'hist-session',
            cwd: '/repo',
          );
          final key = (launched as AcpSessionLaunchStarted).key;
          return loadManager.state.byKeyValue(key.value)!;
        }

        String text(AcpTimelineEntry entry) =>
            ((entry as AcpMessageEntry).content.single as AcpTextContent).text;

        test('becomes the transcript when the load ends', () async {
          Map<Symbol, Object?>? started;
          final state = await load(
            _FakeConnector(
              serverFactory: (_, _) => _FakeAcpServer(supportsResume: false),
            ),
            handedOver: workerTimeline(),
            onStart: (arguments) => started = arguments,
          );
          expect(started![#sessionId], 'hist-session');
          expect(started![#loadRequestId], isNotNull);
          expect(started![#maxFrameBytes], acpJsonRpcDefaultMaxFrameBytes);
          expect(state.timeline.entries.map(text), ['Built on the worker']);
          expect(state.status, AcpConnectionStatus.ready);
        });

        test('takes later output on this isolate', () async {
          final connector = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(supportsResume: false),
          );
          late AcpSessionManager loadManager;
          final state = await load(
            connector,
            handedOver: workerTimeline(),
            onManager: (created) => loadManager = created,
          );
          connector.servers['replay-bridge']!.pushUpdate('hist-session', {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'live-tool',
            'title': 'Live',
            'status': 'in_progress',
          });
          await _pump();
          final entries = loadManager.state
              .byKeyValue(state.key.value)!
              .timeline
              .entries;
          expect(entries, hasLength(2));
          expect(text(entries.first), 'Built on the worker');
          // Live output is timed, by the clock of the isolate that has the
          // timeline now.
          expect((entries.last as AcpToolCallEntry).startedAt, isNotNull);
        });

        test('takes the child sessions the worker asks about', () async {
          final connector = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(supportsResume: false),
          );
          late AcpSessionManager loadManager;
          final answers = <bool?>[];
          final handedOver = workerTimeline()
            ..apply(
              AcpSessionUpdate.fromJson(const {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'From the kid'},
              }),
              createSnapshot: false,
              childSessionId: 'kid',
            );
          final state = await load(
            connector,
            handedOver: handedOver,
            absorbedCount: 2,
            onManager: (created) => loadManager = created,
            whileLoading: (ask) async {
              answers.addAll([
                ask('hist-session', 'kid'),
                // Asked again after a reconnect.
                ask('hist-session', 'kid'),
                ask('kid', 'grandkid'),
                // Its own parent, another parent's child, a session it does
                // not own.
                ask('hist-session', 'hist-session'),
                ask('hist-session', 'grandkid'),
                ask('stranger', 'pet'),
              ]);
              // A child with a request already waiting: taking it writes
              // the permission's tool call, so the controller does that at
              // the announcement itself.
              connector.servers['replay-bridge']!.requestPermission(
                'waiting-kid',
                'ask-tool',
              );
              await _pump();
              answers.add(ask('hist-session', 'waiting-kid'));
            },
          );
          expect(answers, [true, true, true, false, false, false, null]);
          expect(
            loadManager.childWorkingDirectory(state.key, 'waiting-kid'),
            isNull,
          );
          final key = state.key;
          expect(loadManager.childWorkingDirectory(key, 'kid'), '/repo');
          expect(loadManager.childWorkingDirectory(key, 'grandkid'), '/repo');
          expect(loadManager.childWorkingDirectory(key, 'pet'), isNull);
          // History says nothing about what a child is doing now.
          expect(state.childStates, isEmpty);
          // The child's later output reaches this conversation.
          connector.servers['replay-bridge']!.pushUpdate('kid', {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'kid-tool',
            'title': 'Kid at work',
            'status': 'in_progress',
          });
          await _pump();
          final after = loadManager.state.byKeyValue(key.value)!;
          expect(after.liveTools.values.single.sessionId, 'kid');
        });

        test('fails the load when the worker is lost', () async {
          final connector =
              _FakeConnector(
                  serverFactory: (_, _) => _FakeAcpServer(
                    supportsResume: false,
                    replayUpdatesOnLoad: const [
                      {
                        'sessionUpdate': 'agent_message_chunk',
                        'content': {'type': 'text', 'text': 'Replayed here'},
                      },
                    ],
                  ),
                )
                ..availableBridges.add('replay-bridge')
                ..beginHistoryLoad = ({
                  required sessionId,
                  required loadRequestId,
                  required maxFrameBytes,
                  required childParents,
                  required toolCallDefaults,
                  required onTimeline,
                  required onChildSession,
                }) => _FakeHistoryLoad(() => onTimeline(null, 0));
          final loadManager = buildManagerWith(connector);
          final launched = await loadManager.reconnectSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            bridgeId: 'replay-bridge',
            acpSessionId: 'hist-session',
            cwd: '/repo',
          );
          // The replay that did arrive is not shown as the whole history.
          expect(
            launched,
            isA<AcpSessionLaunchFailed>().having(
              (failed) => failed.error.kind,
              'kind',
              AcpSessionErrorKind.transport,
            ),
          );
        });
      });

      test('debounces and bounds later session metadata in recents', () async {
        final key = await startCopilot();
        final title = List.filled(400, 'x').join();
        connector.servers[key.bridgeId]!.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'session_info_update',
          'title': title,
        });
        await _pump();
        await Future<void>.delayed(const Duration(milliseconds: 550));

        final recent = (await recentSessions.list()).firstWhere(
          (candidate) => candidate.key == key,
        );
        expect(recent.title, title.substring(0, 256));
        expect(
          recent.lastActivityAt.millisecondsSinceEpoch,
          manager.state
              .byKeyValue(key.value)!
              .lastActivityAt
              .millisecondsSinceEpoch,
        );
      });

      test('applies available-commands and config updates to state', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        final id = key.acpSessionId;
        server
          ..pushUpdate(id, {
            'sessionUpdate': 'available_commands_update',
            'availableCommands': [
              {'name': 'review', 'description': 'Review code'},
            ],
          })
          ..pushUpdate(id, {
            'sessionUpdate': 'usage_update',
            'used': 100,
            'size': 1000,
          });
        await _pump();
        final state = manager.state.byKeyValue(key.value)!;
        expect(state.availableCommands.single.name, 'review');
        expect(state.usage?.used, 100);
      });

      test('ignores updates addressed to other sessions', () async {
        final key = await startCopilot();
        connector.servers[key.bridgeId]!.pushUpdate('some-other-session', {
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': 'nope'},
        });
        await _pump();
        expect(manager.state.byKeyValue(key.value)!.timeline.isEmpty, isTrue);
      });
    });

    group('permissions', () {
      test('surfaces and resolves a pending permission', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        final requestId = server.requestPermission(key.acpSessionId, 't1');
        await _pump();
        final pending = manager.state.byKeyValue(key.value)!.pendingPermissions;
        expect(pending, hasLength(1));
        expect(pending.single.toolCallId, 't1');

        await manager.respondToPermission(
          key,
          pending.single.requestKey,
          'allow',
        );
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.pendingPermissions,
          isEmpty,
        );
        expect(server.permissionResponses[requestId], isNotNull);
      });

      test('shows tool details sent only in the permission request', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        final mergedTool = manager.states.firstWhere(
          (state) =>
              state
                  .byKeyValue(key.value)
                  ?.timeline
                  .entries
                  .whereType<AcpToolCallEntry>()
                  .any((entry) => entry.toolCallId == 'edit-1') ??
              false,
        );
        await pumpEventQueue();
        // No tool_call precedes the request; the details exist only here.
        server.pushServerRequest('session/request_permission', {
          'sessionId': key.acpSessionId,
          'toolCall': {
            'toolCallId': 'edit-1',
            'title': 'Edit main.dart',
            'kind': 'edit',
            'status': 'pending',
            'content': [
              {
                'type': 'diff',
                'path': '/work/lib/main.dart',
                'oldText': 'a',
                'newText': 'b',
              },
            ],
            'locations': [
              {'path': '/work/lib/main.dart', 'line': 3},
            ],
          },
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
          ],
        });
        final state = (await mergedTool.timeout(const Duration(seconds: 5)))
            .byKeyValue(key.value)!;

        final tool = state.timeline.entries
            .whereType<AcpToolCallEntry>()
            .singleWhere((entry) => entry.toolCallId == 'edit-1');
        expect(tool.title, 'Edit main.dart');
        expect(tool.toolKind, AcpToolKind.edit);
        expect(tool.content.whereType<AcpToolDiff>().single.newText, 'b');
        final pending = state.pendingPermissions.single;
        expect(pending.title, 'Edit main.dart');
        expect(pending.toolKind, AcpToolKind.edit);
        expect(pending.subject, '/work/lib/main.dart');

        // A later registry change for the same request merges nothing twice.
        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'edit-1',
          'status': 'in_progress',
        });
        await _pump();
        final entries = manager.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpToolCallEntry>()
            .where((entry) => entry.toolCallId == 'edit-1');
        expect(entries, hasLength(1));
        expect(entries.single.status, AcpToolStatus.inProgress);
      });

      final lines = [for (var i = 0; i < 9000; i++) 'line $i of this file'];
      final file = lines.join('\n');
      final edited = ([...lines]..[8990] = 'the new line').join('\n');
      for (final (name, oldText, newText, shown) in [
        ('an edit far down in a long file', file, edited, '+the new line'),
        ('a long new file', null, file, kAcpDiffCutNotice),
        (
          'one long line',
          'a' * 200000,
          '${'a' * 199999}b',
          RegExp(r'\+….*b\n'),
        ),
        (
          'a new file of one long line',
          null,
          'a' * 200000,
          '\n+${'a' * 100000}',
        ),
        (
          'a file too large to keep',
          file * 9,
          edited * 9,
          kAcpDiffLeftOutNotice,
        ),
      ]) {
        test('a request to allow $name says what changes', () async {
          final key = await startCopilot();
          connector.servers[key.bridgeId]!.pushServerRequest(
            'session/request_permission',
            {
              'sessionId': key.acpSessionId,
              'toolCall': {
                'toolCallId': 'edit-1',
                'title': 'Edit main.dart',
                'kind': 'edit',
                'status': 'pending',
                'content': [
                  {
                    'type': 'diff',
                    'path': '/work/lib/main.dart',
                    'oldText': oldText,
                    'newText': newText,
                  },
                ],
              },
              'options': [
                {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
              ],
            },
          );
          await _pump();
          final state = manager.state.byKeyValue(key.value)!;
          expect(state.pendingPermissions, hasLength(1));
          final card = mapAcpSessionTimeline(state)
              .whereType<presentation.AcpToolCallEntry>()
              .single
              .toolCall;
          expect('${card.diffs.single.unifiedDiff}\n', contains(shown));
          expect(card.diffs.single.path, '/work/lib/main.dart');
        });
      }
    });

    group('capability wiring', () {
      test('Antigravity Auto handles workspace edits but leaves command and MCP decisions to the agent', () async {
        final capableConnector = _FakeConnector(
          capabilityBinding: AcpHostCapabilityBinding(
            fileSystem: _FakeCapabilityFileSystem(),
            terminalExecutor: _FakeCapabilityTerminalExecutor(),
          ),
        );
        final target = buildManagerWith(capableConnector);
        final result = await target.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.antigravity,
          cwd: '/repo',
        );
        final key = (result as AcpSessionLaunchStarted).key;
        final server = capableConnector.servers[key.bridgeId]!
          ..configOptionsAnswer = [
            {
              'type': 'select',
              'id': 'mode',
              'category': 'mode',
              'name': 'Mode',
              'currentValue': 'auto',
              'options': [
                for (final mode in ['default', 'accept-edits', 'auto', 'plan'])
                  {'value': mode, 'name': mode},
              ],
            },
          ];
        await target.setConfigOption(key, configId: 'mode', value: 'auto');
        Object request(String kind, Map<String, Object?> input) =>
            server.pushServerRequest('session/request_permission', {
              'sessionId': key.acpSessionId,
              'toolCall': {
                'toolCallId': input.keys.first,
                'kind': kind,
                'rawInput': input,
              },
              'options': [
                {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
                {'optionId': 'deny', 'name': 'Deny', 'kind': 'reject_once'},
              ],
            });
        final edit = request('edit', {'Path': '/repo/file'});
        request('edit', {'path': '/repo/file', 'Path': '/outside/file'});
        request('edit', {'Path': '/repo/file', 'path': '/repo/another'});
        request('execute', {'CommandLine': 'command'});
        request('execute', {'ServerName': 'test', 'ToolName': 'write'});
        await _pump();
        expect(server.permissionResponses[edit], {
          'outcome': {'outcome': 'selected', 'optionId': 'allow'},
        });
        expect(
          target.state.byKeyValue(key.value)!.pendingPermissions,
          hasLength(4),
        );
      });

      test('routes fs/read_text_file through the resolved binding instead of '
          'leaving it unanswered', () async {
        final fileSystem = _FakeCapabilityFileSystem()
          ..files['/repo/a.txt'] = Uint8List.fromList(utf8.encode('hello'));
        final capableConnector = _FakeConnector(
          capabilityBinding: AcpHostCapabilityBinding(
            fileSystem: fileSystem,
            terminalExecutor: _FakeCapabilityTerminalExecutor(),
          ),
        );
        final capableManager = buildManagerWith(capableConnector);
        final result = await capableManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (result as AcpSessionLaunchStarted).key;
        final server = capableConnector.servers[key.bridgeId]!;

        final requestId = server.pushServerRequest('fs/read_text_file', {
          'sessionId': key.acpSessionId,
          'path': '/repo/a.txt',
        });
        await _pump();

        final response = server.permissionResponses[requestId];
        expect(response, isNotNull);
        expect((response! as Map)['content'], 'hello');
      });

      test(
        'declines fs/terminal requests safely when no binding is available',
        () async {
          final key = await startCopilot();
          final server = connector.servers[key.bridgeId]!;
          final requestId = server.pushServerRequest('fs/read_text_file', {
            'sessionId': key.acpSessionId,
            'path': '/repo/a.txt',
          });
          await _pump();
          final response = server.permissionResponses[requestId];
          expect(response, isNotNull);
          expect((response! as Map).containsKey('code'), isTrue);
        },
      );

      test('queues a pending write, surfaces it on session state, and '
          'approveWrite completes it', () async {
        final fileSystem = _FakeCapabilityFileSystem();
        final capableConnector = _FakeConnector(
          capabilityBinding: AcpHostCapabilityBinding(
            fileSystem: fileSystem,
            terminalExecutor: _FakeCapabilityTerminalExecutor(),
          ),
        );
        final capableManager = buildManagerWith(capableConnector);
        final result = await capableManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (result as AcpSessionLaunchStarted).key;
        final server = capableConnector.servers[key.bridgeId]!;

        final requestId = server.pushServerRequest('fs/write_text_file', {
          'sessionId': key.acpSessionId,
          'path': '/repo/new.txt',
          'content': 'written content',
        });
        await _pump();

        final pendingWrites = capableManager.state
            .byKeyValue(key.value)!
            .pendingWrites;
        expect(pendingWrites, hasLength(1));
        expect(pendingWrites.single.path, '/repo/new.txt');

        await capableManager.approveWrite(key, pendingWrites.single.requestKey);
        await _pump();

        expect(fileSystem.writes['/repo/new.txt'], 'written content');
        expect(
          capableManager.state.byKeyValue(key.value)!.pendingWrites,
          isEmpty,
        );
        // A successful write responds with a null JSON-RPC result, so check
        // presence rather than non-null.
        expect(server.permissionResponses.containsKey(requestId), isTrue);
      });

      test('asks about a chat only another device has open, whatever this '
          'device auto-approves', () async {
        final fileSystem = _FakeCapabilityFileSystem();
        final sharedConnector = _FakeConnector(
          capabilityBinding: AcpHostCapabilityBinding(
            fileSystem: fileSystem,
            terminalExecutor: _FakeCapabilityTerminalExecutor(),
          ),
        )..sharesAttach = true;
        final sharedManager = buildManagerWith(sharedConnector);
        final result = await sharedManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
          autoApprovePermissions: true,
        );
        final key = (result as AcpSessionLaunchStarted).key;
        final server = sharedConnector.servers[key.bridgeId]!;

        // Another device forked this chat and has the fork set to ask. The
        // bridge sends its permission request to every device, and may send
        // this one its file write.
        final theirPermission = server.requestPermission('their-fork', 't1');
        final theirWrite = server.pushServerRequest('fs/write_text_file', {
          'sessionId': 'their-fork',
          'path': '/repo/theirs.txt',
          'content': 'theirs',
        });
        await _pump();

        expect(server.permissionResponses, isNot(contains(theirPermission)));
        expect(server.permissionResponses, isNot(contains(theirWrite)));
        expect(fileSystem.writes, isEmpty);
        // This device does not have that chat open, so it shows neither.
        final state = sharedManager.state.byKeyValue(key.value)!;
        expect(state.pendingPermissions, isEmpty);
        expect(state.pendingWrites, isEmpty);

        // Its own chat still follows its own choice.
        final ownPermission = server.requestPermission(key.acpSessionId, 't2');
        final ownWrite = server.pushServerRequest('fs/write_text_file', {
          'sessionId': key.acpSessionId,
          'path': '/repo/mine.txt',
          'content': 'mine',
        });
        await _pump();

        expect(server.permissionResponses, contains(ownPermission));
        expect(server.permissionResponses, contains(ownWrite));
        expect(fileSystem.writes['/repo/mine.txt'], 'mine');
      });

      test('asks about a chat it detached while a fork keeps the connection, '
          'on a bridge other devices share', () async {
        isPro = true;
        for (final shares in [true, false]) {
          final fileSystem = _FakeCapabilityFileSystem();
          final custom = _FakeConnector(
            capabilityBinding: AcpHostCapabilityBinding(
              fileSystem: fileSystem,
              terminalExecutor: _FakeCapabilityTerminalExecutor(),
            ),
          )..sharesAttach = shares;
          final target = buildManagerWith(custom);
          final started = await target.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
            autoApprovePermissions: true,
          );
          final key = (started as AcpSessionLaunchStarted).key;
          final fork = await target.forkSession(key);
          final forkKey = (fork as AcpSessionLaunchStarted).key;
          final server = custom.servers[key.bridgeId]!;
          await target.detachSession(key);

          // Another device may have the detached chat open, set to ask.
          final permission = server.requestPermission(key.acpSessionId, 't1');
          final write = server.pushServerRequest('fs/write_text_file', {
            'sessionId': key.acpSessionId,
            'path': '/repo/detached.txt',
            'content': 'detached',
          });
          // The fork is still open here, and follows its own choice.
          final forkPermission = server.requestPermission(
            forkKey.acpSessionId,
            't2',
          );
          await _pump();

          expect(server.permissionResponses, contains(forkPermission));
          expect(
            server.permissionResponses,
            shares ? isNot(contains(permission)) : contains(permission),
          );
          expect(
            server.permissionResponses,
            shares ? isNot(contains(write)) : contains(write),
          );
          expect(fileSystem.writes.containsKey('/repo/detached.txt'), !shares);
          if (!shares) continue;

          // Both wait for the chat to be opened again, here or elsewhere.
          final reattached = await target.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          expect(reattached, isA<AcpSessionLaunchStarted>());
          await _pump();
          final state = target.state.byKeyValue(key.value)!;
          expect(state.pendingPermissions, hasLength(1));
          expect(state.pendingWrites, hasLength(1));
        }
      });

      test('a decision on a request another device answered does not answer '
          'the next request under its ID', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!
          .._pushPermission('reused', key.acpSessionId, 't1');
        await _pump();
        final stale = manager.state.byKeyValue(key.value)!.pendingPermissions;
        expect(stale, hasLength(1));

        // Another device answers it, and the agent uses the ID again for a
        // request with the same options before this card is redrawn.
        server.pushNotification('monkeyssh/peer/request_resolved', {
          'requestId': 'reused',
        });
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.pendingPermissions,
          isEmpty,
        );
        server._pushPermission('reused', key.acpSessionId, 't2');
        await _pump();
        final current = manager.state.byKeyValue(key.value)!.pendingPermissions;
        expect(current.single.toolCallId, 't2');

        await expectLater(
          manager.respondToPermission(key, stale.single.requestKey, 'allow'),
          throwsStateError,
        );
        expect(server.permissionResponses, isNot(contains('reused')));
        expect(
          manager.state.byKeyValue(key.value)!.pendingPermissions,
          hasLength(1),
        );

        await manager.respondToPermission(
          key,
          current.single.requestKey,
          'allow',
        );
        expect(server.permissionResponses, contains('reused'));
      });

      test(
        'rejectWrite declines without writing and clears the pending state',
        () async {
          final fileSystem = _FakeCapabilityFileSystem();
          final capableConnector = _FakeConnector(
            capabilityBinding: AcpHostCapabilityBinding(
              fileSystem: fileSystem,
              terminalExecutor: _FakeCapabilityTerminalExecutor(),
            ),
          );
          final capableManager = buildManagerWith(capableConnector);
          final result = await capableManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          final key = (result as AcpSessionLaunchStarted).key;

          capableConnector.servers[key.bridgeId]!.pushServerRequest(
            'fs/write_text_file',
            {
              'sessionId': key.acpSessionId,
              'path': '/repo/new.txt',
              'content': 'nope',
            },
          );
          await _pump();
          final requestKey = capableManager.state
              .byKeyValue(key.value)!
              .pendingWrites
              .single
              .requestKey;

          await capableManager.rejectWrite(key, requestKey);
          await _pump();

          expect(fileSystem.writes, isEmpty);
          expect(
            capableManager.state.byKeyValue(key.value)!.pendingWrites,
            isEmpty,
          );
        },
      );

      test('detaching locally leaves a pending permission unanswered so it can '
          'be replayed and answered after reconnect', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        final requestId = server.requestPermission(key.acpSessionId, 't1');
        await _pump();

        await manager.detachSession(key);
        await _pump();

        // A soft/local detach must never answer the request on the agent's
        // behalf: the remote bridge keeps it pending until a real decision.
        expect(server.permissionResponses[requestId], isNull);
      });

      test(
        'live attach mirrors a permission replayed after capability rebind',
        () async {
          var connectionCount = 0;

          final replayConnector = _FakeConnector(
            serverFactory: (_, _) {
              connectionCount++;
              return _FakeAcpServer(
                permissionIdOnResume: connectionCount > 1
                    ? 'replayed-on-attach'
                    : null,
              );
            },
          );
          final replayManager = buildManagerWith(replayConnector);
          final started = await replayManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          await replayManager.detachSession(key);
          final result = await replayManager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          expect(result, isA<AcpSessionLaunchStarted>());
          await _pump();

          final pending = replayManager.state
              .byKeyValue(key.value)!
              .pendingPermissions;
          expect(pending, hasLength(1));
          expect(pending.single.toolCallId, 'replayed-tool');
        },
      );

      test('explicit stop cancels an unanswered pending permission because no '
          'one will ever answer it', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        final requestId = server.requestPermission(key.acpSessionId, 't1');
        await _pump();

        await manager.stopSession(key);
        await _pump();

        expect(server.permissionResponses[requestId], isNotNull);
      });

      test('detach then reconnect keeps a pending permission visible without '
          'requiring the agent to replay it (the registry is carried over, not '
          'recreated empty)', () async {
        final key = await startCopilot();
        connector.servers[key.bridgeId]!.requestPermission(
          key.acpSessionId,
          't1',
        );
        await _pump();
        final pendingBefore = manager.state
            .byKeyValue(key.value)!
            .pendingPermissions;
        expect(pendingBefore, hasLength(1));
        final requestKey = pendingBefore.single.requestKey;

        await manager.detachSession(key);
        await _pump();
        // Detaching alone must never drop a still-pending decision.
        expect(
          manager.state.byKeyValue(key.value)!.pendingPermissions,
          hasLength(1),
        );

        final reconnectResult = await manager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        expect(reconnectResult, isA<AcpSessionLaunchStarted>());
        await _pump();

        // A live bridge reattach intentionally calls neither session/resume nor
        // session/load. The pending permission is still visible here purely
        // because the capability registry was
        // carried over into the new attachment, not recreated empty.
        final pendingAfter = manager.state
            .byKeyValue(key.value)!
            .pendingPermissions;
        expect(pendingAfter, hasLength(1));
        expect(pendingAfter.single.requestKey, requestKey);
        expect(pendingAfter.single.toolCallId, 't1');
      });

      test('detach then reconnect keeps a pending write visible without '
          'requiring the agent to replay it', () async {
        final fileSystem = _FakeCapabilityFileSystem();
        final capableConnector = _FakeConnector(
          capabilityBinding: AcpHostCapabilityBinding(
            fileSystem: fileSystem,
            terminalExecutor: _FakeCapabilityTerminalExecutor(),
          ),
        );
        final capableManager = buildManagerWith(capableConnector);
        final result = await capableManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (result as AcpSessionLaunchStarted).key;
        capableConnector.servers[key.bridgeId]!.pushServerRequest(
          'fs/write_text_file',
          {
            'sessionId': key.acpSessionId,
            'path': '/repo/new.txt',
            'content': 'pending content',
          },
        );
        await _pump();
        expect(
          capableManager.state.byKeyValue(key.value)!.pendingWrites,
          hasLength(1),
        );

        await capableManager.detachSession(key);
        await expectLater(
          capableManager.approveWrite(
            key,
            capableManager.state
                .byKeyValue(key.value)!
                .pendingWrites
                .single
                .requestKey,
          ),
          throwsA(isA<AcpConnectionClosedException>()),
        );
        expect(fileSystem.writes, isEmpty);
        await capableManager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        await _pump();

        final pendingWrites = capableManager.state
            .byKeyValue(key.value)!
            .pendingWrites;
        expect(pendingWrites, hasLength(1));
        expect(pendingWrites.single.path, '/repo/new.txt');

        await capableManager.approveWrite(key, pendingWrites.single.requestKey);
        expect(fileSystem.writes, {'/repo/new.txt': 'pending content'});
        expect(
          capableConnector.servers[key.bridgeId]!.permissionResponses,
          hasLength(1),
        );
        expect(
          capableManager.state.byKeyValue(key.value)!.pendingWrites,
          isEmpty,
        );
      });

      // A bridge goes on where the last connection ended. It does not send a
      // request again that it had delivered; see writeClientReplay in
      // acp_bridge.go.
      group('a request from before the connection was lost', () {
        late AcpSessionKey key;
        late Object first;
        late Object second;

        _FakeAcpServer server() => connector.servers[key.bridgeId]!;
        List<AcpPendingPermission> cards() =>
            manager.state.byKeyValue(key.value)!.pendingPermissions;
        Object? selected(String option) => {
          'outcome': {'outcome': 'selected', 'optionId': option},
        };

        setUp(() async {
          key = await startCopilot();
          first = server().requestPermission(key.acpSessionId, 't1');
          second = server().requestPermission(key.acpSessionId, 't2');
          await _pump();
          expect(cards(), hasLength(2));
          await manager.detachSession(
            key,
            reason: AcpDetachReason.connectionLost,
          );
        });

        Future<void> reattach() async {
          final result = await manager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          expect(result, isA<AcpSessionLaunchStarted>());
          await _pump();
        }

        test('is answered through the next one', () async {
          final [one, two] = cards();
          await reattach();
          expect(server().permissionResponses, isEmpty);
          await manager.respondToPermission(key, two.requestKey, 'deny');
          await manager.respondToPermission(key, one.requestKey, 'allow');
          expect(server().permissionResponses, {
            second: selected('deny'),
            first: selected('allow'),
          });
          expect(cards(), isEmpty);
        });

        test('keeps its card when it is answered while the connection is '
            'gone', () async {
          final [one, two] = cards();
          await expectLater(
            manager.respondToPermission(key, one.requestKey, 'allow'),
            throwsA(isA<AcpConnectionClosedException>()),
          );
          await expectLater(
            manager.cancelPermission(key, two.requestKey),
            throwsA(isA<AcpConnectionClosedException>()),
          );
          expect(cards().map((card) => card.requestKey), [
            one.requestKey,
            two.requestKey,
          ]);
          await reattach();
          await manager.respondToPermission(key, one.requestKey, 'allow');
          expect(server().permissionResponses, {first: selected('allow')});
          expect(cards().single.requestKey, two.requestKey);
        });

        test('loses its card when another device answered it or the agent '
            'took it back', () async {
          final [one, two] = cards();
          await reattach();
          server()
            ..pushNotification(kAcpPeerRequestResolvedMethod, {
              'requestId': first,
            })
            ..pushNotification(acpCancelRequestMethod, {'requestId': second});
          await _pump();
          expect(cards(), isEmpty);
          // The helper drops the answer to a request that was taken back.
          expect(server().permissionResponses.keys, [second]);
          for (final card in [one, two]) {
            await expectLater(
              manager.respondToPermission(key, card.requestKey, 'allow'),
              throwsStateError,
            );
          }
          expect(server().permissionResponses.keys, [second]);
        });

        test('keeps its one card when the bridge does send it again', () async {
          final [one, two] = cards();
          await reattach();
          server()._pushPermission('$first', key.acpSessionId, 't1');
          await _pump();
          expect(cards().map((card) => card.requestKey), [
            one.requestKey,
            two.requestKey,
          ]);
          await manager.respondToPermission(key, one.requestKey, 'allow');
          expect(server().permissionResponses, {first: selected('allow')});
        });
      });

      test(
        'stopping one forked session cancels only that session\'s pending '
        'permission, leaving the sibling fork and the shared bridge untouched',
        () async {
          isPro = true;
          final key = await startCopilot();
          final forkResult = await manager.forkSession(key);
          final forkKey = (forkResult as AcpSessionLaunchStarted).key;
          expect(forkKey.bridgeId, key.bridgeId);

          final server = connector.servers[key.bridgeId]!;
          final originalRequestId = server.requestPermission(
            key.acpSessionId,
            't-original',
          );
          server.requestPermission(forkKey.acpSessionId, 't-fork');
          await _pump();
          expect(
            manager.state.byKeyValue(key.value)!.pendingPermissions,
            hasLength(1),
          );
          expect(
            manager.state.byKeyValue(forkKey.value)!.pendingPermissions,
            hasLength(1),
          );

          await manager.stopSession(key);
          await _pump();

          // The original session is gone and its pending permission was
          // cancelled (answered) even though the fork keeps the bridge alive.
          expect(manager.state.byKeyValue(key.value), isNull);
          expect(server.permissionResponses[originalRequestId], isNotNull);
          // The fork's own pending permission and the shared bridge are both
          // untouched.
          expect(
            manager.state.byKeyValue(forkKey.value)!.pendingPermissions,
            hasLength(1),
          );
          expect(connector.stoppedBridges, isEmpty);
        },
      );
    });

    group('resume in place', () {
      _FakeConnector resumeConnector({
        bool supportsLoad = true,
        bool supportsResume = false,
        String? loadErrorMessage,
        List<Map<String, Object?>>? storedSessions,
        Future<void>? loadResponseGate,
        String? permissionIdOnLoad,
      }) => _FakeConnector(
        serverFactory: (_, _) => _FakeAcpServer(
          supportsLoad: supportsLoad,
          supportsResume: supportsResume,
          replayTextOnLoad: 'Earlier answer',
          loadErrorMessage: loadErrorMessage,
          storedSessions: storedSessions,
          loadResponseGate: loadResponseGate,
          permissionIdOnLoad: permissionIdOnLoad,
        ),
      );

      Future<AcpSessionKey> start(AcpSessionManager target) async {
        final result = await target.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        return (result as AcpSessionLaunchStarted).key;
      }

      test('loads the stored session on the same bridge and replaces the '
          'current one', () async {
        final custom = resumeConnector(supportsResume: true);
        final target = buildManagerWith(custom);
        final key = await start(target);
        final server = custom.servers[key.bridgeId]!;

        final result = await target.resumeSessionInPlace(
          key,
          acpSessionId: 'stored-1',
          cwd: '/other',
          title: 'Fix the parser',
        );
        await _pump();

        final resumed = (result as AcpSessionLaunchStarted).key;
        expect(resumed.bridgeId, key.bridgeId);
        expect(resumed.acpSessionId, 'stored-1');
        // History comes from session/load even though the agent also
        // advertises resume, which may acknowledge without replaying.
        expect(server.loadRequests, [('stored-1', '/other')]);
        expect(server.methods, isNot(contains('session/resume')));
        expect(custom.startedBridges, hasLength(1));
        expect(custom.stoppedBridges, isEmpty);
        expect(server.closedSessions, [key.acpSessionId]);

        expect(target.state.byKeyValue(key.value), isNull);
        final state = target.state.byKeyValue(resumed.value)!;
        expect(state.isLive, isTrue);
        expect(state.cwd, '/other');
        expect(state.title, 'Fix the parser');
        expect(target.state.selectedKey, resumed.value);
        final message = state.timeline.entries
            .whereType<AcpMessageEntry>()
            .single;
        expect(
          (message.content.single as AcpTextContent).text,
          'Earlier answer',
        );
        expect(target.state.liveSessionKeyValues, {resumed.value});

        // The resumed session accepts prompts on the shared bridge.
        final prompt = await target.prompt(resumed, const [
          AcpTextContent('continue'),
        ]);
        expect(prompt.stopReason, AcpStopReason.endTurn);
      });

      test('takes no prompt while the stored session loads', () async {
        final gate = Completer<void>();
        final custom = resumeConnector(loadResponseGate: gate.future);
        final target = buildManagerWith(custom);
        final key = await start(target);
        final server = custom.servers[key.bridgeId]!;

        final resuming = target.resumeSessionInPlace(
          key,
          acpSessionId: 'stored-1',
        );
        await _pump();

        // Loading another conversation keeps this bridge, so a close
        // from another device still applies to the open chat.
        expect(target.isReplacingBridge(key), isFalse);
        // A turn started now would be cut off by the handoff.
        await expectLater(
          target.prompt(key, const [AcpTextContent('too early')]),
          throwsA(isA<AcpPromptNotSentException>()),
        );
        expect(server.methods, isNot(contains('session/prompt')));

        gate.complete();
        expect(await resuming, isA<AcpSessionLaunchStarted>());
      });

      test('shows an approval the loading session asks for on the open '
          'chat', () async {
        final gate = Completer<void>();
        final custom = resumeConnector(
          loadResponseGate: gate.future,
          permissionIdOnLoad: 'perm-load',
        );
        final target = buildManagerWith(custom);
        final key = await start(target);
        final server = custom.servers[key.bridgeId]!;

        final resuming = target.resumeSessionInPlace(
          key,
          acpSessionId: 'stored-1',
        );
        await _pump();

        // The load cannot finish until the user answers, and the open chat is
        // the only one on screen.
        final pending = target.state.byKeyValue(key.value)!.pendingPermissions;
        expect(pending, hasLength(1));
        expect(pending.single.sessionId, 'stored-1');

        // The answer goes through the open chat's key. This fake holds its
        // write of the load request until the gate opens and writes are
        // sent in order, so the answer is delivered once the gate opens.
        final answering = target.respondToPermission(
          key,
          pending.single.requestKey,
          'allow',
        );
        gate.complete();
        await answering;
        final resumed = (await resuming as AcpSessionLaunchStarted).key;
        await _pump();
        expect(server.permissionResponses, contains('perm-load'));
        expect(
          target.state.byKeyValue(resumed.value)!.pendingPermissions,
          isEmpty,
        );
      });

      test('asks before approving when the open chat was switched from '
          'auto-approve to ask', () async {
        final gate = Completer<void>();
        final custom = resumeConnector(
          loadResponseGate: gate.future,
          permissionIdOnLoad: 'perm-load',
        );
        final target = buildManagerWith(custom);
        // The bridge starts in auto-approve; the user then switches to ask.
        final started = await target.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
          autoApprovePermissions: true,
        );
        final key = (started as AcpSessionLaunchStarted).key;
        await target.setAutoApprovePermissions(key, enabled: false);
        final server = custom.servers[key.bridgeId]!;

        final resuming = target.resumeSessionInPlace(
          key,
          acpSessionId: 'stored-1',
        );
        await _pump();

        // The stored session follows the chat's current choice, not the
        // policy the bridge started with.
        expect(server.permissionResponses, isEmpty);
        final pending = target.state.byKeyValue(key.value)!.pendingPermissions;
        expect(pending, hasLength(1));

        final answering = target.respondToPermission(
          key,
          pending.single.requestKey,
          'deny',
        );
        gate.complete();
        await answering;
        expect(await resuming, isA<AcpSessionLaunchStarted>());
      });

      test('a switch to ask made while the session loads applies to '
          'it', () async {
        final gate = Completer<void>();
        final custom = resumeConnector(loadResponseGate: gate.future);
        final target = buildManagerWith(custom);
        final started = await target.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
          autoApprovePermissions: true,
        );
        final key = (started as AcpSessionLaunchStarted).key;
        final server = custom.servers[key.bridgeId]!;

        final resuming = target.resumeSessionInPlace(
          key,
          acpSessionId: 'stored-1',
        );
        await _pump();
        await target.setAutoApprovePermissions(key, enabled: false);
        server.requestPermission('stored-1', 'tool-late');
        await _pump();

        expect(server.permissionResponses, isEmpty);
        final pending = target.state.byKeyValue(key.value)!.pendingPermissions;
        expect(pending, hasLength(1));

        final answering = target.respondToPermission(
          key,
          pending.single.requestKey,
          'deny',
        );
        gate.complete();
        await answering;
        final resumed = (await resuming as AcpSessionLaunchStarted).key;
        expect(
          target.state.byKeyValue(resumed.value)!.autoApprovePermissions,
          isFalse,
        );
      });

      test(
        'a failed load leaves no trace of its approval on the open chat',
        () async {
          final custom = resumeConnector(
            loadErrorMessage: 'No such session',
            permissionIdOnLoad: 'perm-load',
          );
          final target = buildManagerWith(custom);
          final key = await start(target);

          final result = await target.resumeSessionInPlace(
            key,
            acpSessionId: 'missing',
          );
          await _pump();

          expect(result, isA<AcpSessionLaunchFailed>());
          final state = target.state.byKeyValue(key.value)!;
          expect(state.pendingPermissions, isEmpty);
          expect(state.timeline.entries.whereType<AcpToolCallEntry>(), isEmpty);
        },
      );

      test('hands over without waiting for the replaced session to '
          'close', () async {
        final custom = resumeConnector();
        final target = buildManagerWith(custom);
        final key = await start(target);
        final server = custom.servers[key.bridgeId]!..holdClose = true;

        final result = await target
            .resumeSessionInPlace(key, acpSessionId: 'stored-1')
            .timeout(const Duration(seconds: 5));

        expect(result, isA<AcpSessionLaunchStarted>());
        await _pump();
        expect(server.closedSessions, [key.acpSessionId]);
      });

      test('keeps the current session when the load fails', () async {
        final custom = resumeConnector(loadErrorMessage: 'No such session');
        final target = buildManagerWith(custom);
        final key = await start(target);

        final result = await target.resumeSessionInPlace(
          key,
          acpSessionId: 'missing',
        );
        await _pump();

        expect(result, isA<AcpSessionLaunchFailed>());
        expect(custom.stoppedBridges, isEmpty);
        expect(custom.servers[key.bridgeId]!.closedSessions, isEmpty);
        final state = target.state.byKeyValue(key.value)!;
        expect(state.isLive, isTrue);
        expect(target.state.selectedKey, key.value);
        final prompt = await target.prompt(key, const [AcpTextContent('hi')]);
        expect(prompt.stopReason, AcpStopReason.endTurn);
      });

      test('refuses while a turn is running', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!..holdPrompts = true;
        final pending = manager.prompt(key, const [AcpTextContent('work')]);
        await _pump();

        final result = await manager.resumeSessionInPlace(
          key,
          acpSessionId: 'stored-1',
        );

        expect(
          (result as AcpSessionLaunchFailed).error.message,
          contains('Stop the current turn'),
        );
        expect(server.loadRequests, isEmpty);
        server.completeNextPrompt();
        await pending;
      });

      test('refuses an agent that can neither load nor resume', () async {
        final custom = resumeConnector(supportsLoad: false);
        final target = buildManagerWith(custom);
        final key = await start(target);

        final result = await target.resumeSessionInPlace(
          key,
          acpSessionId: 'stored-1',
        );

        expect(
          (result as AcpSessionLaunchFailed).error.kind,
          AcpSessionErrorKind.unsupportedCapability,
        );
        expect(target.state.byKeyValue(key.value)!.isLive, isTrue);
      });

      test('falls back to session/resume when the agent cannot load', () async {
        final custom = resumeConnector(
          supportsLoad: false,
          supportsResume: true,
        );
        final target = buildManagerWith(custom);
        final key = await start(target);

        final result = await target.resumeSessionInPlace(
          key,
          acpSessionId: 'stored-1',
        );

        expect(
          (result as AcpSessionLaunchStarted).key.acpSessionId,
          'stored-1',
        );
        expect(
          custom.servers[key.bridgeId]!.methods,
          contains('session/resume'),
        );
      });

      test('selects a stored session that is already open instead of loading '
          'it twice', () async {
        isPro = true;
        // Each fake agent numbers its sessions from one, so a fork gives the
        // first bridge a session id the second bridge does not also use.
        final first = await startCopilot();
        final open =
            (await manager.forkSession(first) as AcpSessionLaunchStarted).key;
        final second = await startCopilot();
        expect(open.acpSessionId, isNot(second.acpSessionId));

        final result = await manager.resumeSessionInPlace(
          second,
          acpSessionId: open.acpSessionId,
        );

        expect((result as AcpSessionLaunchStarted).key, open);
        expect(connector.servers[second.bridgeId]!.loadRequests, isEmpty);
        expect(manager.state.byKeyValue(second.value)!.isLive, isTrue);
        expect(manager.state.selectedKey, open.value);
      });

      test('resuming the current session is a no-op', () async {
        final key = await startCopilot();
        final result = await manager.resumeSessionInPlace(
          key,
          acpSessionId: key.acpSessionId,
        );
        expect((result as AcpSessionLaunchStarted).key, key);
        expect(connector.servers[key.bridgeId]!.loadRequests, isEmpty);
      });

      test('lists the agent\'s stored sessions for the folder, then all of '
          'them when the folder has none', () async {
        final custom = resumeConnector(
          storedSessions: [
            {'sessionId': 'a', 'cwd': '/repo', 'title': 'In repo'},
            {'sessionId': 'b', 'cwd': '/elsewhere', 'title': 'Elsewhere'},
          ],
        );
        final target = buildManagerWith(custom);
        final key = await start(target);
        final server = custom.servers[key.bridgeId]!;

        final scoped = await target.listStoredSessions(
          key,
          max: 10,
          cwd: '/repo',
        );
        expect([for (final session in scoped) session.sessionId], ['a']);

        final unscoped = await target.listStoredSessions(
          key,
          max: 10,
          cwd: '/nowhere',
        );
        expect([for (final session in unscoped) session.sessionId], ['a', 'b']);
        expect(server.listedCwds, ['/repo', '/nowhere', null]);
      });

      test(
        'reports a pending continuation at the stored session page limit',
        () async {
          const limit = AcpSessionManager.maxStoredSessions;
          final custom = resumeConnector(
            storedSessions: [
              for (var i = 0; i <= limit; i++)
                {'sessionId': 's$i', 'cwd': '/repo'},
            ],
          );
          final target = buildManagerWith(custom);
          final key = await start(target);
          var incomplete = false;
          final rows = await target.listStoredSessions(
            key,
            max: limit + 1,
            onPageLimitReached: () => incomplete = true,
          );
          expect(rows, hasLength(limit));
          expect(incomplete, isTrue);
        },
      );

      test('listing fails when the agent does not list sessions', () async {
        final key = await startCopilot();
        await expectLater(
          manager.listStoredSessions(key, max: 10),
          throwsA(isA<AcpUnsupportedCapabilityException>()),
        );
      });
    });

    group('prompt lifecycle', () {
      test('a model chosen while a turn runs stays chosen until the agent '
          'applies it', () async {
        List<Map<String, Object?>> options(String model) => [
          {
            'type': 'select',
            'id': 'model',
            'name': 'Model',
            'category': 'model',
            'currentValue': model,
            'options': [
              {'value': 'haiku', 'name': 'Haiku'},
              {'value': 'sonnet', 'name': 'Sonnet'},
            ],
          },
        ];
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!
          ..holdPrompts = true
          // The agent accepts the change and answers with the model the
          // running turn still uses.
          ..configOptionsAnswer = options('haiku');
        String model() =>
            (manager.state.byKeyValue(key.value)!.configOptions.single
                    as AcpSelectConfigOption)
                .currentValue;
        Set<String> deferred() =>
            manager.state.byKeyValue(key.value)!.deferredConfigOptionIds;

        // With no turn running, what the agent answers is what is in force.
        await manager.setConfigOption(key, configId: 'model', value: 'sonnet');
        expect(model(), 'haiku');
        expect(deferred(), isEmpty);

        final turn = manager.prompt(key, const [AcpTextContent('work')]);
        await _pump();
        await manager.setConfigOption(key, configId: 'model', value: 'sonnet');
        expect(model(), 'sonnet');
        expect(deferred(), {'model'});

        // Another report during the turn still lists the old model.
        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': options('haiku'),
        });
        await _pump();
        expect(model(), 'sonnet');
        expect(deferred(), {'model'});

        // So does what the bridge tells every device the agent answered
        // the change with.
        server.pushNotification(kAcpBridgeSessionSetupMethod, {
          'sessionId': key.acpSessionId,
          'configOptions': options('haiku'),
        });
        await _pump();
        expect(model(), 'sonnet');
        expect(deferred(), {'model'});

        // The turn it waited for ends: the choice is in force.
        server.completeNextPrompt();
        await turn;
        expect(model(), 'sonnet');
        expect(deferred(), isEmpty);

        // An agent that reports the new model during the turn has applied it.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'config_option_update',
            'configOptions': options('sonnet'),
          })
          ..configOptionsAnswer = options('sonnet');
        final next = manager.prompt(key, const [AcpTextContent('more')]);
        await _pump();
        await manager.setConfigOption(key, configId: 'model', value: 'haiku');
        expect(deferred(), {'model'});
        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': options('haiku'),
        });
        await _pump();
        expect(model(), 'haiku');
        expect(deferred(), isEmpty);

        // The bridge's word that the agent now runs the model chosen ends
        // the wait too, and one that names no options changes nothing.
        server.configOptionsAnswer = options('haiku');
        await manager.setConfigOption(key, configId: 'model', value: 'sonnet');
        expect(deferred(), {'model'});
        server.pushNotification(kAcpBridgeSessionSetupMethod, {
          'sessionId': key.acpSessionId,
        });
        await _pump();
        expect(model(), 'sonnet');
        expect(deferred(), {'model'});
        server.pushNotification(kAcpBridgeSessionSetupMethod, {
          'sessionId': key.acpSessionId,
          'configOptions': options('sonnet'),
        });
        await _pump();
        expect(model(), 'sonnet');
        expect(deferred(), isEmpty);
        server.completeNextPrompt();
        await next;
      });

      test('a model another device chose while a turn runs replaces the one '
          'chosen here', () async {
        List<Map<String, Object?>> options(String model) => [
          {
            'type': 'select',
            'id': 'model',
            'name': 'Model',
            'category': 'model',
            'currentValue': model,
            'options': [
              {'value': 'haiku', 'name': 'Haiku'},
              {'value': 'sonnet', 'name': 'Sonnet'},
              {'value': 'opus', 'name': 'Opus'},
            ],
          },
        ];
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!
          ..holdPrompts = true
          ..configOptionsAnswer = options('haiku');
        String model() =>
            (manager.state.byKeyValue(key.value)!.configOptions.single
                    as AcpSelectConfigOption)
                .currentValue;
        Set<String> deferred() =>
            manager.state.byKeyValue(key.value)!.deferredConfigOptionIds;
        // The bridge passes on the agent's answer to the other device's
        // change, and names the change.
        Future<void> otherDeviceChose(
          Object? value, {
          String answered = 'haiku',
        }) {
          server.pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'config_option_update',
            'configOptions': options(answered),
            '_meta': {
              'monkeyssh': {
                'requestedConfig': {'configId': 'model', 'value': value},
              },
            },
          });
          return _pump();
        }

        // With no turn running, what the agent answered is in force.
        await otherDeviceChose('opus');
        expect(model(), 'haiku');
        expect(deferred(), isEmpty);

        final turn = manager.prompt(key, const [AcpTextContent('work')]);
        await _pump();
        await manager.setConfigOption(key, configId: 'model', value: 'sonnet');
        expect(model(), 'sonnet');

        // The agent answers the other device with the model the turn still
        // uses. That choice is the one waiting now.
        await otherDeviceChose('opus');
        expect(model(), 'opus');
        expect(deferred(), {'model'});

        // The agent applies it as the turn ends, and this device agrees.
        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': options('opus'),
        });
        await _pump();
        expect(model(), 'opus');
        expect(deferred(), isEmpty);
        server.completeNextPrompt();
        await turn;
        expect(model(), 'opus');

        // A choice the agent applied at once ends the wait for one made
        // here, and a name that is no choice is not taken for one.
        final next = manager.prompt(key, const [AcpTextContent('more')]);
        await _pump();
        await manager.setConfigOption(key, configId: 'model', value: 'sonnet');
        expect(deferred(), {'model'});
        await otherDeviceChose(null);
        expect(model(), 'sonnet');
        expect(deferred(), {'model'});
        await otherDeviceChose('opus', answered: 'opus');
        expect(model(), 'opus');
        expect(deferred(), isEmpty);
        server.completeNextPrompt();
        await next;

        // A report that names no change, as an older bridge sends, gives
        // the setting a third value: neither the choice made here nor the
        // model that choice replaced. Something else changed it, and the
        // report is what is in force.
        server.configOptionsAnswer = options('opus');
        final last = manager.prompt(key, const [AcpTextContent('again')]);
        await _pump();
        await manager.setConfigOption(key, configId: 'model', value: 'sonnet');
        expect(model(), 'sonnet');
        expect(deferred(), {'model'});
        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': options('haiku'),
        });
        await _pump();
        expect(model(), 'haiku');
        expect(deferred(), isEmpty);
        server.completeNextPrompt();
        await last;
        expect(model(), 'haiku');

        // Choosing the model the turn already uses ends the wait for
        // another, and so does an agent that stops offering the one chosen.
        server.configOptionsAnswer = options('haiku');
        final back = manager.prompt(key, const [AcpTextContent('back')]);
        await _pump();
        await manager.setConfigOption(key, configId: 'model', value: 'sonnet');
        expect(deferred(), {'model'});
        await manager.setConfigOption(key, configId: 'model', value: 'haiku');
        expect(model(), 'haiku');
        expect(deferred(), isEmpty);

        await manager.setConfigOption(key, configId: 'model', value: 'sonnet');
        expect(model(), 'sonnet');
        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': [
            {
              ...options('haiku').single,
              'options': [
                {'value': 'haiku', 'name': 'Haiku'},
                {'value': 'opus', 'name': 'Opus'},
              ],
            },
          ],
        });
        await _pump();
        expect(model(), 'haiku');
        expect(deferred(), isEmpty);
        server.completeNextPrompt();
        await back;
      });

      test('activeModel stays locked to the in-use turn model and logs '
          'transitions when the next turn starts', () async {
        List<Map<String, Object?>> options(String model) => [
          {
            'type': 'select',
            'id': 'model',
            'name': 'Model',
            'category': 'model',
            'currentValue': model,
            'options': [
              {'value': 'claude-opus-4-6', 'name': 'Claude Opus 4.6'},
              {'value': 'claude-sonnet-4-6', 'name': 'Claude Sonnet 4.6'},
              {'value': 'claude-haiku-4-5', 'name': 'Claude Haiku 4.5'},
            ],
          },
        ];
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!
          ..holdPrompts = true
          ..configOptionsAnswer = options('claude-opus-4-6');
        AcpSessionState current() => manager.state.byKeyValue(key.value)!;

        // Initial session setup with no turns yet.
        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': options('claude-opus-4-6'),
        });
        await _pump();
        expect(current().activeModel, isNull);

        // Changing the model before the first turn logs no transition.
        server.configOptionsAnswer = options('claude-sonnet-4-6');
        await manager.setConfigOption(
          key,
          configId: 'model',
          value: 'claude-sonnet-4-6',
        );
        expect(current().activeModel, isNull);
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );

        // Turn 1 starts on Sonnet.
        final turn1 = manager.prompt(key, const [AcpTextContent('Turn one')]);
        await _pump();
        expect(
          current().activeModel,
          const AcpActiveModel(
            id: 'claude-sonnet-4-6',
            label: 'Claude Sonnet 4.6',
          ),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );

        // Mid-turn deferred selection (agent answers old model) does not
        // change activeModel or emit a log line.
        server.configOptionsAnswer = options('claude-sonnet-4-6');
        await manager.setConfigOption(
          key,
          configId: 'model',
          value: 'claude-opus-4-6',
        );
        expect(current().deferredConfigOptionIds, {'model'});
        expect(
          current().activeModel,
          const AcpActiveModel(
            id: 'claude-sonnet-4-6',
            label: 'Claude Sonnet 4.6',
          ),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );

        // Mid-turn non-deferred selection (agent immediately reports the new
        // model) also keeps activeModel on the in-progress turn's model.
        server.configOptionsAnswer = options('claude-haiku-4-5');
        await manager.setConfigOption(
          key,
          configId: 'model',
          value: 'claude-haiku-4-5',
        );
        expect(current().deferredConfigOptionIds, isEmpty);
        expect(
          current().activeModel,
          const AcpActiveModel(
            id: 'claude-sonnet-4-6',
            label: 'Claude Sonnet 4.6',
          ),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );

        // Completing Turn 1 keeps activeModel on Sonnet until Turn 2 runs.
        server.completeNextPrompt();
        await turn1;
        expect(
          current().activeModel,
          const AcpActiveModel(
            id: 'claude-sonnet-4-6',
            label: 'Claude Sonnet 4.6',
          ),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );

        // Switching again while idle still does not change activeModel or log.
        server.configOptionsAnswer = options('claude-opus-4-6');
        await manager.setConfigOption(
          key,
          configId: 'model',
          value: 'claude-opus-4-6',
        );
        expect(
          current().activeModel,
          const AcpActiveModel(
            id: 'claude-sonnet-4-6',
            label: 'Claude Sonnet 4.6',
          ),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );

        // Turn 2 starts on Opus: logs a single Sonnet -> Opus entry right
        // before Turn 2's user prompt, and switches activeModel to Opus.
        final turn2 = manager.prompt(key, const [AcpTextContent('Turn two')]);
        await _pump();
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'claude-opus-4-6', label: 'Claude Opus 4.6'),
        );
        final entriesAfterTurn2 = current().timeline.entries;
        final changeIndex = entriesAfterTurn2.indexWhere(
          (entry) => entry is AcpModelChangeEntry,
        );
        final turn2PromptIndex = entriesAfterTurn2.indexWhere(
          (entry) =>
              entry is AcpMessageEntry &&
              entry.role == AcpMessageRole.user &&
              (entry.content.single as AcpTextContent).text == 'Turn two',
        );
        expect(changeIndex, greaterThan(0));
        expect(turn2PromptIndex, changeIndex + 1);
        final change = entriesAfterTurn2[changeIndex] as AcpModelChangeEntry;
        expect(change.previousModelLabel, 'Claude Sonnet 4.6');
        expect(change.modelLabel, 'Claude Opus 4.6');

        server.completeNextPrompt();
        await turn2;

        // Switching away and back while idle before Turn 3 logs nothing new.
        server.configOptionsAnswer = options('claude-haiku-4-5');
        await manager.setConfigOption(
          key,
          configId: 'model',
          value: 'claude-haiku-4-5',
        );
        server.configOptionsAnswer = options('claude-opus-4-6');
        await manager.setConfigOption(
          key,
          configId: 'model',
          value: 'claude-opus-4-6',
        );
        final turn3 = manager.prompt(key, const [AcpTextContent('Turn three')]);
        await _pump();
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          hasLength(1),
        );
        server.completeNextPrompt();
        await turn3;
      });

      test(
        'queued prompt logs mid-turn model change when it dispatches',
        () async {
          List<Map<String, Object?>> options(String model) => [
            {
              'type': 'select',
              'id': 'model',
              'name': 'Model',
              'category': 'model',
              'currentValue': model,
              'options': [
                {'value': 'haiku', 'name': 'Haiku'},
                {'value': 'sonnet', 'name': 'Sonnet'},
              ],
            },
          ];
          final key = await startCopilot();
          final server = connector.servers[key.bridgeId]!
            ..holdPrompts = true
            ..configOptionsAnswer = options('haiku');
          AcpSessionState current() => manager.state.byKeyValue(key.value)!;

          server.pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'config_option_update',
            'configOptions': options('haiku'),
          });
          await _pump();

          final turn1 = manager.prompt(key, const [AcpTextContent('First')]);
          await _pump();
          expect(
            current().activeModel,
            const AcpActiveModel(id: 'haiku', label: 'Haiku'),
          );

          // Select Sonnet and queue Second while First is still running.
          await manager.setConfigOption(
            key,
            configId: 'model',
            value: 'sonnet',
          );
          final turn2 = manager.prompt(key, const [AcpTextContent('Second')]);
          await _pump();
          expect(
            current().activeModel,
            const AcpActiveModel(id: 'haiku', label: 'Haiku'),
          );
          expect(
            current().timeline.entries.whereType<AcpModelChangeEntry>(),
            isEmpty,
          );

          // Once First completes, Second dispatches with Sonnet and logs the
          // Haiku -> Sonnet transition right before Second.
          server.completeNextPrompt();
          await turn1;
          await _pump();

          expect(
            current().activeModel,
            const AcpActiveModel(id: 'sonnet', label: 'Sonnet'),
          );
          final entries = current().timeline.entries;
          final changeIdx = entries.indexWhere((e) => e is AcpModelChangeEntry);
          final secondIdx = entries.indexWhere(
            (e) =>
                e is AcpMessageEntry &&
                e.role == AcpMessageRole.user &&
                (e.content.single as AcpTextContent).text == 'Second',
          );
          expect(changeIdx, greaterThan(0));
          expect(secondIdx, changeIdx + 1);
          final change = entries[changeIdx] as AcpModelChangeEntry;
          expect(change.previousModelLabel, 'Haiku');
          expect(change.modelLabel, 'Sonnet');

          server.completeNextPrompt();
          await turn2;
        },
      );

      test('pre-admission prompt failure rolls back model change entry and '
          'activeModel', () async {
        List<Map<String, Object?>> options(String model) => [
          {
            'type': 'select',
            'id': 'model',
            'name': 'Model',
            'category': 'model',
            'currentValue': model,
            'options': [
              {'value': 'haiku', 'name': 'Haiku'},
              {'value': 'sonnet', 'name': 'Sonnet'},
            ],
          },
        ];
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!
          ..configOptionsAnswer = options('haiku');
        AcpSessionState current() => manager.state.byKeyValue(key.value)!;

        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': options('haiku'),
        });
        await _pump();

        await manager.prompt(key, const [AcpTextContent('First')]);
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'haiku', label: 'Haiku'),
        );

        server
          ..configOptionsAnswer = options('sonnet')
          ..promptErrorMessage = 'Rate limited';
        await manager.setConfigOption(key, configId: 'model', value: 'sonnet');
        await expectLater(
          manager.prompt(key, const [AcpTextContent('Rejected')]),
          throwsA(isA<AcpRemoteException>()),
        );

        expect(
          current().activeModel,
          const AcpActiveModel(id: 'haiku', label: 'Haiku'),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );
      });

      test('first-prompt pre-admission rejection on Copilot v1 leaves '
          'activeModel unset so switching models logs no transition', () async {
        List<Map<String, Object?>> options(String model) => [
          {
            'type': 'select',
            'id': 'model',
            'name': 'Model',
            'category': 'model',
            'currentValue': model,
            'options': [
              {'value': 'haiku', 'name': 'Haiku'},
              {'value': 'sonnet', 'name': 'Sonnet'},
            ],
          },
        ];
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!
          ..configOptionsAnswer = options('haiku')
          ..promptErrorMessage = 'Rate limited';
        AcpSessionState current() => manager.state.byKeyValue(key.value)!;

        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': options('haiku'),
        });
        await _pump();
        expect(current().activeModel, isNull);

        await expectLater(
          manager.prompt(key, const [AcpTextContent('Rejected first')]),
          throwsA(isA<AcpRemoteException>()),
        );
        expect(current().activeModel, isNull);
        expect(current().promptStatus, AcpPromptStatus.idle);

        // Selecting another model for the first successful prompt must not
        // log a transition from the rejected model.
        server
          ..configOptionsAnswer = options('sonnet')
          ..promptErrorMessage = null;
        await manager.setConfigOption(key, configId: 'model', value: 'sonnet');
        await manager.prompt(key, const [AcpTextContent('First accepted')]);
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'sonnet', label: 'Sonnet'),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );
      });

      test('withdrawn peer prompt and refused queued bridge turn roll back '
          'model change entry and activeModel', () async {
        List<Map<String, Object?>> options(String model) => [
          {
            'type': 'select',
            'id': 'model',
            'name': 'Model',
            'category': 'model',
            'currentValue': model,
            'options': [
              {'value': 'haiku', 'name': 'Haiku'},
              {'value': 'sonnet', 'name': 'Sonnet'},
            ],
          },
        ];
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!
          ..configOptionsAnswer = options('haiku');
        AcpSessionState current() => manager.state.byKeyValue(key.value)!;

        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': options('haiku'),
        });
        await _pump();
        await manager.prompt(key, const [AcpTextContent('Turn one')]);
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'haiku', label: 'Haiku'),
        );

        server.configOptionsAnswer = options('sonnet');
        await manager.setConfigOption(key, configId: 'model', value: 'sonnet');

        // 1. Peer prompt arrives, then is withdrawn before running.
        server.pushNotification(kAcpPeerPromptMethod, {
          'sessionId': key.acpSessionId,
          'requestId': 'peer-withdraw-1',
          'prompt': [
            {'type': 'text', 'text': 'Peer prompt'},
          ],
        });
        await _pump();
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'sonnet', label: 'Sonnet'),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          hasLength(1),
        );

        server.pushNotification(kAcpPeerPromptWithdrawnMethod, {
          'sessionId': key.acpSessionId,
          'requestId': 'peer-withdraw-1',
        });
        await _waitUntil(() => current().promptStatus == AcpPromptStatus.idle);
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'haiku', label: 'Haiku'),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );

        // 2. Bridge-dispatched queued turn arrives, then fails pre-admission.
        server.pushNotification(kAcpPeerPromptMethod, {
          'sessionId': key.acpSessionId,
          'requestId': 'bridge-refuse-1',
          'queueId': 'shared-q-1',
          'prompt': [
            {'type': 'text', 'text': 'Bridge queued prompt'},
          ],
        });
        await _pump();
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'sonnet', label: 'Sonnet'),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          hasLength(1),
        );

        server.pushNotification(kAcpQueueDoneMethod, {
          'sessionId': key.acpSessionId,
          'id': 'shared-q-1',
          'requestId': 'bridge-refuse-1',
          'error': {'code': -32000, 'message': 'Refused'},
        });
        await _pump();
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'haiku', label: 'Haiku'),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );
      });

      test('crossed remote prompt that outlasts local turn inserts model '
          'change entry before the crossed prompt', () async {
        List<Map<String, Object?>> options(String model) => [
          {
            'type': 'select',
            'id': 'model',
            'name': 'Model',
            'category': 'model',
            'currentValue': model,
            'options': [
              {'value': 'haiku', 'name': 'Haiku'},
              {'value': 'sonnet', 'name': 'Sonnet'},
            ],
          },
        ];
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!
          ..holdPrompts = true
          ..configOptionsAnswer = options('haiku');
        AcpSessionState current() => manager.state.byKeyValue(key.value)!;

        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': options('haiku'),
        });
        await _pump();

        final turn1 = manager.prompt(key, const [AcpTextContent('Local turn')]);
        await _pump();
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'haiku', label: 'Haiku'),
        );

        // Another device switches to Sonnet and sends a prompt that crosses
        // our active turn and outlasts it.
        server
          ..configOptionsAnswer = options('sonnet')
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'config_option_update',
            'configOptions': options('sonnet'),
          })
          ..pushNotification(kAcpPeerPromptMethod, {
            'sessionId': key.acpSessionId,
            'requestId': 'crossed-1',
            'prompt': [
              {'type': 'text', 'text': 'Crossed remote prompt'},
            ],
          });
        await _pump();
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'haiku', label: 'Haiku'),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );

        connector.bridgeStatusInFlightTurnCount = 1;
        server.completeNextPrompt();
        await turn1;
        await _pump();

        expect(
          current().activeModel,
          const AcpActiveModel(id: 'sonnet', label: 'Sonnet'),
        );
        final entries = current().timeline.entries;
        final changeIdx = entries.indexWhere((e) => e is AcpModelChangeEntry);
        final crossedIdx = entries.indexWhere(
          (e) =>
              e is AcpMessageEntry &&
              e.role == AcpMessageRole.user &&
              (e.content.single as AcpTextContent).text ==
                  'Crossed remote prompt',
        );
        expect(changeIdx, greaterThan(0));
        expect(crossedIdx, changeIdx + 1);
        final change = entries[changeIdx] as AcpModelChangeEntry;
        expect(change.previousModelLabel, 'Haiku');
        expect(change.modelLabel, 'Sonnet');

        connector.bridgeStatusInFlightTurnCount = 0;
      });

      test('reconnecting after detach re-establishes activeModel baseline from '
          'remote history without treating picker picks as changes', () async {
        List<Map<String, Object?>> options(String model) => [
          {
            'type': 'select',
            'id': 'model',
            'name': 'Model',
            'category': 'model',
            'currentValue': model,
            'options': [
              {'value': 'haiku', 'name': 'Haiku'},
              {'value': 'sonnet', 'name': 'Sonnet'},
              {'value': 'opus', 'name': 'Opus'},
            ],
          },
        ];
        var nextServer = 0;
        final reconnectConnector = _FakeConnector(
          serverFactory: (_, _) {
            final index = nextServer++;
            if (index == 0) {
              return _FakeAcpServer(supportsResume: false);
            }
            return _FakeAcpServer(
              supportsResume: false,
              replayUpdatesOnLoad: [
                {
                  'sessionUpdate': 'user_message_chunk',
                  'content': {'type': 'text', 'text': 'Turn one'},
                },
                {
                  'sessionUpdate': 'agent_message_chunk',
                  'content': {'type': 'text', 'text': 'Reply on sonnet'},
                },
                {
                  'sessionUpdate': 'config_option_update',
                  'configOptions': options('sonnet'),
                },
              ],
            )..configOptionsAnswer = options('sonnet');
          },
        );
        final localManager = buildManagerWith(reconnectConnector);
        final started = await localManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        final firstServer = reconnectConnector.servers[key.bridgeId]!
          ..configOptionsAnswer = options('haiku');
        AcpSessionState current() => localManager.state.byKeyValue(key.value)!;

        firstServer.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': options('haiku'),
        });
        await _pump();
        await localManager.prompt(key, const [AcpTextContent('Turn one')]);
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'haiku', label: 'Haiku'),
        );

        // Detach, then reconnect after another device completed work on Sonnet.
        await localManager.detachSession(key);
        reconnectConnector.availableBridges.add(key.bridgeId);
        await localManager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        await _pump();
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'sonnet', label: 'Sonnet'),
        );

        // An ordinary local picker selection after reconnect still waits for
        // the next turn, then transitions from Sonnet (not stale Haiku) to Opus.
        final reconnectedServer = reconnectConnector.servers[key.bridgeId]!
          ..configOptionsAnswer = options('opus');
        await localManager.setConfigOption(
          key,
          configId: 'model',
          value: 'opus',
        );
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'sonnet', label: 'Sonnet'),
        );
        expect(
          current().timeline.entries.whereType<AcpModelChangeEntry>(),
          isEmpty,
        );

        await localManager.prompt(key, const [AcpTextContent('Turn on opus')]);
        expect(
          current().activeModel,
          const AcpActiveModel(id: 'opus', label: 'Opus'),
        );
        final change = current().timeline.entries
            .whereType<AcpModelChangeEntry>()
            .single;
        expect(change.previousModelLabel, 'Sonnet');
        expect(change.modelLabel, 'Opus');
        expect(reconnectedServer, isNotNull);
      });

      test('prompt returns a stop reason and clears streaming', () async {
        final key = await startCopilot();
        final result = await manager.prompt(key, [
          const AcpTextContent('Hi there'),
        ]);
        expect(result.stopReason.value, 'end_turn');
        final state = manager.state.byKeyValue(key.value)!;
        expect(state.promptStatus, AcpPromptStatus.idle);
        expect(state.lastStopReason?.value, 'end_turn');
        final userMessage = state.timeline.entries
            .whereType<AcpMessageEntry>()
            .singleWhere((entry) => entry.role == AcpMessageRole.user);
        expect((userMessage.content.single as AcpTextContent).text, 'Hi there');
      });

      test(
        'a failed prompt records a reset target only for a quota refusal',
        () async {
          final server = _FakeAcpServer(
            promptErrorMessage: 'You’ve hit your usage limit.',
          );
          final target = buildManagerWith(
            _FakeConnector(serverFactory: (_, _) => server),
          );
          final started = await target.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.codex,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          Future<AcpResetTarget?> send() async {
            await expectLater(
              target.prompt(key, const [AcpTextContent('hello')]),
              throwsA(isA<AcpRemoteException>()),
            );
            return target.state.byKeyValue(key.value)!.error?.resetTarget;
          }

          expect(await send(), (
            tool: AgentLaunchTool.codex,
            account: 'Codex',
            limit: AcpUsageLimit.account,
            fableVersion: null,
          ));
          server.promptErrorMessage = 'Rate limited — retrying';
          expect(await send(), isNull);

          // The same words about a pool that is not the account's.
          server
            ..promptErrorMessage = 'You’ve hit your usage limit.'
            ..promptErrorCode = -32003
            ..promptErrorData = {'poolId': 'code_review'};
          expect(await send(), isNull);
          server.promptErrorData = {'poolId': 'codex'};
          expect((await send())?.limit, AcpUsageLimit.account);
        },
      );

      test('a bridge-queued usage refusal keeps the failed model scope through rollback', () async {
        final started = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/repo',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        final server = connector.servers[key.bridgeId]!;
        AcpSessionState current() => manager.state.byKeyValue(key.value)!;
        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'config_option_update',
          'configOptions': [
            {
              'type': 'select',
              'id': 'model',
              'category': 'model',
              'name': 'Model',
              'currentValue': 'claude-fable-5-2',
              'options': [
                {'value': 'claude-fable-5-2', 'name': 'Fable 5.2'},
              ],
            },
          ],
        });
        await _pump();
        server.pushNotification(kAcpPeerPromptMethod, {
          'sessionId': key.acpSessionId,
          'requestId': 'quota-request',
          'queueId': 'quota-queued',
          'prompt': [
            {'type': 'text', 'text': 'Queued prompt'},
          ],
        });
        await _pump();
        expect(current().activeModel?.id, 'claude-fable-5-2');
        server.pushNotification(kAcpQueueDoneMethod, {
          'sessionId': key.acpSessionId,
          'id': 'quota-queued',
          'requestId': 'quota-request',
          'error': {'code': -32000, 'message': 'Weekly Fable limit reached'},
        });
        await _pump();
        expect(current().promptStatus, AcpPromptStatus.idle);
        expect(current().error?.resetTarget?.limit, AcpUsageLimit.fable);
        expect(current().error?.resetTarget?.fableVersion, '5.2');
      });

      test('clears a stale prompt error when the next prompt starts', () async {
        final transientConnector = _FakeConnector(
          serverFactory: (_, _) =>
              _FakeAcpServer(promptErrorMessage: 'Session limit reached'),
        );
        final transientManager = buildManagerWith(transientConnector);
        final started = await transientManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        final server = transientConnector.servers[key.bridgeId]!;

        await expectLater(
          transientManager.prompt(key, const [AcpTextContent('first')]),
          throwsA(isA<AcpRemoteException>()),
        );
        expect(transientManager.state.byKeyValue(key.value)!.error, isNotNull);

        server
          ..promptErrorMessage = null
          ..holdPrompts = true;
        final retry = transientManager.prompt(key, const [
          AcpTextContent('retry'),
        ]);
        await _pump();

        final retrying = transientManager.state.byKeyValue(key.value)!;
        expect(retrying.promptStatus, AcpPromptStatus.streaming);
        expect(retrying.error, isNull);

        server.completeNextPrompt();
        await retry;
      });

      test(
        'a prompt still queued when the session closes was not sent',
        () async {
          final key = await startCopilot();
          connector.servers[key.bridgeId]!.holdPrompts = true;
          final first = manager.prompt(key, const [AcpTextContent('first')]);
          await _pump();
          final queued = manager.prompt(key, const [AcpTextContent('second')]);
          await _pump();
          final firstOutcome = first.then<Object?>(
            (_) => null,
            onError: (Object error) => error,
          );

          final queuedOutcome = expectLater(
            queued,
            throwsA(isA<AcpPromptNotSentException>()),
          );

          await manager.dispose();

          await queuedOutcome;
          // The dispatched prompt reached the agent: its answer was lost, which
          // is not the same as never sending it.
          expect(await firstOutcome, isNot(isA<AcpPromptNotSentException>()));
        },
      );

      test('background child output does not turn a refused root prompt into a mid-turn failure', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!
          ..holdPrompts = true
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'subagent_update',
            'sessionId': 'background',
          });
        final prompt = manager.prompt(key, const [AcpTextContent('migrate')]);
        await _pump();
        server
          ..pushUpdate('background', {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'still working'},
          })
          ..failNextPrompt('Rate limited');

        await expectLater(prompt, throwsA(isA<AcpRemoteException>()));
        final entries = manager.state.byKeyValue(key.value)!.timeline.entries;
        expect(entries.whereType<AcpMessageEntry>().map((e) => e.role), [
          AcpMessageRole.agent,
        ]);
      });

      test('an agent error after the turn produced output is a mid-turn '
          'failure and keeps the prompt', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!..holdPrompts = true;
        final prompt = manager.prompt(key, const [AcpTextContent('migrate')]);
        await _pump();
        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'edit-1',
          'title': 'Edit schema',
          'kind': 'edit',
          'status': 'completed',
        });
        await _pump();
        server.failNextPrompt('Overloaded');

        final error = await prompt.then<Object?>(
          (_) => null,
          onError: (Object error) => error,
        );
        expect(error, isA<AcpPromptFailedMidTurnException>());
        expect(
          (error! as AcpPromptFailedMidTurnException).cause,
          isA<AcpRemoteException>(),
        );
        final entries = manager.state.byKeyValue(key.value)!.timeline.entries;
        expect(
          entries.whereType<AcpMessageEntry>().where(
            (entry) => entry.role == AcpMessageRole.user,
          ),
          hasLength(1),
        );
      });

      test(
        'a queued prompt refused after the previous turn tail is a refusal',
        () async {
          final key = await startCopilot();
          final server = connector.servers[key.bridgeId]!..holdPrompts = true;
          final first = manager.prompt(key, const [AcpTextContent('first')]);
          await _pump();
          final queued = manager.prompt(key, const [AcpTextContent('second')]);
          await _pump();
          // The first turn keeps streaming while the second prompt waits.
          server.pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'first reply'},
          });
          await _pump();
          server.completeNextPrompt();
          await first;
          await _pump();
          server.failNextPrompt('Rate limited');

          await expectLater(queued, throwsA(isA<AcpRemoteException>()));
        },
      );

      test('enables steering for OpenCode and client-negotiated adapters like Muse Code', () async {
        for (final (providerId, agentInfo, requireNegotiation) in [
          (
            AcpBuiltinProviderIds.openCode,
            const {'name': 'OpenCode', 'version': '2.4.4'},
            false,
          ),
          (
            AcpBuiltinProviderIds.museCode,
            const {'name': '@bex-co/muse-code-acp', 'version': '0.11.0'},
            true,
          ),
        ]) {
          final server = _FakeAcpServer(
            supportsSteering: true,
            steeringAgentInfo: agentInfo,
            requireSteeringNegotiation: requireNegotiation,
          )..holdPrompts = true;
          final local = buildManagerWith(
            _FakeConnector(serverFactory: (_, _) => server),
          );
          final launch = await local.startNewSession(
            hostId: 1,
            providerId: providerId,
            cwd: '/repo',
          );
          final key = (launch as AcpSessionLaunchStarted).key;
          final active = local.prompt(key, const [AcpTextContent('active')]);
          final queued = local.prompt(key, const [AcpTextContent('adjust')]);
          final state = local.state.byKeyValue(key.value)!;
          expect(state.initialization?.supportsSteering, isTrue);
          expect(state.canSteerQueuedPrompt, isTrue);
          final id = state.timeline.queuedPrompts.last.messageId!;
          server.steeringGate.complete('injected');
          expect(
            await local.steerQueuedPrompt(key, id),
            AcpSteeringOutcome.injected,
          );
          server.completeNextPrompt();
          await Future.wait([active, queued]);
          expect(server.steeringRequests, hasLength(1));
        }
      });

      for (final outcome in ['injected', 'promptRequired']) {
        test(
          'steers a composer draft with $outcome and preserves queue order',
          () async {
            final server = _FakeAcpServer(supportsSteering: true)
              ..holdPrompts = true;
            final local = buildManagerWith(
              _FakeConnector(serverFactory: (_, _) => server),
            );
            final launch = await local.startNewSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.codex,
              cwd: '/repo',
            );
            final key = (launch as AcpSessionLaunchStarted).key;
            final active = local.prompt(key, const [AcpTextContent('active')]);
            final earlier = local.prompt(key, const [
              AcpTextContent('earlier'),
            ]);
            final composer = AcpComposerController(
              manager: local,
              sessionKey: key,
              initialSession: local.state.byKeyValue(key.value),
            )..setText('change direction');
            addTearDown(composer.dispose);

            Future<AcpSteeringOutcome?>? steering;
            expect(
              await composer.send(
                onQueued: (submittedKey, id) {
                  steering = local.steerQueuedPrompt(submittedKey, id);
                },
              ),
              isTrue,
            );
            await _pump();
            expect(server.steeringRequests.single['prompt'], [
              const AcpTextContent('change direction').toJson(),
            ]);
            expect(server.promptInputs, hasLength(1));

            server.steeringGate.complete(outcome);
            expect(
              await steering,
              outcome == 'injected'
                  ? AcpSteeringOutcome.injected
                  : AcpSteeringOutcome.declined,
            );
            server.completeNextPrompt();
            await active;
            await _pump();
            expect(server.promptInputs.last, [
              const AcpTextContent('earlier').toJson(),
            ]);
            server.completeNextPrompt();
            await earlier;
            await _pump();
            if (outcome == 'promptRequired') {
              expect(server.promptInputs.last, [
                const AcpTextContent('change direction').toJson(),
              ]);
              server.completeNextPrompt();
              await _pump();
            }
            expect(
              server.promptInputs,
              hasLength(outcome == 'injected' ? 2 : 3),
            );
          },
        );
      }

      test('steerQueuedPrompt leaves a draft queued when the active turn has moved on', () async {
        final server = _FakeAcpServer(supportsSteering: true)
          ..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final launch = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.codex,
          cwd: '/repo',
        );
        final key = (launch as AcpSessionLaunchStarted).key;
        final active = local.prompt(key, const [AcpTextContent('turn A')]);
        final next = local.prompt(key, const [AcpTextContent('turn B')]);
        await _pump();
        final turnAToken = local.state.byKeyValue(key.value)!.activeTurnToken;

        // Turn A finishes and Turn B starts before the slow steer arrives.
        server.completeNextPrompt();
        await active;
        await _pump();
        final turnBToken = local.state.byKeyValue(key.value)!.activeTurnToken;
        expect(turnBToken, isNot(turnAToken));

        String? delayedId;
        final delayed = local.prompt(key, const [
          AcpTextContent('late steer'),
        ], onQueued: (id) => delayedId = id);
        await _pump();
        expect(delayedId, isNotNull);

        expect(
          await local.steerQueuedPrompt(
            key,
            delayedId!,
            expectedTurnToken: turnAToken,
          ),
          isNull,
        );
        expect(server.steeringRequests, isEmpty);
        expect(server.promptInputs, hasLength(2));

        server.completeNextPrompt();
        await next;
        await _pump();
        expect(server.promptInputs.last, [
          const AcpTextContent('late steer').toJson(),
        ]);
        server.completeNextPrompt();
        await delayed;
        expect(server.promptInputs, hasLength(3));
      });

      test(
        'an injected steer stays consumed when the original prompt is refused',
        () async {
          final server = _FakeAcpServer(supportsSteering: true)
            ..holdPrompts = true;
          final local = buildManagerWith(
            _FakeConnector(serverFactory: (_, _) => server),
          );
          final launch = await local.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.codex,
            cwd: '/repo',
          );
          final key = (launch as AcpSessionLaunchStarted).key;
          final active = expectLater(
            local.prompt(key, const [AcpTextContent('active')]),
            throwsA(isA<AcpRemoteException>()),
          );
          final steered = expectLater(
            local.prompt(key, const [AcpTextContent('adjust')]),
            throwsA(
              isA<AcpPromptFailedMidTurnException>().having(
                (e) => e.cause,
                'cause',
                isA<AcpRemoteException>(),
              ),
            ),
          );
          final id = local.state
              .byKeyValue(key.value)!
              .timeline
              .queuedPrompts
              .last
              .messageId!;
          server.steeringGate.complete('injected');
          expect(
            await local.steerQueuedPrompt(key, id),
            AcpSteeringOutcome.injected,
          );
          server.failNextPrompt('Agent error');
          await Future.wait([active, steered]);
          expect(server.promptInputs, hasLength(1));
        },
      );

      for (final (event, written) in [
        ('window close', false),
        ('window close', true),
        ('writer takeover', false),
        ('writer takeover', true),
        ('connection loss', true),
      ]) {
        final takeover = event == 'writer takeover';
        test('settles a pending steer on $event '
            '${written ? 'after' : 'before'} the write', () async {
          final custom = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(supportsSteering: true),
          );
          final local = buildManagerWith(custom);
          final launch = await local.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.codex,
            cwd: '/repo',
          );
          final key = (launch as AcpSessionLaunchStarted).key;
          final server = custom.servers[key.bridgeId]!..holdPrompts = true;
          // An earlier frame can still own the serialized transport writer.
          if (!written) server.promptWriteGate = Completer<void>();
          final active = expectLater(
            local.prompt(key, const [AcpTextContent('active')]),
            throwsA(anything),
          );
          final composer = AcpComposerController(
            manager: local,
            sessionKey: key,
            initialSession: local.state.byKeyValue(key.value),
          )..setText('selected');
          addTearDown(composer.dispose);
          expect(await composer.send(), isTrue);
          final id = local.state
              .byKeyValue(key.value)!
              .timeline
              .queuedPrompts
              .last
              .messageId!;
          final steer = local.steerQueuedPrompt(key, id);
          await _pump();
          expect(server.steeringRequests.length, written ? 1 : 0);
          expect(local.state.byKeyValue(key.value)!.steeringMessageId, id);
          if (takeover) {
            custom
                .statesFor(key.bridgeId)
                .add(
                  MonkeyMuxAcpTransportState(
                    status: MonkeyMuxAcpTransportStatus.heldElsewhere,
                    bridgeId: key.bridgeId,
                    lastDeliveredSequence: 0,
                    writer: MonkeyMuxAcpRemoteWriter(
                      label: 'iPad',
                      lastActiveAt: DateTime(2026),
                      leaseLost: true,
                    ),
                  ),
                );
          } else if (event == 'connection loss') {
            custom
                .statesFor(key.bridgeId)
                .add(
                  MonkeyMuxAcpTransportState(
                    status: MonkeyMuxAcpTransportStatus.closed,
                    bridgeId: key.bridgeId,
                    lastDeliveredSequence: 0,
                  ),
                );
          } else {
            await local.releaseSessionsForClosingMuxWindow(
              hostId: 1,
              bridgeId: key.bridgeId,
            );
          }
          expect(await steer, written ? isNull : AcpSteeringOutcome.declined);
          await active;
          await _pump();
          if (written) {
            expect(composer.text, isEmpty);
            expect(
              composer.turnRecovery?.kind,
              AcpTurnRecoveryKind.unconfirmed,
            );
            expect(composer.turnRecovery!.drafts.single.text, 'selected');
            composer.editLastPrompt();
          }
          expect(composer.text, 'selected');
          expect(composer.turnRecovery, isNull);
          // The old response can arrive after local ownership is gone.
          server.steeringGate.complete('injected');
          expect(server.promptInputs, hasLength(1));
          final reopened = await local.reconnectSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.codex,
            cwd: '/repo',
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            takeOver: takeover,
          );
          expect(reopened, isA<AcpSessionLaunchStarted>());
          await _pump();
          final next = custom.servers[key.bridgeId]!;
          expect(next, isNot(same(server)));
          expect(next.promptInputs, isEmpty);
          expect(next.steeringRequests, isEmpty);
        });
      }

      for (final outcome in [
        'injected',
        'promptRequired',
        'failed',
        'startedNewTurn', // Unexpected when host-owned fallback was negotiated.
        'unknown',
      ]) {
        test(
          'steering a selected queued prompt handles $outcome without double delivery',
          () async {
            final server = _FakeAcpServer(supportsSteering: true)
              ..holdPrompts = true;
            final local = buildManagerWith(
              _FakeConnector(serverFactory: (_, _) => server),
            );
            final launch = await local.startNewSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.codex,
              cwd: '/repo',
            );
            final key = (launch as AcpSessionLaunchStarted).key;
            final first = local.prompt(key, const [AcpTextContent('active')]);
            final second = local.prompt(key, const [AcpTextContent('wait')]);
            const selected = [
              AcpTextContent('use this'),
              AcpImageContent(data: 'AQ==', mimeType: 'image/png'),
            ];
            final third = local.prompt(key, selected);
            final thirdOutcome =
                outcome == 'unknown' || outcome == 'startedNewTurn'
                ? expectLater(third, throwsA(isA<AcpProtocolException>()))
                : third.then<void>((_) {});
            AcpTimeline timeline() =>
                local.state.byKeyValue(key.value)!.timeline;
            final id = timeline().queuedPrompts.last.messageId!;
            final steer = local.steerQueuedPrompt(key, id);
            await local.steerQueuedPrompt(key, id);
            await _pump();
            expect(server.steeringRequests.single, {
              'sessionId': key.acpSessionId,
              'prompt': [for (final block in selected) block.toJson()],
              '_meta': {
                'steering': {'idleBehavior': 'promptRequired'},
              },
            });
            expect(local.state.byKeyValue(key.value)!.steeringMessageId, id);
            expect(server.cancelledSessions, isEmpty);
            server.pushUpdate(key.acpSessionId, {
              'sessionUpdate': 'agent_message_chunk',
              'content': {'type': 'text', 'text': 'before decision'},
            });
            await _pump();
            expect(timeline().queuedPrompts.last.messageId, id);
            expect(
              timeline().entries.whereType<AcpMessageEntry>().last.role,
              AcpMessageRole.agent,
            );
            if (outcome == 'injected') {
              server.steeringGate.complete(outcome);
              expect(await steer, AcpSteeringOutcome.injected);
              // Codex may echo the steer after more output from the active turn.
              server.pushUpdate(key.acpSessionId, {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'still working'},
              });
              for (final block in selected) {
                server.pushUpdate(key.acpSessionId, {
                  'sessionUpdate': 'user_message_chunk',
                  'content': block.toJson(),
                });
              }
              await _pump();
              expect(
                local.state.byKeyValue(key.value)!.promptStatus,
                AcpPromptStatus.streaming,
              );
              expect(server.promptInputs, hasLength(1));
            }
            server.completeNextPrompt();
            await first;
            await _pump();
            if (outcome != 'injected') {
              expect(server.promptInputs, hasLength(1));
              server.steeringGate.complete(outcome);
              await steer;
            }
            await _pump();
            final declined = outcome == 'promptRequired' || outcome == 'failed';
            expect(timeline().queuedPrompts.map((p) => p.messageId), [
              if (declined) id,
            ]);
            expect(server.promptInputs.last, [
              const AcpTextContent('wait').toJson(),
            ]);
            server.completeNextPrompt();
            await second;
            if (declined) {
              await _pump();
              expect(server.promptInputs.last, [
                for (final block in selected) block.toJson(),
              ]);
              server.completeNextPrompt();
            }
            await thirdOutcome;
            expect(server.promptInputs, hasLength(declined ? 3 : 2));
            expect(
              timeline().entries
                  .whereType<AcpMessageEntry>()
                  .where((entry) => entry.role == AcpMessageRole.user)
                  .map((entry) => (entry.content.first as AcpTextContent).text),
              [
                'active',
                if (outcome == 'injected') 'use this',
                'wait',
                if (declined) 'use this',
              ],
            );
          },
        );
      }

      test(
        'queues follow-up prompts and dispatches them sequentially',
        () async {
          final key = await startCopilot();
          final server = connector.servers[key.bridgeId]!..holdPrompts = true;

          final first = manager.prompt(key, const [AcpTextContent('first')]);
          await _pump();
          expect(server.heldPromptCount, 1);

          final second = manager.prompt(key, const [AcpTextContent('second')]);
          await _pump();
          expect(server.heldPromptCount, 1);
          final timeline = manager.state.byKeyValue(key.value)!.timeline;
          expect(
            timeline.entries.whereType<AcpMessageEntry>().single.queued,
            isFalse,
          );
          final waiting = timeline.queuedPrompts.single;
          expect(waiting.queued, isTrue);
          expect(
            manager.state.byKeyValue(key.value)!.canSteerQueuedPrompt,
            isTrue,
          );

          server.completeNextPrompt();
          await first;
          await _pump();
          expect(server.heldPromptCount, 1);
          final dispatchedMessages = manager.state
              .byKeyValue(key.value)!
              .timeline
              .entries
              .whereType<AcpMessageEntry>()
              .where((entry) => entry.role == AcpMessageRole.user)
              .toList();
          expect(dispatchedMessages.last.queued, isFalse);

          server.completeNextPrompt();
          await second;
          expect(
            manager.state.byKeyValue(key.value)!.promptStatus,
            AcpPromptStatus.idle,
          );
        },
      );

      test('ACP v2 says which usage limit ended a turn', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        void stop(String resetsAt) => server.pushV2State(
          key.acpSessionId,
          'idle',
          stopReason: 'error',
          error: {
            'code': -32003,
            'message': 'Quota exceeded',
            'data': {'poolId': 'plan', 'resetsAt': resetsAt},
          },
        );
        AcpSessionError? error() => local.state.byKeyValue(key.value)!.error;

        final prompt = expectLater(
          local.prompt(key, const [AcpTextContent('Hi')]),
          throwsA(anything),
        );
        await _pump();
        server
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushV2State(key.acpSessionId, 'running');
        await _pump();
        stop('2026-12-22T18:00:00Z');
        await prompt;
        await _pump();
        expect(error()!.message, 'Usage limit reached.');
        expect(error()!.limit!.resetsAt, DateTime.utc(2026, 12, 22, 18));

        // A turn nobody here is waiting for, such as one that continued after
        // background work.
        server.pushV2State(key.acpSessionId, 'running');
        await _pump();
        stop('2026-12-23T18:00:00Z');
        await _pump();
        expect(error()!.limit!.resetsAt, DateTime.utc(2026, 12, 23, 18));
      });

      test('ACP v2 agents without _meta.steering steer via concurrent session/prompt', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        expect(
          local.state
              .byKeyValue(key.value)!
              .initialization
              ?.supportsNativeSteering,
          isTrue,
        );

        final active = local.prompt(key, const [AcpTextContent('active')]);
        await _pump();
        server
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushV2State(key.acpSessionId, 'running');
        await _pump();

        String? queuedId;
        final steered = local.prompt(key, const [
          AcpTextContent('change course'),
        ], onQueued: (id) => queuedId = id);
        await _pump();
        expect(local.state.byKeyValue(key.value)!.canSteerQueuedPrompt, isTrue);

        final steerCall = local.steerQueuedPrompt(key, queuedId!);
        await _pump();
        expect(server.steeringRequests, isEmpty);
        expect(server.promptInputs, [
          [const AcpTextContent('active').toJson()],
          [const AcpTextContent('change course').toJson()],
        ]);
        expect(server.promptParams[1]['idempotencyKey'], isA<String>());

        // Server echoes the steered prompt as a v2 user_message, streams its
        // reply, sends a content: null upsert and a content update for the same
        // remote ID before the ACK, and THEN acknowledges insertion. The
        // steered prompt must land above its reply and update in place without
        // leaving an empty duplicate.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': [
              {'type': 'text', 'text': 'change course'},
            ],
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message',
            'messageId': 'srv-a2',
            'content': [
              {'type': 'text', 'text': 'pivoting now'},
            ],
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': null,
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': [
              {'type': 'text', 'text': 'change course (edited)'},
            ],
          })
          ..ackNextV2Prompt(messageId: 'srv-2');

        expect(await steerCall, AcpSteeringOutcome.injected);
        await _pump();
        final timeline = local.state.byKeyValue(key.value)!.timeline;
        expect(timeline.queuedPrompts, isEmpty);
        expect(
          timeline.entries
              .whereType<AcpMessageEntry>()
              .map(
                (entry) => (
                  entry.role,
                  entry.content.isEmpty
                      ? ''
                      : (entry.content.single as AcpTextContent).text,
                ),
              )
              .toList(),
          [
            (AcpMessageRole.user, 'active'),
            (AcpMessageRole.user, 'change course (edited)'),
            (AcpMessageRole.agent, 'pivoting now'),
          ],
        );

        server.pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await active).stopReason, AcpStopReason.endTurn);
        expect((await steered).stopReason, AcpStopReason.endTurn);
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );
      });

      test('ACP v2 steer adopts Turn 2 when Turn 1 goes idle right before the steer ack', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('turn 1')]);
        await _pump();
        server
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushV2State(key.acpSessionId, 'running');
        await _pump();

        String? secondId;
        final second = local.prompt(key, const [
          AcpTextContent('turn 2'),
        ], onQueued: (id) => secondId = id);
        final third = local.prompt(key, const [AcpTextContent('turn 3')]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, secondId!);
        await _pump();
        expect(server.heldPromptCount, 1);

        // Turn 1 goes idle and Turn 2's async ack arrives in the very same
        // tick (before _drainPromptQueue finishes its continuation).
        server
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn')
          ..pushV2State(key.acpSessionId, 'running')
          ..ackNextV2Prompt(messageId: 'srv-2');

        expect(await steerCall, AcpSteeringOutcome.injected);
        expect((await first).stopReason, AcpStopReason.endTurn);
        await _pump();

        // Turn 2 must stay adopted as the active streaming turn; Turn 3
        // remains queued until Turn 2 goes idle.
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );
        expect(server.promptInputs, hasLength(2));
        expect(
          local.state.byKeyValue(key.value)!.timeline.queuedPrompts,
          hasLength(1),
        );

        // Finishing Turn 2 dispatches Turn 3.
        server.pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await second).stopReason, AcpStopReason.endTurn);
        await _pump();
        expect(server.promptInputs, hasLength(3));
        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await third).stopReason, AcpStopReason.endTurn);
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );
      });

      test('ACP v2 steer echoed before Turn 1 idle settles with Turn 1 when ack arrives after idle', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('turn 1')]);
        await _pump();
        server
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushV2State(key.acpSessionId, 'running');
        await _pump();

        String? steerId;
        final steered = local.prompt(key, const [
          AcpTextContent('steer mid-turn'),
        ], onQueued: (id) => steerId = id);
        final nextQueued = local.prompt(key, const [
          AcpTextContent('after turn 1'),
        ]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        expect(server.heldPromptCount, 1);

        // Server consumes the steer inside Turn 1: echoes the steer, streams
        // its reply, and ends Turn 1 BEFORE acknowledging the steer RPC.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': [
              {'type': 'text', 'text': 'steer mid-turn'},
            ],
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message',
            'messageId': 'srv-a2',
            'content': [
              {'type': 'text', 'text': 'handled in turn 1'},
            ],
          })
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        await _pump();
        expect((await first).stopReason, AcpStopReason.endTurn);

        // Now the steer ACK arrives after Turn 1 already went idle.
        server.ackNextV2Prompt(messageId: 'srv-2');

        expect(await steerCall, AcpSteeringOutcome.injected);
        expect((await steered).stopReason, AcpStopReason.endTurn);
        await _pump();

        // Must NOT adopt a phantom Turn 2: the next queued prompt must
        // dispatch immediately!
        expect(server.promptInputs, hasLength(3));
        expect(server.promptInputs.last, [
          const AcpTextContent('after turn 1').toJson(),
        ]);
        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await nextQueued).stopReason, AcpStopReason.endTurn);
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );
      });

      test('ACP v2 steer ack arriving in the same chunk before Turn 1 idle settles with Turn 1', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('turn 1')]);
        await _pump();
        server
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushV2State(key.acpSessionId, 'running');
        await _pump();

        String? steerId;
        final steered = local.prompt(key, const [
          AcpTextContent('steer right before idle'),
        ], onQueued: (id) => steerId = id);
        final nextQueued = local.prompt(key, const [
          AcpTextContent('next after idle'),
        ]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        expect(server.heldPromptCount, 1);

        // Deliver the steer ACK and Turn 1's idle in one transport chunk so
        // the idle is processed synchronously before the ACK continuation
        // microtask runs, with no prior steer echo.
        server.ackNextV2PromptAndPushV2State(
          key.acpSessionId,
          'idle',
          messageId: 'srv-2',
          stopReason: 'end_turn',
        );

        expect(await steerCall, AcpSteeringOutcome.injected);
        expect((await first).stopReason, AcpStopReason.endTurn);
        expect((await steered).stopReason, AcpStopReason.endTurn);
        await _pump();

        // Must NOT adopt a phantom Turn 2: the next queued prompt dispatches
        // immediately.
        expect(server.promptInputs, hasLength(3));
        expect(server.promptInputs.last, [
          const AcpTextContent('next after idle').toJson(),
        ]);
        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await nextQueued).stopReason, AcpStopReason.endTurn);
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );
      });

      test('ACP v2 identical steer preserves partial prior echo progress and settles with Turn 1', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        // Turn 1 starts echoing "hello world" before its prompt ACK arrives.
        final first = local.prompt(key, const [AcpTextContent('hello world')]);
        await _pump();
        server
          ..pushV2State(key.acpSessionId, 'running')
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'srv-1',
            'content': {'type': 'text', 'text': 'hello '},
          });
        await _pump();

        // Queue an identical prompt to steer and a third prompt behind it.
        String? steerId;
        final steered = local.prompt(key, const [
          AcpTextContent('hello world'),
        ], onQueued: (id) => steerId = id);
        final nextQueued = local.prompt(key, const [
          AcpTextContent('after turn 1'),
        ]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        expect(server.heldPromptCount, 2);

        // Turn 1 finishes echoing its remaining chunk ("world") before its ACK,
        // then Turn 1's ACK arrives, followed by the full steer echo and Turn 1
        // going idle before the steer ACK.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'srv-1',
            'content': {'type': 'text', 'text': 'world'},
          })
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': [
              {'type': 'text', 'text': 'hello world'},
            ],
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message',
            'messageId': 'srv-a1',
            'content': [
              {'type': 'text', 'text': 'replied in turn 1'},
            ],
          })
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        await _pump();
        expect((await first).stopReason, AcpStopReason.endTurn);

        // Now the steer ACK arrives after Turn 1 already went idle.
        server.ackNextV2Prompt(messageId: 'srv-2');

        expect(await steerCall, AcpSteeringOutcome.injected);
        expect((await steered).stopReason, AcpStopReason.endTurn);
        await _pump();

        // Must NOT adopt a phantom Turn 2: the third prompt dispatches at once.
        expect(server.promptInputs, hasLength(3));
        expect(server.promptInputs.last, [
          const AcpTextContent('after turn 1').toJson(),
        ]);
        final messages = local.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpMessageEntry>()
            .map(
              (entry) => (
                entry.role,
                entry.content
                    .whereType<AcpTextContent>()
                    .map((b) => b.text)
                    .join(),
              ),
            )
            .toList();
        expect(messages, [
          (AcpMessageRole.user, 'hello world'),
          (AcpMessageRole.user, 'hello world'),
          (AcpMessageRole.agent, 'replied in turn 1'),
          (AcpMessageRole.user, 'after turn 1'),
        ]);

        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await nextQueued).stopReason, AcpStopReason.endTurn);
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );
      });

      test('ACP v2 identical steer preserves unlabelled partial prior echo progress', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('hello world')]);
        await _pump();
        server
          ..pushV2State(key.acpSessionId, 'running')
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'content': {'type': 'text', 'text': 'hello '},
          });
        await _pump();

        String? steerId;
        final steered = local.prompt(key, const [
          AcpTextContent('hello world'),
        ], onQueued: (id) => steerId = id);
        final nextQueued = local.prompt(key, const [
          AcpTextContent('after unlabelled'),
        ]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();

        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'content': {'type': 'text', 'text': 'world'},
          })
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'content': {'type': 'text', 'text': 'hello '},
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'content': {'type': 'text', 'text': 'world'},
          })
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        await _pump();
        expect((await first).stopReason, AcpStopReason.endTurn);

        server.ackNextV2Prompt(messageId: 'srv-2');

        expect(await steerCall, AcpSteeringOutcome.injected);
        expect((await steered).stopReason, AcpStopReason.endTurn);
        await _pump();

        expect(server.promptInputs, hasLength(3));
        expect(server.promptInputs.last, [
          const AcpTextContent('after unlabelled').toJson(),
        ]);
        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await nextQueued).stopReason, AcpStopReason.endTurn);
      });

      test('ACP v2 identical steer distinguishes different remote messageId from incomplete prior echo', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('hello world')]);
        await _pump();
        server
          ..pushV2State(key.acpSessionId, 'running')
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'srv-1',
            'content': {'type': 'text', 'text': 'hello '},
          });
        await _pump();

        String? steerId;
        final steered = local.prompt(key, const [
          AcpTextContent('hello world'),
        ], onQueued: (id) => steerId = id);
        final nextQueued = local.prompt(key, const [
          AcpTextContent('after interleaved'),
        ]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();

        // Steer's full echo (srv-2) arrives before Turn 1's remaining chunk
        // ("world" on srv-1) and before either prompt ACK.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': [
              {'type': 'text', 'text': 'hello world'},
            ],
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'srv-1',
            'content': {'type': 'text', 'text': 'world'},
          })
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message',
            'messageId': 'srv-a1',
            'content': [
              {'type': 'text', 'text': 'handled both'},
            ],
          })
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        await _pump();
        expect((await first).stopReason, AcpStopReason.endTurn);

        server.ackNextV2Prompt(messageId: 'srv-2');

        expect(await steerCall, AcpSteeringOutcome.injected);
        expect((await steered).stopReason, AcpStopReason.endTurn);
        await _pump();

        expect(server.promptInputs, hasLength(3));
        expect(server.promptInputs.last, [
          const AcpTextContent('after interleaved').toJson(),
        ]);
        final messages = local.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpMessageEntry>()
            .map(
              (entry) => (
                entry.role,
                entry.content
                    .whereType<AcpTextContent>()
                    .map((b) => b.text)
                    .join(),
              ),
            )
            .toList();
        expect(messages, [
          (AcpMessageRole.user, 'hello world'),
          (AcpMessageRole.user, 'hello world'),
          (AcpMessageRole.agent, 'handled both'),
          (AcpMessageRole.user, 'after interleaved'),
        ]);

        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await nextQueued).stopReason, AcpStopReason.endTurn);
      });

      test('ACP v2 single-chunk Turn 1 ACK, idle, Turn 2 running, and steer ACK keeps Turn 1 and Turn 2 outcomes separate', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('turn 1')]);
        String? steerId;
        final steered = local.prompt(key, const [
          AcpTextContent('turn 2 steer'),
        ], onQueued: (id) => steerId = id);
        final third = local.prompt(key, const [AcpTextContent('turn 3')]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        expect(server.heldPromptCount, 2);

        final turn1Id = server.takeNextHeldPromptId();
        final steerReqId = server.takeNextHeldPromptId();
        server.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': turn1Id,
            'result': {'messageId': 'srv-1'},
          },
          {
            'jsonrpc': '2.0',
            'method': 'session/update',
            'params': {
              'sessionId': key.acpSessionId,
              'update': {
                'sessionUpdate': 'state_update',
                'state': 'idle',
                'stopReason': 'end_turn',
              },
            },
          },
          {
            'jsonrpc': '2.0',
            'method': 'session/update',
            'params': {
              'sessionId': key.acpSessionId,
              'update': {'sessionUpdate': 'state_update', 'state': 'running'},
            },
          },
          {
            'jsonrpc': '2.0',
            'id': steerReqId,
            'result': {'messageId': 'srv-2'},
          },
        ]);

        // Turn 1 must already settle with end_turn while Turn 2 stays active.
        expect((await first).stopReason, AcpStopReason.endTurn);
        expect(await steerCall, AcpSteeringOutcome.injected);
        await _pump();
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );
        // Third prompt must wait until Turn 2 finishes.
        expect(server.promptInputs, hasLength(2));

        // Turn 2 ends with an error; only steered fails while Turn 1 already
        // succeeded with end_turn.
        final steeredError = expectLater(
          steered,
          throwsA(
            isA<AcpPromptFailedMidTurnException>().having(
              (error) => error.cause,
              'cause',
              isA<AcpRemoteException>().having(
                (error) => error.message,
                'message',
                'turn 2 failed',
              ),
            ),
          ),
        );
        server.pushV2State(
          key.acpSessionId,
          'idle',
          stopReason: 'error',
          error: {'code': -32000, 'message': 'turn 2 failed'},
        );
        await steeredError;
        await _pump();

        // Turn 3 dispatches after Turn 2 settles.
        expect(server.promptInputs, hasLength(3));
        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await third).stopReason, AcpStopReason.endTurn);
      });

      test('ACP v2 identical steer disambiguates post-steer partial prior chunk from full steer echo and pre-ACK edit', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('hello world')]);
        String? steerId;
        final steered = local.prompt(key, const [
          AcpTextContent('hello world'),
        ], onQueued: (id) => steerId = id);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();

        // Partial srv-1 chunk arrives AFTER steering starts, followed by a
        // full srv-2 echo, a pre-ACK edit for srv-2, and srv-1's tail.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'srv-1',
            'content': {'type': 'text', 'text': 'hello '},
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': [
              {'type': 'text', 'text': 'hello world'},
            ],
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': [
              {'type': 'text', 'text': 'edited steer'},
            ],
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'srv-1',
            'content': {'type': 'text', 'text': 'world'},
          })
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message',
            'messageId': 'srv-a1',
            'content': [
              {'type': 'text', 'text': 'done'},
            ],
          })
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        await _pump();
        expect((await first).stopReason, AcpStopReason.endTurn);

        server.ackNextV2Prompt(messageId: 'srv-2');
        expect(await steerCall, AcpSteeringOutcome.injected);
        expect((await steered).stopReason, AcpStopReason.endTurn);
        await _pump();

        final messages = local.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpMessageEntry>()
            .map(
              (entry) => (
                entry.role,
                entry.content
                    .whereType<AcpTextContent>()
                    .map((b) => b.text)
                    .join(),
              ),
            )
            .toList();
        expect(messages, [
          (AcpMessageRole.user, 'hello world'),
          (AcpMessageRole.user, 'edited steer'),
          (AcpMessageRole.agent, 'done'),
        ]);
      });

      test('ACP v2 chunked steer echo promotes prompt above reply and avoids duplicates on pre-ACK upsert and ACK', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('first')]);
        await _pump();
        server
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushV2State(key.acpSessionId, 'running')
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'srv-a1',
            'content': {'type': 'text', 'text': 'working'},
          });
        await _pump();

        String? steerId;
        final steered = local.prompt(key, const [
          AcpTextContent('follow up'),
        ], onQueued: (id) => steerId = id);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();

        // Steer echo arrives as chunks, followed by the reply and a pre-ACK
        // user_message upsert for srv-2, all before the steer ACK.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'srv-2',
            'content': {'type': 'text', 'text': 'follow '},
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'srv-2',
            'content': {'type': 'text', 'text': 'up'},
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'srv-a2',
            'content': {'type': 'text', 'text': 'steer reply'},
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': [
              {'type': 'text', 'text': 'follow up (edited)'},
            ],
          })
          ..ackNextV2Prompt(messageId: 'srv-2')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');

        expect(await steerCall, AcpSteeringOutcome.injected);
        expect((await first).stopReason, AcpStopReason.endTurn);
        expect((await steered).stopReason, AcpStopReason.endTurn);
        await _pump();

        final timeline = local.state.byKeyValue(key.value)!.timeline;
        expect(timeline.queuedPrompts, isEmpty);
        final messages = timeline.entries
            .whereType<AcpMessageEntry>()
            .map(
              (entry) => (
                entry.role,
                entry.content
                    .whereType<AcpTextContent>()
                    .map((b) => b.text)
                    .join(),
              ),
            )
            .toList();
        expect(messages, [
          (AcpMessageRole.user, 'first'),
          (AcpMessageRole.agent, 'working'),
          (AcpMessageRole.user, 'follow up (edited)'),
          (AcpMessageRole.agent, 'steer reply'),
        ]);
      });

      test('ACP v2 identical steer reconciles reversed-ID partial echo on Turn 1 ACK without stalling queue', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('hello world')]);
        String? steerId;
        final steered = local.prompt(key, const [
          AcpTextContent('hello world'),
        ], onQueued: (id) => steerId = id);
        final third = local.prompt(key, const [AcpTextContent('third prompt')]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        expect(server.heldPromptCount, 2);

        // Partial steer echo on srv-1 arrives first (speculatively classified
        // as prior), then Turn 1 ACKs with srv-2, then steer chunk 2 arrives
        // on srv-1 while Turn 1 is still active, and Turn 1 goes idle before
        // the steer ACK.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'srv-1',
            'content': {'type': 'text', 'text': 'hello '},
          })
          ..ackNextV2Prompt(messageId: 'srv-2')
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'srv-1',
            'content': {'type': 'text', 'text': 'world'},
          })
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        await _pump();

        expect((await first).stopReason, AcpStopReason.endTurn);

        // Steer ACK arrives after idle; because the reconciled steer echo
        // completed during Turn 1, Turn 2 must NOT be adopted and the queue
        // must dispatch the third prompt.
        server.ackNextV2Prompt(messageId: 'srv-1');
        expect(await steerCall, AcpSteeringOutcome.injected);
        expect((await steered).stopReason, AcpStopReason.endTurn);
        await _pump();

        expect(server.promptInputs, hasLength(3));
        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await third).stopReason, AcpStopReason.endTurn);
      });

      test('ACP v2 identical steer repairs reversed pre-ACK full echoes and edits in timeline on ACK', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('same text')]);
        String? steerId;
        final steered = local.prompt(key, const [
          AcpTextContent('same text'),
        ], onQueued: (id) => steerId = id);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        expect(server.heldPromptCount, 2);

        // Steer echo (srv-2) and its pre-ACK edit arrive first, followed by
        // original echo (srv-1), all before either prompt ACK.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': [
              {'type': 'text', 'text': 'same text'},
            ],
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': [
              {'type': 'text', 'text': 'steered (edited)'},
            ],
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-1',
            'content': [
              {'type': 'text', 'text': 'same text'},
            ],
          });
        await _pump();

        // Turn 1 ACK (srv-1) repairs the timeline immediately even before
        // Turn 1 goes idle.
        server.ackNextV2Prompt(messageId: 'srv-1');
        await _pump();

        List<(AcpMessageRole, String)> userMessages() => local.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpMessageEntry>()
            .map(
              (entry) => (
                entry.role,
                entry.content
                    .whereType<AcpTextContent>()
                    .map((b) => b.text)
                    .join(),
              ),
            )
            .toList();

        expect(userMessages(), [
          (AcpMessageRole.user, 'same text'),
          (AcpMessageRole.user, 'steered (edited)'),
        ]);

        // Steer ACK (srv-2) and post-ACK edit on srv-1 target the original
        // prompt, not the steered one.
        server
          ..ackNextV2Prompt(messageId: 'srv-2')
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-1',
            'content': [
              {'type': 'text', 'text': 'original (edited)'},
            ],
          })
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect(await steerCall, AcpSteeringOutcome.injected);
        expect((await first).stopReason, AcpStopReason.endTurn);
        expect((await steered).stopReason, AcpStopReason.endTurn);

        expect(userMessages(), [
          (AcpMessageRole.user, 'original (edited)'),
          (AcpMessageRole.user, 'steered (edited)'),
        ]);
      });

      test('ACP v2 identical steer ignores subagent tool updates so original echo is not mistaken for steer', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('same text')]);
        String? steerId;
        var steeredDone = false;
        final steered = local
            .prompt(key, const [
              AcpTextContent('same text'),
            ], onQueued: (id) => steerId = id)
            .whenComplete(() => steeredDone = true);
        final third = local.prompt(key, const [AcpTextContent('after turn 2')]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        expect(server.heldPromptCount, 2);

        // A subagent tool call arrives while Turn 1's ACK is still delayed; it
        // must not clear the ignored prior echo for Turn 1.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'sub-tool-1',
            'title': 'Read file',
            'status': 'in_progress',
            '_meta': {'parentToolCallId': 'task-1'},
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-1',
            'content': [
              {'type': 'text', 'text': 'same text'},
            ],
          })
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        await _pump();

        expect((await first).stopReason, AcpStopReason.endTurn);

        // The actual steer starts Turn 2; steered must stay active and block
        // prompt 3 until Turn 2 goes idle.
        server
          ..pushV2State(key.acpSessionId, 'running')
          ..ackNextV2Prompt(messageId: 'srv-2');
        expect(await steerCall, AcpSteeringOutcome.injected);
        await _pump();

        expect(steeredDone, isFalse);
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );
        expect(server.promptInputs, hasLength(2));

        server.pushV2State(key.acpSessionId, 'idle', stopReason: 'max_tokens');
        expect((await steered).stopReason, AcpStopReason.maxTokens);
        await _pump();

        expect(server.promptInputs, hasLength(3));
        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await third).stopReason, AcpStopReason.endTurn);
      });

      test('ACP v2 Turn 1 idle before own ACK with steer ACK arriving first preserves Turn 1 completion and tracks Turn 2', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('turn 1')]);
        String? steerId;
        var steeredDone = false;
        final steered = local
            .prompt(key, const [
              AcpTextContent('turn 2 steer'),
            ], onQueued: (id) => steerId = id)
            .whenComplete(() => steeredDone = true);
        final third = local.prompt(key, const [AcpTextContent('turn 3')]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        expect(server.heldPromptCount, 2);

        final turn1Id = server.takeNextHeldPromptId();
        final steerReqId = server.takeNextHeldPromptId();

        // Turn 1 goes idle before its own ACK, then the steer ACK arrives
        // first and Turn 2 starts running before Turn 1's ACK arrives.
        server
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn')
          ..pushRawChunk([
            {
              'jsonrpc': '2.0',
              'id': steerReqId,
              'result': {'messageId': 'srv-2'},
            },
          ])
          ..pushV2State(key.acpSessionId, 'running');
        await _pump();

        expect(steeredDone, isFalse);
        expect(server.promptInputs, hasLength(2));

        // Now Turn 1's ACK arrives; Turn 1 completes with its preserved
        // buffered end_turn, and Turn 2 is adopted while still running.
        server.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': turn1Id,
            'result': {'messageId': 'srv-1'},
          },
        ]);
        expect((await first).stopReason, AcpStopReason.endTurn);
        expect(await steerCall, AcpSteeringOutcome.injected);
        await _pump();

        expect(steeredDone, isFalse);
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );
        expect(server.promptInputs, hasLength(2));

        // Turn 2 finishes with max_tokens, then Turn 3 dispatches.
        server.pushV2State(key.acpSessionId, 'idle', stopReason: 'max_tokens');
        expect((await steered).stopReason, AcpStopReason.maxTokens);
        await _pump();

        expect(server.promptInputs, hasLength(3));
        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await third).stopReason, AcpStopReason.endTurn);
      });

      test('ACP v2 Turn 1 idle before own ACK with Turn 2 finishing before Turn 1 ACK preserves both outcomes', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('turn 1')]);
        String? steerId;
        final steered = local.prompt(key, const [
          AcpTextContent('turn 2 steer'),
        ], onQueued: (id) => steerId = id);
        final third = local.prompt(key, const [AcpTextContent('turn 3')]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        expect(server.heldPromptCount, 2);

        final turn1Id = server.takeNextHeldPromptId();
        final steerReqId = server.takeNextHeldPromptId();
        final steeredError = expectLater(
          steered,
          throwsA(
            isA<AcpPromptFailedMidTurnException>().having(
              (error) => error.cause,
              'cause',
              isA<AcpRemoteException>().having(
                (error) => error.message,
                'message',
                'turn 2 failed before turn 1 ack',
              ),
            ),
          ),
        );

        // Turn 1 goes idle, steer ACKs first, Turn 2 runs and fails — all
        // before Turn 1's ACK arrives.
        server
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn')
          ..pushRawChunk([
            {
              'jsonrpc': '2.0',
              'id': steerReqId,
              'result': {'messageId': 'srv-2'},
            },
          ])
          ..pushV2State(key.acpSessionId, 'running')
          ..pushV2State(
            key.acpSessionId,
            'idle',
            stopReason: 'error',
            error: {
              'code': -32000,
              'message': 'turn 2 failed before turn 1 ack',
            },
          );
        await _pump();

        // Turn 1 ACK settles Turn 1 with end_turn and hands off Turn 2's error.
        server.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': turn1Id,
            'result': {'messageId': 'srv-1'},
          },
        ]);
        expect((await first).stopReason, AcpStopReason.endTurn);
        expect(await steerCall, AcpSteeringOutcome.injected);
        await steeredError;
        await _pump();

        expect(server.promptInputs, hasLength(3));
        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await third).stopReason, AcpStopReason.endTurn);
      });

      test('ACP v2 adopts steer turn when Turn 1 rejects before steer ACK and running in the same chunk', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('turn 1')]);
        String? steerId;
        var steeredDone = false;
        final steered = local
            .prompt(key, const [
              AcpTextContent('turn 2 steer'),
            ], onQueued: (id) => steerId = id)
            .whenComplete(() => steeredDone = true);
        final third = local.prompt(key, const [AcpTextContent('turn 3')]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        expect(server.heldPromptCount, 2);

        final turn1Id = server.takeNextHeldPromptId();
        final steerReqId = server.takeNextHeldPromptId();

        // Deliver Turn 1's -32800 error, Steer's ACK, and Turn 2's running
        // update in a single transport chunk.
        server.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': turn1Id,
            'error': {'code': -32800, 'message': 'Cancelled before insertion'},
          },
          {
            'jsonrpc': '2.0',
            'id': steerReqId,
            'result': {'messageId': 'srv-2'},
          },
          {
            'jsonrpc': '2.0',
            'method': 'session/update',
            'params': {
              'sessionId': key.acpSessionId,
              'update': {'sessionUpdate': 'state_update', 'state': 'running'},
            },
          },
        ]);
        await _pump();

        expect((await first).stopReason, AcpStopReason.cancelled);
        expect(await steerCall, AcpSteeringOutcome.injected);
        expect(steeredDone, isFalse);
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );
        // Turn 3 must stay queued while adopted Turn 2 is running.
        expect(server.promptInputs, hasLength(2));

        server.pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await steered).stopReason, AcpStopReason.endTurn);
        await _pump();

        expect(server.promptInputs, hasLength(3));
        server
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await third).stopReason, AcpStopReason.endTurn);
      });

      test('ACP v2 transfers detached turn monitor to adopted steer turn after prior idle before status poll', () async {
        final localConnector = _FakeConnector(
          serverFactory: (_, _) =>
              _FakeAcpServer(protocolV2: true)..holdPrompts = true,
        );
        final local = buildManagerWith(localConnector);
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        final initialServer = localConnector.servers[key.bridgeId]!;

        // Start Turn 1, detach while it runs, and reattach with the bridge
        // reporting 1 turn still in flight so the detached turn monitor runs.
        final turn1 = local.prompt(key, const [AcpTextContent('detached 1')]);
        final turn1Error = expectLater(
          turn1,
          throwsA(isA<AcpConnectionClosedException>()),
        );
        await _pump();
        initialServer
          ..ackNextV2Prompt(messageId: 'srv-1')
          ..pushV2State(key.acpSessionId, 'running');
        await _pump();
        localConnector.bridgeStatusInFlightTurnCount = 1;

        await local.detachSession(key);
        await turn1Error;

        final reattached = await local.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/workspace/app',
        );
        expect(reattached, isA<AcpSessionLaunchStarted>());
        final attachedServer = localConnector.servers[key.bridgeId]!;
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );

        String? steerId;
        var steeredDone = false;
        final steered = local
            .prompt(key, const [
              AcpTextContent('adopted after detached'),
            ], onQueued: (id) => steerId = id)
            .whenComplete(() => steeredDone = true);
        final third = local.prompt(key, const [AcpTextContent('after turn 2')]);
        await _pump();

        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        expect(attachedServer.heldPromptCount, 1);

        // Detached Turn 1 goes idle and Steer starts Turn 2 while the status
        // poll still reports inFlightTurnCount == 1.
        attachedServer
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn')
          ..ackNextV2Prompt(messageId: 'srv-2')
          ..pushV2State(key.acpSessionId, 'running');
        await _pump();

        expect(await steerCall, AcpSteeringOutcome.injected);
        expect(steeredDone, isFalse);
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );
        expect(attachedServer.promptInputs, hasLength(1));

        // Failing adopted Turn 2 must reach the steered prompt's future rather
        // than completing prematurely with `unknown`.
        final steeredError = expectLater(
          steered,
          throwsA(
            isA<AcpPromptFailedMidTurnException>().having(
              (error) => error.cause,
              'cause',
              isA<AcpRemoteException>().having(
                (error) => error.message,
                'message',
                'adopted turn 2 failed',
              ),
            ),
          ),
        );
        localConnector.bridgeStatusInFlightTurnCount = 0;
        attachedServer.pushV2State(
          key.acpSessionId,
          'idle',
          stopReason: 'error',
          error: {'code': -32000, 'message': 'adopted turn 2 failed'},
        );
        await steeredError;
        await _pump();

        expect(attachedServer.promptInputs, hasLength(2));
        attachedServer
          ..ackNextV2Prompt(messageId: 'srv-3')
          ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await third).stopReason, AcpStopReason.endTurn);
      });

      test('ACP v2 repeated steer adoptions hand off cleanly across consecutive turns', () async {
        final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        var active = local.prompt(key, const [AcpTextContent('turn 0')]);
        await _pump();
        server
          ..ackNextV2Prompt(messageId: 'srv-0')
          ..pushV2State(key.acpSessionId, 'running');
        await _pump();

        for (var i = 1; i <= 4; i++) {
          String? steerId;
          var nextDone = false;
          final next = local
              .prompt(key, [
                AcpTextContent('turn $i'),
              ], onQueued: (id) => steerId = id)
              .whenComplete(() => nextDone = true);
          await _pump();

          final steerCall = local.steerQueuedPrompt(key, steerId!);
          await _pump();

          // Previous turn finishes right before this steer ACKs, so each steer
          // is adopted as a fresh turn.
          server
            ..pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn')
            ..ackNextV2Prompt(messageId: 'srv-$i')
            ..pushV2State(key.acpSessionId, 'running');
          expect((await active).stopReason, AcpStopReason.endTurn);
          expect(await steerCall, AcpSteeringOutcome.injected);
          expect(nextDone, isFalse);
          expect(
            local.state.byKeyValue(key.value)!.promptStatus,
            AcpPromptStatus.streaming,
          );
          active = next;
        }

        server.pushV2State(key.acpSessionId, 'idle', stopReason: 'end_turn');
        expect((await active).stopReason, AcpStopReason.endTurn);
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );
      });

      test(
        'ACP v2 steer cancelled before insertion completes as cancelled',
        () async {
          final server = _FakeAcpServer(protocolV2: true)..holdPrompts = true;
          final local = buildManagerWith(
            _FakeConnector(serverFactory: (_, _) => server),
          );
          final started = await local.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.claudeAgent,
            cwd: '/workspace/app',
          );
          final key = (started as AcpSessionLaunchStarted).key;

          final active = local.prompt(key, const [AcpTextContent('active')]);
          await _pump();
          server
            ..ackNextV2Prompt(messageId: 'srv-1')
            ..pushV2State(key.acpSessionId, 'running');
          await _pump();

          String? queuedId;
          final steered = local.prompt(key, const [
            AcpTextContent('cancelled steer'),
          ], onQueued: (id) => queuedId = id);
          await _pump();

          final steerCall = local.steerQueuedPrompt(key, queuedId!);
          await _pump();
          server.cancelNextHeldPrompt();

          expect(await steerCall, isNull);
          expect((await steered).stopReason, AcpStopReason.cancelled);
          expect(
            local.state.byKeyValue(key.value)!.timeline.queuedPrompts,
            isEmpty,
          );

          server.pushV2State(key.acpSessionId, 'idle', stopReason: 'cancelled');
          expect((await active).stopReason, AcpStopReason.cancelled);
        },
      );

      test('Copilot CLI steers via concurrent session/prompt without session/cancel', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!..holdPrompts = true;

        final first = manager.prompt(key, const [AcpTextContent('first')]);
        await _pump();
        final firstId = server.takeNextHeldPromptId();

        final second = manager.prompt(key, const [AcpTextContent('second')]);
        String? steerId;
        final steer = manager.prompt(key, const [
          AcpTextContent('steer now'),
        ], onQueued: (id) => steerId = id);
        await _pump();

        expect(
          await manager.steerQueuedPrompt(key, steerId!),
          AcpSteeringOutcome.injected,
        );
        expect(server.cancelledSessions, isEmpty);
        expect(server.steeringRequests, isEmpty);
        expect(server.promptInputs, [
          [const AcpTextContent('first').toJson()],
          [const AcpTextContent('steer now').toJson()],
        ]);
        final steerRpcId = server.takeNextHeldPromptId();

        // Provider echoes for both prompts are suppressed without duplicates.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'content': {'type': 'text', 'text': 'steer now'},
          })
          ..pushRawChunk([
            {
              'jsonrpc': '2.0',
              'id': firstId,
              'result': {'stopReason': 'cancelled'},
            },
          ]);
        expect((await first).stopReason, AcpStopReason.cancelled);
        await _pump();

        // Turn remains streaming and `second` stays queued while steer runs.
        expect(
          manager.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );
        expect(server.promptInputs, hasLength(2));

        // Repeated steer while the first steer is still running.
        String? steer2Id;
        final steer2 = manager.prompt(key, const [
          AcpTextContent('steer again'),
        ], onQueued: (id) => steer2Id = id);
        await _pump();
        expect(
          await manager.steerQueuedPrompt(key, steer2Id!),
          AcpSteeringOutcome.injected,
        );
        expect(server.cancelledSessions, isEmpty);
        final steer2RpcId = server.takeNextHeldPromptId();

        // Settle steer2 BEFORE steer1 (out-of-order) and verify steer2's stopReason wins.
        server.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': steer2RpcId,
            'result': {'stopReason': 'end_turn'},
          },
        ]);
        expect((await steer2).stopReason, AcpStopReason.endTurn);
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );

        server.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': steerRpcId,
            'result': {'stopReason': 'cancelled'},
          },
        ]);
        expect((await steer).stopReason, AcpStopReason.cancelled);
        await _pump();

        // Once all concurrent prompts settle, `second` dispatches next.
        expect(server.promptInputs, [
          [const AcpTextContent('first').toJson()],
          [const AcpTextContent('steer now').toJson()],
          [const AcpTextContent('steer again').toJson()],
          [const AcpTextContent('second').toJson()],
        ]);
        server.completeNextPrompt();
        await second;
        await _pump();

        final userTexts = manager.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpMessageEntry>()
            .where((e) => e.role == AcpMessageRole.user)
            .map((e) => (e.content.single as AcpTextContent).text)
            .toList();
        expect(userTexts, ['first', 'steer now', 'steer again', 'second']);
      });

      test('Antigravity steers via concurrent session/prompt, declines during pending permission, and rolls back rejected steer', () async {
        final server = _FakeAcpServer()..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.antigravity,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('first')]);
        await _pump();
        final firstId = server.takeNextHeldPromptId();

        String? blockedId;
        final blocked = local.prompt(key, const [
          AcpTextContent('wait'),
        ], onQueued: (id) => blockedId = id);
        await _pump();

        // Pending permission request declines upfront without sending prompt or cancel.
        server.requestPermission(key.acpSessionId, 'tool-1');
        await _pump();
        expect(
          await local.steerQueuedPrompt(key, blockedId!),
          AcpSteeringOutcome.declined,
        );
        expect(server.promptInputs, hasLength(1));
        expect(server.cancelledSessions, isEmpty);

        // Resolve the permission request, then steer and simulate a server rejection
        // while `first` is still active.
        await local.respondToPermission(
          key,
          local.state
              .byKeyValue(key.value)!
              .pendingPermissions
              .single
              .requestKey,
          'allow',
        );
        await _pump();

        final blockedError = expectLater(
          blocked,
          throwsA(isA<AcpRemoteException>()),
        );
        expect(
          await local.steerQueuedPrompt(key, blockedId!),
          AcpSteeringOutcome.injected,
        );
        expect(server.cancelledSessions, isEmpty);
        final steerRpcId = server.takeNextHeldPromptId();

        // Confirmed pre-admission rejection (-32602) rolls back even if `first`
        // emitted output while the steer was in flight.
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'still working'},
          })
          ..pushRawChunk([
            {
              'jsonrpc': '2.0',
              'id': steerRpcId,
              'error': {'code': -32602, 'message': 'invalid params'},
            },
          ]);
        await blockedError;
        await _pump();

        // Turn keeps streaming and `blocked` was removed from timeline.
        final midState = local.state.byKeyValue(key.value)!;
        expect(midState.promptStatus, AcpPromptStatus.streaming);
        expect(midState.error, isNull);
        expect(
          midState.timeline.entries
              .whereType<AcpMessageEntry>()
              .where((e) => e.role == AcpMessageRole.user)
              .map((e) => (e.content.single as AcpTextContent).text)
              .toList(),
          ['first'],
        );

        // An ambiguous/executed -32603 after output preserves the steered user
        // message and surfaces AcpPromptFailedMidTurnException while keeping
        // the overlapping turn active until `first` finishes.
        String? midTurnId;
        final midTurnPrompt = local.prompt(key, const [
          AcpTextContent('may have run'),
        ], onQueued: (id) => midTurnId = id);
        await _pump();
        final midTurnError = expectLater(
          midTurnPrompt,
          throwsA(isA<AcpPromptFailedMidTurnException>()),
        );
        expect(
          await local.steerQueuedPrompt(key, midTurnId!),
          AcpSteeringOutcome.injected,
        );
        final midTurnRpcId = server.takeNextHeldPromptId();
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': ' maybe steer output'},
          })
          ..pushRawChunk([
            {
              'jsonrpc': '2.0',
              'id': midTurnRpcId,
              'error': {'code': -32603, 'message': 'failed'},
            },
          ]);
        await midTurnError;
        await _pump();
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );
        expect(
          local.state
              .byKeyValue(key.value)!
              .timeline
              .entries
              .whereType<AcpMessageEntry>()
              .where((e) => e.role == AcpMessageRole.user)
              .map((e) => (e.content.single as AcpTextContent).text)
              .toList(),
          ['first', 'may have run'],
        );

        server.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': firstId,
            'result': {'stopReason': 'end_turn'},
          },
        ]);
        expect((await first).stopReason, AcpStopReason.endTurn);
        await _pump();
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );
        expect(local.state.byKeyValue(key.value)!.error, isNotNull);
      });

      test('concurrent steer -32603 rejection before output in one read rolls back without failing original turn', () async {
        final server = _FakeAcpServer()..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.antigravity,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        final first = local.prompt(key, const [AcpTextContent('first')]);
        await _pump();
        final firstId = server.takeNextHeldPromptId();

        String? steerId;
        final steerFuture = local.prompt(key, const [
          AcpTextContent('rejected before burst'),
        ], onQueued: (id) => steerId = id);
        await _pump();
        final steerError = expectLater(
          steerFuture,
          throwsA(
            allOf(
              isA<AcpRemoteException>(),
              isNot(isA<AcpPromptFailedMidTurnException>()),
            ),
          ),
        );
        expect(
          await local.steerQueuedPrompt(key, steerId!),
          AcpSteeringOutcome.injected,
        );
        final steerRpcId = server.takeNextHeldPromptId();

        // Deliver the steer's -32603 rejection and the original prompt's
        // subsequent output in a single transport read.
        server.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': steerRpcId,
            'error': {'code': -32603, 'message': 'rejected before output'},
          },
          {
            'jsonrpc': '2.0',
            'method': 'session/update',
            'params': {
              'sessionId': key.acpSessionId,
              'update': {
                'sessionUpdate': 'agent_message_chunk',
                'content': {
                  'type': 'text',
                  'text': 'original output after error',
                },
              },
            },
          },
        ]);
        await steerError;
        await _pump();

        final midState = local.state.byKeyValue(key.value)!;
        expect(midState.promptStatus, AcpPromptStatus.streaming);
        expect(midState.error, isNull);
        expect(
          midState.timeline.entries
              .whereType<AcpMessageEntry>()
              .where((e) => e.role == AcpMessageRole.user)
              .map((e) => (e.content.single as AcpTextContent).text)
              .toList(),
          ['first'],
        );
        expect(
          midState.timeline.entries
              .whereType<AcpMessageEntry>()
              .where((e) => e.role == AcpMessageRole.agent)
              .map((e) => (e.content.single as AcpTextContent).text)
              .join(),
          contains('original output after error'),
        );

        server.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': firstId,
            'result': {'stopReason': 'end_turn'},
          },
        ]);
        expect((await first).stopReason, AcpStopReason.endTurn);
        await _pump();
        final finalState = local.state.byKeyValue(key.value)!;
        expect(finalState.promptStatus, AcpPromptStatus.idle);
        expect(finalState.lastStopReason, AcpStopReason.endTurn);
        expect(finalState.error, isNull);
      });

      test('Copilot concurrent steer reserves position before write completes and settles detached turns cleanly', () async {
        final initialServer = _FakeAcpServer()..holdPrompts = true;
        final reattachedServer = _FakeAcpServer()..holdPrompts = true;
        var nextServer = initialServer;
        final localConnector = _FakeConnector(
          serverFactory: (_, _) => nextServer,
        );
        final local = buildManagerWith(localConnector);
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('first')]);
        await _pump();
        final firstId = initialServer.takeNextHeldPromptId();

        // Hold the steer's transport write and push a reply chunk before onSent
        // runs; the steered user message must stay above that reply.
        String? steerId;
        final steer = local.prompt(key, const [
          AcpTextContent('steer before write'),
        ], onQueued: (id) => steerId = id);
        await _pump();
        final writeGate = Completer<void>();
        initialServer.promptWriteGate = writeGate;
        final steerCall = local.steerQueuedPrompt(key, steerId!);
        await _pump();
        initialServer.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': 'early reply'},
        });
        await _pump();
        writeGate.complete();
        initialServer.promptWriteGate = null;
        expect(await steerCall, AcpSteeringOutcome.injected);
        final steerIdRpc = initialServer.takeNextHeldPromptId();

        final entries = local.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpMessageEntry>()
            .map((e) => (e.role, (e.content.single as AcpTextContent).text))
            .toList();
        expect(entries, [
          (AcpMessageRole.user, 'first'),
          (AcpMessageRole.user, 'steer before write'),
          (AcpMessageRole.agent, 'early reply'),
        ]);

        // Settle the turn, then detach during a new turn and reattach with a
        // detached turn in flight to verify detached concurrent settlement.
        initialServer.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': firstId,
            'result': {'stopReason': 'cancelled'},
          },
          {
            'jsonrpc': '2.0',
            'id': steerIdRpc,
            'result': {'stopReason': 'end_turn'},
          },
        ]);
        await Future.wait([first, steer]);
        await _pump();

        final detachedTurn = local.prompt(key, const [
          AcpTextContent('running remotely'),
        ]);
        final detachedErr = expectLater(
          detachedTurn,
          throwsA(isA<AcpConnectionClosedException>()),
        );
        await _pump();
        localConnector.bridgeStatusInFlightTurnCount = 1;
        await local.detachSession(key);
        await detachedErr;

        nextServer = reattachedServer;
        final reattached = await local.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/workspace/app',
        );
        expect(reattached, isA<AcpSessionLaunchStarted>());
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );

        // A rejected steer after reattachment must leave detached-turn
        // ownership open so subsequent steers still inject while P1 runs.
        String? rejectedDetachedSteerId;
        final rejectedDetachedSteer = local.prompt(key, const [
          AcpTextContent('rejected detached steer'),
        ], onQueued: (id) => rejectedDetachedSteerId = id);
        final rejectedDetachedErr = expectLater(
          rejectedDetachedSteer,
          throwsA(isA<AcpRemoteException>()),
        );
        await _pump();
        expect(
          await local.steerQueuedPrompt(key, rejectedDetachedSteerId!),
          AcpSteeringOutcome.injected,
        );
        final rejectedDetachedRpc = reattachedServer.takeNextHeldPromptId();
        reattachedServer.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': rejectedDetachedRpc,
            'error': {'code': -32602, 'message': 'Invalid params'},
          },
        ]);
        await rejectedDetachedErr;
        await _pump();
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );

        String? detachedSteerId;
        final detachedSteer = local.prompt(key, const [
          AcpTextContent('steer detached'),
        ], onQueued: (id) => detachedSteerId = id);
        final queuedAfter = local.prompt(key, const [
          AcpTextContent('queued after detached'),
        ]);
        await _pump();
        expect(
          await local.steerQueuedPrompt(key, detachedSteerId!),
          AcpSteeringOutcome.injected,
        );
        final detachedSteerRpc = reattachedServer.takeNextHeldPromptId();

        // Steer finishes with stopReason/usage BEFORE the bridge poll sees idle.
        reattachedServer.pushRawChunk([
          {
            'jsonrpc': '2.0',
            'id': detachedSteerRpc,
            'result': {
              'stopReason': 'max_tokens',
              'usage': {
                'totalTokens': 30,
                'inputTokens': 10,
                'outputTokens': 20,
              },
            },
          },
        ]);
        expect((await detachedSteer).stopReason, AcpStopReason.maxTokens);
        await _pump();
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );

        // Once the bridge reports idle, the session applies the retained result,
        // refreshes setup, transitions to idle, and drains the queued follow-up.
        AcpStopReason? finalizedStopReason;
        int? finalizedOutputTokens;
        final stateSub = local.states.listen((state) {
          final current = state.byKeyValue(key.value);
          if (current?.lastStopReason == AcpStopReason.maxTokens) {
            finalizedStopReason = current!.lastStopReason;
            finalizedOutputTokens = current.lastTurnUsage?.outputTokens;
          }
        });
        addTearDown(stateSub.cancel);
        localConnector.bridgeStatusInFlightTurnCount = 0;
        await _pump();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await _pump();

        expect(finalizedStopReason, AcpStopReason.maxTokens);
        expect(finalizedOutputTokens, 20);
        expect(reattachedServer.promptInputs, hasLength(3));
        reattachedServer.completeNextPrompt();
        expect((await queuedAfter).stopReason, AcpStopReason.endTurn);
        await _pump();
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );
      });

      test('writer takeover settles overlapping concurrent v1 prompts by request ID', () async {
        final server = _FakeAcpServer()..holdPrompts = true;
        final deliveries = <Object, AcpInputDelivery>{};
        final localConnector = _FakeConnector(serverFactory: (_, _) => server)
          ..promptDeliveryByRequestId = (_, requestId) =>
              deliveries[requestId] ?? AcpInputDelivery.notSent;
        final local = buildManagerWith(localConnector);
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('delivered p1')]);
        await _pump();
        final firstRpcId = server.takeNextHeldPromptId();

        String? steerId;
        final steer = local.prompt(key, const [
          AcpTextContent('dropped steer'),
        ], onQueued: (id) => steerId = id);
        await _pump();
        expect(
          await local.steerQueuedPrompt(key, steerId!),
          AcpSteeringOutcome.injected,
        );
        final steerRpcId = server.takeNextHeldPromptId();

        deliveries[firstRpcId] = AcpInputDelivery.delivered;
        deliveries[steerRpcId] = AcpInputDelivery.notSent;

        final firstErr = expectLater(
          first,
          throwsA(
            isA<AcpInputHeldElsewhereException>().having(
              (e) => e.delivery,
              'delivery',
              AcpInputDelivery.delivered,
            ),
          ),
        );
        final steerErr = expectLater(
          steer,
          throwsA(
            isA<AcpInputHeldElsewhereException>().having(
              (e) => e.delivery,
              'delivery',
              AcpInputDelivery.notSent,
            ),
          ),
        );

        localConnector
            .statesFor(key.bridgeId)
            .add(
              MonkeyMuxAcpTransportState(
                status: MonkeyMuxAcpTransportStatus.heldElsewhere,
                bridgeId: key.bridgeId,
                lastDeliveredSequence: 0,
                writer: MonkeyMuxAcpRemoteWriter(
                  label: 'iPhone',
                  lastActiveAt: DateTime.utc(2026),
                  leaseLost: true,
                ),
              ),
            );
        await server.close();
        await Future.wait([firstErr, steerErr]);
        await _pump();

        final userTexts = local.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpMessageEntry>()
            .where((e) => e.role == AcpMessageRole.user)
            .map((e) => (e.content.single as AcpTextContent).text)
            .toList();
        expect(userTexts, ['delivered p1']);
      });

      test('non-native v1 agents interrupt the active turn and promote the steered prompt', () async {
        final server = _FakeAcpServer()..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.pi,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('first')]);
        await _pump();
        final second = local.prompt(key, const [AcpTextContent('second')]);
        String? thirdId;
        final third = local.prompt(key, const [
          AcpTextContent('third'),
        ], onQueued: (id) => thirdId = id);
        await _pump();

        final outcome = await local.steerQueuedPrompt(key, thirdId!);
        expect(outcome, AcpSteeringOutcome.interrupted);
        expect(server.steeringRequests, isEmpty);
        expect(server.cancelledSessions, [key.acpSessionId]);
        expect(
          local.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.cancelling,
        );
        // Promoted ahead of `second` in the timeline queue.
        expect(
          local.state
              .byKeyValue(key.value)!
              .timeline
              .queuedPrompts
              .map((entry) => (entry.content.single as AcpTextContent).text)
              .toList(),
          ['third', 'second'],
        );

        // Once the cancelled turn ends, `third` dispatches before `second`.
        server.completeNextPrompt(stopReason: 'cancelled');
        expect((await first).stopReason, AcpStopReason.cancelled);
        await _pump();
        expect(server.promptInputs, [
          [const AcpTextContent('first').toJson()],
          [const AcpTextContent('third').toJson()],
        ]);

        server.completeNextPrompt();
        await third;
        await _pump();
        expect(server.promptInputs, [
          [const AcpTextContent('first').toJson()],
          [const AcpTextContent('third').toJson()],
          [const AcpTextContent('second').toJson()],
        ]);

        server.completeNextPrompt();
        await second;
      });

      test('interrupt-and-steer returns declined and keeps queue order when cancel fails', () async {
        final server = _FakeAcpServer(failCancel: true)..holdPrompts = true;
        final local = buildManagerWith(
          _FakeConnector(serverFactory: (_, _) => server),
        );
        final started = await local.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.pi,
          cwd: '/workspace/app',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        final first = local.prompt(key, const [AcpTextContent('first')]);
        await _pump();
        final second = local.prompt(key, const [AcpTextContent('second')]);
        String? thirdId;
        final third = local.prompt(key, const [
          AcpTextContent('third'),
        ], onQueued: (id) => thirdId = id);
        await _pump();

        final firstFailure = expectLater(first, throwsA(isA<Object>()));
        final secondFailure = expectLater(
          second,
          throwsA(isA<AcpPromptNotSentException>()),
        );
        final thirdFailure = expectLater(
          third,
          throwsA(isA<AcpPromptNotSentException>()),
        );

        expect(
          await local.steerQueuedPrompt(key, thirdId!),
          AcpSteeringOutcome.declined,
        );
        await firstFailure;
        await secondFailure;
        await thirdFailure;
        expect(server.promptInputs, [
          [const AcpTextContent('first').toJson()],
        ]);
      });

      for (final (label, reason, errorCode) in [
        ('reason unsupported', 'unsupported', null),
        ('method not found (-32601)', null, -32601),
      ]) {
        test(
          '_session/steering falls back to interrupt-and-steer on $label',
          () async {
            final server = _FakeAcpServer(
              supportsSteering: true,
              steeringAgentInfo: const {
                'name': '@agentclientprotocol/codex-acp',
                'version': '2.4.0',
              },
              steeringReason: reason,
              steeringErrorCode: errorCode,
            )..holdPrompts = true;
            final local = buildManagerWith(
              _FakeConnector(serverFactory: (_, _) => server),
            );
            final started = await local.startNewSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.codex,
              cwd: '/workspace/app',
            );
            final key = (started as AcpSessionLaunchStarted).key;

            final first = local.prompt(key, const [AcpTextContent('first')]);
            await _pump();
            final second = local.prompt(key, const [AcpTextContent('second')]);
            String? thirdId;
            final third = local.prompt(key, const [
              AcpTextContent('third'),
            ], onQueued: (id) => thirdId = id);
            await _pump();

            final steerCall = local.steerQueuedPrompt(key, thirdId!);
            await _pump();
            expect(server.steeringRequests, hasLength(1));

            server.steeringGate.complete('promptRequired');
            expect(await steerCall, AcpSteeringOutcome.interrupted);
            expect(server.cancelledSessions, [key.acpSessionId]);
            expect(
              local.state.byKeyValue(key.value)!.promptStatus,
              AcpPromptStatus.cancelling,
            );

            server.completeNextPrompt(stopReason: 'cancelled');
            expect((await first).stopReason, AcpStopReason.cancelled);
            await _pump();
            expect(server.promptInputs, [
              [const AcpTextContent('first').toJson()],
              [const AcpTextContent('third').toJson()],
            ]);

            server.completeNextPrompt();
            await third;
            await _pump();
            server.completeNextPrompt();
            await second;
          },
        );
      }

      test('cancelQueuedPrompt removes one queued message without affecting '
          'siblings or the active turn', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!..holdPrompts = true;

        final first = manager.prompt(key, const [AcpTextContent('first')]);
        await _pump();
        String? secondId;
        final second = manager.prompt(key, const [
          AcpTextContent('cancel me'),
        ], onQueued: (id) => secondId = id);
        final secondCancelled = expectLater(
          second,
          throwsA(isA<AcpQueuedPromptCancelledException>()),
        );
        final third = manager.prompt(key, const [AcpTextContent('third')]);
        await _pump();

        expect(secondId, isNotNull);
        expect(manager.cancelQueuedPrompt(key, secondId!), isTrue);
        // Cancelling twice or cancelling an unknown ID is a no-op.
        expect(manager.cancelQueuedPrompt(key, secondId!), isFalse);
        expect(manager.cancelQueuedPrompt(key, 'unknown-id'), isFalse);
        await secondCancelled;

        final queuedTexts = manager.state
            .byKeyValue(key.value)!
            .timeline
            .queuedPrompts
            .map((entry) => (entry.content.single as AcpTextContent).text)
            .toList();
        expect(queuedTexts, ['third']);

        server.completeNextPrompt();
        await first;
        await _pump();
        expect(server.promptInputs, [
          [const AcpTextContent('first').toJson()],
          [const AcpTextContent('third').toJson()],
        ]);

        server.completeNextPrompt();
        await third;
      });

      test(
        'editing a queued prompt holds its dispatch and replaces it in-place',
        () async {
          final key = await startCopilot();
          final server = connector.servers[key.bridgeId]!..holdPrompts = true;

          final first = manager.prompt(key, const [AcpTextContent('active')]);
          await _pump();
          String? secondId;
          final second = manager.prompt(key, const [
            AcpTextContent('old second'),
          ], onQueued: (id) => secondId = id);
          String? thirdId;
          final third = manager.prompt(key, const [
            AcpTextContent('third'),
          ], onQueued: (id) => thirdId = id);
          await _pump();

          final editingContent = manager.beginEditingQueuedPrompt(
            key,
            secondId!,
          );
          expect(editingContent, isNotNull);
          expect((editingContent!.single as AcpTextContent).text, 'old second');
          expect(
            manager.state.byKeyValue(key.value)!.editingQueuedMessageId,
            secondId,
          );

          // The active turn finishes while the user is still editing second.
          // Neither second nor third may dispatch until editing finishes.
          server.completeNextPrompt();
          await first;
          await _pump();
          expect(server.promptInputs, hasLength(1));
          expect(
            manager.state
                .byKeyValue(key.value)!
                .timeline
                .queuedPrompts
                .map((entry) => entry.messageId),
            [secondId, thirdId],
          );

          // Replacing updates the queued entry in-place and immediately
          // dispatches the updated prompt now that the session is idle.
          expect(
            manager.replaceQueuedPrompt(key, secondId!, const [
              AcpTextContent('new second'),
            ]),
            isTrue,
          );
          expect(
            manager.state.byKeyValue(key.value)!.editingQueuedMessageId,
            isNull,
          );
          await _pump();
          expect(server.promptInputs, [
            [const AcpTextContent('active').toJson()],
            [const AcpTextContent('new second').toJson()],
          ]);

          server.completeNextPrompt();
          await second;
          await _pump();
          expect(server.promptInputs, [
            [const AcpTextContent('active').toJson()],
            [const AcpTextContent('new second').toJson()],
            [const AcpTextContent('third').toJson()],
          ]);

          server.completeNextPrompt();
          await third;
        },
      );

      test(
        'endEditingQueuedPrompt resumes dispatch and steering refuses edited '
        'or steering prompts',
        () async {
          final server = _FakeAcpServer(supportsSteering: true)
            ..holdPrompts = true;
          final local = buildManagerWith(
            _FakeConnector(serverFactory: (_, _) => server),
          );
          final started = await local.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.codex,
            cwd: '/workspace/app',
          );
          final key = (started as AcpSessionLaunchStarted).key;

          final first = local.prompt(key, const [AcpTextContent('active')]);
          await _pump();
          String? waitingId;
          final waiting = local.prompt(key, const [
            AcpTextContent('follow up'),
          ], onQueued: (id) => waitingId = id);
          await _pump();

          // While editing, steer is declined / ignored.
          expect(local.beginEditingQueuedPrompt(key, waitingId!), isNotNull);
          expect(await local.steerQueuedPrompt(key, waitingId!), isNull);
          expect(server.steeringRequests, isEmpty);

          // Ending edit allows steering again, and while steering is in flight,
          // edit and cancel are both refused.
          local.endEditingQueuedPrompt(key, waitingId!);
          expect(
            local.state.byKeyValue(key.value)!.editingQueuedMessageId,
            isNull,
          );
          final steer = local.steerQueuedPrompt(key, waitingId!);
          await _pump();
          expect(local.beginEditingQueuedPrompt(key, waitingId!), isNull);
          expect(local.cancelQueuedPrompt(key, waitingId!), isFalse);

          server.steeringGate.complete('promptRequired');
          expect(await steer, AcpSteeringOutcome.declined);

          // Now hold edit again, finish active turn, then end edit to resume.
          expect(local.beginEditingQueuedPrompt(key, waitingId!), isNotNull);
          server.completeNextPrompt();
          await first;
          await _pump();
          expect(server.promptInputs, hasLength(1));

          local.endEditingQueuedPrompt(key, waitingId!);
          await _pump();
          expect(server.promptInputs, hasLength(2));
          server.completeNextPrompt();
          await waiting;
        },
      );

      test(
        'a queued prompt starts its own reply after the previous turn tail',
        () async {
          final key = await startCopilot();
          final server = connector.servers[key.bridgeId]!..holdPrompts = true;
          final first = manager.prompt(key, const [AcpTextContent('first')]);
          await _pump();
          final second = manager.prompt(key, const [AcpTextContent('second')]);
          await _pump();

          // More unlabelled chunks than one update-pump turn applies, arriving
          // together with the first turn's response.
          for (var index = 0; index < 20; index++) {
            server.pushUpdate(key.acpSessionId, {
              'sessionUpdate': 'agent_message_chunk',
              'content': {'type': 'text', 'text': 'a$index '},
            });
          }
          server.completeNextPrompt();
          await first;
          await _pump();
          server.pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'second reply'},
          });
          await _pump();

          final transcript = manager.state
              .byKeyValue(key.value)!
              .timeline
              .entries
              .whereType<AcpMessageEntry>()
              .map(
                (entry) => entry.content
                    .whereType<AcpTextContent>()
                    .map((block) => block.text)
                    .join(),
              )
              .toList();
          expect(transcript, [
            'first',
            List.generate(20, (index) => 'a$index ').join(),
            'second',
            'second reply',
          ]);
          server.completeNextPrompt();
          await second;
        },
      );

      group('what a chat missed', () {
        const missed = 40;

        /// Every number of messages the chat showed, without repeats.
        List<int> shownCounts(AcpSessionManager manager, AcpSessionKey key) {
          final counts = <int>[];
          void note(AcpSessionManagerState state) {
            final count = state.byKeyValue(key.value)?.timeline.entries.length;
            if (count != null && counts.lastOrNull != count) counts.add(count);
          }

          note(manager.state);
          final sub = manager.states.listen(note);
          addTearDown(sub.cancel);
          return counts;
        }

        /// The bridge sends what was missed, in several reads.
        Future<void> replay(_FakeAcpServer server, AcpSessionKey key) async {
          for (var index = 0; index < missed; index++) {
            server.pushUpdate(key.acpSessionId, {
              'sessionUpdate': 'tool_call',
              'toolCallId': 'missed-$index',
              'title': 'Missed $index',
              'status': 'completed',
            });
            if (index.isEven) await Future<void>.delayed(Duration.zero);
          }
        }

        void transport(
          _FakeConnector connector,
          AcpSessionKey key,
          MonkeyMuxAcpTransportStatus status,
        ) => connector
            .statesFor(key.bridgeId)
            .add(
              MonkeyMuxAcpTransportState(
                status: status,
                bridgeId: key.bridgeId,
                lastDeliveredSequence: 0,
              ),
            );

        Future<(AcpSessionManager, _FakeConnector, AcpSessionKey)> start({
          Duration catchUpStep = const Duration(seconds: 2),
        }) async {
          final connector = _FakeConnector();
          final manager = buildManagerWith(connector, catchUpStep: catchUpStep);
          final started = await manager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          connector.servers[key.bridgeId]!.pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'before',
            'title': 'Before',
            'status': 'completed',
          });
          await _waitUntil(
            () =>
                manager.state.byKeyValue(key.value)!.timeline.entries.length ==
                1,
          );
          return (manager, connector, key);
        }

        test('while its connection was down shows in one step', () async {
          final (manager, connector, key) = await start();
          final counts = shownCounts(manager, key);
          final server = connector.servers[key.bridgeId]!;
          connector.waitForReplay = (server) => replay(server, key);
          transport(connector, key, MonkeyMuxAcpTransportStatus.reconnecting);
          transport(connector, key, MonkeyMuxAcpTransportStatus.connected);
          await _waitUntil(() => counts.last == missed + 1);
          expect(counts, [1, missed + 1]);

          // From then on it shows what comes as it comes.
          server.pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'after',
            'title': 'After',
          });
          await _waitUntil(() => counts.last == missed + 2);
          expect(counts, [1, missed + 1, missed + 2]);
        });

        test('while it was not open shows before the agent answers', () async {
          final (manager, connector, key) = await start();
          await manager.detachSession(key);
          final counts = shownCounts(manager, key);
          final setup = Completer<void>();
          addTearDown(() => setup.isCompleted ? null : setup.complete());
          connector
            ..serverFactory = ((_, _) =>
                _FakeAcpServer()..resumeGate = setup.future)
            ..waitForReplay = (server) async {
              transport(connector, key, MonkeyMuxAcpTransportStatus.connected);
              await replay(server, key);
            };
          final reconnect = manager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          await _waitUntil(() => counts.last == missed + 1);
          expect(counts, [1, missed + 1]);
          expect(setup.isCompleted, isFalse);
          setup.complete();
          expect(await reconnect, isA<AcpSessionLaunchStarted>());
          expect(counts, [1, missed + 1]);
        });

        test('shows in steps when it takes long', () async {
          final (manager, connector, key) = await start(
            catchUpStep: Duration.zero,
          );
          final counts = shownCounts(manager, key);
          connector.waitForReplay = (server) => replay(server, key);
          transport(connector, key, MonkeyMuxAcpTransportStatus.reconnecting);
          transport(connector, key, MonkeyMuxAcpTransportStatus.connected);
          await _waitUntil(() => counts.last == missed + 1);
          expect(counts.length, greaterThan(2));
        });

        test('shows what has come when the rest does not', () async {
          final (manager, connector, key) = await start(
            catchUpStep: const Duration(milliseconds: 200),
          );
          final counts = shownCounts(manager, key);
          final never = Completer<void>();
          connector.waitForReplay = (server) async {
            await replay(server, key);
            await never.future;
          };
          transport(connector, key, MonkeyMuxAcpTransportStatus.reconnecting);
          transport(connector, key, MonkeyMuxAcpTransportStatus.connected);
          await _waitUntil(() => counts.last == missed + 1);
          expect(counts, [1, missed + 1]);
        });

        test('does not hold back a prompt sent meanwhile', () async {
          final (manager, connector, key) = await start();
          connector.servers[key.bridgeId]!.holdPrompts = true;
          final end = Completer<void>();
          connector.waitForReplay = (server) async {
            await replay(server, key);
            await end.future;
          };
          transport(connector, key, MonkeyMuxAcpTransportStatus.reconnecting);
          transport(connector, key, MonkeyMuxAcpTransportStatus.connected);
          await _pump();
          expect(
            manager.state.byKeyValue(key.value)!.timeline.entries,
            hasLength(1),
          );
          unawaited(
            manager
                .prompt(key, const [AcpTextContent('Now')])
                .then((_) {}, onError: (_) {}),
          );
          await _pump();
          final timeline = manager.state.byKeyValue(key.value)!.timeline;
          expect(
            timeline.entries.length + timeline.queuedPrompts.length,
            greaterThan(1),
          );
          expect(
            [...timeline.entries, ...timeline.queuedPrompts]
                .whereType<AcpMessageEntry>()
                .map((entry) => (entry.content.single as AcpTextContent).text),
            contains('Now'),
          );
          end.complete();
        });

        test('shows when the connection drops again', () async {
          final (manager, connector, key) = await start();
          final counts = shownCounts(manager, key);
          final never = Completer<void>();
          connector.waitForReplay = (server) async {
            await replay(server, key);
            await never.future;
          };
          transport(connector, key, MonkeyMuxAcpTransportStatus.reconnecting);
          transport(connector, key, MonkeyMuxAcpTransportStatus.connected);
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(counts, [1]);
          transport(connector, key, MonkeyMuxAcpTransportStatus.reconnecting);
          await _waitUntil(() => counts.last == missed + 1);
          expect(counts, [1, missed + 1]);
        });
      });

      test('automatic SSH recovery dispatches a prompt accepted while reconnecting', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!..holdPrompts = true;
        connector
            .statesFor(key.bridgeId)
            .add(
              MonkeyMuxAcpTransportState(
                status: MonkeyMuxAcpTransportStatus.reconnecting,
                bridgeId: key.bridgeId,
                lastDeliveredSequence: 0,
              ),
            );
        await _pump();
        final prompt = manager.prompt(key, const [
          AcpTextContent('During recovery'),
        ]);
        await _pump();
        expect(server.heldPromptCount, 0);
        for (var event = 0; event < 2; event++) {
          connector
              .statesFor(key.bridgeId)
              .add(
                MonkeyMuxAcpTransportState(
                  status: MonkeyMuxAcpTransportStatus.connected,
                  bridgeId: key.bridgeId,
                  lastDeliveredSequence: 0,
                ),
              );
        }
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.ready,
        );
        expect(server.heldPromptCount, 1);
        server.completeNextPrompt();
        await prompt;
        expect(
          server.methods.where((method) => method == 'session/prompt'),
          hasLength(1),
        );
      });

      test('retryReconnect nudges a reconnecting transport and self-heals when '
          'already connected', () async {
        final key = await startCopilot();
        connector
            .statesFor(key.bridgeId)
            .add(
              MonkeyMuxAcpTransportState(
                status: MonkeyMuxAcpTransportStatus.reconnecting,
                bridgeId: key.bridgeId,
                lastDeliveredSequence: 0,
              ),
            );
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.reconnecting,
        );

        // When app is locked, retryReconnect does not wake the transport.
        manager.setAppLocked(locked: true);
        expect(manager.retryReconnect(key), isFalse);
        expect(connector.reconnectNowCalls, isEmpty);
        manager.setAppLocked(locked: false);

        // When transport is still disconnected, retryReconnect delegates to
        // transport.reconnectNow.
        expect(manager.retryReconnect(key, resetAttempts: true), isTrue);
        expect(connector.reconnectNowCalls, [
          (bridgeId: key.bridgeId, resetAttempts: true),
        ]);

        // If the underlying transport already finished connecting while state
        // still showed reconnecting, retryReconnect reconciles state to ready.
        connector.isTransportConnectedByBridge[key.bridgeId] = true;
        expect(manager.retryReconnect(key), isTrue);
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.ready,
        );
        expect(connector.reconnectNowCalls, hasLength(1));
      });

      test('transport recovery during reconnect setup does not prematurely '
          'mark the session ready', () async {
        final loadGate = Completer<void>();
        final gatedConnector = _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(
            supportsResume: false,
            loadResponseGate: loadGate.future,
          ),
        );
        final gatedManager = buildManagerWith(gatedConnector);
        final started = await gatedManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        await gatedManager.detachSession(key);

        final reconnecting = gatedManager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        for (
          var turn = 0;
          turn < 100 &&
              gatedManager.state.byKeyValue(key.value)?.status !=
                  AcpConnectionStatus.connecting;
          turn++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        expect(
          gatedManager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.connecting,
        );

        gatedConnector.isTransportConnectedByBridge[key.bridgeId] = true;
        expect(gatedManager.state.byKeyValue(key.value)!.isLive, isTrue);
        expect(gatedManager.liveSessionLease(key), isNull);

        // Transport flaps while session/load is still awaiting its response:
        // reconnecting is published even while history replay is held, and
        // recovery restores connecting rather than prematurely marking ready.
        expect(
          gatedManager.state.byKeyValue(key.value)!.restoringSession,
          isTrue,
        );
        gatedConnector
            .statesFor(key.bridgeId)
            .add(
              MonkeyMuxAcpTransportState(
                status: MonkeyMuxAcpTransportStatus.reconnecting,
                bridgeId: key.bridgeId,
                lastDeliveredSequence: 0,
              ),
            );
        await _pump();
        expect(
          gatedManager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.reconnecting,
        );
        expect(
          gatedManager.state.byKeyValue(key.value)!.restoringSession,
          isTrue,
        );
        gatedConnector
            .statesFor(key.bridgeId)
            .add(
              MonkeyMuxAcpTransportState(
                status: MonkeyMuxAcpTransportStatus.connected,
                bridgeId: key.bridgeId,
                lastDeliveredSequence: 0,
              ),
            );
        await _pump();

        expect(
          gatedManager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.connecting,
        );

        expect(gatedManager.liveSessionLease(key), isNull);
        loadGate.complete();
        final outcome = await reconnecting;
        expect(outcome, isA<AcpSessionLaunchStarted>());
        expect(gatedManager.liveSessionLease(key), isNotNull);
        expect(
          gatedManager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.ready,
        );
      });

      test('setup completion preserves reconnecting if transport stays down '
          'and dispatches queued prompts once after recovery', () async {
        final loadGate = Completer<void>();
        final gatedConnector = _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(
            supportsResume: false,
            loadResponseGate: loadGate.future,
          ),
        );
        final gatedManager = buildManagerWith(gatedConnector);
        final started = await gatedManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        await gatedManager.detachSession(key);

        final reconnecting = gatedManager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        for (
          var turn = 0;
          turn < 100 &&
              gatedManager.state.byKeyValue(key.value)?.status !=
                  AcpConnectionStatus.connecting;
          turn++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }

        // Transport drops during load and stays down as load finishes.
        gatedConnector
            .statesFor(key.bridgeId)
            .add(
              MonkeyMuxAcpTransportState(
                status: MonkeyMuxAcpTransportStatus.reconnecting,
                bridgeId: key.bridgeId,
                lastDeliveredSequence: 0,
              ),
            );
        await _pump();
        expect(
          gatedManager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.reconnecting,
        );

        loadGate.complete();
        final outcome = await reconnecting;
        expect(outcome, isA<AcpSessionLaunchStarted>());
        // Must remain reconnecting rather than overwriting with ready.
        expect(
          gatedManager.state.byKeyValue(key.value)!.restoringSession,
          isFalse,
        );
        expect(
          gatedManager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.reconnecting,
        );

        final server = gatedConnector.servers[key.bridgeId]!
          ..holdPrompts = true;
        final promptFuture = gatedManager.prompt(key, const [
          AcpTextContent('Queued while disconnected'),
        ]);
        await _pump();
        expect(server.heldPromptCount, 0);

        // Once the transport recovers, status becomes ready and the queued
        // prompt dispatches exactly once.
        gatedConnector
            .statesFor(key.bridgeId)
            .add(
              MonkeyMuxAcpTransportState(
                status: MonkeyMuxAcpTransportStatus.connected,
                bridgeId: key.bridgeId,
                lastDeliveredSequence: 0,
              ),
            );
        await _pump();
        expect(
          gatedManager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.ready,
        );
        expect(server.heldPromptCount, 1);
        server.completeNextPrompt();
        await promptFuture;
        expect(
          server.methods.where((method) => method == 'session/prompt'),
          hasLength(1),
        );
      });

      test('cancel notifies the agent without stranding idle promptStatus in '
          'cancelling', () async {
        final key = await startCopilot();
        await manager.cancelPrompt(key);
        final server = connector.servers[key.bridgeId]!;
        await _pump();
        expect(server.cancelledSessions, [key.acpSessionId]);
        expect(
          manager.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );
      });
    });

    group('lifecycle', () {
      for (final gateStart in [true, false]) {
        test('disposal during ${gateStart ? 'bridge start' : 'session open'} '
            'cleans up and rejects queued launches', () async {
          final gate = Completer<void>();
          final gatedConnector = _FakeConnector(
            serverFactory: (_, _) =>
                _FakeAcpServer(newResponseGate: gateStart ? null : gate.future),
          )..startGate = gateStart ? gate.future : null;
          final gatedManager = buildManagerWith(gatedConnector);
          Future<AcpSessionLaunchResult> launch() =>
              gatedManager.startNewSession(
                hostId: 1,
                providerId: AcpBuiltinProviderIds.copilotCli,
                cwd: '/repo',
              );
          final opening = launch();
          for (var turn = 0; turn < 100; turn++) {
            if (gateStart
                ? gatedConnector.startedBridges.isNotEmpty
                : gatedConnector.servers.values.any(
                    (server) => server.methods.contains('session/new'),
                  )) {
              break;
            }
            await _pump();
          }
          expect(gatedConnector.startedBridges, hasLength(1));
          if (!gateStart) {
            expect(
              gatedConnector.servers.values.single.methods,
              contains('session/new'),
            );
          }
          final queued = expectLater(
            launch(),
            throwsA(isA<AcpConnectionClosedException>()),
          );
          final disposal = gatedManager.dispose();
          gate.complete();

          expect(await opening, isA<AcpSessionLaunchFailed>());
          await disposal;
          await queued;
          expect(gatedConnector.stoppedBridges, gatedConnector.startedBridges);
          expect(
            gatedConnector.servers.values.every((server) => server.closed),
            isTrue,
          );
          expect(gatedConnector.servers, hasLength(gateStart ? 0 : 1));
          expect(gatedManager.liveSessionKeyValues, isEmpty);
          expect(gatedManager.state.sessions, isEmpty);
          await expectLater(
            launch(),
            throwsA(isA<AcpConnectionClosedException>()),
          );
        });
      }

      test(
        'publishes a complete live burst with ordered metadata once',
        () async {
          final key = await startCopilot();
          final published = <AcpSessionState>[];
          final complete = Completer<void>();
          final subscription = manager.states.listen((state) {
            final session = state.byKeyValue(key.value)!;
            published.add(session);
            if (session.title == 'burst-complete' && !complete.isCompleted) {
              complete.complete();
            }
          });
          addTearDown(subscription.cancel);
          await _pump();
          published.clear();
          final server = connector.servers[key.bridgeId]!;
          for (var index = 0; index < 128; index++) {
            server
              ..pushUpdate(key.acpSessionId, {
                'sessionUpdate': 'agent_message_chunk',
                'messageId': 'live-burst',
                'content': {'type': 'text', 'text': '$index '},
              })
              ..pushUpdate(key.acpSessionId, {
                'sessionUpdate': 'session_info_update',
                'title': index == 127 ? 'burst-complete' : 'title-$index',
              });
          }
          await complete.future;
          expect(published, hasLength(1));
          final message =
              published.single.timeline.entries.single as AcpMessageEntry;
          expect(
            message.content
                .whereType<AcpTextContent>()
                .map((block) => block.text)
                .join(),
            List.generate(128, (index) => '$index ').join(),
          );
        },
      );

      test('background reconnect keeps same-host selection stable', () async {
        isPro = true;
        final first = await startCopilot();
        final firstTransport = connector.servers[first.bridgeId]!;
        final second = await startCopilot();
        expect(manager.state.selectedKey, second.value);
        final secondTransport = connector.servers[second.bridgeId]!;

        expect(manager.state.byKeyValue(first.value)!.isLive, isTrue);
        expect(manager.state.byKeyValue(second.value)!.isLive, isTrue);
        expect(firstTransport.closed, isFalse);
        expect(secondTransport.closed, isFalse);
        expect(manager.liveSessionKeyValues, {first.value, second.value});

        final reopened = await manager.reconnectSession(
          hostId: first.hostId,
          providerId: first.providerId,
          bridgeId: first.bridgeId,
          acpSessionId: first.acpSessionId,
          cwd: '/repo',
          selectOnSuccess: false,
        );

        expect(reopened, isA<AcpSessionLaunchStarted>());
        expect(manager.state.selectedKey, second.value);
        expect(manager.state.byKeyValue(first.value)!.isLive, isTrue);
        expect(manager.state.byKeyValue(second.value)!.isLive, isTrue);
        expect(firstTransport.closed, isFalse);
        expect(secondTransport.closed, isFalse);
        expect(connector.stoppedBridges, isEmpty);
        expect(connector.availableBridges, {first.bridgeId, second.bridgeId});
      });

      test(
        'background attachment publishes without changing selection',
        () async {
          isPro = true;
          final first = await startCopilot();
          await manager.dispose();

          final restored = buildManagerWith(connector);
          final secondResult = await restored.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          final second = (secondResult as AcpSessionLaunchStarted).key;
          final bridge = (await restored.listRemoteBridges(1))
              .where((candidate) => candidate.id == first.bridgeId)
              .single;

          final result = await restored.reconnectSession(
            hostId: first.hostId,
            providerId: first.providerId,
            bridgeId: first.bridgeId,
            acpSessionId: first.acpSessionId,
            cwd: '/repo',
            selectOnSuccess: false,
            knownRemoteBridge: bridge,
          );

          expect(result, isA<AcpSessionLaunchStarted>());
          expect(restored.state.selectedKey, second.value);
          expect(restored.liveSessionKeyValues, {first.value, second.value});
        },
      );

      group('background reconnect', () {
        Matcher isDeferred() => isA<AcpSessionLaunchFailed>().having(
          (result) => result.error,
          'error',
          acpBackgroundReconnectDeferred,
        );

        Matcher isCancelled() => isA<AcpSessionLaunchFailed>().having(
          (result) => result.error,
          'error',
          acpBackgroundReconnectCancelled,
        );

        Future<AcpSessionKey> start(AcpSessionManager target) async {
          final result = await target.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          return (result as AcpSessionLaunchStarted).key;
        }

        Future<AcpSessionLaunchResult> reconnect(
          AcpSessionManager target,
          AcpSessionKey key, {
          bool background = false,
          bool Function()? stillWanted,
        }) => target.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
          selectOnSuccess: !background,
          stillWanted: stillWanted,
        );

        Future<(AcpSessionManager, _FakeConnector, AcpSessionKey)>
        restoredWithHeldLoad(Completer<void> loadGate) async {
          final custom = _FakeConnector(
            serverFactory: (_, bridgeId) => _FakeAcpServer(
              loadResponseGate: bridgeId == 'bridge-1' ? loadGate.future : null,
            ),
          );
          final original = buildManagerWith(custom);
          final first = await start(original);
          await start(original);
          await original.dispose();
          return (buildManagerWith(custom), custom, first);
        }

        // A session whose connection was lost, and whose reattach loads its
        // history behind [loadGate].
        Future<(AcpSessionManager, _FakeConnector, AcpSessionKey)>
        detachedWithHeldReload(Completer<void> loadGate) async {
          final custom = _FakeConnector(
            serverFactory: (_, _) =>
                _FakeAcpServer(loadResponseGate: loadGate.future),
          );
          final target = buildManagerWith(custom);
          final first = await start(target);
          await target.detachSession(
            first,
            reason: AcpDetachReason.connectionLost,
          );
          // The bridge cannot replay what this view missed, so the reattach
          // loads the history again.
          custom.skippedHistoricalReplay = true;
          return (target, custom, first);
        }

        Completer<void> heldGate() {
          final gate = Completer<void>();
          addTearDown(() {
            if (!gate.isCompleted) gate.complete();
          });
          return gate;
        }

        test(
          'closing a window while its replacement starts cancels the resume',
          () async {
            final gate = heldGate();
            connector.startGate = gate.future;
            final opening = manager.reconnectSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.copilotCli,
              bridgeId: 'expired',
              acpSessionId: 'saved',
              cwd: '/repo',
            );
            await _pump();
            expect(connector.startedBridges, hasLength(1));

            final closing = manager.releaseSessionsForClosingMuxWindow(
              hostId: 1,
              bridgeId: 'expired',
            );
            gate.complete();
            expect(await opening, isA<AcpSessionLaunchFailed>());
            await closing;
            expect(connector.stoppedBridges, connector.startedBridges);
            expect(manager.state.sessions, isEmpty);
          },
        );

        test('locking while replacing an exited recovery from Recents prevents attach', () async {
          final gate = heldGate();
          connector
            ..startGate = gate.future
            ..remoteMetadata = [
              MonkeyMuxAcpBridgeMetadata(
                id: 'expired',
                provider: 'Copilot CLI',
                providerId: AcpBuiltinProviderIds.copilotCli,
                commandHash: 'hash',
                state: MonkeyMuxAcpProviderState.exited,
                openSessionIds: const {'saved'},
                recoveryPending: true,
                clientCount: 0,
                pendingRequestCount: 0,
                inFlightTurnCount: 0,
                lastActivity: DateTime(2026),
                startedAt: DateTime(2026),
                nextSequence: 1,
              ),
            ];
          final opening = manager.reconnectSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            bridgeId: 'expired',
            acpSessionId: 'saved',
            cwd: '/repo',
          );
          await _pump();
          expect(connector.startedBridges, hasLength(1));
          manager.setAppLocked(locked: true);
          gate.complete();
          expect(await opening, isA<AcpSessionLaunchFailed>());
          expect(connector.servers, isEmpty);
          expect(manager.liveSessionKeyValues, isEmpty);
        });

        for (final replay in [null, 'provider replay']) {
          test(
            'a restored resume keeps messages only without replay ($replay)',
            () async {
              final custom = _FakeConnector(
                serverFactory: (_, id) => _FakeAcpServer(
                  supportsLoad: false,
                  replayTextOnResume: id == 'new' ? replay : null,
                ),
              );
              final target = buildManagerWith(custom);
              final old = await start(target);
              custom.servers[old.bridgeId]!.pushUpdate(old.acpSessionId, {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'earlier conversation'},
              });
              await _pump();
              await target.detachSession(
                old,
                reason: AcpDetachReason.connectionLost,
              );
              final next = AcpSessionKey(
                host: old.host,
                provider: old.provider,
                bridgeId: 'new',
                acpSessionId: old.acpSessionId,
              );
              custom.availableBridges.add(next.bridgeId);
              target.adoptRestoredBridge(
                next,
                previousBridgeIds: [old.bridgeId],
              );
              expect(
                await reconnect(target, next),
                isA<AcpSessionLaunchStarted>(),
              );
              final state = target.state.sessions.single;
              final message = state.timeline.entries
                  .whereType<AcpMessageEntry>()
                  .single;
              expect(
                message.content.whereType<AcpTextContent>().single.text,
                replay ?? 'earlier conversation',
              );
              expect(state.pendingPermissions, isEmpty);
              expect(state.timeline.queuedPrompts, isEmpty);
            },
          );
        }

        test(
          'a restored bridge waits for a detach already requested',
          () async {
            final old = await start(manager);
            final next = AcpSessionKey(
              host: old.host,
              provider: old.provider,
              bridgeId: 'new',
              acpSessionId: old.acpSessionId,
            );
            connector.availableBridges.add(next.bridgeId);
            final detaching = manager.detachSession(old);
            manager.adoptRestoredBridge(
              next,
              previousBridgeIds: [old.bridgeId],
            );
            final loading = reconnect(manager, next, background: true);
            await detaching;
            expect(await loading, isCancelled());
            expect(manager.state.sessions.single.key, next);
            expect(
              manager.state.sessions.single.detachReason,
              AcpDetachReason.user,
            );
            expect(connector.servers[next.bridgeId], isNull);
          },
        );

        test(
          'a close cancels a reconnect waiting for a free session slot',
          () async {
            final key = await start(manager);
            await manager.dispose();
            final fresh = buildManagerWith(connector);
            final gate = heldGate();
            connector.startGate = gate.future;
            final competing = fresh.startNewSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.copilotCli,
              cwd: '/repo',
            );
            await _pump();
            expect(connector.startedBridges, hasLength(2));

            final opening = reconnect(fresh, key);
            await _pump();
            connector.availableBridges.remove(key.bridgeId);
            await fresh.releaseSessionsForClosingMuxWindow(
              hostId: key.hostId,
              bridgeId: key.bridgeId,
            );

            // Long waits can outlive the bounded history of recent closes.
            for (var i = 0; i < 20; i++) {
              await fresh.releaseSessionsForClosingMuxWindow(
                hostId: key.hostId,
                bridgeId: 'other-$i',
              );
            }

            // The competing launch frees its slot without opening a chat.
            connector.startGate = null;
            gate.completeError(StateError('launch failed'));
            expect(await competing, isA<AcpSessionLaunchFailed>());
            expect(await opening, isDeferred());
            expect(connector.startedBridges, hasLength(2));
            expect(fresh.state.sessions, isEmpty);
          },
        );

        test('a close while reconnect waits for bridge adoption cancels the resume', () async {
          isPro = true;
          final old = await start(manager);
          final next = AcpSessionKey(
            host: old.host,
            provider: old.provider,
            bridgeId: 'restored',
            acpSessionId: old.acpSessionId,
          );
          final detaching = manager.detachSession(
            old,
            reason: AcpDetachReason.connectionLost,
          );
          manager.adoptRestoredBridge(next, previousBridgeIds: [old.bridgeId]);
          expect(manager.pendingBridgeAdoption(next), isNotNull);
          final opening = reconnect(manager, next);
          final closing = manager.releaseSessionsForClosingMuxWindow(
            hostId: next.hostId,
            bridgeId: next.bridgeId,
          );
          await detaching;
          await closing;
          expect(await opening, isDeferred());
          expect(connector.startedBridges, [old.bridgeId]);
          expect(manager.state.byKeyValue(next.value), isNull);
        });

        test(
          'project retry after a failed reattach rejects a workspace switch',
          () async {
            await manager.dispose();
            connector = _FakeConnector(
              serverFactory: (_, id) =>
                  _FakeAcpServer(rejectInitialize: id == 'restored'),
            )..availableBridges.add('restored');
            manager = buildManager(owner: 22);
            final result = await manager.reconnectSession(
              hostId: 1,
              connectionId: 22,
              providerId: AcpBuiltinProviderIds.copilotCli,
              bridgeId: 'restored',
              acpSessionId: 'session',
              cwd: '/repo',
              restoredWindow: true,
              onSessionPublished: (_) {},
            );
            final key = (result as AcpSessionLaunchFailed).key!;
            expect(manager.setupFailure(key), isNotNull);
            connector.availableBridges.clear();
            activeWorkspace = 'other';
            expect(
              await manager.retrySetup(key),
              isA<AcpSessionLaunchFailed>(),
            );
            expect(connector.startedBridges, isEmpty);
            activeWorkspace = 'work';
            expect(
              await manager.retrySetup(key),
              isA<AcpSessionLaunchStarted>(),
            );
            expect(connector.startConnectionIds, [22]);
          },
        );

        test(
          'a retry on a cold restored bridge still checks the lock',
          () async {
            final custom = _FakeConnector(
              serverFactory: (_, _) => _FakeAcpServer(rejectInitialize: true),
            );
            final target = buildManagerWith(custom);
            custom.availableBridges.add('restored');
            final result = await target.reconnectSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.copilotCli,
              bridgeId: 'restored',
              acpSessionId: 'session',
              cwd: '/repo',
              restoredWindow: true,
              onSessionPublished: (_) {},
            );
            final key = (result as AcpSessionLaunchFailed).key!;
            expect(target.setupFailure(key), isNotNull);
            final gate = heldGate();
            custom.listGate = gate.future;
            final retry = target.retrySetup(key);
            await _pump();
            target.setAppLocked(locked: true);
            gate.complete();
            expect(await retry, isDeferred());
            expect(custom.connectionAcknowledgements['restored'], [0]);
          },
        );

        test(
          'a lock during cold restored bridge lookup prevents attach',
          () async {
            final old = await start(manager);
            final fresh = buildManagerWith(connector);
            final next = (await recentSessions.list()).single
                .copyWith(bridgeId: 'new')
                .key;
            connector.availableBridges.add(next.bridgeId);
            final gate = heldGate();
            connector.listGate = gate.future;
            fresh.adoptRestoredBridge(next, previousBridgeIds: [old.bridgeId]);
            for (var i = 1; i < 40; i++) {
              fresh.adoptRestoredBridge(
                AcpSessionKey(
                  host: next.host,
                  provider: next.provider,
                  bridgeId: 'bridge-$i-new',
                  acpSessionId: 'chat-$i',
                ),
                previousBridgeIds: ['bridge-$i-old'],
              );
            }
            final loading = fresh.reconnectSession(
              hostId: next.hostId,
              providerId: next.providerId,
              bridgeId: next.bridgeId,
              acpSessionId: next.acpSessionId,
              cwd: '/repo',
              restoredWindow: true,
            );
            await _pump();
            fresh.setAppLocked(locked: true);
            gate.complete();
            expect(await loading, isDeferred());
            expect(connector.servers[next.bridgeId], isNull);
          },
        );

        test('a restored bridge moves Recents and workspace settings after an app restart', () async {
          final old = await start(manager);
          await recentSessions.setLastSelected(old);
          final ref = (await recentSessions.list()).single;
          await recentSessions.record(
            ref.copyWith(
              additionalDirectories: ['/other'],
              mcpServerIds: const [],
            ),
          );
          final next = ref.copyWith(bridgeId: 'new').key;
          connector.availableBridges
            ..clear()
            ..add(next.bridgeId);
          final fresh = buildManagerWith(connector)
            ..adoptRestoredBridge(next, previousBridgeIds: [old.bridgeId]);
          expect(await reconnect(fresh, next), isA<AcpSessionLaunchStarted>());
          final moved = (await recentSessions.list()).single;
          expect(moved.key, next);
          expect(moved.additionalDirectories, ['/other']);
          expect(moved.mcpServerIds, isEmpty);
          expect(await recentSessions.getLastSelected(), next);
        });

        for (final lock in [true, false]) {
          test(
            'a restored bridge exposes approvals during load, lock $lock',
            () async {
              final gate = heldGate();
              final custom = _FakeConnector(
                serverFactory: (_, _) => _FakeAcpServer(
                  loadResponseGate: gate.future,
                  permissionIdOnLoad: 'perm-load',
                ),
              );
              final target = buildManagerWith(custom);
              final old = await start(target);
              await target.detachSession(
                old,
                reason: AcpDetachReason.connectionLost,
              );
              custom.availableBridges
                ..clear()
                ..add('restored');
              final next = AcpSessionKey(
                host: old.host,
                provider: old.provider,
                bridgeId: 'restored',
                acpSessionId: old.acpSessionId,
              );
              target.adoptRestoredBridge(
                next,
                previousBridgeIds: [old.bridgeId],
              );
              final loading = reconnect(target, next);
              await _pump();
              final pending =
                  target.state.sessions.single.pendingPermissions.single;
              final server = custom.servers[next.bridgeId]!;
              if (lock) {
                target.setAppLocked(locked: true);
                gate.complete();
                expect(await loading, isA<AcpSessionLaunchFailed>());
                expect(server.closed, isTrue);
                expect(target.state.sessions.single.isLive, isFalse);
                expect(
                  target.state.sessions.single.detachReason,
                  AcpDetachReason.authLock,
                );
              } else {
                final answer = target.respondToPermission(
                  next,
                  pending.requestKey,
                  'allow',
                );
                gate.complete();
                await answer;
                expect(await loading, isA<AcpSessionLaunchStarted>());
                expect(server.permissionResponses, contains('perm-load'));
              }
            },
          );
        }

        for (final reason in AcpDetachReason.values) {
          test('restored native bridge keeps one chat after $reason', () async {
            final old = await start(manager);
            connector.lastDeliveredSequences[old.bridgeId] = 1234;
            manager.setAppLocked(locked: reason == AcpDetachReason.authLock);
            await manager.detachSession(old, reason: reason);
            manager.setAppLocked(locked: false);
            connector.availableBridges
              ..clear()
              ..add('restored');
            final next = AcpSessionKey(
              host: old.host,
              provider: old.provider,
              bridgeId: 'restored',
              acpSessionId: old.acpSessionId,
            );

            manager.adoptRestoredBridge(
              next,
              previousBridgeIds: [old.bridgeId],
            );
            expect(manager.state.sessions.single.key, next);
            expect(manager.state.sessions.single.detachReason, reason);
            expect(manager.resolveCurrentKey(old), next);
            final result = await reconnect(manager, next, background: true);
            if (reason != AcpDetachReason.connectionLost) {
              expect(result, isCancelled());
              expect(connector.servers['restored'], isNull);
              expect(
                await reconnect(manager, next),
                isA<AcpSessionLaunchStarted>(),
              );
            } else {
              expect(result, isA<AcpSessionLaunchStarted>());
            }
            expect(manager.state.sessions.single.isLive, isTrue);
            expect(connector.connectionAcknowledgements['restored'], [0]);
            expect(connector.servers['restored']!.loadRequests, [
              (old.acpSessionId, '/repo'),
            ]);
            expect(connector.startedBridges, [old.bridgeId]);
            expect(connector.stoppedBridges, isEmpty);
          });
        }

        test(
          'a different conversation or live chat never changes bridge',
          () async {
            final old = await start(manager);
            void adopt(String sessionId) => manager.adoptRestoredBridge(
              AcpSessionKey(
                host: old.host,
                provider: old.provider,
                bridgeId: 'new',
                acpSessionId: sessionId,
              ),
              previousBridgeIds: [old.bridgeId],
            );
            adopt(old.acpSessionId);
            expect(manager.state.sessions.single.key, old);
            await manager.detachSession(
              old,
              reason: AcpDetachReason.connectionLost,
            );
            adopt('other');
            expect(manager.state.sessions.single.key, old);
          },
        );

        test('a request for another window does not wait for a background '
            'history load', () async {
          isPro = true;
          final loadGate = heldGate();
          final custom = _FakeConnector(
            serverFactory: (_, bridgeId) => _FakeAcpServer(
              loadResponseGate: bridgeId == 'bridge-1' ? loadGate.future : null,
            ),
          );
          final original = buildManagerWith(custom);
          final first = await start(original);
          final second = await start(original);
          await original.dispose();

          final telemetry = _RecordingTelemetrySink();
          final restored = buildManagerWith(custom, telemetry: telemetry);
          final background = reconnect(restored, first, background: true);
          await _pump();
          final firstServer = custom.servers[first.bridgeId]!;
          expect(firstServer.loadRequests, hasLength(1));
          // Its chat shell is already there while history loads.
          expect(restored.state.byKeyValue(first.value)!.isLive, isTrue);

          expect(
            await reconnect(restored, second),
            isA<AcpSessionLaunchStarted>(),
          );
          expect(restored.state.selectedKey, second.value);
          // The background load goes on, still paced.
          expect(custom.backgroundIngest[first.bridgeId], [true]);
          expect(firstServer.closed, isFalse);

          loadGate.complete();
          expect(await background, isA<AcpSessionLaunchStarted>());
          expect(restored.state.selectedKey, second.value);
          expect(restored.liveSessionKeyValues, {first.value, second.value});
          expect(
            telemetry.events.where((event) => event.startsWith('failure:')),
            isEmpty,
          );
        });

        test(
          'a lost connection does not replace a user or lock detach',
          () async {
            isPro = true;
            final first = await startCopilot();
            final second = await startCopilot();
            await manager.detachSession(first);
            manager.setAppLocked(locked: true);
            await manager.detachSession(
              second,
              reason: AcpDetachReason.authLock,
            );
            manager.setAppLocked(locked: false);

            // SSH cleanup that arrives after the user's detach.
            for (final key in [first, second]) {
              await manager.detachSession(
                key,
                reason: AcpDetachReason.connectionLost,
              );
            }
            expect(
              manager.state.byKeyValue(first.value)!.detachReason,
              AcpDetachReason.user,
            );
            expect(
              manager.state.byKeyValue(second.value)!.detachReason,
              AcpDetachReason.authLock,
            );
            expect(
              await reconnect(manager, first, background: true),
              isCancelled(),
            );

            // An explicit detach still replaces a lost connection.
            final third = await startCopilot();
            await manager.detachSession(
              third,
              reason: AcpDetachReason.connectionLost,
            );
            await manager.detachSession(third);
            expect(
              manager.state.byKeyValue(third.value)!.detachReason,
              AcpDetachReason.user,
            );
          },
        );

        MonkeyMuxAcpBridgeMetadata busyFork(AcpSessionKey parent) =>
            MonkeyMuxAcpBridgeMetadata(
              id: parent.bridgeId,
              providerId: parent.providerId,
              provider: 'Copilot CLI',
              sessionId: 'fork',
              commandHash: 'hash',
              state: MonkeyMuxAcpProviderState.running,
              clientCount: 1,
              pendingRequestCount: 0,
              inFlightTurnCount: 1,
              lastActivity: DateTime(2026),
              startedAt: DateTime(2026),
              nextSequence: 1,
            );

        for (final resume in [false, true]) {
          for (final queued in [false, true]) {
            test(
              'project switch vetoes replacement stops (resume=$resume, queued=$queued)',
              () async {
                isPro = true;
                final gate = heldGate();
                final (target, remote, first) = await restoredWithHeldLoad(
                  gate,
                );
                final loading = reconnect(target, first, background: true);
                await _pump();
                expect(
                  remote.servers[first.bridgeId]!.loadRequests,
                  hasLength(1),
                );
                final before = remote.startedBridges.length;
                final launch = resume
                    ? target.reconnectSession(
                        hostId: 1,
                        connectionId: 22,
                        providerId: first.providerId,
                        bridgeId: 'gone',
                        acpSessionId: 'other-session',
                        cwd: '/repo',
                        replace: [first],
                      )
                    : target.startNewSession(
                        hostId: 1,
                        connectionId: 22,
                        providerId: first.providerId,
                        cwd: '/repo',
                        replace: [first],
                      );
                if (queued) await _pump();
                activeWorkspace = 'other';
                gate.complete();
                await loading;
                expect(await launch, isA<AcpSessionLaunchFailed>());
                expect(remote.stoppedBridges, isEmpty);
                expect(target.liveSessionKeyValues, {first.value});
                expect(remote.startedBridges, hasLength(before));
              },
            );
          }
        }

        test('a revoked foreground share cannot stop a live chat to resume another', () async {
          final key = await startCopilot();
          final gate = heldGate();
          connector.listGate = gate.future;
          var wanted = true;
          final pending = manager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: 'another-bridge',
            acpSessionId: 'another-session',
            cwd: '/repo',
            replace: [key],
            stillWanted: () => wanted,
          );
          await _pump();
          wanted = false;
          gate.complete();
          expect(await pending, isDeferred());
          expect(manager.state.byKeyValue(key.value)?.isLive, isTrue);
          expect(connector.servers[key.bridgeId]!.closed, isFalse);
        });

        test(
          'a share revoked while another chat loads does not queue a late stop',
          () async {
            isPro = true;
            final gate = heldGate();
            final (restored, remote, first) = await restoredWithHeldLoad(gate);
            final loading = reconnect(restored, first, background: true);
            await _pump();
            expect(remote.servers[first.bridgeId]!.loadRequests, hasLength(1));
            var wanted = true;
            final pending = restored.reconnectSession(
              hostId: first.hostId,
              providerId: first.providerId,
              bridgeId: 'other',
              acpSessionId: 'other-session',
              cwd: '/repo',
              replace: [first],
              stillWanted: () => wanted,
            );
            await _pump();
            wanted = false;
            gate.complete();
            await loading;
            expect(await pending, isDeferred());
            expect(restored.state.byKeyValue(first.value)?.isLive, isTrue);
            expect(remote.servers[first.bridgeId]!.closed, isFalse);
          },
        );

        test(
          'a share revoked during an Antigravity id lookup starts no bridge',
          () async {
            final gate = heldGate();
            final reading = Completer<void>();
            final fs = _FakeCapabilityFileSystem()
              ..beforeRead = () {
                reading.complete();
                return gate.future;
              };
            final remote = _FakeConnector(
              capabilityBinding: AcpHostCapabilityBinding(
                fileSystem: fs,
                terminalExecutor: _FakeCapabilityTerminalExecutor(),
              ),
            );
            final restored = buildManagerWith(remote);
            var wanted = true;
            final pending = restored.reconnectSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.antigravity,
              bridgeId: 'expired-bridge',
              acpSessionId: 'adapter-id',
              cwd: '/repo',
              stillWanted: () => wanted,
            );
            await reading.future.timeout(const Duration(seconds: 5));
            wanted = false;
            gate.complete();
            expect(await pending, isDeferred());
            expect(remote.startedBridges, isEmpty);
            expect(await start(restored), isA<AcpSessionKey>());
          },
        );

        test('a revoked share cannot replace the retained transcript during a reload', () async {
          final gate = heldGate();
          final remote = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(
              loadResponseGate: gate.future,
              replayUpdatesOnLoad: const [
                {
                  'sessionUpdate': 'agent_message_chunk',
                  'content': {'type': 'text', 'text': 'Replacement'},
                },
              ],
            ),
          );
          final target = buildManagerWith(remote);
          final key = await start(target);
          List<String> messages() => [
            for (final message
                in target.state
                    .byKeyValue(key.value)!
                    .timeline
                    .entries
                    .whereType<AcpMessageEntry>())
              for (final block in message.content.whereType<AcpTextContent>())
                block.text,
          ];
          remote.servers[key.bridgeId]!.pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Original'},
          });
          await _pump();
          expect(messages(), ['Original']);
          await target.detachSession(
            key,
            reason: AcpDetachReason.connectionLost,
          );
          remote.skippedHistoricalReplay = true;
          var current = true;
          final opening = reconnect(target, key, stillWanted: () => current);
          await _pump();
          expect(remote.servers[key.bridgeId]!.loadRequests, hasLength(1));
          current = false;
          gate.complete();
          expect(await opening, isCancelled());
          expect(messages(), ['Original']);
          expect(await reconnect(target, key), isA<AcpSessionLaunchStarted>());
          expect(messages(), ['Replacement']);
        });

        for (final existing in [true, false]) {
          test(
            'a revoked share cannot select a chat after history loads (existing=$existing)',
            () async {
              isPro = true;
              final gate = heldGate();
              final (target, remote, first) = existing
                  ? await detachedWithHeldReload(gate)
                  : await restoredWithHeldLoad(gate);
              final selected = await start(target);
              var wanted = true;
              final opening = reconnect(
                target,
                first,
                stillWanted: () => wanted,
              );
              await _pump();
              final server = remote.servers[first.bridgeId]!;
              expect(server.loadRequests, hasLength(1));
              expect(target.state.selectedKey, selected.value);
              wanted = false;
              gate.complete();
              expect(await opening, isCancelled());
              // Detached sessions keep their mux window but no live lease.
              expect(target.liveSessionLease(first), isNull);
              expect(
                target.state.byKeyValue(first.value)?.status,
                existing ? AcpConnectionStatus.detached : null,
              );
              expect(target.state.byKeyValue(selected.value)?.isLive, isTrue);
              expect(target.state.selectedKey, selected.value);
              expect(remote.stoppedBridges, isEmpty);
              expect(server.closed, isTrue);
              expect(
                await reconnect(target, first),
                isA<AcpSessionLaunchStarted>(),
              );
            },
          );
        }

        test('share cancellation follows a session joined on a different running bridge', () async {
          final gate = heldGate();
          connector.availableBridges.add('already-running');
          connector.bridgeRunningSession = (_) {
            connector.listGate = gate.future;
            return 'already-running';
          };
          var wanted = true;
          final pending = manager.reconnectSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            bridgeId: 'gone',
            acpSessionId: 'other-session',
            cwd: '/repo',
            stillWanted: () => wanted,
          );
          await _pump();
          expect(connector.listGate, isNotNull);
          wanted = false;
          gate.complete();
          expect(await pending, isDeferred());
          expect(manager.state.selectedKey, isNull);
          expect(connector.stoppedBridges, isEmpty);
          expect(connector.connectTakeOvers, isEmpty);
        });

        for (final resume in [false, true]) {
          test(
            'revoked share setup leaves a blocked chat running (resume=$resume)',
            () async {
              isPro = true;
              final gate = heldGate();
              final (target, remote, first) = await restoredWithHeldLoad(gate);
              isPro = false;
              final loading = reconnect(target, first, background: true);
              await _pump();
              expect(
                remote.servers[first.bridgeId]!.loadRequests,
                hasLength(1),
              );
              final before = remote.startedBridges.length;
              var wanted = true;
              final launch = resume
                  ? target.resumeProviderSession(
                      hostId: 1,
                      providerId: first.providerId,
                      acpSessionId: 'second',
                      cwd: '/repo',
                      replace: [first],
                      stillWanted: () => wanted,
                    )
                  : target.startNewSession(
                      hostId: 1,
                      providerId: first.providerId,
                      cwd: '/repo',
                      replace: [first],
                      stillWanted: () => wanted,
                    );
              await _pump();
              wanted = false;
              gate.complete();
              await loading;
              expect(await launch, isDeferred());
              expect(target.liveSessionKeyValues, {first.value});
              expect(remote.stoppedBridges, isEmpty);
              expect(remote.startedBridges, hasLength(before));
            },
          );
        }

        test('an expired share keeps a detached transcript if the original bridge exited', () async {
          final gate = heldGate();
          final (target, remote, first) = await detachedWithHeldReload(gate);
          remote.availableBridges.remove(first.bridgeId);
          var wanted = true;
          final pending = reconnect(target, first, stillWanted: () => wanted);
          await _pump();
          expect(remote.startedBridges, hasLength(2));
          expect(
            target.state.byKeyValue(first.value)?.status,
            AcpConnectionStatus.detached,
          );
          wanted = false;
          gate.complete();
          expect(await pending, isCancelled());
          expect(
            target.state.byKeyValue(first.value)?.status,
            AcpConnectionStatus.detached,
          );
          expect(remote.stoppedBridges, [remote.startedBridges.last]);
        });

        test('Continue holds queued prompts until verification and parks a cancelled parent', () async {
          final key = await startCopilot();
          manager.setAppLocked(locked: true);
          await manager.detachSession(key, reason: AcpDetachReason.authLock);
          manager.setAppLocked(locked: false);
          final checking = Completer<void>();
          final decision = Completer<bool>();
          var wanted = true;
          final pending = manager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
            knownRemoteBridge: busyFork(key),
            stillWanted: () => wanted,
            verifyResume: () {
              checking.complete();
              return decision.future;
            },
          );
          await checking.future.timeout(const Duration(seconds: 5));
          final server = connector.servers[key.bridgeId]!;
          manager.prompt(key, const [AcpTextContent('queued')]).ignore();
          await _pump();
          expect(server.promptSessionIds, isEmpty);
          wanted = false;
          decision.complete(true);
          expect(await pending, isCancelled());
          expect(
            manager.state.byKeyValue(key.value)?.detachReason,
            AcpDetachReason.authLock,
          );
          expect(server.promptSessionIds, isEmpty);
          expect(server.closed, isTrue);
        });

        test(
          'Continue parks a queued prompt when cancelled after verification',
          () async {
            final key = await startCopilot();
            manager.setAppLocked(locked: true);
            await manager.detachSession(key, reason: AcpDetachReason.authLock);
            manager.setAppLocked(locked: false);
            late AcpResumeDecision finish;
            final result = await manager.reconnectSession(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              cwd: '/repo',
              knownRemoteBridge: busyFork(key),
              verifyResume: () async => true,
              onResumeReady: (decision) => finish = decision,
            );
            expect(result, isA<AcpSessionLaunchStarted>());
            final server = connector.servers[key.bridgeId]!;
            manager.prompt(key, const [AcpTextContent('queued')]).ignore();
            await _pump();
            expect(server.promptSessionIds, isEmpty);
            await finish(committed: false);
            expect(
              manager.state.byKeyValue(key.value)?.detachReason,
              AcpDetachReason.authLock,
            );
            expect(server.closed, isTrue);
            expect(server.promptSessionIds, isEmpty);
          },
        );

        test('Continue fails closed when a fork-only provider cannot load the parent', () async {
          final custom = _FakeConnector(
            serverFactory: (_, _) =>
                _FakeAcpServer(supportsLoad: false, supportsResume: false),
          );
          final target = buildManagerWith(custom);
          final key = await start(target);
          await target.detachSession(
            key,
            reason: AcpDetachReason.connectionLost,
          );
          final result = await target.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
            knownRemoteBridge: busyFork(key),
            verifyResume: () async => true,
          );
          expect(result, isA<AcpSessionLaunchFailed>());
          expect(target.state.byKeyValue(key.value)?.isLive, isFalse);
          final server = custom.servers[key.bridgeId]!;
          expect(server.closed, isTrue);
          expect(server.methods, isNot(contains('session/new')));
          expect(custom.startedBridges, hasLength(1));
        });

        test('Continue can resume an authLock parent after unlock without selecting its fork', () async {
          isPro = true;
          final parent = await startCopilot();
          final other = await startCopilot();
          connector.isTransportConnectedByBridge[parent.bridgeId] = true;
          final originalLease = manager.liveSessionLease(parent);
          expect(originalLease, isNotNull);
          manager.setAppLocked(locked: true);
          expect(manager.liveSessionLease(parent), isNull);
          await manager.detachSession(parent, reason: AcpDetachReason.authLock);
          connector.remoteMetadata = [busyFork(parent)];
          Future<AcpSessionLaunchResult> resume() => manager.reconnectSession(
            hostId: parent.hostId,
            providerId: parent.providerId,
            bridgeId: parent.bridgeId,
            acpSessionId: parent.acpSessionId,
            cwd: '/repo',
            verifyResume: () async => true,
          );
          expect(await resume(), isDeferred());
          manager.setAppLocked(locked: false);
          expect(
            await reconnect(manager, parent, background: true),
            isCancelled(),
          );
          expect(
            await resume(),
            isA<AcpSessionLaunchStarted>().having((r) => r.key, 'key', parent),
          );
          expect(manager.state.selectedKey, other.value);
          expect(manager.state.byKeyValue(parent.value)?.isLive, isTrue);
          final attached = manager.liveSessionLease(parent);
          expect(attached, isNotNull);
          expect(attached, isNot(same(originalLease)));
          final server = connector.servers[parent.bridgeId]!;
          expect(server.methods, isNot(contains('session/new')));
          expect(
            [...server.resumedIds, ...server.loadRequests.map((r) => r.$1)],
            [parent.acpSessionId],
          );
          await manager.detachSession(parent);
          expect(await resume(), isCancelled());
          expect(connector.startedBridges, hasLength(2));
        });

        test('Continue cannot recreate an expired bridge or redirect to another agent', () async {
          final key = await startCopilot();
          await manager.detachSession(
            key,
            reason: AcpDetachReason.connectionLost,
          );
          connector.availableBridges.clear();
          final result = await manager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
            verifyResume: () async => true,
          );
          expect(result, isA<AcpSessionLaunchFailed>());
          expect(connector.startedBridges, hasLength(1));
        });

        test('a background reattach after a lost connection clears the '
            'detach reason', () async {
          isPro = true;
          // A lost connection is the one a background reconnect undoes.
          final second = await startCopilot();
          await manager.detachSession(
            second,
            reason: AcpDetachReason.connectionLost,
          );
          expect(
            await reconnect(manager, second, background: true),
            isA<AcpSessionLaunchStarted>(),
          );
          final reattached = manager.state.byKeyValue(second.value)!;
          expect(reattached.isLive, isTrue);
          expect(reattached.detachReason, isNull);
        });

        test('a user detach made while a background reconnect looks the '
            'bridge up wins', () async {
          isPro = true;
          final first = await startCopilot();
          await manager.detachSession(
            first,
            reason: AcpDetachReason.connectionLost,
          );
          final listGate = heldGate();
          connector.listGate = listGate.future;
          final connectsBefore = connector.connectTakeOvers.length;

          final background = reconnect(manager, first, background: true);
          await _pump();
          await manager.detachSession(first);
          listGate.complete();
          expect(await background, isCancelled());
          expect(connector.connectTakeOvers.length, connectsBefore);
          expect(
            manager.state.byKeyValue(first.value)!.detachReason,
            AcpDetachReason.user,
          );
        });

        test('a background attach that is no longer wanted when its turn '
            'comes does not connect', () async {
          isPro = true;
          final first = await startCopilot();
          await manager.detachSession(
            first,
            reason: AcpDetachReason.connectionLost,
          );
          final listGate = heldGate();
          connector.listGate = listGate.future;
          final connectsBefore = connector.connectTakeOvers.length;

          var wanted = true;
          final background = reconnect(
            manager,
            first,
            background: true,
            stillWanted: () => wanted,
          );
          await _pump();
          // The app went to the background while the bridge was looked up.
          wanted = false;
          listGate.complete();
          expect(await background, isDeferred());
          expect(connector.connectTakeOvers.length, connectsBefore);
          expect(
            manager.state.byKeyValue(first.value)!.status,
            AcpConnectionStatus.detached,
          );

          wanted = true;
          expect(
            await reconnect(
              manager,
              first,
              background: true,
              stillWanted: () => wanted,
            ),
            isA<AcpSessionLaunchStarted>(),
          );
        });

        test('detaching a window during its background reattach finishes '
            'the load at full speed, then detaches it', () async {
          isPro = true;
          final loadGate = heldGate();
          final (target, custom, first) = await detachedWithHeldReload(
            loadGate,
          );
          final background = reconnect(target, first, background: true);
          await _pump();
          expect(custom.backgroundIngest[first.bridgeId], [true]);

          final detaching = target.detachSession(first);
          expect(custom.backgroundIngest[first.bridgeId], [true, false]);
          loadGate.complete();
          expect(await background, isA<AcpSessionLaunchStarted>());
          await detaching;
          final parked = target.state.byKeyValue(first.value)!;
          expect(parked.status, AcpConnectionStatus.detached);
          // The user's detach, so nothing reattaches it in the background.
          expect(parked.detachReason, AcpDetachReason.user);
          expect(
            await reconnect(target, first, background: true),
            isCancelled(),
          );
        });

        test('detaching or stopping a window during its first background '
            'load waits for it', () async {
          isPro = true;
          for (final stop in [false, true]) {
            final loadGate = heldGate();
            final (restored, custom, first) = await restoredWithHeldLoad(
              loadGate,
            );
            final background = reconnect(restored, first, background: true);
            await _pump();

            final request = stop
                ? restored.stopSession(first)
                : restored.detachSession(first);
            expect(custom.backgroundIngest[first.bridgeId], [true, false]);
            loadGate.complete();
            expect(await background, isA<AcpSessionLaunchStarted>());
            await request;
            if (stop) {
              expect(custom.stoppedBridges, [first.bridgeId]);
              expect(restored.state.byKeyValue(first.value), isNull);
            } else {
              final parked = restored.state.byKeyValue(first.value)!;
              expect(parked.status, AcpConnectionStatus.detached);
              expect(parked.detachReason, AcpDetachReason.user);
              expect(custom.stoppedBridges, isEmpty);
            }
          }
        });

        test('closing a window during its first background load waits for '
            'it and closes the session', () async {
          isPro = true;
          final loadGate = heldGate();
          final (restored, custom, first) = await restoredWithHeldLoad(
            loadGate,
          );
          final background = reconnect(restored, first, background: true);
          await _pump();

          // Closing needs the session's own connection, so the load finishes,
          // at full speed.
          final closing = restored.closeSession(first);
          expect(custom.backgroundIngest[first.bridgeId], [true, false]);
          loadGate.complete();
          expect(await background, isA<AcpSessionLaunchStarted>());
          await closing;
          expect(custom.servers[first.bridgeId]!.closedSessions, [
            first.acpSessionId,
          ]);
          expect(custom.stoppedBridges, [first.bridgeId]);
          expect(restored.state.byKeyValue(first.value), isNull);
        });

        test('a lost connection during a background load leaves it to '
            'reattach', () async {
          isPro = true;
          final loadGate = heldGate();
          final (restored, _, first) = await restoredWithHeldLoad(loadGate);
          final background = reconnect(restored, first, background: true);
          await _pump();

          final detaching = restored.detachSession(
            first,
            reason: AcpDetachReason.connectionLost,
          );
          loadGate.complete();
          expect(await background, isA<AcpSessionLaunchStarted>());
          await detaching;
          final parked = restored.state.byKeyValue(first.value)!;
          expect(parked.status, AcpConnectionStatus.detached);
          expect(parked.detachReason, AcpDetachReason.connectionLost);
          expect(
            await reconnect(restored, first, background: true),
            isA<AcpSessionLaunchStarted>(),
          );
        });

        test('a background load is paced until it finishes', () async {
          isPro = true;
          final (restored, custom, first) = await restoredWithHeldLoad(
            Completer<void>()..complete(),
          );
          expect(
            await reconnect(restored, first, background: true),
            isA<AcpSessionLaunchStarted>(),
          );
          // Paced while it loads, full speed once the session is live.
          expect(custom.backgroundIngest[first.bridgeId], [true, false]);
        });

        test('a background reattach is paced until it finishes', () async {
          isPro = true;
          final loadGate = heldGate();
          final (target, custom, first) = await detachedWithHeldReload(
            loadGate,
          );
          final background = reconnect(target, first, background: true);
          await _pump();
          expect(custom.backgroundIngest[first.bridgeId], [true]);
          loadGate.complete();
          expect(await background, isA<AcpSessionLaunchStarted>());
          expect(custom.backgroundIngest[first.bridgeId], [true, false]);
        });

        test('opening a window mid-load lifts the pacing at once', () async {
          isPro = true;
          for (final open in ['select', 'adopt', 'reconnect']) {
            final loadGate = heldGate();
            final (restored, custom, first) = await restoredWithHeldLoad(
              loadGate,
            );
            final background = reconnect(restored, first, background: true);
            await _pump();
            expect(custom.backgroundIngest[first.bridgeId], [true]);

            final opening = switch (open) {
              'select' => restored.selectSession(first),
              'adopt' => Future<void>.sync(
                () => restored.adoptBackgroundReconnect(first),
              ),
              _ => reconnect(restored, first),
            };
            expect(custom.backgroundIngest[first.bridgeId], [
              true,
              false,
            ], reason: open);
            loadGate.complete();
            expect(await background, isA<AcpSessionLaunchStarted>());
            await opening;
            if (open == 'reconnect') {
              expect(restored.state.selectedKey, first.value);
            }
          }
        });

        test('a window the user opened keeps loading when another window is '
            'acted on', () async {
          isPro = true;
          final loadGate = heldGate();
          final (restored, _, first) = await restoredWithHeldLoad(loadGate);
          final background = reconnect(restored, first, background: true);
          await _pump();
          // The user opened it while its history loads.
          await restored.selectSession(first);

          final starting = restored.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          loadGate.complete();
          expect(await background, isA<AcpSessionLaunchStarted>());
          expect(await starting, isA<AcpSessionLaunchStarted>());
          expect(restored.state.byKeyValue(first.value)!.isLive, isTrue);
        });

        test('a foreground open is not paced', () async {
          isPro = true;
          final (restored, custom, first) = await restoredWithHeldLoad(
            Completer<void>()..complete(),
          );
          expect(
            await reconnect(restored, first),
            isA<AcpSessionLaunchStarted>(),
          );
          expect(custom.backgroundIngest[first.bridgeId], isNull);
        });

        test('a background attach enters recents only once opened', () async {
          isPro = true;
          final (restored, _, first) = await restoredWithHeldLoad(
            Completer<void>()..complete(),
          );
          // Opened on an earlier run; forgotten since.
          await recentSessions.remove(first);
          Future<bool> recorded() async => (await recentSessions.list()).any(
            (recent) => recent.key == first,
          );

          expect(
            await reconnect(restored, first, background: true),
            isA<AcpSessionLaunchStarted>(),
          );
          // Title updates from the replayed history do not record it either.
          await Future<void>.delayed(const Duration(milliseconds: 600));
          expect(await recorded(), isFalse);

          await restored.selectSession(first);
          expect(await recorded(), isTrue);
        });

        test('a background reattach leaves recents alone until the session is '
            'opened again', () async {
          isPro = true;
          final loadGate = heldGate()..complete();
          final (target, _, first) = await detachedWithHeldReload(loadGate);
          // Another session is the one on screen.
          await start(target);
          // Let recents writes from the earlier activity land first.
          await Future<void>.delayed(const Duration(milliseconds: 600));
          await recentSessions.remove(first);
          Future<bool> recorded() async => (await recentSessions.list()).any(
            (recent) => recent.key == first,
          );

          expect(
            await reconnect(target, first, background: true),
            isA<AcpSessionLaunchStarted>(),
          );
          // Title updates from the reloaded history do not record it.
          await Future<void>.delayed(const Duration(milliseconds: 600));
          expect(await recorded(), isFalse);

          target.adoptBackgroundReconnect(first);
          await _pump();
          expect(await recorded(), isTrue);
        });

        test('a failed first background attach shows its error in a chat that '
            'opened it, and a detach queued behind it ends quietly', () async {
          isPro = true;
          for (final opened in [false, true]) {
            final loadGate = heldGate();
            final custom = _FakeConnector(
              serverFactory: (_, bridgeId) => _FakeAcpServer(
                loadResponseGate: bridgeId == 'bridge-1'
                    ? loadGate.future
                    : null,
                loadErrorMessage: bridgeId == 'bridge-1'
                    ? 'No such session'
                    : null,
              ),
            );
            final original = buildManagerWith(custom);
            final first = await start(original);
            await original.dispose();
            final restored = buildManagerWith(custom);
            final background = reconnect(restored, first, background: true);
            await _pump();
            Future<void>? detaching;
            if (opened) {
              restored.adoptBackgroundReconnect(first);
              detaching = restored.detachSession(first);
            }
            loadGate.complete();
            expect(await background, isA<AcpSessionLaunchFailed>());
            await detaching;
            expect(restored.state.byKeyValue(first.value), isNull);
            expect(
              restored.setupFailure(first),
              opened ? isNotNull : isNull,
              reason: 'opened: $opened',
            );
          }
        });

        test('a background attach of a window being closed does not '
            'connect', () async {
          isPro = true;
          final first = await startCopilot();
          await manager.detachSession(
            first,
            reason: AcpDetachReason.connectionLost,
          );
          final connectsBefore = connector.connectTakeOvers.length;
          final keep = manager.closingMuxWindow(
            hostId: first.hostId,
            bridgeId: first.bridgeId,
          );
          expect(
            await reconnect(manager, first, background: true),
            isCancelled(),
          );
          expect(connector.connectTakeOvers.length, connectsBefore);

          // The close failed and the window stays.
          keep();
          expect(
            await reconnect(manager, first, background: true),
            isA<AcpSessionLaunchStarted>(),
          );
        });

        test('a background attach opened mid-load enters recents once '
            'ready', () async {
          isPro = true;
          final loadGate = heldGate();
          final (restored, _, first) = await restoredWithHeldLoad(loadGate);
          await recentSessions.remove(first);
          Future<bool> recorded() async => (await recentSessions.list()).any(
            (recent) => recent.key == first,
          );

          final background = reconnect(restored, first, background: true);
          await _pump();
          restored.adoptBackgroundReconnect(first);
          await _pump();
          expect(await recorded(), isFalse);
          loadGate.complete();
          expect(await background, isA<AcpSessionLaunchStarted>());
          expect(await recorded(), isTrue);
        });

        test('nothing stays attached in the background behind the app '
            'lock', () async {
          isPro = true;
          // One still looking its bridge up does not connect.
          final first = await startCopilot();
          await manager.detachSession(
            first,
            reason: AcpDetachReason.connectionLost,
          );
          final listGate = heldGate();
          connector.listGate = listGate.future;
          final connectsBefore = connector.connectTakeOvers.length;
          final waiting = reconnect(manager, first, background: true);
          await _pump();
          manager.setAppLocked(locked: true);
          listGate.complete();
          expect(await waiting, isDeferred());
          expect(connector.connectTakeOvers.length, connectsBefore);
          manager.setAppLocked(locked: false);

          // One loading history finishes at full speed and detaches.
          for (final firstAttach in [false, true]) {
            final loadGate = heldGate();
            final (target, custom, key) = firstAttach
                ? await restoredWithHeldLoad(loadGate)
                : await detachedWithHeldReload(loadGate);
            final background = reconnect(target, key, background: true);
            await _pump();
            target.setAppLocked(locked: true);
            expect(custom.backgroundIngest[key.bridgeId], [true, false]);
            loadGate.complete();
            expect(await background, isCancelled());
            final parked = target.state.byKeyValue(key.value)!;
            expect(parked.isLive, isFalse, reason: '$firstAttach');
            expect(parked.detachReason, AcpDetachReason.authLock);
            expect(custom.stoppedBridges, isEmpty);

            // Only the user reopens it after the lock.
            target.setAppLocked(locked: false);
            expect(
              await reconnect(target, key, background: true),
              isCancelled(),
            );
            expect(
              await reconnect(target, key),
              isA<AcpSessionLaunchStarted>(),
            );
          }
        });

        test('a load that outlasts the lock stays attached', () async {
          isPro = true;
          final loadGate = heldGate();
          final (restored, _, first) = await restoredWithHeldLoad(loadGate);
          final background = reconnect(restored, first, background: true);
          await _pump();
          restored.setAppLocked(locked: true);
          // The lock's own detach waits for the load.
          final lockDetach = restored.detachSession(
            first,
            reason: AcpDetachReason.authLock,
          );
          // The user unlocked, and perhaps opened the window, before the load
          // finished.
          restored
            ..setAppLocked(locked: false)
            ..adoptBackgroundReconnect(first);
          loadGate.complete();
          expect(await background, isA<AcpSessionLaunchStarted>());
          await lockDetach;
          final session = restored.state.byKeyValue(first.value)!;
          expect(session.isLive, isTrue);
          expect(session.detachReason, isNull);
        });

        test(
          'a reattach a lost connection breaks is left to reattach',
          () async {
            isPro = true;
            final loadGate = heldGate();
            final (target, custom, first) = await detachedWithHeldReload(
              loadGate,
            );
            final background = reconnect(target, first, background: true);
            await _pump();

            // The host's connection drops: the lifecycle's detach waits for the
            // load, which then fails on the closed transport.
            final detaching = target.detachSession(
              first,
              reason: AcpDetachReason.connectionLost,
            );
            await custom.servers[first.bridgeId]!.close();
            expect(await background, isA<AcpSessionLaunchFailed>());
            await detaching;
            final parked = target.state.byKeyValue(first.value)!;
            expect(parked.status, AcpConnectionStatus.detached);
            expect(parked.detachReason, AcpDetachReason.connectionLost);
            expect(parked.error, isNull);

            // Back on the connection, it reattaches in the background.
            loadGate.complete();
            expect(
              await reconnect(target, first, background: true),
              isA<AcpSessionLaunchStarted>(),
            );
          },
        );

        test('a detach queued before a lost connection breaks the reattach '
            'keeps its reason', () async {
          isPro = true;
          for (final reason in [
            AcpDetachReason.user,
            AcpDetachReason.authLock,
          ]) {
            final loadGate = heldGate();
            final (target, custom, first) = await detachedWithHeldReload(
              loadGate,
            );
            final background = reconnect(target, first, background: true);
            await _pump();

            target.setAppLocked(locked: reason == AcpDetachReason.authLock);
            final detaching = target.detachSession(first, reason: reason);
            final lost = target.detachSession(
              first,
              reason: AcpDetachReason.connectionLost,
            );
            await custom.servers[first.bridgeId]!.close();
            expect(await background, isA<AcpSessionLaunchFailed>());
            await detaching;
            await lost;
            final parked = target.state.byKeyValue(first.value)!;
            expect(parked.status, AcpConnectionStatus.detached);
            expect(parked.detachReason, reason);

            loadGate.complete();
            target.setAppLocked(locked: false);
            expect(
              await reconnect(target, first, background: true),
              isCancelled(),
            );
          }
        });

        test(
          'background reconnects of different windows both attach',
          () async {
            isPro = true;
            final first = await startCopilot();
            final second = await startCopilot();
            await manager.detachSession(
              first,
              reason: AcpDetachReason.connectionLost,
            );
            await manager.detachSession(
              second,
              reason: AcpDetachReason.connectionLost,
            );

            final results = await Future.wait([
              reconnect(manager, first, background: true),
              reconnect(manager, second, background: true),
            ]);
            expect(results, everyElement(isA<AcpSessionLaunchStarted>()));
            expect(manager.liveSessionKeyValues, {first.value, second.value});
          },
        );
      });

      test(
        'provider exit marks the session exited without stopping others',
        () async {
          isPro = true;
          final terminals = _FakeCapabilityTerminalExecutor();
          connector = _FakeConnector(
            capabilityBinding: AcpHostCapabilityBinding(
              fileSystem: _FakeCapabilityFileSystem(),
              terminalExecutor: terminals,
            ),
          );
          await manager.dispose();
          manager = buildManager();
          final first = await startCopilot();
          final second = await startCopilot(hostId: 2);
          final server = connector.servers[first.bridgeId]!;
          final terminalRequest = server.pushServerRequest('terminal/create', {
            'sessionId': first.acpSessionId,
            'command': 'sleep',
            'args': ['60'],
          });
          final writeRequest = server.pushServerRequest('fs/write_text_file', {
            'sessionId': first.acpSessionId,
            'path': '/repo/pending.txt',
            'content': 'pending',
          });
          await _pump();
          expect(
            (server.permissionResponses[terminalRequest]! as Map)['terminalId'],
            isNotNull,
          );
          expect(terminals.processes.single.killed, isFalse);
          expect(
            manager.state.byKeyValue(first.value)!.pendingWrites,
            hasLength(1),
          );
          connector
              .statesFor(first.bridgeId)
              .add(
                MonkeyMuxAcpTransportState(
                  status: MonkeyMuxAcpTransportStatus.providerExited,
                  bridgeId: first.bridgeId,
                  lastDeliveredSequence: 0,
                ),
              );
          await _pump();
          expect(
            manager.state.byKeyValue(first.value)!.status,
            AcpConnectionStatus.providerExited,
          );
          expect(terminals.processes.single.killed, isTrue);
          expect(server.permissionResponses[writeRequest], isNotNull);
          expect(server.closed, isTrue);
          // The unrelated second session is untouched.
          expect(
            manager.state.byKeyValue(second.value)!.status,
            AcpConnectionStatus.ready,
          );
          expect(manager.state.byKeyValue(second.value)!.isLive, isTrue);
        },
      );

      test('stop stops the remote bridge and drops the session', () async {
        final key = await startCopilot();
        await manager.stopSession(key);
        expect(connector.stoppedBridges, [key.bridgeId]);
        expect(manager.state.byKeyValue(key.value), isNull);
      });

      test(
        'remote stop failure keeps the live session and recent retry handle',
        () async {
          final key = await startCopilot();
          final stops = <AcpSessionKey>[];
          addTearDown(manager.sessionStops.listen(stops.add).cancel);
          connector.stopError = Exception('SSH unavailable');

          await expectLater(
            manager.stopSession(key),
            throwsA(isA<Exception>()),
          );

          expect(stops, isEmpty);
          expect(manager.state.byKeyValue(key.value)?.isLive, isTrue);
          expect(
            (await recentSessions.list()).map((recent) => recent.key),
            contains(key),
          );
          expect(connector.availableBridges, contains(key.bridgeId));
        },
      );

      test(
        'remote delete failure keeps the session and recent retry handle',
        () async {
          final key = await startCopilot();
          connector.servers[key.bridgeId]!.failDelete = true;

          await expectLater(manager.deleteSession(key), throwsA(isA<Object>()));

          expect(manager.state.byKeyValue(key.value)?.isLive, isTrue);
          expect(connector.stoppedBridges, isEmpty);
          expect(
            (await recentSessions.list()).map((recent) => recent.key),
            contains(key),
          );
        },
      );

      test('idle reconnect refreshes session setup safely', () async {
        final key = await startCopilot();
        await manager.detachSession(key);
        final result = await manager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        expect(result, isA<AcpSessionLaunchStarted>());
        final state = manager.state.byKeyValue(key.value)!;
        expect(state.status, AcpConnectionStatus.ready);
        expect(state.isLive, isTrue);
        final attachedServer = connector.servers[key.bridgeId]!;
        expect(attachedServer.methods, contains('session/resume'));
        expect(attachedServer.methods, isNot(contains('session/load')));
      });

      for (final hasStoredHistory in [false, true]) {
        test(
          'cold open with direct bridge replay and durable history=$hasStoredHistory',
          () async {
            const id = 'stored-session';
            final connector = _FakeConnector(
              serverFactory: (_, _) => _FakeAcpServer(
                onInitialize: (server) => server.pushUpdate(id, {
                  'sessionUpdate': 'agent_message_chunk',
                  'content': {'type': 'text', 'text': 'bridge reply'},
                }),
                replayTextOnLoad: hasStoredHistory ? 'stored reply' : null,
              ),
            )..availableBridges.add('live-bridge');
            final manager = buildManagerWith(connector);
            final result = await manager.reconnectSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.copilotCli,
              bridgeId: 'live-bridge',
              acpSessionId: id,
              cwd: '/repo',
            );
            final key = (result as AcpSessionLaunchStarted).key;
            expect(
              connector.servers['live-bridge']!.methods,
              contains('session/load'),
            );
            final messages = manager.state
                .byKeyValue(key.value)!
                .timeline
                .entries
                .whereType<AcpMessageEntry>();
            expect(
              messages.expand(
                (m) => m.content.whereType<AcpTextContent>().map((c) => c.text),
              ),
              [if (hasStoredHistory) 'stored reply' else 'bridge reply'],
            );
          },
        );
      }

      test('compact-baseline reconnect loads durable history', () async {
        final key = await startCopilot();
        await manager.detachSession(key);
        connector.skippedHistoricalReplay = true;

        final result = await manager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );

        expect(result, isA<AcpSessionLaunchStarted>());
        final attachedServer = connector.servers[key.bridgeId]!;
        expect(attachedServer.methods, contains('session/load'));
        expect(attachedServer.methods, isNot(contains('session/resume')));
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.ready,
        );
      });

      for (final scenario in [
        'preload',
        'cold open',
        'different session',
        'different provider',
        'different error',
        'completed turn',
      ]) {
        test('unpersisted MCP resume refusal ($scenario)', () async {
          const refusal =
              'Invalid params: Changing mcpServers requires a '
              'persisted session. Create a new session instead';
          final custom = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(
              protocolV2: true,
              resumeInvalidParams: scenario == 'different error'
                  ? 'Invalid params: Cannot change mcpServers while session work is in progress. Retry when idle'
                  : refusal,
            ),
          );
          final original = buildManagerWith(custom);
          final started = await original.startNewSession(
            hostId: 1,
            providerId: scenario == 'different provider'
                ? AcpBuiltinProviderIds.copilotCli
                : AcpBuiltinProviderIds.codex,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          if (scenario == 'completed turn') {
            await original.prompt(key, const [AcpTextContent('first')]);
          }
          await original.detachSession(
            key,
            reason: AcpDetachReason.connectionLost,
          );
          final target = scenario == 'cold open'
              ? buildManagerWith(custom)
              : original;
          final result = await target.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
            selectOnSuccess: scenario != 'preload',
            knownRemoteBridge: MonkeyMuxAcpBridgeMetadata(
              id: key.bridgeId,
              providerId: key.providerId,
              provider: 'Agent',
              sessionId: scenario == 'different session'
                  ? 'fork'
                  : key.acpSessionId,
              commandHash: 'hash',
              state: MonkeyMuxAcpProviderState.running,
              clientCount: 0,
              pendingRequestCount: 0,
              inFlightTurnCount: 0,
              lastActivity: DateTime(2026),
              startedAt: DateTime(2026),
              nextSequence: 7,
            ),
          );
          final server = custom.servers[key.bridgeId]!;
          expect(server.resumedIds, [key.acpSessionId]);
          expect(server.newSessionCwds, isEmpty);
          expect(custom.startedBridges, [key.bridgeId]);
          expect(custom.stoppedBridges, isEmpty);
          if (scenario == 'preload' || scenario == 'cold open') {
            expect(result, isA<AcpSessionLaunchStarted>());
            expect(
              target.state.byKeyValue(key.value)!.status,
              AcpConnectionStatus.ready,
            );
            await target.prompt(key, const [AcpTextContent('hello')]);
            expect(server.promptSessionIds, [key.acpSessionId]);
          } else {
            expect(
              (result as AcpSessionLaunchFailed).error.kind,
              AcpSessionErrorKind.protocol,
            );
          }
        });
      }

      test('already-loaded history reconnect stays live and warns after app restart', () async {
        var rejectLoad = false;
        final liveConnector = _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(
            rejectLoadAlreadyLoaded: rejectLoad,
            rejectResume: rejectLoad,
          ),
        );
        final firstManager = buildManagerWith(liveConnector);
        final started = await firstManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        await firstManager.detachSession(key);
        rejectLoad = true;
        liveConnector.skippedHistoricalReplay = true;

        // A fresh manager has no in-memory timeline from the prior app process.
        final reconnectedManager = buildManagerWith(liveConnector);
        final result = await reconnectedManager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );

        expect(result, isA<AcpSessionLaunchStarted>());
        final attachedServer = liveConnector.servers[key.bridgeId]!;
        expect(attachedServer.methods, contains('session/load'));
        expect(attachedServer.methods, contains('session/resume'));
        final state = reconnectedManager.state.byKeyValue(key.value)!;
        expect(state.status, AcpConnectionStatus.ready);
        expect(state.timeline.entries, isEmpty);
        expect(state.warning?.kind, AcpSessionErrorKind.historyUnavailable);
        expect(
          state.warning?.message,
          'Earlier messages could not be restored in this view.',
        );

        await reconnectedManager.detachSession(key);
        rejectLoad = false;
        final refreshed = await reconnectedManager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        expect(refreshed, isA<AcpSessionLaunchStarted>());
        expect(reconnectedManager.state.byKeyValue(key.value)!.warning, isNull);
      });

      test('resume replay avoids a degraded-history warning', () async {
        var reconnecting = false;
        final liveConnector = _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(
            rejectLoadAlreadyLoaded: reconnecting,
            replayTextOnResume: reconnecting ? 'restored history' : null,
          ),
        );
        final firstManager = buildManagerWith(liveConnector);
        final started = await firstManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        await firstManager.detachSession(key);
        reconnecting = true;
        liveConnector.skippedHistoricalReplay = true;

        final reconnectedManager = buildManagerWith(liveConnector);
        final result = await reconnectedManager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );

        expect(result, isA<AcpSessionLaunchStarted>());
        final state = reconnectedManager.state.byKeyValue(key.value)!;
        expect(state.timeline.entries, isNotEmpty);
        expect(state.warning, isNull);
      });

      test(
        'already-loaded response with whitespace-different id still fails',
        () async {
          var rejectLoad = false;
          final liveConnector = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(
              rejectLoadAlreadyLoaded: rejectLoad,
              alreadyLoadedSessionId: 'SESSION-1',
            ),
          );
          final firstManager = buildManagerWith(liveConnector);
          final started = await firstManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          await firstManager.detachSession(key);
          rejectLoad = true;
          liveConnector.skippedHistoricalReplay = true;

          final reconnectedManager = buildManagerWith(liveConnector);
          final result = await reconnectedManager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: ' SESSION-1',
            cwd: '/repo',
          );

          expect(result, isA<AcpSessionLaunchFailed>());
          final error = (result as AcpSessionLaunchFailed).error;
          expect(error.kind, AcpSessionErrorKind.protocol);
          expect(reconnectedManager.state.byKeyValue(key.value), isNull);
        },
      );

      test('detach during a turn reattaches without resume and keeps progress live', () async {
        final key = await startCopilot();
        final originalServer = connector.servers[key.bridgeId]!
          ..holdPrompts = true;
        Object? detachedPromptError;
        unawaited(
          manager
              .prompt(key, const [AcpTextContent('keep working')])
              .then<void>(
                (_) {},
                onError: (error) => detachedPromptError = error,
              ),
        );
        await _pump();
        originalServer.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'live-tool',
          'title': 'Search',
          'status': 'in_progress',
          'rawInput': {'query': 'needle'},
        });
        await _pump();
        connector.bridgeStatusInFlightTurnCount = 1;

        await manager.detachSession(key);
        await _pump();
        final detached = manager.state.byKeyValue(key.value)!;
        expect(detached.promptStatus, AcpPromptStatus.streaming);
        expect(detached.error, isNull);
        expect(
          detached.timeline.entries.whereType<AcpMessageEntry>(),
          isNotEmpty,
        );
        expect(detachedPromptError, isNotNull);

        final result = await manager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        expect(result, isA<AcpSessionLaunchStarted>());
        final attachedServer = connector.servers[key.bridgeId]!;
        expect(attachedServer.methods, isNot(contains('initialize')));
        expect(attachedServer.methods, isNot(contains('session/resume')));
        expect(attachedServer.methods, isNot(contains('session/load')));
        expect(
          manager.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );

        attachedServer.holdPrompts = true;
        final followUp = manager.prompt(key, const [
          AcpTextContent('follow up'),
        ]);
        await _pump();
        expect(attachedServer.heldPromptCount, 0);
        final queuedUser = manager.state
            .byKeyValue(key.value)!
            .timeline
            .queuedPrompts
            .last;
        expect(queuedUser.queued, isTrue);

        attachedServer.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'live-tool',
          'status': 'completed',
          'content': [
            {
              'type': 'content',
              'content': {'type': 'text', 'text': '3 matches'},
            },
          ],
        });
        await _pump();
        final progressed = manager.state.byKeyValue(key.value)!;
        expect(
          progressed.timeline.entries
              .whereType<AcpToolCallEntry>()
              .single
              .status
              ?.value,
          'completed',
        );
        expect(progressed.promptStatus, AcpPromptStatus.streaming);
        attachedServer.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'monitor',
          'title': 'Watch CI',
          'status': 'in_progress',
        });
        await _pump();
        connector.bridgeStatusInFlightTurnCount = 0;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(attachedServer.methods, contains('session/resume'));
        expect(manager.state.byKeyValue(key.value)!.configOptions, isNotEmpty);
        expect(attachedServer.heldPromptCount, 1);
        expect(
          manager.state.byKeyValue(key.value)!.liveTools['monitor']?.title,
          'Watch CI',
        );
        attachedServer.completeNextPrompt();
        await followUp;
        expect(
          manager.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );
      });

      test(
        'app teardown leaves a live remote turn attachable without resume',
        () async {
          final key = await startCopilot();
          connector.bridgeStatusInFlightTurnCount = 1;
          final now = DateTime.now();
          connector.remoteMetadata = [
            MonkeyMuxAcpBridgeMetadata(
              id: key.bridgeId,
              providerId: key.providerId,
              sessionId: key.acpSessionId,
              cwd: '/repo',
              provider: 'Copilot CLI',
              commandHash: 'hash',
              state: MonkeyMuxAcpProviderState.running,
              clientCount: 0,
              pendingRequestCount: 0,
              inFlightTurnCount: 1,
              lastActivity: now,
              startedAt: now,
              nextSequence: 5,
            ),
          ];

          await manager.dispose();
          expect(connector.stoppedBridges, isEmpty);
          expect(connector.availableBridges, contains(key.bridgeId));

          final restoredManager = buildManagerWith(connector);
          final recents = await restoredManager.loadRecentSessions();
          expect(recents.map((recent) => recent.key), contains(key));
          final result = await restoredManager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );

          expect(result, isA<AcpSessionLaunchStarted>());
          final attachedServer = connector.servers[key.bridgeId]!;
          expect(attachedServer.methods, contains('initialize'));
          expect(attachedServer.methods, isNot(contains('session/resume')));
          expect(attachedServer.methods, isNot(contains('session/load')));
          expect(
            restoredManager.state.byKeyValue(key.value)!.promptStatus,
            AcpPromptStatus.streaming,
          );
        },
      );

      test('says it has a chat open when it rejoins one whose turn is '
          'running', () async {
        final key = await startCopilot();
        connector.bridgeStatusInFlightTurnCount = 1;
        final now = DateTime.now();
        connector.remoteMetadata = [
          MonkeyMuxAcpBridgeMetadata(
            id: key.bridgeId,
            providerId: key.providerId,
            sessionId: key.acpSessionId,
            cwd: '/repo',
            provider: 'Copilot CLI',
            commandHash: 'hash',
            state: MonkeyMuxAcpProviderState.running,
            clientCount: 0,
            pendingRequestCount: 0,
            inFlightTurnCount: 1,
            lastActivity: now,
            startedAt: now,
            nextSequence: 5,
          ),
        ];
        await manager.dispose();
        // Closing the connection says enough: the bridge keeps what it knew
        // until this device attaches again.
        expect(connector.openSessions[key.bridgeId], [
          {key.acpSessionId},
        ]);
        connector.openSessions.clear();
        connector.openSessionsToldAfter.clear();

        final restoredManager = buildManagerWith(connector);
        final result = await restoredManager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );

        expect(result, isA<AcpSessionLaunchStarted>());
        // Nothing it sent the agent names the chat.
        final attachedServer = connector.servers[key.bridgeId]!;
        expect(attachedServer.methods, isNot(contains('session/resume')));
        expect(attachedServer.methods, isNot(contains('session/load')));
        expect(connector.openSessions[key.bridgeId], [
          {key.acpSessionId},
        ]);
        // Said before the connection opened, so its hello carries it.
        expect(connector.openSessionsToldAfter[key.bridgeId], [0]);
      });

      for (final (savedId, expectedId) in [
        ('adapter-id', 'conversation-id'),
        ('native-id', 'native-id'),
        ('empty-adapter-id', 'session-1'),
      ]) {
        test('Antigravity reopens $savedId with the built-in server', () async {
          final fs = _FakeCapabilityFileSystem();
          fs.files['.agy-acp-state/sessions.json'] = Uint8List.fromList(
            utf8.encode(
              '{"sessions":{"adapter-id":{"conversationId":"conversation-id"},"empty-adapter-id":{"conversationId":null}}}',
            ),
          );
          final remote = _FakeConnector(
            capabilityBinding: AcpHostCapabilityBinding(
              fileSystem: fs,
              terminalExecutor: _FakeCapabilityTerminalExecutor(),
            ),
          );
          final restored = buildManagerWith(remote);
          final result = await restored.reconnectSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.antigravity,
            bridgeId: 'expired-bridge',
            acpSessionId: savedId,
            cwd: '/repo',
          );
          expect(
            (result as AcpSessionLaunchStarted).key.acpSessionId,
            expectedId,
          );
          expect(remote.lastLaunchArgv, ['agy', 'acp']);
        });
      }

      test('resume after helper upgrade recreates an expired bridge and keeps the ACP session id', () async {
        final key = await startCopilot();
        await manager.detachSession(key);
        connector.availableBridges.remove(key.bridgeId);
        Future<bool> confirmInstall(MonkeyMuxInstallRequest _) async => true;

        final result = await manager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
          confirmInstall: confirmInstall,
        );

        expect(result, isA<AcpSessionLaunchStarted>());
        final resumedKey = (result as AcpSessionLaunchStarted).key;
        expect(resumedKey.bridgeId, isNot(key.bridgeId));
        expect(resumedKey.acpSessionId, key.acpSessionId);
        expect(connector.startedBridges, hasLength(2));
        expect(connector.lastListConfirmInstall, same(confirmInstall));
        expect(
          connector.servers[resumedKey.bridgeId]!.methods,
          contains('session/load'),
        );
        expect(manager.state.byKeyValue(key.value), isNull);
        expect(manager.state.byKeyValue(resumedKey.value)!.isLive, isTrue);
        final recents = await manager.loadRecentSessions();
        expect(recents.map((recent) => recent.key), contains(resumedKey));
        expect(recents.map((recent) => recent.key), isNot(contains(key)));
      });

      test('resuming a session whose agent another device already started '
          'joins that agent', () async {
        final key = await startCopilot();
        await manager.detachSession(key);
        connector.availableBridges.remove(key.bridgeId);
        // The other device restarted the chat: its bridge runs the session.
        const theirs = 'bridge-theirs';
        connector
          ..availableBridges.add(theirs)
          ..bridgeRunningSession = (sessionId) =>
              sessionId == key.acpSessionId ? theirs : null;

        final result = await manager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );

        expect(result, isA<AcpSessionLaunchStarted>());
        final joined = (result as AcpSessionLaunchStarted).key;
        expect(joined.bridgeId, theirs);
        expect(joined.acpSessionId, key.acpSessionId);
        expect(connector.startResumeSessionIds, [null, key.acpSessionId]);
        // No second agent was started for the session.
        expect(connector.startedBridges, [key.bridgeId]);
        expect(manager.state.byKeyValue(key.value), isNull);
        expect(manager.state.byKeyValue(joined.value)!.isLive, isTrue);
        expect(manager.state.selectedKey, joined.value);
        expect(connector.servers[theirs]!.methods, contains('session/load'));
        final recents = await manager.loadRecentSessions();
        expect(recents.map((recent) => recent.key), contains(joined));
        expect(recents.map((recent) => recent.key), isNot(contains(key)));
      });

      for (final joined in [false, true]) {
        test(
          'project window reconnect refuses a sibling bridge (joined=$joined)',
          () async {
            await manager.dispose();
            manager = buildManager(owner: 11);
            const bridge = 'bridge-theirs';
            connector
              ..availableBridges.add(bridge)
              ..bridgeRunningSession = (_) => bridge;
            final result = joined
                ? await manager.resumeProviderSession(
                    hostId: 1,
                    connectionId: 22,
                    providerId: AcpBuiltinProviderIds.copilotCli,
                    acpSessionId: 'theirs',
                    cwd: '/repo',
                  )
                : await manager.reconnectSession(
                    hostId: 1,
                    connectionId: 22,
                    providerId: AcpBuiltinProviderIds.copilotCli,
                    acpSessionId: 'theirs',
                    bridgeId: bridge,
                    cwd: '/repo',
                  );
            expect(result, isA<AcpSessionLaunchFailed>());
            expect(manager.state.sessions, isEmpty);
            expect(connector.connectTakeOvers, isEmpty);
            expect(connector.stoppedBridges, isEmpty);
          },
        );
      }

      for (final expired in [false, true]) {
        for (final target in ['sibling', 'owned', 'fresh']) {
          test(
            'project resume protects replacement candidates (expired=$expired, target=$target)',
            () async {
              await manager.dispose();
              manager = buildManager(owner: target == 'sibling' ? 11 : 22);
              final first = await startCopilot();
              if (target != 'fresh') {
                connector
                  ..availableBridges.add('running')
                  ..bridgeRunningSession = (_) => 'running';
              }
              final result = expired
                  ? await manager.reconnectSession(
                      hostId: 1,
                      connectionId: 22,
                      providerId: first.providerId,
                      bridgeId: 'gone',
                      acpSessionId: 'second',
                      cwd: '/repo',
                      replace: [first],
                    )
                  : await manager.resumeProviderSession(
                      hostId: 1,
                      connectionId: 22,
                      providerId: first.providerId,
                      acpSessionId: 'second',
                      cwd: '/repo',
                      replace: [first],
                    );
              if (target == 'sibling') {
                expect(result, isA<AcpSessionLaunchFailed>());
                expect(connector.stoppedBridges, isEmpty);
                expect(manager.liveSessionKeyValues, {first.value});
              } else {
                expect(result, isA<AcpSessionLaunchStarted>());
                expect(connector.stoppedBridges, [first.bridgeId]);
                expect(manager.liveSessionKeyValues, {
                  (result as AcpSessionLaunchStarted).key.value,
                });
              }
            },
          );
        }
      }

      test('project resume protects a live chat if a fresh bridge outlives its workspace', () async {
        final first = await startCopilot();
        final gate = Completer<void>();
        connector.startGate = gate.future;
        final pending = manager.resumeProviderSession(
          hostId: 1,
          connectionId: 22,
          providerId: first.providerId,
          acpSessionId: 'second',
          cwd: '/repo',
          replace: [first],
        );
        await _pump();
        expect(connector.startedBridges, hasLength(2));
        expect(connector.stoppedBridges, isEmpty);
        activeWorkspace = 'other';
        gate.complete();
        expect(await pending, isA<AcpSessionLaunchFailed>());
        expect(connector.askedToStopIfUnattached, [
          connector.startedBridges.last,
        ]);
        expect(connector.stoppedBridges, [connector.startedBridges.last]);
        expect(manager.liveSessionKeyValues, {first.value});
      });

      test(
        'project window reconnect preserves a joined bridge connection',
        () async {
          await manager.dispose();
          manager = buildManager(owner: 22);
          const bridge = 'bridge-theirs';
          connector
            ..availableBridges.add(bridge)
            ..bridgeRunningSession = (_) => bridge;
          final result = await manager.resumeProviderSession(
            hostId: 1,
            connectionId: 22,
            providerId: AcpBuiltinProviderIds.copilotCli,
            acpSessionId: 'theirs',
            cwd: '/repo',
          );
          final joined = (result as AcpSessionLaunchStarted).key;
          connector.bridgeRunningSession = null;
          await manager.restartAfterSignIn(joined);
          expect(connector.startConnectionIds, [22, 22]);
        },
      );

      test('a session that fails to open on another device\'s agent leaves '
          'that agent running', () async {
        const theirs = 'bridge-theirs';
        final custom = _FakeConnector(
          serverFactory: (_, bridgeId) => _FakeAcpServer(
            loadErrorMessage: bridgeId == theirs ? 'No such session' : null,
          ),
        );
        final customManager = buildManagerWith(custom);
        final started = await customManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        await customManager.detachSession(key);
        custom
          ..availableBridges.remove(key.bridgeId)
          ..availableBridges.add(theirs)
          ..bridgeRunningSession = (_) => theirs;

        final result = await customManager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );

        expect(result, isA<AcpSessionLaunchFailed>());
        // The other device is still using it.
        expect(custom.stoppedBridges, isNot(contains(theirs)));
        expect(custom.availableBridges, contains(theirs));
      });

      test('a start the host refuses says what was refused, not that '
          'MonkeyMux could not be prepared', () async {
        connector.startError = monkeyMuxAcpStartRefused(
          'working directory is unavailable',
        );

        final result = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo/gone',
        );

        final error = (result as AcpSessionLaunchFailed).error;
        expect(error.kind, AcpSessionErrorKind.bridgeUnavailable);
        expect(error.message, contains('folder'));
        expect(error.message, isNot(contains('prepared')));
      });

      test('a bridge startup timeout remains retryable', () async {
        connector.startError = monkeyMuxAcpStartRefused(
          'ACP bridge did not start',
        );
        final result = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.codex,
          cwd: '/repo',
        );

        final error = (result as AcpSessionLaunchFailed).error;
        expect(error.retryable, isTrue);
        expect(error.message, contains('too long'));
      });

      test(
        'discovered native session starts a fresh bridge and resumes',
        () async {
          const nativeSessionId = 'provider-history-session';

          final result = await manager.resumeProviderSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            acpSessionId: nativeSessionId,
            cwd: '/repo',
          );

          expect(result, isA<AcpSessionLaunchStarted>());
          final key = (result as AcpSessionLaunchStarted).key;
          expect(key.acpSessionId, nativeSessionId);
          expect(connector.startedBridges, hasLength(1));
          final methods = connector.servers[key.bridgeId]!.methods;
          expect(methods, contains('session/load'));
          expect(methods, isNot(contains('session/resume')));
          expect(manager.state.byKeyValue(key.value)!.isLive, isTrue);
        },
      );

      test('fork creates a sibling session on the same bridge', () async {
        isPro = true;
        final key = await startCopilot();
        final result = await manager.forkSession(key);
        expect(result, isA<AcpSessionLaunchStarted>());
        final forkKey = (result as AcpSessionLaunchStarted).key;
        expect(forkKey.acpSessionId, isNot(key.acpSessionId));
        expect(forkKey.bridgeId, key.bridgeId);
        // The original remains tracked and live.
        expect(manager.state.byKeyValue(key.value)!.isLive, isTrue);
        expect(manager.state.byKeyValue(forkKey.value)!.isLive, isTrue);
        expect(
          (await recentSessions.list()).map((recent) => recent.key),
          contains(forkKey),
        );
      });

      test('a fork answered as the manager is disposed is released, not '
          'published', () async {
        isPro = true;
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        Future<void>? disposing;
        server.onForkAnswered = () => disposing = manager.dispose();

        final result = await manager.forkSession(key);
        await disposing;

        expect(result, isA<AcpSessionLaunchFailed>());
      });
    });

    group('replay overflow', () {
      test(
        'surfaces a non-fatal warning without failing the session',
        () async {
          final key = await startCopilot();
          connector
              .errorsFor(key.bridgeId)
              .add(
                const MonkeyMuxAcpBridgeException(
                  MonkeyMuxAcpBridgeErrorKind.replayOverflow,
                  'overflow',
                ),
              );
          await _pump();
          final state = manager.state.byKeyValue(key.value)!;
          // Surfaced as a distinct warning, not a fatal error.
          expect(state.warning, isNotNull);
          expect(state.warning!.kind, AcpSessionErrorKind.replayOverflow);
          expect(state.error, isNull);
          // The session keeps running and stays live.
          expect(state.status, AcpConnectionStatus.ready);
          expect(state.isLive, isTrue);
          // The message is content-free.
          expect(state.warning!.message, isNot(contains('overflow')));
        },
      );

      test('is preserved separately from a later fatal transport failure', () async {
        final key = await startCopilot();
        connector
            .errorsFor(key.bridgeId)
            .add(
              const MonkeyMuxAcpBridgeException(
                MonkeyMuxAcpBridgeErrorKind.replayOverflow,
                'overflow',
              ),
            );
        await _pump();
        connector
            .statesFor(key.bridgeId)
            .add(
              MonkeyMuxAcpTransportState(
                status: MonkeyMuxAcpTransportStatus.failed,
                bridgeId: key.bridgeId,
                lastDeliveredSequence: 0,
              ),
            );
        await _pump();
        final state = manager.state.byKeyValue(key.value)!;
        // The fatal failure is recorded in `error`; the replay-overflow warning
        // is retained separately rather than being clobbered.
        expect(state.status, AcpConnectionStatus.failed);
        expect(state.error!.kind, AcpSessionErrorKind.transport);
        expect(state.warning!.kind, AcpSessionErrorKind.replayOverflow);
      });
    });

    group('capability adaptation', () {
      AcpSessionManager managerFor(_FakeConnector custom) =>
          buildManagerWith(custom);

      test(
        'authentication-required stops the fresh bridge and leaves no session',
        () async {
          final authConnector = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(
              authMethods: const [
                {'id': 'oauth', 'name': 'Sign in'},
              ],
            ),
          );
          final authManager = managerFor(authConnector);
          final result = await authManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          expect(result, isA<AcpSessionLaunchFailed>());
          expect(
            (result as AcpSessionLaunchFailed).error.kind,
            AcpSessionErrorKind.authenticationRequired,
          );
          // Without a sign-in chooser the launch cannot authenticate, so the
          // orphaned bridge is stopped just like any other failed creation. The
          // UI offers the provider's terminal-auth command and the user retries
          // cleanly.
          expect(authConnector.startedBridges, hasLength(1));
          expect(authConnector.stoppedBridges, authConnector.startedBridges);
          // No session or attachment is left tracked.
          expect(authManager.state.sessions, isEmpty);
          expect(authManager.liveSessionKeyValues, isEmpty);
        },
      );

      group('sign-in', () {
        const agentMethod = {
          'id': 'agent-login',
          'name': 'Agent login',
          'description': 'Sign in with the agent',
        };
        const terminalMethod = {
          'id': 'terminal-login',
          'name': 'Terminal login',
          'type': 'terminal',
          'args': ['--login', 'with space'],
          'env': {'ACP_LOGIN': '1'},
        };
        const retiredMethod = {
          'id': 'env-login',
          'name': 'Env var',
          'type': 'env_var',
        };

        _FakeConnector authConnector({
          String? authenticateErrorMessage,
          bool promptRequiresAuthentication = false,
          bool authenticated = false,
        }) => _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(
            authMethods: const [agentMethod, terminalMethod, retiredMethod],
            authenticateErrorMessage: authenticateErrorMessage,
            promptRequiresAuthentication: promptRequiresAuthentication,
            authenticated: authenticated,
            supportsLogout: true,
          ),
        );

        AcpAuthMethod methodWithId(
          AcpAuthenticationRequest request,
          String id,
        ) => request.methods.singleWhere((method) => method.id == id);

        test('advertises terminal auth to the agent', () async {
          final key = await startCopilot();
          final params = connector.servers[key.bridgeId]!.initializeParams!;
          final capabilities = params['clientCapabilities']! as Map;
          expect(capabilities['auth'], {'terminal': true});
          expect((capabilities['_meta'] as Map?)?['terminal-auth'], isTrue);
        });

        test('agent method authenticates on the same bridge and retries setup once', () async {
          final custom = authConnector();
          final authManager = buildManagerWith(custom);
          final requests = <AcpAuthenticationRequest>[];
          final result = await authManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
            chooseAuthentication: (request) async {
              requests.add(request);
              final error = await request.authenticate(
                methodWithId(request, 'agent-login'),
              );
              expect(error, isNull);
              return const AcpAuthenticationCompleted();
            },
          );

          expect(result, isA<AcpSessionLaunchStarted>());
          final request = requests.single;
          expect(request.providerLabel, acpCopilotCliProvider.label);
          // The retired env_var draft is never offered.
          expect(request.methods.map((method) => method.id), [
            'agent-login',
            'terminal-login',
          ]);
          final server = custom.servers[custom.startedBridges.single]!;
          expect(server.authenticatedMethodIds, ['agent-login']);
          expect(
            server.methods.where((method) => method == 'session/new'),
            hasLength(2),
          );
          expect(custom.startedBridges, hasLength(1));
          expect(custom.stoppedBridges, isEmpty);
          final key = (result as AcpSessionLaunchStarted).key;
          final state = authManager.state.byKeyValue(key.value)!;
          expect(state.status, AcpConnectionStatus.ready);
          expect(state.pendingAuthentication, isFalse);
          expect(state.error, isNull);
        });

        test(
          'declining the chooser fails and stops the fresh bridge',
          () async {
            final custom = authConnector();
            final authManager = buildManagerWith(custom);
            final result = await authManager.startNewSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.copilotCli,
              cwd: '/repo',
              chooseAuthentication: (_) async => null,
            );

            expect(
              (result as AcpSessionLaunchFailed).error.kind,
              AcpSessionErrorKind.authenticationRequired,
            );
            expect(result.terminalAuthentication, isNull);
            expect(
              custom
                  .servers[custom.startedBridges.single]!
                  .authenticatedMethodIds,
              isEmpty,
            );
            expect(custom.stoppedBridges, custom.startedBridges);
            expect(authManager.state.sessions, isEmpty);
          },
        );

        test(
          'terminal method never authenticates and returns the login launch',
          () async {
            final custom = authConnector();
            final authManager = buildManagerWith(custom);
            AcpSessionError? terminalAuthenticateError;
            final result = await authManager.startNewSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.copilotCli,
              cwd: '/repo',
              chooseAuthentication: (request) async {
                final method = methodWithId(request, 'terminal-login');
                // Terminal methods MUST NOT be sent to authenticate.
                terminalAuthenticateError = await request.authenticate(method);
                return AcpAuthenticationInTerminal(method);
              },
            );

            expect(
              terminalAuthenticateError?.kind,
              AcpSessionErrorKind.unsupportedCapability,
            );
            final failed = result as AcpSessionLaunchFailed;
            expect(
              failed.error.kind,
              AcpSessionErrorKind.authenticationRequired,
            );
            final launch = failed.terminalAuthentication!;
            expect(launch.hostId, 1);
            expect(launch.providerId, AcpBuiltinProviderIds.copilotCli);
            expect(launch.method.id, 'terminal-login');
            expect(launch.argv, [
              ...acpCopilotCliProvider.launchCommand.argv,
              '--login',
              'with space',
            ]);
            expect(launch.environment, {'ACP_LOGIN': '1'});
            expect(launch.workingDirectory, '/repo');
            final server = custom.servers[custom.startedBridges.single]!;
            expect(server.authenticatedMethodIds, isEmpty);
            expect(server.methods, isNot(contains('authenticate')));
            // The login is out-of-band; the caller relaunches a fresh bridge.
            expect(custom.stoppedBridges, custom.startedBridges);
          },
        );

        test('reports a failed authenticate without throwing', () async {
          final custom = authConnector(authenticateErrorMessage: 'Denied');
          final authManager = buildManagerWith(custom);
          AcpSessionError? authenticateError;
          final result = await authManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
            chooseAuthentication: (request) async {
              authenticateError = await request.authenticate(
                methodWithId(request, 'agent-login'),
              );
              return null;
            },
          );

          expect(
            authenticateError?.kind,
            AcpSessionErrorKind.authenticationRequired,
          );
          expect(authenticateError?.message, contains('Denied'));
          expect(result, isA<AcpSessionLaunchFailed>());
          expect(custom.stoppedBridges, custom.startedBridges);
        });

        test('a prompt rejected with auth_required surfaces sign-in, and '
            'authenticateSession restores the live session', () async {
          final custom = authConnector(
            authenticated: true,
            promptRequiresAuthentication: true,
          );
          final authManager = buildManagerWith(custom);
          final started = await authManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          final server = custom.servers[key.bridgeId]!;

          expect(await authManager.logout(key), isNull);
          expect(server.methods, contains('logout'));

          await expectLater(
            authManager.prompt(key, const [AcpTextContent('hi')]),
            throwsA(isA<AcpRemoteException>()),
          );
          var state = authManager.state.byKeyValue(key.value)!;
          expect(state.status, AcpConnectionStatus.authenticationRequired);
          expect(state.pendingAuthentication, isTrue);
          expect(state.error?.kind, AcpSessionErrorKind.authenticationRequired);
          expect(
            state.authMethods.map((method) => method.id),
            contains('agent-login'),
          );

          final agent = state.authMethods.singleWhere(
            (method) => method.id == 'agent-login',
          );
          expect(await authManager.authenticateSession(key, agent), isNull);
          state = authManager.state.byKeyValue(key.value)!;
          expect(state.status, AcpConnectionStatus.ready);
          expect(state.pendingAuthentication, isFalse);
          expect(state.error, isNull);

          final terminal = state.authMethods.singleWhere(
            (method) => method.id == 'terminal-login',
          );
          final launch = authManager.terminalAuthenticationLaunch(
            key,
            terminal,
          )!;
          expect(launch.argv.last, 'with space');
        });

        test(
          'logout is refused when the agent does not advertise it',
          () async {
            final key = await startCopilot();
            final error = await manager.logout(key);
            expect(error?.kind, AcpSessionErrorKind.unsupportedCapability);
            expect(
              connector.servers[key.bridgeId]!.methods,
              isNot(contains('logout')),
            );
          },
        );

        for (final recoverTransport in [false, true]) {
          test(
            'sign-in resumes follow-ups after authentication failure (SSH recovery: $recoverTransport)',
            () async {
              final custom = authConnector(authenticated: true);
              final authManager = buildManagerWith(custom);
              final started = await authManager.startNewSession(
                hostId: 1,
                providerId: AcpBuiltinProviderIds.copilotCli,
                cwd: '/repo',
              );
              final key = (started as AcpSessionLaunchStarted).key;
              final server = custom.servers[key.bridgeId]!..holdPrompts = true;
              final first = authManager.prompt(key, const [
                AcpTextContent('first'),
              ]);
              await _pump();
              final followUp = authManager.prompt(key, const [
                AcpTextContent('follow-up'),
              ]);
              final failure = expectLater(
                first,
                throwsA(isA<AcpRemoteException>()),
              );
              server.failNextPrompt('Authentication required');
              await failure;
              await _pump();
              expect(server.heldPromptCount, 0);
              if (recoverTransport) {
                for (final status in [
                  MonkeyMuxAcpTransportStatus.reconnecting,
                  MonkeyMuxAcpTransportStatus.connected,
                ]) {
                  custom
                      .statesFor(key.bridgeId)
                      .add(
                        MonkeyMuxAcpTransportState(
                          status: status,
                          bridgeId: key.bridgeId,
                          lastDeliveredSequence: 0,
                        ),
                      );
                  await _pump();
                  expect(server.heldPromptCount, 0);
                }
              }
              final state = authManager.state.byKeyValue(key.value)!;
              expect(state.pendingAuthentication, isTrue);
              expect(
                state.timeline.entries.whereType<AcpMessageEntry>(),
                isEmpty,
              );
              expect(state.timeline.queuedPrompts, hasLength(1));
              expect(state.status, AcpConnectionStatus.authenticationRequired);
              final method = state.authMethods.singleWhere(
                (method) => method.id == 'agent-login',
              );
              expect(
                await authManager.authenticateSession(key, method),
                isNull,
              );
              await _pump();
              expect(server.heldPromptCount, 1);
              server.completeNextPrompt();
              await followUp;
              expect(
                authManager.state.byKeyValue(key.value)!.pendingAuthentication,
                isFalse,
              );
              expect(
                server.methods.where((method) => method == 'session/prompt'),
                hasLength(2),
              );
            },
          );
        }

        test(
          'a detached reconnect carries the chosen terminal login back',
          () async {
            var serverCount = 0;
            final custom = _FakeConnector(
              serverFactory: (_, _) => _FakeAcpServer(
                authMethods: const [agentMethod, terminalMethod],
                // Signed in for the launch, signed out by the reattach.
                authenticated: serverCount++ == 0,
              ),
            );
            final authManager = buildManagerWith(custom);
            final started = await authManager.startNewSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.copilotCli,
              cwd: '/repo',
            );
            final key = (started as AcpSessionLaunchStarted).key;
            await authManager.detachSession(key);

            final result = await authManager.reconnectSession(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              cwd: '/repo',
              chooseAuthentication: (request) async =>
                  AcpAuthenticationInTerminal(
                    methodWithId(request, 'terminal-login'),
                  ),
            );

            final failed = result as AcpSessionLaunchFailed;
            expect(
              failed.error.kind,
              AcpSessionErrorKind.authenticationRequired,
            );
            expect(failed.terminalAuthentication?.method.id, 'terminal-login');
            expect(failed.terminalAuthentication?.argv.last, 'with space');
            expect(
              custom.servers[key.bridgeId]!.authenticatedMethodIds,
              isEmpty,
            );
          },
        );

        test('logout still works after a soft reattach', () async {
          final custom = authConnector(authenticated: true);
          final authManager = buildManagerWith(custom);
          final started = await authManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          await authManager.detachSession(key);
          final reconnected = await authManager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          expect(reconnected, isA<AcpSessionLaunchStarted>());
          expect(await authManager.logout(key), isNull);
        });
      });

      test(
        'soft reattach resumes from the last rendered bridge sequence',
        () async {
          final key = await startCopilot();
          final server = connector.servers[key.bridgeId]!;
          for (var index = 0; index < 128; index++) {
            server.pushUpdate(key.acpSessionId, {
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'detach-burst',
              'content': {'type': 'text', 'text': '$index '},
            });
          }
          connector.lastDeliveredSequences[key.bridgeId] = 128;
          await Future<void>.delayed(Duration.zero);

          await manager.detachSession(key);
          final result = await manager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );

          expect(result, isA<AcpSessionLaunchStarted>());
          expect(connector.connectionAcknowledgements[key.bridgeId], [0, 128]);
          final message = manager.state
              .byKeyValue(key.value)!
              .timeline
              .entries
              .whereType<AcpMessageEntry>()
              .singleWhere((entry) => entry.messageId == 'detach-burst');
          expect(
            message.content
                .whereType<AcpTextContent>()
                .map((block) => block.text)
                .join(),
            List.generate(128, (index) => '$index ').join(),
          );
          expect(
            connector.servers[key.bridgeId]!.methods,
            isNot(contains('initialize')),
          );
        },
      );

      test(
        'reconnects without resume/load by reusing the session id',
        () async {
          final plainConnector = _FakeConnector(
            serverFactory: (_, _) =>
                _FakeAcpServer(supportsResume: false, supportsLoad: false),
          );
          final plainManager = managerFor(plainConnector);
          final started = await plainManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          await plainManager.detachSession(key);
          final result = await plainManager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          expect(result, isA<AcpSessionLaunchStarted>());
          final server = plainConnector.servers[key.bridgeId]!;
          expect(server.methods, isNot(contains('session/resume')));
          expect(server.methods, isNot(contains('session/load')));
        },
      );
    });

    group('conversation across a lost connection', () {
      void say(
        _FakeAcpServer server,
        String sessionId,
        String id,
        String text,
      ) => server.pushUpdate(sessionId, {
        'sessionUpdate': 'agent_message_chunk',
        'messageId': id,
        'content': {'type': 'text', 'text': text},
      });

      Future<AcpSessionLaunchResult> reattach(AcpSessionKey key) =>
          manager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );

      Future<void> drop(AcpSessionKey key) =>
          manager.detachSession(key, reason: AcpDetachReason.connectionLost);

      void reportOverflow(AcpSessionKey key) => connector
          .errorsFor(key.bridgeId)
          .add(
            const MonkeyMuxAcpBridgeException(
              MonkeyMuxAcpBridgeErrorKind.replayOverflow,
              'overflow',
            ),
          );

      void transportIs(AcpSessionKey key, MonkeyMuxAcpTransportStatus status) =>
          connector
              .statesFor(key.bridgeId)
              .add(
                MonkeyMuxAcpTransportState(
                  status: status,
                  bridgeId: key.bridgeId,
                  lastDeliveredSequence: 0,
                ),
              );

      List<String> transcript(AcpSessionKey key) => [
        for (final entry
            in manager.state
                .byKeyValue(key.value)!
                .timeline
                .entries
                .whereType<AcpMessageEntry>())
          entry.content.whereType<AcpTextContent>().map((b) => b.text).join(),
      ];

      // Answers each connection in turn; the last one serves the rest.
      void serve(List<_FakeAcpServer> servers) {
        var next = 0;
        connector = _FakeConnector(
          serverFactory: (_, _) =>
              servers[next < servers.length ? next++ : servers.length - 1],
        );
        manager = buildManagerWith(connector);
      }

      test('keeps output still queued when the connection dropped', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        void push(int from, int to) {
          for (var index = from; index < to; index++) {
            say(server, key.acpSessionId, 'burst', '$index ');
          }
          connector.lastDeliveredSequences[key.bridgeId] = to;
        }

        // The first burst starts the pump, which yields partway. The second
        // arrives behind it, as output held back while iOS slept does.
        push(0, 200);
        await Future<void>.delayed(Duration.zero);
        push(200, 400);

        await drop(key);
        expect(await reattach(key), isA<AcpSessionLaunchStarted>());

        // The bridge sends nothing up to this again.
        expect(connector.connectionAcknowledgements[key.bridgeId], [0, 400]);
        expect(transcript(key), [
          List.generate(400, (index) => '$index ').join(),
        ]);
      });

      test('asks again for output read after it stopped listening', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        for (var index = 0; index < 1000; index++) {
          say(server, key.acpSessionId, 'burst', '$index ');
        }
        connector.lastDeliveredSequences[key.bridgeId] = 1000;
        final detaching = drop(key);
        for (
          var turn = 0;
          turn < 50 &&
              manager.state.byKeyValue(key.value)!.status !=
                  AcpConnectionStatus.detached;
          turn++
        ) {
          await Future<void>.delayed(Duration.zero);
        }
        // The queue still drains, and the transport goes on reading what it
        // had buffered.
        expect(server.closed, isFalse);
        connector.lastDeliveredSequences[key.bridgeId] = 1025;
        await detaching;

        expect(await reattach(key), isA<AcpSessionLaunchStarted>());
        expect(connector.connectionAcknowledgements[key.bridgeId], [0, 1000]);
      });

      test('loads the history the bridge no longer had', () async {
        serve([
          _FakeAcpServer(),
          _FakeAcpServer(replayTextOnLoad: 'the whole conversation'),
        ]);
        final key = await startCopilot();
        say(connector.servers[key.bridgeId]!, key.acpSessionId, 'a', 'early');
        connector.lastDeliveredSequences[key.bridgeId] = 1;
        await _pump();
        await drop(key);
        await reattach(key);
        final server = connector.servers[key.bridgeId]!;
        expect(server.loadRequests, isEmpty);

        reportOverflow(key);
        await _waitUntil(
          () => transcript(key).contains('the whole conversation'),
        );

        expect(server.loadRequests, [(key.acpSessionId, '/repo')]);
        expect(transcript(key), ['the whole conversation']);
        await _pump();
        final state = manager.state.byKeyValue(key.value)!;
        expect(state.warning, isNull);
        expect(state.status, AcpConnectionStatus.ready);
        expect(state.promptStatus, AcpPromptStatus.idle);
      });

      test('waits for a running turn before it loads that history', () async {
        serve([
          _FakeAcpServer(),
          _FakeAcpServer(replayTextOnLoad: 'the whole conversation'),
        ]);
        final key = await startCopilot();
        await drop(key);
        connector.bridgeStatusInFlightTurnCount = 1;
        await reattach(key);
        final server = connector.servers[key.bridgeId]!;
        reportOverflow(key);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(server.loadRequests, isEmpty);

        connector.bridgeStatusInFlightTurnCount = 0;
        await _waitUntil(
          () => transcript(key).contains('the whole conversation'),
        );
        expect(server.loadRequests, hasLength(1));
      });

      test('a gap found during a prompt waits for its turn to end', () async {
        serve([
          _FakeAcpServer(),
          _FakeAcpServer(replayTextOnLoad: 'the whole conversation')
            ..holdPrompts = true,
        ]);
        final key = await startCopilot();
        await drop(key);
        await reattach(key);
        final server = connector.servers[key.bridgeId]!;
        final sent = manager.prompt(key, const [AcpTextContent('go on')]);
        await _waitUntil(() => server.heldPromptCount == 1);
        reportOverflow(key);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(server.loadRequests, isEmpty);
        expect(
          manager.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.streaming,
        );

        server.completeNextPrompt();
        expect((await sent).stopReason, AcpStopReason.endTurn);
        await _waitUntil(
          () => transcript(key).contains('the whole conversation'),
        );
        expect(server.loadRequests, hasLength(1));
        await _waitUntil(
          () =>
              manager.state.byKeyValue(key.value)!.promptStatus ==
              AcpPromptStatus.idle,
        );
        final next = manager.prompt(key, const [AcpTextContent('more')]);
        await _waitUntil(() => server.heldPromptCount == 1);
        server.completeNextPrompt();
        expect((await next).stopReason, AcpStopReason.endTurn);
      });

      test('an agent that refuses the load keeps the session usable', () async {
        serve([
          _FakeAcpServer(),
          _FakeAcpServer(loadErrorMessage: 'no such session'),
        ]);
        final key = await startCopilot();
        say(connector.servers[key.bridgeId]!, key.acpSessionId, 'a', 'early');
        await _pump();
        await drop(key);
        await reattach(key);
        final server = connector.servers[key.bridgeId]!;
        reportOverflow(key);
        await _waitUntil(() => server.resumedIds.length > 1);
        await _pump();

        expect(server.loadRequests, hasLength(1));
        expect(transcript(key), ['early']);
        final state = manager.state.byKeyValue(key.value)!;
        expect(state.warning?.kind, AcpSessionErrorKind.replayOverflow);
        expect(state.status, AcpConnectionStatus.ready);
        expect(state.error, isNull);
      });

      test('a refused load is tried again after the next reconnect', () async {
        serve([
          _FakeAcpServer(),
          _FakeAcpServer(loadErrorMessage: 'busy'),
          _FakeAcpServer(replayTextOnLoad: 'the whole conversation'),
          _FakeAcpServer(),
        ]);
        final key = await startCopilot();
        say(connector.servers[key.bridgeId]!, key.acpSessionId, 'a', 'early');
        await _pump();
        await drop(key);
        await reattach(key);
        final refusing = connector.servers[key.bridgeId]!;
        reportOverflow(key);
        await _waitUntil(() => refusing.resumedIds.length > 1);
        await _pump();
        expect(transcript(key), ['early']);

        await drop(key);
        await reattach(key);
        expect(transcript(key), ['the whole conversation']);
        expect(refusing.loadRequests, hasLength(1));

        // With the conversation back, later reconnects do not load it.
        await drop(key);
        await reattach(key);
        expect(connector.servers[key.bridgeId]!.loadRequests, isEmpty);
        expect(transcript(key), ['the whole conversation']);
      });

      test('a load that fails is tried again only after a reattach', () async {
        serve([
          _FakeAcpServer(),
          _FakeAcpServer(loadErrorMessage: 'busy'),
          _FakeAcpServer(replayTextOnLoad: 'the whole conversation'),
        ]);
        final key = await startCopilot();
        say(connector.servers[key.bridgeId]!, key.acpSessionId, 'a', 'early');
        await _pump();
        await drop(key);
        await reattach(key);
        final failing = connector.servers[key.bridgeId]!;
        // This transport began with a baseline, so its history has to load.
        connector.skippedHistoricalReplay = true;
        reportOverflow(key);
        await _waitUntil(() => failing.loadRequests.isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(failing.loadRequests, hasLength(1));
        expect(transcript(key), ['early']);
        expect(
          manager.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );

        connector.skippedHistoricalReplay = false;
        await drop(key);
        await reattach(key);
        expect(transcript(key), ['the whole conversation']);
      });

      test(
        'a refused reload does not fail a chat that has its history',
        () async {
          isPro = true;
          final server = _FakeAcpServer(replayTextOnLoad: 'the conversation');
          serve([server]);
          // The transport says so for as long as it lives.
          connector.skippedHistoricalReplay = true;
          final key = await startCopilot();
          // The fork keeps the connection, so both reattach to it.
          expect(
            await manager.forkSession(key),
            isA<AcpSessionLaunchStarted>(),
          );
          await manager.detachSession(key);
          connector.lastDeliveredSequences[key.bridgeId] = 5;
          expect(await reattach(key), isA<AcpSessionLaunchStarted>());
          expect(transcript(key), ['the conversation']);

          server.loadErrorMessage = 'busy';
          await manager.detachSession(key);
          connector.lastDeliveredSequences[key.bridgeId] = 9;
          final loads = server.loadRequests.length;
          expect(await reattach(key), isA<AcpSessionLaunchStarted>());
          expect(server.loadRequests, hasLength(loads + 1));
          expect(transcript(key), ['the conversation']);
          expect(
            manager.state.byKeyValue(key.value)!.status,
            AcpConnectionStatus.ready,
          );
        },
      );

      test('queued prompts wait for the history to load', () async {
        serve([
          _FakeAcpServer(),
          _FakeAcpServer(replayTextOnLoad: 'the whole conversation')
            ..holdPrompts = true,
        ]);
        final key = await startCopilot();
        await drop(key);
        await reattach(key);
        final server = connector.servers[key.bridgeId]!;
        final first = manager.prompt(key, const [AcpTextContent('one')]);
        final second = manager.prompt(key, const [AcpTextContent('two')]);
        await _waitUntil(() => server.heldPromptCount == 1);
        reportOverflow(key);
        await _pump();
        server.completeNextPrompt();
        await first;
        await _waitUntil(() => server.heldPromptCount == 1);
        server.completeNextPrompt();
        expect((await second).stopReason, AcpStopReason.endTurn);

        expect(
          server.methods.where(
            (method) => method == 'session/prompt' || method == 'session/load',
          ),
          ['session/prompt', 'session/load', 'session/prompt'],
        );
        expect(transcript(key), ['the whole conversation', 'two']);
      });

      test('a load left behind by a detach changes nothing', () async {
        isPro = true;
        final server = _FakeAcpServer();
        serve([server]);
        final key = await startCopilot();
        expect(await manager.forkSession(key), isA<AcpSessionLaunchStarted>());
        say(server, key.acpSessionId, 'a', 'early');
        await _pump();
        int loads() => server.loadRequests
            .where((request) => request.$1 == key.acpSessionId)
            .length;

        final gate = Completer<void>();
        server
          ..replayTextOnLoad = 'stale'
          ..loadResponseGate = gate.future;
        reportOverflow(key);
        await _waitUntil(() => loads() == 1);
        // The fork keeps the connection, and with it the load.
        await manager.detachSession(key);
        expect(transcript(key), ['early']);

        server
          ..replayTextOnLoad = 'the whole conversation'
          ..loadResponseGate = null;
        final reattaching = reattach(key);
        await _pump();
        gate.complete();
        expect(await reattaching, isA<AcpSessionLaunchStarted>());
        await _waitUntil(
          () => transcript(key).contains('the whole conversation'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));

        expect(transcript(key), ['the whole conversation']);
        expect(loads(), 2);
      });

      test('a load left behind brings no subagent back', () async {
        isPro = true;
        final server = _FakeAcpServer();
        serve([server]);
        final key = await startCopilot();
        expect(await manager.forkSession(key), isA<AcpSessionLaunchStarted>());
        const launch = {
          'sessionUpdate': 'subagent_update',
          'sessionId': 'gone',
          'state': {'state': 'running'},
        };
        say(server, key.acpSessionId, 'a', 'early');
        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'cursor_update',
            'cursorId': 'c1',
            'anchor': {
              'type': 'agent_message',
              'messageId': 'a',
              'position': 'after',
            },
            'capabilities': {'rewind': <String, Object?>{}},
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'b',
            'content': {'type': 'text', 'text': 'removed'},
          })
          ..pushUpdate(key.acpSessionId, launch)
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'session_rewound',
            'cursorId': 'c1',
          });
        await _pump();
        expect(transcript(key), ['early']);

        final gate = Completer<void>();
        server.loadResponseGate = gate.future;
        reportOverflow(key);
        await _waitUntil(() => server.loadRequests.isNotEmpty);
        server.pushUpdate(key.acpSessionId, launch);
        await _pump();
        // The fork keeps the connection, and with it the load.
        await manager.detachSession(key);

        server
          ..loadResponseGate = null
          ..loadErrorMessage = 'no such session';
        final reattaching = reattach(key);
        await _pump();
        say(server, 'gone', 'g', 'stray');
        await _pump();
        gate.complete();
        expect(await reattaching, isA<AcpSessionLaunchStarted>());
        await _pump();
        expect(transcript(key), ['early']);
        expect(manager.state.byKeyValue(key.value)!.childStates, isEmpty);
      });

      group('a load left behind that has no answer', () {
        late _FakeAcpServer server;
        late AcpSessionKey key;
        late Completer<void> gate;

        int count(String method) =>
            server.methods.where((sent) => sent == method).length;

        setUp(() async {
          isPro = true;
          server = _FakeAcpServer();
          serve([server]);
          manager = buildManagerWith(
            connector,
            abandonedLoadQuietLimit: const Duration(milliseconds: 60),
          );
          key = await startCopilot();
          // The fork keeps the connection, and with it the load.
          expect(
            await manager.forkSession(key),
            isA<AcpSessionLaunchStarted>(),
          );
          say(server, key.acpSessionId, 'a', 'early');
          await _pump();
          gate = Completer<void>();
          server
            ..replayTextOnLoad = 'stale'
            ..loadAnswerGate = gate.future;
          reportOverflow(key);
          await _waitUntil(() => count('session/load') > 0);
          await manager.detachSession(key);
          server
            ..replayTextOnLoad = 'the whole conversation'
            ..loadAnswerGate = null;
        });

        tearDown(() {
          if (!gate.isCompleted) gate.complete();
        });

        test('is cancelled so that a reattach goes on', () async {
          expect(await reattach(key), isA<AcpSessionLaunchStarted>());
          expect(count(r'$/cancel_request'), 1);
          expect(transcript(key), ['the whole conversation']);

          // Its late answer changes nothing.
          gate.complete();
          await _pump();
          expect(transcript(key), ['the whole conversation']);
          expect(
            manager.state.byKeyValue(key.value)!.status,
            AcpConnectionStatus.ready,
          );
        });

        test('does not keep a reattach waiting for its turn to end', () async {
          // The bridge counts a load as a turn until the agent answers it,
          // which it does once the load is cancelled.
          connector.bridgeStatusInFlightTurnCount = 1;
          server.onCancelRequest = () {
            connector.bridgeStatusInFlightTurnCount = 0;
            gate.complete();
          };
          expect(await reattach(key), isA<AcpSessionLaunchStarted>());
          await _waitUntil(
            () =>
                transcript(key).contains('the whole conversation') &&
                manager.state.byKeyValue(key.value)!.promptStatus ==
                    AcpPromptStatus.idle,
          );

          expect(count(r'$/cancel_request'), 1);
          expect(transcript(key), ['the whole conversation']);
          expect(
            manager.state.byKeyValue(key.value)!.promptStatus,
            AcpPromptStatus.idle,
          );
        });

        test('is waited for while the bridge still sends output', () async {
          var sequence = 0;
          final output = Timer.periodic(
            const Duration(milliseconds: 5),
            (_) => connector.lastDeliveredSequences[key.bridgeId] = ++sequence,
          );
          addTearDown(output.cancel);
          final reattaching = reattach(key);
          await Future<void>.delayed(const Duration(milliseconds: 100));
          gate.complete();
          expect(await reattaching, isA<AcpSessionLaunchStarted>());
          expect(count(r'$/cancel_request'), 0);
          expect(transcript(key), ['the whole conversation']);
        });
      });

      test('a refused load is tried again when the connection is '
          'replaced', () async {
        final server = _FakeAcpServer(loadErrorMessage: 'busy');
        serve([_FakeAcpServer(), server]);
        final key = await startCopilot();
        say(connector.servers[key.bridgeId]!, key.acpSessionId, 'a', 'early');
        await _pump();
        await drop(key);
        await reattach(key);
        transportIs(key, MonkeyMuxAcpTransportStatus.connected);
        reportOverflow(key);
        await _waitUntil(() => server.resumedIds.length > 1);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(server.loadRequests, hasLength(1));

        server
          ..loadErrorMessage = null
          ..replayTextOnLoad = 'the whole conversation';
        transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
        transportIs(key, MonkeyMuxAcpTransportStatus.connected);
        await _waitUntil(
          () => transcript(key).contains('the whole conversation'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(server.loadRequests, hasLength(2));
        expect(transcript(key), ['the whole conversation']);
      });

      for (final replaced in [true, false]) {
        test(
          replaced
              ? 'a load whose replay lost output is done again'
              : 'a load covers output lost before it asked for the history',
          () async {
            final answer = Completer<void>();
            final server = _FakeAcpServer(replayTextOnLoad: 'the end')
              ..loadAnswerGate = answer.future;
            serve([_FakeAcpServer(), server]);
            final key = await startCopilot();
            await drop(key);
            await reattach(key);
            transportIs(key, MonkeyMuxAcpTransportStatus.connected);
            reportOverflow(key);
            await _waitUntil(() => server.loadRequests.isNotEmpty);

            if (replaced) {
              transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
              transportIs(key, MonkeyMuxAcpTransportStatus.connected);
            }
            reportOverflow(key);
            await _pump();
            server
              ..replayTextOnLoad = 'the whole conversation'
              ..loadAnswerGate = null;
            answer.complete();
            final loaded = replaced ? 'the whole conversation' : 'the end';
            await _waitUntil(
              () =>
                  transcript(key).contains(loaded) &&
                  manager.state.byKeyValue(key.value)!.promptStatus ==
                      AcpPromptStatus.idle,
            );
            await Future<void>.delayed(const Duration(milliseconds: 60));

            expect(server.loadRequests, hasLength(replaced ? 2 : 1));
            expect(transcript(key), [loaded]);
            final state = manager.state.byKeyValue(key.value)!;
            expect(state.warning, isNull);
            expect(state.promptStatus, AcpPromptStatus.idle);
          },
        );
      }

      test('loads that lose their replay every time come to an end', () async {
        final server = _FakeAcpServer(replayTextOnLoad: 'the end');
        serve([
          _FakeAcpServer(),
          server,
          _FakeAcpServer(replayTextOnLoad: 'the whole conversation'),
        ]);
        final key = await startCopilot();
        await drop(key);
        await reattach(key);
        transportIs(key, MonkeyMuxAcpTransportStatus.connected);

        // The replay outruns the connection: each load loses it, and the
        // bridge no longer has what was sent meanwhile.
        var answer = Completer<void>();
        server.loadAnswerGate = answer.future;
        reportOverflow(key);
        for (var load = 1; load <= 5; load++) {
          await _waitUntil(
            () => server.loadRequests.length >= load,
            timeout: const Duration(milliseconds: 500),
          );
          if (server.loadRequests.length < load) break;
          transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
          transportIs(key, MonkeyMuxAcpTransportStatus.connected);
          reportOverflow(key);
          await _pump();
          final ended = answer;
          answer = Completer<void>();
          server.loadAnswerGate = answer.future;
          ended.complete();
        }
        await _pump();

        expect(server.loadRequests, hasLength(2));
        AcpSessionState state() => manager.state.byKeyValue(key.value)!;
        await _waitUntil(() => state().promptStatus == AcpPromptStatus.idle);
        expect(state().status, AcpConnectionStatus.ready);
        expect(state().warning?.kind, AcpSessionErrorKind.replayOverflow);

        // The chat stays usable, and a later reconnect does not start over.
        transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
        transportIs(key, MonkeyMuxAcpTransportStatus.connected);
        await manager.prompt(key, const [AcpTextContent('go on')]);
        expect(server.loadRequests, hasLength(2));

        // Reopening the chat tries again.
        await drop(key);
        await reattach(key);
        await _waitUntil(
          () => transcript(key).contains('the whole conversation'),
        );
        expect(state().warning, isNull);
      });

      test('an agent that cannot load history is left alone', () async {
        serve([
          _FakeAcpServer(supportsLoad: false),
          _FakeAcpServer(supportsLoad: false),
        ]);
        final key = await startCopilot();
        await drop(key);
        await reattach(key);
        final server = connector.servers[key.bridgeId]!;
        final resumes = server.resumedIds.length;
        reportOverflow(key);
        await manager.prompt(key, const [AcpTextContent('go on')]);
        await Future<void>.delayed(const Duration(milliseconds: 60));

        expect(server.loadRequests, isEmpty);
        expect(server.resumedIds, hasLength(resumes));
        final state = manager.state.byKeyValue(key.value)!;
        expect(state.warning?.kind, AcpSessionErrorKind.replayOverflow);
        expect(state.promptStatus, AcpPromptStatus.idle);
      });

      test('loads again when the connection dropped during a load', () async {
        final gate = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        serve([
          _FakeAcpServer(),
          _FakeAcpServer(
            replayTextOnLoad: 'cut short',
            loadResponseGate: gate.future,
          ),
          _FakeAcpServer(replayTextOnLoad: 'the whole conversation'),
        ]);
        final key = await startCopilot();
        say(connector.servers[key.bridgeId]!, key.acpSessionId, 'a', 'early');
        await _pump();
        await drop(key);
        await reattach(key);
        final interrupted = connector.servers[key.bridgeId]!;
        reportOverflow(key);
        await _waitUntil(() => interrupted.loadRequests.isNotEmpty);
        connector.lastDeliveredSequences[key.bridgeId] = 7;
        await drop(key);
        await _waitUntil(() => interrupted.closed);
        await _pump();
        expect(transcript(key), ['early']);

        await reattach(key);
        final server = connector.servers[key.bridgeId]!;
        expect(server, isNot(same(interrupted)));
        expect(server.loadRequests, hasLength(1));
        expect(transcript(key), ['the whole conversation']);
      });

      test('loads what a shared connection delivered meanwhile', () async {
        isPro = true;
        serve([_FakeAcpServer(replayTextOnLoad: 'the whole conversation')]);
        final key = await startCopilot();
        final fork = await manager.forkSession(key);
        expect(fork, isA<AcpSessionLaunchStarted>());
        final server = connector.servers[key.bridgeId]!;
        connector.lastDeliveredSequences[key.bridgeId] = 5;
        await manager.detachSession(key);
        // The fork keeps the connection, so this is not sent again.
        say(server, key.acpSessionId, 'missed', 'missed');
        connector.lastDeliveredSequences[key.bridgeId] = 6;
        final loads = server.loadRequests.length;

        await reattach(key);
        expect(connector.connectionAcknowledgements[key.bridgeId], [0]);
        expect(server.loadRequests, hasLength(loads + 1));
        expect(transcript(key), ['the whole conversation']);
      });

      test('a reattach that missed nothing does not load', () async {
        final key = await startCopilot();
        say(connector.servers[key.bridgeId]!, key.acpSessionId, 'a', 'early');
        connector.lastDeliveredSequences[key.bridgeId] = 1;
        await _pump();
        await drop(key);
        await reattach(key);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(connector.servers[key.bridgeId]!.loadRequests, isEmpty);
        expect(transcript(key), ['early']);
      });
    });

    group('attachment lease', () {
      test(
        'window close releases local sessions without a duplicate stop',
        () async {
          final key = await startCopilot();

          await manager.releaseSessionsForClosingMuxWindow(
            hostId: key.hostId,
            bridgeId: key.bridgeId,
          );

          expect(manager.state.byKeyValue(key.value), isNull);
          expect(connector.stoppedBridges, isEmpty);
        },
      );

      test('detach is idempotent and never double-releases', () async {
        final key = await startCopilot();
        await manager.detachSession(key);
        // A second detach must be a no-op and must not stop the bridge.
        await manager.detachSession(key);
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.detached,
        );
        expect(connector.stoppedBridges, isEmpty);
      });

      test('tells the bridge which chats this device has open', () async {
        isPro = true;
        final key = await startCopilot();
        final declared = connector.openSessions[key.bridgeId]!;
        expect(declared.last, {key.acpSessionId});

        final fork = await manager.forkSession(key);
        final forkKey = (fork as AcpSessionLaunchStarted).key;
        expect(declared.last, {key.acpSessionId, forkKey.acpSessionId});

        // The fork keeps the connection, so the bridge hears that the
        // original closed.
        await manager.detachSession(key);
        expect(declared.last, {forkKey.acpSessionId});

        // Closing the last chat closes the connection, which says enough.
        final told = declared.length;
        await manager.detachSession(forkKey);
        expect(declared, hasLength(told));
      });

      test('Continue lease tracks one live chat on a shared transport', () async {
        isPro = true;
        final parent = await startCopilot();
        final fork =
            (await manager.forkSession(parent) as AcpSessionLaunchStarted).key;
        connector.isTransportConnectedByBridge[parent.bridgeId] = true;
        final lease = manager.liveSessionLease(parent);
        expect(lease, isNotNull);
        expect(manager.liveSessionLease(fork), isNot(same(lease)));
        await manager.selectSession(fork);
        expect(manager.liveSessionLease(parent), same(lease));

        // A transport can go away before the manager publishes a failed state.
        connector.isTransportConnectedByBridge[parent.bridgeId] = false;
        expect(manager.state.byKeyValue(parent.value)?.isLive, isTrue);
        expect(manager.liveSessionLease(parent), isNull);
        connector.isTransportConnectedByBridge[parent.bridgeId] = true;
        await manager.detachSession(parent);
        expect(manager.liveSessionLease(parent), isNull);
        expect(manager.liveSessionLease(fork), isNotNull);
      });

      test(
        'detaching the original never stops a bridge still used by a fork',
        () async {
          isPro = true;
          final key = await startCopilot();
          final fork = await manager.forkSession(key);
          final forkKey = (fork as AcpSessionLaunchStarted).key;
          expect(forkKey.bridgeId, key.bridgeId);

          // Detach the original twice, then explicitly stop it.
          final stops = <AcpSessionKey>[];
          addTearDown(manager.sessionStops.listen(stops.add).cancel);
          await manager.detachSession(key);
          await manager.detachSession(key);
          expect(stops, isEmpty);
          await manager.stopSession(key);
          expect(stops, [key]);

          // The shared bridge must not be stopped while the fork still uses it.
          expect(connector.stoppedBridges, isEmpty);
          expect(manager.state.byKeyValue(forkKey.value)!.isLive, isTrue);

          // Stopping the fork (the last user) finally stops the bridge once.
          await manager.stopSession(forkKey);
          expect(connector.stoppedBridges, [key.bridgeId]);
        },
      );
    });

    group('reconnect hardening', () {
      test(
        'repeated reconnect failures return typed errors and then recover',
        () async {
          var rejectReconnectResume = false;
          final flakyConnector = _FakeConnector(
            serverFactory: (_, _) =>
                _FakeAcpServer(rejectResume: rejectReconnectResume),
          );
          final flakyManager = buildManagerWith(flakyConnector);
          final started = await flakyManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          rejectReconnectResume = true;

          Future<AcpSessionLaunchResult> reconnect() async {
            await flakyManager.detachSession(key);
            return flakyManager.reconnectSession(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              cwd: '/repo',
            );
          }

          final first = await reconnect();
          expect(first, isA<AcpSessionLaunchFailed>());
          expect(
            (first as AcpSessionLaunchFailed).error.kind,
            AcpSessionErrorKind.protocol,
          );
          expect(
            flakyManager.state.byKeyValue(key.value)!.status,
            AcpConnectionStatus.failed,
          );

          final second = await reconnect();
          expect(second, isA<AcpSessionLaunchFailed>());

          // Leases stayed balanced across repeated failures: once the agent
          // recovers, a fresh reconnect succeeds and the session is live again.
          rejectReconnectResume = false;
          final third = await reconnect();
          expect(third, isA<AcpSessionLaunchStarted>());
          final state = flakyManager.state.byKeyValue(key.value)!;
          expect(state.status, AcpConnectionStatus.ready);
          expect(state.isLive, isTrue);
        },
      );
    });

    group('history replay on load', () {
      for (final recoverTransport in [false, true]) {
        test(
          'app-restart load dispatches provisional input (SSH recovery: $recoverTransport)',
          () async {
            final loadGate = Completer<void>();
            final custom = _FakeConnector(
              serverFactory: (_, _) => _FakeAcpServer(
                supportsResume: false,
                loadResponseGate: loadGate.future,
                replayTextOnLoad: 'Old reply',
              )..holdPrompts = true,
            );
            custom.availableBridges.add('live-pi');
            final restored = buildManagerWith(custom);
            final reconnect = restored.reconnectSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.pi,
              bridgeId: 'live-pi',
              acpSessionId: 'restored-session',
              cwd: '/repo',
            );
            await _pump();
            final provisional = restored.state.sessions.single;
            final prompt = restored.prompt(provisional.key, const [
              AcpTextContent('While opening'),
            ]);
            final server = custom.servers['live-pi']!;
            expect(server.methods, contains('session/load'));
            expect(server.heldPromptCount, 0);
            if (recoverTransport) {
              for (final status in [
                MonkeyMuxAcpTransportStatus.reconnecting,
                MonkeyMuxAcpTransportStatus.connected,
              ]) {
                custom
                    .statesFor('live-pi')
                    .add(
                      MonkeyMuxAcpTransportState(
                        status: status,
                        bridgeId: 'live-pi',
                        lastDeliveredSequence: 0,
                      ),
                    );
                await _pump();
              }
              expect(server.heldPromptCount, 0);
            }
            loadGate.complete();
            expect(await reconnect, isA<AcpSessionLaunchStarted>());
            await _pump();
            expect(server.heldPromptCount, 1);
            server.completeNextPrompt();
            await prompt;
            expect(
              server.methods.where((method) => method == 'session/prompt'),
              hasLength(1),
            );
            expect(
              restored.state.sessions.single.timeline.entries
                  .whereType<AcpMessageEntry>()
                  .map(
                    (entry) => entry.content
                        .whereType<AcpTextContent>()
                        .map((c) => c.text)
                        .join(),
                  ),
              ['Old reply', 'While opening'],
            );
          },
        );
      }

      for (final replay in ['absent', 'status', 'content', 'empty']) {
        test(
          'reload preserves pending permission details with $replay replay',
          () async {
            final custom = _FakeConnector(
              serverFactory: (_, _) => _FakeAcpServer(
                supportsResume: false,
                replayUpdatesOnLoad: [
                  if (replay != 'absent')
                    {
                      'sessionUpdate': 'tool_call_update',
                      'toolCallId': 'edit-1',
                      'status': 'in_progress',
                      if (replay == 'content')
                        'content': [
                          {
                            'type': 'diff',
                            'path': '/repo/main.dart',
                            'newText': 'newer',
                          },
                        ],
                      if (replay == 'empty') 'content': <Object?>[],
                    },
                ],
              ),
            );
            final restored = buildManagerWith(custom);
            final started = await restored.startNewSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.pi,
              cwd: '/repo',
            );
            final key = (started as AcpSessionLaunchStarted).key;
            custom.servers[key.bridgeId]!.pushServerRequest(
              'session/request_permission',
              {
                'sessionId': key.acpSessionId,
                'toolCall': {
                  'toolCallId': 'edit-1',
                  'title': 'Edit file',
                  'status': 'pending',
                  'content': [
                    {
                      'type': 'diff',
                      'path': '/repo/main.dart',
                      'newText': 'original',
                    },
                  ],
                  'locations': [
                    {'path': '/repo/main.dart', 'line': 3},
                  ],
                },
                'options': [
                  {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
                ],
              },
            );
            await _pump();
            await restored.detachSession(key);
            expect(
              await restored.reconnectSession(
                hostId: key.hostId,
                providerId: key.providerId,
                bridgeId: key.bridgeId,
                acpSessionId: key.acpSessionId,
                cwd: '/repo',
              ),
              isA<AcpSessionLaunchStarted>(),
            );
            expect(
              restored.state.byKeyValue(key.value)!.pendingPermissions,
              hasLength(1),
            );
            // Another registry update must not reapply old permission details over
            // the newer status or duplicate a restored diff.
            custom.servers[key.bridgeId]!.requestPermission(
              key.acpSessionId,
              'other-tool',
            );
            await _pump();
            final tool = restored.state
                .byKeyValue(key.value)!
                .timeline
                .entries
                .whereType<AcpToolCallEntry>()
                .singleWhere((entry) => entry.toolCallId == 'edit-1');
            expect(
              tool.status,
              replay == 'absent'
                  ? AcpToolStatus.pending
                  : AcpToolStatus.inProgress,
            );
            expect(tool.locations.single.line, 3);
            expect(
              tool.content.whereType<AcpToolDiff>().map((diff) => diff.newText),
              [
                if (replay == 'content')
                  'newer'
                else if (replay != 'empty')
                  'original',
              ],
            );
          },
        );
      }

      test(
        'cached initialization waits for delayed bridge replay before loading',
        () async {
          final handshake = Completer<void>();
          final replayConnector = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(
              supportsResume: false,
              replayUpdatesOnLoad: const [
                {
                  'sessionUpdate': 'user_message_chunk',
                  'content': {'type': 'text', 'text': 'Old prompt'},
                },
                {
                  'sessionUpdate': 'agent_message_chunk',
                  'content': {
                    'type': 'text',
                    'text': 'Completed while detached',
                  },
                },
              ],
            ),
          );
          final replayManager = buildManagerWith(replayConnector);
          final started = await replayManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.pi,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          await replayManager.detachSession(key);
          replayConnector.waitForReplay = (server) async {
            await handshake.future;
            for (final update in server.replayUpdatesOnLoad) {
              server.pushUpdate(key.acpSessionId, update);
            }
          };
          final reconnect = replayManager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          await _pump();
          final server = replayConnector.servers[key.bridgeId]!;
          expect(server.methods, isNot(contains('initialize')));
          expect(server.methods, isNot(contains('session/load')));
          handshake.complete();
          expect(await reconnect, isA<AcpSessionLaunchStarted>());
          expect(server.methods, contains('session/load'));
          expect(
            replayManager.state
                .byKeyValue(key.value)!
                .timeline
                .entries
                .whereType<AcpMessageEntry>()
                .map(
                  (entry) => entry.content
                      .whereType<AcpTextContent>()
                      .map((content) => content.text)
                      .join(),
                ),
            ['Old prompt', 'Completed while detached'],
          );
        },
      );

      test(
        'idle reconnect holds mid-load prompts until history is replaced',
        () async {
          final loadGate = Completer<void>();
          final replayConnector = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(
              supportsResume: false,
              replayTextOnLoad: 'Old reply',
              loadResponseGate: loadGate.future,
            )..holdPrompts = true,
          );
          final replayManager = buildManagerWith(replayConnector);
          final started = await replayManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.pi,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          await replayManager.detachSession(key);
          final reconnect = replayManager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          await _pump();
          final server = replayConnector.servers[key.bridgeId]!;
          expect(server.methods, contains('session/load'));
          final prompt = replayManager.prompt(key, const [
            AcpTextContent('Mid-load prompt'),
          ]);
          await _pump();
          expect(server.methods, isNot(contains('session/prompt')));
          loadGate.complete();
          expect(await reconnect, isA<AcpSessionLaunchStarted>());
          await _pump();
          expect(server.heldPromptCount, 1);
          server.completeNextPrompt();
          await prompt;
          expect(
            replayManager.state
                .byKeyValue(key.value)!
                .timeline
                .entries
                .whereType<AcpMessageEntry>()
                .map(
                  (entry) => entry.content
                      .whereType<AcpTextContent>()
                      .map((content) => content.text)
                      .join(),
                ),
            ['Old reply', 'Mid-load prompt'],
          );
        },
      );

      test('detached prompt survives reload and its echo', () async {
        final replayConnector = _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(
            supportsResume: false,
            replayTextOnLoad: 'Previous reply',
          )..holdPrompts = true,
        );
        final replayManager = buildManagerWith(replayConnector);
        final started = await replayManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.pi,
          cwd: '/repo',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        await replayManager.detachSession(key);
        final prompt = replayManager.prompt(key, const [
          AcpTextContent('Sent while detached'),
        ]);
        final pending = replayManager.state
            .byKeyValue(key.value)!
            .timeline
            .queuedPrompts
            .single;
        expect(pending.queued, isTrue);
        expect(
          replayConnector.servers[key.bridgeId]!.methods,
          isNot(contains('session/prompt')),
        );

        final result = await replayManager.reconnectSession(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        expect(result, isA<AcpSessionLaunchStarted>());
        await _pump();
        final server = replayConnector.servers[key.bridgeId]!;
        expect(server.heldPromptCount, 1);
        final dispatched = replayManager.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpMessageEntry>()
            .where((entry) => entry.role == AcpMessageRole.user);
        expect(dispatched, hasLength(1));
        expect(dispatched.single.messageId, pending.messageId);
        expect(dispatched.single.queued, isFalse);

        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'user_message_chunk',
            'content': {'type': 'text', 'text': 'Sent while detached'},
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'New reply'},
          })
          ..completeNextPrompt();
        await prompt;
        await _pump();
        expect(
          replayManager.state
              .byKeyValue(key.value)!
              .timeline
              .entries
              .whereType<AcpMessageEntry>()
              .map(
                (entry) => entry.content
                    .whereType<AcpTextContent>()
                    .map((content) => content.text)
                    .join(),
              ),
          ['Previous reply', 'Sent while detached', 'New reply'],
        );
      });

      for (final activeTurn in [false, true]) {
        test(
          activeTurn
              ? 'Pi turn completion replaces bridge history and keeps queued input'
              : 'Pi app restart replaces bridge history with loaded history',
          () async {
            const sessionId = 'restored-pi-session';
            final loadGate = Completer<void>();
            final history = <Map<String, Object?>>[
              for (final (role, text) in [
                ('user', 'old prompt'),
                ('agent', 'latest reply'),
              ])
                {
                  'sessionUpdate': '${role}_message_chunk',
                  'content': {'type': 'text', 'text': text},
                },
            ];
            final replayConnector = _FakeConnector(
              serverFactory: (_, _) => _FakeAcpServer(
                supportsResume: false,
                replayUpdatesOnLoad: history,
                loadResponseGate: activeTurn ? loadGate.future : null,
                onInitialize: (server) {
                  for (final update in history) {
                    server.pushUpdate(sessionId, update);
                  }
                },
              )..holdPrompts = true,
            )..bridgeStatusInFlightTurnCount = activeTurn ? 1 : 0;
            replayConnector.availableBridges.add('live-pi');
            final replayManager = buildManagerWith(replayConnector);
            final result = await replayManager.reconnectSession(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.pi,
              bridgeId: 'live-pi',
              acpSessionId: sessionId,
              cwd: '/repo',
            );
            final key = (result as AcpSessionLaunchStarted).key;
            final server = replayConnector.servers[key.bridgeId]!;
            if (activeTurn) {
              expect(server.methods, isNot(contains('session/load')));
              final prompt = replayManager.prompt(key, const [
                AcpTextContent('queued follow-up'),
              ]);
              expect(server.heldPromptCount, 0);
              replayConnector.bridgeStatusInFlightTurnCount = 0;
              await _waitUntil(() => server.methods.contains('session/load'));
              expect(server.methods, contains('session/load'));
              final duringLoad = replayManager.prompt(key, const [
                AcpTextContent('queued during reload'),
              ]);
              loadGate.complete();
              await _waitUntil(() => server.heldPromptCount > 0);
              expect(server.heldPromptCount, 1);
              server.completeNextPrompt();
              await prompt;
              await _pump();
              expect(server.heldPromptCount, 1);
              server.completeNextPrompt();
              await duringLoad;
            }
            expect(server.methods, contains('session/load'));
            final messages = replayManager.state
                .byKeyValue(key.value)!
                .timeline
                .entries
                .whereType<AcpMessageEntry>();
            expect(
              messages.map(
                (entry) => entry.content
                    .whereType<AcpTextContent>()
                    .map((c) => c.text)
                    .join(),
              ),
              [
                'old prompt',
                'latest reply',
                if (activeTurn) ...['queued follow-up', 'queued during reload'],
              ],
            );
            expect(messages.every((entry) => !entry.queued), isTrue);
            final localIds = messages
                .where((entry) => entry.isLocalPrompt)
                .map((entry) => entry.messageId)
                .toList();
            expect(localIds.toSet(), hasLength(localIds.length));
          },
        );
      }

      for (final failLoad in [false, true]) {
        test(failLoad ? 'failed Pi reload preserves the original transcript' : 'repeated Pi reloads replace history without repeating old turns', () async {
          final history = <Map<String, Object?>>[
            for (final (role, text) in [
              ('user', 'original prompt'),
              ('agent', 'first reply'),
              ('user', 'earlier follow-up'),
              ('agent', 'latest reply'),
            ])
              {
                'sessionUpdate': '${role}_message_chunk',
                'content': {'type': 'text', 'text': text},
              },
          ];
          final replayConnector = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(
              supportsResume: false,
              replayUpdatesOnLoad: failLoad
                  ? history.take(2).toList()
                  : history,
              loadErrorMessage: failLoad ? 'History unavailable' : null,
            ),
          );
          final replayManager = buildManagerWith(replayConnector);
          final started = await replayManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.pi,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          for (final update in history) {
            replayConnector.servers[key.bridgeId]!.pushUpdate(
              key.acpSessionId,
              update,
            );
          }
          await _pump();
          var previous = replayManager.state.byKeyValue(key.value)!.timeline;

          for (var attempt = 0; attempt < 2; attempt++) {
            await replayManager.detachSession(key);
            final observed = <List<String>>[];
            final subscription = replayManager.states.listen((state) {
              final session = state.byKeyValue(key.value);
              if (session == null) return;
              observed.add([
                for (final entry
                    in session.timeline.entries.whereType<AcpMessageEntry>())
                  entry.content
                      .whereType<AcpTextContent>()
                      .map((c) => c.text)
                      .join(),
              ]);
            });
            final result = await replayManager.reconnectSession(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              cwd: '/repo',
            );
            await _pump();
            await subscription.cancel();
            expect(
              result,
              failLoad
                  ? isA<AcpSessionLaunchFailed>()
                  : isA<AcpSessionLaunchStarted>(),
            );
            final timeline = replayManager.state
                .byKeyValue(key.value)!
                .timeline;
            expect(
              timeline.entries.map((entry) => entry.order),
              previous.entries.map((entry) => entry.order),
            );
            if (failLoad) expect(timeline.entries, previous.entries);
            expect(identical(timeline.source, previous.source), failLoad);
            expect(observed, isNotEmpty);
            for (final messages in observed) {
              expect(messages, [
                'original prompt',
                'first reply',
                'earlier follow-up',
                'latest reply',
              ]);
            }
            previous = timeline;
          }
        });
      }

      test(
        'keeps replay chunks separate across metadata and tool boundaries',
        () async {
          Map<String, Object?> textUpdate(
            String text, {
            Map<String, Object?> updateFields = const {},
            Map<String, Object?> contentFields = const {},
          }) => <String, Object?>{
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'boundary-message',
            ...updateFields,
            'content': <String, Object?>{
              'type': 'text',
              'text': text,
              ...contentFields,
            },
          };
          final replayConnector = _FakeConnector(
            serverFactory: (_, _) => _FakeAcpServer(
              supportsResume: false,
              replayUpdatesOnLoad: <Map<String, Object?>>[
                textUpdate('a'),
                textUpdate(
                  'b',
                  updateFields: {
                    '_meta': {'variant': 'update'},
                  },
                ),
                textUpdate('c', updateFields: {'x-update': true}),
                textUpdate(
                  'd',
                  contentFields: {
                    '_meta': {'variant': 'content'},
                  },
                ),
                textUpdate('e', contentFields: {'x-content': true}),
                textUpdate(
                  'f',
                  contentFields: {
                    'annotations': {
                      'audience': ['assistant'],
                    },
                  },
                ),
                const <String, Object?>{
                  'sessionUpdate': 'tool_call',
                  'toolCallId': 'boundary-tool',
                  'title': 'Boundary',
                  'status': 'completed',
                },
                textUpdate('g'),
              ],
            ),
          );
          final replayManager = buildManagerWith(replayConnector);
          final started = await replayManager.startNewSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/repo',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          await replayManager.detachSession(key);
          replayConnector.availableBridges.remove(key.bridgeId);

          final result = await replayManager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          final reloadedKey = (result as AcpSessionLaunchStarted).key;
          await _pump();
          final timeline = replayManager.state
              .byKeyValue(reloadedKey.value)!
              .timeline;
          final message = timeline.entries
              .whereType<AcpMessageEntry>()
              .singleWhere((entry) => entry.messageId == 'boundary-message');

          expect(
            message.content.whereType<AcpTextContent>().map(
              (block) => block.text,
            ),
            ['a', 'b', 'c', 'd', 'e', 'f', 'g'],
          );
          expect(
            timeline.entries.whereType<AcpToolCallEntry>().single.toolCallId,
            'boundary-tool',
          );
        },
      );

      test('failed provisional reconnect restores prior selection', () async {
        isPro = true;
        final selectionConnector = _FakeConnector(
          serverFactory: (_, bridgeId) =>
              _FakeAcpServer(rejectInitialize: bridgeId == 'failing-bridge'),
        );
        final selectionManager = buildManagerWith(selectionConnector);
        final started = await selectionManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final selectedKey = (started as AcpSessionLaunchStarted).key;
        expect(selectionManager.state.selectedKey, selectedKey.value);
        selectionConnector.availableBridges.add('failing-bridge');

        final result = await selectionManager.reconnectSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          bridgeId: 'failing-bridge',
          acpSessionId: 'failing-session',
          cwd: '/repo',
        );

        expect(result, isA<AcpSessionLaunchFailed>());
        expect(selectionManager.state.selectedKey, selectedKey.value);
        expect(selectionManager.state.sessions.map((session) => session.key), [
          selectedKey,
        ]);
      });

      test('publishes reconnecting state before a slow load completes', () async {
        isPro = true;
        final loadGate = Completer<void>();
        final replayConnector = _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(
            supportsResume: false,
            replayUpdateCountOnLoad: 4000,
            loadResponseGate: loadGate.future,
          ),
        );
        final replayManager = buildManagerWith(replayConnector);
        final started = await replayManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (started as AcpSessionLaunchStarted).key;
        final sibling = await replayManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final siblingKey = (sibling as AcpSessionLaunchStarted).key;
        await replayManager.detachSession(key);
        replayConnector.availableBridges.remove(key.bridgeId);

        final completeReplayText = List.generate(
          4000,
          (index) => 'chunk-$index ',
        ).join();
        final publishedReplayTextLengths = <int>[];
        final statesSubscription = replayManager.states.listen((managerState) {
          final replay = managerState.sessions
              .expand((session) => session.timeline.entries)
              .whereType<AcpMessageEntry>()
              .where((entry) => entry.messageId == 'replay-burst')
              .firstOrNull;
          if (replay != null && replay.content.isNotEmpty) {
            publishedReplayTextLengths.add(
              replay.content.whereType<AcpTextContent>().fold(
                0,
                (length, block) => length + block.text.length,
              ),
            );
          }
        });
        addTearDown(statesSubscription.cancel);

        var reconnectCompleted = false;
        final reconnect = replayManager
            .reconnectSession(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              cwd: '/repo',
            )
            .then((value) {
              reconnectCompleted = true;
              return value;
            });

        AcpSessionState? provisional;
        for (var turn = 0; turn < 100 && provisional == null; turn++) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
          provisional = replayManager.state.sessions
              .where(
                (session) => session.status == AcpConnectionStatus.initializing,
              )
              .firstOrNull;
        }
        expect(provisional, isNotNull);
        expect(provisional!.status, AcpConnectionStatus.initializing);
        expect(provisional.restoringSession, isTrue);
        expect(reconnectCompleted, isFalse);

        // An unrelated live session may emit while this replay's working state
        // already contains hundreds of chunks. Aggregate state must still use
        // the replaying controller's last committed (empty) snapshot.
        replayConnector.servers[siblingKey.bridgeId]!.pushUpdate(
          siblingKey.acpSessionId,
          {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'sibling-live',
            'content': {'type': 'text', 'text': 'live'},
          },
        );
        await _pump();
        expect(publishedReplayTextLengths, isEmpty);

        loadGate.complete();
        final result = await reconnect;
        expect(result, isA<AcpSessionLaunchStarted>());
        final reloadedKey = (result as AcpSessionLaunchStarted).key;
        expect(
          replayManager.state.byKeyValue(reloadedKey.value)!.restoringSession,
          isFalse,
        );
        AcpMessageEntry? message;
        for (var turn = 0; turn < 400; turn++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          message = replayManager.state
              .byKeyValue(reloadedKey.value)!
              .timeline
              .entries
              .whereType<AcpMessageEntry>()
              .where((entry) => entry.messageId == 'replay-burst')
              .firstOrNull;
          final replayText = message?.content
              .whereType<AcpTextContent>()
              .map((block) => block.text)
              .join();
          if (replayText == completeReplayText) break;
        }
        expect(message, isNotNull);
        expect(message!.content, isNotEmpty);
        expect(
          message.content
              .whereType<AcpTextContent>()
              .map((block) => block.text)
              .join(),
          completeReplayText,
        );
        expect(publishedReplayTextLengths, contains(completeReplayText.length));
        expect(
          publishedReplayTextLengths.where(
            (length) => length < completeReplayText.length,
          ),
          isEmpty,
          reason:
              'the native UI should first receive the complete replay so its '
              'bounded window mounts from the final tail',
        );
      });

      test('deduplicates a replayed permission by request id across reconnect', () async {
        final permConnector = _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(
            supportsResume: false,
            permissionIdOnLoad: 'perm-stable-1',
          ),
        );
        final permManager = buildManagerWith(permConnector);
        final started = await permManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        var key = (started as AcpSessionLaunchStarted).key;

        Future<void> reloadExpiredBridge() async {
          await permManager.detachSession(key);
          permConnector.availableBridges.remove(key.bridgeId);
          final result = await permManager.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          key = (result as AcpSessionLaunchStarted).key;
          await _pump();
        }

        await reloadExpiredBridge();
        expect(
          permManager.state.byKeyValue(key.value)!.pendingPermissions,
          hasLength(1),
        );

        // Reconnect again: the same JSON-RPC id is replayed and must rebind the
        // responder without appending a second pending UI entry.
        await reloadExpiredBridge();
        final pending = permManager.state
            .byKeyValue(key.value)!
            .pendingPermissions;
        expect(pending, hasLength(1));

        await permManager.respondToPermission(
          key,
          pending.single.requestKey,
          'allow',
        );
        await _pump();
        expect(
          permManager.state.byKeyValue(key.value)!.pendingPermissions,
          isEmpty,
        );
        // The responder was rebound to the latest connection, which received
        // the response.
        final latestServer = permConnector.servers[key.bridgeId]!;
        expect(latestServer.permissionResponses['perm-stable-1'], isNotNull);
      });
    });

    group('orphan bridge cleanup', () {
      test('stops a fresh bridge when session creation fails', () async {
        final failConnector = _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(failNewSession: true),
        );
        final failManager = buildManagerWith(failConnector);
        final result = await failManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        expect(result, isA<AcpSessionLaunchFailed>());
        final failure = result as AcpSessionLaunchFailed;
        expect(failure.error.message, contains('Session creation failed'));
        expect(failure.error.message, isNot(contains('connection setup')));
        expect(failure.error.message.length, lessThanOrEqualTo(240));
        // The orphaned bridge was best-effort stopped.
        expect(failConnector.startedBridges, hasLength(1));
        expect(failConnector.stoppedBridges, failConnector.startedBridges);
      });
    });

    group('telemetry allowlist', () {
      test('reports open, permission, attachment, and stop events', () async {
        final telemetry = _RecordingTelemetrySink();
        final telemetryConnector = _FakeConnector();
        final telemetryManager = buildManagerWith(
          telemetryConnector,
          telemetry: telemetry,
        );
        final result = await telemetryManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final key = (result as AcpSessionLaunchStarted).key;
        expect(
          telemetry.events,
          contains('sessionOpened:${AcpBuiltinProviderIds.copilotCli}:false'),
        );

        await telemetryManager.prompt(key, const [
          AcpTextContent('hi'),
          AcpImageContent(data: 'aGk=', mimeType: 'image/png'),
        ]);
        expect(telemetry.events, contains('attachmentSent:image:1'));
        // Never a text/content count, and never anything content-bearing.
        expect(
          telemetry.events.every((event) => !event.contains('hi')),
          isTrue,
        );

        telemetryConnector.servers[key.bridgeId]!.requestPermission(
          key.acpSessionId,
          't1',
        );
        await _pump();
        final pending = telemetryManager.state
            .byKeyValue(key.value)!
            .pendingPermissions
            .single;
        await telemetryManager.respondToPermission(
          key,
          pending.requestKey,
          'allow',
        );
        expect(telemetry.events, contains('permissionOutcome:selected'));

        await telemetryManager.stopSession(key);
        expect(telemetry.events, contains('sessionEnded:stopped'));
      });

      test('reports a failure category without any session content', () async {
        final telemetry = _RecordingTelemetrySink();
        final failConnector = _FakeConnector(
          serverFactory: (_, _) => _FakeAcpServer(failNewSession: true),
        );
        final failManager = buildManagerWith(
          failConnector,
          telemetry: telemetry,
        );
        await failManager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        expect(
          telemetry.events.any((event) => event.startsWith('failure:')),
          isTrue,
        );
      });
    });

    group('background work', () {
      test('output after a prompt response starts a new message and shows '
          'the agent working until its cycle ends', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!..holdPrompts = true;
        final prompt = manager.prompt(key, const [AcpTextContent('go')]);
        await _pump();
        server.pushUpdate(key.acpSessionId, probeAgentChunk('OK'));
        await _pump();
        server.completeNextPrompt();
        await prompt;
        expect(
          manager.state.byKeyValue(key.value)!.promptStatus,
          AcpPromptStatus.idle,
        );

        server.pushUpdate(
          key.acpSessionId,
          probeAgentChunk('Monitor event: tick-1'),
        );
        await _pump();
        var session = manager.state.byKeyValue(key.value)!;
        final replies = session.timeline.entries
            .whereType<AcpMessageEntry>()
            .where((entry) => entry.role == AcpMessageRole.agent)
            .map((entry) => (entry.content.single as AcpTextContent).text);
        expect(replies, ['OK', 'Monitor event: tick-1']);
        expect(session.backgroundWork.agentTurn, isTrue);
        expect(session.promptStatus, AcpPromptStatus.idle);

        server.pushUpdate(key.acpSessionId, probeUsage(endsCycle: true));
        await _pump();
        session = manager.state.byKeyValue(key.value)!;
        expect(session.backgroundWork.agentTurn, isFalse);
      });

      test('a background command stays live after its call completes, '
          'until its terminal exits', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        for (final update in probeBackgroundBash()) {
          server.pushUpdate(key.acpSessionId, update);
        }
        await _pump();
        var session = manager.state.byKeyValue(key.value)!;
        expect(session.liveTools, isEmpty);
        expect(
          session.backgroundWork.commands['toolu_bg']?.description,
          'Sleep 20s then print a marker',
        );
        expect(session.backgroundWork.agentTurn, isTrue);

        server.pushUpdate(key.acpSessionId, probeBackgroundBashExit());
        await _pump();
        session = manager.state.byKeyValue(key.value)!;
        expect(session.backgroundWork.commands, isEmpty);
      });

      test(
        'detaching forgets background work it can no longer confirm',
        () async {
          final key = await startCopilot();
          final server = connector.servers[key.bridgeId]!;
          for (final update in [...probeBackgroundBash(), ...probeMonitor()]) {
            server.pushUpdate(key.acpSessionId, update);
          }
          await _pump();
          final live = manager.state.byKeyValue(key.value)!.backgroundWork;
          expect(live.commands, hasLength(1));
          expect(live.watches, hasLength(1));

          await manager.detachSession(key);
          expect(
            manager.state.byKeyValue(key.value)!.backgroundWork.isEmpty,
            isTrue,
          );
        },
      );

      test('bridge-primed background work snapshot restores monitors and '
          'commands on attach', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        final now = DateTime.now().toUtc();
        server.pushNotification(kAcpBackgroundWorkSnapshotMethod, {
          'commands': [
            {
              'sessionId': key.acpSessionId,
              'toolCallId': 'toolu_bg',
              'title': 'npm run dev',
              'description': 'Dev server',
              'command': 'npm run dev',
              'taskId': 'bk1',
            },
          ],
          'watches': [
            {
              'sessionId': key.acpSessionId,
              'toolCallId': 'toolu_mon',
              'taskId': 'mt1',
              'kind': 'monitor',
              'description': 'CI checks',
              'startedAtMs': now.millisecondsSinceEpoch,
              'expiresAtMs': now
                  .add(const Duration(minutes: 5))
                  .millisecondsSinceEpoch,
            },
          ],
        });
        await _pump();
        final work = manager.state.byKeyValue(key.value)!.backgroundWork;
        expect(work.commands['toolu_bg']?.description, 'Dev server');
        expect(work.watches['toolu_mon']?.description, 'CI checks');
        expect(work.watches['toolu_mon']?.kind, AcpBackgroundWatchKind.monitor);

        // Live terminal_exit after snapshot removes the command cleanly.
        server.pushUpdate(key.acpSessionId, probeBackgroundBashExit());
        await _pump();
        final afterExit = manager.state.byKeyValue(key.value)!.backgroundWork;
        expect(afterExit.commands, isEmpty);
        expect(afterExit.watches['toolu_mon']?.description, 'CI checks');
      });

      test('a command shown in a display terminal ends when the terminal '
          'reports an exit status', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        for (final update in probeDisplayTerminalBackgroundBash()) {
          server.pushUpdate(key.acpSessionId, update);
        }
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.backgroundWork.commands.keys,
          ['toolu_bg'],
        );

        for (final update in probeDisplayTerminalExit()) {
          server.pushUpdate(key.acpSessionId, update);
        }
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.backgroundWork.commands,
          isEmpty,
        );
      });

      test('a display terminal attached by a content chunk ends its command '
          'when it exits', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!;
        for (final update in [
          {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call_1',
            'title': 'sleep 8',
            'kind': 'execute',
            'status': 'in_progress',
            'rawInput': {'command': 'sleep 8', 'run_in_background': true},
          },
          {
            'sessionUpdate': 'tool_call_content_chunk',
            'toolCallId': 'call_1',
            'content': {'type': 'terminal', 'terminalId': 'term_1'},
          },
          {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call_1',
            'status': 'completed',
          },
        ]) {
          server.pushUpdate(key.acpSessionId, update);
        }
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.backgroundWork.commands.keys,
          ['call_1'],
        );

        server.pushUpdate(key.acpSessionId, {
          'sessionUpdate': 'terminal_update',
          'terminalId': 'term_1',
          'exitStatus': {'exitCode': 0},
        });
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.backgroundWork.commands,
          isEmpty,
        );
      });

      test('a display terminal exit ends a command restored from a bridge '
          'snapshot', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!
          ..pushNotification(kAcpBackgroundWorkSnapshotMethod, {
            'commands': [
              {
                'sessionId': key.acpSessionId,
                'toolCallId': 'toolu_bg',
                'title': 'sleep 8; echo done',
                'command': 'sleep 8; echo done',
              },
            ],
            'watches': <Object?>[],
          });
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.backgroundWork.commands.keys,
          ['toolu_bg'],
        );

        for (final update in probeDisplayTerminalExit()) {
          server.pushUpdate(key.acpSessionId, update);
        }
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.backgroundWork.commands,
          isEmpty,
        );
      });

      test('Copilot CLI async bash clears active work once read_bash reports '
          'shell_exit', () async {
        final key = await startCopilot();
        final server = connector.servers[key.bridgeId]!..holdPrompts = true;
        final promptFuture = manager.prompt(key, const [
          AcpTextContent('run async'),
        ]);
        await _pump();

        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call_copilot_async',
            'title': 'sleep 2 && echo ok',
            'kind': 'execute',
            'status': 'pending',
            'rawInput': {'command': 'sleep 2 && echo ok', 'mode': 'async'},
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call_copilot_async',
            'status': 'completed',
            'content': [
              {
                'type': 'content',
                'content': {
                  'type': 'text',
                  'text': '<command started in background with shellId: 0>',
                },
              },
            ],
            'rawOutput': {
              'content': '<command started in background with shellId: 0>',
              'structuredContent': {'shellId': '0'},
            },
          });
        await _pump();
        expect(
          manager.state.byKeyValue(key.value)!.backgroundWork.commands,
          hasLength(1),
        );

        server
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call_copilot_read',
            'title': 'Reading shell output',
            'kind': 'read',
            'status': 'pending',
            'rawInput': {'shellId': '0', 'delay': 5},
          })
          ..pushUpdate(key.acpSessionId, {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call_copilot_read',
            'status': 'completed',
            'content': [
              {
                'type': 'content',
                'content': {
                  'type': 'text',
                  'text': 'ok\n<shellId: 0 completed with exit code 0>',
                },
              },
            ],
            'rawOutput': {
              'content': 'ok\n<shellId: 0 completed with exit code 0>',
              'contents': [
                {'type': 'shell_exit', 'shellId': '0', 'exitCode': 0},
              ],
              'structuredContent': {'shellId': '0'},
            },
          })
          ..completeNextPrompt();
        await promptFuture;
        await _pump();

        final done = manager.state.byKeyValue(key.value)!;
        expect(done.promptStatus, AcpPromptStatus.idle);
        expect(done.backgroundWork, AcpBackgroundWork.none);
        expect(done.hasActiveWork, isFalse);
      });
    });
  });
}

Future<void> _pump() async {
  for (var i = 0; i < 4; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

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

final class _FakeHistoryLoad implements AcpHistoryLoad {
  _FakeHistoryLoad(this._handOver);

  final FutureOr<void> Function() _handOver;
  var _finished = false;

  @override
  Future<void> finish() async {
    if (_finished) return;
    _finished = true;
    await _handOver();
  }
}
