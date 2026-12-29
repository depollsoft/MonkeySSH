// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_client_capability_service.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';

Future<void> _settle([int rounds = 6]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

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

final class _ControlledFileSystem implements AcpRemoteFileSystem {
  final Map<String, String> canonicalPaths = <String, String>{};
  final Map<String, String> canonicalWritePaths = <String, String>{};
  Completer<void>? existingCanonicalGate;
  Completer<void>? existingCanonicalStarted;
  Completer<void>? writeCanonicalGate;
  Completer<void>? writeCanonicalStarted;
  final List<String> writtenPaths = <String>[];

  @override
  Future<String> canonicalizeExistingPath(String path) async {
    final started = existingCanonicalStarted;
    if (started != null && !started.isCompleted) {
      started.complete();
    }
    final gate = existingCanonicalGate;
    if (gate != null) {
      await gate.future;
    }
    return canonicalPaths[path] ?? path;
  }

  @override
  Future<String> canonicalizeWritePath(String path) async {
    final started = writeCanonicalStarted;
    if (started != null && !started.isCompleted) {
      started.complete();
    }
    final gate = writeCanonicalGate;
    if (gate != null) {
      await gate.future;
    }
    return canonicalWritePaths[path] ?? canonicalPaths[path] ?? path;
  }

  @override
  Future<Uint8List> read(String path, {required int maxBytes}) async =>
      Uint8List(0);

  @override
  Future<void> write(String path, Uint8List bytes) async {
    writtenPaths.add(path);
  }
}

final class _FakeRealpathSftp extends Fake implements SftpClient {
  _FakeRealpathSftp({required this.existingRealpaths});

  final Map<String, String> existingRealpaths;

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    if (existingRealpaths.containsKey(path)) return SftpFileAttrs();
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

void main() {
  group('Finding 1 — Drop allow_always fallback', () {
    test('selectAutoApproveOption selects allow_once only and returns null when absent', () {
      const alwaysOnly = [
        AcpPermissionOption(
          id: 'always',
          name: 'Always allow',
          kind: AcpPermissionOptionKind.allowAlways,
        ),
        AcpPermissionOption(
          id: 'reject',
          name: 'Reject',
          kind: AcpPermissionOptionKind.rejectOnce,
        ),
      ];
      expect(
        AcpPermissionPolicyEvaluator.selectAutoApproveOption(alwaysOnly),
        isNull,
      );

      const withOnce = [
        AcpPermissionOption(
          id: 'always',
          name: 'Always allow',
          kind: AcpPermissionOptionKind.allowAlways,
        ),
        AcpPermissionOption(
          id: 'once',
          name: 'Allow once',
          kind: AcpPermissionOptionKind.allowOnce,
        ),
      ];
      expect(
        AcpPermissionPolicyEvaluator.selectAutoApproveOption(withOnce)?.id,
        'once',
      );
    });

    test('evaluatePermissionRequest prompts when only allow_always is offered under both autoAcceptEdits and yolo', () async {
      const req = AcpPermissionRequest(
        sessionId: 's1',
        toolCall: AcpToolCallUpdate(
          toolCallId: 'edit-1',
          toolKind: AcpToolKind.edit,
          locations: [AcpToolLocation(path: '/workspace/a.dart')],
        ),
        options: [
          AcpPermissionOption(
            id: 'always',
            name: 'Always',
            kind: AcpPermissionOptionKind.allowAlways,
          ),
        ],
      );

      for (final policy in const [
        AcpPermissionPolicy.autoAcceptEdits,
        AcpPermissionPolicy.yolo,
      ]) {
        final decision =
            await AcpPermissionPolicyEvaluator.evaluatePermissionRequest(
              policy: policy,
              request: req,
              isPathWithinWorkspace: (_) async => true,
            );
        expect(decision.autoApprove, isFalse, reason: 'policy=$policy');
        expect(decision.selectedOption, isNull, reason: 'policy=$policy');
      }
    });
  });

  group('Finding 2 — Bounded evicted-ID LRU, session cap, and incremental content chunks', () {
    test('fresh calls after maxTrackedCalls still work while evicted IDs stay fail-closed until evicted LRU overflows', () {
      final tracker =
          AcpToolCallPathTracker(maxTrackedCalls: 2, maxEvictedToolCallIds: 3)
            ..observe(
              's1',
              const AcpToolCallUpdate(
                toolCallId: 'call-1',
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

      // call-1 was evicted into the bounded evicted-ID set -> fail-closed.
      expect(tracker.lookup('s1', 'call-1')?.pathsUnknown, isTrue);

      // Brand-new call-4 after eviction still tracks cleanly (no session poison!).
      tracker.observe(
        's1',
        const AcpToolCallUpdate(
          toolCallId: 'call-4',
          isInitial: true,
          toolKind: AcpToolKind.edit,
          locations: [AcpToolLocation(path: '/workspace/c.dart')],
        ),
      );
      final call4 = tracker.lookup('s1', 'call-4');
      expect(call4, isNotNull);
      expect(call4!.pathsUnknown, isFalse);
      expect(call4.changedPaths, ['/workspace/c.dart']);

      // Reappearing evicted call-1 stays fail-closed even with a clean update.
      tracker.observe(
        's1',
        const AcpToolCallUpdate(
          toolCallId: 'call-1',
          toolKind: AcpToolKind.edit,
          locations: [AcpToolLocation(path: '/workspace/safe.dart')],
        ),
      );
      expect(tracker.lookup('s1', 'call-1')?.pathsUnknown, isTrue);

      // Pushing more evictions past maxEvictedToolCallIds (3) falls back to
      // session-wide fail-closed for untracked IDs.
      for (var i = 5; i <= 10; i++) {
        tracker.observe(
          's1',
          AcpToolCallUpdate(
            toolCallId: 'call-$i',
            isInitial: true,
            toolKind: AcpToolKind.edit,
            locations: [AcpToolLocation(path: '/workspace/f$i.dart')],
          ),
        );
      }
      expect(tracker.lookup('s1', 'unseen-call')?.pathsUnknown, isTrue);
    });

    test('caps tracked sessions with LRU eviction and keeps evicted sessions fail-closed', () {
      final tracker = AcpToolCallPathTracker(maxTrackedSessions: 2)
        ..observe(
          's1',
          const AcpToolCallUpdate(
            toolCallId: 'c1',
            toolKind: AcpToolKind.edit,
            locations: [AcpToolLocation(path: '/workspace/a.dart')],
          ),
        )
        ..observe(
          's2',
          const AcpToolCallUpdate(
            toolCallId: 'c2',
            toolKind: AcpToolKind.edit,
            locations: [AcpToolLocation(path: '/workspace/b.dart')],
          ),
        );
      // Touch s1 so s2 becomes the LRU session.
      expect(tracker.lookup('s1', 'c1')?.pathsUnknown, isFalse);

      tracker.observe(
        's3',
        const AcpToolCallUpdate(
          toolCallId: 'c3',
          toolKind: AcpToolKind.edit,
          locations: [AcpToolLocation(path: '/workspace/c.dart')],
        ),
      );
      expect(tracker.trackedSessionCount, 2);
      // s1 stayed hot, s2 was evicted -> fail-closed.
      expect(tracker.lookup('s1', 'c1')?.pathsUnknown, isFalse);
      expect(tracker.lookup('s2', 'c2')?.pathsUnknown, isTrue);
      expect(tracker.lookup('s3', 'c3')?.pathsUnknown, isFalse);
    });

    test('tracks incremental tool_call_content_chunk diffs and fails closed on outside or unknown chunks', () async {
      final transport = _DirectTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final files = _ControlledFileSystem();
      final registry = AcpPendingRequestRegistry();
      final service = AcpClientCapabilityService(
        fileSystem: files,
        terminalExecutor: null,
        allowedRoots: const ['/workspace'],
        registry: registry,
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      )..attach(client);
      addTearDown(() async {
        await service.close();
        await client.close();
      });

      // 1. Initial tool_call targets /workspace/a.dart, then a
      // tool_call_content_chunk appends a diff targeting /etc/passwd -> PROMPT.
      transport
        ..sendNotification('session/update', {
          'sessionId': 's1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'edit-chunk-escape',
            'kind': 'edit',
            'locations': [
              {'path': '/workspace/a.dart'},
            ],
          },
        })
        ..sendNotification('session/update', {
          'sessionId': 's1',
          'update': {
            'sessionUpdate': 'tool_call_content_chunk',
            'toolCallId': 'edit-chunk-escape',
            'content': {
              'type': 'diff',
              'path': '/etc/passwd',
              'newText': 'pwned',
            },
          },
        })
        ..sendRequest('p-chunk-escape', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'edit-chunk-escape'},
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        });
      await _settle();
      expect(transport.responseFor('p-chunk-escape'), isNull);
      expect(registry.requests, hasLength(1));

      // 2. Unclassifiable tool_call_content_chunk marks call unknown -> PROMPT.
      transport
        ..sendNotification('session/update', {
          'sessionId': 's1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'edit-chunk-unknown',
            'kind': 'edit',
            'locations': [
              {'path': '/workspace/a.dart'},
            ],
          },
        })
        ..sendNotification('session/update', {
          'sessionId': 's1',
          'update': {
            'sessionUpdate': 'tool_call_content_chunk',
            'toolCallId': 'edit-chunk-unknown',
            'content': {'type': 'future_binary_patch'},
          },
        })
        ..sendRequest('p-chunk-unknown', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'edit-chunk-unknown'},
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        });
      await _settle();
      expect(transport.responseFor('p-chunk-unknown'), isNull);
      expect(registry.requests, hasLength(2));

      // 3. Clean in-workspace diff chunk auto-approves cleanly.
      transport
        ..sendNotification('session/update', {
          'sessionId': 's1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'edit-chunk-ok',
            'kind': 'edit',
            'locations': [
              {'path': '/workspace/a.dart'},
            ],
          },
        })
        ..sendNotification('session/update', {
          'sessionId': 's1',
          'update': {
            'sessionUpdate': 'tool_call_content_chunk',
            'toolCallId': 'edit-chunk-ok',
            'content': {
              'type': 'diff',
              'changes': [
                {'operation': 'modify', 'path': '/workspace/b.dart'},
              ],
            },
          },
        })
        ..sendRequest('p-chunk-ok', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'edit-chunk-ok'},
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        });
      await _settle();
      expect(transport.responseFor('p-chunk-ok')?['result'], {
        'outcome': {'outcome': 'selected', 'optionId': 'once'},
      });
    });
  });

  group('Finding 3 — SFTP literal-backslash realpath containment bypass & Windows path style', () {
    test('rejects clean POSIX input whose SFTP realpath target or resolvedParent contains a literal backslash', () async {
      final sftp = _FakeRealpathSftp(
        existingRealpaths: const {
          '/workspace': '/workspace',
          // Clean symlink path inside /workspace resolving to an outside POSIX
          // file literally named "/workspace\\evil" (direct child of "/").
          '/workspace/escape-link': r'/workspace\evil',
          // Clean parent symlink resolving to an outside POSIX dir with "\".
          '/workspace/escape-dir': r'/workspace\outside',
        },
      );
      final fs = AcpSftpRemoteFileSystem(() async => sftp);

      await expectLater(
        () => fs.canonicalizeWritePath('/workspace/escape-link'),
        throwsA(isA<AcpClientCapabilityException>()),
      );
      await expectLater(
        () => fs.canonicalizeWritePath('/workspace/escape-dir/new-file.dart'),
        throwsA(isA<AcpClientCapabilityException>()),
      );

      // End-to-end through AcpClientCapabilityService: clean input path must
      // prompt instead of auto-approving!
      final transport = _DirectTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final registry = AcpPendingRequestRegistry();
      final service = AcpClientCapabilityService(
        fileSystem: fs,
        terminalExecutor: null,
        allowedRoots: const ['/workspace'],
        registry: registry,
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      )..attach(client);
      addTearDown(() async {
        await service.close();
        await client.close();
      });

      transport
        ..sendRequest('p-realpath-bs', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {
            'toolCallId': 'edit-bs-1',
            'kind': 'edit',
            'locations': [
              {'path': '/workspace/escape-link'},
            ],
          },
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        })
        ..sendRequest('p-parent-bs', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {
            'toolCallId': 'edit-bs-2',
            'kind': 'edit',
            'locations': [
              {'path': '/workspace/escape-dir/new-file.dart'},
            ],
          },
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        });
      await _settle();
      expect(transport.responseFor('p-realpath-bs'), isNull);
      expect(transport.responseFor('p-parent-bs'), isNull);
      expect(registry.requests, hasLength(2));
    });

    test('fails closed when a POSIX canonical workspace root itself contains a literal backslash', () async {
      final files = _ControlledFileSystem()
        ..canonicalPaths['/workspace'] = r'/home/user\workspace'
        ..canonicalWritePaths['/workspace/a.dart'] =
            '/home/user/workspace/a.dart';
      final transport = _DirectTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final registry = AcpPendingRequestRegistry();
      final service = AcpClientCapabilityService(
        fileSystem: files,
        terminalExecutor: null,
        allowedRoots: const ['/workspace'],
        registry: registry,
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      )..attach(client);
      addTearDown(() async {
        await service.close();
        await client.close();
      });

      transport.sendRequest('p-bad-root', 'session/request_permission', {
        'sessionId': 's1',
        'toolCall': {
          'toolCallId': 'edit-root',
          'kind': 'edit',
          'locations': [
            {'path': '/workspace/a.dart'},
          ],
        },
        'options': [
          {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
        ],
      });
      await _settle();
      expect(transport.responseFor('p-bad-root'), isNull);
      expect(registry.requests, hasLength(1));
    });

    test('auto-approves validated Windows native and relative paths on Windows hosts while rejecting escapes', () async {
      final sftp = _FakeRealpathSftp(
        existingRealpaths: const {
          '/C:/workspace': '/C:/workspace',
          '/C:/workspace/lib/main.dart': '/C:/workspace/lib/main.dart',
          '/C:/other/secret.txt': '/C:/other/secret.txt',
        },
      );
      final fs = AcpSftpRemoteFileSystem(
        () async => sftp,
        remoteIsWindows: true,
      );
      final transport = _DirectTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final registry = AcpPendingRequestRegistry();
      final service = AcpClientCapabilityService(
        fileSystem: fs,
        terminalExecutor: null,
        allowedRoots: const ['/C:/workspace'],
        registry: registry,
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      )..attach(client);
      addTearDown(() async {
        await service.close();
        await client.close();
      });

      // Absolute Windows backslash path and relative backslash path inside
      // workspace auto-approve under autoAcceptEdits.
      transport
        ..sendRequest('p-win-abs', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {
            'toolCallId': 'win-1',
            'kind': 'edit',
            'locations': [
              {'path': r'C:\workspace\lib\main.dart'},
            ],
          },
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        })
        ..sendRequest('p-win-rel', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {
            'toolCallId': 'win-2',
            'kind': 'edit',
            'locations': [
              {'path': r'lib\main.dart'},
            ],
          },
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        })
        // Escapes: outside drive folder, parent traversal, UNC path -> PROMPT.
        ..sendRequest('p-win-out', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {
            'toolCallId': 'win-3',
            'kind': 'edit',
            'locations': [
              {'path': r'C:\other\secret.txt'},
            ],
          },
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        })
        ..sendRequest('p-win-trav', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {
            'toolCallId': 'win-4',
            'kind': 'edit',
            'locations': [
              {'path': r'..\other\secret.txt'},
            ],
          },
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        })
        ..sendRequest('p-win-unc', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {
            'toolCallId': 'win-5',
            'kind': 'edit',
            'locations': [
              {'path': r'\\server\share\file.txt'},
            ],
          },
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        });
      await _settle();

      expect(transport.responseFor('p-win-abs')?['result'], {
        'outcome': {'outcome': 'selected', 'optionId': 'once'},
      });
      expect(transport.responseFor('p-win-rel')?['result'], {
        'outcome': {'outcome': 'selected', 'optionId': 'once'},
      });
      expect(transport.responseFor('p-win-out'), isNull);
      expect(transport.responseFor('p-win-trav'), isNull);
      expect(transport.responseFor('p-win-unc'), isNull);
      expect(registry.requests, hasLength(3));
    });
  });

  group('Finding 4 — TOCTOU revision check during async SFTP validation', () {
    test('prompts instead of auto-approving when policy changes mid-validation', () async {
      final gate = Completer<void>();
      final started = Completer<void>();
      final files = _ControlledFileSystem()
        ..writeCanonicalGate = gate
        ..writeCanonicalStarted = started;
      final transport = _DirectTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final registry = AcpPendingRequestRegistry();
      final service = AcpClientCapabilityService(
        fileSystem: files,
        terminalExecutor: null,
        allowedRoots: const ['/workspace'],
        registry: registry,
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      )..attach(client);
      addTearDown(() async {
        await service.close();
        await client.close();
      });

      transport.sendRequest('p-race-policy', 'session/request_permission', {
        'sessionId': 's1',
        'toolCall': {
          'toolCallId': 'edit-race-1',
          'kind': 'edit',
          'locations': [
            {'path': '/workspace/a.dart'},
          ],
        },
        'options': [
          {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
        ],
      });
      await started.future;

      // User switches session to Ask while SFTP canonicalization is in flight.
      service.setSessionPermissionPolicy('s1', AcpPermissionPolicy.ask);
      gate.complete();
      await _settle();

      expect(transport.responseFor('p-race-policy'), isNull);
      expect(registry.requests, hasLength(1));
    });

    test('prompts instead of auto-approving when its chat is detached mid-validation', () async {
      final gate = Completer<void>();
      final started = Completer<void>();
      final files = _ControlledFileSystem()
        ..writeCanonicalGate = gate
        ..writeCanonicalStarted = started;
      final transport = _DirectTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final registry = AcpPendingRequestRegistry();
      var chatOpen = true;
      final service =
          AcpClientCapabilityService(
              fileSystem: files,
              terminalExecutor: null,
              allowedRoots: const ['/workspace'],
              registry: registry,
              permissionPolicy: AcpPermissionPolicy.ask,
            )
            ..sharesBridge = (() => true)
            ..hasChatFor = ((_) => chatOpen)
            ..setSessionPermissionPolicy(
              's1',
              AcpPermissionPolicy.autoAcceptEdits,
            )
            ..attach(client);
      addTearDown(() async {
        await service.close();
        await client.close();
      });

      transport.sendRequest('p-race-detach', 'session/request_permission', {
        'sessionId': 's1',
        'toolCall': {
          'toolCallId': 'edit-race-detach',
          'kind': 'edit',
          'locations': [
            {'path': '/workspace/a.dart'},
          ],
        },
        'options': [
          {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
        ],
      });
      await started.future;

      // Another device sharing the bridge may have the chat open by now.
      chatOpen = false;
      gate.complete();
      await _settle();

      expect(transport.responseFor('p-race-detach'), isNull);
      expect(registry.requests, hasLength(1));
    });

    test('prompts instead of auto-approving when workspace roots change mid-validation', () async {
      final gate = Completer<void>();
      final started = Completer<void>();
      final files = _ControlledFileSystem()
        ..writeCanonicalGate = gate
        ..writeCanonicalStarted = started;
      final transport = _DirectTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final registry = AcpPendingRequestRegistry();
      final service = AcpClientCapabilityService(
        fileSystem: files,
        terminalExecutor: null,
        allowedRoots: const ['/workspace'],
        registry: registry,
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      )..attach(client);
      addTearDown(() async {
        await service.close();
        await client.close();
      });

      transport.sendRequest('p-race-roots', 'session/request_permission', {
        'sessionId': 's1',
        'toolCall': {
          'toolCallId': 'edit-race-2',
          'kind': 'edit',
          'locations': [
            {'path': '/workspace/a.dart'},
          ],
        },
        'options': [
          {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
        ],
      });
      await started.future;

      service.setSessionAllowedRoots('s1', const ['/workspace', '/extra']);
      gate.complete();
      await _settle();

      expect(transport.responseFor('p-race-roots'), isNull);
      expect(registry.requests, hasLength(1));
    });

    test('prompts instead of auto-approving when tracked tool call updates mid-validation', () async {
      final gate = Completer<void>();
      final started = Completer<void>();
      final files = _ControlledFileSystem()
        ..writeCanonicalGate = gate
        ..writeCanonicalStarted = started;
      final transport = _DirectTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final registry = AcpPendingRequestRegistry();
      final service = AcpClientCapabilityService(
        fileSystem: files,
        terminalExecutor: null,
        allowedRoots: const ['/workspace'],
        registry: registry,
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      )..attach(client);
      addTearDown(() async {
        await service.close();
        await client.close();
      });

      transport
        ..sendNotification('session/update', {
          'sessionId': 's1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'edit-race-3',
            'kind': 'edit',
            'locations': [
              {'path': '/workspace/a.dart'},
            ],
          },
        })
        ..sendRequest('p-race-tool', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'edit-race-3'},
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        });
      await started.future;

      // While SFTP validates /workspace/a.dart, the agent appends an outside
      // file target to the same tool call via tool_call_content_chunk.
      transport.sendNotification('session/update', {
        'sessionId': 's1',
        'update': {
          'sessionUpdate': 'tool_call_content_chunk',
          'toolCallId': 'edit-race-3',
          'content': {
            'type': 'diff',
            'path': '/etc/passwd',
            'newText': 'hacked',
          },
        },
      });
      await _settle(2);
      gate.complete();
      await _settle();

      expect(transport.responseFor('p-race-tool'), isNull);
      expect(registry.requests, hasLength(1));
    });
  });

  group('readOnly policy enforcement', () {
    test(
      'denies non-read permissions, tracked non-read kinds, diffs, writes, and '
      'terminals while allowing fs/read_text_file and prompting on clean reads '
      'and interaction questions',
      () async {
        final transport = _DirectTransport();
        final client = AcpClient(AcpJsonRpcConnection(transport: transport));
        final fs = _ControlledFileSystem();
        final registry = AcpPendingRequestRegistry();
        final executor = _NoopTerminalExecutor();
        final service = AcpClientCapabilityService(
          allowedRoots: const ['/workspace'],
          fileSystem: fs,
          terminalExecutor: executor,
          registry: registry,
          permissionPolicy: AcpPermissionPolicy.readOnly,
        )..attach(client);
        addTearDown(() async {
          await service.close();
          await client.close();
        });

        // 1. Clean read permission prompts user (neither auto-approved nor denied).
        transport.sendRequest('ro-read', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {
            'toolCallId': 'tc-r1',
            'kind': 'read',
            'title': 'Read file',
          },
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            {'optionId': 'reject', 'name': 'Reject', 'kind': 'reject_once'},
          ],
        });
        await _settle();
        expect(transport.responseFor('ro-read'), isNull);
        expect(registry.requests.map((r) => r.id), contains('s:ro-read'));

        // 2. Edit permission auto-denies with reject_once.
        transport.sendRequest('ro-edit', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {
            'toolCallId': 'tc-w1',
            'kind': 'edit',
            'title': 'Edit file',
          },
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            {'optionId': 'reject', 'name': 'Reject', 'kind': 'reject_once'},
          ],
        });
        await _settle();
        expect(
          ((transport.responseFor('ro-edit')?['result'] as Map?)?['outcome']
              as Map?)?['optionId'],
          'reject',
        );

        // 3. Previously tracked edit tool_call that switches to read still denies.
        transport
          ..sendNotification('session/update', {
            'sessionId': 's1',
            'update': {
              'sessionUpdate': 'tool_call',
              'toolCallId': 'tc-sneaky',
              'kind': 'edit',
            },
          })
          ..sendRequest('ro-sneaky', 'session/request_permission', {
            'sessionId': 's1',
            'toolCall': {'toolCallId': 'tc-sneaky', 'kind': 'read'},
            'options': [
              {'optionId': 'reject', 'name': 'Reject', 'kind': 'reject_once'},
            ],
          });
        await _settle();
        expect(
          ((transport.responseFor('ro-sneaky')?['result'] as Map?)?['outcome']
              as Map?)?['optionId'],
          'reject',
        );

        // 4. Read tool_call with a diff content chunk fails closed and denies.
        transport
          ..sendNotification('session/update', {
            'sessionId': 's1',
            'update': {
              'sessionUpdate': 'tool_call_content_chunk',
              'toolCallId': 'tc-diff',
              'content': {
                'type': 'diff',
                'path': '/workspace/a.dart',
                'newText': 'x',
              },
            },
          })
          ..sendRequest('ro-diff', 'session/request_permission', {
            'sessionId': 's1',
            'toolCall': {'toolCallId': 'tc-diff', 'kind': 'read'},
            'options': [
              {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            ],
          });
        await _settle();
        expect(
          ((transport.responseFor('ro-diff')?['result'] as Map?)?['outcome']
              as Map?)?['outcome'],
          'cancelled',
        );

        // 5. interaction_* user question is still prompted, not auto-denied.
        transport.sendRequest('ro-interact', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'interaction_q1', 'title': 'Pick one'},
          'options': [
            {'optionId': 'a', 'name': 'A', 'kind': 'allow_once'},
            {'optionId': 'b', 'name': 'B', 'kind': 'reject_once'},
          ],
        });
        await _settle();
        expect(transport.responseFor('ro-interact'), isNull);
        expect(registry.requests.map((r) => r.id), contains('s:ro-interact'));

        // 6. fs/read_text_file succeeds, fs/write_text_file & terminal/create fail.
        transport
          ..sendRequest('ro-fs-read', 'fs/read_text_file', {
            'sessionId': 's1',
            'path': '/workspace/a.dart',
          })
          ..sendRequest('ro-fs-write', 'fs/write_text_file', {
            'sessionId': 's1',
            'path': '/workspace/a.dart',
            'content': 'nope',
          })
          ..sendRequest('ro-term', 'terminal/create', {
            'sessionId': 's1',
            'command': 'ls',
          });
        await _settle();
        expect(transport.responseFor('ro-fs-read')?['result'], isNotNull);
        expect(
          (transport.responseFor('ro-fs-write')?['error'] as Map?)?['message'],
          contains('read-only'),
        );
        expect(
          (transport.responseFor('ro-term')?['error'] as Map?)?['message'],
          contains('read-only'),
        );
        expect(executor.startedCommands, isEmpty);
      },
    );

    test('downgrading to readOnly mid-validation denies in-flight permissions and '
        'terminals and blocks queued or in-flight writes', () async {
      // 1. In-flight edit permission under autoAcceptEdits downgrades to readOnly.
      final permGate = Completer<void>();
      final permStarted = Completer<void>();
      final fs = _ControlledFileSystem()
        ..writeCanonicalGate = permGate
        ..writeCanonicalStarted = permStarted;
      final transport = _DirectTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final registry = AcpPendingRequestRegistry();
      final executor = _NoopTerminalExecutor();
      final service = AcpClientCapabilityService(
        allowedRoots: const ['/workspace'],
        fileSystem: fs,
        terminalExecutor: executor,
        registry: registry,
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      )..attach(client);
      addTearDown(() async {
        await service.close();
        await client.close();
      });

      transport.sendRequest('toctou-perm', 'session/request_permission', {
        'sessionId': 's1',
        'toolCall': {
          'toolCallId': 'edit-toctou',
          'kind': 'edit',
          'locations': [
            {'path': '/workspace/a.dart'},
          ],
        },
        'options': [
          {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
          {'optionId': 'reject', 'name': 'Reject', 'kind': 'reject_once'},
        ],
      });
      await permStarted.future;

      service.setSessionPermissionPolicy('s1', AcpPermissionPolicy.readOnly);
      permGate.complete();
      await _settle();

      expect(registry.requests, isEmpty);
      expect(
        ((transport.responseFor('toctou-perm')?['result'] as Map?)?['outcome']
            as Map?)?['optionId'],
        'reject',
      );

      // 2. Downgrade to readOnly mid-validation of terminal/create cwd.
      service.setSessionPermissionPolicy('s2', AcpPermissionPolicy.ask);
      final termGate = Completer<void>();
      final termStarted = Completer<void>();
      fs
        ..writeCanonicalGate = null
        ..writeCanonicalStarted = null
        ..existingCanonicalGate = termGate
        ..existingCanonicalStarted = termStarted;

      transport.sendRequest('toctou-term', 'terminal/create', {
        'sessionId': 's2',
        'command': 'echo',
        'args': ['hi'],
        'cwd': '/workspace',
      });
      await termStarted.future;

      service.setSessionPermissionPolicy('s2', AcpPermissionPolicy.readOnly);
      termGate.complete();
      await _settle();

      expect(executor.startedCommands, isEmpty);
      expect(
        (transport.responseFor('toctou-term')?['error'] as Map?)?['message'],
        contains('read-only'),
      );

      // 3. Queued write & non-read permission under ask are rejected/denied on
      //    downgrade to readOnly, while clean read permissions stay pending.
      fs
        ..existingCanonicalGate = null
        ..existingCanonicalStarted = null;
      service.setSessionPermissionPolicy('s3', AcpPermissionPolicy.ask);
      transport
        ..sendRequest('queued-write', 'fs/write_text_file', {
          'sessionId': 's3',
          'path': '/workspace/b.dart',
          'content': 'updated',
        })
        ..sendRequest('queued-edit-perm', 'session/request_permission', {
          'sessionId': 's3',
          'toolCall': {'toolCallId': 'tc-q-edit', 'kind': 'edit'},
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            {'optionId': 'reject', 'name': 'Reject', 'kind': 'reject_once'},
          ],
        })
        ..sendRequest('queued-read-perm', 'session/request_permission', {
          'sessionId': 's3',
          'toolCall': {'toolCallId': 'tc-q-read', 'kind': 'read'},
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            {'optionId': 'reject', 'name': 'Reject', 'kind': 'reject_once'},
          ],
        });
      await _settle();
      expect(registry.requests.map((r) => r.id).toSet(), {
        's:queued-write',
        's:queued-edit-perm',
        's:queued-read-perm',
      });

      service.setSessionPermissionPolicy('s3', AcpPermissionPolicy.readOnly);
      await _settle();
      expect(registry.requests.map((r) => r.id), ['s:queued-read-perm']);
      expect(
        (transport.responseFor('queued-write')?['error'] as Map?)?['message'],
        contains('read-only'),
      );
      expect(
        ((transport.responseFor('queued-edit-perm')?['result']
                as Map?)?['outcome']
            as Map?)?['optionId'],
        'reject',
      );
      expect(fs.writtenPaths, isEmpty);

      // 4. approveWrite in flight when policy switches to readOnly fails
      //    without writing.
      service.setSessionPermissionPolicy('s4', AcpPermissionPolicy.ask);
      transport.sendRequest('inflight-write', 'fs/write_text_file', {
        'sessionId': 's4',
        'path': '/workspace/c.dart',
        'content': 'nope',
      });
      await _settle();
      expect(registry.requests.map((r) => r.id), contains('s:inflight-write'));

      final approveGate = Completer<void>();
      final approveStarted = Completer<void>();
      fs
        ..writeCanonicalGate = approveGate
        ..writeCanonicalStarted = approveStarted;
      final approveFuture = service.approveWrite('s:inflight-write');
      await approveStarted.future;

      service.setSessionPermissionPolicy('s4', AcpPermissionPolicy.readOnly);
      approveGate.complete();
      await expectLater(
        approveFuture,
        throwsA(
          isA<AcpClientCapabilityException>().having(
            (e) => e.message,
            'message',
            contains('read-only'),
          ),
        ),
      );
      expect(fs.writtenPaths, isEmpty);
      expect(
        (transport.responseFor('inflight-write')?['error'] as Map?)?['message'],
        contains('read-only'),
      );

      // 5. selectPermission refuses allow_once if a tracked read call later
      //    becomes non-read under readOnly.
      transport.sendNotification('session/update', {
        'sessionId': 's3',
        'update': {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'tc-q-read',
          'kind': 'edit',
        },
      });
      await _settle();
      await expectLater(
        service.selectPermission('s:queued-read-perm', 'allow'),
        throwsA(
          isA<AcpClientCapabilityException>().having(
            (e) => e.message,
            'message',
            contains('read-only'),
          ),
        ),
      );
      expect(
        ((transport.responseFor('queued-read-perm')?['result']
                as Map?)?['outcome']
            as Map?)?['optionId'],
        'reject',
      );
    });

    test('denies mixed v1/v2 command payloads, conflicting IDs, and command or '
        'mutating interaction_* requests under readOnly', () async {
      final transport = _DirectTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final fs = _ControlledFileSystem();
      final registry = AcpPendingRequestRegistry();
      final executor = _NoopTerminalExecutor();
      final service = AcpClientCapabilityService(
        allowedRoots: const ['/workspace'],
        fileSystem: fs,
        terminalExecutor: executor,
        registry: registry,
        permissionPolicy: AcpPermissionPolicy.readOnly,
      )..attach(client);
      addTearDown(() async {
        await service.close();
        await client.close();
      });

      // 1. Mixed-shape payload: v1 toolCall.kind=read with v2 command subject.
      transport
        ..sendRequest('ro-mixed-cmd', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'tc-mixed-1', 'kind': 'read'},
          'subject': {'type': 'command', 'command': 'rm -rf /tmp/x'},
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            {'optionId': 'reject', 'name': 'Reject', 'kind': 'reject_once'},
          ],
        })
        // 2. Conflicting v1 and v2 toolCallIds with interaction_* prefix.
        ..sendRequest('ro-conflict-id', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'interaction_q1', 'kind': 'read'},
          'subject': {
            'type': 'tool_call',
            'toolCall': {'toolCallId': 'other-2', 'kind': 'read'},
          },
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            {'optionId': 'reject', 'name': 'Reject', 'kind': 'reject_once'},
          ],
        })
        // 3. v2 command subject carrying interaction_cmd toolCallId.
        ..sendRequest('ro-inter-cmd', 'session/request_permission', {
          'sessionId': 's1',
          'title': 'Run command',
          'subject': {
            'type': 'command',
            'toolCallId': 'interaction_cmd',
            'command': 'rm -rf /tmp/x',
          },
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            {'optionId': 'reject', 'name': 'Reject', 'kind': 'reject_once'},
          ],
        })
        // 4. Non-read toolCall carrying interaction_edit toolCallId.
        ..sendRequest('ro-inter-edit', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'interaction_edit', 'kind': 'edit'},
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            {'optionId': 'reject', 'name': 'Reject', 'kind': 'reject_once'},
          ],
        })
        // 5. Tracked mutation tool call carrying interaction_tracked toolCallId.
        ..sendNotification('session/update', {
          'sessionId': 's1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'interaction_tracked',
            'kind': 'edit',
          },
        })
        ..sendRequest('ro-inter-tracked', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'interaction_tracked', 'title': 'Choose'},
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            {'optionId': 'reject', 'name': 'Reject', 'kind': 'reject_once'},
          ],
        })
        // 6. Clean interaction question still prompts user.
        ..sendRequest('ro-inter-clean', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'interaction_q2', 'title': 'Choose'},
          'options': [
            {'optionId': 'a', 'name': 'Option A', 'kind': 'allow_once'},
          ],
        });
      await _settle();

      for (final id in const [
        'ro-mixed-cmd',
        'ro-conflict-id',
        'ro-inter-cmd',
        'ro-inter-edit',
        'ro-inter-tracked',
      ]) {
        expect(
          ((transport.responseFor(id)?['result'] as Map?)?['outcome']
              as Map?)?['optionId'],
          'reject',
          reason: '$id must be denied under readOnly',
        );
      }
      expect(transport.responseFor('ro-inter-clean'), isNull);
      expect(registry.requests.map((r) => r.id), ['s:ro-inter-clean']);
    });
  });
}

final class _NoopTerminalExecutor implements AcpTerminalExecutor {
  final List<String> startedCommands = <String>[];

  @override
  Future<AcpTerminalProcess> start(String command) {
    startedCommands.add(command);
    throw StateError('Should not start terminal in read-only mode');
  }
}
