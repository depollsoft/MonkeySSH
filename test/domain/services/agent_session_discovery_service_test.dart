import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_backend.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/domain/services/shell_quoting.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/terminal_connection_backend_service.dart';

import '../../helpers/host_script_shell.dart';
import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/powershell_test_helpers.dart';

class _MockTerminalConnectionBackendService extends Mock
    implements TerminalConnectionBackendService {}

class _MockTerminalConnectionBackend extends Mock
    implements TerminalConnectionBackend {}

/// A discovery service for tests whose stubbed exec runs the real command in a
/// local process. That process's run time counts against the exec deadline,
/// which is sized for a remote round trip, and a loaded CI runner can spend
/// more than the 10 s default starting bash and Node.
AgentSessionDiscoveryService _realProcessDiscovery() =>
    AgentSessionDiscoveryService(execOutputTimeout: const Duration(minutes: 2));

SshSession _buildDiscoverySession(SSHClient client) => SshSession(
  connectionId: 1,
  hostId: 1,
  client: client,
  config: const SshConnectionConfig(
    hostname: 'example.com',
    port: 22,
    username: 'demo',
  ),
);

Stream<Uint8List> _utf8Stream(String value) => value.isEmpty
    ? const Stream<Uint8List>.empty()
    : Stream<Uint8List>.value(Uint8List.fromList(utf8.encode(value)));

void _ignoreInvocation(Invocation _) {}

SSHSession _buildExecSession({String stdout = '', String stderr = ''}) {
  final session = MockSessionWithChannel();
  when(() => session.stdout).thenAnswer((_) => _utf8Stream(stdout));
  when(() => session.stderr).thenAnswer((_) => _utf8Stream(stderr));
  when(() => session.write(any())).thenAnswer(_ignoreInvocation);
  when(session.close).thenAnswer(_ignoreInvocation);
  return session;
}

SSHSession _buildOpenMarkerExecSession({String stdout = '', int? chunkSize}) {
  final session = MockSessionWithChannel();
  final stdoutController = StreamController<Uint8List>();
  final stderrController = StreamController<Uint8List>();

  scheduleMicrotask(() {
    final bytes = utf8.encode(
      '$stdout\n__flutty_agent_discovery_exec_done__:0\n',
    );
    final size = chunkSize ?? bytes.length;
    for (var offset = 0; offset < bytes.length; offset += size) {
      stdoutController.add(
        Uint8List.fromList(
          bytes.sublist(offset, (offset + size).clamp(0, bytes.length)),
        ),
      );
    }
  });

  when(() => session.stdout).thenAnswer((_) => stdoutController.stream);
  when(() => session.stderr).thenAnswer((_) => stderrController.stream);
  when(() => session.write(any())).thenAnswer(_ignoreInvocation);
  when(session.close).thenAnswer((_) {
    if (!stdoutController.isClosed) unawaited(stdoutController.close());
    if (!stderrController.isClosed) unawaited(stderrController.close());
  });
  return session;
}

SSHSession _buildAcpSessionListExecSession({
  required List<Map<String, Object?>> sessions,
  bool supportsList = true,
  bool malformedSecondPage = false,
  bool repeatedCursor = false,
  List<String?>? requestedCwds,
}) {
  final session = MockSessionWithChannel();
  final stdoutController = StreamController<Uint8List>();
  final stderrController = StreamController<Uint8List>();
  final doneCompleter = Completer<void>();
  var listRequestCount = 0;

  void send(Map<String, Object?> payload) {
    stdoutController.add(
      Uint8List.fromList(utf8.encode('${jsonEncode(payload)}\n')),
    );
  }

  when(() => session.stdout).thenAnswer((_) => stdoutController.stream);
  when(() => session.stderr).thenAnswer((_) => stderrController.stream);
  when(() => session.done).thenAnswer((_) => doneCompleter.future);
  when(() => session.write(any())).thenAnswer((invocation) {
    final bytes = invocation.positionalArguments.first as Uint8List;
    final decoded = jsonDecode(utf8.decode(bytes).trim());
    if (decoded is! Map<String, dynamic>) return;
    final id = decoded['id'] as int;
    switch (decoded['method']) {
      case 'initialize':
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'protocolVersion': 1,
            'agentCapabilities': {
              'sessionCapabilities': {
                if (supportsList) 'list': <String, Object?>{},
              },
            },
          },
        });
        return;
      case 'session/list':
        final params = decoded['params'];
        requestedCwds?.add(
          params is Map<String, dynamic> ? params['cwd'] as String? : null,
        );
        listRequestCount += 1;
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result': malformedSecondPage && listRequestCount == 2
              ? 'malformed'
              : <String, Object?>{
                  'sessions': sessions,
                  if ((repeatedCursor && listRequestCount < 10) ||
                      (malformedSecondPage && listRequestCount == 1))
                    'nextCursor': 'page-2',
                },
        });
        return;
    }
  });
  when(session.close).thenAnswer((_) {
    if (!stdoutController.isClosed) unawaited(stdoutController.close());
    if (!stderrController.isClosed) unawaited(stderrController.close());
    if (!doneCompleter.isCompleted) doneCompleter.complete();
  });
  return session;
}

String _remoteSnapshotLine(String path, String content) =>
    '$path\x1f${base64Encode(utf8.encode(content))}\n';

/// A `<epoch>\t<path>` listing line as the newest-files commands emit it.
String _listedFileLine(String path, {int mtime = 0}) => '$mtime\t$path';

String _markedDiscoveryOutput(String stdout) =>
    '$stdout\n__flutty_agent_discovery_exec_done__:0\n';

const _environmentCaptureMarker = '__flutty_agent_discovery_env__';

/// The output of a completed login environment capture holding [variables].
String _capturedEnvironment(Map<String, String> variables) => [
  for (final MapEntry(:key, :value) in variables.entries)
    '$_environmentCaptureMarker:$key=${base64Encode(utf8.encode(value))}',
  '$_environmentCaptureMarker:done',
].join('\n');

/// An exec session that writes [stdout] and then stays open without a done
/// marker, like a host that stopped answering.
SSHSession _buildStalledExecSession({String stdout = ''}) {
  final session = MockSessionWithChannel();
  final stdoutController = StreamController<Uint8List>();
  if (stdout.isNotEmpty) {
    stdoutController.add(Uint8List.fromList(utf8.encode(stdout)));
  }
  when(() => session.stdout).thenAnswer((_) => stdoutController.stream);
  when(() => session.stderr).thenAnswer((_) => const Stream<Uint8List>.empty());
  when(() => session.write(any())).thenAnswer(_ignoreInvocation);
  when(session.close).thenAnswer((_) {
    if (!stdoutController.isClosed) unawaited(stdoutController.close());
  });
  return session;
}

/// A Windows host that answers each script of a shared PowerShell with
/// [output], as `windowsAgentListHostScript` does.
class _WindowsListHost extends MockSessionWithChannel {
  _WindowsListHost(this.output) {
    _stdout.add(utf8.encode('\n__flutty_agent_list_ready__\n'));
  }

  final String Function(String script) output;
  final _stdout = StreamController<Uint8List>();

  @override
  Stream<Uint8List> get stdout => _stdout.stream;
  @override
  Stream<Uint8List> get stderr => const Stream.empty();
  @override
  Future<void> get done => _stdout.done;
  @override
  void close() => unawaited(_stdout.close());
  @override
  void write(Uint8List data) {
    final [id, script] = utf8.decode(data).trim().split(' ');
    final answer = utf8.encode(output(utf8.decode(base64.decode(script))));
    _stdout.add(
      Uint8List.fromList([...utf8.encode('$id ${answer.length}\n'), ...answer]),
    );
  }
}

