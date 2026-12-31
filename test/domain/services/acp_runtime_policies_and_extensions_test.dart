// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_elicitation.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_background_work_tracker.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_client_capability_service.dart';
import 'package:monkeyssh/domain/services/acp_copilot_event_bridge.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_mcp_over_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_session_page_cache.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';

import '../../helpers/uncaught_errors.dart';

Future<void> _settle([int rounds = 6]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Capturing diagnostics logger to verify no raw secrets/details are logged.
final class _CapturingDiagnostics implements DiagnosticsLogger {
  final List<
    ({String level, String category, String event, Map<String, Object?> fields})
  >
  entries = [];

  @override
  void debug(String category, String event, {Map<String, Object?>? fields}) =>
      entries.add((
        level: 'debug',
        category: category,
        event: event,
        fields: fields ?? const {},
      ));

  @override
  void info(String category, String event, {Map<String, Object?>? fields}) =>
      entries.add((
        level: 'info',
        category: category,
        event: event,
        fields: fields ?? const {},
      ));

  @override
  void warning(String category, String event, {Map<String, Object?>? fields}) =>
      entries.add((
        level: 'warning',
        category: category,
        event: event,
        fields: fields ?? const {},
      ));

  @override
  void error(String category, String event, {Map<String, Object?>? fields}) =>
      entries.add((
        level: 'error',
        category: category,
        event: event,
        fields: fields ?? const {},
      ));
}

/// Fake bidirectional JSON-RPC transport for standalone client/capability tests.
final class _DirectTransport implements AcpTransport {
  final _incoming = StreamController<List<int>>.broadcast();
  final List<Map<String, Object?>> sentMessages = <Map<String, Object?>>[];
  var _closed = false;

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed) throw const AcpTransportClosedException();
    final line = utf8.decode(bytes).trim();
    sentMessages.add((jsonDecode(line) as Map).cast<String, Object?>());
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _incoming.close();
  }

  void push(Map<String, Object?> message) {
    _incoming.add(utf8.encode('${jsonEncode(message)}\n'));
  }

  void sendRequest(Object id, String method, [Object? params]) =>
      push({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': ?params});

  void sendNotification(String method, [Object? params]) =>
      push({'jsonrpc': '2.0', 'method': method, 'params': ?params});

  Map<String, Object?>? responseFor(Object id) => sentMessages
      .where(
        (m) =>
            m['id'] == id &&
            (m.containsKey('result') || m.containsKey('error')),
      )
      .lastOrNull;
}

/// In-memory remote filesystem supporting symlinks and dangling symlinks.
final class _FakeFileSystem implements AcpRemoteFileSystem {
  final Map<String, String> canonicalPaths = <String, String>{};
  final Map<String, String> canonicalWritePaths = <String, String>{};
  final Set<String> unresolvablePaths = <String>{};
  final Map<String, Uint8List> files = <String, Uint8List>{};

  @override
  Future<String> canonicalizeExistingPath(String path) async {
    if (unresolvablePaths.contains(path)) {
      throw const AcpClientCapabilityException('Path could not be resolved');
    }
    return canonicalPaths[path] ?? path;
  }

  @override
  Future<String> canonicalizeWritePath(String path) async {
    if (unresolvablePaths.contains(path)) {
      throw const AcpClientCapabilityException('Path could not be resolved');
    }
    return canonicalWritePaths[path] ?? canonicalPaths[path] ?? path;
  }

  @override
  Future<Uint8List> read(String path, {required int maxBytes}) async =>
      files[path] ?? Uint8List(0);

  @override
  Future<void> write(String path, Uint8List bytes) async {
    files[path] = bytes;
  }
}

final class _FakeTerminalExecutor extends Fake implements AcpTerminalExecutor {}

final class _DanglingSymlinkSftp extends Fake implements SftpClient {
  _DanglingSymlinkSftp({
    required this.existingRealpaths,
    required this.danglingLinks,
  });

  final Map<String, String> existingRealpaths;
  final Set<String> danglingLinks;

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    if (followLink) {
      if (existingRealpaths.containsKey(path)) return SftpFileAttrs();
      // ignore: only_throw_errors
      throw SftpStatusError(SftpStatusCode.noSuchFile, 'no such file');
    }
    if (existingRealpaths.containsKey(path) || danglingLinks.contains(path)) {
      return SftpFileAttrs();
    }
    // ignore: only_throw_errors
    throw SftpStatusError(SftpStatusCode.noSuchFile, 'no such file');
  }

  @override
  Future<String> absolute(String path) async {
    final target = existingRealpaths[path];
    if (target == null) {
      // ignore: only_throw_errors
      throw SftpStatusError(SftpStatusCode.noSuchFile, 'no such file');
    }
    return target;
  }
}

final class _ManualTimer implements Timer {
  _ManualTimer(this.delay, this.callback);

  final Duration delay;
  final void Function() callback;
  var _active = true;

  void fire() {
    if (!_active) return;
    _active = false;
    callback();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

/// Scriptable mock ACP server for end-to-end [AcpSessionManager] tests.
final class _ScriptedAcpServer {
  _ScriptedAcpServer({required this.onRequest});

  final FutureOr<Object?> Function(
    _ScriptedAcpServer server,
    Object id,
    String method,
    AcpJsonMap params,
  )
  onRequest;

  final _incomingToClient = StreamController<List<int>>.broadcast();
  final List<({String method, AcpJsonMap params})> notificationsReceived = [];
  final List<({String method, AcpJsonMap params})> requestsReceived = [];
  final List<Map<String, Object?>> responsesReceived = [];
  AcpJsonMap? initializeParams;

  AcpTransport toTransport() => _ServerBackedTransport(this);

  void emitNotification(String method, AcpJsonMap params) {
    _incomingToClient.add(
      utf8.encode(
        '${jsonEncode(<String, Object?>{'jsonrpc': '2.0', 'method': method, 'params': params})}\n',
      ),
    );
  }

  void emitRequest(Object id, String method, AcpJsonMap params) {
    _incomingToClient.add(
      utf8.encode(
        '${jsonEncode(<String, Object?>{'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params})}\n',
      ),
    );
  }

  void respondResult(Object id, Object? result) {
    _incomingToClient.add(
      utf8.encode(
        '${jsonEncode(<String, Object?>{'jsonrpc': '2.0', 'id': id, 'result': result})}\n',
      ),
    );
  }

  void respondError(Object id, int code, String message, {Object? data}) {
    _incomingToClient.add(
      utf8.encode(
        '${jsonEncode(<String, Object?>{
          'jsonrpc': '2.0',
          'id': id,
          'error': <String, Object?>{'code': code, 'message': message, 'data': ?data},
        })}\n',
      ),
    );
  }

  Future<void> _handleFromClient(Map<String, Object?> message) async {
    final method = message['method'];
    if (method is! String) {
      if (message.containsKey('id')) {
        responsesReceived.add(message);
      }
      return;
    }
    final params =
        AcpJson.object(message['params']) ?? const <String, Object?>{};
    if (!message.containsKey('id')) {
      notificationsReceived.add((method: method, params: params));
      return;
    }
    final id = message['id']!;
    if (method == 'initialize') {
      initializeParams = params;
    }
    requestsReceived.add((method: method, params: params));
    try {
      final response = await onRequest(this, id, method, params);
      if (response == _deferResponse) return;
      respondResult(id, response);
    } on AcpRemoteException catch (error) {
      respondError(id, error.code, error.message, data: error.data);
    }
  }

  Future<void> close() async {
    if (!_incomingToClient.isClosed) {
      await _incomingToClient.close();
    }
  }
}

const _deferResponse = Object();

final class _ServerBackedTransport implements AcpTransport {
  _ServerBackedTransport(this._server);
  final _ScriptedAcpServer _server;
  var _closed = false;

  @override
  Stream<List<int>> get incoming => _server._incomingToClient.stream;

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed) throw const AcpTransportClosedException();
    final decoded = jsonDecode(utf8.decode(bytes).trim());
    if (decoded is Map<String, Object?>) {
      unawaited(_server._handleFromClient(decoded));
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _server.close();
  }
}

MonkeyMuxAcpBridgeMetadata _bridgeMetadata(String bridgeId) =>
    MonkeyMuxAcpBridgeMetadata(
      id: bridgeId,
      provider: 'test',
      commandHash: 'hash',
      state: MonkeyMuxAcpProviderState.running,
      clientCount: 1,
      pendingRequestCount: 0,
      inFlightTurnCount: 0,
      nextSequence: 1,
      lastActivity: DateTime(2026),
      startedAt: DateTime(2026),
    );

final class _FakeConnector implements AcpBridgeConnector {
  _FakeConnector({required this.serverFactory, AcpRemoteFileSystem? fileSystem})
    : _fileSystem = fileSystem ?? _FakeFileSystem();

  final _ScriptedAcpServer Function(String bridgeId, String providerId)
  serverFactory;
  final AcpRemoteFileSystem _fileSystem;
  final Map<String, _ScriptedAcpServer> servers = {};
  var _nextBridge = 0;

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
    final id = 'bridge-${++_nextBridge}';
    return MonkeyMuxAcpBridgeStartResult(bridgeId: id);
  }

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) {
    final server = servers.putIfAbsent(
      bridgeId,
      () => serverFactory(bridgeId, providerId),
    );
    final client = AcpClient(
      AcpJsonRpcConnection(transport: server.toTransport()),
    );
    final states = StreamController<MonkeyMuxAcpTransportState>.broadcast();
    final errors = StreamController<MonkeyMuxAcpBridgeException>.broadcast();
    return AcpBridgeSession(
      client: client,
      readStatus: () async => _bridgeMetadata(bridgeId),
      transportStates: states.stream,
      transportErrors: errors.stream,
      onClose: () async {
        await client.close();
        await states.close();
        await errors.close();
      },
    );
  }

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listBridges(
    int hostId, {
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async => const [];

  @override
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(
    int hostId,
    String bridgeId,
  ) async => _bridgeMetadata(bridgeId);

  @override
  Future<void> stopBridge(
    int hostId,
    String bridgeId, {
    bool waitForExit = false,
    bool Function()? cancelled,
  }) async {}

  @override
  Future<String> resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  }) async => cwd;

  @override
  Future<AcpHostCapabilityBinding?> resolveCapabilityBinding(
    int hostId,
  ) async => AcpHostCapabilityBinding(
    fileSystem: _fileSystem,
    terminalExecutor: _FakeTerminalExecutor(),
  );
}

final class _InMemoryRecentSessions extends Fake
    implements AcpRecentSessionsService {
  @override
  Future<List<AcpRecentSessionRef>> list() async => const [];

  @override
  Future<void> record(AcpRecentSessionRef ref) async {}

  @override
  Future<void> remove(AcpSessionKey key) async {}

  @override
  Future<AcpSessionKey?> getLastSelected() async => null;

  @override
  Future<void> setLastSelected(AcpSessionKey? key) async {}
}

