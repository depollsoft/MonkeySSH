// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_client_capability_service.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';

import '../../helpers/acp_test_fakes.dart';
import '../../helpers/fake_realpath_sftp.dart';

Future<void> _settle([int rounds = 6]) => pumpEventQueue(times: rounds);

final class _ControlledFileSystem implements AcpRemoteFileSystem {
  final Map<String, String> canonicalPaths = <String, String>{};
  final Map<String, String> canonicalWritePaths = <String, String>{};
  Completer<void>? writeCanonicalGate;
  Completer<void>? writeCanonicalStarted;

  @override
  Future<String> canonicalizeExistingPath(String path) async =>
      canonicalPaths[path] ?? path;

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
  Future<void> write(String path, Uint8List bytes) async {}
}

/// A capability service for a fake agent. It accepts edits in [root] without
/// asking, and is closed when the test ends.
(FakeAcpTransport, AcpPendingRequestRegistry, AcpClientCapabilityService)
_autoEditService(AcpRemoteFileSystem files, {String root = '/workspace'}) {
  final transport = FakeAcpTransport(sync: false);
  final client = AcpClient(AcpJsonRpcConnection(transport: transport));
  final registry = AcpPendingRequestRegistry();
  final service = AcpClientCapabilityService(
    fileSystem: files,
    terminalExecutor: null,
    allowedRoots: [root],
    registry: registry,
    permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
  )..attach(client);
  addTearDown(() async {
    await service.close();
    await client.close();
  });
  return (transport, registry, service);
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
      final (transport, registry, _) = _autoEditService(
        _ControlledFileSystem(),
      );

      // 1. Initial tool_call targets /workspace/a.dart, then a
      // tool_call_content_chunk appends a diff targeting /etc/passwd -> PROMPT.
      transport
        ..notify('session/update', {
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
        ..notify('session/update', {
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
        ..request('p-chunk-escape', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'edit-chunk-escape'},
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        });
      await _settle();
      expect(transport.responses['p-chunk-escape'], isNull);
      expect(registry.requests, hasLength(1));

      // 2. Unclassifiable tool_call_content_chunk marks call unknown -> PROMPT.
      transport
        ..notify('session/update', {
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
        ..notify('session/update', {
          'sessionId': 's1',
          'update': {
            'sessionUpdate': 'tool_call_content_chunk',
            'toolCallId': 'edit-chunk-unknown',
            'content': {'type': 'future_binary_patch'},
          },
        })
        ..request('p-chunk-unknown', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'edit-chunk-unknown'},
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        });
      await _settle();
      expect(transport.responses['p-chunk-unknown'], isNull);
      expect(registry.requests, hasLength(2));

      // 3. Clean in-workspace diff chunk auto-approves cleanly.
      transport
        ..notify('session/update', {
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
        ..notify('session/update', {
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
        ..request('p-chunk-ok', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'edit-chunk-ok'},
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        });
      await _settle();
      expect(transport.responses['p-chunk-ok']?['result'], {
        'outcome': {'outcome': 'selected', 'optionId': 'once'},
      });
    });
  });

  group('Finding 3 — SFTP literal-backslash realpath containment bypass & Windows path style', () {
    test('rejects clean POSIX input whose SFTP realpath target or resolvedParent contains a literal backslash', () async {
      final sftp = FakeRealpathSftp(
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
      final (transport, registry, _) = _autoEditService(fs);

      transport
        ..requestEdit('p-realpath-bs', '/workspace/escape-link')
        ..requestEdit('p-parent-bs', '/workspace/escape-dir/new-file.dart');
      await _settle();
      expect(transport.responses['p-realpath-bs'], isNull);
      expect(transport.responses['p-parent-bs'], isNull);
      expect(registry.requests, hasLength(2));
    });

    test('fails closed when a POSIX canonical workspace root itself contains a literal backslash', () async {
      final files = _ControlledFileSystem()
        ..canonicalPaths['/workspace'] = r'/home/user\workspace'
        ..canonicalWritePaths['/workspace/a.dart'] =
            '/home/user/workspace/a.dart';
      final (transport, registry, _) = _autoEditService(files);

      transport.requestEdit('p-bad-root', '/workspace/a.dart');
      await _settle();
      expect(transport.responses['p-bad-root'], isNull);
      expect(registry.requests, hasLength(1));
    });

    test('auto-approves validated Windows native and relative paths on Windows hosts while rejecting escapes', () async {
      final sftp = FakeRealpathSftp(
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
      final (transport, registry, _) = _autoEditService(
        fs,
        root: '/C:/workspace',
      );

      // Absolute Windows backslash path and relative backslash path inside
      // workspace auto-approve under autoAcceptEdits.
      transport
        ..requestEdit('p-win-abs', r'C:\workspace\lib\main.dart')
        ..requestEdit('p-win-rel', r'lib\main.dart')
        // Escapes: outside drive folder, parent traversal, UNC path -> PROMPT.
        ..requestEdit('p-win-out', r'C:\other\secret.txt')
        ..requestEdit('p-win-trav', r'..\other\secret.txt')
        ..requestEdit('p-win-unc', r'\\server\share\file.txt');
      await _settle();

      expect(transport.responses['p-win-abs']?['result'], {
        'outcome': {'outcome': 'selected', 'optionId': 'once'},
      });
      expect(transport.responses['p-win-rel']?['result'], {
        'outcome': {'outcome': 'selected', 'optionId': 'once'},
      });
      expect(transport.responses['p-win-out'], isNull);
      expect(transport.responses['p-win-trav'], isNull);
      expect(transport.responses['p-win-unc'], isNull);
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
      final (transport, registry, service) = _autoEditService(files);

      transport.requestEdit('p-race-policy', '/workspace/a.dart');
      await started.future;

      // User switches session to Ask while SFTP canonicalization is in flight.
      service.setSessionPermissionPolicy('s1', AcpPermissionPolicy.ask);
      gate.complete();
      await _settle();

      expect(transport.responses['p-race-policy'], isNull);
      expect(registry.requests, hasLength(1));
    });

    test('prompts instead of auto-approving when its chat is detached mid-validation', () async {
      final gate = Completer<void>();
      final started = Completer<void>();
      final files = _ControlledFileSystem()
        ..writeCanonicalGate = gate
        ..writeCanonicalStarted = started;
      final transport = FakeAcpTransport(sync: false);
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

      transport.requestEdit('p-race-detach', '/workspace/a.dart');
      await started.future;

      // Another device sharing the bridge may have the chat open by now.
      chatOpen = false;
      gate.complete();
      await _settle();

      expect(transport.responses['p-race-detach'], isNull);
      expect(registry.requests, hasLength(1));
    });

    test('prompts instead of auto-approving when workspace roots change mid-validation', () async {
      final gate = Completer<void>();
      final started = Completer<void>();
      final files = _ControlledFileSystem()
        ..writeCanonicalGate = gate
        ..writeCanonicalStarted = started;
      final (transport, registry, service) = _autoEditService(files);

      transport.requestEdit('p-race-roots', '/workspace/a.dart');
      await started.future;

      service.setSessionAllowedRoots('s1', const ['/workspace', '/extra']);
      gate.complete();
      await _settle();

      expect(transport.responses['p-race-roots'], isNull);
      expect(registry.requests, hasLength(1));
    });

    test('prompts instead of auto-approving when tracked tool call updates mid-validation', () async {
      final gate = Completer<void>();
      final started = Completer<void>();
      final files = _ControlledFileSystem()
        ..writeCanonicalGate = gate
        ..writeCanonicalStarted = started;
      final (transport, registry, _) = _autoEditService(files);

      transport
        ..notify('session/update', {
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
        ..request('p-race-tool', 'session/request_permission', {
          'sessionId': 's1',
          'toolCall': {'toolCallId': 'edit-race-3'},
          'options': [
            {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'},
          ],
        });
      await started.future;

      // While SFTP validates /workspace/a.dart, the agent appends an outside
      // file target to the same tool call via tool_call_content_chunk.
      transport.notify('session/update', {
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

      expect(transport.responses['p-race-tool'], isNull);
      expect(registry.requests, hasLength(1));
    });
  });
}