void main() {
  tearDown(resetQueuedSshExecsForTesting);

  for (final kind in ['posix', 'windows', 'acp']) {
    testWidgets('stalled $kind discovery open releases its queue slot', (
      tester,
    ) async {
      final opening = Completer<SSHSession>();
      final client = MockSshClient();
      if (kind == 'windows') {
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      }
      var calls = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) {
            calls++;
            final command = invocation.positionalArguments.single as String;
            if (kind != 'acp' || command.contains('--acp')) {
              return opening.future;
            }
            return Future.value(_buildExecSession());
          });
      final session = _buildDiscoverySession(client);
      final toolName = kind == 'acp' ? 'Copilot CLI' : 'Claude Code';
      final result = AgentSessionDiscoveryService()
          .discoverSessionsStream(session, toolName: toolName)
          .last;
      var completed = false;
      unawaited(
        result.then((_) {
          completed = true;
        }),
      );
      await tester.pump(Duration.zero);
      expect(calls, 1);
      expect(activeQueuedSshExecCountForTesting(session.connectionId), 1);
      var nextRan = false;
      final next = session.runQueuedExec(() async {
        nextRan = true;
      }, priority: SshExecPriority.low);
      expect(pendingQueuedSshExecCountForTesting(session.connectionId), 1);
      final deadline = Duration(seconds: kind == 'acp' ? 2 : 5);
      await tester.pump(deadline - const Duration(milliseconds: 1));
      expect(completed, isFalse);
      expect(nextRan, isFalse);
      await tester.pump(const Duration(milliseconds: 1));
      if (kind != 'acp') {
        // Without the shared channel, the command runs on its own, after the
        // job that already waits.
        expect(nextRan, isTrue);
        await tester.pump(const Duration(milliseconds: 9999));
        expect(completed, isFalse);
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(completed, isTrue);
      final discovered = await result;
      if (kind == 'acp') {
        // ACP open failure must permit file-based discovery to run.
        expect(calls, greaterThan(1));
        expect(discovered.sessions, isEmpty);
      } else {
        expect(discovered.failedTools, contains(toolName));
      }
      await next;
      expect(nextRan, isTrue);
      expect(activeQueuedSshExecCountForTesting(session.connectionId), 0);
      expect(pendingQueuedSshExecCountForTesting(session.connectionId), 0);
      final late = _buildExecSession();
      opening.complete(late);
      await tester.pump();
      verify(late.channel.destroy).called(kind == 'acp' ? 1 : 2);
    });
  }

  test('newest files are sorted across find batches with BSD and GNU stat', () async {
    final root = await Directory.systemTemp.createTemp('discovery-order-');
    addTearDown(() => root.delete(recursive: true));
    final older = File('${root.path}/older.jsonl')..writeAsStringSync('old');
    final middle = File('${root.path}/middle\tname.jsonl')
      ..writeAsStringSync('middle');
    final newest = File("${root.path}/newest 'quoted'.jsonl")
      ..writeAsStringSync('new');
    for (final (index, file) in [older, middle, newest].indexed) {
      file.setLastModifiedSync(DateTime.utc(2026, 1, index + 1));
    }
    final bin = Directory('${root.path}/bin')..createSync();
    final batchLog = File('${root.path}/batches');
    final find = File('${bin.path}/find')
      ..writeAsStringSync(
        '''#!/bin/sh\n'''
        r'''

while [ "$1" != '-exec' ]; do shift; done
shift
runner=$1
script=$3
for file in "$OLDER" "$MIDDLE" "$NEWEST"; do
  printf 'batch\n' >> "$BATCH_LOG"
  "$runner" -c "$script" sh "$file"
done
''',
      );
    final stat = File('${bin.path}/stat')
      ..writeAsStringSync(
        '''#!/bin/sh\n'''
        r'''

if [ "$STAT_STYLE" = native ]; then exec /usr/bin/stat "$@"; fi
if [ "$STAT_STYLE" = bsd ]; then [ "$1" = -f ] || exit 1
else [ "$1" = -c ] || exit 1; fi
format=$2
shift 2
for file do
  timestamp=$(/usr/bin/stat -c %Y "$file" 2>/dev/null || /usr/bin/stat -f %m "$file")
  if [ "$format" = %Y ]; then printf '%s\n' "$timestamp"
  else printf '%s\t%s\n' "$timestamp" "$file"; fi
done
''',
      );
    final chmod = await Process.run('chmod', ['+x', find.path, stat.path]);
    expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
    String listed(File file) =>
        '${file.lastModifiedSync().millisecondsSinceEpoch ~/ 1000}\t${file.path}\n';
    for (final style in ['gnu', 'bsd', 'native']) {
      batchLog.writeAsStringSync('');
      final result = await Process.run(
        'sh',
        ['-c', posixListNewestFilesCommand('find unused -type f', 2)],
        environment: {
          'PATH': '${bin.path}:/usr/bin:/bin',
          'STAT_STYLE': style,
          'OLDER': older.path,
          'MIDDLE': middle.path,
          'NEWEST': newest.path,
          'BATCH_LOG': batchLog.path,
        },
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(batchLog.readAsLinesSync(), ['batch', 'batch', 'batch']);
      expect(result.stdout, listed(newest) + listed(middle), reason: style);
    }
    final filtered = await Process.run(
      'sh',
      [
        '-c',
        posixListNewestFilesCommand(
          "find '${root.path}' -maxdepth 1 -name '*.jsonl' -type f "
          r'-exec grep -q -x -F new {} \;',
          2,
        ),
      ],
      environment: {'PATH': '/usr/bin:/bin'},
    );
    expect(filtered.exitCode, 0, reason: '${filtered.stderr}');
    expect(filtered.stdout, listed(newest));
  }, skip: Platform.isWindows);

  setUpAll(() {
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(SshExecPriority.low);
  });

  group('normalizeWorkingDirectoryForComparison', () {
    test('strips worktree branch segments from comparable paths', () {
      expect(
        normalizeWorkingDirectoryForComparison(
          '/Users/depoll/Code/flutty.worktrees/fix-session-resumption/lib',
        ),
        '/Users/depoll/Code/flutty/lib',
      );
    });
  });

  group('parseGitWorktreeRoots', () {
    test('extracts worktree paths from porcelain output', () {
      expect(
        parseGitWorktreeRoots('''
worktree /Users/depoll/Code/flutty
HEAD afdab6c
branch refs/heads/main

worktree /Users/depoll/Code/flutty.worktrees/fix-session-resumption
HEAD 1234567
branch refs/heads/fix/session-resumption
'''),
        [
          '/Users/depoll/Code/flutty',
          '/Users/depoll/Code/flutty.worktrees/fix-session-resumption',
        ],
      );
    });
  });

  group('buildRelatedWorkingDirectories', () {
    test('maps the active subdirectory across git worktrees', () {
      expect(
        buildRelatedWorkingDirectories(
          '/Users/depoll/Code/flutty.worktrees/fix-session-resumption/lib',
          gitRoot: '/Users/depoll/Code/flutty.worktrees/fix-session-resumption',
          gitWorktreeRoots: const [
            '/Users/depoll/Code/flutty',
            '/Users/depoll/Code/flutty.worktrees/feature-other',
          ],
        ),
        containsAll(<String>[
          '/Users/depoll/Code/flutty.worktrees/fix-session-resumption/lib',
          '/Users/depoll/Code/flutty/lib',
          '/Users/depoll/Code/flutty.worktrees/feature-other/lib',
          '/Users/depoll/Code/flutty.worktrees/feature-other',
        ]),
      );
    });
  });

  test(
    'root directory includes descendants and maps relative worktree paths',
    () {
      expect(matchesDiscoveredSessionWorkingDirectory('/', '/repo'), isTrue);
      expect(matchesDiscoveredSessionWorkingDirectory('/', '/'), isTrue);
      expect(
        matchesDiscoveredSessionWorkingDirectory('/repo', '/repository'),
        isFalse,
      );
      expect(
        buildRelatedWorkingDirectories(
          '/repo',
          gitRoot: '/',
          gitWorktreeRoots: const ['/', '/sibling'],
        ),
        contains('/sibling/repo'),
      );
      expect(
        scopeDiscoveredSessionsToWorkingDirectory(const [
          ToolSessionInfo(
            toolName: 'OpenCode',
            sessionId: 'root-child',
            workingDirectory: '/repo',
          ),
        ], '/').single.sessionId,
        'root-child',
      );
      expect(
        buildSqlWorkingDirectoryScopeClause(const [
          '/',
        ], columnName: 'directory'),
        contains("substr(directory, 1, length('/')) = '/'"),
      );
    },
  );

  group('matchesDiscoveredSessionWorkingDirectory', () {
    test('matches the main checkout from a sibling worktree', () {
      final relatedDirectories = buildRelatedWorkingDirectories(
        '/Users/depoll/Code/flutty.worktrees/fix-session-resumption',
        gitRoot: '/Users/depoll/Code/flutty.worktrees/fix-session-resumption',
        gitWorktreeRoots: const [
          '/Users/depoll/Code/flutty',
          '/Users/depoll/Code/flutty.worktrees/feature-other',
        ],
      );

      expect(
        matchesDiscoveredSessionWorkingDirectory(
          '/Users/depoll/Code/flutty.worktrees/fix-session-resumption',
          '/Users/depoll/Code/flutty',
          relatedWorkingDirectories: relatedDirectories,
        ),
        isTrue,
      );
      expect(
        matchesDiscoveredSessionWorkingDirectory(
          '/Users/depoll/Code/flutty.worktrees/fix-session-resumption',
          '/tmp/another-repo/flutty',
          relatedWorkingDirectories: relatedDirectories,
        ),
        isFalse,
      );
    });
  });

  group('resolveAgentSessionScopeWorkingDirectory', () {
    test('keeps the active project path when it already looks valid', () {
      expect(
        resolveAgentSessionScopeWorkingDirectory(
          activeWorkingDirectory: '/Users/depoll/Code/flutty',
          sessionWorkingDirectory: Uri.parse(
            'file:///Users/depoll/Code/flutty',
          ),
        ),
        '/Users/depoll/Code/flutty',
      );
    });

    test('falls back from Copilot state paths to the terminal cwd', () {
      expect(
        resolveAgentSessionScopeWorkingDirectory(
          activeWorkingDirectory: '/Users/depoll/.copilot/session-state/970e4099-a97c-456a-a6c2-408095060f72',
          sessionWorkingDirectory: Uri.parse(
            'file:///Users/depoll/Code/flutty',
          ),
        ),
        '/Users/depoll/Code/flutty',
      );
    });

    test('falls back from AI tool home directories to the terminal cwd', () {
      for (final statePath in const [
        '/Users/depoll/.copilot',
        '/Users/depoll/.local/share/opencode',
        '/Users/depoll/.gemini',
        '/Users/depoll/.claude/projects/demo',
        '/Users/depoll/.codex/sessions',
        '/Users/depoll/.cursor/chats/abc',
        '/Users/depoll/.pi/agent/sessions',
        '/Users/depoll/.hermes/state',
        '/Users/depoll/.openclaw/sessions',
        '/Users/depoll/.grok/sessions',
        '/Users/depoll/.local/share/muse/sessions',
      ]) {
        expect(
          resolveAgentSessionScopeWorkingDirectory(
            activeWorkingDirectory: statePath,
            sessionWorkingDirectory: Uri.parse(
              'file:///Users/depoll/Code/flutty',
            ),
          ),
          '/Users/depoll/Code/flutty',
          reason: 'Expected $statePath to be recognized as a tool state dir',
        );
      }
    });

    test('prefers a more specific terminal cwd over a broader pane cwd', () {
      expect(
        resolveAgentSessionScopeWorkingDirectory(
          activeWorkingDirectory: '/Users/depoll',
          sessionWorkingDirectory: Uri.parse(
            'file:///Users/depoll/Code/flutty',
          ),
        ),
        '/Users/depoll/Code/flutty',
      );
    });

    test('prefers the live terminal cwd when tmux metadata disagrees', () {
      expect(
        resolveAgentSessionScopeWorkingDirectory(
          activeWorkingDirectory: '/Users/depoll/Code/another-project',
          sessionWorkingDirectory: Uri.parse(
            'file:///Users/depoll/Code/flutty',
          ),
        ),
        '/Users/depoll/Code/flutty',
      );
    });

    test('drops temp-only paths when there is no terminal cwd fallback', () {
      expect(
        resolveAgentSessionScopeWorkingDirectory(
          activeWorkingDirectory: '/var/folders/demo/output',
        ),
        isNull,
      );
    });
  });

  group('resolveTmuxAiSessionScopeWorkingDirectory', () {
    test('prefers the live terminal cwd over stale tmux metadata', () {
      expect(
        resolveTmuxAiSessionScopeWorkingDirectory(
          liveTerminalWorkingDirectory: '/Users/depoll/Code/flutty',
          tmuxWorkingDirectory: '/Users/depoll/Code/another-project',
          sessionWorkingDirectory: Uri.parse(
            'file:///Users/depoll/Code/flutty',
          ),
        ),
        '/Users/depoll/Code/flutty',
      );
    });

    test('falls back to tmux metadata only when no live cwd exists', () {
      expect(
        resolveTmuxAiSessionScopeWorkingDirectory(
          tmuxWorkingDirectory: '/Users/depoll/Code/flutty',
        ),
        '/Users/depoll/Code/flutty',
      );
    });

    test('prefers the focused native chat cwd over stale terminal paths', () {
      expect(
        resolveTmuxAiSessionScopeWorkingDirectory(
          activeNativeWorkingDirectory: '/Users/depoll/Code/native-project',
          liveTerminalWorkingDirectory: '/Users/depoll/Code/terminal-project',
          tmuxWorkingDirectory: '/Users/depoll/Code/other-project',
          sessionWorkingDirectory: Uri.parse(
            'file:///Users/depoll/Code/terminal-project',
          ),
        ),
        '/Users/depoll/Code/native-project',
      );
    });

    test('falls back to terminal cwd when native cwd is empty', () {
      expect(
        resolveTmuxAiSessionScopeWorkingDirectory(
          activeNativeWorkingDirectory: '   ',
          liveTerminalWorkingDirectory: '/Users/depoll/Code/terminal-project',
        ),
        '/Users/depoll/Code/terminal-project',
      );
    });

    test('trusts an explicit native workspace under a temporary directory', () {
      expect(
        resolveTmuxAiSessionScopeWorkingDirectory(
          activeNativeWorkingDirectory: '/tmp/scratch-project',
          liveTerminalWorkingDirectory: '/Users/depoll/Code/terminal-project',
        ),
        '/tmp/scratch-project',
      );
    });
  });

  group('readClaudeHistoryWorkingDirectory', () {
    test('ignores malformed non-string directory metadata', () {
      expect(
        readClaudeHistoryWorkingDirectory({
          'directory': {'path': '/Users/depoll/Code/flutty'},
          'project': 42,
        }),
        isNull,
      );

      expect(
        readClaudeHistoryWorkingDirectory({
          'directory': 42,
          'project': '/Users/depoll/Code/flutty',
        }),
        '/Users/depoll/Code/flutty',
      );
    });
  });

  group('scopeDiscoveredSessionsToWorkingDirectory', () {
    test('keeps Git worktree sessions for every discovered agent', () {
      const tools = <String>[
        'Claude Code',
        'Copilot CLI',
        'Codex',
        'Antigravity',
        'Cursor Agent',
        'OpenCode',
        'Pi',
        'Hermes',
        'Grok Build',
        'Muse Code',
      ];
      final sessions = <ToolSessionInfo>[
        for (final tool in tools) ...[
          ToolSessionInfo(
            toolName: tool,
            sessionId: '$tool-worktree',
            workingDirectory: '/Users/depoll/worktrees/feature',
            summary: 'worktree',
          ),
          ToolSessionInfo(
            toolName: tool,
            sessionId: '$tool-unrelated',
            workingDirectory: '/tmp/unrelated',
            summary: 'unrelated',
          ),
        ],
      ];

      final scoped = scopeDiscoveredSessionsToWorkingDirectory(
        sessions,
        '/Users/depoll/Code/MonkeySSH',
        relatedWorkingDirectories: const [
          '/Users/depoll/Code/MonkeySSH',
          '/Users/depoll/worktrees/feature',
        ],
      );

      expect(scoped, hasLength(tools.length));
      expect(scoped.map((session) => session.toolName).toSet(), tools.toSet());
      expect(
        scoped.every((session) => session.sessionId.endsWith('-worktree')),
        isTrue,
      );
    });

    test('keeps providers that have no matching cwd metadata', () {
      final scopedSessions = scopeDiscoveredSessionsToWorkingDirectory(
        [
          ToolSessionInfo(
            toolName: 'Claude Code',
            sessionId: 'claude-match',
            workingDirectory: '/Users/depoll/Code/flutty',
            summary: 'Fix tmux filtering',
            lastActive: DateTime(2026, 4, 20, 12),
          ),
          ToolSessionInfo(
            toolName: 'Claude Code',
            sessionId: 'claude-other',
            workingDirectory: '/tmp/another-repo',
            summary: 'Other project',
            lastActive: DateTime(2026, 4, 20, 11),
          ),
          ToolSessionInfo(
            toolName: 'Codex',
            sessionId: 'codex-no-cwd',
            summary: 'Investigate session loading',
            lastActive: DateTime(2026, 4, 20, 10),
          ),
          ToolSessionInfo(
            toolName: 'Copilot CLI',
            sessionId: 'copilot-no-cwd',
            summary: 'Review recent tmux fixes',
            lastActive: DateTime(2026, 4, 20, 9),
          ),
        ],
        '/Users/depoll/Code/flutty.worktrees/feature-other',
        relatedWorkingDirectories: const [
          '/Users/depoll/Code/flutty.worktrees/feature-other',
          '/Users/depoll/Code/flutty',
        ],
      );

      expect(scopedSessions.map((session) => session.sessionId), [
        'claude-match',
        'codex-no-cwd',
        'copilot-no-cwd',
      ]);
    });
  });

  group('sortAndLimitDiscoveredSessions', () {
    test('sorts by recency before applying the cap', () {
      final limitedSessions = sortAndLimitDiscoveredSessions([
        ToolSessionInfo(
          toolName: 'Claude Code',
          sessionId: 'older',
          summary: 'older',
          lastActive: DateTime(2026, 4, 12),
        ),
        ToolSessionInfo(
          toolName: 'Claude Code',
          sessionId: 'newer',
          summary: 'newer',
          lastActive: DateTime(2026, 4, 13),
        ),
      ], 1);

      expect(limitedSessions.map((session) => session.sessionId), ['newer']);
    });
  });

  group('normalizeDiscoveredSessionInfo', () {
    for (final (summaries, expected) in [
      (
        [
          'Quoted "title"',
          '"Quoted" title',
          "Review 'title'",
          "Review users'",
          'Review `title`',
        ],
        'unchanged',
      ),
      (
        [
          '"Review title"',
          "'Review title'",
          '`Review title`',
          '"`Review title`"',
          '  "  Review   title  "  ',
        ],
        'Review title',
      ),
      (['"', "'", '`', "\"'`"], null),
    ]) {
      for (final summary in summaries) {
        test('normalizes summary quotes: $summary', () {
          final normalized = normalizeDiscoveredSessionInfo(
            ToolSessionInfo(
              toolName: 'Antigravity',
              sessionId: 'example',
              summary: summary,
            ),
          );
          if (expected == null) {
            expect(normalized, isNull);
          } else {
            expect(
              normalized?.summary,
              expected == 'unchanged' ? summary : expected,
            );
          }
        });
      }
    }

    test('drops unnamed sessions without usable fallback context', () {
      const info = ToolSessionInfo(
        toolName: 'Copilot CLI',
        sessionId: '12345678-1234-1234-1234-1234567890ab',
      );

      expect(normalizeDiscoveredSessionInfo(info), isNull);
    });

    test('falls back to working directory name when title is missing', () {
      const info = ToolSessionInfo(
        toolName: 'Copilot CLI',
        sessionId: '12345678-1234-1234-1234-1234567890ab',
        workingDirectory: '/Users/depoll/Code/flutty',
      );

      final normalized = normalizeDiscoveredSessionInfo(info);
      expect(normalized, isNotNull);
      expect(normalized!.summary, 'flutty');
    });

    test(
      'drops project-name-only summaries in current working directory view',
      () {
        const info = ToolSessionInfo(
          toolName: 'Copilot CLI',
          sessionId: '12345678-1234-1234-1234-1234567890ab',
          workingDirectory: '/Users/depoll/Code/flutty',
          summary: 'flutty',
        );

        expect(
          normalizeDiscoveredSessionInfo(
            info,
            activeWorkingDirectory: '/Users/depoll/Code/flutty',
          ),
          isNull,
        );
      },
    );

    test('keeps placeholder-like titles of tools without a fallback label', () {
      for (final title in ['New chat', 'New Agent']) {
        final normalized = normalizeDiscoveredSessionInfo(
          ToolSessionInfo(
            toolName: 'OpenCode',
            sessionId: 'ses_1',
            workingDirectory: '/Users/depoll/Code/flutty',
            summary: title,
          ),
          activeWorkingDirectory: '/Users/depoll/Code/flutty',
        );
        expect(normalized?.summary, title);
      }
    });

    test('drops directory fallback when the active working directory already matches', () {
      const info = ToolSessionInfo(
        toolName: 'Claude Code',
        sessionId: 'abcdef',
        workingDirectory: '/Users/depoll/Code/flutty',
      );

      expect(
        normalizeDiscoveredSessionInfo(
          info,
          activeWorkingDirectory: '/Users/depoll/Code/flutty',
        ),
        isNull,
      );
    });
  });

  group('buildResumeCommand', () {
    test('adds yolo mode when resuming supported sessions', () {
      const info = ToolSessionInfo(
        toolName: 'Codex',
        sessionId: '019dcbf6-c80e-7c30-b7fa-3d352bda8c4d',
        workingDirectory: '/Users/depoll/Code/flutty',
      );

      expect(
        AgentSessionDiscoveryService().buildResumeCommand(
          info,
          startInYoloMode: true,
        ),
        "cd '/Users/depoll/Code/flutty' && "
        "codex --yolo resume '019dcbf6-c80e-7c30-b7fa-3d352bda8c4d'",
      );
    });

    test('forwards launchProfile when resuming a profiled tool', () {
      const info = ToolSessionInfo(
        toolName: 'Hermes',
        sessionId: 'hermes-work-1',
        workingDirectory: '/Users/depoll/Code/flutty',
      );

      expect(
        AgentSessionDiscoveryService().buildResumeCommand(
          info,
          launchProfile: 'work',
        ),
        "cd '/Users/depoll/Code/flutty' && "
        "hermes --profile 'work' --resume 'hermes-work-1'",
      );
    });

    test('supports Windows resume commands without POSIX cd chaining', () {
      final discovery = AgentSessionDiscoveryService();
      const codex = ToolSessionInfo(
        toolName: 'Codex',
        sessionId: '019dcbf6-c80e-7c30-b7fa-3d352bda8c4d',
        workingDirectory: r'C:\Users\dev\repo',
      );
      final codexCmd = discovery.buildResumeCommand(codex, windows: true);
      expect(codexCmd, isNot(contains('cd ')));
      expect(codexCmd, contains('codex resume'));
      expect(codexCmd, contains('019dcbf6-c80e-7c30-b7fa-3d352bda8c4d'));

      const openCode = ToolSessionInfo(
        toolName: 'OpenCode',
        sessionId: 'ses_win_123',
        workingDirectory: r'C:\Users\dev\repo',
      );
      final openCodeYolo = discovery.buildResumeCommand(
        openCode,
        startInYoloMode: true,
        windows: true,
      );
      expect(openCodeYolo, isNot(contains('cd ')));
      final decodedOpenCodeYolo = decodeEncodedPowerShell(openCodeYolo);
      expect(decodedOpenCodeYolo, contains('OPENCODE_PERMISSION'));
      expect(decodedOpenCodeYolo, contains('--session'));
      expect(decodedOpenCodeYolo, contains('ses_win_123'));

      final openCode2Windows = discovery.buildResumeCommand(
        openCode,
        startInYoloMode: true,
        windows: true,
        executable: 'opencode2',
      );
      expect(
        decodeEncodedPowerShell(openCode2Windows),
        r"""$env:OPENCODE_PERMISSION='{"*":"allow"}'; & 'opencode2' --auto --session 'ses_win_123'""",
      );

      const copilot = ToolSessionInfo(
        toolName: 'Copilot CLI',
        sessionId: 'cop-123',
        workingDirectory: '/work/repo',
      );
      expect(
        discovery.buildResumeCommand(copilot, executable: 'github-copilot'),
        "cd '/work/repo' && 'github-copilot' --resume 'cop-123'",
      );
      expect(
        discovery.buildResumeCommand(
          copilot,
          windows: true,
          executable: 'github-copilot',
        ),
        'github-copilot --resume "cop-123"',
      );
    });

    test('scopeDiscoveredSessions respects originWorkingDirectory', () {
      final discovery = AgentSessionDiscoveryService();
      final relocated = ToolSessionInfo(
        toolName: 'Pi',
        sessionId: 'pi-relocated',
        workingDirectory: '/Users/dev/other-worktree',
        originWorkingDirectory: '/Users/dev/repo',
        summary: 'Relocated Pi task',
        lastActive: DateTime.utc(2026, 4, 12, 12),
      );
      final local = ToolSessionInfo(
        toolName: 'Codex',
        sessionId: 'codex-local',
        workingDirectory: '/Users/dev/repo',
        summary: 'Local Codex task',
        lastActive: DateTime.utc(2026, 4, 12, 11),
      );
      final unrelated = ToolSessionInfo(
        toolName: 'Claude Code',
        sessionId: 'claude-other',
        workingDirectory: '/Users/dev/unrelated',
        summary: 'Unrelated task',
        lastActive: DateTime.utc(2026, 4, 12, 13),
      );

      final scoped = discovery.scopeDiscoveredSessions(
        [relocated, local, unrelated],
        workingDirectory: '/Users/dev/repo',
        max: 10,
      );
      expect(scoped.map((info) => info.sessionId), [
        'pi-relocated',
        'codex-local',
      ]);
    });

    test(
      'registers all session-discovery adapters and collects CODEX_HOME',
      () {
        final discovery = AgentSessionDiscoveryService();
        expect(discovery.registeredAdapterTools, [
          AgentLaunchTool.openCode,
          AgentLaunchTool.codex,
          AgentLaunchTool.copilotCli,
          AgentLaunchTool.claudeCode,
          AgentLaunchTool.antigravity,
          AgentLaunchTool.cursorAgent,
          AgentLaunchTool.pi,
          AgentLaunchTool.hermes,
          AgentLaunchTool.grokBuild,
          AgentLaunchTool.museCode,
        ]);

        final captured = parseProfileEnvironmentCapture(
          _capturedEnvironment({
            'PATH': '/usr/bin',
            'CODEX_HOME': '/custom/codex',
            'OPENCODE_DB': '/custom/opencode.db',
            'HERMES_HOME': '/custom/hermes',
            'GROK_HOME': '/custom/grok',
            'XDG_DATA_HOME': '/custom/xdg',
          }),
        );
        expect(captured, contains("export CODEX_HOME='/custom/codex'"));
        expect(captured, contains("export OPENCODE_DB='/custom/opencode.db'"));
        expect(captured, contains("export HERMES_HOME='/custom/hermes'"));
        expect(captured, contains("export GROK_HOME='/custom/grok'"));
        expect(captured, contains("export XDG_DATA_HOME='/custom/xdg'"));
      },
    );
  });

  group('compareDiscoveredSessionsByRecency', () {
    test('sorts newest first and leaves untimestamped sessions last', () {
      final sessions = [
        ToolSessionInfo(
          toolName: 'OpenCode',
          sessionId: '3',
          summary: 'older',
          lastActive: DateTime(2026, 4, 10),
        ),
        const ToolSessionInfo(
          toolName: 'Copilot CLI',
          sessionId: '2',
          summary: 'no timestamp',
        ),
        ToolSessionInfo(
          toolName: 'Claude Code',
          sessionId: '1',
          summary: 'newest',
          lastActive: DateTime(2026, 4, 12),
        ),
      ];

      final sortedSessions = sessions.toList()
        ..sort(compareDiscoveredSessionsByRecency);

      expect(sortedSessions.map((session) => session.sessionId), [
        '1',
        '3',
        '2',
      ]);
    });
  });

  group('parseCopilotWorkspaceYamlMetadata', () {
    test('reads multiline summary blocks and updated_at timestamps', () {
      final metadata = parseCopilotWorkspaceYamlMetadata('''
id: example
cwd: /Users/depoll/Code/flutty
summary: |-
  Fix Handlebar Jitter And Tmux Animation
  With extra detail on the next line
updated_at: 2026-04-14T01:02:03.000Z
''');

      expect(metadata.summary, 'Fix Handlebar Jitter And Tmux Animation');
      expect(metadata.workingDirectory, '/Users/depoll/Code/flutty');
      expect(metadata.updatedAt, DateTime.parse('2026-04-14T01:02:03.000Z'));
    });

    test('falls back to repository and branch when summary is missing', () {
      final metadata = parseCopilotWorkspaceYamlMetadata('''
id: example
cwd: /Users/depoll/Code/flutty
repository: depollsoft/MonkeySSH
branch: main
updated_at: 2026-04-14T01:02:03.000Z
''');

      expect(metadata.summary, 'depollsoft/MonkeySSH (main)');
      expect(metadata.workingDirectory, '/Users/depoll/Code/flutty');
      expect(metadata.updatedAt, DateTime.parse('2026-04-14T01:02:03.000Z'));
    });

    test('prefers user-provided session names when summary is missing', () {
      final metadata = parseCopilotWorkspaceYamlMetadata('''
id: example
name: Fix active session labels
repository: depollsoft/MonkeySSH
branch: main
''');

      expect(metadata.summary, 'Fix active session labels');
    });

    test('normalizes inline summary text to a single display line', () {
      final metadata = parseCopilotWorkspaceYamlMetadata('''
summary:   Add   PR preview   commit list   
cwd: /tmp/demo
''');

      expect(metadata.summary, 'Add PR preview commit list');
      expect(metadata.workingDirectory, '/tmp/demo');
      expect(metadata.updatedAt, isNull);
    });
  });

  group('buildSqlWorkingDirectoryScopeClause', () {
    test('uses exact prefix predicates instead of LIKE wildcards', () {
      final clause = buildSqlWorkingDirectoryScopeClause(const [
        '/Users/depoll/Code/my_repo',
      ], columnName: 'directory');

      expect(clause, isNotNull);
      expect(clause, isNot(contains('LIKE')));
      expect(
        clause,
        contains(
          "substr(directory, 1, length('/Users/depoll/Code/my_repo/')) = '/Users/depoll/Code/my_repo/'",
        ),
      );
    });
  });

  group('DiscoveredSessionsResult', () {
    test('formats a readable failure message', () {
      final result = DiscoveredSessionsResult(
        sessions: const [],
        failedTools: const {'Codex', 'Antigravity'},
      );

      expect(
        result.failureMessage,
        'Could not load Antigravity and Codex sessions.',
      );
    });

    test('formats single-tool failures and keeps no-failure states quiet', () {
      expect(
        DiscoveredSessionsResult(
          sessions: const [],
          failedTools: const {'Claude Code'},
        ).failureMessage,
        'Could not load Claude Code sessions.',
      );
      expect(
        DiscoveredSessionsResult(sessions: const []).failureMessage,
        isNull,
      );
    });

    test('tracks attempted tools separately for placeholder rows', () {
      final result = DiscoveredSessionsResult(
        sessions: const [],
        attemptedTools: const {'Claude Code', 'Copilot CLI'},
      );

      expect(result.hasFailures, isFalse);
      expect(result.attemptedTools, {'Claude Code', 'Copilot CLI'});
    });
  });

  group('shouldSurfaceDiscoveryFailure', () {
    test('suppresses partial failures when sessions still loaded', () {
      expect(
        shouldSurfaceDiscoveryFailure(hadError: true, loadedSessionCount: 3),
        isFalse,
      );
    });

    test('suppresses healthy empty discovery results', () {
      expect(
        shouldSurfaceDiscoveryFailure(hadError: false, loadedSessionCount: 0),
        isFalse,
      );
    });
  });

  group('parseCodexRolloutMetadata', () {
    test('prefers the structured user_message event over input_text noise', () {
      final metadata = parseCodexRolloutMetadata('''
{"timestamp":"2026-04-12T21:07:44.781Z","type":"session_meta","payload":{"id":"019d8385-487f-72c1-9abf-766ffc76deff","cwd":"/Users/depoll/Code/flutty"}}
{"timestamp":"2026-04-12T21:07:45.000Z","type":"response_item","payload":{"type":"message","content":[{"type":"input_text","text":"<permissions instructions>"}]}}
{"timestamp":"2026-04-12T21:07:48.390Z","type":"event_msg","payload":{"type":"user_message","message":"rename this session","images":[]}}
''');

      expect(metadata.parsedAny, isTrue);
      expect(metadata.sessionId, '019d8385-487f-72c1-9abf-766ffc76deff');
      expect(metadata.workingDirectory, '/Users/depoll/Code/flutty');
      expect(metadata.summary, 'rename this session');
      expect(metadata.updatedAt, DateTime.parse('2026-04-12T21:07:44.781Z'));
    });

    test('reads Codex 0.160 prompts after the injected context', () {
      final metadata = parseCodexRolloutMetadata(r'''
{"timestamp":"2026-10-01T09:00:00.000Z","type":"session_meta","payload":{"id":"01a0fb23-0000-7000-8000-000000000000","cwd":"/work"}}
{"timestamp":"2026-10-01T09:00:01.000Z","type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"Developer text"}]}}
{"timestamp":"2026-10-01T09:00:02.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for /work\n..."},{"type":"input_text","text":"<environment_context>\n</environment_context>"}]}}
{"timestamp":"2026-10-01T09:00:03.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<image name=[Image #1]>"},{"type":"input_image","image_url":"data:"},{"type":"input_text","text":"</image>"},{"type":"input_text","text":"  <div> breaks the layout  "}]}}
{"timestamp":"2026-10-01T09:00:04.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Second prompt"}]}}
''');

      expect(metadata.sessionId, '01a0fb23-0000-7000-8000-000000000000');
      // A prompt that starts with markup is still the user's.
      expect(metadata.summary, '<div> breaks the layout');
    });

    test('reads the leading fields of records a byte limit cut', () {
      final metadata = parseCodexRolloutMetadata(r'''
{"timestamp":"2026-10-01T09:00:00.000Z","type":"session_meta","payload":{"id":"01a0fb23-0000-7000-8000-000000000000","cwd":"/work","base_instructions":"You are Codex, a coding ag
{"timestamp":"2026-10-01T09:00:02.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for /work\n\nAlways run the te
{"timestamp":"2026-10-01T09:00:03.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Rework the importer so that it
''');

      expect(metadata.sessionId, '01a0fb23-0000-7000-8000-000000000000');
      expect(metadata.workingDirectory, '/work');
      expect(metadata.updatedAt, DateTime.parse('2026-10-01T09:00:00.000Z'));
      // The injected instructions are still recognised by their opening.
      expect(metadata.summary, 'Rework the importer so that it');
    });
  });

  group('parseClaudeSessionMetadata', () {
    test('extracts the first real user prompt and ignores slash commands', () {
      final metadata = parseClaudeSessionMetadata('''
{"type":"user","isMeta":false,"message":{"role":"user","content":"/exit"}}
{"type":"user","isMeta":false,"message":{"role":"user","content":"Fix the tmux session list loading bug"}}
''');

      expect(metadata.parsedAny, isTrue);
      expect(metadata.userSummary, 'Fix the tmux session list loading bug');
    });

    test('preserves explicit metadata fields when present', () {
      final metadata = parseClaudeSessionMetadata('''
{"customTitle":"Investigate slow AI session loading","agentName":"Opus","lastPrompt":"ignored"}
''');

      expect(metadata.customTitle, 'Investigate slow AI session loading');
      expect(metadata.agentName, 'Opus');
      expect(metadata.lastPrompt, 'ignored');
    });

    test(
      'prefers the latest metadata fields while keeping the first prompt',
      () {
        final metadata = parseClaudeSessionMetadata('''
{"type":"user","isMeta":false,"message":{"role":"user","content":"Original prompt"}}
{"customTitle":"Initial title","lastPrompt":"older"}
{"customTitle":"Renamed title","lastPrompt":"newer"}
''');

        expect(metadata.userSummary, 'Original prompt');
        expect(metadata.customTitle, 'Renamed title');
        expect(metadata.lastPrompt, 'newer');
      },
    );

    test('reads the leading fields of a record a byte limit cut', () {
      final metadata = parseClaudeSessionMetadata('''
{"type":"user","message":{"role":"user","content":"A pasted prompt that runs past the li
{"type":"user","isMeta":false,"message":{"role":"user","content":"Second prompt"}}
{"type":"last-prompt","lastPrompt":"Ship the fi
''');

      expect(metadata.parsedAny, isTrue);
      // The cut record may be a message Claude injected: `isMeta` can follow
      // the content.
      expect(metadata.userSummary, 'Second prompt');
      expect(metadata.lastPrompt, 'Ship the fi');
    });

    test('extracts aiTitle and updates it when newer records appear', () {
      final metadata = parseClaudeSessionMetadata('''
{"type":"user","isMeta":false,"message":{"role":"user","content":"Initial user prompt"}}
{"type":"ai-title","aiTitle":"Generated title"}
{"type":"last-prompt","lastPrompt":"Follow up prompt"}
{"type":"ai-title","aiTitle":"Refined AI title"}
''');

      expect(metadata.parsedAny, isTrue);
      expect(metadata.customTitle, isNull);
      expect(metadata.agentName, isNull);
      expect(metadata.aiTitle, 'Refined AI title');
      expect(metadata.lastPrompt, 'Follow up prompt');
      expect(metadata.userSummary, 'Initial user prompt');
    });
  });

  group('parseAntigravitySessionMetadata', () {
    test('uses stored summary, sessionId, workingDirectory, and updatedAt', () {
      final metadata = parseAntigravitySessionMetadata('''
{
  "id": "e4adef4c-bdaf-4dcb-9e81-ae9107f2ecf3",
  "summary": "Fix some bugs",
  "workingDirectory": "/Users/depoll/Code/flutty",
  "updatedAt": "2026-04-12T21:29:53.292Z"
}
''');

      expect(metadata.parsedAny, isTrue);
      expect(metadata.sessionId, 'e4adef4c-bdaf-4dcb-9e81-ae9107f2ecf3');
      expect(metadata.summary, 'Fix some bugs');
      expect(metadata.workingDirectory, '/Users/depoll/Code/flutty');
      expect(metadata.updatedAt, DateTime.parse('2026-04-12T21:29:53.292Z'));
    });

    test('prefers history display names over stale summaries', () {
      final metadata = parseAntigravitySessionMetadata('''
{
  "id": "e4adef4c-bdaf-4dcb-9e81-ae9107f2ecf3",
  "display": "Updated session name",
  "summary": "Original summary"
}
''');

      expect(metadata.parsedAny, isTrue);
      expect(metadata.summary, 'Updated session name');
    });

    for (final (name, uri, expectedPath) in [
      (
        'extracts working directory from nested folderUri',
        'file:///Users/depoll/Code/flutty',
        '/Users/depoll/Code/flutty',
      ),
      (
        'decodes percent-encoded folderUri paths',
        'file:///Users/depoll/My%20Code/flutty',
        '/Users/depoll/My Code/flutty',
      ),
      (
        'maps Windows drive-letter folderUri to a backslash path',
        'file:///C:/Users/demo/My%20Repo',
        r'C:\Users\demo\My Repo',
      ),
    ]) {
      test(name, () {
        final metadata = parseAntigravitySessionMetadata('''
{
  "id": "e4adef4c-bdaf-4dcb-9e81-ae9107f2ecf3",
  "name": "Untitled",
  "projectResources": {
    "resources": [
      {"gitFolder": {"folderUri": "$uri", "allowWrite": true}}
    ]
  }
}
''');

        expect(metadata.parsedAny, isTrue);
        expect(metadata.workingDirectory, expectedPath);
      });
    }

    test('falls back to name when it is an absolute path', () {
      final metadata = parseAntigravitySessionMetadata('''
{
  "id": "e4adef4c-bdaf-4dcb-9e81-ae9107f2ecf3",
  "name": "/Users/depoll/Code/flutty"
}
''');

      expect(metadata.parsedAny, isTrue);
      expect(metadata.workingDirectory, '/Users/depoll/Code/flutty');
    });

    test(
      'extracts metadata from a truncated JSON prefix (partial parsing)',
      () {
        final metadata = parseAntigravitySessionMetadata('''
{
  "id": "e4adef4c-bdaf-4dcb-9e81-ae9107f2ecf3",
  "name": "/Users/depoll/Code/flutty",
  "folderUri": "file:///Users/depoll/Code/flutty",
  "updatedAt": "2026-04-12T21:29:53.2
''');

        expect(metadata.parsedAny, isTrue);
        expect(metadata.sessionId, 'e4adef4c-bdaf-4dcb-9e81-ae9107f2ecf3');
        expect(metadata.summary, '/Users/depoll/Code/flutty');
        expect(metadata.workingDirectory, '/Users/depoll/Code/flutty');
      },
    );

    test('sets parsedAny to false when no recognized fields are present', () {
      final metadata = parseAntigravitySessionMetadata('''
{
  "unknownField": "value"
}
''');

      expect(metadata.parsedAny, isFalse);
    });
  });

  group('parseGrokSessionMetadata', () {
    test('uses generated title, authoritative info, and last activity', () {
      final metadata = parseGrokSessionMetadata('''
{
  "info": {
    "id": "019f6cb5-f7e4-7bc1-bb25-9985af59619e",
    "cwd": "/Users/depoll/Code/flutty"
  },
  "session_summary": "Older summary",
  "generated_title": "Fix Grok session resumption",
  "created_at": "2026-08-14T20:00:00Z",
  "updated_at": "2026-08-14T20:05:00Z",
  "last_active_at": "2026-08-14T20:04:00Z"
}
''');

      expect(metadata.parsedAny, isTrue);
      expect(metadata.sessionId, '019f6cb5-f7e4-7bc1-bb25-9985af59619e');
      expect(metadata.summary, 'Fix Grok session resumption');
      expect(metadata.workingDirectory, '/Users/depoll/Code/flutty');
      expect(metadata.updatedAt, DateTime.parse('2026-08-14T20:04:00Z'));
      expect(metadata.isHidden, isFalse);
    });

    test('falls back to session summary and identifies hidden subagents', () {
      final metadata = parseGrokSessionMetadata('''
{
  "info": {"id": "child", "cwd": "/tmp/repo"},
  "session_summary": "Child work",
  "updated_at": "2026-08-14T20:05:00Z",
  "session_kind": "subagent"
}
''');

      expect(metadata.summary, 'Child work');
      expect(metadata.isHidden, isTrue);
    });

    test('honors an explicit hidden boolean over the session kind', () {
      final visibleSubagent = parseGrokSessionMetadata('''
{
  "info": {"id": "child", "cwd": "/tmp/repo"},
  "session_kind": "subagent",
  "hidden": false
}
''');
      final hiddenRoot = parseGrokSessionMetadata('''
{
  "info": {"id": "root", "cwd": "/tmp/repo"},
  "session_kind": "root",
  "hidden": true
}
''');

      expect(visibleSubagent.isHidden, isFalse);
      expect(hiddenRoot.isHidden, isTrue);
    });

    test('rejects malformed metadata', () {
      expect(parseGrokSessionMetadata('{broken').parsedAny, isFalse);
    });
  });

  group('parsePiSessionHeader', () {
    test('reads id, cwd, and timestamp from the first session record', () {
      final header = parsePiSessionHeader('''
{"type":"session","version":3,"id":"01JYX7","timestamp":"2026-04-12T21:07:44.781Z","cwd":"/Users/depoll/Code/MonkeySSH"}
''');

      expect(header.valid, isTrue);
      expect(header.sessionId, '01JYX7');
      expect(header.workingDirectory, '/Users/depoll/Code/MonkeySSH');
      expect(header.createdAt, DateTime.parse('2026-04-12T21:07:44.781Z'));
    });

    test('ignores every record after the first line', () {
      final header = parsePiSessionHeader('''
{"type":"session","id":"01JYX7","cwd":"/Users/depoll/Code/MonkeySSH"}
{"type":"session","id":"WRONG","cwd":"/tmp/wrong"}
{"type":"message","message":{"role":"user","content":"private prompt"}}
''');

      expect(header.valid, isTrue);
      expect(header.sessionId, '01JYX7');
      expect(header.workingDirectory, '/Users/depoll/Code/MonkeySSH');
    });

    test('rejects malformed, non-session, and incomplete first records', () {
      expect(parsePiSessionHeader('not json').valid, isFalse);
      expect(
        parsePiSessionHeader('{"type":"message","id":"x"}').valid,
        isFalse,
      );
      expect(
        parsePiSessionHeader('{"type":"session","id":"x"}').valid,
        isFalse,
      );
    });
  });

  group('parsePiSessionLabelOutput', () {
    test('decodes and normalizes identifiable labels', () {
      const firstPath = '/tmp/first.jsonl';
      const secondPath = '/tmp/second.jsonl';
      final output =
          '$firstPath\x1f${base64Encode(utf8.encode('Named session'))}\n'
          '$secondPath\x1f${base64Encode(utf8.encode('  First user\nrequest  '))}\n';

      expect(parsePiSessionLabelOutput(output), {
        firstPath: 'Named session',
        secondPath: 'First user request',
      });
    });

    test('skips malformed records without dropping valid labels', () {
      const path = '/tmp/valid.jsonl';
      final output =
          'missing-separator\n'
          '/tmp/broken.jsonl\x1fnot-base64!\n'
          '$path\x1f${base64Encode(utf8.encode('Useful prompt'))}\n';

      expect(parsePiSessionLabelOutput(output), {path: 'Useful prompt'});
    });
  });

  group('piEncodedSessionDirectoryName', () {
    test('matches the bucket Pi stores sessions for a directory in', () {
      expect(
        piEncodedSessionDirectoryName('/Users/depoll/Code/MonkeySSH'),
        '--Users-depoll-Code-MonkeySSH--',
      );
    });

    test('ignores a trailing slash so scoping still matches', () {
      expect(
        piEncodedSessionDirectoryName('/Users/depoll/Code/MonkeySSH/'),
        piEncodedSessionDirectoryName('/Users/depoll/Code/MonkeySSH'),
      );
    });

    test('returns null when there is no directory to encode', () {
      expect(piEncodedSessionDirectoryName(null), isNull);
      expect(piEncodedSessionDirectoryName('  '), isNull);
    });
  });

  group('discoveredSessionMatchesScope', () {
    const info = ToolSessionInfo(
      toolName: 'Pi',
      sessionId: 'a',
      workingDirectory: '/home/dev/worktree',
      originWorkingDirectory: '/home/dev/project',
    );

    test('matches the directory a session was relocated out of', () {
      expect(discoveredSessionMatchesScope(info, '/home/dev/project'), isTrue);
    });

    test('matches the directory a session currently records', () {
      expect(discoveredSessionMatchesScope(info, '/home/dev/worktree'), isTrue);
    });

    test('rejects an unrelated directory', () {
      expect(discoveredSessionMatchesScope(info, '/home/dev/other'), isFalse);
    });
  });

  group('parseSeparatedSessionRows', () {
    test('maps separated columns onto session metadata', () {
      final sessions = parseSeparatedSessionRows(
        '${<String>['20250305_091523_a1b2c3', 'Refactor auth', '/Users/depoll/Code/flutty', '1783405351'].join('\x1f')}\n',
        toolName: 'Hermes',
      );

      expect(sessions, hasLength(1));
      expect(sessions.single.toolName, 'Hermes');
      expect(sessions.single.sessionId, '20250305_091523_a1b2c3');
      expect(sessions.single.summary, 'Refactor auth');
      expect(sessions.single.workingDirectory, '/Users/depoll/Code/flutty');
      expect(
        sessions.single.lastActive,
        DateTime.fromMillisecondsSinceEpoch(1783405351000),
      );
    });

    test('tolerates empty titles, cwd, and timestamps', () {
      final sessions = parseSeparatedSessionRows(
        '20250305_091523_a1b2c3\x1f\x1f\x1f0\n\n',
        toolName: 'OpenCode',
      );

      expect(sessions, hasLength(1));
      expect(sessions.single.toolName, 'OpenCode');
      expect(sessions.single.workingDirectory, isNull);
      expect(sessions.single.lastActive, isNull);
      expect(sessions.single.summary, isNull);
    });

    test('skips malformed rows without an id', () {
      final sessions = parseSeparatedSessionRows(
        '\x1fno id\x1f/tmp\x1f1\nbroken\n',
        toolName: 'Hermes',
      );

      expect(sessions, isEmpty);
    });

    test('keeps a row whose time is past the DateTime range', () {
      final sessions = parseSeparatedSessionRows(
        'far\x1fFar future\x1f/tmp\x1f99999999999999999999\n'
        'near\x1fNear limit\x1f/tmp\x1f9999999999999999999\n',
        toolName: 'OpenCode',
      );

      expect(sessions.map((session) => session.sessionId), ['far', 'near']);
      expect(sessions.map((session) => session.lastActive), [null, null]);
    });

    test('rejects noise and the pieces of a row a line break split', () {
      final sessions = parseSeparatedSessionRows(
        'Error: in prepare, no such table: sessions\n'
        'Last login\x1ffrom\x1fsomewhere\n'
        'not an id\x1fTitle\x1f/tmp\x1f1783405351\n'
        'abc\x1fTitle\x1f/tmp\x1fyesterday\n'
        'abc\x1fTitle\x1f/tmp\x1f1783405351\x1fextra\n'
        // A title with a line break, as sqlite3 prints it unflattened.
        '20250305_091523_a1b2c3\x1fFirst line\n'
        'second line\x1f/Users/depoll/Code/flutty\x1f1783405351\n',
        toolName: 'Hermes',
      );

      expect(sessions, isEmpty);
    });
  });

  group('parseCursorSessionMetadata', () {
    test('uses title, cwd, and updatedAtMs epoch milliseconds', () {
      final metadata = parseCursorSessionMetadata('''
{
  "schemaVersion": 1,
  "createdAtMs": 1783404550969,
  "hasConversation": true,
  "title": "Copilot Theming Fix",
  "updatedAtMs": 1783405351095,
  "cwd": "/Users/depoll/Code/flutty"
}
''');

      expect(metadata.parsedAny, isTrue);
      expect(metadata.summary, 'Copilot Theming Fix');
      expect(metadata.workingDirectory, '/Users/depoll/Code/flutty');
      expect(metadata.hasConversation, isTrue);
      expect(
        metadata.updatedAt,
        DateTime.fromMillisecondsSinceEpoch(1783405351095),
      );
    });

    test('falls back to createdAtMs when updatedAtMs is absent', () {
      final metadata = parseCursorSessionMetadata('''
{
  "createdAtMs": 1783404550969,
  "title": "New chat",
  "cwd": "/tmp/project"
}
''');

      expect(metadata.parsedAny, isTrue);
      expect(
        metadata.updatedAt,
        DateTime.fromMillisecondsSinceEpoch(1783404550969),
      );
    });

    test('marks empty chats as not having a conversation', () {
      final metadata = parseCursorSessionMetadata('''
{
  "title": "Empty",
  "hasConversation": false,
  "cwd": "/tmp/project"
}
''');

      expect(metadata.hasConversation, isFalse);
    });

    test('defaults hasConversation to true and parsedAny false on garbage', () {
      final metadata = parseCursorSessionMetadata('not json');
      expect(metadata.parsedAny, isFalse);
      expect(metadata.hasConversation, isTrue);
      expect(metadata.isSubagent, isFalse);
    });

    test('marks subagent chats', () {
      expect(
        parseCursorSessionMetadata(
          '{"createdAtMs":1783404550969,"isSubagent":true}',
        ).isSubagent,
        isTrue,
      );
      expect(
        parseCursorSessionMetadata('{"createdAtMs":1783404550969}').isSubagent,
        isFalse,
      );
    });
  });

  group('parseCursorPromptHistoryTail', () {
    test('reads the oldest prompt of a whole file', () {
      expect(
        parseCursorPromptHistoryTail(
          const JsonEncoder.withIndent('  ')
              .convert(['Newest prompt', 'Oldest prompt']),
        ),
        'Oldest prompt',
      );
      expect(
        parseCursorPromptHistoryTail('["Newest prompt","Oldest prompt"]'),
        'Oldest prompt',
      );
    });

    test('reads the oldest request from the tail of a longer file', () {
      expect(
        parseCursorPromptHistoryTail(
          '  "Later prompt",\n'
          '  "Refactor the parser\\nand keep it fast",\n'
          '  "/model gpt-5"\n'
          ']',
        ),
        'Refactor the parser',
      );
      // The first line of a tail can be the end of a cut prompt.
      expect(
        parseCursorPromptHistoryTail('of a cut prompt",\n  "Oldest"\n]'),
        'Oldest',
      );
    });

    test('keeps prompts that open with a path or markup', () {
      expect(
        parseCursorPromptHistoryTail(
          '[\n  "Newer",\n  "/Users/depoll/app.ts fails to build"\n]',
        ),
        '/Users/depoll/app.ts fails to build',
      );
      expect(
        parseCursorPromptHistoryTail('[\n  "<div> is misaligned"\n]'),
        '<div> is misaligned',
      );
    });

    test('ignores a tail cut short before the end of the array', () {
      expect(parseCursorPromptHistoryTail('  "Newer",\n  "Older"'), isNull);
    });

    test('returns null without a usable prompt', () {
      expect(parseCursorPromptHistoryTail(''), isNull);
      expect(parseCursorPromptHistoryTail('[]'), isNull);
      expect(parseCursorPromptHistoryTail('[\n  "/clear"\n]'), isNull);
      expect(parseCursorPromptHistoryTail('not json'), isNull);
      expect(parseCursorPromptHistoryTail('{"prompt":"Hi"}'), isNull);
    });
  });

  group('parseOpenCodeStorageSessionMetadata', () {
    test('maps JSON storage sessions to unified metadata', () {
      final metadata = parseOpenCodeStorageSessionMetadata(r'''
{
  "id": "ses_123",
  "directory": "C:\\Users\\demo\\repo",
  "title": "Fix Windows discovery",
  "time": {"updated": 1770000000000}
}
''');

      expect(metadata.parsedAny, isTrue);
      expect(metadata.sessionId, 'ses_123');
      expect(metadata.workingDirectory, r'C:\Users\demo\repo');
      expect(metadata.summary, 'Fix Windows discovery');
      expect(
        metadata.updatedAt,
        DateTime.fromMillisecondsSinceEpoch(1770000000000),
      );
      expect(metadata.parentId, isNull);
      expect(metadata.isArchived, isFalse);
    });

    test('identifies archived child sessions', () {
      final metadata = parseOpenCodeStorageSessionMetadata('''
{
  "id": "child",
  "parentID": "parent",
  "time": {"archived": 1770000000000}
}
''');

      expect(metadata.parentId, 'parent');
      expect(metadata.isArchived, isTrue);
    });
  });

  group('decodeTruncatedJsonObject', () {
    test('keeps the text of a string value that was cut', () {
      expect(
        decodeTruncatedJsonObject(
          '{"type":"user","message":{"role":"user","content":"Fix the bu',
        ),
        {
          'type': 'user',
          'message': {'role': 'user', 'content': 'Fix the bu'},
        },
      );
      expect(
        decodeTruncatedJsonObject(
          '{"payload":{"content":[{"type":"input_text","text":"# AGENTS',
        ),
        {
          'payload': {
            'content': [
              {'type': 'input_text', 'text': '# AGENTS'},
            ],
          },
        },
      );
    });

    test('drops a value, key or escape that the cut left unfinished', () {
      expect(decodeTruncatedJsonObject('{"a":1,"b'), {'a': 1});
      expect(decodeTruncatedJsonObject('{"a":1,"b":'), {'a': 1});
      // 12 may be the start of a longer number.
      expect(decodeTruncatedJsonObject('{"a":1,"b":12'), {'a': 1});
      expect(decodeTruncatedJsonObject('{"a":1,"b":tru'), {'a': 1});
      expect(decodeTruncatedJsonObject(r'{"a":"x\'), {'a': 'x'});
      expect(decodeTruncatedJsonObject(r'{"a":"x\u00'), {'a': 'x'});
      expect(decodeTruncatedJsonObject(r'{"a":"x\"y'), {'a': 'x"y'});
      // A cut inside a multi-byte character decodes to U+FFFD.
      expect(decodeTruncatedJsonObject('{"a":"é�'), {'a': 'é'});
      expect(decodeTruncatedJsonObject('{"a":{"b":[1,2'), {
        'a': {
          'b': [1],
        },
      });
    });

    test('rejects text that does not start an object', () {
      expect(decodeTruncatedJsonObject(''), isNull);
      expect(decodeTruncatedJsonObject('[1,2'), isNull);
      expect(decodeTruncatedJsonObject('tail of a record"}'), isNull);
      expect(decodeTruncatedJsonObject('{"a":1]'), isNull);
    });
  });

  group('parseProfileEnvironmentCapture', () {
    test('exports the captured variables in a fixed order', () {
      final prefix = parseProfileEnvironmentCapture(
        'banner from a login script\n'
        '${_capturedEnvironment({'HERMES_HOME': '/data/her mes', 'PATH': "/opt/it's/bin:/usr/bin", 'AWS_SECRET_ACCESS_KEY': 'never read'})}\n',
      );

      expect(
        prefix,
        'export PATH=${shellEscapePosix("/opt/it's/bin:/usr/bin")}; '
        "export HERMES_HOME='/data/her mes'; ",
      );
    });

    test('rejects a capture that was cut short or has no PATH', () {
      final complete = _capturedEnvironment({'PATH': '/usr/bin'});
      expect(parseProfileEnvironmentCapture(complete), isNotNull);
      expect(
        parseProfileEnvironmentCapture(
          complete.replaceFirst('$_environmentCaptureMarker:done', ''),
        ),
        isNull,
      );
      expect(
        parseProfileEnvironmentCapture(
          _capturedEnvironment({'XDG_DATA_HOME': '/data'}),
        ),
        isNull,
      );
      expect(parseProfileEnvironmentCapture(''), isNull);
    });
  });

  group('posixSnapshotBatches', () {
    test('keeps a command within the batch budget', () {
      // Claude: two 16 KiB segments per transcript.
      expect(posixSnapshotBatches(64, perFileBytes: 32 * 1024), (
        batchSize: 22,
        batchCount: 3,
      ));
      // Small files still share one command, up to the batch size.
      expect(posixSnapshotBatches(48, perFileBytes: 2048), (
        batchSize: 40,
        batchCount: 2,
      ));
      // A file larger than the budget gets a command to itself.
      expect(posixSnapshotBatches(3, perFileBytes: 4 << 20), (
        batchSize: 1,
        batchCount: 3,
      ));
      for (final perFileBytes in [2048, 16384, 32768, 65536]) {
        final batch = posixSnapshotBatches(500, perFileBytes: perFileBytes);
        // Base64 adds a third: under 1 MB on the wire.
        expect(batch.batchSize * perFileBytes * 4 ~/ 3, lessThan(1 << 20));
      }
    });
  });

  group('posixFileSnapshotCommand', () {
    test('windows, filters and cuts a transcript read on the remote', () {
      final command = posixFileSnapshotCommand(
        const ['/home/demo/a b.jsonl'],
        maxLines: 120,
        tailLines: 120,
        scanBytes: 65536,
        lineFilter: const ['"customTitle"', r'a\b'],
        maxLineBytes: 2048,
      );

      expect(command, contains("for path in '/home/demo/a b.jsonl'; do"));
      // The head keeps the first line; both ends keep the marked lines.
      expect(
        command,
        contains(
          r'$HEAD_BIN -c 65536 "$path" 2>/dev/null | LC_ALL=C $AWK_BIN '
          r"""'NR>120{exit}NR==1||index($0,"\"customTitle\"")||index($0,"a\\b"){print substr($0,1,2048)}'"""
          r' | $HEAD_BIN -c 16384 | $BASE64_BIN',
        ),
      );
      expect(
        command,
        contains(
          r'$TAIL_BIN -c 65536 "$path" 2>/dev/null | $TAIL_BIN -n 120 | LC_ALL=C $AWK_BIN '
          r"""'index($0,"\"customTitle\"")||index($0,"a\\b"){print substr($0,1,2048)}'"""
          r' | $TAIL_BIN -c 16384 | $BASE64_BIN',
        ),
      );
    });

    test('bounds every kind of read', () {
      expect(
        posixFileSnapshotCommand(const ['/f'], maxLines: 20),
        contains(r'$HEAD_BIN -n 20 "$path" 2>/dev/null | $HEAD_BIN -c 16384'),
      );
      expect(
        posixFileSnapshotCommand(const ['/f'], maxBytes: 65536),
        contains(r'$HEAD_BIN -c 65536 "$path" 2>/dev/null | $BASE64_BIN'),
      );
      // A whole-file read is a small metadata document.
      expect(
        posixFileSnapshotCommand(const ['/f']),
        contains(r'$CAT_BIN "$path" 2>/dev/null | $HEAD_BIN -c 16384'),
      );
      expect(
        posixFileSnapshotCommand(const ['/f'], maxLines: 20),
        isNot(contains('AWK_BIN')),
      );
    });
  });

  group('discoverSessionsStream caching', () {
    test('discovers sessions via PowerShell on Windows remotes', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');

      final issuedScripts = <String>[];
      _stubDiscoveryExec(client, (command) async {
        final script = decodeEncodedPowerShell(command);
        issuedScripts.add(script);
        // Copilot workspace listing.
        if (script.contains('.copilot/session-state') &&
            !script.contains('[char]0x1f')) {
          return _buildExecSession(
            stdout:
                'C:/Users/demo/.copilot/session-state/newer/workspace.yaml\n'
                'C:/Users/demo/.copilot/session-state/abc/workspace.yaml\n',
          );
        }
        // Snapshot read of the workspace.yaml.
        if (script.contains('[char]0x1f') &&
            script.contains('workspace.yaml')) {
          return _buildExecSession(
            stdout:
                _remoteSnapshotLine(
                  'C:/Users/demo/.copilot/session-state/newer/workspace.yaml',
                  'id: newer\ncwd: C:\\other\nsummary: Other project\n'
                      'updated_at: 2026-07-06T00:00:00Z\n',
                ) +
                _remoteSnapshotLine(
                  'C:/Users/demo/.copilot/session-state/abc/workspace.yaml',
                  'id: abc\ncwd: C:\\proj\nsummary: My session\n'
                      'updated_at: 2026-07-05T00:00:00Z\n',
                ),
          );
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);
      final results = await discovery
          .discoverSessionsStream(
            session,
            workingDirectory: r'C:\proj',
            maxPerTool: 1,
          )
          .toList();
      final result = results.last;
      final preview = results.firstWhere(
        (result) =>
            result.attemptedTools.length == 1 &&
            result.attemptedTools.contains('Copilot CLI'),
      );
      expect(preview.sessions.single.sessionId, 'abc');
      final finalOnly = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            session,
            workingDirectory: r'C:\proj',
            maxPerTool: 1,
            toolName: 'Copilot CLI',
          )
          .last;
      expect(finalOnly.sessions.single.sessionId, 'abc');

      // Every issued command is a PowerShell EncodedCommand, never POSIX.
      final commands = verify(() => client.execute(captureAny())).captured
          .cast<String>();
      expect(commands, isNotEmpty);
      expect(
        commands.every((command) => command.contains('-EncodedCommand ')),
        isTrue,
      );
      expect(
        issuedScripts.any((script) => script.contains('Get-ChildItem')),
        isTrue,
      );
      final copilot = result.sessions.where(
        (info) => info.toolName == 'Copilot CLI',
      );
      expect(copilot, isNotEmpty);
      expect(copilot.first.summary, 'My session');
    });

    test('a Windows picker filters transcripts on the host and reads them '
        'again only when they change', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      String path(int index) =>
          'C:/Users/demo/.claude/projects/C--repo/session-$index.jsonl';
      final reads = <String>[];
      var size = 1000;
      String row(int index, int size) =>
          '${1780000000 - index}\t$size\t${path(index)}';
      _stubDiscoveryExec(client, (command) async {
        final script = decodeEncodedPowerShell(command);
        if (!script.contains('.claude/projects')) return _buildExecSession();
        if (!script.contains('[char]0x1f')) {
          return _buildExecSession(
            stdout: [
              for (var index = 0; index < 48; index++)
                row(index, index == 5 ? size : 1000),
            ].join('\n'),
          );
        }
        reads.add(script);
        return _buildExecSession(
          stdout: [
            for (var index = 0; index < 48; index++)
              if (script.contains("'${path(index)}'"))
                _remoteSnapshotLine(
                  path(index),
                  '{"cwd":"C:\\\\repo","aiTitle":"Title $index $size"}\n',
                ),
          ].join(),
        );
      });
      var now = DateTime(2026, 11, 29, 9);
      final discovery = AgentSessionDiscoveryService(now: () => now);
      final session = _buildDiscoverySession(client);
      Future<List<ToolSessionInfo>> load() async =>
          (await discovery
                  .discoverSessionsStream(
                    session,
                    toolName: 'Claude Code',
                    maxPerTool: 16,
                  )
                  .last)
              .sessions;

      final first = await load();
      expect(first, hasLength(16));
      expect(first[5].summary, 'Title 5 1000');
      expect(first[5].workingDirectory, r'C:\repo');
      expect(reads, hasLength(2), reason: '48 transcripts, 40 to a command');
      for (final script in reads) {
        expect(script, contains(r"""$l.Contains('"customTitle"')"""));
      }

      now = now.add(const Duration(minutes: 10));
      expect((await load())[5].summary, 'Title 5 1000');
      expect(reads, hasLength(2), reason: 'nothing changed');

      now = now.add(const Duration(minutes: 10));
      size = 2000;
      expect((await load())[5].summary, 'Title 5 2000');
      expect(reads, hasLength(3), reason: 'one transcript grew');
      expect(reads.last, contains(path(5)));
      expect(reads.last, isNot(contains(path(4))));
    });

    test('a Windows workspace starts all transcript reads together', () async {
      const folder = 'C:/Users/demo/.claude/projects/C--repo';
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      final backends = _MockTerminalConnectionBackendService();
      final backend = _MockTerminalConnectionBackend();
      final reads = <Completer<TerminalClientCommandResult>>[];
      final session = _buildDiscoverySession(client);
      when(() => backends.resolve(session)).thenReturn(backend);
      when(() => backend.capabilities).thenReturn(
        const TerminalBackendCapabilities(
          clientCommandsUseControlChannel: true,
        ),
      );
      when(
        () => backend.runClientCommand(any(), priority: any(named: 'priority')),
      ).thenAnswer((call) async {
        final script = decodeEncodedPowerShell(
          call.positionalArguments.single as String,
        );
        if (script.contains('[char]0x1f')) {
          reads.add(Completer());
          return reads.last.future;
        }
        return TerminalClientCommandResult(
          exitCode: 0,
          output: [
            if (script.contains('.claude/projects'))
              for (var index = 0; index < 48; index++)
                '${1780000000 - index}\t1000\t$folder/$index.jsonl',
          ].join('\n'),
        );
      });
      final done =
          AgentSessionDiscoveryService(terminalBackendService: backends)
              .discoverSessionsStream(
                session,
                toolName: 'Claude Code',
                maxPerTool: 16,
              )
              .last;
      await pumpEventQueue();

      expect(reads, hasLength(2));
      for (final read in reads) {
        read.complete(
          const TerminalClientCommandResult(output: '', exitCode: 0),
        );
      }
      await done;
    });

    test(
      'OpenCode discovery reads Windows JSON storage without sqlite3',
      () async {
        final client = MockSshClient();
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');

        const storagePath =
            'C:/Users/demo/.local/share/opencode/storage/session/project/'
            'ses_123.json';
        final sessionJson = jsonEncode({
          'id': 'ses_123',
          'directory': r'C:\Users\demo\repo',
          'title': 'Review Windows discovery',
          'time': {'updated': 1770000000000},
        });

        _stubDiscoveryExec(client, (command) async {
          final script = decodeEncodedPowerShell(command);
          if (script.contains('session list --format json')) {
            return _buildExecSession();
          }
          if (script.contains('.local/share/opencode/storage/session') &&
              !script.contains('[char]0x1f')) {
            return _buildExecSession(stdout: '$storagePath\n');
          }
          if (script.contains('[char]0x1f') && script.contains(storagePath)) {
            return _buildExecSession(
              stdout: _remoteSnapshotLine(storagePath, sessionJson),
            );
          }
          return _buildExecSession();
        });

        final discovery = AgentSessionDiscoveryService();
        final session = _buildDiscoverySession(client);
        final result = await discovery
            .discoverSessionsStream(
              session,
              workingDirectory: r'C:\Users\demo\repo',
              toolName: 'OpenCode',
            )
            .last;

        expect(result.sessions, hasLength(1));
        expect(result.sessions.single.toolName, 'OpenCode');
        expect(result.sessions.single.sessionId, 'ses_123');
        expect(result.sessions.single.summary, 'Review Windows discovery');
        expect(result.sessions.single.workingDirectory, r'C:\Users\demo\repo');
        expect(
          verify(() => client.execute(captureAny())).captured.cast<String>(),
          everyElement(contains('-EncodedCommand ')),
        );
      },
    );

    test('Antigravity discovery reads Windows JSON sessions', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');

      const antigravityPath = 'C:/Users/demo/.antigravity/sessions/ag-123.json';
      final sessionJson = jsonEncode({
        'id': 'ag-123',
        'summary': 'Review Antigravity history',
        'workingDirectory': r'C:\Users\demo\repo',
        'updatedAt': '2026-07-05T20:15:00.000Z',
      });

      _stubDiscoveryExec(client, (command) async {
        final script = decodeEncodedPowerShell(command);
        if (script.contains('.antigravity/sessions') &&
            !script.contains('[char]0x1f')) {
          return _buildExecSession(stdout: '$antigravityPath\n');
        }
        if (script.contains('[char]0x1f') && script.contains(antigravityPath)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(antigravityPath, sessionJson),
          );
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);
      final result = await discovery
          .discoverSessionsStream(
            session,
            workingDirectory: r'C:\Users\demo\repo',
            toolName: 'Antigravity',
          )
          .last;

      expect(result.sessions, hasLength(1));
      expect(result.sessions.single.toolName, 'Antigravity');
      expect(result.sessions.single.sessionId, 'ag-123');
      expect(result.sessions.single.summary, 'Review Antigravity history');
      expect(result.sessions.single.workingDirectory, r'C:\Users\demo\repo');
    });

    test('Copilot discovery uses ACP session/list when available', () async {
      final client = MockSshClient();
      final commands = <String>[];
      final requestedCwds = <String?>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('worktree list --porcelain')) {
          return _buildExecSession(
            stdout: '''
root=/Users/depoll/Code/flutty
worktree /Users/depoll/Code/flutty
HEAD afdab6c
branch refs/heads/main

worktree /Users/depoll/Code/flutty.worktrees/feature
HEAD 1234567
branch refs/heads/feature
''',
          );
        }
        if (command.contains('--acp')) {
          return _buildAcpSessionListExecSession(
            requestedCwds: requestedCwds,
            sessions: const [
              {
                'sessionId': '12345678-1234-1234-1234-1234567890ab',
                'cwd': '/Users/depoll/Code/flutty',
                'title': 'Fix tmux ACP discovery',
                'updatedAt': '2026-05-04T05:48:19.955Z',
              },
            ],
          );
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);
      final result = await discovery
          .discoverSessionsStream(
            session,
            workingDirectory: '/Users/depoll/Code/flutty',
            toolName: 'Copilot CLI',
          )
          .last;

      expect(result.sessions, hasLength(1));
      expect(result.sessions.single.toolName, 'Copilot CLI');
      expect(
        result.sessions.single.sessionId,
        '12345678-1234-1234-1234-1234567890ab',
      );
      expect(result.sessions.single.summary, 'Fix tmux ACP discovery');
      expect(
        requestedCwds.toSet(),
        containsAll(<String>{
          '/Users/depoll/Code/flutty',
          '/Users/depoll/Code/flutty.worktrees/feature',
        }),
      );
      expect(
        commands.where((command) => command.contains('--acp')),
        hasLength(1),
      );
      expect(
        commands.where((command) => command.contains('workspace.yaml')),
        isEmpty,
      );
    });

    test(
      'ACP discovery preserves earlier pages when a later page is malformed',
      () async {
        final client = MockSshClient();
        final commands = <String>[];
        _stubDiscoveryExec(client, (command) async {
          commands.add(command);
          if (command.contains('worktree list --porcelain')) {
            return _buildExecSession(
              stdout: '''
root=/Users/depoll/Code/flutty
worktree /Users/depoll/Code/flutty
HEAD afdab6c
branch refs/heads/main
''',
            );
          }
          if (command.contains('--acp')) {
            return _buildAcpSessionListExecSession(
              sessions: const [
                {
                  'sessionId': '12345678-1234-1234-1234-1234567890ab',
                  'cwd': '/Users/depoll/Code/flutty',
                  'title': 'Preserve partial ACP discovery',
                  'updatedAt': '2026-05-04T05:48:19.955Z',
                },
              ],
              malformedSecondPage: true,
            );
          }
          return _buildExecSession();
        });

        final discovery = AgentSessionDiscoveryService();
        final result = await discovery
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              workingDirectory: '/Users/depoll/Code/flutty',
              toolName: 'Copilot CLI',
            )
            .last;

        expect(result.sessions, hasLength(1));
        expect(
          result.sessions.single.summary,
          'Preserve partial ACP discovery',
        );
        expect(
          commands.where((command) => command.contains('workspace.yaml')),
          isEmpty,
        );
      },
    );

    test('ACP discovery preserves sessions and stops repeated cursors per directory', () async {
      final client = MockSshClient();
      final commands = <String>[];
      final requestedCwds = <String?>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('worktree list --porcelain')) {
          return _buildExecSession(
            stdout: '''
root=/Users/depoll/Code/flutty
worktree /Users/depoll/Code/flutty
worktree /Users/depoll/Code/flutty.worktrees/feature
HEAD afdab6c
branch refs/heads/main
''',
          );
        }
        if (command.contains('--acp')) {
          return _buildAcpSessionListExecSession(
            sessions: const [
              {
                'sessionId': '12345678-1234-1234-1234-1234567890ab',
                'cwd': '/Users/depoll/Code/flutty',
                'title': 'Preserve partial ACP discovery',
                'updatedAt': '2026-05-04T05:48:19.955Z',
              },
            ],
            repeatedCursor: true,
            requestedCwds: requestedCwds,
          );
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final result = await discovery
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/depoll/Code/flutty',
            toolName: 'Copilot CLI',
          )
          .last;

      expect(result.sessions, hasLength(1));
      expect(result.failedTools, isEmpty);
      expect(requestedCwds, [
        '/Users/depoll/Code/flutty',
        '/Users/depoll/Code/flutty',
        '/Users/depoll/Code/flutty.worktrees/feature',
        '/Users/depoll/Code/flutty.worktrees/feature',
      ]);
      expect(
        result.sessions.single.workingDirectory,
        '/Users/depoll/Code/flutty',
      );
      expect(
        result.sessions.single.lastActive,
        DateTime.parse('2026-05-04T05:48:19.955Z'),
      );
      expect(result.sessions.single.summary, 'Preserve partial ACP discovery');
      expect(
        commands.where((command) => command.contains('workspace.yaml')),
        isEmpty,
      );
    });

    for (final windows in [false, true]) {
      test('OpenCode V2 discovers API sessions, windows=$windows', () async {
        final client = MockSshClient();
        if (windows) {
          when(() => client.remoteVersion)
              .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        }
        final commands = <String>[];
        _stubDiscoveryExec(client, (command) async {
          final script = windows ? decodeEncodedPowerShell(command) : command;
          commands.add(script);
          if (script.contains('api v2.session.list')) {
            return _buildExecSession(
              stdout: jsonEncode({
                'data': [
                  {
                    'id': 'ses_v2',
                    'title': 'V2 session',
                    'location': {'directory': '/project'},
                    'time': {'updated': 1783405351000},
                  },
                  {
                    'id': 'ses_child',
                    'parentID': 'ses_v2',
                    'location': {'directory': '/project'},
                    'time': {'updated': 1783405352000},
                  },
                  {
                    'id': 'ses_archived',
                    'location': {'directory': '/project'},
                    'time': {
                      'updated': 1783405353000,
                      'archived': 1783405353000,
                    },
                  },
                ],
                'cursor': {},
              }),
            );
          }
          return _buildExecSession();
        });
        final discovery = AgentSessionDiscoveryService();
        final result = await discovery
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              toolName: 'OpenCode',
            )
            .last;
        expect(result.sessions, hasLength(1));
        expect(result.sessions.single.sessionId, 'ses_v2');
        expect(result.sessions.single.summary, 'V2 session');
        expect(result.sessions.single.workingDirectory, '/project');
        expect(
          result.sessions.single.lastActive,
          DateTime.fromMillisecondsSinceEpoch(1783405351000),
        );
        expect(
          commands.any((command) => command.contains('api v2.session.list')),
          isTrue,
        );
      });
    }

    test('OpenCode discovery uses ACP session/list when available', () async {
      final client = MockSshClient();
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('worktree list --porcelain')) {
          return _buildExecSession(
            stdout: '''
root=/Users/depoll/Code/flutty
worktree /Users/depoll/Code/flutty
HEAD afdab6c
branch refs/heads/main
''',
          );
        }
        if (command.contains(r'"$__fl_opencode" acp')) {
          return _buildAcpSessionListExecSession(
            sessions: const [
              {
                'sessionId': 'ses_123',
                'cwd': '/Users/depoll/Code/flutty',
                'title': 'Review tmux panel',
                'updatedAt': '2026-05-04T05:48:19.955Z',
              },
            ],
          );
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);
      final result = await discovery
          .discoverSessionsStream(
            session,
            workingDirectory: '/Users/depoll/Code/flutty',
            toolName: 'OpenCode',
          )
          .last;

      expect(result.sessions, hasLength(1));
      expect(result.sessions.single.toolName, 'OpenCode');
      expect(result.sessions.single.sessionId, 'ses_123');
      expect(result.sessions.single.summary, 'Review tmux panel');
      expect(
        commands.where((command) => command.contains(r'"$__fl_opencode" acp')),
        hasLength(1),
      );
      expect(
        commands.where(
          (command) => command.contains('session list --format json'),
        ),
        isEmpty,
      );
    });

    for (final windows in [false, true]) {
      test('Antigravity snapshots preserve metadata precedence on '
          '${windows ? 'Windows' : 'POSIX'}', () async {
        final client = MockSshClient();
        if (windows) {
          when(() => client.remoteVersion)
              .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        }
        final home = windows ? 'C:/Users/demo' : '/Users/demo';
        final cwd = windows ? r'C:\audit\My Project' : '/audit/My Project';
        final uri = windows
            ? 'file:///C:/audit/My%20Project'
            : 'file:///audit/My%20Project';
        final root = '$home/.gemini/antigravity-cli';
        final jsonPaths = [
          "$home/.antigravity/sessions/encoded 'path.json",
          '$home/.agy/sessions/broken.json',
          '$home/.antigravitycli/legacy.json',
          '$home/.agycli/partial.json',
        ];
        final conversations = [
          '$root/conversations/encoded.pb',
          '$root/conversations/history.pb',
          '$root/implicit/history.pb',
          '$root/implicit/annotation.pb',
          '$root/conversations/fallback.pb',
          '$root/conversations/contextless.pb',
          '$root/conversations/prompted.pb',
        ];
        final contents = {
          jsonPaths[0]: jsonEncode({
            'id': 'encoded',
            'summary': 'JSON wins',
            'projectResources': {
              'resources': [
                {
                  'gitFolder': {'folderUri': uri},
                },
              ],
            },
            'updatedAt': '2026-07-05T20:15:00Z',
          }),
          jsonPaths[1]: 'not JSON',
          jsonPaths[2]: '{"id":"legacy","summary":"Legacy root"}',
          jsonPaths[3]: '{"id":"partial","summary":"Truncated JSON",',
          '$root/annotations/encoded.pbtxt': 'title: "Ignored annotation"',
          '$root/annotations/history.pbtxt': 'title: "Old annotation"',
          '$root/annotations/annotation.pbtxt': r'title: "Quoted \"title\""',
          for (final path in conversations) path: '',
        };
        final commands = <String>[];
        _stubDecodedDiscoveryExec(client, (command) async {
          commands.add(command);
          if (command.contains('[char]0x1f') || command.contains('SEP=')) {
            return _buildExecSession(
              stdout: contents.entries
                  .where(
                    (entry) => command.contains(
                      entry.key.replaceAll("'", windows ? "''" : r"'\''"),
                    ),
                  )
                  .map((entry) => _remoteSnapshotLine(entry.key, entry.value))
                  .join(),
            );
          }
          if (command.contains('.antigravity/sessions')) {
            return _buildExecSession(stdout: jsonPaths.join('\n'));
          }
          if (command.contains('history.jsonl')) {
            final isRecentHistoryRead = windows
                ? command.contains(' -Tail ')
                : command.contains('tail -n ');
            final historyEntries = isRecentHistoryRead
                ? [
                    jsonEncode({
                      'conversationId': 'history',
                      'display': 'Newest history',
                      'workspace': cwd,
                      'timestamp': 1780000000000,
                    }),
                    jsonEncode({
                      'conversationId': 'encoded',
                      'display': 'Ignored history',
                    }),
                    jsonEncode({
                      'conversationId': 'fallback',
                      'workspace': cwd,
                    }),
                    jsonEncode({
                      'conversationId': 'prompted',
                      'display': 'Continue',
                    }),
                  ]
                : [
                    jsonEncode({
                      'conversationId': 'history',
                      'display': 'Old history',
                    }),
                    'malformed history',
                    jsonEncode({
                      'conversationId': 'prompted',
                      'display': ' /model',
                    }),
                    jsonEncode({
                      'conversationId': 'prompted',
                      'display': '\t/model',
                    }),
                    jsonEncode({
                      'conversationId': 'prompted',
                      'display': '   ',
                    }),
                    jsonEncode({
                      'conversationId': 'prompted',
                      'display': 'First prompt',
                    }),
                  ];
            return _buildExecSession(stdout: historyEntries.join('\n'));
          }
          if (command.contains('antigravity-cli')) {
            return _buildExecSession(
              stdout: conversations
                  .map((path) => _listedFileLine(path, mtime: 1700000000))
                  .join('\n'),
            );
          }
          return _buildExecSession();
        });
        final session = _buildDiscoverySession(client);
        final discovery = AgentSessionDiscoveryService();
        final result = await discovery
            .discoverSessionsStream(
              session,
              toolName: 'Antigravity',
              maxPerTool: 20,
            )
            .last;
        final byId = {for (final info in result.sessions) info.sessionId: info};
        expect(
          byId.keys,
          unorderedEquals([
            'encoded',
            'legacy',
            'partial',
            'history',
            'annotation',
            'fallback',
            'prompted',
          ]),
        );
        expect(byId['encoded']!.workingDirectory, cwd);
        expect(byId['encoded']!.summary, 'JSON wins');
        expect(
          byId['encoded']!.lastActive,
          DateTime.parse('2026-07-05T20:15:00Z'),
        );
        // Antigravity's own title wins over prompts, and without one the
        // first prompt names the conversation rather than the latest.
        expect(byId['history']!.summary, 'Old annotation');
        expect(byId['prompted']!.summary, 'First prompt');
        expect(
          byId['history']!.lastActive,
          DateTime.fromMillisecondsSinceEpoch(1780000000000),
        );
        expect(byId['annotation']!.summary, 'Quoted "title"');
        expect(byId['fallback']!.summary, 'My Project');
        expect(byId['fallback']!.workingDirectory, cwd);
        expect(
          byId['fallback']!.lastActive,
          DateTime.fromMillisecondsSinceEpoch(1700000000000),
        );
        final scoped = await discovery
            .discoverSessionsStream(
              session,
              workingDirectory: cwd,
              toolName: 'Antigravity',
              maxPerTool: 1,
            )
            .last;
        expect(scoped.sessions.single.sessionId, 'encoded');
        expect(scoped.sessions.single.workingDirectory, cwd);
        final firstPromptCommands = commands
            .where(
              (command) => windows
                  ? command.contains('[System.IO.File]::ReadLines')
                  : command.contains('awk -v ids='),
            )
            .toList();
        expect(firstPromptCommands, isNotEmpty);
        expect(firstPromptCommands.first, contains('prompted'));
        expect(firstPromptCommands.first, isNot(contains("'encoded'")));
        expect(firstPromptCommands.first, isNot(contains("'history'")));
        expect(firstPromptCommands.first, isNot(contains("'annotation'")));
        expect(
          firstPromptCommands.first,
          contains(windows ? '.Trim()' : 'sub(/^[[:space:]]+/, "", display)'),
        );
        expect(
          firstPromptCommands.first,
          contains(
            windows
                ? r'if($__flRemaining -eq 0){break}}}catch'
                : 'if (--remaining == 0) exit',
          ),
        );
        if (firstPromptCommands.length > 1) {
          expect(firstPromptCommands[1], isNot(contains('prompted')));
        }
        if (!windows) {
          // Legacy roots must resolve under the home directory: MonkeyMux runs
          // client commands from the active window's cwd, where `./` is wrong.
          expect(commands, anyElement(contains('~/.antigravitycli ~/.agycli')));
          expect(commands, isNot(anyElement(contains('./.antigravitycli'))));
          expect(commands, anyElement(contains('~/.agy/sessions')));
          expect(commands, isNot(anyElement(contains('python3 -c'))));
        }
      });

      for (final previewOnly in [true, false]) {
        test(
          'Antigravity ${previewOnly ? 'preview' : 'final'} bounds snapshot reads on '
          '${windows ? 'Windows' : 'POSIX'}',
          () async {
            final readLimit = previewOnly ? 6 : 24;
            final scanLimit = previewOnly ? 24 : 60;
            final client = MockSshClient();
            if (windows) {
              when(() => client.remoteVersion)
                  .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
            }
            final home = windows ? 'C:/Users/demo' : '/Users/demo';
            final jsonPaths = List.generate(
              32,
              (i) => '$home/.antigravity/sessions/json-$i.json',
            );
            final conversationPaths = List.generate(
              32,
              (i) => '$home/.gemini/antigravity-cli/conversations/conv-$i.pb',
            );
            final commands = <String>[];
            _stubDecodedDiscoveryExec(client, (command) async {
              commands.add(command);
              if (command.contains('[char]0x1f') || command.contains('SEP=')) {
                return _buildExecSession(
                  stdout: [
                    for (var i = 0; i < jsonPaths.length; i++)
                      if (command.contains(jsonPaths[i]))
                        _remoteSnapshotLine(
                          jsonPaths[i],
                          '{"id":"json-$i","summary":"Session $i"}',
                        ),
                  ].join(),
                );
              }
              if (command.contains('.antigravity/sessions')) {
                expect(
                  command,
                  contains(
                    windows
                        ? 'Select-Object -First $scanLimit'
                        : 'head -n $scanLimit',
                  ),
                );
                return _buildExecSession(
                  stdout: [
                    for (final (i, path) in jsonPaths.indexed)
                      _listedFileLine(path, mtime: i),
                  ].join('\n'),
                );
              }
              if (command.contains('history.jsonl')) {
                final readsEarliestPrompts = windows
                    ? command.contains('[System.IO.File]::ReadLines')
                    : command.contains('awk -v ids=');
                if (!readsEarliestPrompts) {
                  expect(
                    command,
                    contains(
                      windows
                          ? '-Tail ${scanLimit * 5}'
                          : 'tail -n ${scanLimit * 5}',
                    ),
                  );
                }
              } else if (command.contains('antigravity-cli')) {
                return _buildExecSession(
                  stdout: conversationPaths
                      .map((path) => _listedFileLine(path, mtime: 1))
                      .join('\n'),
                );
              }
              return _buildExecSession();
            });
            final results = await AgentSessionDiscoveryService()
                .discoverSessionsStream(
                  _buildDiscoverySession(client),
                  maxPerTool: 1,
                  toolName: previewOnly ? null : 'Antigravity',
                )
                .toList();
            expect(
              results.last.sessions
                  .where((s) => s.toolName == 'Antigravity')
                  .single
                  .sessionId,
              'json-${readLimit - 1}',
            );
            final snapshots = commands
                .where(
                  (command) =>
                      command.contains('[char]0x1f') ||
                      command.contains('SEP='),
                )
                .join('\n');
            expect(
              snapshots,
              contains(windows ? 'byte[] 65536' : r'$HEAD_BIN -c 65536'),
            );
            expect(
              snapshots,
              contains(windows ? r'while($n -lt 20' : r'$HEAD_BIN -n 20 '),
            );
            // The listing already carries each `.pb` mtime, so no snapshot
            // pass reads the conversation files themselves.
            expect(snapshots, isNot(contains(RegExp(r"conv-\d+\.pb'"))));
            expect(snapshots, contains('json-${readLimit - 1}.json'));
            expect(snapshots, contains('conv-${readLimit - 1}.pbtxt'));
            expect(snapshots, isNot(contains('json-$readLimit.json')));
            expect(snapshots, isNot(contains('conv-$readLimit.pbtxt')));
          },
        );
      }
    }

    test(
      'all-provider discovery skips ACP probes for fast panel loads',
      () async {
        final client = MockSshClient();
        final commands = <String>[];
        _stubDiscoveryExec(client, (command) async {
          commands.add(command);
          if (command.contains('worktree list --porcelain')) {
            return _buildExecSession(
              stdout: '''
root=/Users/depoll/Code/flutty
worktree /Users/depoll/Code/flutty
HEAD afdab6c
branch refs/heads/main
''',
            );
          }
          if (command.contains('opencode.db')) {
            return _buildExecSession(
              stdout: 'session-1\x1fOpenCode fast path\x1f/Users/depoll/Code/flutty\x1f1770000000\n',
            );
          }
          return _buildExecSession();
        });

        final discovery = AgentSessionDiscoveryService();
        final session = _buildDiscoverySession(client);
        final result = await discovery
            .discoverSessionsStream(
              session,
              workingDirectory: '/Users/depoll/Code/flutty',
            )
            .last;

        expect(
          result.sessions.map((session) => session.toolName),
          contains('OpenCode'),
        );
        expect(commands.where((command) => command.contains(' acp')), isEmpty);
        expect(
          commands.where((command) => command.contains('opencode.db')),
          isNotEmpty,
        );
      },
    );

    test(
      'MonkeyMux discovery uses control-channel commands and skips ACP exec',
      () async {
        final client = MockSshClient();
        final backendService = _MockTerminalConnectionBackendService();
        final backend = _MockTerminalConnectionBackend();
        final commands = <String>[];
        final session = _buildDiscoverySession(client)
          ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
          ..remoteMuxSessionName = 'dev';

        when(() => backendService.resolve(session)).thenReturn(backend);
        when(() => backend.capabilities).thenReturn(
          const TerminalBackendCapabilities(
            clientCommandsUseControlChannel: true,
          ),
        );
        when(
          () =>
              backend.runClientCommand(any(), priority: any(named: 'priority')),
        ).thenAnswer((invocation) async {
          final command = invocation.positionalArguments.first as String;
          commands.add(command);
          final output = command.contains('opencode.db')
              ? 'session-1\x1fOpenCode mmux\x1f/Users/depoll/Code/flutty\x1f1770000000\n'
              : '';
          return TerminalClientCommandResult(
            output: _markedDiscoveryOutput(output),
            exitCode: 0,
          );
        });

        final discovery = AgentSessionDiscoveryService(
          terminalBackendService: backendService,
        );
        final result = await discovery
            .discoverSessionsStream(
              session,
              workingDirectory: '/Users/depoll/Code/flutty',
              toolName: 'OpenCode',
            )
            .last;

        expect(result.sessions.map((session) => session.sessionId), [
          'session-1',
        ]);
        expect(
          commands.where(
            (command) => command.contains(r'"$__fl_opencode" acp'),
          ),
          isEmpty,
        );
        expect(
          commands.where((command) => command.contains('opencode.db')),
          hasLength(1),
        );
        verifyNever(() => client.execute(any()));
      },
    );

    test('Pi expands a tilde scope before MonkeyMux bucket lookup', () async {
      final client = MockSshClient();
      final backendService = _MockTerminalConnectionBackendService();
      final backend = _MockTerminalConnectionBackend();
      final commands = <String>[];
      final session = _buildDiscoverySession(client)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'MonkeySSH';
      const sessionPath =
          '/Users/depoll/.pi/agent/sessions/'
          '--Users-depoll-Code-MonkeySSH--/'
          '2026-08-21T08-10-51-425Z_REAL.jsonl';

      when(() => backendService.resolve(session)).thenReturn(backend);
      when(() => backend.capabilities).thenReturn(
        const TerminalBackendCapabilities(
          clientCommandsUseControlChannel: true,
        ),
      );
      when(
        () => backend.runClientCommand(any(), priority: any(named: 'priority')),
      ).thenAnswer((invocation) async {
        final command = invocation.positionalArguments.first as String;
        commands.add(command);
        var output = '';
        if (command.contains('__monkeyssh_agent_discovery_home__:')) {
          output = '__monkeyssh_agent_discovery_home__:/Users/depoll\n';
        } else if (command.contains('worktree list --porcelain')) {
          output = '''
root=/Users/depoll/Code/MonkeySSH
worktree /Users/depoll/Code/MonkeySSH
HEAD abc123
branch refs/heads/main
''';
        } else if (command.contains(r'$HEAD_BIN -n 1 "$path"') &&
            command.contains(sessionPath)) {
          output = _remoteSnapshotLine(sessionPath, '''
{"type":"session","id":"REAL","timestamp":"2026-08-21T08:12:27.194Z","cwd":"/Users/depoll/Code/MonkeySSH"}
''');
        } else if (command.contains('Buffer.from(process.argv[1]') &&
            command.contains(sessionPath)) {
          output =
              '$sessionPath\x1f${base64Encode(utf8.encode('Fix recent Pi session discovery'))}\n';
        } else if (command.contains('--Users-depoll-Code-MonkeySSH--')) {
          output = sessionPath;
        }
        return TerminalClientCommandResult(
          output: _markedDiscoveryOutput(output),
          exitCode: 0,
        );
      });

      final result =
          await AgentSessionDiscoveryService(
                terminalBackendService: backendService,
              )
              .discoverSessionsStream(
                session,
                workingDirectory: '~/Code/MonkeySSH',
                toolName: 'Pi',
              )
              .last;

      expect(result.sessions.map((info) => info.sessionId), ['REAL']);
      expect(result.sessions.single.summary, 'Fix recent Pi session discovery');
      expect(
        commands,
        anyElement(contains("git -C '/Users/depoll/Code/MonkeySSH'")),
      );
      expect(commands, anyElement(contains('--Users-depoll-Code-MonkeySSH--')));
      expect(commands, isNot(anyElement(contains('--~-Code-MonkeySSH--'))));
      verifyNever(() => client.execute(any()));
    });

    test('all-provider stream emits lightweight previews before final aggregate', () async {
      final client = MockSshClient();
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('opencode.db')) {
          return _buildExecSession(
            stdout: List<String>.generate(
              4,
              (index) =>
                  'session-$index\x1fOpenCode $index\x1f/Users/demo/project\x1f${1770000000 - index}',
            ).join('\n'),
          );
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);

      final results = await discovery
          .discoverSessionsStream(session, maxPerTool: 2)
          .toList();

      expect(results, hasLength(greaterThan(1)));
      expect(
        results.take(results.length - 1),
        everyElement(
          isA<DiscoveredSessionsResult>()
              .having(
                (result) => result.attemptedTools,
                'attemptedTools',
                hasLength(1),
              )
              .having(
                (result) => result.sessions,
                'sessions',
                hasLength(lessThanOrEqualTo(1)),
              ),
        ),
      );
      expect(results.last.attemptedTools, contains('OpenCode'));
      expect(results.last.sessions.map((session) => session.sessionId), [
        'session-0',
      ]);
      expect(
        commands.where((command) => command.contains('LIMIT 12;')),
        isNotEmpty,
      );
    });

    test('parses large remote snapshots off the UI isolate', () async {
      final client = MockSshClient();
      const metaPath =
          '/Users/demo/.cursor/chats/workspace/'
          '0d8d2b7c-6f1e-4d0f-9c1a-2b3c4d5e6f70/meta.json';
      final largeMetaJson = jsonEncode({
        'schemaVersion': 1,
        'createdAtMs': 1783404550969,
        'hasConversation': true,
        'title': 'Large Cursor session',
        'updatedAtMs': 1783405351095,
        'cwd': '/Users/depoll/Code/flutty',
        'padding': List<String>.filled(9000, 'x').join(),
      });

      _stubDiscoveryExec(client, (command) async {
        if (command.contains('find ~/.cursor/chats')) {
          return _buildExecSession(stdout: metaPath);
        }
        if (command.contains(metaPath)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(metaPath, largeMetaJson),
          );
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);

      final result = await discovery
          .discoverSessionsStream(session, toolName: 'Cursor Agent')
          .last;

      expect(result.sessions.map((session) => session.sessionId), [
        '0d8d2b7c-6f1e-4d0f-9c1a-2b3c4d5e6f70',
      ]);
      expect(result.sessions.single.summary, 'Large Cursor session');
    });

    test('returns when SSH exec stdout stays open after done marker', () async {
      final client = MockSshClient();
      const metaPath =
          '/Users/demo/.cursor/chats/workspace/'
          '1e9f3c8d-7a2b-4e1c-8d2b-3c4d5e6f7a81/meta.json';
      final metaJson = jsonEncode({
        'schemaVersion': 1,
        'createdAtMs': 1783404550969,
        'hasConversation': true,
        'title': 'Open stream Cursor session',
        'updatedAtMs': 1783405351095,
        'cwd': '/Users/depoll/Code/flutty',
      });

      _stubDiscoveryExec(client, (command) async {
        if (command.contains('find ~/.cursor/chats')) {
          return _buildOpenMarkerExecSession(stdout: metaPath);
        }
        if (command.contains(metaPath)) {
          return _buildOpenMarkerExecSession(
            stdout: _remoteSnapshotLine(metaPath, metaJson),
          );
        }
        return _buildOpenMarkerExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);

      final result = await discovery
          .discoverSessionsStream(session, toolName: 'Cursor Agent')
          .last
          .timeout(const Duration(seconds: 2));

      expect(result.sessions.map((session) => session.sessionId), [
        '1e9f3c8d-7a2b-4e1c-8d2b-3c4d5e6f7a81',
      ]);
    });

    test('reads split markers and fragmented large discovery output', () async {
      final client = MockSshClient();
      const metaPath =
          '/Users/demo/.cursor/chats/workspace/'
          '1e9f3c8d-7a2b-4e1c-8d2b-3c4d5e6f7a81/meta.json';
      final metaJson = jsonEncode({
        'schemaVersion': 1,
        'createdAtMs': 1783404550969,
        'hasConversation': true,
        'title': 'Open stream Cursor session',
        'padding': 'x' * 12000,
        'updatedAtMs': 1783405351095,
        'cwd': '/Users/depoll/Code/flutty',
      });

      _stubDiscoveryExec(client, (command) async {
        if (command.contains('find ~/.cursor/chats')) {
          return _buildOpenMarkerExecSession(stdout: metaPath, chunkSize: 1);
        }
        if (command.contains(metaPath)) {
          return _buildOpenMarkerExecSession(
            stdout: _remoteSnapshotLine(metaPath, metaJson),
            chunkSize: 1,
          );
        }
        return _buildOpenMarkerExecSession(chunkSize: 1);
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);

      // About 16,000 one-byte chunks, the most a line read returns for one
      // file: a loaded machine takes several seconds, so this only guards
      // against a hang.
      final result = await discovery
          .discoverSessionsStream(session, toolName: 'Cursor Agent')
          .last
          .timeout(const Duration(seconds: 20));

      expect(result.sessions.single.summary, 'Open stream Cursor session');
      expect(result.sessions.map((session) => session.sessionId), [
        '1e9f3c8d-7a2b-4e1c-8d2b-3c4d5e6f7a81',
      ]);
    });

    test('requesting the Gemini CLI provider yields no sessions', () async {
      final client = MockSshClient();
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            toolName: 'Gemini CLI',
          )
          .last;

      expect(result.sessions, isEmpty);
      expect(result.failedTools, isEmpty);
      expect(commands, isNot(anyElement(contains('.gemini'))));
    });

    test(
      'Codex discovery uses resumable UUID instead of rollout filename',
      () async {
        final client = MockSshClient();
        const rolloutPath =
            '/Users/demo/.codex/sessions/2026/04/26/'
            'rollout-2026-04-26T15-44-01-'
            '019dcbf6-c80e-7c30-b7fa-3d352bda8c4d.jsonl';
        const sessionId = '019dcbf6-c80e-7c30-b7fa-3d352bda8c4d';
        _stubDiscoveryExec(client, (command) async {
          if (command.contains(r'find "$CODEX_ROOT/sessions"')) {
            return _buildExecSession(stdout: rolloutPath);
          }
          if (command.contains(r'"$CODEX_ROOT/session_index.jsonl"')) {
            return _buildExecSession(
              stdout:
                  '{"id":"$sessionId","thread_name":"Fix tmux titles",'
                  ' "updated_at":"2026-04-26T22:44:35.656609Z"}\n',
            );
          }
          if (command.contains(rolloutPath)) {
            return _buildExecSession(
              stdout: _remoteSnapshotLine(rolloutPath, '''
{"timestamp":"2026-04-26T22:44:20.349Z","type":"session_meta","payload":{"id":"$sessionId","timestamp":"2026-04-26T22:44:01.169Z","cwd":"/Users/depoll/Code/flutty"}}
{"timestamp":"2026-04-26T22:44:48.390Z","type":"event_msg","payload":{"type":"user_message","message":"fix codex resume","images":[]}}
'''),
            );
          }
          return _buildExecSession();
        });

        final discovery = AgentSessionDiscoveryService();
        final session = _buildDiscoverySession(client);
        final result = await discovery
            .discoverSessionsStream(session, toolName: 'Codex')
            .last;

        expect(result.sessions, hasLength(1));
        expect(result.sessions.single.sessionId, sessionId);
        expect(
          discovery.buildResumeCommand(result.sessions.single),
          "cd '/Users/depoll/Code/flutty' && codex resume '$sessionId'",
        );
      },
    );

    test(
      'a rollout read leaves its bulk on the remote and cuts long records',
      () async {
        final root = await Directory.systemTemp.createTemp('snapshot-ceiling-');
        addTearDown(() => root.delete(recursive: true));
        const sessionId = '019dcbf6-c80e-7c30-b7fa-3d352bda8c4d';
        final rollout =
            File('${root.path}/rollout-2026-04-26T15-44-01-$sessionId.jsonl')
              ..writeAsStringSync(
                [
                  // The header carries the whole base prompt after its ids.
                  jsonEncode({
                    'timestamp': '2026-04-26T22:44:20.349Z',
                    'type': 'session_meta',
                    'payload': {
                      'id': sessionId,
                      'cwd': '/repo',
                      'base_instructions': 'x' * 20000,
                    },
                  }),
                  // Tool lists and state that discovery never reads.
                  jsonEncode({'type': 'response_item', 'text': 'é' * 150000}),
                  jsonEncode({
                    'type': 'response_item',
                    'payload': {
                      'type': 'message',
                      'role': 'user',
                      'content': [
                        {
                          'type': 'input_text',
                          'text': '# AGENTS.md instructions${' rule' * 5000}',
                        },
                      ],
                    },
                  }),
                  // A long prompt, cut inside a multi-byte character.
                  jsonEncode({
                    'type': 'response_item',
                    'payload': {
                      'type': 'message',
                      'role': 'user',
                      'content': [
                        {
                          'type': 'input_text',
                          'text': 'Find the bug ${'é' * (1 << 20)}',
                        },
                      ],
                    },
                  }),
                  // More prompts than the ceiling holds.
                  for (var index = 0; index < 40; index++)
                    jsonEncode({
                      'type': 'event_msg',
                      'payload': {
                        'type': 'user_message',
                        'message': 'later prompt $index ${'y' * 4000}',
                      },
                    }),
                  '',
                ].join('\n'),
              );
        final client = MockSshClient();
        var snapshotChars = 0;
        _stubDiscoveryExec(client, (command) async {
          if (command.contains(r'find "$CODEX_ROOT/sessions"')) {
            return _buildExecSession(
              stdout: _listedFileLine(rollout.path, mtime: 1777000000),
            );
          }
          if (!command.contains(rollout.path)) return _buildExecSession();
          final result = await Process.run(
            'bash',
            ['-c', command],
            environment: {
              'HOME': root.path,
              'PATH': '/usr/bin:/bin',
              ...hostScriptShell,
            },
            includeParentEnvironment: false,
          );
          snapshotChars = (result.stdout as String).length;
          return _buildExecSession(stdout: result.stdout as String);
        });

        final result = await _realProcessDiscovery()
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              toolName: 'Codex',
            )
            .last;

        // One 16 KiB segment in base64, of a rollout a few megabytes long.
        expect(snapshotChars, inInclusiveRange(1024, 16384 * 4 ~/ 3 + 1024));
        expect(result.failedTools, isEmpty);
        final session = result.sessions.single;
        expect(session.sessionId, sessionId);
        expect(session.workingDirectory, '/repo');
        expect(session.summary, startsWith('Find the bug é'));
      },
      skip: Platform.isWindows,
    );

    test('a Claude transcript read returns only its title records', () async {
      final home = await Directory.systemTemp.createTemp('claude-titles-');
      addTearDown(() => home.delete(recursive: true));
      const sessionId = '0d8d2b7c-6f1e-4d0f-9c1a-2b3c4d5e6f70';
      File('${home.path}/.claude/history.jsonl')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '${jsonEncode({'sessionId': sessionId, 'project': '/repo', 'display': 'Latest prompt', 'timestamp': 1780000000000})}\n',
        );
      final toolResult = jsonEncode({
        'type': 'user',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'tool_result', 'content': 'z' * (2 << 20)},
          ],
        },
      });
      File('${home.path}/.claude/projects/-repo/$sessionId.jsonl')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          [
            jsonEncode({'type': 'file-history-snapshot', 'data': 'q' * 9000}),
            jsonEncode({
              'type': 'user',
              'message': {'role': 'user', 'content': 'Original prompt'},
            }),
            jsonEncode({'type': 'custom-title', 'customTitle': 'First title'}),
            for (var index = 0; index < 30; index++) toolResult,
            // Claude appends a session's titles again as the file grows.
            jsonEncode({
              'type': 'custom-title',
              'customTitle': 'Renamed title',
            }),
            jsonEncode({'type': 'last-prompt', 'lastPrompt': 'Latest prompt'}),
            '',
          ].join('\n'),
        );
      final client = MockSshClient();
      final snapshotChars = <int>[];
      _stubDiscoveryExec(client, (command) async {
        final result = await Process.run(
          'bash',
          ['-c', command],
          environment: {
            'HOME': home.path,
            'PATH': '/usr/bin:/bin',
            ...hostScriptShell,
          },
          includeParentEnvironment: false,
        );
        final stdout = result.stdout as String;
        if (command.contains('SEP=')) snapshotChars.add(stdout.length);
        return _buildExecSession(stdout: stdout);
      });

      final results = await _realProcessDiscovery()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            toolName: 'Claude Code',
          )
          .toList();

      // The index row first, then the title Claude shows for the session.
      expect(results.first.sessions.single.summary, 'Latest prompt');
      expect(results.last.sessions.single.summary, 'Renamed title');
      expect(results.last.failedTools, isEmpty);
      // About 60 MB of transcript, of which a few records are returned.
      expect(snapshotChars.single, inInclusiveRange(200, 8192));
    }, skip: Platform.isWindows);

    test('Codex ranks sessions without an index entry by file mtime', () async {
      final client = MockSshClient();
      const root = '/Users/demo/.codex/sessions/2026/04';
      const resumedId = '019dcbf6-c80e-7c30-b7fa-3d352bda8c4d';
      const newerId = '019dcbf6-c80e-7c30-b7fa-3d352bda8c4e';
      const resumed = '$root/01/rollout-2026-04-01T10-00-00-$resumedId.jsonl';
      const newer = '$root/20/rollout-2026-04-20T10-00-00-$newerId.jsonl';
      // The older rollout was resumed after the newer one went idle.
      final resumedMtime = DateTime.utc(2026, 4, 26);
      final newerMtime = DateTime.utc(2026, 4, 21);
      String rollout(String id, String created) =>
          '{"timestamp":"$created","type":"session_meta",'
          '"payload":{"id":"$id","cwd":"/repo"}}\n';
      _stubDiscoveryExec(client, (command) async {
        if (command.contains(r'find "$CODEX_ROOT/sessions"')) {
          return _buildExecSession(
            stdout: [
              _listedFileLine(
                newer,
                mtime: newerMtime.millisecondsSinceEpoch ~/ 1000,
              ),
              _listedFileLine(
                resumed,
                mtime: resumedMtime.millisecondsSinceEpoch ~/ 1000,
              ),
            ].join('\n'),
          );
        }
        if (command.contains(resumed)) {
          return _buildExecSession(
            stdout:
                _remoteSnapshotLine(
                  resumed,
                  rollout(resumedId, '2026-04-01T10:00:00Z'),
                ) +
                _remoteSnapshotLine(
                  newer,
                  rollout(newerId, '2026-04-20T10:00:00Z'),
                ),
          );
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            toolName: 'Codex',
          )
          .last;

      expect(result.sessions.map((session) => session.sessionId), [
        resumedId,
        newerId,
      ]);
      expect(result.sessions.first.lastActive?.toUtc(), resumedMtime);
    });

    test(
      'Claude discovery bounds the transcript search and reads head and tail '
      'in one round trip',
      () async {
        final client = MockSshClient();
        const sessionId = '0d8d2b7c-6f1e-4d0f-9c1a-2b3c4d5e6f70';
        const transcriptPath =
            '/Users/demo/.claude/projects/-Users-depoll-Code-flutty/'
            '$sessionId.jsonl';
        final commands = <String>[];
        _stubDiscoveryExec(client, (command) async {
          commands.add(command);
          if (command.contains('.claude/history.jsonl')) {
            return _buildExecSession(
              stdout: jsonEncode({
                'sessionId': sessionId,
                'project': '/Users/depoll/Code/flutty',
              }),
            );
          }
          if (command.contains('find ~/.claude/projects')) {
            return _buildExecSession(
              stdout: _listedFileLine(transcriptPath, mtime: 1780000000),
            );
          }
          if (command.contains(transcriptPath)) {
            final head = base64Encode(
              utf8.encode(
                '{"type":"user","isMeta":false,"message":{"role":"user","content":"Original prompt"}}\n',
              ),
            );
            final tail = base64Encode(
              utf8.encode('{"customTitle":"Renamed title"}\n'),
            );
            return _buildExecSession(
              stdout: '$transcriptPath\x1f$head\x1f$tail\n',
            );
          }
          return _buildExecSession();
        });

        final result = await AgentSessionDiscoveryService()
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              toolName: 'Claude Code',
            )
            .last;

        final info = result.sessions.single;
        expect(info.sessionId, sessionId);
        expect(info.summary, 'Renamed title');
        expect(
          info.lastActive,
          DateTime.fromMillisecondsSinceEpoch(1780000000000),
        );
        final find = commands.singleWhere(
          (command) => command.contains('find ~/.claude/projects'),
        );
        expect(find, contains('-maxdepth 2'));
        expect(find, contains("-name '$sessionId.jsonl'"));
        final snapshots = commands
            .where((command) => command.contains('SEP='))
            .toList(growable: false);
        expect(snapshots, hasLength(1));
        expect(
          snapshots.single,
          contains(
            r'$HEAD_BIN -c 65536 "$path" 2>/dev/null | LC_ALL=C $AWK_BIN',
          ),
        );
        expect(snapshots.single, contains('NR>120{exit}'));
        expect(
          snapshots.single,
          contains(
            r'$TAIL_BIN -c 65536 "$path" 2>/dev/null | $TAIL_BIN -n 120',
          ),
        );
        expect(snapshots.single, isNot(contains('STAT_BIN')));
      },
    );

    test('Cursor discovery resolves chat id, title, and cwd', () async {
      final client = MockSshClient();
      const metaPath =
          '/Users/demo/.cursor/chats/7fb0188e9fe01ef050275e8289ce9696/'
          'f21ed2df-500d-46a5-b55f-12b64268491f/meta.json';
      const chatId = 'f21ed2df-500d-46a5-b55f-12b64268491f';
      _stubDiscoveryExec(client, (command) async {
        if (command.contains('find ~/.cursor/chats')) {
          return _buildExecSession(stdout: metaPath);
        }
        if (command.contains(metaPath)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(metaPath, '''
{"schemaVersion":1,"createdAtMs":1783404550969,"hasConversation":true,"title":"Copilot Theming Fix","updatedAtMs":1783405351095,"cwd":"/Users/depoll/Code/flutty"}
'''),
          );
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);
      final result = await discovery
          .discoverSessionsStream(session, toolName: 'Cursor Agent')
          .last;

      expect(result.sessions, hasLength(1));
      final info = result.sessions.single;
      expect(info.toolName, 'Cursor Agent');
      expect(info.sessionId, chatId);
      expect(info.summary, 'Copilot Theming Fix');
      expect(info.workingDirectory, '/Users/depoll/Code/flutty');
      expect(
        info.lastActive,
        DateTime.fromMillisecondsSinceEpoch(1783405351095),
      );
      expect(
        discovery.buildResumeCommand(info),
        "cd '/Users/depoll/Code/flutty' && cursor-agent --resume '$chatId'",
      );
    });

    test(
      'Cursor discovery keeps current metadata-only chats resumable',
      () async {
        final client = MockSshClient();
        const metaPath =
            '/Users/demo/.cursor/chats/workspace/'
            'bfc1447e-9184-4dcb-ad28-130dd28177d3/meta.json';
        _stubDiscoveryExec(client, (command) async {
          if (command.contains('find ~/.cursor/chats')) {
            return _buildExecSession(stdout: metaPath);
          }
          if (command.contains(metaPath)) {
            return _buildExecSession(
              stdout: _remoteSnapshotLine(metaPath, '''
{"schemaVersion":1,"createdAtMs":1787302131000,"hasConversation":false,"updatedAtMs":1787302132665,"cwd":"/Users/depoll/Code/MonkeySSH"}
'''),
            );
          }
          return _buildExecSession();
        });

        final result = await AgentSessionDiscoveryService()
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              workingDirectory: '/Users/depoll/Code/MonkeySSH',
              toolName: 'Cursor Agent',
            )
            .last;

        expect(result.sessions, hasLength(1));
        expect(
          result.sessions.single.sessionId,
          'bfc1447e-9184-4dcb-ad28-130dd28177d3',
        );
        expect(result.sessions.single.summary, 'Cursor session bfc1447e…');
      },
    );

    test(
      'Cursor discovery names untitled chats after their first prompt',
      () async {
        final home = await Directory.systemTemp.createTemp('cursor-chats-');
        addTearDown(() => home.delete(recursive: true));
        final workspace = '${home.path}/.cursor/chats/7fb0188e9fe01ef05027';
        const promptless = '11111111-1111-4111-8111-111111111111';
        const prompted = '22222222-2222-4222-8222-222222222222';
        const placeholder = '33333333-3333-4333-8333-333333333333';
        const titled = '44444444-4444-4444-8444-444444444444';
        const subagent = '55555555-5555-4555-8555-555555555555';
        void writeChat(
          String chatId, {
          String? title,
          bool isSubagent = false,
          List<String>? prompts,
        }) {
          final chat = Directory('$workspace/$chatId')
            ..createSync(recursive: true);
          File('${chat.path}/meta.json').writeAsStringSync(
            jsonEncode({
              'schemaVersion': 1,
              'createdAtMs': 1787302131000,
              'hasConversation': true,
              'title': ?title,
              if (isSubagent) 'isSubagent': true,
              'updatedAtMs': 1787302132665,
              'cwd': '/Users/depoll/Code/MonkeySSH',
            }),
          );
          if (prompts == null) return;
          // Cursor writes the prompts newest first, indented one per line.
          File('${chat.path}/prompt_history.json').writeAsStringSync(
            const JsonEncoder.withIndent('  ').convert(prompts),
          );
        }

        writeChat(promptless);
        writeChat(
          prompted,
          prompts: [
            'Now add tests',
            for (var i = 0; i < 20; i++) 'Follow-up $i',
            'Fix the session picker\nso Cursor chats have names',
            '/model gpt-5',
          ],
        );
        writeChat(
          placeholder,
          title: 'New Agent',
          prompts: ['Second prompt', 'Explain the build'],
        );
        writeChat(
          titled,
          title: 'Copilot Theming Fix',
          prompts: ['Unread prompt'],
        );
        writeChat(subagent, isSubagent: true, prompts: ['Subagent task']);

        final commands = <String>[];
        final client = MockSshClient();
        _stubDiscoveryExec(client, (command) async {
          commands.add(command);
          final result = await Process.run(
            'bash',
            ['-c', command],
            environment: {
              'HOME': home.path,
              'PATH': '/usr/bin:/bin',
              ...hostScriptShell,
            },
            includeParentEnvironment: false,
          );
          return _buildExecSession(stdout: result.stdout as String);
        });

        final result = await _realProcessDiscovery()
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              toolName: 'Cursor Agent',
            )
            .last;

        expect(result.failedTools, isEmpty);
        expect(
          {
            for (final session in result.sessions)
              session.sessionId: session.summary,
          },
          {
            promptless: 'Cursor session 11111111…',
            prompted: 'Fix the session picker',
            placeholder: 'Explain the build',
            titled: 'Copilot Theming Fix',
          },
        );
        // Only untitled chats need their prompt history.
        expect(
          commands.where((command) => command.contains('prompt_history.json')),
          everyElement(isNot(contains(titled))),
        );
      },
      skip: Platform.isWindows,
    );

    test('Cursor reads prompt history for picker loads only, cached by meta mtime', () async {
      final client = MockSshClient();
      const chatDirectory =
          '/Users/demo/.cursor/chats/workspace/'
          '66666666-6666-4666-8666-666666666666';
      const metaPath = '$chatDirectory/meta.json';
      const promptPath = '$chatDirectory/prompt_history.json';
      var metaModifiedAt = 1787302132;
      var promptReads = 0;
      _stubDiscoveryExec(client, (command) async {
        if (command.contains('find ~/.cursor/chats')) {
          return _buildExecSession(
            stdout: _listedFileLine(metaPath, mtime: metaModifiedAt),
          );
        }
        if (command.contains(promptPath)) {
          promptReads += 1;
          return _buildExecSession(
            stdout:
                '$promptPath\x1f${base64Encode(utf8.encode('[\n'))}'
                '\x1f${base64Encode(utf8.encode('  "Explain the build"\n]'))}\n',
          );
        }
        if (command.contains(metaPath)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(
              metaPath,
              jsonEncode({
                'schemaVersion': 1,
                'createdAtMs': 1787302131000,
                'hasConversation': true,
                'title': 'New Agent',
                'cwd': '/Users/depoll/Code/MonkeySSH',
              }),
            ),
          );
        }
        return _buildExecSession();
      });
      var now = DateTime(2026, 10, 9);
      final discovery = AgentSessionDiscoveryService(now: () => now);
      final session = _buildDiscoverySession(client);
      Future<String?> pickerSummary() async =>
          (await discovery
                  .discoverSessionsStream(session, toolName: 'Cursor Agent')
                  .last)
              .sessions
              .single
              .summary;

      // Provider rows show no session names, so they skip the read.
      final preview = await discovery.discoverSessionsStream(session).last;
      expect(preview.sessionTools, contains('Cursor Agent'));
      expect(promptReads, 0);

      expect(await pickerSummary(), 'Explain the build');
      expect(promptReads, 1);

      // Past the discovery cache, an unchanged meta.json reuses its label.
      now = now.add(const Duration(minutes: 5));
      expect(await pickerSummary(), 'Explain the build');
      expect(promptReads, 1);

      // A new message rewrites meta.json, so the history is read again.
      now = now.add(const Duration(minutes: 5));
      metaModifiedAt += 60;
      expect(await pickerSummary(), 'Explain the build');
      expect(promptReads, 2);
    });

    test('Cursor retries a chat without a prompt label later', () async {
      final client = MockSshClient();
      const chatDirectory =
          '/Users/demo/.cursor/chats/workspace/'
          '88888888-8888-4888-8888-888888888888';
      const metaPath = '$chatDirectory/meta.json';
      const promptPath = '$chatDirectory/prompt_history.json';
      var historyReadable = false;
      var promptReads = 0;
      _stubDiscoveryExec(client, (command) async {
        if (command.contains('find ~/.cursor/chats')) {
          return _buildExecSession(
            stdout: _listedFileLine(metaPath, mtime: 1787302132),
          );
        }
        if (command.contains(promptPath)) {
          promptReads += 1;
          // A cut-short batch returns no line for the file.
          return _buildExecSession(
            stdout: historyReadable
                ? '$promptPath\x1f${base64Encode(utf8.encode('[\n'))}'
                      '\x1f${base64Encode(utf8.encode('  "Explain the build"\n]'))}\n'
                : '',
          );
        }
        if (command.contains(metaPath)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(
              metaPath,
              jsonEncode({
                'schemaVersion': 1,
                'createdAtMs': 1787302131000,
                'hasConversation': false,
                'cwd': '/Users/depoll/Code/MonkeySSH',
              }),
            ),
          );
        }
        return _buildExecSession();
      });
      var now = DateTime(2026, 10, 9);
      final discovery = AgentSessionDiscoveryService(now: () => now);
      final session = _buildDiscoverySession(client);
      Future<String?> pickerSummary() async =>
          (await discovery
                  .discoverSessionsStream(session, toolName: 'Cursor Agent')
                  .last)
              .sessions
              .single
              .summary;

      expect(await pickerSummary(), 'Cursor session 88888888…');
      expect(promptReads, 1);

      // A reload soon after reuses the miss.
      now = now.add(const Duration(seconds: 30));
      expect(await pickerSummary(), 'Cursor session 88888888…');
      expect(promptReads, 1);

      // Later, the same unchanged meta.json gets its history read again.
      now = now.add(const Duration(minutes: 3));
      historyReadable = true;
      expect(await pickerSummary(), 'Explain the build');
      expect(promptReads, 2);
    });

    test('Cursor prompt labels are re-read after invalidateSession', () async {
      final client = MockSshClient();
      const chatDirectory =
          '/Users/demo/.cursor/chats/workspace/'
          '99999999-9999-4999-8999-999999999999';
      const metaPath = '$chatDirectory/meta.json';
      const promptPath = '$chatDirectory/prompt_history.json';
      var prompt = 'Explain the build';
      var promptReads = 0;
      _stubDiscoveryExec(client, (command) async {
        if (command.contains('find ~/.cursor/chats')) {
          return _buildExecSession(
            stdout: _listedFileLine(metaPath, mtime: 1787302132),
          );
        }
        if (command.contains(promptPath)) {
          promptReads += 1;
          return _buildExecSession(
            stdout:
                '$promptPath\x1f${base64Encode(utf8.encode('[\n'))}'
                '\x1f${base64Encode(utf8.encode('  "$prompt"\n]'))}\n',
          );
        }
        if (command.contains(metaPath)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(
              metaPath,
              '{"schemaVersion":1,"createdAtMs":1787302131000,'
              '"hasConversation":true}',
            ),
          );
        }
        return _buildExecSession();
      });
      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);
      Future<String?> pickerSummary() async =>
          (await discovery
                  .discoverSessionsStream(session, toolName: 'Cursor Agent')
                  .last)
              .sessions
              .single
              .summary;

      expect(await pickerSummary(), 'Explain the build');
      expect(promptReads, 1);

      // A refresh drops the cached label with the rest of the host's state,
      // even though meta.json kept its mtime.
      prompt = 'Port the installer';
      discovery.invalidateSession(session);
      expect(await pickerSummary(), 'Port the installer');
      expect(promptReads, 2);
    });

    test('Cursor never names a chat with a label the picker drops', () async {
      final client = MockSshClient();
      const workspace = '/Users/demo/.cursor/chats/workspace';
      const folder = '/Users/depoll/Code/MonkeySSH';
      // Chat id prefix → (meta.json title, prompts newest first).
      const chats = <String, (String?, List<String>)>{
        'aaaaaaaa': (null, ['Real request', 'MonkeySSH']),
        'bbbbbbbb': (null, ['session']),
        'cccccccc': ('MonkeySSH', ['Fix the folder title']),
        'dddddddd': (null, ['/']),
      };
      String chatId(String prefix) => '$prefix-0000-4000-8000-000000000000';
      String metaPath(String prefix) =>
          '$workspace/${chatId(prefix)}/meta.json';
      String promptPath(String prefix) =>
          '$workspace/${chatId(prefix)}/prompt_history.json';
      _stubDiscoveryExec(client, (command) async {
        if (command.contains('find ~/.cursor/chats')) {
          return _buildExecSession(
            stdout: [
              for (final (index, prefix) in chats.keys.indexed)
                _listedFileLine(metaPath(prefix), mtime: 1787302132 - index),
            ].join('\n'),
          );
        }
        if (command.contains('prompt_history.json')) {
          final head = base64Encode(utf8.encode('[\n'));
          String tail(List<String> prompts) => base64Encode(
            utf8.encode(const JsonEncoder.withIndent('  ').convert(prompts)),
          );
          return _buildExecSession(
            stdout: [
              for (final MapEntry(key: prefix, value: (_, prompts))
                  in chats.entries)
                if (command.contains(promptPath(prefix)))
                  '${promptPath(prefix)}\x1f$head\x1f${tail(prompts)}\n',
            ].join(),
          );
        }
        if (command.contains('meta.json')) {
          return _buildExecSession(
            stdout: [
              for (final MapEntry(key: prefix, value: (title, _))
                  in chats.entries)
                _remoteSnapshotLine(
                  metaPath(prefix),
                  jsonEncode({
                    'schemaVersion': 1,
                    'createdAtMs': 1787302131000,
                    'hasConversation': true,
                    'title': ?title,
                    'cwd': folder,
                  }),
                ),
            ].join(),
          );
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: folder,
            toolName: 'Cursor Agent',
          )
          .last;

      expect(
        {
          for (final session in result.sessions)
            session.sessionId: session.summary,
        },
        {
          chatId('aaaaaaaa'): 'Real request',
          chatId('bbbbbbbb'): 'Cursor session bbbbbbbb…',
          chatId('cccccccc'): 'Fix the folder title',
          chatId('dddddddd'): 'Cursor session dddddddd…',
        },
      );
    });

    test('Cursor reads the prompt history tail on Windows hosts', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      const chatDirectory =
          'C:/Users/demo/.cursor/chats/workspace/'
          '77777777-7777-4777-8777-777777777777';
      const metaPath = '$chatDirectory/meta.json';
      const promptPath = '$chatDirectory/prompt_history.json';
      final snapshotScripts = <String>[];
      _stubDecodedDiscoveryExec(client, (command) async {
        if (command.contains('[char]0x1f')) {
          snapshotScripts.add(command);
          if (command.contains(promptPath)) {
            return _buildExecSession(
              stdout:
                  '$promptPath\x1f${base64Encode(utf8.encode('[\n'))}'
                  '\x1f${base64Encode(utf8.encode('  "Port the installer",\n'
                  '  "/model gpt-5"\n]'))}\n',
            );
          }
          if (command.contains(metaPath)) {
            return _buildExecSession(
              stdout: _remoteSnapshotLine(
                metaPath,
                '{"schemaVersion":1,"createdAtMs":1787302131000,'
                '"hasConversation":true,"cwd":"C:/Users/demo/project"}',
              ),
            );
          }
        }
        if (command.contains('.cursor')) {
          return _buildExecSession(
            stdout: _listedFileLine(metaPath, mtime: 1787302132),
          );
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            toolName: 'Cursor Agent',
          )
          .last;

      expect(result.sessions.single.summary, 'Port the installer');
      final promptScript = snapshotScripts.singleWhere(
        (script) => script.contains(promptPath),
      );
      // The last 8 lines come from the end of the file, as on POSIX hosts.
      expect(promptScript, contains(r'if($n -ge 8)'));
    });

    test('Cursor names many untitled chats on Windows within cmd.exe limits', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      const workspace =
          'C:/Users/firstname.lastname/.cursor/chats/'
          '0123456789abcdef0123456789abcdef';
      String chatDirectory(int index) =>
          '$workspace/${'$index'.padLeft(8, '0')}-1111-4222-8333-444455556666';
      final chats = List.generate(24, chatDirectory);
      final commandLengths = <int>[];
      _stubDiscoveryExec(client, (rawCommand) async {
        commandLengths.add(rawCommand.length);
        final command = decodeEncodedPowerShell(rawCommand);
        if (command.contains('[char]0x1f')) {
          return _buildExecSession(
            stdout: [
              for (final (index, chat) in chats.indexed)
                if (command.contains("'$chat/prompt_history.json'"))
                  '$chat/prompt_history.json'
                      '\x1f${base64Encode(utf8.encode('[\n'))}'
                      '\x1f${base64Encode(utf8.encode('  "Prompt $index"\n]'))}\n'
                else if (command.contains("'$chat/meta.json'"))
                  _remoteSnapshotLine(
                    '$chat/meta.json',
                    '{"schemaVersion":1,"createdAtMs":1787302131000,'
                        '"hasConversation":true}',
                  ),
            ].join(),
          );
        }
        if (command.contains('.cursor')) {
          return _buildExecSession(
            stdout: [
              for (final (index, chat) in chats.indexed)
                _listedFileLine('$chat/meta.json', mtime: 1787302132 - index),
            ].join('\n'),
          );
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            toolName: 'Cursor Agent',
          )
          .last;

      expect(result.sessions, isNotEmpty);
      for (final info in result.sessions) {
        expect(
          info.summary,
          'Prompt ${int.parse(info.sessionId.substring(0, 8))}',
        );
      }
      // Windows OpenSSH runs exec commands through cmd.exe.
      expect(commandLengths, everyElement(lessThanOrEqualTo(8191)));
    });

    for (final indexTitle in [null, '', 'Renamed session']) {
      test(
        'Muse discovery reads fresh logs with indexTitle=$indexTitle',
        () async {
          final client = MockSshClient();
          const id = '01a0ac67-804e-7f22-8d0d-9a4e2ea626c9';
          const path = '/data/muse/sessions/2026/09/16/$id/session.jsonl';
          final commands = <String>[];
          _stubDiscoveryExec(client, (command) async {
            commands.add(command);
            if (command.contains('session-index.db')) {
              return _buildExecSession(
                stdout: indexTitle != null
                    ? jsonEncode([
                        {
                          'session_id': id,
                          'workspace_root': '/work/project',
                          'title': indexTitle,
                          'updated_at_us': 1700000000000000,
                        },
                      ])
                    : '',
              );
            }
            if (command.contains('-mindepth 5 -maxdepth 5')) {
              return _buildExecSession(stdout: path);
            }
            if (command.contains(path)) {
              return _buildExecSession(
                stdout: _remoteSnapshotLine(
                  path,
                  [
                    jsonEncode({
                      'retained_frame': 'session_permission_transaction',
                    }),
                    jsonEncode({
                      'payload_type': 'runtime.session.metadata',
                      'stream': {'id': id},
                      'payload': {
                        'record': {'workspace_root': '/work/project'},
                      },
                    }),
                    jsonEncode({
                      'payload_type': 'runtime.user_intent.accepted',
                      'payload': {
                        'refill_blocks': [
                          {'text': 'First prompt'},
                        ],
                      },
                    }),
                  ].join('\n'),
                ),
              );
            }
            return _buildExecSession();
          });
          final discovery = AgentSessionDiscoveryService();
          final result = await discovery
              .discoverSessionsStream(
                _buildDiscoverySession(client),
                toolName: 'Muse Code',
                workingDirectory: '/work/project',
              )
              .last;
          expect(result.sessions, hasLength(1));
          expect(result.sessions.single.sessionId, id);
          expect(
            result.sessions.single.summary,
            indexTitle == 'Renamed session' ? indexTitle : 'First prompt',
          );
          expect(
            discovery.buildResumeCommand(result.sessions.single),
            "cd '/work/project' && muse resume '$id'",
          );
          expect(
            commands.any((c) => c.contains('sqlite3 -readonly -json')),
            isTrue,
          );
          expect(
            commands.any(
              (c) => c.contains(r'${XDG_DATA_HOME:-$HOME/.local/share}'),
            ),
            isTrue,
          );
        },
      );
    }

    for (final windows in [false, true]) {
      for (final indexed in [false, true]) {
        if (windows && indexed) {
          continue; // Windows reads durable logs directly.
        }
        test(
          'Muse rejects copied log identities: windows=$windows indexed=$indexed',
          () async {
            final client = MockSshClient();
            if (windows) {
              when(() => client.remoteVersion)
                  .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
            }
            const originalId = '01a0ac67-804e-7f22-8d0d-9a4e2ea626c9';
            const copiedId = '01a0ac67-804e-7f22-8d0d-9a4e2ea626c0';
            final path = windows
                ? 'C:/data/muse/sessions/2026/09/16/$copiedId/session.jsonl'
                : '/data/muse/sessions/2026/09/16/$copiedId/session.jsonl';
            _stubDiscoveryExec(client, (command) async {
              final script = windows
                  ? decodeEncodedPowerShell(command)
                  : command;
              if (script.contains('session-index.db')) {
                return _buildExecSession(
                  stdout: indexed
                      ? jsonEncode([
                          {
                            'session_id': originalId,
                            'workspace_root': '/original/project',
                            'title': 'Original session',
                            'updated_at_us': 1700000000000000,
                          },
                        ])
                      : '',
                );
              }
              if (script.contains('Get-ChildItem') ||
                  script.contains('-mindepth 5 -maxdepth 5')) {
                return _buildExecSession(stdout: path);
              }
              if (script.contains(path)) {
                return _buildExecSession(
                  stdout: _remoteSnapshotLine(
                    path,
                    [
                      jsonEncode({
                        'payload_type': 'runtime.session.metadata',
                        'stream': {'id': originalId},
                        'payload': {
                          'record': {'workspace_root': '/copied/project'},
                        },
                      }),
                      jsonEncode({
                        'payload_type': 'runtime.user_intent.accepted',
                        'payload': {
                          'refill_blocks': [
                            {'text': 'Copied prompt'},
                          ],
                        },
                      }),
                    ].join('\n'),
                  ),
                );
              }
              return _buildExecSession();
            });
            final discovery = AgentSessionDiscoveryService();
            final result = await discovery
                .discoverSessionsStream(
                  _buildDiscoverySession(client),
                  toolName: 'Muse Code',
                )
                .last;
            if (indexed) {
              expect(result.sessions, hasLength(1));
              expect(result.sessions.single.sessionId, originalId);
              expect(
                result.sessions.single.workingDirectory,
                '/original/project',
              );
              expect(result.sessions.single.summary, 'Original session');
              expect(
                discovery.buildResumeCommand(result.sessions.single),
                "cd '/original/project' && muse resume '$originalId'",
              );
            } else {
              expect(result.sessions, isEmpty);
            }
          },
        );
      }
    }

    test('Muse Windows discovery reads root logs under XDG_DATA_HOME', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      const id = '01a0ac67-804e-7f22-8d0d-9a4e2ea626c9';
      const path = 'C:/custom data/muse/sessions/2026/09/16/$id/session.jsonl';
      final scripts = <String>[];
      _stubDiscoveryExec(client, (command) async {
        final script = decodeEncodedPowerShell(command);
        scripts.add(script);
        if (script.contains('Get-ChildItem')) {
          return _buildExecSession(stdout: path);
        }
        if (script.contains(path)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(
              path,
              '${jsonEncode({
                'payload_type': 'runtime.session.metadata',
                'stream': {'id': id},
                'payload': {
                  'record': {'workspace_root': r'C:\work\project'},
                },
              })}\n${jsonEncode({
                'payload_type': 'runtime.user_intent.accepted',
                'payload': {
                  'refill_blocks': [
                    {'text': 'Resume Windows work'},
                  ],
                },
              })}',
            ),
          );
        }
        return _buildExecSession();
      });
      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            toolName: 'Muse Code',
            workingDirectory: r'C:\work\project',
          )
          .last;
      expect(result.sessions, hasLength(1), reason: scripts.join('\n'));
      expect(result.sessions.single.sessionId, id);
      expect(result.sessions.single.workingDirectory, r'C:\work\project');
      final listing = scripts.singleWhere((s) => s.contains('Get-ChildItem'));
      expect(listing, contains(r'$env:XDG_DATA_HOME'));
      expect(listing, contains('-Recurse -File -Depth 4 '));
      expect(listing, contains("'.local/share/muse/sessions'"));
      const rootPattern =
          r'/muse/sessions/[0-9]{4}/[0-9]{2}/[0-9]{2}/[0-9a-fA-F-]{36}/session\.jsonl$';
      expect(
        listing.indexOf(rootPattern),
        lessThan(listing.indexOf('Select-Object -First')),
      );
      expect(scripts.join(), isNot(contains('sqlite3')));
    });

    test('Grok Build discovery resolves resumable summary metadata', () async {
      final client = MockSshClient();
      final commands = <String>[];
      const summaryPath =
          '/Users/demo/.grok/sessions/%2FUsers%2Fdepoll%2FCode%2Fflutty/'
          '019f6cb5-f7e4-7bc1-bb25-9985af59619e/summary.json';
      const sessionId = '019f6cb5-f7e4-7bc1-bb25-9985af59619e';
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('worktree list --porcelain')) {
          return _buildExecSession(
            stdout: '''
root=/Users/depoll/Code/flutty
worktree /Users/depoll/Code/flutty
HEAD a

worktree /Users/depoll/worktrees/feature
HEAD b
''',
          );
        }
        if (command.contains('GROK_SESSIONS_ROOT')) {
          return _buildExecSession(stdout: summaryPath);
        }
        if (command.contains(summaryPath)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(summaryPath, '''
{
  "info": {"id": "$sessionId", "cwd": "/Users/depoll/Code/flutty"},
  "session_summary": "Initial Grok task",
  "generated_title": "Add Grok Build support",
  "created_at": "2026-08-14T20:00:00Z",
  "updated_at": "2026-08-14T20:05:00Z",
  "last_active_at": "2026-08-14T20:04:00Z",
  "current_model_id": "grok-code-fast-1",
  "num_messages": 12
}
'''),
          );
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);
      final result = await discovery
          .discoverSessionsStream(
            session,
            workingDirectory: '/Users/depoll/Code/flutty',
            toolName: 'Grok Build',
          )
          .last;

      expect(result.sessions, hasLength(1));
      final info = result.sessions.single;
      expect(info.toolName, 'Grok Build');
      expect(info.sessionId, sessionId);
      expect(info.summary, 'Add Grok Build support');
      expect(info.workingDirectory, '/Users/depoll/Code/flutty');
      expect(info.lastActive, DateTime.parse('2026-08-14T20:04:00Z'));
      final listCommand = commands.firstWhere(
        (command) => command.contains('GROK_SESSIONS_ROOT'),
      );
      expect(listCommand, contains('%2FUsers%2Fdepoll%2FCode%2Fflutty'));
      expect(listCommand, contains('%2FUsers%2Fdepoll%2Fworktrees%2Ffeature'));
      expect(
        discovery.buildResumeCommand(info),
        "cd '/Users/depoll/Code/flutty' && grok --resume '$sessionId'",
      );
      expect(
        discovery.buildResumeCommand(info, startInYoloMode: true),
        "cd '/Users/depoll/Code/flutty' && grok --yolo --resume '$sessionId'",
      );
    });

    test('Grok Build falls back to an unscoped listing', () async {
      final client = MockSshClient();
      const summaryPath =
          '/Users/demo/.grok/sessions/%2FUsers%2Fdepoll%2FCode%2Fother/'
          '019f6cb5-f7e4-7bc1-bb25-9985af59619e/summary.json';
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('GROK_SESSIONS_ROOT')) {
          return _buildExecSession(
            stdout: command.contains('%2FUsers%2Fdepoll%2FCode%2Fflutty')
                ? ''
                : summaryPath,
          );
        }
        if (command.contains(summaryPath)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(summaryPath, '''
{"info": {"id": "019f6cb5-f7e4-7bc1-bb25-9985af59619e"}, "generated_title": "Other project work"}
'''),
          );
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/depoll/Code/flutty',
            toolName: 'Grok Build',
          )
          .last;

      expect(result.sessions.single.summary, 'Other project work');
      final listings = commands
          .where((command) => command.contains('GROK_SESSIONS_ROOT'))
          .toList(growable: false);
      expect(listings, hasLength(2));
      expect(listings.first, contains('%2FUsers%2Fdepoll%2FCode%2Fflutty'));
      expect(listings.last, contains(r'find "$GROK_SESSIONS_ROOT" -name'));
    });

    test(
      'Grok Build Windows discovery lets GROK_HOME override default',
      () async {
        final client = MockSshClient();
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');

        const summaryPath =
            'C:/grok-home/sessions/C%3A%5Cwork%5Crepo/win-session/summary.json';
        final issuedScripts = <String>[];
        _stubDiscoveryExec(client, (command) async {
          final script = decodeEncodedPowerShell(command);
          issuedScripts.add(script);
          if (script.contains('[char]0x1f') && script.contains(summaryPath)) {
            return _buildExecSession(
              stdout: _remoteSnapshotLine(summaryPath, r'''
{
  "info": {"id": "win-session", "cwd": "C:\\work\\repo"},
  "generated_title": "Resume from custom Grok home",
  "last_active_at": "2026-08-14T20:04:00Z"
}
'''),
            );
          }
          if (script.contains('Get-ChildItem') &&
              script.contains(r'$env:GROK_HOME') &&
              script.contains("'summary.json'")) {
            return _buildExecSession(stdout: '$summaryPath\n');
          }
          return _buildExecSession();
        });

        final discovery = AgentSessionDiscoveryService();
        final session = _buildDiscoverySession(client);
        final result = await discovery
            .discoverSessionsStream(session, toolName: 'Grok Build')
            .last;

        expect(
          result.sessions,
          hasLength(1),
          reason: issuedScripts.join('\n--- command ---\n'),
        );
        expect(result.sessions.single.sessionId, 'win-session');
        expect(result.sessions.single.summary, 'Resume from custom Grok home');
        final listScripts = issuedScripts
            .where(
              (script) =>
                  script.contains('Get-ChildItem') &&
                  script.contains("'summary.json'"),
            )
            .toList(growable: false);
        expect(listScripts, hasLength(1));
        expect(listScripts.single, contains(r'$env:GROK_HOME'));
        expect(
          listScripts.single,
          contains(
            r'if(![string]::IsNullOrWhiteSpace([string]$__flOverrideBase)){',
          ),
        );
      },
    );

    test('Pi discovery resolves session header id and cwd', () async {
      final client = MockSshClient();
      const sessionPath =
          '/Users/demo/.pi/agent/sessions/--Users-depoll-Code-flutty--/'
          '2026-04-12T21-07-44-781Z_01JYX7ABCD.jsonl';
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains(r'$HEAD_BIN -n 1 "$path"') &&
            command.contains(sessionPath)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(sessionPath, '''
{"type":"session","version":3,"id":"01JYX7ABCD","timestamp":"2026-04-12T21:07:44.781Z","cwd":"/Users/depoll/Code/flutty"}
{"type":"message","message":{"role":"user","content":"Fix the tmux navigator crash"}}
'''),
          );
        }
        if (command.contains('--Users-depoll-Code-flutty--')) {
          return _buildExecSession(stdout: sessionPath);
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);
      final result = await discovery
          .discoverSessionsStream(
            session,
            workingDirectory: '/Users/depoll/Code/flutty',
            toolName: 'Pi',
          )
          .last;

      expect(result.sessions, hasLength(1));
      final info = result.sessions.single;
      expect(info.toolName, 'Pi');
      expect(info.sessionId, '01JYX7ABCD');
      expect(info.summary, 'Pi session 01JYX7ABCD');
      expect(info.workingDirectory, '/Users/depoll/Code/flutty');
      expect(
        commands,
        contains(
          allOf(
            contains(r'{ find "$HOME"/.pi/agent/sessions/'),
            contains('--Users-depoll-Code-flutty--'),
            contains('-maxdepth 1'),
          ),
        ),
      );
      expect(commands, contains(contains(r'$HEAD_BIN -n 1 "$path"')));
      expect(commands, contains(contains('git -C')));
      expect(
        discovery.buildResumeCommand(info),
        "cd '/Users/depoll/Code/flutty' && pi --session '01JYX7ABCD'",
      );
    });

    test('Pi publishes header rows first and caches labels by mtime and size', () async {
      final client = MockSshClient();
      const sessionPath =
          '/Users/demo/.pi/agent/sessions/--Users-depoll-Code-flutty--/'
          '2026-04-12T21-07-44-781Z_01JYX7ABCD.jsonl';
      var size = 100;
      var labelReads = 0;
      final labelGate = Completer<void>();
      _stubDiscoveryExec(client, (command) async {
        if (command.contains(r'$HEAD_BIN -n 1 "$path"')) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(
              sessionPath,
              '{"type":"session","id":"01JYX7ABCD",'
              '"timestamp":"2026-04-12T21:07:44.781Z",'
              '"cwd":"/Users/depoll/Code/flutty"}\n',
            ),
          );
        }
        if (command.contains('Buffer.from(process.argv[1]')) {
          labelReads += 1;
          await labelGate.future;
          return _buildExecSession(
            stdout:
                '$sessionPath\x1f${base64Encode(utf8.encode('Fix the navigator'))}\n',
          );
        }
        if (command.contains('--Users-depoll-Code-flutty--')) {
          return _buildExecSession(stdout: '1777000000\t$size\t$sessionPath');
        }
        return _buildExecSession();
      });
      var now = DateTime(2026, 10, 5);
      final discovery = AgentSessionDiscoveryService(now: () => now);
      Stream<String?> summaries() => discovery
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/depoll/Code/flutty',
            toolName: 'Pi',
          )
          .map((result) => result.sessions.single.summary);

      final seen = <String?>[];
      final done = summaries().listen(seen.add).asFuture<void>();
      await pumpEventQueue();
      expect(seen, ['Pi session 01JYX7ABCD']);
      labelGate.complete();
      await done;
      expect(seen.last, 'Fix the navigator');

      // Past the discovery cache, an unchanged transcript reuses its label.
      now = now.add(const Duration(minutes: 5));
      expect(await summaries().last, 'Fix the navigator');
      expect(labelReads, 1);

      now = now.add(const Duration(minutes: 5));
      size = 200;
      expect(await summaries().last, 'Fix the navigator');
      expect(labelReads, 2);
    });

    test('Pi label extraction reads a bounded transcript prefix', () async {
      try {
        Process.runSync('node', ['--version']);
      } on ProcessException {
        markTestSkipped('Node.js is required to run the Pi label extractor');
        return;
      }
      final root = await Directory.systemTemp.createTemp('pi-labels-');
      addTearDown(() => root.delete(recursive: true));
      final bucket = Directory(
        '${root.path}/.pi/agent/sessions/--Users-depoll-Code-flutty--',
      )..createSync(recursive: true);
      String transcript(String id, {String padding = ''}) =>
          '{"type":"session","id":"$id","timestamp":"2026-04-12T21:07:44.781Z",'
          '"cwd":"/Users/depoll/Code/flutty"}\n'
          '${padding.isEmpty ? '' : '${jsonEncode({'type': 'tool_result', 'output': padding})}\n'}'
          '{"type":"message","message":{"role":"user","content":"Prompt $id"}}\n';
      final small = File('${bucket.path}/a_SMALL.jsonl')
        ..writeAsStringSync(transcript('SMALL'));
      final large = File('${bucket.path}/b_LARGE.jsonl')
        ..writeAsStringSync(transcript('LARGE', padding: 'x' * (512 << 10)));
      final client = MockSshClient();
      _stubDiscoveryExec(client, (command) async {
        if (command.contains('-maxdepth 1 -name "*.jsonl"')) {
          return _buildExecSession(
            stdout:
                '1777000000\t1\t${small.path}\n1777000000\t2\t${large.path}',
          );
        }
        // Run snapshot and label commands for real against the fixtures.
        final result = await Process.run(
          'bash',
          ['-c', command],
          environment: {
            'HOME': root.path,
            'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
            ...hostScriptShell,
          },
          includeParentEnvironment: false,
        );
        return _buildExecSession(stdout: result.stdout as String);
      });

      final result = await _realProcessDiscovery()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/depoll/Code/flutty',
            toolName: 'Pi',
          )
          .last;

      expect(
        {for (final info in result.sessions) info.sessionId: info.summary},
        {'SMALL': 'Prompt SMALL', 'LARGE': 'Pi session LARGE'},
      );
    }, skip: Platform.isWindows);

    test('Pi discovery does not guess without a pane cwd', () async {
      final client = MockSshClient();
      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            toolName: 'Pi',
          )
          .last;

      expect(result.sessions, isEmpty);
      verifyNever(() => client.execute(any()));
    });

    test('Pi discovery keeps a scoped header-only session resumable', () async {
      final client = MockSshClient();
      const sessionPath =
          '/Users/demo/.pi/agent/sessions/--Users-depoll-Code-flutty--/'
          '2026-04-12T21-07-44-781Z_01JYX7HEADER.jsonl';
      _stubDiscoveryExec(client, (command) async {
        if (command.contains(r'$HEAD_BIN -n 1 "$path"') &&
            command.contains(sessionPath)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(sessionPath, '''
{"type":"session","version":3,"id":"01JYX7HEADER","timestamp":"2026-04-12T21:07:44.781Z","cwd":"/Users/depoll/Code/flutty"}
{"type":"model_change","modelId":"example"}
'''),
          );
        }
        if (command.contains('--Users-depoll-Code-flutty--')) {
          return _buildExecSession(stdout: sessionPath);
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final result = await discovery
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/depoll/Code/flutty',
            toolName: 'Pi',
          )
          .last;

      expect(result.sessions, hasLength(1));
      expect(result.sessions.single.sessionId, '01JYX7HEADER');
      expect(result.sessions.single.summary, 'Pi session 01JYX7HEADER');
    });

    test('Pi provider preview reads the exact pane cwd bucket', () async {
      final client = MockSshClient();
      const projectPath =
          '/Users/demo/.pi/agent/sessions/--Users-depoll-Code-flutty--/'
          '2026-04-12T21-07-44-781Z_01JYX7ABCD.jsonl';
      _stubDiscoveryExec(client, (command) async {
        if (command.contains(r'$HEAD_BIN -n 1 "$path"') &&
            command.contains(projectPath)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(projectPath, '''
{"type":"session","version":3,"id":"01JYX7ABCD","timestamp":"2026-04-12T21:07:44.781Z","cwd":"/Users/depoll/Code/flutty"}
{"type":"message","message":{"role":"user","content":"Scoped Pi session"}}
'''),
          );
        }
        if (command.contains('--Users-depoll-Code-flutty--')) {
          return _buildExecSession(stdout: projectPath);
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final snapshots = await discovery
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/depoll/Code/flutty',
            maxPerTool: 1,
          )
          .toList();
      final piPreviews = snapshots
          .expand((snapshot) => snapshot.sessions)
          .where((session) => session.toolName == 'Pi')
          .toList(growable: false);

      expect(piPreviews, isNotEmpty);
      expect(piPreviews.first.sessionId, '01JYX7ABCD');
      expect(piPreviews.first.summary, 'Pi session 01JYX7ABCD');
    });

    test('Pi discovery follows explicit Git worktree buckets', () async {
      final client = MockSshClient();
      const mainPath =
          '/Users/demo/.pi/agent/sessions/--Users-depoll-Code-MonkeySSH--/'
          '2026-04-12T21-07-44-781Z_MAIN.jsonl';
      const worktreePath =
          '/Users/demo/.pi/agent/sessions/--Users-depoll-worktrees-feature--/'
          '2026-04-12T22-07-44-781Z_WORKTREE.jsonl';
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('worktree list --porcelain')) {
          return _buildExecSession(
            stdout: '''
root=/Users/depoll/Code/MonkeySSH
worktree /Users/depoll/Code/MonkeySSH
HEAD a

worktree /Users/depoll/worktrees/feature
HEAD b
''',
          );
        }
        if (command.contains(r'$HEAD_BIN -n 1 "$path"')) {
          return _buildExecSession(
            stdout:
                _remoteSnapshotLine(mainPath, '''
{"type":"session","id":"MAIN","timestamp":"2026-04-12T21:07:44.781Z","cwd":"/Users/depoll/Code/MonkeySSH"}
''') +
                _remoteSnapshotLine(worktreePath, '''
{"type":"session","id":"WORKTREE","timestamp":"2026-04-12T22:07:44.781Z","cwd":"/Users/depoll/worktrees/feature"}
'''),
          );
        }
        if (command.contains('--Users-depoll-Code-MonkeySSH--') &&
            command.contains('--Users-depoll-worktrees-feature--')) {
          return _buildExecSession(stdout: '$worktreePath\n$mainPath');
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/depoll/Code/MonkeySSH',
            toolName: 'Pi',
          )
          .last;

      expect(
        result.sessions.map((session) => session.sessionId),
        containsAll(<String>['MAIN', 'WORKTREE']),
      );
      final listCommand = commands.firstWhere(
        (command) => command.contains('-maxdepth 1'),
      );
      expect(listCommand, contains('--Users-depoll-Code-MonkeySSH--'));
      expect(listCommand, contains('--Users-depoll-worktrees-feature--'));
      expect(listCommand, isNot(contains('find ~/.pi/agent/sessions')));
    });

    test(
      'OpenCode re-queries SQLite unscoped before spawning the CLI',
      () async {
        final client = MockSshClient();
        final commands = <String>[];
        _stubDiscoveryExec(client, (command) async {
          commands.add(command);
          if (command.contains('opencode.db')) {
            return _buildExecSession(
              stdout: command.contains('/Users/depoll/Code/flutty')
                  ? ''
                  : 'session-1\x1fElsewhere\x1f\x1f1770000000\n',
            );
          }
          return _buildExecSession();
        });

        final result = await AgentSessionDiscoveryService()
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              workingDirectory: '/Users/depoll/Code/flutty',
              toolName: 'OpenCode',
            )
            .last;

        expect(result.sessions.single.sessionId, 'session-1');
        expect(
          commands.where((command) => command.contains('opencode.db')),
          hasLength(2),
        );
        expect(
          commands.where((command) => command.contains('session list')),
          isEmpty,
        );
      },
    );

    test('Hermes discovery reads the state database', () async {
      final client = MockSshClient();
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('state.db')) {
          return _buildExecSession(
            stdout: <String>[
              '20250305_091523_a1b2c3',
              'Refactor auth',
              '/Users/depoll/Code/flutty',
              '1783405351',
            ].join('\x1f'),
          );
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);
      final result = await discovery
          .discoverSessionsStream(session, toolName: 'Hermes')
          .last;

      expect(result.sessions, hasLength(1));
      final info = result.sessions.single;
      expect(info.toolName, 'Hermes');
      expect(info.sessionId, '20250305_091523_a1b2c3');
      expect(info.summary, 'Refactor auth');
      expect(info.workingDirectory, '/Users/depoll/Code/flutty');
      expect(
        discovery.buildResumeCommand(info),
        "cd '/Users/depoll/Code/flutty' && "
        "hermes --resume '20250305_091523_a1b2c3'",
      );
      // Gateway chats from messaging platforms must stay out of the picker,
      // and HERMES_HOME must be honoured when set. The SQL is shell-quoted,
      // so assert on tokens that survive escaping.
      final query = commands.firstWhere((c) => c.contains('state.db'));
      expect(query, contains('source IN ('));
      expect(query, contains('cli'));
      expect(query, contains('tui'));
      expect(query, contains('parent_session_id IS NULL'));
      expect(query, contains(r'${HERMES_HOME:-$HOME/.hermes}/state.db'));
      expect(query, contains(r'if [ -f "$__fl_hermes_db" ]; then'));
    });

    test(
      'Hermes discovery leaves a host without a state database alone',
      () async {
        final home = await Directory.systemTemp.createTemp('hermes-absent-');
        addTearDown(() => home.delete(recursive: true));
        // A Hermes home without history, and a sqlite3 that records any call
        // and, like the real one, creates the database file it opens.
        final hermesHome = Directory('${home.path}/.hermes')..createSync();
        final calls = File('${home.path}/sqlite3-calls');
        final fakeSqlite = File('${home.path}/.local/bin/sqlite3')
          ..createSync(recursive: true)
          ..writeAsStringSync(
            '#!/bin/sh\n'
            'echo "\$@" >> "${calls.path}"\n'
            r'for arg do case "$arg" in *state.db) : >> "$arg";; esac; done'
            '\n'
            r'printf "phantom\037Phantom\037/tmp\0371783405351\n"'
            '\n',
          );
        final chmod = await Process.run('chmod', ['+x', fakeSqlite.path]);
        expect(chmod.exitCode, 0, reason: '${chmod.stderr}');

        final client = MockSshClient();
        _stubDiscoveryExec(client, (command) async {
          if (!command.contains('state.db')) return _buildExecSession();
          // Run the query for real; the profile PATH puts $HOME/.local/bin
          // ahead of the system sqlite3.
          final result = await Process.run(
            'bash',
            ['-c', command],
            environment: {
              'HOME': home.path,
              'PATH': '/usr/bin:/bin',
              ...hostScriptShell,
            },
            includeParentEnvironment: false,
          );
          return _buildExecSession(stdout: result.stdout as String);
        });
        Future<DiscoveredSessionsResult> discover() => _realProcessDiscovery()
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              toolName: 'Hermes',
            )
            .last;

        final result = await discover();
        expect(hermesHome.listSync(), isEmpty);
        expect(calls.existsSync(), isFalse);
        expect(result.sessions, isEmpty);
        expect(result.failedTools, isEmpty);
        expect(result.attemptedTools, contains('Hermes'));

        // Once the database exists, the same command queries it.
        File('${hermesHome.path}/state.db').createSync();
        final withDatabase = await discover();
        expect(withDatabase.sessions.single.sessionId, 'phantom');
        expect(
          calls.readAsStringSync(),
          contains('${hermesHome.path}/state.db'),
        );
      },
      skip: Platform.isWindows,
    );

    test(
      'OpenCode SQLite discovery keeps a multi-line title on one row',
      () async {
        try {
          Process.runSync('sqlite3', ['-version']);
        } on ProcessException {
          markTestSkipped(
            'sqlite3 is required to query a real OpenCode database',
          );
          return;
        }
        final home = await Directory.systemTemp.createTemp('opencode-db-');
        addTearDown(() => home.delete(recursive: true));
        final dataDirectory = Directory('${home.path}/.local/share/opencode')
          ..createSync(recursive: true);
        const fixtureSql =
            'CREATE TABLE session_v2 (id TEXT PRIMARY KEY, title TEXT, '
            'directory TEXT, time_updated INTEGER, parent_id TEXT, '
            'time_archived INTEGER); '
            "INSERT INTO session_v2 VALUES ('ses_multi', "
            "'Fix the build' || char(10) || 'on Linux', "
            "'/Users/depoll/Code/flutty', 1783405351000, NULL, NULL); "
            "INSERT INTO session_v2 VALUES ('ses_child', 'Child', "
            "'/Users/depoll/Code/flutty', 1783405352000, 'ses_multi', NULL);";
        final schema = await Process.run('sqlite3', [
          '${dataDirectory.path}/opencode.db',
          fixtureSql,
        ]);
        expect(schema.exitCode, 0, reason: '${schema.stderr}');

        final client = MockSshClient();
        _stubDiscoveryExec(client, (command) async {
          if (!command.contains('opencode.db')) return _buildExecSession();
          final result = await Process.run(
            'bash',
            ['-c', command],
            environment: {
              'HOME': home.path,
              'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
              ...hostScriptShell,
            },
            includeParentEnvironment: false,
          );
          return _buildExecSession(stdout: result.stdout as String);
        });

        final result = await _realProcessDiscovery()
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              toolName: 'OpenCode',
            )
            .last;

        final info = result.sessions.single;
        expect(info.sessionId, 'ses_multi');
        expect(info.summary, 'Fix the build on Linux');
        expect(info.workingDirectory, '/Users/depoll/Code/flutty');
        expect(
          info.lastActive,
          DateTime.fromMillisecondsSinceEpoch(1783405351000),
        );
      },
      skip: Platform.isWindows,
    );

    test('Hermes discovery keeps a multi-line title on one row', () async {
      try {
        Process.runSync('sqlite3', ['-version']);
      } on ProcessException {
        markTestSkipped('sqlite3 is required to query a real Hermes database');
        return;
      }
      final home = await Directory.systemTemp.createTemp('hermes-db-');
      addTearDown(() => home.delete(recursive: true));
      final hermesHome = Directory('${home.path}/.hermes')..createSync();
      const fixtureSql =
          'CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT, '
          'title TEXT, display_name TEXT, cwd TEXT, started_at REAL, '
          'ended_at REAL, parent_session_id TEXT, archived INTEGER); '
          "INSERT INTO sessions VALUES ('20250305_091523_a1b2c3', 'cli', "
          "'Refactor auth' || char(10) || 'and tests', NULL, "
          "'/Users/depoll/Code/flutty', 1783405351.5, NULL, NULL, 0); "
          "INSERT INTO sessions VALUES ('gateway', 'telegram', 'Chat', "
          "NULL, '/Users/depoll/Code/flutty', 1783405352, NULL, NULL, 0);";
      final schema = await Process.run('sqlite3', [
        '${hermesHome.path}/state.db',
        fixtureSql,
      ]);
      expect(schema.exitCode, 0, reason: '${schema.stderr}');

      final client = MockSshClient();
      _stubDiscoveryExec(client, (command) async {
        if (!command.contains('state.db')) return _buildExecSession();
        final result = await Process.run(
          'bash',
          ['-c', command],
          environment: {
            'HOME': home.path,
            'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
            ...hostScriptShell,
          },
          includeParentEnvironment: false,
        );
        return _buildExecSession(stdout: result.stdout as String);
      });

      final result = await _realProcessDiscovery()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            toolName: 'Hermes',
          )
          .last;

      final info = result.sessions.single;
      expect(info.sessionId, '20250305_091523_a1b2c3');
      expect(info.summary, 'Refactor auth and tests');
      expect(info.workingDirectory, '/Users/depoll/Code/flutty');
      expect(
        info.lastActive,
        DateTime.fromMillisecondsSinceEpoch(1783405351000),
      );
    }, skip: Platform.isWindows);

    group('without a control channel', () {
      const tools = [
        AgentLaunchTool.claudeCode,
        AgentLaunchTool.codex,
        AgentLaunchTool.copilotCli,
        AgentLaunchTool.cursorAgent,
        AgentLaunchTool.pi,
      ];
      List<String> rows(DiscoveredSessionsResult result) => [
        for (final s in result.sessions)
          [
            s.toolName,
            s.sessionId,
            s.summary,
            s.workingDirectory,
            s.lastActive,
          ].join(' '),
      ];

      test(
        'all agents of a Windows host are listed by one PowerShell',
        () async {
          const folder = 'C:/Users/demo/.copilot/session-state/abc';
          String output(String script) => switch (script) {
            final s when !s.contains('workspace.yaml') => '',
            final s when s.contains('[char]0x1f') => _remoteSnapshotLine(
              '$folder/workspace.yaml',
              'id: abc\ncwd: C:\\proj\nsummary: My session\n'
                  'updated_at: 2026-07-05T00:00:00Z\n',
            ),
            _ => '$folder/workspace.yaml\n',
          };
          Future<(List<String>, int)> list({
            required bool sharesPowerShell,
          }) async {
            final client = MockSshClient();
            when(() => client.remoteVersion)
                .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
            var channels = 0;
            _stubDecodedDiscoveryExec(client, (script) {
              channels++;
              return sharesPowerShell && script.contains('RunspacePool')
                  ? _WindowsListHost(output)
                  : _buildExecSession(stdout: output(script));
            });
            final result = await AgentSessionDiscoveryService()
                .discoverSessionsStream(
                  _buildDiscoverySession(client),
                  workingDirectory: r'C:\proj',
                  tools: tools,
                )
                .last;
            return (rows(result), channels);
          }

          final (alone, channelsAlone) = await list(sharesPowerShell: false);
          final (shared, channels) = await list(sharesPowerShell: true);
          expect(shared, hasLength(1));
          expect(shared, alone);
          expect(channelsAlone, greaterThan(tools.length));
          expect(channels, 1);
        },
      );

      test('all agents of a POSIX host are listed by one sh', () async {
        final home = await Directory.systemTemp.createTemp('agent-lists-');
        addTearDown(() => home.delete(recursive: true));
        void write(String path, String content) => File('${home.path}/$path')
          ..createSync(recursive: true)
          ..writeAsStringSync(content);
        write(
          '.copilot/session-state/abc/workspace.yaml',
          "id: abc\ncwd: ${home.path}\nsummary: It's 100% größer\n"
              'updated_at: 2026-07-05T00:00:00Z\n',
        );
        write(
          '.claude/projects/${home.path.replaceAll(RegExp('[^a-zA-Z0-9]'), '-')}'
              '/11111111-2222-4333-8444-555555555555.jsonl',
          '${jsonEncode({
            'type': 'user',
            'message': {'role': 'user', 'content': 'Fix the build'},
            'uuid': 'u',
            'timestamp': '2026-07-05T00:00:00Z',
            'cwd': home.path,
            'sessionId': '11111111-2222-4333-8444-555555555555',
          })}\n',
        );
        write(
          '.pi/agent/sessions/${piEncodedSessionDirectoryName(home.path)}'
              '/2026-07-05T00-00-00-000Z_pi-session.jsonl',
          '${jsonEncode({'type': 'session', 'version': 3, 'id': 'pi-session', 'timestamp': '2026-07-05T00:00:00.000Z', 'cwd': home.path})}\n',
        );
        final environment = {
          'HOME': home.path,
          'PATH': '/usr/bin:/bin',
          ...hostScriptShell,
        };
        Future<(List<String>, int)> list({required bool sharesShell}) async {
          final client = MockSshClient();
          var channels = 0;
          _stubDiscoveryExec(client, (command) async {
            channels++;
            if (command.startsWith('exec sh -c ')) {
              return ProcessExecSession(
                await Process.start(
                  'sh',
                  ['-c', command],
                  environment: environment,
                  includeParentEnvironment: false,
                ),
              );
            }
            final result = await Process.run(
              'sh',
              ['-c', command],
              environment: environment,
              includeParentEnvironment: false,
            );
            return _buildExecSession(stdout: result.stdout as String);
          }, sharesShell: sharesShell);
          final discovery = _realProcessDiscovery();
          final session = _buildDiscoverySession(client);
          Future<List<String>> last({String? toolName}) async => rows(
            await discovery
                .discoverSessionsStream(
                  session,
                  workingDirectory: home.path,
                  toolName: toolName,
                  tools: toolName == null ? tools : null,
                )
                .last,
          );
          // Pi's own list reads labels too, with a node the PATH may not have.
          return ([...await last(toolName: 'Pi'), ...await last()], channels);
        }

        final (alone, channelsAlone) = await list(sharesShell: false);
        final (shared, channels) = await list(sharesShell: true);
        expect(shared, hasLength(4));
        expect(shared, alone);
        expect(channelsAlone, greaterThan(tools.length));
        // Each list has one, after those for the git worktrees and the login
        // environment.
        expect(channels, lessThanOrEqualTo(5));
      }, skip: Platform.isWindows);
    });

    test('toolName limits discovery to the requested provider', () async {
      final client = MockSshClient();
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('session list --format json')) {
          return _buildExecSession(
            stdout: '[{"id":"session-1","title":"OpenCode only","directory":"/Users/depoll/Code/flutty","updated":"2026-04-21T20:00:00.000Z"}]',
          );
        }
        if (command.contains(r'find "$CODEX_ROOT/sessions"')) {
          return _buildExecSession(stdout: '/tmp/rollout-should-not-run.jsonl');
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);
      final result = await discovery
          .discoverSessionsStream(session, toolName: 'OpenCode')
          .last;

      expect(result.sessions.map((session) => session.toolName), ['OpenCode']);
      expect(result.sessions.map((session) => session.sessionId), [
        'session-1',
      ]);
      expect(
        commands.where(
          (command) => command.contains('session list --format json'),
        ),
        hasLength(1),
      );
      expect(
        commands.where(
          (command) => command.contains(r'find "$CODEX_ROOT/sessions"'),
        ),
        isEmpty,
      );
    });

    test(
      'prefetchSessions warms the cache for the next visible load',
      () async {
        final client = MockSshClient();
        final commands = <String>[];
        _stubDiscoveryExec(client, (command) async {
          commands.add(command);
          if (command.contains('session list --format json')) {
            return _buildExecSession(
              stdout: '[{"id":"session-1","title":"Prefetched result","directory":"/Users/depoll/Code/flutty","updated":"2026-04-21T20:00:00.000Z"}]',
            );
          }
          return _buildExecSession();
        });

        final discovery = AgentSessionDiscoveryService();
        final session = _buildDiscoverySession(client);

        await discovery.prefetchSessions(session, maxPerTool: 6);
        final commandCountAfterPrefetch = commands.length;
        final result = await discovery.discoverSessionsStream(session).first;

        expect(result.sessions.map((session) => session.sessionId), [
          'session-1',
        ]);
        expect(commands.length, commandCountAfterPrefetch);
      },
    );

    test('reuses fresh results for repeated loads in the same scope', () async {
      final client = MockSshClient();
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('session list --format json')) {
          return _buildExecSession(
            stdout: '[{"id":"session-1","title":"Cache result","directory":"/Users/depoll/Code/flutty","updated":"2026-04-21T20:00:00.000Z"}]',
          );
        }
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);

      final firstResults = await discovery
          .discoverSessionsStream(session)
          .toList();
      final firstCommandCount = commands.length;
      final secondResults = await discovery
          .discoverSessionsStream(session)
          .toList();

      expect(firstResults, isNotEmpty);
      expect(firstResults.last.sessions.map((session) => session.sessionId), [
        'session-1',
      ]);
      expect(secondResults, hasLength(1));
      expect(
        secondResults.single.sessions.map((session) => session.sessionId),
        ['session-1'],
      );
      expect(commands.length, firstCommandCount);
    });

    test(
      'invalidateSession forces the next load to re-probe providers',
      () async {
        final client = MockSshClient();
        final commands = <String>[];
        when(() => client.execute(any())).thenAnswer((invocation) async {
          commands.add(invocation.positionalArguments.first as String);
          return _buildExecSession();
        });
        final discovery = AgentSessionDiscoveryService();
        final session = _buildDiscoverySession(client);

        await discovery.discoverSessionsStream(session).drain<void>();
        final firstCommandCount = commands.length;
        await discovery.discoverSessionsStream(session).drain<void>();
        expect(commands.length, firstCommandCount);

        discovery.invalidateSession(session);
        await discovery.discoverSessionsStream(session).drain<void>();

        expect(commands.length, greaterThan(firstCommandCount));
      },
    );

    test(
      'invalidating one host preserves another host’s in-flight caches',
      () async {
        final clients = [MockSshClient(), MockSshClient()];
        final probeStarted = [Completer<void>(), Completer<void>()];
        final finishProbes = Completer<void>();
        final commandCounts = [0, 0];
        final worktreeCounts = [0, 0];
        for (var index = 0; index < clients.length; index++) {
          when(() => clients[index].execute(any()))
              .thenAnswer((invocation) async {
                commandCounts[index]++;
                final command = invocation.positionalArguments.first as String;
                if (command.contains('worktree list --porcelain')) {
                  worktreeCounts[index]++;
                  if (!probeStarted[index].isCompleted) {
                    probeStarted[index].complete();
                    await finishProbes.future;
                  }
                  return _buildExecSession(
                    stdout: 'root=/project\nworktree /project\n',
                  );
                }
                return _buildExecSession();
              });
        }
        final sessions = [
          _buildDiscoverySession(clients[0]),
          SshSession(
            connectionId: 2,
            hostId: 2,
            client: clients[1],
            config: const SshConnectionConfig(
              hostname: 'other.example.com',
              port: 22,
              username: 'demo',
            ),
          ),
        ];
        final discovery = AgentSessionDiscoveryService();
        final loads = [
          for (final session in sessions)
            discovery
                .discoverSessionsStream(
                  session,
                  workingDirectory: '/project',
                  toolName: 'OpenCode',
                )
                .last,
        ];
        await Future.wait(probeStarted.map((started) => started.future));
        discovery.invalidateSession(sessions[0]);
        finishProbes.complete();
        await Future.wait(loads);

        final cachedCommandCount = commandCounts[1];
        await discovery
            .discoverSessionsStream(
              sessions[1],
              workingDirectory: '/project',
              toolName: 'OpenCode',
            )
            .last;
        expect(commandCounts[1], cachedCommandCount);
        for (final session in sessions) {
          await discovery
              .discoverSessionsStream(
                session,
                workingDirectory: '/project',
                toolName: 'OpenCode',
                maxPerTool: 24,
              )
              .last;
        }
        expect(worktreeCounts, [2, 1]);
      },
    );

    test('invalidated discoveries cannot republish stale snapshots', () async {
      final client = MockSshClient();
      final oldProbeStarted = Completer<void>();
      final finishOldProbe = Completer<void>();
      var probes = 0;
      _stubDiscoveryExec(client, (command) async {
        if (command.contains('session list --format json')) {
          final probe = ++probes;
          if (probe == 1) {
            oldProbeStarted.complete();
            await finishOldProbe.future;
          }
          return _buildExecSession(
            stdout: jsonEncode([
              {
                'id': 'session-$probe',
                'title': 'Discovery result',
                'directory': '/project',
                'updated': '2026-04-21T20:00:00.000Z',
              },
            ]),
          );
        }
        return _buildExecSession();
      });
      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);
      final oldLoad = discovery
          .discoverSessionsStream(session, toolName: 'OpenCode')
          .last;
      await oldProbeStarted.future;
      discovery.invalidateSession(session);
      finishOldProbe.complete();
      expect((await oldLoad).sessions.single.sessionId, 'session-1');

      final refreshed = await discovery
          .discoverSessionsStream(session, toolName: 'OpenCode')
          .toList();

      expect(probes, 2);
      expect(refreshed.last.sessions.single.sessionId, 'session-2');
      expect(
        refreshed.expand((result) => result.sessions).map((s) => s.sessionId),
        everyElement('session-2'),
      );
    });

    test(
      'reuses related worktree lookups across max-per-tool refreshes',
      () async {
        final client = MockSshClient();
        final commands = <String>[];
        _stubDiscoveryExec(client, (command) async {
          commands.add(command);
          if (command.contains('worktree list --porcelain')) {
            return _buildExecSession(
              stdout: '''
root=/Users/depoll/Code/flutty
worktree /Users/depoll/Code/flutty
HEAD afdab6c
branch refs/heads/main
''',
            );
          }
          if (command.contains('session list --format json')) {
            return _buildExecSession(
              stdout: '[{"id":"session-1","title":"Scoped cache result","directory":"/Users/depoll/Code/flutty","updated":"2026-04-21T20:00:00.000Z"}]',
            );
          }
          return _buildExecSession();
        });

        final discovery = AgentSessionDiscoveryService();
        final session = _buildDiscoverySession(client);

        final firstResults = await discovery
            .discoverSessionsStream(
              session,
              workingDirectory: '/Users/depoll/Code/flutty',
            )
            .toList();
        final secondResults = await discovery
            .discoverSessionsStream(
              session,
              workingDirectory: '/Users/depoll/Code/flutty',
              maxPerTool: 24,
            )
            .toList();

        expect(firstResults.last.sessions.map((session) => session.sessionId), [
          'session-1',
        ]);
        expect(
          secondResults.last.sessions.map((session) => session.sessionId),
          ['session-1'],
        );
        expect(
          commands.where(
            (command) => command.contains('worktree list --porcelain'),
          ),
          hasLength(1),
        );
        expect(
          commands.where(
            (command) => command.contains('session list --format json'),
          ),
          hasLength(2),
        );
      },
    );
  });
  group('discovery speed and reliability', () {
    bool isEnvironmentCapture(String command) =>
        command.contains(_environmentCaptureMarker);
    bool isSnapshot(String command) => command.contains('SEP=');

    test('sources the login profile once and reuses what it set', () async {
      final client = MockSshClient();
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (isEnvironmentCapture(command)) {
          return _buildExecSession(
            stdout: _capturedEnvironment({
              'PATH': '/opt/tools/bin:/usr/bin',
              'HERMES_HOME': '/data/hermes',
            }),
          );
        }
        return _buildExecSession();
      });
      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);

      await discovery.discoverSessionsStream(session, toolName: 'Hermes').last;
      await discovery
          .discoverSessionsStream(session, toolName: 'Grok Build')
          .last;

      final captures = commands.where(isEnvironmentCapture).toList();
      expect(captures, hasLength(1));
      expect(captures.single, contains('. ~/.zshrc'));
      const exports =
          "export PATH='/opt/tools/bin:/usr/bin'; "
          "export HERMES_HOME='/data/hermes'; ";
      final queries = commands
          .where((c) => c.contains('state.db') || c.contains('summary.json'))
          .toList();
      expect(queries, hasLength(2));
      for (final query in queries) {
        expect(query, startsWith('{ $exports'));
        expect(query, isNot(contains('. ~/.zshrc')));
      }

      // An agent install changes PATH: invalidation captures it again.
      discovery.invalidateSession(session);
      await discovery.discoverSessionsStream(session, toolName: 'Hermes').last;
      expect(commands.where(isEnvironmentCapture), hasLength(2));
    });

    test(
      'sources the profile per command when the capture fails, and retries',
      () async {
        final client = MockSshClient();
        final commands = <String>[];
        _stubDiscoveryExec(client, (command) async {
          commands.add(command);
          // A capture cut short: PATH arrives but not the closing record.
          if (isEnvironmentCapture(command)) {
            return _buildExecSession(
              stdout: '$_environmentCaptureMarker:PATH=L3Vzci9iaW4=',
            );
          }
          return _buildExecSession();
        });
        var now = DateTime(2026, 11, 29, 9);
        final discovery = AgentSessionDiscoveryService(now: () => now);
        final session = _buildDiscoverySession(client);

        await discovery
            .discoverSessionsStream(session, toolName: 'Hermes')
            .last;
        await discovery
            .discoverSessionsStream(session, toolName: 'Grok Build')
            .last;

        final queries = commands
            .where((c) => c.contains('state.db') || c.contains('summary.json'))
            .toList();
        expect(queries, hasLength(2));
        for (final query in queries) {
          expect(query, contains('. ~/.zshrc'));
          expect(query, isNot(contains("export PATH='/usr/bin'")));
        }
        // The failure is remembered briefly instead of repeated per command.
        expect(commands.where(isEnvironmentCapture), hasLength(1));

        now = now.add(const Duration(minutes: 2));
        await discovery
            .discoverSessionsStream(session, toolName: 'Hermes')
            .last;
        expect(commands.where(isEnvironmentCapture), hasLength(2));
      },
    );

    test('refreshes an old capture behind the command that uses it', () async {
      final client = MockSshClient();
      final commands = <String>[];
      var path = '/first/bin';
      var captureFails = false;
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (isEnvironmentCapture(command)) {
          return _buildExecSession(
            stdout: captureFails ? '' : _capturedEnvironment({'PATH': path}),
          );
        }
        return _buildExecSession();
      });
      var now = DateTime(2026, 11, 29, 9);
      final discovery = AgentSessionDiscoveryService(now: () => now);
      final session = _buildDiscoverySession(client);
      Future<String> hermesQuery() async {
        commands.clear();
        await discovery
            .discoverSessionsStream(session, toolName: 'Hermes')
            .last;
        // Let a refresh that runs behind the query finish.
        await pumpEventQueue();
        return commands.firstWhere((c) => c.contains('state.db'));
      }

      expect(await hermesQuery(), contains("export PATH='/first/bin'; "));

      // Past the refresh age the query still runs with what is known, and
      // the next one sees the new environment.
      now = now.add(const Duration(minutes: 11));
      path = '/second/bin';
      expect(await hermesQuery(), contains("export PATH='/first/bin'; "));
      expect(commands.where(isEnvironmentCapture), hasLength(1));
      now = now.add(const Duration(minutes: 1));
      expect(await hermesQuery(), contains("export PATH='/second/bin'; "));
      expect(commands.where(isEnvironmentCapture), isEmpty);

      // A refresh that fails keeps the environment, and is not retried by
      // every command after it.
      now = now.add(const Duration(minutes: 11));
      captureFails = true;
      expect(await hermesQuery(), contains("export PATH='/second/bin'; "));
      expect(commands.where(isEnvironmentCapture), hasLength(1));
      now = now.add(const Duration(minutes: 1));
      expect(await hermesQuery(), contains("export PATH='/second/bin'; "));
      expect(commands.where(isEnvironmentCapture), isEmpty);
    });

    test(
      'reads of fixed paths and the git probe never wait for the profile',
      () async {
        final client = MockSshClient();
        final commands = <String>[];
        _stubDiscoveryExec(client, (command) async {
          commands.add(command);
          return _buildExecSession();
        });

        for (final toolName in ['Claude Code', 'Cursor Agent']) {
          await AgentSessionDiscoveryService()
              .discoverSessionsStream(
                _buildDiscoverySession(client),
                workingDirectory: '/repo',
                toolName: toolName,
              )
              .last;
        }

        expect(commands, anyElement(contains('worktree list --porcelain')));
        expect(commands, anyElement(contains('.claude/history.jsonl')));
        expect(commands, isNot(anyElement(contains('. ~/.zshrc'))));
        expect(commands.where(isEnvironmentCapture), isEmpty);
      },
    );

    test('the control channel captures the login environment once', () async {
      final client = MockSshClient();
      final backendService = _MockTerminalConnectionBackendService();
      final backend = _MockTerminalConnectionBackend();
      final commands = <String>[];
      final session = _buildDiscoverySession(client)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'dev';
      when(() => backendService.resolve(session)).thenReturn(backend);
      when(() => backend.capabilities).thenReturn(
        const TerminalBackendCapabilities(
          clientCommandsUseControlChannel: true,
        ),
      );
      when(
        () => backend.runClientCommand(any(), priority: any(named: 'priority')),
      ).thenAnswer((invocation) async {
        final command = invocation.positionalArguments.first as String;
        commands.add(command);
        return TerminalClientCommandResult(
          output: _markedDiscoveryOutput(
            isEnvironmentCapture(command)
                ? _capturedEnvironment({'PATH': '/opt/tools/bin:/usr/bin'})
                : '',
          ),
          exitCode: 0,
        );
      });
      final discovery = AgentSessionDiscoveryService(
        terminalBackendService: backendService,
      );

      // Every tool at once: the commands that need the profile share one
      // capture instead of sourcing it each.
      await discovery.discoverSessionsStream(session).last;

      expect(commands.where(isEnvironmentCapture), hasLength(1));
      expect(
        commands.where((c) => c.contains('. ~/.zshrc')),
        hasLength(1),
        reason: 'only the capture sources the profile',
      );
      expect(
        commands.firstWhere((c) => c.contains('state.db')),
        startsWith("{ export PATH='/opt/tools/bin:/usr/bin'; "),
      );
      verifyNever(() => client.execute(any()));
    });

    test('a Windows remote is never asked for a POSIX environment', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        return _buildExecSession();
      });

      await AgentSessionDiscoveryService()
          .discoverSessionsStream(_buildDiscoverySession(client))
          .last;

      expect(commands, isNotEmpty);
      expect(commands.where(isEnvironmentCapture), isEmpty);
    });

    group('Claude', () {
      const sessionId = '0d8d2b7c-6f1e-4d0f-9c1a-2b3c4d5e6f70';
      const transcriptPath =
          '/Users/demo/.claude/projects/-repo/$sessionId.jsonl';
      final history = jsonEncode({
        'sessionId': sessionId,
        'project': '/repo',
        'display': 'Latest prompt',
        'timestamp': 1780000000000,
      });
      String snapshot(String title) =>
          '$transcriptPath\x1f\x1f'
          '${base64Encode(utf8.encode('{"customTitle":"$title"}\n'))}\n';

      test('lists the index rows before any transcript is read', () async {
        final client = MockSshClient();
        final transcriptRead = Completer<void>();
        _stubDiscoveryExec(client, (command) async {
          if (command.contains('.claude/history.jsonl')) {
            return _buildExecSession(stdout: history);
          }
          if (command.contains('find ~/.claude/projects')) {
            return _buildExecSession(stdout: _listedFileLine(transcriptPath));
          }
          if (isSnapshot(command)) {
            await transcriptRead.future;
            return _buildExecSession(stdout: snapshot('Renamed title'));
          }
          return _buildExecSession();
        });
        final results = <DiscoveredSessionsResult>[];
        final done = AgentSessionDiscoveryService()
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              toolName: 'Claude Code',
            )
            .forEach(results.add);

        await pumpEventQueue();
        expect(results, hasLength(1));
        expect(results.single.sessions.single.summary, 'Latest prompt');

        transcriptRead.complete();
        await done;
        expect(results, hasLength(2));
        expect(results.last.sessions.single.summary, 'Renamed title');
      });

      test('searches only the transcripts of the sessions it lists', () async {
        final client = MockSshClient();
        final commands = <String>[];
        String id(int index) =>
            '00000000-0000-4000-8000-${index.toString().padLeft(12, '0')}';
        _stubDiscoveryExec(client, (command) async {
          commands.add(command);
          if (command.contains('.claude/history.jsonl')) {
            return _buildExecSession(
              stdout: [
                for (var index = 0; index < 60; index++)
                  jsonEncode({
                    'sessionId': id(index),
                    'project': '/repo',
                    'display': 'Prompt $index',
                    'timestamp': 1780000000000 + index,
                  }),
              ].join('\n'),
            );
          }
          if (command.contains('find ~/.claude/projects')) {
            return _buildExecSession(
              stdout: [
                for (var index = 0; index < 60; index++)
                  if (command.contains(id(index)))
                    _listedFileLine(
                      '/Users/demo/.claude/projects/-repo/${id(index)}.jsonl',
                    ),
              ].join('\n'),
            );
          }
          return _buildExecSession();
        });

        final result = await AgentSessionDiscoveryService()
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              toolName: 'Claude Code',
              maxPerTool: 30,
            )
            .last;

        expect(result.sessions, hasLength(30));
        int transcripts(String command) =>
            RegExp(r'\.claude/projects/-repo/').allMatches(command).length;
        final snapshots = commands.where(isSnapshot).toList();
        // 30 transcripts at two 16 KiB segments each: two commands of at
        // most 22, not one command for all 60 sessions.
        expect(snapshots.map(transcripts), [22, 8]);
        expect(
          snapshots,
          everyElement(contains(r'$HEAD_BIN -c 65536 "$path"')),
        );
        expect(
          snapshots,
          everyElement(contains(r'$TAIL_BIN -c 65536 "$path"')),
        );
        expect(
          snapshots,
          everyElement(contains(r'index($0,"\"customTitle\"")')),
        );
      });

      test('a reopened picker keeps titles and reads only changed '
          'transcripts', () async {
        final client = MockSshClient();
        final commands = <String>[];
        var size = 1000;
        var title = 'Renamed title';
        Completer<void>? transcriptRead;
        _stubDiscoveryExec(client, (command) async {
          commands.add(command);
          if (command.contains('.claude/history.jsonl')) {
            return _buildExecSession(stdout: history);
          }
          if (command.contains('find ~/.claude/projects')) {
            return _buildExecSession(
              stdout: '1780000000\t$size\t$transcriptPath',
            );
          }
          if (isSnapshot(command)) {
            await transcriptRead?.future;
            return _buildExecSession(stdout: snapshot(title));
          }
          return _buildExecSession();
        });
        var now = DateTime(2026, 11, 29, 9);
        final discovery = AgentSessionDiscoveryService(now: () => now);
        final session = _buildDiscoverySession(client);
        Stream<DiscoveredSessionsResult> load() =>
            discovery.discoverSessionsStream(session, toolName: 'Claude Code');

        expect((await load().last).sessions.single.summary, 'Renamed title');
        expect(commands.where(isSnapshot), hasLength(1));

        // Reopened ten minutes later, unchanged: the old list shows at once,
        // a new discovery still runs, and the transcript is not read again.
        now = now.add(const Duration(minutes: 10));
        final reopened = await load().toList();
        expect(reopened.length, greaterThan(1));
        expect(
          reopened.map((result) => result.sessions.single.summary),
          everyElement('Renamed title'),
        );
        expect(
          commands.where((c) => c.contains('.claude/history.jsonl')),
          hasLength(2),
        );
        expect(commands.where(isSnapshot), hasLength(1));

        // The transcript grew and was renamed. Until it is read, the row
        // keeps the title it had instead of falling back to the prompt.
        now = now.add(const Duration(minutes: 10));
        size = 2000;
        title = 'Renamed again';
        transcriptRead = Completer<void>();
        final results = <DiscoveredSessionsResult>[];
        final done = load().forEach(results.add);
        await pumpEventQueue();
        expect(results.length, greaterThanOrEqualTo(2));
        expect(
          results.map((result) => result.sessions.single.summary),
          everyElement('Renamed title'),
        );
        transcriptRead.complete();
        await done;
        expect(results.last.sessions.single.summary, 'Renamed again');
        expect(commands.where(isSnapshot), hasLength(2));
      });
    });

    test('Codex names rows from the header and index, then searches '
        'prompts only for unnamed ones', () async {
      final client = MockSshClient();
      const root = '/Users/demo/.codex/sessions/2026/04/20';
      const namedId = '019dcbf6-c80e-7c30-b7fa-3d352bda8c4d';
      const unnamedId = '019dcbf6-c80e-7c30-b7fa-3d352bda8c4e';
      const named = '$root/rollout-2026-04-20T10-00-00-$namedId.jsonl';
      const unnamed = '$root/rollout-2026-04-20T11-00-00-$unnamedId.jsonl';
      String header(String id) =>
          '{"timestamp":"2026-04-20T10:00:00Z","type":"session_meta",'
          '"payload":{"id":"$id","cwd":"/repo","base_instructions":"You are';
      final commands = <String>[];
      final promptSearch = Completer<void>();
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains(r'find "$CODEX_ROOT/sessions"')) {
          return _buildExecSession(
            stdout:
                '1776682800\t9000000\t$named\n1776686400\t9000000\t$unnamed',
          );
        }
        if (command.contains('session_index.jsonl')) {
          return _buildExecSession(
            stdout: jsonEncode({'id': namedId, 'thread_name': 'Named thread'}),
          );
        }
        if (isSnapshot(command) && command.contains('AWK_BIN')) {
          await promptSearch.future;
          return _buildExecSession(
            stdout: _remoteSnapshotLine(
              unnamed,
              '${header(unnamedId)}\n'
              '{"type":"event_msg","payload":{"type":"user_message",'
              '"message":"Found prompt"}}\n',
            ),
          );
        }
        if (isSnapshot(command)) {
          return _buildExecSession(
            stdout:
                _remoteSnapshotLine(named, header(namedId)) +
                _remoteSnapshotLine(unnamed, header(unnamedId)),
          );
        }
        return _buildExecSession();
      });
      var now = DateTime(2026, 11, 29, 9);
      final discovery = AgentSessionDiscoveryService(now: () => now);
      final session = _buildDiscoverySession(client);
      final results = <DiscoveredSessionsResult>[];
      final done = discovery
          .discoverSessionsStream(session, toolName: 'Codex')
          .forEach(results.add);

      await pumpEventQueue();
      // Both rows are listed and scoped from 4 KiB headers alone.
      expect(results, hasLength(1));
      expect(
        results.single.sessions.map((info) => info.summary),
        unorderedEquals(['Named thread', 'repo']),
      );
      final headers = commands.where(isSnapshot).first;
      expect(headers, contains(r'$HEAD_BIN -c 4096 "$path"'));

      promptSearch.complete();
      await done;
      expect(
        results.last.sessions.map((info) => info.summary),
        unorderedEquals(['Named thread', 'Found prompt']),
      );
      final search = commands.where(isSnapshot).last;
      expect(search, contains(unnamed));
      expect(search, isNot(contains(named)));
      expect(search, contains(r'$HEAD_BIN -c 1048576 "$path"'));

      // Unchanged rollouts are not read again.
      now = now.add(const Duration(minutes: 10));
      final snapshotCount = commands.where(isSnapshot).length;
      final reopened = await discovery
          .discoverSessionsStream(session, toolName: 'Codex')
          .last;
      expect(
        reopened.sessions.map((info) => info.summary),
        unorderedEquals(['Named thread', 'Found prompt']),
      );
      expect(commands.where(isSnapshot), hasLength(snapshotCount));
    });

    test('a longer list shows the shorter one it replaces at once', () async {
      final client = MockSshClient();
      Completer<void>? listing;
      _stubDiscoveryExec(client, (command) async {
        if (command.contains('session list --format json')) {
          await listing?.future;
          return _buildExecSession(
            stdout: jsonEncode([
              {
                'id': 'session-1',
                'title': 'Listed session',
                'directory': '/project',
                'updated': '2026-04-21T20:00:00.000Z',
              },
            ]),
          );
        }
        return _buildExecSession();
      });
      var now = DateTime(2026, 11, 29, 9);
      final discovery = AgentSessionDiscoveryService(now: () => now);
      final session = _buildDiscoverySession(client);
      await discovery
          .discoverSessionsStream(session, toolName: 'OpenCode')
          .last;

      // "Load more" a few minutes later asks for a longer list.
      now = now.add(const Duration(minutes: 5));
      listing = Completer<void>();
      final results = <DiscoveredSessionsResult>[];
      final done = discovery
          .discoverSessionsStream(session, toolName: 'OpenCode', maxPerTool: 24)
          .forEach(results.add);
      await pumpEventQueue();
      expect(results, hasLength(1));
      expect(results.single.sessions.single.sessionId, 'session-1');

      listing.complete();
      await done;
      expect(results.length, greaterThan(1));
    });

    // Real timers: a stream that ends by timeout completes through the root
    // zone, which a widget test's fake clock never runs.
    test('a listing that stalls keeps its rows and says more may exist', () async {
      final client = MockSshClient();
      _stubDiscoveryExec(client, (command) async {
        if (command.contains('.claude/history.jsonl')) {
          return _buildStalledExecSession(
            stdout:
                '${jsonEncode({'sessionId': 'session-1', 'project': '/repo', 'display': 'Listed before the stall', 'timestamp': 1780000000000})}\n',
          );
        }
        return _buildExecSession();
      });

      final result =
          await AgentSessionDiscoveryService(
                execOutputTimeout: const Duration(milliseconds: 50),
              )
              .discoverSessionsStream(
                _buildDiscoverySession(client),
                toolName: 'Claude Code',
              )
              .last;

      expect(result.sessions.single.summary, 'Listed before the stall');
      expect(result.incompleteTools, {'Claude Code'});
      expect(result.isIncomplete, isTrue);
      expect(result.failedTools, isEmpty);
    });

    test('a listing that stalls before any row is a failure, not an empty '
        'history', () async {
      final client = MockSshClient();
      _stubDiscoveryExec(client, (command) async {
        if (command.contains('.claude/history.jsonl')) {
          return _buildStalledExecSession();
        }
        return _buildExecSession();
      });

      final result =
          await AgentSessionDiscoveryService(
                execOutputTimeout: const Duration(milliseconds: 50),
              )
              .discoverSessionsStream(
                _buildDiscoverySession(client),
                toolName: 'Claude Code',
              )
              .last;

      expect(result.sessions, isEmpty);
      expect(result.failedTools, {'Claude Code'});
      expect(result.incompleteTools, isEmpty);
      expect(result.isIncomplete, isFalse);
    });
  });

  group('recent session discovery regressions', () {
    test('parseAntigravitySummaryRows parses titles, previews, URIs, and UTC '
        'timestamps', () {
      final output = [
        [
          'conv-1',
          'Fix Git Worktree PR',
          'Preview text',
          '["file:///Users/demo/Code/Other","file:///Users/demo/Code/MonkeySSH"]',
          '2026-11-30 03:43:13.447675+00:00',
        ].join('\x1f'),
        [
          'conv-2',
          '',
          'Investigate flaky CI',
          '["file:///Users/demo/Code/My%20Project"]',
          '2026-11-29 12:00:00+00:00',
        ].join('\x1f'),
        [
          'conv-3',
          '',
          '<USER_REQUEST>',
          '["file:///Users/demo/Code/MonkeySSH"]',
          '2026-11-29 11:00:00+00:00',
        ].join('\x1f'),
        [
          'conv-4',
          '',
          '/model',
          '["file:///Users/demo/Code/MonkeySSH"]',
          '2026-11-29 10:00:00+00:00',
        ].join('\x1f'),
        'not-a-valid-row',
      ].join('\n');

      final sessions = parseAntigravitySummaryRows(
        output,
        activeWorkingDirectory: '/Users/demo/Code/MonkeySSH',
      );
      expect(sessions, hasLength(4));
      expect(sessions[0].sessionId, 'conv-1');
      expect(sessions[0].summary, 'Fix Git Worktree PR');
      expect(sessions[0].workingDirectory, '/Users/demo/Code/MonkeySSH');
      expect(
        sessions[0].lastActive,
        DateTime.parse('2026-11-30 03:43:13.447675+00:00'),
      );

      expect(sessions[1].sessionId, 'conv-2');
      expect(sessions[1].summary, 'Investigate flaky CI');
      expect(sessions[1].workingDirectory, '/Users/demo/Code/My Project');

      expect(sessions[2].sessionId, 'conv-3');
      expect(sessions[2].summary, isNull);

      expect(sessions[3].sessionId, 'conv-4');
      expect(sessions[3].summary, isNull);
    });

    test('Antigravity reads conversation_summaries.db and scopes by '
        'workspace_uris', () async {
      final client = MockSshClient();
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('conversation_summaries.db')) {
          return _buildExecSession(
            stdout: [
              [
                'root-1',
                'Fix Git Worktree PR',
                '',
                '["file:///Users/demo/Code/MonkeySSH"]',
                '2026-11-30 03:43:13.447675+00:00',
              ].join('\x1f'),
              [
                'root-2',
                '',
                'Untitled in same dir',
                '["file:///Users/demo/Code/MonkeySSH"]',
                '2026-11-30 02:43:32.024767+00:00',
              ].join('\x1f'),
            ].join('\n'),
          );
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/demo/Code/MonkeySSH',
            toolName: 'Antigravity',
          )
          .last;

      expect(result.sessions.map((s) => s.sessionId), ['root-1', 'root-2']);
      expect(result.sessions.first.summary, 'Fix Git Worktree PR');
      expect(result.sessions.last.summary, 'Untitled in same dir');
      final dbCommand = commands.singleWhere(
        (c) => c.contains('conversation_summaries.db'),
      );
      expect(dbCommand, contains('nesting_depth = 0'));
      expect(dbCommand, contains('parent_conversation_id'));
      expect(dbCommand, contains('file:///Users/demo/Code/MonkeySSH'));
      expect(
        commands.where((c) => c.contains('antigravity-cli/conversations')),
        isEmpty,
      );
    });

    for (final windows in [false, true]) {
      test('Antigravity falls back to conversations/*.db and resolves '
          'annotations on ${windows ? 'Windows' : 'POSIX'}', () async {
        final client = MockSshClient();
        if (windows) {
          when(() => client.remoteVersion)
              .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        }
        final home = windows ? 'C:/Users/demo' : '/Users/demo';
        final dbPath = '$home/.gemini/antigravity-cli/conversations/db-conv.db';
        final annotationPath =
            '$home/.gemini/antigravity-cli/annotations/db-conv.pbtxt';
        final commands = <String>[];
        _stubDecodedDiscoveryExec(client, (command) async {
          commands.add(command);
          if (command.contains('conversation_summaries.db')) {
            return _buildExecSession();
          }
          if (command.contains(annotationPath)) {
            return _buildExecSession(
              stdout: _remoteSnapshotLine(
                annotationPath,
                'title: "SQLite conversation title"\n',
              ),
            );
          }
          if (command.contains('antigravity-cli') &&
              !command.contains('history.jsonl')) {
            return _buildExecSession(
              stdout: _listedFileLine(dbPath, mtime: 1796000000),
            );
          }
          return _buildExecSession();
        });

        final result = await AgentSessionDiscoveryService()
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              toolName: 'Antigravity',
            )
            .last;

        expect(result.sessions, hasLength(1));
        expect(result.sessions.single.sessionId, 'db-conv');
        expect(result.sessions.single.summary, 'SQLite conversation title');
        expect(commands.any((c) => c.contains('*.db')), isTrue);
      });
    }

    test('parseClaudeSessionMetadata extracts cwd, sidechain flag, and '
        'list-typed user text blocks while skipping tool_result', () {
      final metadata = parseClaudeSessionMetadata(
        '{"type":"user","isSidechain":false,"cwd":"/Users/demo/repo",'
        '"message":{"role":"user","content":[{"type":"tool_result","content":"ok"}]}}\n'
        '{"type":"user","isSidechain":false,"cwd":"/Users/demo/repo",'
        '"message":{"role":"user","content":[{"type":"text","text":"Fix native chat"}]}}\n',
      );
      expect(metadata.workingDirectory, '/Users/demo/repo');
      expect(metadata.isSidechain, isFalse);
      expect(metadata.userSummary, 'Fix native chat');

      final sidechain = parseClaudeSessionMetadata(
        '{"type":"user","isSidechain":true,"cwd":"/Users/demo/repo",'
        '"message":{"role":"user","content":"Subagent task"}}\n',
      );
      expect(sidechain.isSidechain, isTrue);
    });

    test(
      'claudeEncodedProjectDirectoryName encodes paths like Claude Code',
      () {
        expect(
          claudeEncodedProjectDirectoryName('/Users/depoll/Code/MonkeySSH'),
          '-Users-depoll-Code-MonkeySSH',
        );
        expect(
          claudeEncodedProjectDirectoryName(
            '/Users/depoll/Code/MonkeySSH.worktrees/fix-bug/',
          ),
          '-Users-depoll-Code-MonkeySSH-worktrees-fix-bug',
        );
        expect(claudeEncodedProjectDirectoryName(null), isNull);
      },
    );

    test('Claude discovery includes recent project JSONLs missing from '
        'history.jsonl and skips sidechains', () async {
      final client = MockSshClient();
      const bucket = '-Users-demo-Code-MonkeySSH';
      const sdkId = 'b426921a-3fd1-42a3-ae15-b2bb9ed380c8';
      const sidechainId = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
      const sdkPath = '/Users/demo/.claude/projects/$bucket/$sdkId.jsonl';
      const sidechainPath =
          '/Users/demo/.claude/projects/$bucket/$sidechainId.jsonl';

      _stubDiscoveryExec(client, (command) async {
        if (command.contains('.claude/history.jsonl')) {
          return _buildExecSession();
        }
        if (command.contains('SEP=')) {
          return _buildExecSession(
            stdout:
                _remoteSnapshotLine(
                  sdkPath,
                  '{"type":"user","isSidechain":false,"cwd":"/Users/demo/Code/MonkeySSH",'
                  '"message":{"role":"user","content":[{"type":"text","text":"Native Claude chat"}]}}\n'
                  '{"type":"last-prompt","lastPrompt":"Native Claude chat"}\n',
                ) +
                _remoteSnapshotLine(
                  sidechainPath,
                  '{"type":"user","isSidechain":true,"cwd":"/Users/demo/Code/MonkeySSH",'
                  '"message":{"role":"user","content":"Sidechain prompt"}}\n',
                ),
          );
        }
        if (command.contains(bucket)) {
          return _buildExecSession(
            stdout:
                '1796010269\t2000\t$sdkPath\n'
                '1796010300\t1000\t$sidechainPath\n',
          );
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/demo/Code/MonkeySSH',
            toolName: 'Claude Code',
          )
          .last;

      expect(result.sessions, hasLength(1));
      expect(result.sessions.single.sessionId, sdkId);
      expect(result.sessions.single.summary, 'Native Claude chat');
      expect(
        result.sessions.single.workingDirectory,
        '/Users/demo/Code/MonkeySSH',
      );
    });

    test('parseCodexRolloutMetadata detects subagent rollouts', () {
      final guardian = parseCodexRolloutMetadata(
        '{"timestamp":"2026-11-30T03:24:39Z","type":"session_meta",'
        '"payload":{"id":"g-1","cwd":"/repo","parent_thread_id":"p-1",'
        '"source":{"subagent":{"other":"guardian"}}}}\n',
      );
      expect(guardian.isSubagent, isTrue);

      final review = parseCodexRolloutMetadata(
        '{"timestamp":"2026-11-30T03:24:39Z","type":"session_meta",'
        '"payload":{"id":"r-1","cwd":"/repo","source":{"subagent":"review"}}}\n',
      );
      expect(review.isSubagent, isTrue);

      final normal = parseCodexRolloutMetadata(
        '{"timestamp":"2026-11-30T03:24:39Z","type":"session_meta",'
        '"payload":{"id":"u-1","cwd":"/repo","source":"vscode"}}\n',
      );
      expect(normal.isSubagent, isFalse);
    });

    test('Codex discovery skips internal subagent rollouts even when indexed', () async {
      final client = MockSshClient();
      const root = '/Users/demo/.codex/sessions/2026/11/29';
      const guardianId = '01a22a7b-b08b-7de3-bca4-604327b4009b';
      const userId = '01a22a30-e4e0-7dd0-9172-871fbdc21eb5';
      const guardianPath =
          '$root/rollout-2026-11-29T19-24-39-$guardianId.jsonl';
      const userPath = '$root/rollout-2026-11-29T18-02-57-$userId.jsonl';

      _stubDiscoveryExec(client, (command) async {
        if (command.contains(r'find "$CODEX_ROOT/sessions"')) {
          return _buildExecSession(
            stdout:
                '1796009432\t4000\t$guardianPath\n'
                '1796009000\t4000\t$userPath\n',
          );
        }
        if (command.contains('session_index.jsonl')) {
          return _buildExecSession(
            stdout:
                '{"id":"$guardianId","thread_name":"Guardian review","updated_at":"2026-11-30T03:24:39Z"}\n'
                '{"id":"$userId","thread_name":"Real user session","updated_at":"2026-11-30T02:21:09Z"}\n',
          );
        }
        if (command.contains('SEP=')) {
          return _buildExecSession(
            stdout:
                _remoteSnapshotLine(
                  guardianPath,
                  '{"timestamp":"2026-11-30T03:24:39Z","type":"session_meta",'
                  '"payload":{"id":"$guardianId","cwd":"/repo",'
                  '"parent_thread_id":"$userId",'
                  '"source":{"subagent":{"other":"guardian"}}}}\n',
                ) +
                _remoteSnapshotLine(
                  userPath,
                  '{"timestamp":"2026-11-30T02:21:09Z","type":"session_meta",'
                  '"payload":{"id":"$userId","cwd":"/repo","source":"vscode"}}\n',
                ),
          );
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/repo',
            toolName: 'Codex',
          )
          .last;

      expect(result.sessions.map((s) => s.sessionId), [userId]);
      expect(result.sessions.single.summary, 'Real user session');
    });

    test('preview mode does not hide titled OpenCode, Grok, or Hermes sessions '
        'behind an untitled newest row', () async {
      final client = MockSshClient();
      const grokUntitled =
          '/Users/demo/.grok/sessions/%2Frepo/grok-untitled/summary.json';
      const grokTitled =
          '/Users/demo/.grok/sessions/%2Frepo/grok-titled/summary.json';

      _stubDiscoveryExec(client, (command) async {
        if (command.contains('__flutty_agent_discovery_env__')) {
          return _buildExecSession(
            stdout: _capturedEnvironment({'PATH': '/usr/bin:/bin'}),
          );
        }
        if (command.contains('opencode.db')) {
          return _buildExecSession(
            stdout:
                'oc-empty\x1f\x1f/repo\x1f1796009999000\n'
                'oc-real\x1fMigration to v2\x1f/repo\x1f1796009000000\n',
          );
        }
        if (command.contains('state.db')) {
          return _buildExecSession(
            stdout:
                'hermes-empty\x1f\x1f/repo\x1f1796009999\n'
                'hermes-real\x1fDebug build failure\x1f/repo\x1f1796009000\n',
          );
        }
        if (command.contains('summary.json') && command.contains('find ')) {
          return _buildExecSession(
            stdout:
                '1796009999\t$grokUntitled\n'
                '1796009000\t$grokTitled\n',
          );
        }
        if (command.contains('SEP=') && command.contains('summary.json')) {
          return _buildExecSession(
            stdout:
                _remoteSnapshotLine(
                  grokUntitled,
                  jsonEncode({
                    'info': {'id': 'grok-untitled', 'cwd': '/repo'},
                    'session_summary': '',
                    'last_active_at': '2026-11-30T03:00:00Z',
                  }),
                ) +
                _remoteSnapshotLine(
                  grokTitled,
                  jsonEncode({
                    'info': {'id': 'grok-titled', 'cwd': '/repo'},
                    'generated_title': 'Real Grok session',
                    'last_active_at': '2026-11-30T02:00:00Z',
                  }),
                ),
          );
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/repo',
            maxPerTool: 6,
          )
          .last;

      final byTool = {for (final info in result.sessions) info.toolName: info};
      expect(byTool['OpenCode']?.sessionId, 'oc-real');
      expect(byTool['OpenCode']?.summary, 'Migration to v2');
      expect(byTool['Grok Build']?.sessionId, 'grok-titled');
      expect(byTool['Grok Build']?.summary, 'Real Grok session');
      expect(byTool['Hermes']?.sessionId, 'hermes-real');
      expect(byTool['Hermes']?.summary, 'Debug build failure');
    });

    test('remoteProfileSourcingPrefix survives missing dotfiles and zsh '
        'syntax in POSIX /bin/sh', () async {
      final home = await Directory.systemTemp.createTemp('profile-prefix-');
      addTearDown(() => home.delete(recursive: true));
      await File('${home.path}/.zshrc').writeAsString('if then fi\n');

      for (final shell in ['/bin/sh', '/bin/bash', '/bin/zsh']) {
        if (!File(shell).existsSync()) continue;
        final result = await Process.run(
          shell,
          ['-c', '${remoteProfileSourcingPrefix}printf OK'],
          environment: {
            'HOME': home.path,
            'PATH': '/usr/bin:/bin',
            'SHELL': '/bin/zsh',
          },
          includeParentEnvironment: false,
        );
        expect(result.exitCode, 0, reason: '$shell: ${result.stderr}');
        expect(result.stdout, 'OK', reason: shell);
      }
    }, skip: Platform.isWindows);

    test('Claude remote snapshot extracts text blocks after an inline image '
        'while excluding tool_result and pure image records', () async {
      final home = await Directory.systemTemp.createTemp('claude-img-text-');
      addTearDown(() => home.delete(recursive: true));
      const sessionId = '11111111-2222-4333-8444-555555555555';
      final bucketDir = Directory(
        '${home.path}/.claude/projects/-Users-demo-repo',
      )..createSync(recursive: true);
      final transcript = File('${bucketDir.path}/$sessionId.jsonl');
      final imageBlob = 'A' * 4096;
      final promptImageBlob = 'B' * 4096;
      transcript.writeAsStringSync(
        '${jsonEncode({'type': 'session-owner', 'sessionId': sessionId})}\n'
        '${jsonEncode({
          'type': 'user',
          'isSidechain': false,
          'cwd': '/Users/demo/repo',
          'message': {
            'role': 'user',
            'content': [
              {'type': 'tool_result', 'content': 'huge tool output'},
            ],
          },
        })}\n'
        '${jsonEncode({
          'type': 'user',
          'isSidechain': false,
          'cwd': '/Users/demo/repo',
          'message': {
            'role': 'user',
            'content': [
              {
                'type': 'image',
                'source': {'type': 'base64', 'media_type': 'image/png', 'data': imageBlob},
              },
            ],
          },
        })}\n'
        '${jsonEncode({
          'type': 'user',
          'isSidechain': false,
          'cwd': '/Users/demo/repo',
          'message': {
            'role': 'user',
            'content': [
              {
                'type': 'image',
                'source': {'type': 'base64', 'media_type': 'image/png', 'data': promptImageBlob},
              },
              {'type': 'text', 'text': 'Fix the misaligned icon'},
            ],
          },
        })}\n',
      );

      final client = MockSshClient();
      final snapshotOutputs = <String>[];
      _stubDiscoveryExec(client, (command) async {
        final result = await Process.run(
          '/bin/sh',
          ['-c', command],
          environment: {
            'HOME': home.path,
            'PATH': '/usr/bin:/bin',
            ...hostScriptShell,
          },
          includeParentEnvironment: false,
        );
        final stdout = result.stdout as String;
        if (command.contains('SEP=')) snapshotOutputs.add(stdout);
        return _buildExecSession(stdout: stdout);
      });

      final discovered = await _realProcessDiscovery()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/demo/repo',
            toolName: 'Claude Code',
          )
          .last;

      expect(discovered.sessions, hasLength(1));
      expect(discovered.sessions.single.sessionId, sessionId);
      expect(discovered.sessions.single.summary, 'Fix the misaligned icon');
      expect(snapshotOutputs, hasLength(1));
      final snapshotLine = snapshotOutputs.single
          .trim()
          .split('\n')
          .first
          .split('\x1f');
      final decodedHead = utf8.decode(base64Decode(snapshotLine[1]));
      expect(decodedHead, contains('Fix the misaligned icon'));
      expect(decodedHead, isNot(contains('huge tool output')));
      expect(decodedHead, isNot(contains(imageBlob)));
      expect(decodedHead, isNot(contains(promptImageBlob)));
    }, skip: Platform.isWindows);

    test('Claude overlapping bucket scan finds descendant subdir SDK sessions '
        'and rejects sibling prefix directories by verified cwd', () async {
      final home = await Directory.systemTemp.createTemp('claude-buckets-');
      addTearDown(() => home.delete(recursive: true));
      const rootId = '11111111-1111-4111-8111-111111111111';
      const subdirId = '22222222-2222-4222-8222-222222222222';
      const siblingId = '33333333-3333-4333-8333-333333333333';

      File writeTranscript(
        String bucket,
        String id,
        String cwd,
        String prompt,
        DateTime modified,
      ) {
        final dir = Directory('${home.path}/.claude/projects/$bucket')
          ..createSync(recursive: true);
        final file = File('${dir.path}/$id.jsonl')
          ..writeAsStringSync(
            '${jsonEncode({
              'type': 'user',
              'isSidechain': false,
              'cwd': cwd,
              'message': {
                'role': 'user',
                'content': [
                  {'type': 'text', 'text': prompt},
                ],
              },
            })}\n',
          )
          ..setLastModifiedSync(modified);
        return file;
      }

      writeTranscript(
        '-Users-demo-Code-MonkeySSH',
        rootId,
        '/Users/demo/Code/MonkeySSH',
        'Root session',
        DateTime.utc(2026, 11, 29, 10),
      );
      writeTranscript(
        '-Users-demo-Code-MonkeySSH-remote-monkeymux',
        subdirId,
        '/Users/demo/Code/MonkeySSH/remote/monkeymux',
        'Subdir session',
        DateTime.utc(2026, 11, 29, 11),
      );
      writeTranscript(
        '-Users-demo-Code-MonkeySSH-other',
        siblingId,
        '/Users/demo/Code/MonkeySSH-other',
        'Unrelated sibling session',
        DateTime.utc(2026, 11, 29, 12),
      );

      final client = MockSshClient();
      _stubDiscoveryExec(client, (command) async {
        final result = await Process.run(
          '/bin/sh',
          ['-c', command],
          environment: {
            'HOME': home.path,
            'PATH': '/usr/bin:/bin',
            ...hostScriptShell,
          },
          includeParentEnvironment: false,
        );
        return _buildExecSession(stdout: result.stdout as String);
      });

      final discovered = await _realProcessDiscovery()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/demo/Code/MonkeySSH',
            toolName: 'Claude Code',
            maxPerTool: 2,
          )
          .last;

      expect(discovered.sessions.map((s) => s.sessionId), [subdirId, rootId]);
      expect(discovered.sessions.map((s) => s.summary), [
        'Subdir session',
        'Root session',
      ]);
    }, skip: Platform.isWindows);

    test('Codex preview mode searches unnamed rollouts past an empty newest '
        'rollout before applying the display cap', () async {
      final client = MockSshClient();
      const root = '/Users/demo/.codex/sessions/2026/11/29';
      const emptyId = '01a22a99-0000-7000-8000-000000000001';
      const promptedId = '01a22a99-0000-7000-8000-000000000002';
      const emptyPath = '$root/rollout-2026-11-29T19-00-00-$emptyId.jsonl';
      const promptedPath =
          '$root/rollout-2026-11-29T18-00-00-$promptedId.jsonl';
      String header(String id) =>
          '{"timestamp":"2026-11-29T18:00:00Z","type":"session_meta",'
          '"payload":{"id":"$id","cwd":"/repo","source":"vscode"}}';

      _stubDiscoveryExec(client, (command) async {
        if (command.contains(r'find "$CODEX_ROOT/sessions"')) {
          return _buildExecSession(
            stdout:
                '1796010000\t1000\t$emptyPath\n'
                '1796009000\t1000\t$promptedPath\n',
          );
        }
        if (command.contains('SEP=') && command.contains('AWK_BIN')) {
          return _buildExecSession(
            stdout:
                _remoteSnapshotLine(emptyPath, '${header(emptyId)}\n') +
                _remoteSnapshotLine(
                  promptedPath,
                  '${header(promptedId)}\n'
                  '{"type":"event_msg","payload":{"type":"user_message",'
                  '"message":"Fix preview discovery"}}\n',
                ),
          );
        }
        if (command.contains('SEP=')) {
          return _buildExecSession(
            stdout:
                _remoteSnapshotLine(emptyPath, header(emptyId)) +
                _remoteSnapshotLine(promptedPath, header(promptedId)),
          );
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/repo',
            maxPerTool: 6,
          )
          .last;

      final codex = result.sessions
          .where((info) => info.toolName == 'Codex')
          .toList(growable: false);
      expect(codex, hasLength(1));
      expect(codex.single.sessionId, promptedId);
      expect(codex.single.summary, 'Fix preview discovery');
    });

    test('Codex POSIX discovery honors CODEX_HOME for both rollouts and session_index.jsonl', () async {
      final home = await Directory.systemTemp.createTemp('codex-home-posix-');
      addTearDown(() => home.delete(recursive: true));
      final defaultRoot = Directory('${home.path}/.codex');
      final customRoot = Directory('${home.path}/custom codex profile');
      const defaultId = '11111111-1111-4111-8111-111111111111';
      const customId = '22222222-2222-4222-8222-222222222222';

      Future<void> seedCodexRoot(
        Directory root,
        String sessionId,
        String title,
        String updatedAt,
      ) async {
        final sessionsDir = await Directory('${root.path}/sessions/2026/12/05')
            .create(recursive: true);
        await File(
          '${sessionsDir.path}/rollout-2026-12-05T10-00-00-$sessionId.jsonl',
        ).writeAsString(
          '${jsonEncode({
            'timestamp': updatedAt,
            'type': 'session_meta',
            'payload': {'id': sessionId, 'cwd': '/repo'},
          })}\n',
        );
        await File('${root.path}/session_index.jsonl').writeAsString(
          '${jsonEncode({'id': sessionId, 'thread_name': title, 'updated_at': updatedAt})}\n',
        );
      }

      await seedCodexRoot(
        defaultRoot,
        defaultId,
        'Default Codex thread',
        '2026-12-05T12:00:00Z',
      );
      await seedCodexRoot(
        customRoot,
        customId,
        'Custom CODEX_HOME thread',
        '2026-12-05T11:00:00Z',
      );

      Future<DiscoveredSessionsResult> discoverWithEnv(
        Map<String, String> capturedEnv,
      ) async {
        final client = MockSshClient();
        _stubDiscoveryExec(client, (command) async {
          if (command.contains('__flutty_agent_discovery_env__:done')) {
            return _buildExecSession(
              stdout: _capturedEnvironment({
                'PATH': '/usr/bin:/bin',
                ...capturedEnv,
              }),
            );
          }
          final result = await Process.run(
            '/bin/sh',
            ['-c', command],
            environment: {
              'HOME': home.path,
              'PATH': '/usr/bin:/bin',
              ...hostScriptShell,
            },
            includeParentEnvironment: false,
          );
          return _buildExecSession(stdout: result.stdout as String);
        });
        return _realProcessDiscovery()
            .discoverSessionsStream(
              _buildDiscoverySession(client),
              workingDirectory: '/repo',
              toolName: 'Codex',
            )
            .last;
      }

      final defaultResult = await discoverWithEnv(const {});
      expect(defaultResult.sessions.map((s) => s.sessionId), [defaultId]);
      expect(defaultResult.sessions.single.summary, 'Default Codex thread');

      final customResult = await discoverWithEnv({
        'CODEX_HOME': customRoot.path,
      });
      expect(customResult.sessions.map((s) => s.sessionId), [customId]);
      expect(customResult.sessions.single.summary, 'Custom CODEX_HOME thread');
    }, skip: Platform.isWindows);

    test('Codex Windows discovery honors CODEX_HOME for both rollouts and session_index.jsonl', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      const customId = '33333333-3333-4333-8333-333333333333';
      const customRollout =
          'D:/codex-custom/sessions/2026/12/05/'
          'rollout-2026-12-05T10-00-00-$customId.jsonl';
      final decodedScripts = <String>[];
      _stubDiscoveryExec(client, (command) async {
        final script = decodeEncodedPowerShell(command);
        decodedScripts.add(script);
        if (script.contains('rollout-*.jsonl')) {
          return _buildExecSession(stdout: '1796464800\t$customRollout\n');
        }
        if (script.contains('session_index.jsonl')) {
          return _buildExecSession(
            stdout:
                '${jsonEncode({'id': customId, 'thread_name': 'Windows CODEX_HOME thread', 'updated_at': '2026-12-05T10:00:00Z'})}\n',
          );
        }
        if (script.contains(customRollout)) {
          return _buildExecSession(
            stdout: _remoteSnapshotLine(
              customRollout,
              '${jsonEncode({
                'timestamp': '2026-12-05T10:00:00Z',
                'type': 'session_meta',
                'payload': {'id': customId, 'cwd': r'C:\repo'},
              })}\n',
            ),
          );
        }
        return _buildExecSession();
      });

      final session = _buildDiscoverySession(client);
      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            session,
            workingDirectory: r'C:\repo',
            toolName: 'Codex',
          )
          .last;

      expect(result.sessions.map((s) => s.sessionId), [customId]);
      expect(result.sessions.single.summary, 'Windows CODEX_HOME thread');
      final rolloutScript = decodedScripts.firstWhere(
        (s) => s.contains('rollout-*.jsonl'),
      );
      expect(rolloutScript, contains(r'$__flOverrideBase=$env:CODEX_HOME;'));
      expect(rolloutScript, contains(r"$__flRelRoots=@('sessions');"));
      final indexScript = decodedScripts.firstWhere(
        (s) => s.contains('session_index.jsonl'),
      );
      expect(indexScript, contains(r'$__flOverrideBase=$env:CODEX_HOME;'));
      expect(
        indexScript,
        contains(
          r"$__flPath=Join-Path ([string]$__flOverrideBase).Trim() 'session_index.jsonl'",
        ),
      );
    });

    test('Antigravity does not fall back to filesystem .db files when '
        'conversation_summaries.db succeeds with zero root rows', () async {
      final client = MockSshClient();
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        if (command.contains('conversation_summaries.db')) {
          return _buildExecSession(
            stdout: '__flutty_antigravity_summaries_ok__\n',
          );
        }
        if (command.contains('antigravity-cli/conversations')) {
          return _buildExecSession(
            stdout: _listedFileLine(
              '/Users/demo/.gemini/antigravity-cli/conversations/subagent.db',
              mtime: 1796000000,
            ),
          );
        }
        return _buildExecSession();
      });

      final result = await AgentSessionDiscoveryService()
          .discoverSessionsStream(
            _buildDiscoverySession(client),
            workingDirectory: '/Users/demo/Code/MonkeySSH',
            toolName: 'Antigravity',
          )
          .last;

      expect(result.sessions, isEmpty);
      expect(result.failedTools, isEmpty);
      expect(
        commands.where((c) => c.contains('antigravity-cli/conversations')),
        isEmpty,
      );
    });

    test('buildAcpSessionListCommand sanitizes hyphenated command names to valid POSIX shell identifiers', () async {
      final discovery = AgentSessionDiscoveryService();
      final cursorCommand = discovery.buildAcpSessionListCommand(
        AgentLaunchTool.cursorAgent,
        '/tmp/project',
        changeToWorkingDirectory: true,
      );
      expect(cursorCommand, contains('__fl_cursor_agent=cursor-agent;'));
      expect(cursorCommand, contains(r'"$__fl_cursor_agent" acp'));
      expect(cursorCommand, isNot(contains('__fl_cursor-agent')));

      for (final tool in AgentLaunchTool.values) {
        final command = discovery.buildAcpSessionListCommand(
          tool,
          '/tmp/project',
          changeToWorkingDirectory: true,
        );
        expect(command, isNot(contains('__fl_${tool.commandName}-')));
        if (!Platform.isWindows) {
          final syntax = await Process.run('/bin/sh', ['-n', '-c', command]);
          expect(
            syntax.exitCode,
            0,
            reason:
                'Invalid POSIX sh syntax for ${tool.name}: $command\n${syntax.stderr}',
          );
        }
      }
    });

    test('discoverSessionsStream with tools probes only the requested adapters and caches order-invariantly', () async {
      final client = MockSshClient();
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);

      final first = await discovery
          .discoverSessionsStream(
            session,
            tools: const [AgentLaunchTool.codex, AgentLaunchTool.claudeCode],
          )
          .last;

      expect(first.attemptedTools, const {'Claude Code', 'Codex'});
      expect(commands.any((c) => c.contains('.claude')), isTrue);
      expect(commands.any((c) => c.contains('.codex')), isTrue);
      expect(commands.any((c) => c.contains('.copilot')), isFalse);
      expect(commands.any((c) => c.contains('.hermes')), isFalse);
      expect(commands.any((c) => c.contains('.pi')), isFalse);
      expect(commands.any((c) => c.contains('.cursor')), isFalse);

      final countAfterFirst = commands.length;
      final second = await discovery
          .discoverSessionsStream(
            session,
            tools: const [AgentLaunchTool.claudeCode, AgentLaunchTool.codex],
          )
          .last;
      expect(second.attemptedTools, const {'Claude Code', 'Codex'});
      expect(commands.length, countAfterFirst);

      // A different tool subset does not reuse the previous subset's cache.
      final third = await discovery
          .discoverSessionsStream(
            session,
            tools: const [AgentLaunchTool.hermes],
          )
          .last;
      expect(third.attemptedTools, const {'Hermes'});
      expect(commands.length, greaterThan(countAfterFirst));
      expect(commands.any((c) => c.contains('.hermes')), isTrue);
    });

    test('discoverSessionsStream with empty or non-discoverable tools skips remote execs', () async {
      final client = MockSshClient();
      final commands = <String>[];
      _stubDiscoveryExec(client, (command) async {
        commands.add(command);
        return _buildExecSession();
      });

      final discovery = AgentSessionDiscoveryService();
      final session = _buildDiscoverySession(client);

      final emptyResult = await discovery
          .discoverSessionsStream(session, tools: const <AgentLaunchTool>[])
          .last;
      expect(emptyResult.sessions, isEmpty);
      expect(emptyResult.attemptedTools, isEmpty);

      final openClawOnly = await discovery
          .discoverSessionsStream(
            session,
            tools: const [AgentLaunchTool.openclaw],
          )
          .last;
      expect(openClawOnly.sessions, isEmpty);
      expect(openClawOnly.attemptedTools, isEmpty);
      expect(commands, isEmpty);
    });
  });
}

/// Answers the host's commands with [response]. The channel that a list's POSIX
/// commands share gets no answer, unless the host [sharesShell], so that each
/// command arrives on its own.
void _stubDiscoveryExec(
  SSHClient client,
  FutureOr<SSHSession> Function(String) response, {
  bool sharesShell = false,
}) {
  when(() => client.execute(any())).thenAnswer((call) async {
    final command = call.positionalArguments.single as String;
    return !sharesShell && command.startsWith('exec sh -c ')
        ? _buildExecSession()
        : response(command);
  });
}

void _stubDecodedDiscoveryExec(
  SSHClient client,
  FutureOr<SSHSession> Function(String) response,
) => _stubDiscoveryExec(
  client,
  (command) => response(decodeEncodedPowerShell(command)),
);