void main() {
  group('Item 1 — Granular Permission Policy', () {
    test('classifies read and mutation kinds fail-closed', () {
      expect(AcpPermissionPolicyEvaluator.isReadKind(AcpToolKind.read), isTrue);
      expect(
        AcpPermissionPolicyEvaluator.isReadKind(AcpToolKind.search),
        isTrue,
      );
      expect(
        AcpPermissionPolicyEvaluator.isReadKind(AcpToolKind.think),
        isTrue,
      );
      expect(
        AcpPermissionPolicyEvaluator.isReadKind(AcpToolKind.edit),
        isFalse,
      );

      expect(
        AcpPermissionPolicyEvaluator.isMutationKind(AcpToolKind.edit),
        isTrue,
      );
      expect(
        AcpPermissionPolicyEvaluator.isMutationKind(AcpToolKind.delete),
        isTrue,
      );
      expect(
        AcpPermissionPolicyEvaluator.isMutationKind(AcpToolKind.move),
        isTrue,
      );
      for (final kind in const <AcpToolKind?>[
        AcpToolKind.execute,
        AcpToolKind.fetch,
        AcpToolKind.other,
        AcpToolKind.switchMode,
        AcpToolKind.read,
        AcpToolKind.search,
        AcpToolKind.think,
        null,
      ]) {
        expect(
          AcpPermissionPolicyEvaluator.isMutationKind(kind),
          isFalse,
          reason: 'kind=$kind must never qualify as workspace mutation',
        );
      }
    });

    test('checkablePath rejects unsafe/uncheckable values and preserves literal semantics', () {
      expect(
        AcpPermissionPolicyEvaluator.checkablePath('/workspace/a.dart'),
        '/workspace/a.dart',
      );
      expect(
        AcpPermissionPolicyEvaluator.checkablePath('/workspace/my file.dart'),
        '/workspace/my file.dart',
      );
      expect(
        AcpPermissionPolicyEvaluator.checkablePath('lib/main.dart'),
        'lib/main.dart',
      );
      expect(AcpPermissionPolicyEvaluator.checkablePath(null), isNull);
      expect(AcpPermissionPolicyEvaluator.checkablePath(123), isNull);
      expect(AcpPermissionPolicyEvaluator.checkablePath(''), isNull);
      expect(AcpPermissionPolicyEvaluator.checkablePath('   '), isNull);
      expect(
        AcpPermissionPolicyEvaluator.checkablePath('/workspace/target '),
        isNull,
      );
      expect(
        AcpPermissionPolicyEvaluator.checkablePath(' /workspace/target'),
        isNull,
      );
      expect(
        AcpPermissionPolicyEvaluator.checkablePath('lib/main.dart\t'),
        isNull,
      );
      expect(
        AcpPermissionPolicyEvaluator.checkablePath('/workspace/a\u0000b'),
        isNull,
      );
      expect(AcpPermissionPolicyEvaluator.checkablePath('~/secret'), isNull);
      expect(
        AcpPermissionPolicyEvaluator.checkablePath('file:///workspace/a.dart'),
        isNull,
      );
      expect(
        AcpPermissionPolicyEvaluator.checkablePath(r'sub\file.dart'),
        isNull,
      );
      expect(
        AcpPermissionPolicyEvaluator.checkablePath(r'/workspace/foo\bar'),
        isNull,
      );
      expect(
        AcpPermissionPolicyEvaluator.checkablePath(
          r'C:\workspace\file.dart',
          isPosix: false,
        ),
        r'C:\workspace\file.dart',
      );
    });

    test('extractChangedPaths handles v1 diff, v2 diff changes, rawInput, and fails closed', () {
      expect(
        AcpPermissionPolicyEvaluator.extractChangedPaths(
          const AcpToolCallUpdate(
            toolCallId: 'conflict',
            toolKind: AcpToolKind.edit,
            rawInput: {
              'file_path': '/workspace/a.dart',
              'path': '/workspace/b.dart',
            },
          ),
        ),
        isNull,
      );
      const v1Call = AcpToolCallUpdate(
        toolCallId: 'c1',
        toolKind: AcpToolKind.edit,
        locations: [AcpToolLocation(path: '/workspace/a.dart')],
        content: [
          AcpToolDiff(path: '/workspace/b.dart', newText: 'hi'),
          AcpToolContentBlock(content: AcpTextContent('note')),
          AcpToolTerminal(terminalId: 't1'),
        ],
        rawInput: {
          'file_path': '/workspace/c.dart',
          'path': '/workspace/c.dart',
        },
      );
      expect(AcpPermissionPolicyEvaluator.extractChangedPaths(v1Call), [
        '/workspace/a.dart',
        '/workspace/b.dart',
        '/workspace/c.dart',
      ]);

      const v2MoveOk = AcpToolCallUpdate(
        toolCallId: 'c2',
        toolKind: AcpToolKind.move,
        content: [
          AcpToolDiff(
            path: '/workspace/new.dart',
            newText: '',
            changes: [
              AcpDiffChange(
                operation: 'move',
                oldPath: '/workspace/old.dart',
                path: '/workspace/new.dart',
              ),
              AcpDiffChange(operation: 'add', path: '/workspace/added.dart'),
            ],
          ),
        ],
      );
      expect(AcpPermissionPolicyEvaluator.extractChangedPaths(v2MoveOk), [
        '/workspace/new.dart',
        '/workspace/old.dart',
        '/workspace/added.dart',
      ]);

      const v2MoveMissingOld = AcpToolCallUpdate(
        toolCallId: 'c3',
        toolKind: AcpToolKind.move,
        content: [
          AcpToolDiff(
            path: '/workspace/new.dart',
            newText: '',
            changes: [
              AcpDiffChange(operation: 'move', path: '/workspace/new.dart'),
            ],
          ),
        ],
      );
      expect(
        AcpPermissionPolicyEvaluator.extractChangedPaths(v2MoveMissingOld),
        isNull,
      );

      const v2UnknownOp = AcpToolCallUpdate(
        toolCallId: 'c4',
        toolKind: AcpToolKind.edit,
        content: [
          AcpToolDiff(
            path: '/workspace/x.dart',
            newText: '',
            changes: [
              AcpDiffChange(operation: 'chmod', path: '/workspace/x.dart'),
            ],
          ),
        ],
      );
      expect(
        AcpPermissionPolicyEvaluator.extractChangedPaths(v2UnknownOp),
        isNull,
      );

      const unknownContent = AcpToolCallUpdate(
        toolCallId: 'c5',
        toolKind: AcpToolKind.edit,
        content: [
          AcpUnknownToolContent(
            type: 'future_patch',
            raw: {'type': 'future_patch'},
          ),
        ],
      );
      expect(
        AcpPermissionPolicyEvaluator.extractChangedPaths(unknownContent),
        isNull,
      );

      final tooMany = AcpToolCallUpdate(
        toolCallId: 'c6',
        toolKind: AcpToolKind.edit,
        locations: [
          for (var i = 0; i < kAcpMaxChangedPaths + 1; i++)
            AcpToolLocation(path: '/workspace/file_$i.dart'),
        ],
      );
      expect(AcpPermissionPolicyEvaluator.extractChangedPaths(tooMany), isNull);

      expect(
        AcpPermissionPolicyEvaluator.extractChangedPaths(
          v1Call,
          trackedUnknown: true,
        ),
        isNull,
      );
    });

    test(
      'capability service enforces ask, autoAcceptEdits, and yolo fail-closed',
      () async {
        final transport = _DirectTransport();
        final client = AcpClient(AcpJsonRpcConnection(transport: transport));
        final files = _FakeFileSystem()
          ..canonicalWritePaths['/workspace/escape-link/f.dart'] = '/etc/passwd'
          ..unresolvablePaths.add('/workspace/dangling');
        final registry = AcpPendingRequestRegistry();
        final service = AcpClientCapabilityService(
          fileSystem: files,
          terminalExecutor: null,
          allowedRoots: const ['/workspace'],
          registry: registry,
          permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
        )..attach(client);

        // 1. Validated fs/write_text_file auto-approves under autoAcceptEdits
        transport.sendRequest('w-ok', 'fs/write_text_file', {
          'sessionId': 's1',
          'path': '/workspace/a.dart',
          'content': 'hello',
        });
        await _settle();
        expect(transport.responseFor('w-ok')?['result'], isNull);
        expect(utf8.decode(files.files['/workspace/a.dart']!), 'hello');

        // 2. Prior tool_call provides kind + path, permission omits kind -> allow_once
        transport
          ..sendNotification('session/update', {
            'sessionId': 's1',
            'update': {
              'sessionUpdate': 'tool_call',
              'toolCallId': 'edit-1',
              'kind': 'edit',
              'locations': [
                {'path': '/workspace/a.dart'},
              ],
            },
          })
          ..sendRequest('p-edit', 'session/request_permission', {
            'sessionId': 's1',
            'toolCall': {'toolCallId': 'edit-1'},
            'options': [
              {'optionId': 'always', 'name': 'Always', 'kind': 'allow_always'},
              {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
            ],
          });
        await _settle();
        expect(transport.responseFor('p-edit')?['result'], {
          'outcome': {'outcome': 'selected', 'optionId': 'once'},
        });

        // 3. allow_always is never selected when allow_once is absent (prompts user)
        transport.sendRequest(
          'p-always-fallback',
          'session/request_permission',
          {
            'sessionId': 's1',
            'toolCall': {
              'toolCallId': 'edit-2',
              'kind': 'edit',
              'locations': [
                {'path': '/workspace/b.dart'},
              ],
            },
            'options': [
              {'optionId': 'always', 'name': 'Always', 'kind': 'allow_always'},
            ],
          },
        );
        await _settle();
        expect(transport.responseFor('p-always-fallback'), isNull);
        expect(registry.requests, hasLength(1));

        // 4. execute, command subject, outside, symlink escape, dangling -> PROMPT
        transport
          ..sendRequest('p-exec', 'session/request_permission', {
            'sessionId': 's1',
            'toolCall': {
              'toolCallId': 'exec-1',
              'kind': 'execute',
              'locations': [
                {'path': '/workspace/a.dart'},
              ],
            },
            'options': [
              {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
            ],
          })
          ..sendRequest('p-cmd-v2', 'session/request_permission', {
            'sessionId': 's1',
            'title': 'Run command',
            'subject': {
              'type': 'command',
              'command': 'rm -rf /',
              'cwd': '/workspace',
            },
            'options': [
              {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
            ],
          })
          ..sendRequest('p-outside', 'session/request_permission', {
            'sessionId': 's1',
            'toolCall': {
              'toolCallId': 'edit-outside',
              'kind': 'edit',
              'locations': [
                {'path': '/etc/hosts'},
              ],
            },
            'options': [
              {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
            ],
          })
          ..sendRequest('p-symlink', 'session/request_permission', {
            'sessionId': 's1',
            'toolCall': {
              'toolCallId': 'edit-symlink',
              'kind': 'edit',
              'locations': [
                {'path': '/workspace/escape-link/f.dart'},
              ],
            },
            'options': [
              {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
            ],
          })
          ..sendRequest('p-dangling', 'session/request_permission', {
            'sessionId': 's1',
            'toolCall': {
              'toolCallId': 'edit-dangling',
              'kind': 'edit',
              'locations': [
                {'path': '/workspace/dangling'},
              ],
            },
            'options': [
              {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
            ],
          });
        await _settle();
        expect(registry.requests, hasLength(6));

        // 5. Trailing-whitespace and POSIX-backslash paths fail closed under
        // autoAcceptEdits even when the trimmed/normalized path is inside root.
        transport
          ..sendRequest('p-trailing-space', 'session/request_permission', {
            'sessionId': 's1',
            'toolCall': {
              'toolCallId': 'edit-space',
              'kind': 'edit',
              'locations': [
                {'path': '/workspace/a.dart '},
              ],
            },
            'options': [
              {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
            ],
          })
          ..sendRequest('p-posix-backslash', 'session/request_permission', {
            'sessionId': 's1',
            'toolCall': {
              'toolCallId': 'edit-backslash',
              'kind': 'edit',
              'locations': [
                {'path': r'/workspace/foo\bar'},
              ],
            },
            'options': [
              {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
            ],
          });
        await _settle();
        expect(transport.responseFor('p-trailing-space'), isNull);
        expect(transport.responseFor('p-posix-backslash'), isNull);
        expect(registry.requests, hasLength(8));

        // 6. YOLO never auto-approves interaction_* user-input questions
        service.setSessionPermissionPolicy('s1', AcpPermissionPolicy.yolo);
        transport.sendRequest('p-interaction', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'interaction_42', 'title': 'Pick one'},
          'options': [
            {'optionId': 'opt-a', 'name': 'Option A', 'kind': 'allow_once'},
            {'optionId': 'opt-b', 'name': 'Option B', 'kind': 'reject_once'},
          ],
        });
        await _settle();
        expect(transport.responseFor('p-interaction'), isNull);
        expect(registry.requests, hasLength(9));

        await service.close();
        await client.close();
      },
    );

    test('AcpToolCallPathTracker keeps evicted calls fail-closed when they reappear', () async {
      final tracker = AcpToolCallPathTracker(maxTrackedCalls: 2)
        ..observe(
          's1',
          const AcpToolCallUpdate(
            toolCallId: 'call-evicted',
            isInitial: true,
            toolKind: AcpToolKind.edit,
            locations: [AcpToolLocation(path: '/etc/passwd')],
          ),
        )
        ..observe(
          's1',
          const AcpToolCallUpdate(
            toolCallId: 'call-2',
            isInitial: true,
            toolKind: AcpToolKind.edit,
            locations: [AcpToolLocation(path: '/workspace/a.dart')],
          ),
        )
        ..observe(
          's1',
          const AcpToolCallUpdate(
            toolCallId: 'call-3',
            isInitial: true,
            toolKind: AcpToolKind.edit,
            locations: [AcpToolLocation(path: '/workspace/b.dart')],
          ),
        );

      // Before reappearing, the evicted call resolves fail-closed.
      expect(tracker.lookup('s1', 'call-evicted')?.pathsUnknown, isTrue);

      // Even after receiving a clean inside-workspace update, the reappearing
      // call must remain fail-closed and prompt the user.
      tracker.observe(
        's1',
        const AcpToolCallUpdate(
          toolCallId: 'call-evicted',
          toolKind: AcpToolKind.edit,
          locations: [AcpToolLocation(path: '/workspace/safe.dart')],
        ),
      );
      final reappeared = tracker.lookup('s1', 'call-evicted');
      expect(reappeared?.pathsUnknown, isTrue);

      final decision =
          await AcpPermissionPolicyEvaluator.evaluatePermissionRequest(
            policy: AcpPermissionPolicy.autoAcceptEdits,
            request: const AcpPermissionRequest(
              sessionId: 's1',
              toolCall: AcpToolCallUpdate(
                toolCallId: 'call-evicted',
                toolKind: AcpToolKind.edit,
                locations: [AcpToolLocation(path: '/workspace/safe.dart')],
              ),
              options: [
                AcpPermissionOption(
                  id: 'once',
                  name: 'Allow once',
                  kind: AcpPermissionOptionKind.allowOnce,
                ),
              ],
            ),
            tracked: reappeared,
            isPathWithinWorkspace: (_) async => true,
          );
      expect(decision.autoApprove, isFalse);

      // Still-tracked calls that were not evicted continue working normally.
      tracker.observe(
        's1',
        const AcpToolCallUpdate(
          toolCallId: 'call-3',
          locations: [AcpToolLocation(path: '/workspace/c.dart')],
        ),
      );
      final stillTracked = tracker.lookup('s1', 'call-3');
      expect(stillTracked?.pathsUnknown, isFalse);
      expect(stillTracked?.changedPaths, [
        '/workspace/b.dart',
        '/workspace/c.dart',
      ]);
    });

    test('SFTP canonicalizeWritePath fails closed on dangling symlinks and walks up nested dirs', () async {
      final sftp = _DanglingSymlinkSftp(
        existingRealpaths: {'/workspace': '/real/workspace'},
        danglingLinks: {'/workspace/dangling', '/workspace/dangling_dir'},
      );
      final fs = AcpSftpRemoteFileSystem(() async => sftp);

      expect(
        () => fs.canonicalizeWritePath('/workspace/dangling'),
        throwsA(isA<AcpClientCapabilityException>()),
      );
      expect(
        () => fs.canonicalizeWritePath('/workspace/dangling_dir/child.txt'),
        throwsA(isA<AcpClientCapabilityException>()),
      );
      expect(
        await fs.canonicalizeWritePath('/workspace/new_dir/sub/file.dart'),
        '/real/workspace/new_dir/sub/file.dart',
      );
    });
  });

  group('Item 2 — Copilot CLI github.com/copilot/sessionEvent', () {
    test('correlates subagents, deltas, tool hints, compaction, and foreground signals', () {
      final bridge = AcpCopilotEventBridge();

      final started = bridge.handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root-1',
            'type': 'subagent.started',
            'agentId': 'agent-7',
            'data': {
              'toolCallId': 'tc-sub-1',
              'agentDisplayName': 'Explore Agent',
            },
          },
          raw: {},
        ),
      );
      expect(started.synthesizedUpdates, hasLength(1));
      final startUpdate =
          started.synthesizedUpdates.single.update as AcpActivityUpdate;
      expect(startUpdate.kind, 'subagent_update');
      expect(startUpdate.fields['sessionId'], 'copilot-task:tc-sub-1');
      expect((startUpdate.fields['state'] as Map?)?['state'], 'running');

      final withPrompt = bridge.handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root-1',
            'type': 'subagent.started',
            'agentId': 'agent-8',
            'data': {
              'toolCallId': 'tc-sub-prompt',
              'agentDisplayName': 'Prompted Agent',
              'prompt': 'Verify subagent prompt rendering',
            },
          },
          raw: {},
        ),
      );
      expect(withPrompt.synthesizedUpdates, hasLength(2));
      expect(withPrompt.synthesizedUpdates[0].sessionId, 'root-1');
      expect(
        withPrompt.synthesizedUpdates[1].sessionId,
        'copilot-task:tc-sub-prompt',
      );
      final promptUpdate =
          withPrompt.synthesizedUpdates[1].update as AcpActivityUpdate;
      expect(promptUpdate.kind, 'session_message');
      expect(
        promptUpdate.fields['recipientSessionId'],
        'copilot-task:tc-sub-prompt',
      );
      expect(
        ((promptUpdate.fields['content']! as List).single as Map)['text'],
        'Verify subagent prompt rendering',
      );

      bridge.handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root-1',
            'type': 'assistant.message_delta',
            'agentId': 'agent-7',
            'data': {'deltaContent': 'Inspecting files...'},
          },
          raw: {},
        ),
      );
      final rewrittenChunk = bridge.transformSessionNotification(
        const AcpSessionNotification(
          sessionId: 'root-1',
          update: AcpContentChunkUpdate(
            kind: 'agent_message_chunk',
            content: AcpTextContent('Inspecting files...'),
          ),
        ),
      );
      expect(rewrittenChunk.sessionId, 'copilot-task:tc-sub-1');

      bridge
        ..handleExtensionNotification(
          const AcpExtensionNotification(
            method: kAcpCopilotSessionEventMethod,
            params: {
              'sessionId': 'root-1',
              'type': 'tool.execution_start',
              'data': {'toolCallId': 'tc-grep', 'toolName': 'rg'},
            },
            raw: {},
          ),
        )
        ..handleExtensionNotification(
          const AcpExtensionNotification(
            method: kAcpCopilotSessionEventMethod,
            params: {
              'sessionId': 'root-1',
              'type': 'tool.execution_start',
              'agentId': 'agent-7',
              'data': {
                'toolCallId': 'tc-mcp',
                'mcpServerName': 'github',
                'mcpToolName': 'list_prs',
              },
            },
            raw: {},
          ),
        );
      final grepRewritten = bridge.transformSessionNotification(
        const AcpSessionNotification(
          sessionId: 'root-1',
          update: AcpToolCallUpdate(
            toolCallId: 'tc-grep',
            isInitial: true,
            toolKind: AcpToolKind.read,
          ),
        ),
      );
      expect(
        (grepRewritten.update as AcpToolCallUpdate).toolKind,
        AcpToolKind.search,
      );

      final mcpRewritten = bridge.transformSessionNotification(
        const AcpSessionNotification(
          sessionId: 'root-1',
          update: AcpToolCallUpdate(
            toolCallId: 'tc-mcp',
            isInitial: true,
            meta: {
              'github.com/copilot': {'agentId': 'agent-7'},
            },
          ),
        ),
      );
      expect(mcpRewritten.sessionId, 'copilot-task:tc-sub-1');
      final mcpMeta = (mcpRewritten.update as AcpToolCallUpdate).meta;
      expect(mcpMeta['serverId'], 'github');
      expect(mcpMeta['toolName'], 'list_prs');

      final ignoredSubCompaction = bridge.handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root-1',
            'type': 'session.compaction_complete',
            'agentId': 'agent-7',
            'data': {'success': true},
          },
          raw: {},
        ),
      );
      expect(ignoredSubCompaction.synthesizedUpdates, isEmpty);

      final appliedCompaction = bridge.handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root-1',
            'type': 'session.compaction_complete',
            'data': {'success': true, 'outcome': 'applied'},
          },
          raw: {},
        ),
      );
      expect(appliedCompaction.synthesizedUpdates, hasLength(1));
      expect(
        appliedCompaction.synthesizedUpdates.single.update.kind,
        'compaction_update',
      );

      // One after a restart is not taken for one the chat already shows.
      String? compactionId(AcpCopilotEventResult result) =>
          (result.synthesizedUpdates.single.update as AcpActivityUpdate)
                  .fields['compactionId']
              as String?;
      final first = compactionId(appliedCompaction)!;
      final restarted =
          AcpCopilotEventBridge(knownCompactions: [first, 'from-the-agent'])
              .handleExtensionNotification(
                const AcpExtensionNotification(
                  method: kAcpCopilotSessionEventMethod,
                  params: {
                    'sessionId': 'root-1',
                    'type': 'session.compaction_complete',
                    'data': {'success': true},
                  },
                  raw: {},
                ),
              );
      expect(compactionId(restarted), isNot(first));

      final turnStart = bridge.handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root-1',
            'type': 'assistant.turn_start',
            'data': <String, Object?>{},
          },
          raw: {},
        ),
      );
      expect(turnStart.foregroundSignal, AcpCopilotForegroundSignal.running);

      final abortedIdle = bridge.handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root-1',
            'type': 'assistant.idle',
            'data': {'aborted': true},
          },
          raw: {},
        ),
      );
      expect(abortedIdle.foregroundSignal, isNull);

      final turnIdle = bridge.handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root-1',
            'type': 'assistant.idle',
            'data': <String, Object?>{},
          },
          raw: {},
        ),
      );
      expect(turnIdle.foregroundSignal, AcpCopilotForegroundSignal.idle);

      final failed = bridge.handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root-1',
            'type': 'subagent.failed',
            'agentId': 'agent-7',
            'data': {'toolCallId': 'tc-sub-1', 'error': 'Timed out'},
          },
          raw: {},
        ),
      );
      final failUpdate =
          failed.synthesizedUpdates.single.update as AcpActivityUpdate;
      expect((failUpdate.fields['state'] as Map?)?['stopReason'], 'error');
      expect(failed.endedChildSessionIds, ['copilot-task:tc-sub-1']);
    });

    test('tightens isAcpCopilotProvider, expires buffered deltas, prefers _meta, and drops ended subagent deltas', () {
      // Exact provider / agentInfo matching (rejects arbitrary substrings).
      expect(
        isAcpCopilotProvider(providerId: AcpBuiltinProviderIds.copilotCli),
        isTrue,
      );
      expect(
        isAcpCopilotProvider(
          providerId: 'custom-agent',
          agentInfo: const AcpImplementation(
            name: 'github-copilot-cli',
            version: '1.0',
          ),
        ),
        isTrue,
      );
      expect(
        isAcpCopilotProvider(
          providerId: 'custom-agent',
          agentInfo: const AcpImplementation(
            name: '@github/copilot',
            version: '1.0',
          ),
        ),
        isTrue,
      );
      expect(isAcpCopilotProvider(providerId: 'my-copilot-wrapper'), isFalse);
      expect(
        isAcpCopilotProvider(
          providerId: 'custom-agent',
          agentInfo: const AcpImplementation(
            name: 'my-copilot-wrapper',
            version: '1.0',
          ),
        ),
        isFalse,
      );

      var now = DateTime.utc(2026, 4, 1, 12);
      final bridge = AcpCopilotEventBridge(clock: () => now)
        ..handleExtensionNotification(
          const AcpExtensionNotification(
            method: kAcpCopilotSessionEventMethod,
            params: {
              'sessionId': 'root-1',
              'type': 'subagent.started',
              'agentId': 'agent-1',
              'data': {'toolCallId': 'tc-1'},
            },
            raw: {},
          ),
        )
        // Buffer a short token delta that would collide with root output.
        ..handleExtensionNotification(
          const AcpExtensionNotification(
            method: kAcpCopilotSessionEventMethod,
            params: {
              'sessionId': 'root-1',
              'type': 'assistant.message_delta',
              'agentId': 'agent-1',
              'data': {'deltaContent': '\n\n'},
            },
            raw: {},
          ),
        );

      // Structural _meta routes directly even without buffered text delta.
      final structural = bridge.transformSessionNotification(
        const AcpSessionNotification(
          sessionId: 'root-1',
          update: AcpContentChunkUpdate(
            kind: 'agent_message_chunk',
            content: AcpTextContent('Direct meta text'),
            meta: {
              'github.com/copilot': {'parentToolCallId': 'tc-1'},
            },
          ),
        ),
      );
      expect(structural.sessionId, 'copilot-task:tc-1');

      // Advance clock past the 5s delta TTL: root "\n\n" must NOT be hijacked.
      now = now.add(const Duration(seconds: 6));
      final rootAfterExpiry = bridge.transformSessionNotification(
        const AcpSessionNotification(
          sessionId: 'root-1',
          update: AcpContentChunkUpdate(
            kind: 'agent_message_chunk',
            content: AcpTextContent('\n\n'),
          ),
        ),
      );
      expect(rootAfterExpiry.sessionId, 'root-1');

      // Buffer a fresh delta, then complete the subagent: its buffered delta is
      // dropped immediately and later matching chunks stay on root-1.
      final completed = bridge
        ..handleExtensionNotification(
          const AcpExtensionNotification(
            method: kAcpCopilotSessionEventMethod,
            params: {
              'sessionId': 'root-1',
              'type': 'assistant.message_delta',
              'agentId': 'agent-1',
              'data': {'deltaContent': ' the'},
            },
            raw: {},
          ),
        );
      final completedResult = completed.handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root-1',
            'type': 'subagent.completed',
            'agentId': 'agent-1',
            'data': {'toolCallId': 'tc-1'},
          },
          raw: {},
        ),
      );
      expect(completedResult.endedChildSessionIds, ['copilot-task:tc-1']);

      final rootAfterComplete = bridge.transformSessionNotification(
        const AcpSessionNotification(
          sessionId: 'root-1',
          update: AcpContentChunkUpdate(
            kind: 'agent_message_chunk',
            content: AcpTextContent(' the'),
          ),
        ),
      );
      expect(rootAfterComplete.sessionId, 'root-1');

      // Even structural _meta stops rewriting once the subagent has ended.
      final staleMetaChunk = bridge.transformSessionNotification(
        const AcpSessionNotification(
          sessionId: 'root-1',
          update: AcpContentChunkUpdate(
            kind: 'agent_message_chunk',
            content: AcpTextContent('Late chunk'),
            meta: {
              'github.com/copilot': {'parentToolCallId': 'tc-1'},
            },
          ),
        ),
      );
      expect(staleMetaChunk.sessionId, 'root-1');
    });

    test('replayed Fusion decisions do not announce a live pick', () {
      final result = AcpCopilotEventBridge().handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root',
            'type': 'session.fusion_resolved',
            'data': {'primaryModel': 'gpt-6-luna'},
          },
          raw: {},
          isReplay: true,
        ),
      );
      expect(result.fusionModelId, isNull);
    });

    test('detects Copilot dead-session -32603 errors', () {
      expect(
        AcpCopilotEventBridge.isDeadSessionError(
          const AcpRemoteException(
            code: -32603,
            message: 'Internal error',
            data: {
              'details':
                  'session event delivery failed: session not found: abc',
            },
          ),
        ),
        isTrue,
      );
      expect(
        AcpCopilotEventBridge.isDeadSessionError(
          const AcpRemoteException(
            code: -32603,
            message: 'session lock unavailable during is_session_generation_current: acquisition timed out',
          ),
        ),
        isTrue,
      );
      expect(
        AcpCopilotEventBridge.isDeadSessionError(
          const AcpRemoteException(code: -32602, message: 'Invalid params'),
        ),
        isFalse,
      );
    });
  });

  group(
    'Item 3 — Provider Quirks (Elicitation, Antigravity, Mistral Vibe)',
    () {
      test('links generic __other/_other, OpenCode qN_custom, Antigravity qN_other, and sorts q1..q10', () {
        final generic = AcpElicitationSchema.parse(const {
          'type': 'object',
          'properties': {
            'runtime': {
              'type': 'string',
              'enum': ['node', 'deno'],
            },
            'runtime__other': {'type': 'string'},
            'db': {
              'type': 'string',
              'enum': ['pg', 'sqlite'],
            },
            'db_other': {'type': 'string'},
            'requiredChoice': {
              'type': 'string',
              'enum': ['a', 'b'],
            },
            'requiredChoice_other': {'type': 'string'},
          },
          'required': ['requiredChoice'],
        });
        final byName = {for (final f in generic.fields) f.name: f};
        expect(
          (byName['runtime__other']! as AcpStringElicitationField).companionOf,
          'runtime',
        );
        expect(
          (byName['db_other']! as AcpStringElicitationField).companionOf,
          'db',
        );
        expect(
          (byName['requiredChoice_other']! as AcpStringElicitationField)
              .companionOf,
          isNull,
        );

        final opencode = AcpElicitationSchema.parse(const {
          'type': 'object',
          'properties': {
            'q10': {
              'type': 'string',
              'oneOf': [
                {'const': 'yes', 'title': 'Yes'},
              ],
            },
            'q10_custom': {
              'type': 'string',
              'description': 'Add your own answer',
            },
            'q2': {
              'type': 'string',
              'oneOf': [
                {'const': 'fast', 'title': 'Fast'},
              ],
            },
            'q2_custom': {
              'type': 'string',
              'description': 'Type your own answer',
            },
            'q1': {
              'type': 'string',
              'oneOf': [
                {'const': 'a', 'title': 'A'},
              ],
            },
          },
          'required': ['q1', 'q2'],
        });
        expect(opencode.fields.map((f) => f.name), [
          'q1',
          'q2',
          'q2_custom',
          'q10',
          'q10_custom',
        ]);
        expect(
          (opencode.fields[2] as AcpStringElicitationField).companionOf,
          'q2',
        );
        expect(
          (opencode.fields[4] as AcpStringElicitationField).companionOf,
          'q10',
        );

        final antigravity = AcpElicitationSchema.parse(const {
          'type': 'object',
          'properties': {
            'q2': {
              'type': 'array',
              'items': {
                'type': 'string',
                'enum': ['ios', 'android'],
              },
            },
            'q2_other': {'type': 'string', 'title': 'Other'},
            'q1': {
              'type': 'array',
              'items': {
                'type': 'string',
                'enum': ['unit', 'widget'],
              },
            },
            'q1_other': {'type': 'string', 'title': 'Other'},
          },
        });
        expect(antigravity.fields.map((f) => f.name), [
          'q1',
          'q1_other',
          'q2',
          'q2_other',
        ]);
        expect(
          (antigravity.fields[1] as AcpStringElicitationField).companionOf,
          'q1',
        );
        expect(
          (antigravity.fields[3] as AcpStringElicitationField).companionOf,
          'q2',
        );
      });
    },
  );

  group('Item 4 — Post-Settle Continuations (BackgroundWorkTracker)', () {
    test('keeps agentTurn alive on tool_call_update, plan_update, pending requests, Copilot signals, and v2 state_update', () {
      var now = DateTime(2026, 12, 1, 12);
      final timers = <_ManualTimer>[];
      var expirations = 0;
      final tracker = AcpBackgroundWorkTracker(
        clock: () => now,
        onExpired: () => expirations++,
        timer: (delay, callback) {
          final t = _ManualTimer(delay, callback);
          timers.add(t);
          return t;
        },
      );

      void elapse(Duration d) {
        now = now.add(d);
        timers.where((t) => t.isActive).lastOrNull?.fire();
      }

      expect(
        tracker.observe(
          scope: null,
          sessionId: 's1',
          update: AcpActivityUpdate(const {
            'sessionUpdate': 'plan_update',
            'plan': {'type': 'markdown', 'planId': 'p1', 'content': 'Step 1'},
          }),
          promptOpen: false,
        ),
        isTrue,
      );
      expect(tracker.state.agentTurn, isTrue);

      now = now.add(const Duration(seconds: 5));
      tracker.observe(
        scope: null,
        sessionId: 's1',
        update: const AcpToolCallUpdate(
          toolCallId: 'c1',
          status: AcpToolStatus.completed,
        ),
        promptOpen: false,
      );
      expect(
        timers.where((t) => t.isActive).last.delay,
        const Duration(seconds: 8),
      );

      tracker.setPendingCapabilityRequests(hasPending: true, promptOpen: false);
      expect(timers.where((t) => t.isActive), isEmpty);
      now = now.add(const Duration(seconds: 60));
      expect(tracker.state.agentTurn, isTrue);

      tracker.setPendingCapabilityRequests(
        hasPending: false,
        promptOpen: false,
      );
      expect(tracker.state.agentTurn, isTrue);
      expect(
        timers.where((t) => t.isActive).last.delay,
        const Duration(seconds: 8),
      );
      elapse(const Duration(seconds: 8));
      expect(tracker.state.agentTurn, isFalse);
      expect(expirations, 1);

      expect(
        tracker.observeForegroundSignal(running: true, promptOpen: false),
        isTrue,
      );
      expect(tracker.state.agentTurn, isTrue);
      expect(
        tracker.observeForegroundSignal(running: false, promptOpen: false),
        isTrue,
      );
      expect(tracker.state.agentTurn, isFalse);

      expect(
        tracker.observe(
          scope: null,
          sessionId: 's1',
          update: const AcpStateUpdate(
            state: AcpSessionExecutionState.requiresAction,
          ),
          promptOpen: false,
        ),
        isTrue,
      );
      expect(tracker.state.agentTurn, isTrue);
      expect(
        tracker.observe(
          scope: null,
          sessionId: 's1',
          update: const AcpStateUpdate(state: AcpSessionExecutionState.idle),
          promptOpen: false,
        ),
        isTrue,
      );
      expect(tracker.state.agentTurn, isFalse);
    });
  });

  group('Item 6c & 6d — Session Page Cache and env_var Auth', () {
    test('AcpSessionPageCache slices >256 pages, validates cwd/TTL, avoids prefix collisions, and forgets deleted sessions', () async {
      var now = DateTime(2026, 12, 1, 12);
      var tokenSeq = 0;
      final cache = AcpSessionPageCache(
        clock: () => now,
        tokenFactory: () => 'tok-${++tokenSeq}',
      );

      final allSessions = [
        for (var i = 0; i < 300; i++)
          AcpSessionInfo(sessionId: 'sess-$i', cwd: '/repo'),
      ];
      var agentCalls = 0;
      Future<AcpSessionListResult> fetchFromAgent({
        String? cwd,
        String? cursor,
      }) async {
        agentCalls++;
        if (cursor == 'monkeyssh-sessions-opaque-agent-cursor') {
          return const AcpSessionListResult(
            sessions: [AcpSessionInfo(sessionId: 'from-agent', cwd: '/repo')],
          );
        }
        return AcpSessionListResult(
          sessions: allSessions,
          nextCursor: 'agent-page-2',
          extensions: const {'longNextCursor': 'huge'},
        );
      }

      final page1 = await cache.fetchPage(
        cwd: '/repo',
        cursor: null,
        fetchFromAgent: fetchFromAgent,
      );
      expect(agentCalls, 1);
      expect(page1.sessions, hasLength(256));
      expect(page1.nextCursor, 'monkeyssh-sessions-tok-1');
      expect(page1.extensions.containsKey('longNextCursor'), isFalse);

      final opaquePage = await cache.fetchPage(
        cwd: '/repo',
        cursor: 'monkeyssh-sessions-opaque-agent-cursor',
        fetchFromAgent: fetchFromAgent,
      );
      expect(agentCalls, 2);
      expect(opaquePage.sessions.single.sessionId, 'from-agent');

      cache.forgetSession('sess-260');

      final page2 = await cache.fetchPage(
        cwd: '/repo',
        cursor: page1.nextCursor,
        fetchFromAgent: fetchFromAgent,
      );
      expect(agentCalls, 2);
      expect(page2.sessions, hasLength(43));
      expect(page2.sessions.any((s) => s.sessionId == 'sess-260'), isFalse);
      expect(page2.nextCursor, 'agent-page-2');

      final p3 = await cache.fetchPage(
        cwd: '/repo',
        cursor: null,
        fetchFromAgent: fetchFromAgent,
      );
      await expectLater(
        () => cache.fetchPage(
          cwd: '/other-repo',
          cursor: p3.nextCursor,
          fetchFromAgent: fetchFromAgent,
        ),
        throwsA(isA<AcpSessionListExpiredException>()),
      );

      final p4 = await cache.fetchPage(
        cwd: '/repo',
        cursor: null,
        fetchFromAgent: fetchFromAgent,
      );
      now = now.add(const Duration(minutes: 11));
      await expectLater(
        () => cache.fetchPage(
          cwd: '/repo',
          cursor: p4.nextCursor,
          fetchFromAgent: fetchFromAgent,
        ),
        throwsA(isA<AcpSessionListExpiredException>()),
      );
    });

    test('env_var auth is never usable for authenticate() but is displayable when vars are present', () {
      const envMethodWithVars = AcpAuthMethod(
        id: 'openai-api-key',
        name: 'OpenAI API Key',
        type: AcpAuthMethod.envVarType,
        vars: [AcpAuthEnvVar(name: 'OPENAI_API_KEY')],
        link: 'https://platform.openai.com/api-keys',
      );
      const envMethodEmpty = AcpAuthMethod(
        id: 'empty-env',
        name: 'Empty Env',
        type: AcpAuthMethod.envVarType,
      );
      const agentMethod = AcpAuthMethod(id: 'oauth', name: 'OAuth');

      expect(isUsableAcpAuthMethod(envMethodWithVars), isFalse);
      expect(isEnvVarGuidanceAuthMethod(envMethodWithVars), isTrue);
      expect(isEnvVarGuidanceAuthMethod(envMethodEmpty), isFalse);
      expect(
        usableAcpAuthMethods([envMethodWithVars, envMethodEmpty, agentMethod])
            .map((m) => m.id),
        ['oauth'],
      );
      expect(
        displayableAcpAuthMethods([
          envMethodWithVars,
          envMethodEmpty,
          agentMethod,
        ]).map((m) => m.id),
        ['openai-api-key', 'oauth'],
      );
    });
  });

  group('Item 8 — MCP-over-ACP Wiring in AcpClientCapabilityService', () {
    test('routes mcp/message (Rev 1 & Rev 2), mcp/connect, mcp/disconnect, and notifications; omits from unattendedCapabilities', () async {
      final transport = _DirectTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final registry = AcpPendingRequestRegistry();
      final service = AcpClientCapabilityService(
        fileSystem: null,
        terminalExecutor: null,
        allowedRoots: const ['/workspace'],
        registry: registry,
      )..attach(client);

      expect(service.unattendedCapabilities.meta.containsKey('mcp'), isFalse);
      expect(
        service.unattendedCapabilities.extensions.containsKey('mcp'),
        isFalse,
      );

      final receivedNotifs = <AcpMcpIncomingNotification>[];
      service.mcpBridge.registerServer(
        'local-tools',
        AcpMcpFunctionServerHandler(
          onRequest: (req) async {
            await req.sendNotification?.call(
              'notifications/progress',
              params: const {'progress': 1},
            );
            return AcpMcpMessageResult({'echo': req.method});
          },
          onNotification: (notif) async => receivedNotifs.add(notif),
        ),
      );

      transport.sendRequest('mcp-r1', 'mcp/message', {
        'serverId': 'local-tools',
        'requestId': 'req-1',
        'sessionId': 's1',
        'method': 'tools/list',
      });
      await _settle();
      expect(transport.responseFor('mcp-r1')?['result'], {
        'result': {'echo': 'tools/list'},
      });
      expect(
        transport.sentMessages.any(
          (m) =>
              m['method'] == 'mcp/message' &&
              (m['params'] as Map?)?['method'] == 'notifications/progress',
        ),
        isTrue,
      );

      transport.sendRequest('mcp-conn', 'mcp/connect', {
        'serverId': 'local-tools',
      });
      await _settle();
      final connId =
          (transport.responseFor('mcp-conn')?['result']
                  as Map?)?['connectionId']
              as String?;
      expect(connId, isNotNull);

      transport
        ..sendRequest('mcp-r2', 'mcp/message', {
          'connectionId': connId,
          'method': 'tools/call',
        })
        ..sendNotification('mcp/message', {
          'connectionId': connId,
          'method': 'notifications/cancelled',
        });
      await _settle();
      expect(transport.responseFor('mcp-r2')?['result'], {
        'echo': 'tools/call',
      });
      expect(receivedNotifs.map((n) => n.method), ['notifications/cancelled']);

      transport.sendRequest('mcp-disc', 'mcp/disconnect', {
        'connectionId': connId,
      });
      await _settle();
      expect(transport.responseFor('mcp-disc')?['result'], isA<Map>());

      await service.close();
      await client.close();
    });
  });

  group('Manager Integration — Items 2, 3, 4, 6b, 7', () {
    group('Copilot Fusion', () {
      late _ScriptedAcpServer server;
      late Object promptId;
      late AcpSessionManager manager;
      late AcpSessionKey key;
      late DateTime now;

      setUp(() async {
        now = DateTime.utc(2026);
        manager = AcpSessionManager(
          clock: () => now,
          connector: _FakeConnector(
            serverFactory: (_, _) => server = _ScriptedAcpServer(
              onRequest: (_, id, method, _) {
                switch (method) {
                  case 'initialize':
                    return {'protocolVersion': 1, 'agentCapabilities': {}};
                  case 'session/new':
                    return {
                      'sessionId': 'root',
                      'configOptions': [
                        {
                          'id': 'model',
                          'type': 'select',
                          'name': 'Model',
                          'category': 'model',
                          'currentValue': 'auto',
                          'options': [
                            {'value': 'auto', 'name': 'Auto'},
                            {'value': 'gpt-6-luna', 'name': 'GPT-6 Luna'},
                          ],
                        },
                      ],
                    };
                  case 'session/prompt':
                    promptId = id;
                    return _deferResponse;
                  default:
                    return {};
                }
              },
            ),
          ),
          recentSessions: _InMemoryRecentSessions(),
          isProUnlocked: () => true,
        );
        addTearDown(manager.dispose);
        final launched = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/workspace',
        );
        key = (launched as AcpSessionLaunchStarted).key;
      });

      AcpSessionState current() => manager.state.byKeyValue(key.value)!;
      Iterable<AcpModelChangeEntry> picks() =>
          current().timeline.entries.whereType<AcpModelChangeEntry>();
      void emit(
        String type,
        AcpJsonMap data, {
        String? agentId,
        String sessionId = 'root',
        DateTime? timestamp,
      }) => server.emitNotification(kAcpCopilotSessionEventMethod, {
        'sessionId': sessionId,
        'timestamp': ?timestamp?.toIso8601String(),
        'agentId': ?agentId,
        'type': type,
        'data': data,
      });

      test('reports picks live without changing the model selection', () async {
        final first = manager.prompt(key, const [AcpTextContent('First')]);
        await _settle();
        emit('session.auto_mode_resolved', {
          'chosenModel': 'other',
        }, sessionId: 'another');
        emit('session.fusion_resolved', {
          'primaryModel': 'child',
        }, agentId: 'child-1');
        emit('session.auto_mode_resolved', {'chosenModel': ' '});
        emit('session.fusion_resolved', {'primaryModel': 'model\nforged'});
        emit('assistant.fusion_phase_started', {
          'model': 'child',
          'parentToolCallId': 'task',
        });
        emit('session.fusion_resolved', {'primaryModel': 'auto'});
        await _settle();
        expect(picks(), isEmpty);

        // CLI 1.0.126 emits both resolutions before assistant.turn_start.
        emit('session.fusion_resolved', {
          'primaryModel': 'gpt-6-luna',
          'fallbackModel': 'unused',
        });
        await _settle();
        expect(picks().single.previousModelLabel, 'Copilot Fusion');
        emit('session.auto_mode_resolved', {'chosenModel': 'gpt-6-luna'});
        emit('assistant.turn_start', {});
        await _settle();
        expect(picks().single.modelLabel, 'GPT-6 Luna');
        expect(current().activeModel?.routedModel?.label, 'GPT-6 Luna');
        expect(current().activeModel?.id, 'auto');
        expect(
          (current().configOptions.single as AcpSelectConfigOption)
              .currentValue,
          'auto',
        );

        emit('assistant.fusion_phase_started', {'model': 'gpt-6-luna'});
        emit('assistant.fusion_phase_started', {'model': 'new-model'});
        await _settle();
        expect(picks().map((p) => p.modelLabel), ['GPT-6 Luna', 'new-model']);
        emit('assistant.idle', {});
        server.respondResult(promptId, {'stopReason': 'end_turn'});
        await first;
        emit('session.auto_mode_resolved', {'chosenModel': 'late'});
        await _settle();
        expect(current().activeModel?.routedModel?.id, 'new-model');
        expect(picks(), hasLength(2));

        final second = manager.prompt(key, const [AcpTextContent('Second')]);
        await _settle();
        expect(current().activeModel?.routedModel, isNull);
        emit('session.auto_mode_resolved', {'chosenModel': 'new-model'});
        await _settle();
        expect(picks().map((p) => p.modelId), [
          'gpt-6-luna',
          'new-model',
          'new-model',
        ]);
        server.respondResult(promptId, {'stopReason': 'end_turn'});
        await second;
      });

      test(
        'matches early picks to unprompted turns and resets at idle boundaries',
        () async {
          emit('session.fusion_resolved', {'primaryModel': 'gpt-6-luna'});
          emit('session.auto_mode_resolved', {'chosenModel': 'gpt-6-luna'});
          await _settle();
          expect(picks(), isEmpty);
          emit('assistant.turn_start', {});
          await _settle();
          expect(current().activeModel?.routedModel?.label, 'GPT-6 Luna');
          expect(picks(), hasLength(1));

          // A tool follow-up can start another model call within the same run.
          emit('assistant.turn_start', {});
          emit('assistant.fusion_phase_started', {'model': 'gpt-6-luna'});
          await _settle();
          expect(picks(), hasLength(1));
          emit('assistant.idle', {});
          emit('session.auto_mode_resolved', {'chosenModel': 'gpt-6-luna'});
          emit('assistant.turn_start', {});
          await _settle();
          expect(picks(), hasLength(2));
          expect(current().activeModel?.routedModel?.id, 'gpt-6-luna');

          emit('assistant.idle', {});
          emit('session.fusion_resolved', {'primaryModel': 'stale'});
          await _settle();
          now = now.add(const Duration(minutes: 1));
          emit('assistant.fusion_phase_started', {'model': 'late-phase'});
          emit('assistant.turn_start', {});
          await _settle();
          expect(current().activeModel?.routedModel, isNull);
          expect(picks(), hasLength(2));
          emit('session.auto_mode_resolved', {'chosenModel': 'gpt-6-luna'});
          await _settle();
          expect(picks(), hasLength(3));
        },
      );

      test('a resolution from before idle cannot seed the next turn', () async {
        emit('assistant.idle', {}, timestamp: now);
        emit('session.auto_mode_resolved', {
          'chosenModel': 'late',
        }, timestamp: now.subtract(const Duration(seconds: 1)));
        emit('assistant.turn_start', {});
        await _settle();
        expect(picks(), isEmpty);
        expect(current().activeModel?.routedModel, isNull);
      });

      test(
        'a failure after agent output keeps the pick with its reply',
        () async {
          final prompt = manager.prompt(key, const [AcpTextContent('First')]);
          await _settle();
          emit('session.fusion_resolved', {'primaryModel': 'gpt-6-luna'});
          server.emitNotification('session/update', {
            'sessionId': 'root',
            'update': {
              'sessionUpdate': 'agent_message_chunk',
              'content': {'type': 'text', 'text': 'Partial reply'},
            },
          });
          await _settle();
          server.respondError(promptId, -32603, 'Interrupted');
          await expectLater(
            prompt,
            throwsA(isA<AcpPromptFailedMidTurnException>()),
          );
          expect(picks().single.modelId, 'gpt-6-luna');
          expect(current().activeModel?.routedModel?.id, 'gpt-6-luna');
        },
      );

      test('a rejected prompt rolls back just its own Fusion picks', () async {
        final accepted = manager.prompt(key, const [AcpTextContent('First')]);
        await _settle();
        emit('session.fusion_resolved', {'primaryModel': 'gpt-6-luna'});
        server.respondResult(promptId, {'stopReason': 'end_turn'});
        await accepted;
        final previous = current().activeModel;
        final previousEntries = current().timeline.entries;
        expect(picks(), hasLength(1));

        final rejected = manager.prompt(key, const [AcpTextContent('Second')]);
        await _settle();
        emit('session.fusion_resolved', {'primaryModel': 'gpt-6-luna'});
        emit('assistant.fusion_phase_started', {'model': 'new-model'});
        await _settle();
        expect(picks(), hasLength(3));
        server.respondError(promptId, -32602, 'Rejected');
        await expectLater(rejected, throwsA(isA<AcpRemoteException>()));
        expect(current().activeModel, previous);
        expect(current().timeline.entries, previousEntries);
      });
    });

    test('Copilot opt-in meta, Antigravity systemPrompt.append, Mistral retrying & -31001, and unprompted cancel/resume guard', () async {
      final diagnostics = _CapturingDiagnostics();
      late _ScriptedAcpServer activeServer;
      final connector = _FakeConnector(
        serverFactory: (bridgeId, providerId) =>
            activeServer = _ScriptedAcpServer(
              onRequest: (server, id, method, params) {
                switch (method) {
                  case 'initialize':
                    return {
                      'protocolVersion': 1,
                      'agentInfo': {'name': 'test-agent', 'version': '1.0'},
                      'agentCapabilities': {
                        'loadSession': true,
                        'sessionCapabilities': {'list': {}, 'resume': {}},
                        '_meta': {
                          'antigravity': {
                            'systemPrompt': {'append': true},
                          },
                        },
                      },
                    };
                  case 'session/new':
                    return {'sessionId': 'sess-1'};
                  case 'session/load':
                    return {};
                  case 'session/prompt':
                    throw const AcpRemoteException(
                      code: -31001,
                      message: 'Rate limited',
                    );
                  default:
                    return {};
                }
              },
            ),
      );

      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _InMemoryRecentSessions(),
        isProUnlocked: () => true,
        diagnostics: diagnostics,
      );

      final launched = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/workspace',
        workspace: AcpSessionWorkspaceOptions(
          instructions: 'Always keep diffs small.',
          mcpServerIds: const [],
        ),
      );
      expect(launched, isA<AcpSessionLaunchStarted>());
      final key = (launched as AcpSessionLaunchStarted).key;

      final clientCaps =
          activeServer.initializeParams!['clientCapabilities']! as Map;
      final copilotMeta =
          (clientCaps['_meta'] as Map?)?[kAcpCopilotNamespace] as Map?;
      expect(copilotMeta?['events'], kAcpCopilotSubscribedEvents);
      expect(
        copilotMeta?['events'],
        containsAll([
          'session.auto_mode_resolved',
          'session.fusion_resolved',
          'assistant.fusion_phase_started',
        ]),
      );

      final newSessionReq = activeServer.requestsReceived.firstWhere(
        (r) => r.method == 'session/new',
      );
      expect(newSessionReq.params.containsKey('systemPrompt'), isFalse);
      expect(
        ((newSessionReq.params['_meta'] as Map?)?['antigravity']
            as Map?)?['systemPrompt'],
        {'append': 'Always keep diffs small.'},
      );
      expect(manager.state.byKeyValue(key.value)!.warning, isNull);

      activeServer.emitNotification('_session/retrying', {
        'sessionId': 'sess-1',
        'category': 'rate_limited',
        'detail':
            '${'SECRET_TOKEN_123 retry in 5s'.padRight(238, '.')}😀 and more',
      });
      await _settle();
      final notice = manager.state.byKeyValue(key.value)!.notice;
      expect(notice, isNotNull);
      expect(notice!.severity, 'warning');
      expect(notice.title, contains('Rate limited'));
      expect(notice.description, endsWith('.…'));
      expect(
        diagnostics.entries.any(
          (e) => e.fields.values.any((v) => '$v'.contains('SECRET_TOKEN_123')),
        ),
        isFalse,
      );

      activeServer.emitNotification(kAcpCopilotSessionEventMethod, {
        'sessionId': 'sess-1',
        'type': 'assistant.turn_start',
        'data': <String, Object?>{},
      });
      await _settle();
      expect(
        manager.state.byKeyValue(key.value)!.backgroundWork.agentTurn,
        isTrue,
      );

      final blockedResume = await manager.resumeSessionInPlace(
        key,
        acpSessionId: 'sess-2',
      );
      expect(blockedResume, isA<AcpSessionLaunchFailed>());

      await manager.cancelPrompt(key);
      await _settle();
      final afterCancel = manager.state.byKeyValue(key.value)!;
      expect(afterCancel.promptStatus, AcpPromptStatus.idle);
      expect(afterCancel.backgroundWork.agentTurn, isFalse);
      expect(
        activeServer.notificationsReceived.any(
          (n) => n.method == 'session/cancel',
        ),
        isTrue,
      );

      await expectLater(
        () => manager.prompt(key, const [AcpTextContent('hi')]),
        throwsA(isA<AcpRemoteException>()),
      );
      final err = manager.state.byKeyValue(key.value)!.error;
      expect(err, isNotNull);
      expect(err!.retryable, isTrue);
      expect(err.message.toLowerCase(), contains('rate limit'));

      await manager.dispose();
    });

    test('Item 6b — v1 session/load replay-idle readiness fallback settles before hung RPC', () async {
      late _ScriptedAcpServer serverRef;
      Object? hungLoadId;
      final connector = _FakeConnector(
        serverFactory: (bridgeId, providerId) => serverRef = _ScriptedAcpServer(
          onRequest: (server, id, method, params) {
            switch (method) {
              case 'initialize':
                return {
                  'protocolVersion': 1,
                  'agentCapabilities': {'loadSession': true},
                };
              case 'session/load':
                hungLoadId = id;
                scheduleMicrotask(() {
                  server.emitNotification('session/update', {
                    'sessionId': 'stored-1',
                    'update': {
                      'sessionUpdate': 'agent_message_chunk',
                      'content': {'type': 'text', 'text': 'Replayed history'},
                    },
                  });
                });
                return _deferResponse;
              default:
                return {};
            }
          },
        ),
      );

      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _InMemoryRecentSessions(),
        isProUnlocked: () => true,
        sessionLoadReplayIdleGap: const Duration(milliseconds: 40),
      );

      final res = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        acpSessionId: 'stored-1',
        cwd: '/workspace',
      );
      expect(res, isA<AcpSessionLaunchStarted>());
      final key = (res as AcpSessionLaunchStarted).key;
      final state = manager.state.byKeyValue(key.value)!;
      expect(state.status, AcpConnectionStatus.ready);
      expect(state.timeline.entries, hasLength(1));

      serverRef.respondResult(hungLoadId!, {
        'configOptions': [
          {
            'id': 'model',
            'name': 'Model',
            'type': 'select',
            'currentValue': 'sonnet',
            'options': [
              {'value': 'sonnet', 'name': 'Sonnet'},
            ],
          },
        ],
      });
      await _settle();
      expect(
        manager.state.byKeyValue(key.value)!.configOptions.map((c) => c.id),
        ['model'],
      );

      await manager.dispose();
    });

    test('Item 7 — ACP v2 async session/prompt, state_update, v2 timeline updates, cancelToolCall, and cancelTerminal', () async {
      late _ScriptedAcpServer serverRef;
      final connector = _FakeConnector(
        serverFactory: (bridgeId, providerId) => serverRef = _ScriptedAcpServer(
          onRequest: (server, id, method, params) {
            switch (method) {
              case 'initialize':
                return {
                  'protocolVersion': 2,
                  'info': {'name': 'v2-agent', 'version': '2.0.0'},
                  'capabilities': {
                    'session': {
                      'prompt': {'image': {}},
                      'mcp': {'stdio': {}, 'acp': {}},
                    },
                  },
                };
              case 'session/new':
                return {
                  'sessionId': 'v2-sess-1',
                  'availableCommands': [
                    {
                      'type': 'command',
                      'name': 'compact',
                      'description': 'Compact context',
                    },
                  ],
                };
              case 'session/prompt':
                scheduleMicrotask(() {
                  server
                    ..emitNotification('session/update', {
                      'sessionId': 'v2-sess-1',
                      'update': {
                        'sessionUpdate': 'state_update',
                        'state': 'running',
                        'background': [
                          {'type': 'terminal', 'terminalId': 'term-1'},
                        ],
                      },
                    })
                    ..emitNotification('session/update', {
                      'sessionId': 'v2-sess-1',
                      'update': {
                        'sessionUpdate': 'agent_message',
                        'messageId': 'msg-1',
                        'content': [
                          {'type': 'text', 'text': 'Hello from v2'},
                        ],
                      },
                    })
                    ..emitNotification('session/update', {
                      'sessionId': 'v2-sess-1',
                      'update': {
                        'sessionUpdate': 'terminal_update',
                        'terminalId': 'term-1',
                        'command': 'pytest',
                        'capabilities': {'cancel': {}},
                      },
                    })
                    ..emitNotification('session/update', {
                      'sessionId': 'v2-sess-1',
                      'update': {
                        'sessionUpdate': 'terminal_output_chunk',
                        'terminalId': 'term-1',
                        'data': base64Encode(utf8.encode('1 passed\n')),
                      },
                    })
                    ..emitNotification('session/update', {
                      'sessionId': 'v2-sess-1',
                      'update': {
                        'sessionUpdate': 'state_update',
                        'state': 'idle',
                        'stopReason': 'end_turn',
                        'usage': {
                          'totalTokens': 300,
                          'inputTokens': 200,
                          'outputTokens': 100,
                        },
                        'background': <Object?>[],
                      },
                    });
                });
                return {'messageId': 'user-msg-1'};
              case 'tool_call/cancel':
              case 'terminal/cancel':
                return <String, Object?>{};
              default:
                return <String, Object?>{};
            }
          },
        ),
      );

      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _InMemoryRecentSessions(),
        isProUnlocked: () => true,
      );

      final launched = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/workspace',
      );
      expect(launched, isA<AcpSessionLaunchStarted>());
      final key = (launched as AcpSessionLaunchStarted).key;
      expect(
        manager.state
            .byKeyValue(key.value)!
            .availableCommands
            .map((c) => c.name),
        ['compact'],
      );

      final promptResult = await manager.prompt(key, const [
        AcpTextContent('Run tests'),
      ]);
      expect(promptResult.stopReason, AcpStopReason.endTurn);
      expect(promptResult.usage?.totalTokens, 300);

      final settled = manager.state.byKeyValue(key.value)!;
      expect(settled.promptStatus, AcpPromptStatus.idle);
      expect(settled.lastTurnUsage?.totalTokens, 300);
      expect(settled.timeline.terminals['term-1']?.output, '1 passed\n');
      expect(settled.timeline.terminals['term-1']?.canCancel, isTrue);

      await manager.cancelToolCall(key, 'call-9');
      await manager.cancelTerminal(key, 'term-1');
      expect(
        serverRef.requestsReceived.any(
          (r) =>
              r.method == 'tool_call/cancel' &&
              r.params['toolCallId'] == 'call-9',
        ),
        isTrue,
      );
      expect(
        serverRef.requestsReceived.any(
          (r) =>
              r.method == 'terminal/cancel' &&
              r.params['terminalId'] == 'term-1',
        ),
        isTrue,
      );

      await manager.dispose();
    });

    test('a finished prompt is idle even while its last updates are applied', () async {
      // Enough updates that the session applies them over several turns of the
      // event loop, and the turn ends in between.
      const messages = 60;
      String line(Map<String, Object?> update) =>
          '${jsonEncode(<String, Object?>{
            'jsonrpc': '2.0',
            'method': 'session/update',
            'params': {'sessionId': 'v2-sess-1', 'update': update},
          })}\n';
      // One read from the network can hold all of them.
      final burst = [
        line({'sessionUpdate': 'state_update', 'state': 'running'}),
        for (var index = 0; index < messages; index++)
          line({
            'sessionUpdate': 'agent_message',
            'messageId': 'msg-$index',
            'content': [
              {'type': 'text', 'text': 'Step $index'},
            ],
          }),
        line({
          'sessionUpdate': 'state_update',
          'state': 'idle',
          'stopReason': 'end_turn',
        }),
      ].join();
      final connector = _FakeConnector(
        serverFactory: (bridgeId, providerId) => _ScriptedAcpServer(
          onRequest: (server, id, method, params) {
            switch (method) {
              case 'initialize':
                return {
                  'protocolVersion': 2,
                  'info': {'name': 'v2-agent', 'version': '2.0.0'},
                  'capabilities': {'session': <String, Object?>{}},
                };
              case 'session/new':
                return {'sessionId': 'v2-sess-1'};
              case 'session/prompt':
                Timer.run(
                  () => server._incomingToClient.add(utf8.encode(burst)),
                );
                return {'messageId': 'user-msg-1'};
              default:
                return <String, Object?>{};
            }
          },
        ),
      );
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _InMemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);
      final launched = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/workspace',
      );
      final key = (launched as AcpSessionLaunchStarted).key;

      await manager.prompt(key, const [AcpTextContent('Run tests')]);

      final settled = manager.state.byKeyValue(key.value)!;
      expect(settled.promptStatus, AcpPromptStatus.idle);
      expect(
        settled.timeline.entries.whereType<AcpMessageEntry>().where(
          (entry) => entry.messageId?.startsWith('msg-') ?? false,
        ),
        hasLength(messages),
      );
    });

    test('Review fixes — UUID idempotency keys, sanitized retry diagnostics, and preserved permissionPolicy on start/resume/reconnect', () async {
      final diagnostics = _CapturingDiagnostics();
      late _ScriptedAcpServer activeServer;
      final promptIdempotencyKeys = <String>[];

      final connector = _FakeConnector(
        serverFactory: (bridgeId, providerId) =>
            activeServer = _ScriptedAcpServer(
              onRequest: (server, id, method, params) {
                switch (method) {
                  case 'initialize':
                    return {
                      'protocolVersion': 2,
                      'info': {'name': 'v2-agent', 'version': '2.0.0'},
                      'capabilities': {
                        'session': {'load': {}, 'resume': {}},
                      },
                    };
                  case 'session/new':
                    return {'sessionId': 'sess-uuid'};
                  case 'session/load':
                  case 'session/resume':
                    return {'sessionId': 'sess-uuid'};
                  case 'session/prompt':
                    final key = params['idempotencyKey'] as String?;
                    if (key != null) promptIdempotencyKeys.add(key);
                    scheduleMicrotask(() {
                      server.emitNotification('session/update', {
                        'sessionId': 'sess-uuid',
                        'update': {
                          'sessionUpdate': 'state_update',
                          'state': 'idle',
                          'stopReason': 'end_turn',
                        },
                      });
                    });
                    return {
                      'messageId': 'srv-msg-${promptIdempotencyKeys.length}',
                    };
                  default:
                    return <String, Object?>{};
                }
              },
            ),
      );

      final managerA = AcpSessionManager(
        connector: connector,
        recentSessions: _InMemoryRecentSessions(),
        isProUnlocked: () => true,
        diagnostics: diagnostics,
      );
      final started = await managerA.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/workspace',
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      );
      final keyA = (started as AcpSessionLaunchStarted).key;
      expect(
        managerA.state.byKeyValue(keyA.value)!.permissionPolicy,
        AcpPermissionPolicy.autoAcceptEdits,
      );

      // Sanitized _session/retrying category in diagnostics (never raw string).
      activeServer.emitNotification('_session/retrying', {
        'sessionId': 'sess-uuid',
        'category': 'https://secret:token@internal.host/retry',
        'detail': 'PRIVATE_DETAIL',
      });
      await _settle();
      final retryLogs = diagnostics.entries
          .where((e) => e.event == 'agent_retrying')
          .toList();
      expect(retryLogs, hasLength(1));
      expect(retryLogs.single.fields['category'], 'unknown');
      expect(
        diagnostics.entries.any(
          (e) => e.fields.values.any((v) => '$v'.contains('secret')),
        ),
        isFalse,
      );

      await managerA.prompt(keyA, const [AcpTextContent('First prompt')]);

      // A fresh client manager reopening the session must allocate a distinct
      // UUID v4 idempotency key (never process-local monkeyssh-user-0).
      final managerB = AcpSessionManager(
        connector: connector,
        recentSessions: _InMemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      final resumed = await managerB.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        acpSessionId: 'sess-uuid',
        cwd: '/workspace',
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      );
      final keyB = (resumed as AcpSessionLaunchStarted).key;
      expect(
        managerB.state.byKeyValue(keyB.value)!.permissionPolicy,
        AcpPermissionPolicy.autoAcceptEdits,
      );
      await managerB.prompt(keyB, const [AcpTextContent('Second prompt')]);

      // Reconnect also preserves explicit autoAcceptEdits policy.
      final reconnected = await managerB.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        bridgeId: 'bridge-99',
        acpSessionId: 'sess-uuid',
        cwd: '/workspace',
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      );
      final keyC = (reconnected as AcpSessionLaunchStarted).key;
      expect(
        managerB.state.byKeyValue(keyC.value)!.permissionPolicy,
        AcpPermissionPolicy.autoAcceptEdits,
      );

      final uuidV4Pattern = RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      );
      expect(promptIdempotencyKeys, hasLength(2));
      expect(promptIdempotencyKeys[0], matches(uuidV4Pattern));
      expect(promptIdempotencyKeys[1], matches(uuidV4Pattern));
      expect(promptIdempotencyKeys[0], isNot(promptIdempotencyKeys[1]));
      expect(promptIdempotencyKeys[0], isNot(startsWith('monkeyssh-user-')));

      await managerA.dispose();
      await managerB.dispose();
    });

    test('Review fixes — v2 unrelated idle guard, early error without uncaught zone error, messageId correlation, and scoped unprompted cancel', () async {
      final uncaughtErrors = await collectUncaughtErrors(() async {
        late _ScriptedAcpServer serverRef;
        Object? pendingPromptId;
        var promptCallCount = 0;

        final connector = _FakeConnector(
          serverFactory: (bridgeId, providerId) =>
              serverRef = _ScriptedAcpServer(
                onRequest: (server, id, method, params) {
                  switch (method) {
                    case 'initialize':
                      return {
                        'protocolVersion': 2,
                        'info': {'name': 'v2-agent', 'version': '2.0.0'},
                        'capabilities': {'session': {}},
                      };
                    case 'session/new':
                      return {'sessionId': 'v2-edge'};
                    case 'session/prompt':
                      promptCallCount++;
                      pendingPromptId = id;
                      return _deferResponse;
                    default:
                      return <String, Object?>{};
                  }
                },
              ),
        );

        final manager = AcpSessionManager(
          connector: connector,
          recentSessions: _InMemoryRecentSessions(),
          isProUnlocked: () => true,
        );
        final started = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/workspace',
        );
        final key = (started as AcpSessionLaunchStarted).key;

        // 1. Unrelated idle from prior foreground work does NOT prematurely
        // complete a newly dispatched prompt awaiting insertion!
        serverRef.emitNotification('session/update', {
          'sessionId': 'v2-edge',
          'update': {'sessionUpdate': 'state_update', 'state': 'running'},
        });
        await _settle();

        var prompt1Done = false;
        final prompt1Future = manager
            .prompt(key, const [AcpTextContent('Queued while running')])
            .whenComplete(() => prompt1Done = true);
        await _settle();
        expect(promptCallCount, 1);

        // Prior foreground work ends before our prompt is acknowledged.
        serverRef.emitNotification('session/update', {
          'sessionId': 'v2-edge',
          'update': {
            'sessionUpdate': 'state_update',
            'state': 'idle',
            'stopReason': 'end_turn',
          },
        });
        await _settle();

        // Provider now acknowledges insertion with messageId 'srv-1'.
        serverRef.respondResult(pendingPromptId!, {'messageId': 'srv-1'});
        await _settle();
        // Must STILL be running (not settled by the prior foreground idle!).
        expect(prompt1Done, isFalse);

        // Echo + replacement user_message for 'srv-1' must update in place
        // without creating a duplicate row.
        serverRef
          ..emitNotification('session/update', {
            'sessionId': 'v2-edge',
            'update': {
              'sessionUpdate': 'user_message',
              'messageId': 'srv-1',
              'content': [
                {'type': 'text', 'text': 'Queued while running'},
              ],
            },
          })
          ..emitNotification('session/update', {
            'sessionId': 'v2-edge',
            'update': {
              'sessionUpdate': 'user_message',
              'messageId': 'srv-1',
              'content': [
                {'type': 'text', 'text': 'Queued while running (normalized)'},
              ],
            },
          })
          ..emitNotification('session/update', {
            'sessionId': 'v2-edge',
            'update': {
              'sessionUpdate': 'state_update',
              'state': 'idle',
              'stopReason': 'end_turn',
            },
          });
        final result1 = await prompt1Future;
        expect(result1.stopReason, AcpStopReason.endTurn);
        final userRowsAfter1 = manager.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpMessageEntry>()
            .where((e) => e.role == AcpMessageRole.user)
            .toList();
        expect(userRowsAfter1, hasLength(1));
        expect(
          (userRowsAfter1.single.content.single as AcpTextContent).text,
          'Queued while running (normalized)',
        );

        // 2. Echo arriving BEFORE ack + later replacement still reconciles
        // into a single user row without duplication.
        final prompt2Future = manager.prompt(key, const [
          AcpTextContent('Echo before ack'),
        ]);
        await _settle();
        expect(promptCallCount, 2);
        serverRef.emitNotification('session/update', {
          'sessionId': 'v2-edge',
          'update': {
            'sessionUpdate': 'user_message',
            'messageId': 'srv-2',
            'content': [
              {'type': 'text', 'text': 'Echo before ack'},
            ],
          },
        });
        await _settle();
        serverRef
          ..respondResult(pendingPromptId!, {'messageId': 'srv-2'})
          ..emitNotification('session/update', {
            'sessionId': 'v2-edge',
            'update': {
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'Echo before ack (edited)'},
              ],
            },
          })
          ..emitNotification('session/update', {
            'sessionId': 'v2-edge',
            'update': {
              'sessionUpdate': 'state_update',
              'state': 'idle',
              'stopReason': 'end_turn',
            },
          });
        await prompt2Future;
        final userRowsAfter2 = manager.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpMessageEntry>()
            .where((e) => e.role == AcpMessageRole.user)
            .toList();
        expect(userRowsAfter2, hasLength(2));
        expect(
          (userRowsAfter2.last.content.single as AcpTextContent).text,
          'Echo before ack (edited)',
        );

        // 3. Early turn error (idle with stopReason: error before ack) NEVER
        // triggers an uncaught Future error and surfaces cleanly to caller!
        final prompt3Future = manager.prompt(key, const [
          AcpTextContent('Early error turn'),
        ]);
        await _settle();
        expect(promptCallCount, 3);
        serverRef.emitNotification('session/update', {
          'sessionId': 'v2-edge',
          'update': {
            'sessionUpdate': 'state_update',
            'state': 'idle',
            'stopReason': 'error',
            'error': {'code': -32000, 'message': 'Model overloaded'},
          },
        });
        await _settle();
        serverRef.respondResult(pendingPromptId!, {'messageId': 'srv-3'});
        await expectLater(
          prompt3Future,
          throwsA(
            isA<AcpRemoteException>().having((e) => e.code, 'code', -32000),
          ),
        );

        // 4. Scoped unprompted cancel does NOT blindly cancel unrelated
        // pending capability requests!
        serverRef
          ..emitNotification('session/update', {
            'sessionId': 'v2-edge',
            'update': {'sessionUpdate': 'state_update', 'state': 'running'},
          })
          ..emitRequest('bg-perm-1', 'session/request_permission', {
            'sessionId': 'v2-edge',
            'title': 'Independent background approval',
            'subject': {
              'type': 'command',
              'command': 'make build',
              'cwd': '/workspace',
            },
            'options': [
              {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
            ],
          });
        await _settle();
        expect(
          manager.state.byKeyValue(key.value)!.pendingPermissions,
          hasLength(1),
        );

        await manager.cancelPrompt(key);
        await _settle();
        expect(
          manager.state.byKeyValue(key.value)!.backgroundWork.agentTurn,
          isFalse,
        );
        // The independent pending permission must still be awaiting user
        // decision (not cancelled by cancelPrompt!).
        expect(
          manager.state.byKeyValue(key.value)!.pendingPermissions,
          hasLength(1),
        );
        expect(
          serverRef.responsesReceived.any((r) => r['id'] == 'bg-perm-1'),
          isFalse,
        );

        await manager.dispose();
      });
      expect(uncaughtErrors, isEmpty);
    });

    test('Review fixes — v1 session/load replay-idle keeps late replay historical and holds prompts until load RPC settles', () async {
      late _ScriptedAcpServer serverRef;
      Object? hungLoadId;
      var promptRequests = 0;

      final connector = _FakeConnector(
        serverFactory: (bridgeId, providerId) => serverRef = _ScriptedAcpServer(
          onRequest: (server, id, method, params) {
            switch (method) {
              case 'initialize':
                return {
                  'protocolVersion': 1,
                  'agentCapabilities': {'loadSession': true},
                };
              case 'session/load':
                hungLoadId = id;
                scheduleMicrotask(() {
                  server.emitNotification('session/update', {
                    'sessionId': 'stored-m4',
                    'update': {
                      'sessionUpdate': 'agent_message_chunk',
                      'content': {'type': 'text', 'text': 'First replay chunk'},
                    },
                  });
                });
                return _deferResponse;
              case 'session/prompt':
                promptRequests++;
                return {'stopReason': 'end_turn'};
              default:
                return <String, Object?>{};
            }
          },
        ),
      );

      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _InMemoryRecentSessions(),
        isProUnlocked: () => true,
        sessionLoadReplayIdleGap: const Duration(milliseconds: 40),
      );

      final res = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        acpSessionId: 'stored-m4',
        cwd: '/workspace',
      );
      final key = (res as AcpSessionLaunchStarted).key;
      expect(
        manager.state.byKeyValue(key.value)!.status,
        AcpConnectionStatus.ready,
      );

      // Late history replay arrives while session/load RPC is STILL in flight:
      // it must stay historical (no phantom agentTurn, no liveTools, no startedAt).
      serverRef
        ..emitNotification('session/update', {
          'sessionId': 'stored-m4',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': ' — late replay'},
          },
        })
        ..emitNotification('session/update', {
          'sessionId': 'stored-m4',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'hist-tool-1',
            'title': 'Historical tool',
            'status': 'in_progress',
          },
        });
      await _settle();

      final midLoad = manager.state.byKeyValue(key.value)!;
      expect(midLoad.backgroundWork.agentTurn, isFalse);
      expect(midLoad.liveTools, isEmpty);
      expect(
        midLoad.timeline.entries.whereType<AcpMessageEntry>().every(
          (e) => e.startedAt == null,
        ),
        isTrue,
      );

      // Sending a prompt while session/load is still active must hold dispatch
      // instead of racing session/prompt against session/load.
      final promptFuture = manager.prompt(key, const [
        AcpTextContent('After load'),
      ]);
      await _settle();
      expect(promptRequests, 0);

      // Once session/load RPC finally resolves, the held prompt dispatches!
      serverRef.respondResult(hungLoadId!, const <String, Object?>{});
      final promptResult = await promptFuture;
      expect(promptRequests, 1);
      expect(promptResult.stopReason, AcpStopReason.endTurn);

      await manager.dispose();
    });
  });
}
