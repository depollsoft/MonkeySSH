// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_runtime_info.dart';
import 'package:monkeyssh/domain/models/agent_usage.dart';
import 'package:monkeyssh/domain/models/agent_usage_rings.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_backend.dart';
import 'package:monkeyssh/domain/services/acp_executable_probe.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/agent_runtime_cache.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/domain/services/agent_usage_posix_command.dart';
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart'
    show acpExecutableProbeCompleteMarker;
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/windows_remote_powershell.dart';

import '../../helpers/host_script_shell.dart';
import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/powershell_test_helpers.dart';

class _MockExecSession extends Mock implements SSHSession {}

class _MockDiscovery extends Mock implements AgentSessionDiscoveryService {}

class _MockMonkeyMuxService extends Mock implements MonkeyMuxService {}

class _MockSettingsService extends Mock implements SettingsService {}

AgentManagementService _unlockedManagementService(
  AgentSessionDiscoveryService discovery, {
  MonkeyMuxService? monkeyMux,
  AgentProbeTimeouts timeouts = const AgentProbeTimeouts(),
}) => AgentManagementService(
  discovery,
  monkeyMux: monkeyMux,
  canManageAgents: () async => true,
  timeouts: timeouts,
);

SSHSession _execOutput(String output, {int exitCode = 0}) {
  final exec = _MockExecSession();
  when(() => exec.channel).thenReturn(MockUnderlyingSshChannel());
  when(() => exec.stdout).thenAnswer(
    (_) => Stream<Uint8List>.value(Uint8List.fromList(utf8.encode(output))),
  );
  when(() => exec.stderr).thenAnswer((_) => const Stream.empty());
  when(() => exec.done).thenAnswer((_) async {});
  when(() => exec.exitCode).thenReturn(exitCode);
  when(exec.close).thenReturn(null);
  return exec;
}

SshSession _remoteSession(
  MockSshClient client, {
  int connectionId = 77,
  int hostId = 3,
  String hostname = 'agent.example.com',
  int port = 22,
  String username = 'dev',
  SshConnectionConfig? jumpHost,
}) => SshSession(
  connectionId: connectionId,
  hostId: hostId,
  client: client,
  config: SshConnectionConfig(
    hostname: hostname,
    port: port,
    username: username,
    jumpHost: jumpHost,
  ),
);

void main() {
  test('batch probe command wraps and escapes the timeout', () {
    final command = buildAgentBatchProbeCommand(const [], windows: false);
    expect(command, contains(r'timeout 5 "$@"'));
    expect(command, contains(r'gtimeout 5 "$@"'));
    // The Perl program's closing quote is escaped by the outer sh -c command.
    expect(command, contains(r'''exec @ARGV'\'' 5 "$@"'''));
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  group('usage review regressions', () {
    final definition = agentCliRuntimeDefinitions.first;
    final runtime = AgentRuntimeInfo(
      definition: definition,
      status: AgentRuntimeStatus.installed,
      executablePath: '/bin/claude',
    );
    String pathReply({required bool installed}) =>
        '__monkeyssh_agent_runtime__=cli:claude\n'
        '${installed ? '__monkeyssh_agent_path__=/bin/claude\n__monkeyssh_agent_version__=1.0.0\n' : ''}'
        '__monkeyssh_agent_runtime_end__\n';
    const metadata =
        '__monkeyssh_agent_runtime__=cli:claude\n'
        '__monkeyssh_agent_source__=npm global\n__monkeyssh_agent_installed__=1.0.0\n'
        '__monkeyssh_agent_latest__=1.0.0\n__monkeyssh_agent_runtime_end__\n';
    const quota =
        '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"Weekly","usedPercent":25}]}';

    test(
      'Claude usage reset commands target only Claude and respect cooldowns',
      () async {
        final client = MockSshClient();
        final session = _remoteSession(client);
        final service = _unlockedManagementService(_MockDiscovery());
        final key = 'e' * 64;
        final commands = <String>[];
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              final command = invocation.positionalArguments.first as String;
              commands.add(command);
              if (command.contains(key)) {
                return _execOutput('__monkeyssh_reset__=cooldown');
              }
              return _execOutput(
                '__monkeyssh_usage__=${jsonEncode({
                  'id': 'claude',
                  'status': 'available',
                  'claudeResets': [
                    {
                      'count': 1,
                      'kind': 'weekly',
                      'clears': ['weekly'],
                      'key': key,
                    },
                  ],
                  'windows': [
                    {'label': 'Weekly', 'usedPercent': 100},
                  ],
                })}',
              );
            });
        await service.readUsage(session, [runtime]);
        expect(
          await service.consumeUsageReset(session, 'pi', key),
          AgentResetOutcome.changed,
        );
        expect(
          await service.consumeUsageReset(session, 'claude', key),
          AgentResetOutcome.cooldown,
        );
        expect(commands, hasLength(2));
        expect(
          commands.last,
          contains(
            base64.encode(utf8.encode(jsonEncode({'claude': '/bin/claude'}))),
          ),
        );
        final refreshed = await service.readUsage(session, [
          runtime,
        ], forceRefresh: true);
        expect(refreshed['cli:claude']!.isRateLimited, isTrue);
        expect(commands, hasLength(2));
      },
    );

    test('a reset requires the originating session, serializes writes and refreshes Codex only', () async {
      final client = MockSshClient();
      final session = _remoteSession(client);
      final service = _unlockedManagementService(_MockDiscovery());
      final codex = AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.firstWhere(
          (d) => d.id == 'cli:codex',
        ),
        status: AgentRuntimeStatus.installed,
        executablePath: '/bin/codex',
      );
      final key = 'd' * 64;
      final calls = <String>[];
      final pending = Completer<SSHSession>();
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        call,
      ) async {
        final command = call.positionalArguments.first as String;
        calls.add(command);
        if (command.contains(key)) return pending.future;
        if (calls.length == 1) {
          return _execOutput(
            '$quota\n__monkeyssh_usage__={"id":"codex","status":"available","resetCredits":2,"resetKey":"$key","windows":[{"label":"Weekly","usedPercent":100}]}',
          );
        }
        return _execOutput(
          '__monkeyssh_usage__={"id":"codex","status":"available","resetCredits":1,"windows":[{"label":"Weekly","usedPercent":0}]}',
        );
      });
      final runtimes = [runtime, codex];
      await service.readUsage(session, runtimes);
      expect(
        await service.consumeUsageReset(_remoteSession(client), 'codex', key),
        AgentResetOutcome.changed,
      );
      final action = service.consumeUsageReset(session, 'codex', key);
      expect(
        await service.consumeUsageReset(session, 'codex', key),
        AgentResetOutcome.changed,
      );
      final refreshed = service.readUsage(session, runtimes);
      pending.complete(_execOutput('__monkeyssh_reset__=reset'));
      expect(await action, AgentResetOutcome.reset);
      final after = await refreshed;
      expect(after['cli:codex']!.resetCredits, 1);
      expect(after['cli:claude']!.windows.single.usedPercent, 25);
      expect(calls, hasLength(3));
      expect(calls.where((command) => command.contains(key)), hasLength(1));
    });

    test(
      'cachedState returns the last probe with its session quotas',
      () async {
        final client = MockSshClient();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((call) async {
              final command = call.positionalArguments.first as String;
              if (command.contains('__monkeyssh_agent_path__')) {
                return _execOutput(pathReply(installed: true));
              }
              if (command.contains('MONKEYSSH_USAGE_PROBE')) {
                return _execOutput(quota);
              }
              return _execOutput(metadata);
            });
        final service = _unlockedManagementService(_MockDiscovery());
        final session = _remoteSession(client);
        expect(service.cachedState(session), isNull);

        final runtimes = await service.refreshAll(session);
        expect(service.cachedState(session)!.runtimes, runtimes);
        expect(service.cachedState(session)!.usage, isEmpty);

        await service.readUsage(session, runtimes);
        final usage = service.cachedState(session)!.usage;
        expect(usage.keys, ['cli:claude']);
        expect(usage['cli:claude']!.windows.single.usedPercent, 25);
        // Quotas stay bound to the SSH session that read them.
        expect(service.cachedState(_remoteSession(client))!.usage, isEmpty);
      },
    );

    for (final action in ['inspect', 'refreshAll', 'install']) {
      test('missing CLI becomes readable immediately after $action', () async {
        var installed = false;
        final client = MockSshClient();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((call) async {
              final command = call.positionalArguments.first as String;
              if (command.contains('__monkeyssh_agent_path__')) {
                return _execOutput(pathReply(installed: installed));
              }
              if (command.contains('MONKEYSSH_USAGE_PROBE')) {
                return _execOutput(quota);
              }
              return _execOutput(metadata);
            });
        final service = _unlockedManagementService(_MockDiscovery());
        final session = _remoteSession(client);
        expect(
          await service.readUsageForTool(session, AgentLaunchTool.claudeCode),
          isNull,
        );
        installed = true;
        if (action == 'inspect') {
          await service.inspect(session, definition);
        } else if (action == 'refreshAll') {
          await service.refreshAll(session);
        } else {
          expect(
            (await service.installOrUpdate(
              session,
              definition,
              update: false,
            )).succeeded,
            isTrue,
          );
        }
        expect(
          (await service.readUsageForTool(
            session,
            AgentLaunchTool.claudeCode,
          ))!.windows.single.usedPercent,
          25,
        );
      });
    }

    test('a late path probe cannot overwrite an explicit recheck', () async {
      final client = MockSshClient();
      final stale = Completer<SSHSession>();
      var probes = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((call) async {
            final command = call.positionalArguments.first as String;
            if (command.contains('__monkeyssh_agent_path__')) {
              probes++;
              if (probes == 1) return stale.future;
              return _execOutput(pathReply(installed: true));
            }
            return _execOutput(
              command.contains('MONKEYSSH_USAGE_PROBE') ? quota : metadata,
            );
          });
      final service = _unlockedManagementService(_MockDiscovery());
      final session = _remoteSession(client);
      final old = service.readUsageForTool(session, AgentLaunchTool.claudeCode);
      await untilCalled(() => client.execute(any(), pty: any(named: 'pty')));
      await service.inspect(session, definition);
      stale.complete(_execOutput(pathReply(installed: false)));
      expect(await old, isNull);
      expect(
        (await service.readUsageForTool(
          session,
          AgentLaunchTool.claudeCode,
        ))!.status,
        AgentUsageStatus.available,
      );
    });

    test(
      'a failed path probe is not cached as a missing installation',
      () async {
        final client = MockSshClient();
        var probes = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((call) async {
              if ((call.positionalArguments.first as String).contains(
                '__monkeyssh_agent_path__',
              )) {
                probes++;
                return probes == 1
                    ? _execOutput('', exitCode: 1)
                    : _execOutput(pathReply(installed: true));
              }
              return _execOutput(quota);
            });
        final service = _unlockedManagementService(_MockDiscovery());
        final session = _remoteSession(client);
        expect(
          await service.readUsageForTool(session, AgentLaunchTool.claudeCode),
          isNull,
        );
        expect(
          (await service.readUsageForTool(
            session,
            AgentLaunchTool.claudeCode,
          ))!.status,
          AgentUsageStatus.available,
        );
        expect(probes, 2);
      },
    );

    test(
      'a queued path lookup is skipped after the ring is cancelled',
      () async {
        final client = MockSshClient();
        final session = _remoteSession(client, connectionId: 882);
        final release = Completer<void>();
        final blockers = [
          for (var i = 0; i < 2; i++)
            runQueuedSshExec(session.connectionId, () => release.future),
        ];
        await pumpEventQueue();
        final service = _unlockedManagementService(_MockDiscovery());
        var visible = true;
        final cancelled = service.readUsageForTool(
          session,
          AgentLaunchTool.claudeCode,
          shouldContinue: () => visible,
        );
        await pumpEventQueue();
        expect(pendingQueuedSshExecCountForTesting(session.connectionId), 1);
        visible = false;
        release.complete();
        await Future.wait(blockers);
        expect(await cancelled, isNull);
        verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
      },
    );

    test(
      'already-dispatched cancelled reads still retain provider cooldowns',
      () async {
        final client = MockSshClient();
        final response = Completer<SSHSession>();
        var quotaReads = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((call) async {
              if ((call.positionalArguments.first as String).contains(
                '__monkeyssh_agent_path__',
              )) {
                return _execOutput(pathReply(installed: true));
              }
              quotaReads++;
              return response.future;
            });
        final service = _unlockedManagementService(_MockDiscovery());
        final session = _remoteSession(client);
        var visible = true;
        final cancelled = service.readUsageForTool(
          session,
          AgentLaunchTool.claudeCode,
          shouldContinue: () => visible,
        );
        await pumpEventQueue();
        expect(quotaReads, 1);
        visible = false;
        response.complete(
          _execOutput(
            '__monkeyssh_usage__={"id":"claude","status":"rateLimited","retryAfterSeconds":900}',
          ),
        );
        expect(await cancelled, isNull);
        final held = await service.readUsageForTool(
          session,
          AgentLaunchTool.claudeCode,
        );
        expect(held!.status, AgentUsageStatus.rateLimited);
        expect(held.retryAt, isNotNull);
        expect(quotaReads, 1);
      },
    );

    test(
      'ring cancelled behind another tool never starts a new quota probe',
      () async {
        final client = MockSshClient();
        final blocked = Completer<SSHSession>();
        var quotaReads = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((call) async {
              if ((call.positionalArguments.first as String).contains(
                '__monkeyssh_agent_path__',
              )) {
                return _execOutput(pathReply(installed: true));
              }
              quotaReads++;
              if (quotaReads == 2) return blocked.future;
              return _execOutput(
                '__monkeyssh_usage__={"id":"claude","status":"signInRequired"}',
              );
            });
        final service = _unlockedManagementService(_MockDiscovery());
        final session = _remoteSession(client);
        await service.readUsageForTool(session, AgentLaunchTool.claudeCode);
        final other = service.readUsage(session, [
          AgentRuntimeInfo(
            definition: agentCliRuntimeDefinitions.firstWhere(
              (d) => d.id == 'cli:codex',
            ),
            status: AgentRuntimeStatus.installed,
            executablePath: '/bin/codex',
          ),
        ]);
        await pumpEventQueue();
        expect(quotaReads, 2);
        var visible = true;
        final cancelled = service.readUsageForTool(
          session,
          AgentLaunchTool.claudeCode,
          shouldContinue: () => visible,
        );
        await pumpEventQueue();
        visible = false;
        blocked.complete(
          _execOutput(
            '__monkeyssh_usage__={"id":"codex","status":"available","windows":[{"label":"Weekly","usedPercent":25}]}',
          ),
        );
        await other;
        expect(await cancelled, isNull);
        expect(quotaReads, 2);
      },
    );

    for (final liveConsumer in [false, true]) {
      test(
        'SSH queue cancellation retains live consumer=$liveConsumer',
        () async {
          final client = MockSshClient();
          var quotaReads = 0;
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((call) async {
                if ((call.positionalArguments.first as String).contains(
                  '__monkeyssh_agent_path__',
                )) {
                  return _execOutput(pathReply(installed: true));
                }
                quotaReads++;
                return _execOutput(
                  quotaReads == 1
                      ? '__monkeyssh_usage__={"id":"claude","status":"signInRequired"}'
                      : quota,
                );
              });
          final service = _unlockedManagementService(_MockDiscovery());
          final session = _remoteSession(
            client,
            connectionId: liveConsumer ? 880 : 881,
          );
          await service.readUsageForTool(session, AgentLaunchTool.claudeCode);
          final release = Completer<void>();
          final blockers = [
            for (var i = 0; i < 2; i++)
              runQueuedSshExec(session.connectionId, () => release.future),
          ];
          await pumpEventQueue();
          var visible = true;
          final cancelled = service.readUsageForTool(
            session,
            AgentLaunchTool.claudeCode,
            shouldContinue: () => visible,
          );
          await pumpEventQueue();
          expect(pendingQueuedSshExecCountForTesting(session.connectionId), 1);
          final surviving = liveConsumer
              ? service.readUsage(session, [runtime])
              : null;
          await pumpEventQueue();
          visible = false;
          release.complete();
          await Future.wait(blockers);
          expect(await cancelled, isNull);
          if (surviving != null) {
            expect(
              (await surviving)['cli:claude']!.status,
              AgentUsageStatus.available,
            );
          }
          expect(quotaReads, liveConsumer ? 2 : 1);
        },
      );
    }
  });

  test('a partial non-throttle failure does not reset the previous backoff attempt', () async {
    var now = DateTime.utc(2026, 9, 12, 12);
    var partialFailure = false;
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
      (_) async => _execOutput(
        '__monkeyssh_usage__={"id":"pi","status":"available","windows":[{"label":"Weekly","usedPercent":25}],'
        '"notices":[{"provider":"Anthropic","status":"${partialFailure ? 'unavailable' : 'rateLimited'}"}]}',
      ),
    );
    final service = AgentManagementService(
      _MockDiscovery(),
      canManageAgents: () async => true,
      now: () => now,
    );
    final session = _remoteSession(client);
    final runtimes = [
      AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.firstWhere(
          (d) => d.id == 'cli:pi',
        ),
        status: AgentRuntimeStatus.installed,
        executablePath: '/bin/pi',
      ),
    ];
    await service.readUsage(session, runtimes);
    now = now.add(const Duration(minutes: 5));
    partialFailure = true;
    expect(
      (await service.readUsage(session, runtimes))['cli:pi']!.retryAt,
      isNull,
    );
    partialFailure = false;
    expect(
      (await service.readUsage(session, runtimes))['cli:pi']!.retryAt,
      now.add(const Duration(minutes: 10)),
    );
  });

  group('usage probe copy on the host', () {
    // Not a result that is kept, so that every read sends commands.
    const signedOut =
        '__monkeyssh_usage__={"id":"claude","status":"signInRequired"}';
    final source = base64.encode(
      File('assets/scripts/agent_usage_probe.cjs').readAsBytesSync(),
    );
    final claude = AgentRuntimeInfo(
      definition: agentCliRuntimeDefinitions.first,
      status: AgentRuntimeStatus.installed,
      executablePath: '/bin/claude',
    );
    String form(String command) => switch ((
      command.contains(posixAgentUsageCacheMissMarker),
      command.contains(source),
    )) {
      (true, false) => 'copy',
      (false, true) => 'upload',
      final other => fail('Neither a copy nor an upload command: $other'),
    };

    late MockSshClient client;
    late AgentManagementService service;
    late List<String> sent;
    late bool hasCopy;
    late bool keepsUploads;

    setUp(() {
      client = MockSshClient();
      service = _unlockedManagementService(_MockDiscovery());
      sent = [];
      hasCopy = false;
      keepsUploads = true;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((call) async {
            sent.add(form(call.positionalArguments.first as String));
            if (sent.last == 'copy' && !hasCopy) {
              return _execOutput('$posixAgentUsageCacheMissMarker\n');
            }
            if (sent.last == 'upload') hasCopy = keepsUploads;
            return _execOutput(signedOut);
          });
    });

    Future<void> read(SshSession session) async {
      final usage = await service.readUsage(session, [claude]);
      expect(usage['cli:claude']!.status, AgentUsageStatus.signInRequired);
    }

    test('a new connection runs the copy instead of uploading', () async {
      hasCopy = true;
      await read(_remoteSession(client));
      expect(sent, ['copy']);
      await read(_remoteSession(client, connectionId: 78));
      expect(sent, ['copy', 'copy']);
    });

    test('a missing copy is uploaded once and then used', () async {
      final session = _remoteSession(client);
      await read(session);
      expect(sent, ['copy', 'upload']);
      await read(session);
      expect(sent, ['copy', 'upload', 'copy']);
    });

    test('a host that cannot keep a copy is not asked again', () async {
      keepsUploads = false;
      final session = _remoteSession(client);
      await read(session);
      await read(session);
      expect(sent, ['copy', 'upload', 'copy', 'upload']);
      sent.clear();
      await read(session);
      await read(session);
      expect(sent, ['upload', 'upload']);

      sent.clear();
      await read(_remoteSession(client, connectionId: 78));
      expect(sent, ['copy', 'upload'], reason: 'known for one connection only');
    });

    test('a copy that worked and was deleted is uploaded again', () async {
      final session = _remoteSession(client);
      await read(session);
      await read(session);
      sent.clear();
      hasCopy = false;
      await read(session);
      await read(session);
      expect(sent, ['copy', 'upload', 'copy']);
    });

    test('redeeming a reset always uploads and never retries', () async {
      final key = 'a' * 64;
      final commands = <String>[];
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        call,
      ) async {
        commands.add(call.positionalArguments.first as String);
        return _execOutput(
          commands.length == 1
              ? '__monkeyssh_usage__={"id":"codex","status":"available","resetCredits":1,"resetKey":"$key","windows":[{"label":"Weekly","usedPercent":100}]}'
              : posixAgentUsageCacheMissMarker,
        );
      });
      final session = _remoteSession(client);
      await service.readUsage(session, [
        AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions.firstWhere(
            (d) => d.id == 'cli:codex',
          ),
          status: AgentRuntimeStatus.installed,
          executablePath: '/bin/codex',
        ),
      ]);
      expect(
        await service.consumeUsageReset(session, 'codex', key),
        AgentResetOutcome.unknown,
      );
      expect(commands.map(form), ['copy', 'upload']);
      expect(commands.last, contains(key));
    });

    test('a Windows host still gets the probe with every read', () async {
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      final commands = <String>[];
      final inputs = <String>[];
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((call) async {
            commands.add(
              decodeEncodedPowerShell(call.positionalArguments.first as String),
            );
            final input = StreamController<Uint8List>();
            addTearDown(input.close);
            unawaited(utf8.decodeStream(input.stream).then(inputs.add));
            final exec = _execOutput(signedOut);
            when(() => exec.stdin).thenReturn(input.sink);
            return exec;
          });
      final session = _remoteSession(client);
      await read(session);
      await read(session);
      expect(commands, hasLength(2));
      expect(
        commands,
        everyElement(isNot(contains(posixAgentUsageCacheMissMarker))),
      );
      expect(inputs, ['$source\n', '$source\n']);
    });
  });

  test('active usage reader checks one CLI without upstream metadata and reuses its path', () async {
    final client = MockSshClient();
    final commands = <String>[];
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((call) async {
          final command = call.positionalArguments.first as String;
          commands.add(command);
          return _execOutput(
            command.contains('__monkeyssh_agent_path__')
                ? '__monkeyssh_agent_runtime__=cli:claude\n__monkeyssh_agent_path__=/bin/claude\n__monkeyssh_agent_version__=1.0\n__monkeyssh_agent_runtime_end__\n'
                : '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"5 hours","usedPercent":42}]}',
          );
        });
    final service = _unlockedManagementService(_MockDiscovery());
    final session = _remoteSession(client);
    final first = await service.readUsageForTool(
      session,
      AgentLaunchTool.claudeCode,
    );
    expect(first!.windows.single.usedPercent, 42);
    await service.readUsageForTool(session, AgentLaunchTool.claudeCode);
    expect(commands, hasLength(2));
    expect(commands.first, isNot(contains('cli:codex')));
    expect(commands.first, isNot(contains('__monkeyssh_agent_latest__')));
  });
  test('active usage reader does no work without Pro', () async {
    final client = MockSshClient();
    final service = AgentManagementService(
      _MockDiscovery(),
      canManageAgents: () async => false,
    );
    expect(
      await service.readUsageForTool(
        _remoteSession(client),
        AgentLaunchTool.claudeCode,
      ),
      isNull,
    );
    verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
  });
  test(
    'abandoning active usage after path discovery prevents the quota request',
    () async {
      final client = MockSshClient();
      var current = true;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            current = false;
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:claude\n__monkeyssh_agent_path__=/bin/claude\n__monkeyssh_agent_runtime_end__\n',
            );
          });
      final service = _unlockedManagementService(_MockDiscovery());
      expect(
        await service.readUsageForTool(
          _remoteSession(client),
          AgentLaunchTool.claudeCode,
          shouldContinue: () => current,
        ),
        isNull,
      );
      verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
    },
  );
  test('replacement SSH session cannot reuse the previous account quota cache', () async {
    final client = MockSshClient();
    var count = 0;
    when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
      _,
    ) async {
      count++;
      return _execOutput(
        '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"5 hours","usedPercent":$count}]}',
      );
    });
    final service = _unlockedManagementService(_MockDiscovery());
    final runtimes = [
      AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.first,
        status: AgentRuntimeStatus.installed,
        executablePath: '/bin/claude',
      ),
    ];
    final original = await service.readUsage(_remoteSession(client), runtimes);
    final replacement = await service.readUsage(
      _remoteSession(client),
      runtimes,
    );
    expect(count, 2);
    expect(original.values.single.windows.single.usedPercent, 1);
    expect(replacement.values.single.windows.single.usedPercent, 2);
  });

  test('overlapping retryable usage checks share one probe', () async {
    final client = MockSshClient();
    final opening = Completer<SSHSession>();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) => opening.future);
    final service = _unlockedManagementService(_MockDiscovery());
    final session = _remoteSession(client);
    final runtimes = [
      AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.first,
        status: AgentRuntimeStatus.installed,
        executablePath: '/bin/claude',
      ),
    ];
    final first = service.readUsage(session, runtimes);
    await untilCalled(() => client.execute(any(), pty: any(named: 'pty')));
    final second = service.readUsage(session, runtimes);
    await pumpEventQueue();
    opening.complete(
      _execOutput(
        '__monkeyssh_usage__={"id":"claude","status":"signInRequired"}',
      ),
    );
    final results = await Future.wait([first, second]);
    expect(results[0], same(results[1]));
    verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
    await service.readUsage(session, runtimes);
    verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
  });

  for (final addAgent in [true, false]) {
    test(
      'queues and coalesces usage after ${addAgent ? 'an install' : 'a path change'}',
      () async {
        final client = MockSshClient();
        final opening = Completer<SSHSession>();
        final commands = <String>[];
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          call,
        ) async {
          commands.add(call.positionalArguments.first as String);
          if (commands.length == 1) return opening.future;
          return _execOutput(
            '__monkeyssh_usage__={"id":"claude","status":"signInRequired"}\n'
            '__monkeyssh_usage__={"id":"codex","status":"signInRequired"}',
          );
        });
        final service = _unlockedManagementService(_MockDiscovery());
        final session = _remoteSession(client);
        final original = AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions.firstWhere(
            (d) => d.id == 'cli:claude',
          ),
          status: AgentRuntimeStatus.installed,
          executablePath: '/bin/claude',
        );
        final changed = AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions.firstWhere(
            (d) => d.id == (addAgent ? 'cli:codex' : 'cli:claude'),
          ),
          status: AgentRuntimeStatus.installed,
          executablePath: '/new/agent',
        );
        final first = service.readUsage(session, [original]);
        await untilCalled(() => client.execute(any(), pty: any(named: 'pty')));
        final selection = [if (addAgent) original, changed];
        final second = service.readUsage(session, selection);
        final third = service.readUsage(session, selection.reversed.toList());
        await pumpEventQueue();
        expect(commands, hasLength(1));
        opening.complete(
          _execOutput(
            '__monkeyssh_usage__={"id":"claude","status":"available",'
            '"windows":[{"label":"Weekly","usedPercent":25}]}',
          ),
        );
        final results = await Future.wait([first, second, third]);
        expect(commands.length, 2);
        expect(results[1], same(results[2]));
        expect(results[0]['cli:claude']!.status, AgentUsageStatus.available);
        expect(
          results[1][changed.definition.id]!.status,
          AgentUsageStatus.signInRequired,
        );
        final match = RegExp("'([A-Za-z0-9+/=]+)' 2>/dev/null;")
            .firstMatch(commands.last)!;
        final requested =
            jsonDecode(utf8.decode(base64.decode(match[1]!))) as Map;
        expect(requested, {addAgent ? 'codex' : 'claude': '/new/agent'});
      },
    );
  }

  test('ACP adapters do not request or return account usage', () async {
    final client = MockSshClient();
    final service = _unlockedManagementService(_MockDiscovery());
    final runtimes = [
      for (final definition in agentRuntimeDefinitions)
        if (definition.kind == AgentRuntimeKind.acpAdapter)
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.installed,
            executablePath: '/bin/adapter',
          ),
    ];
    expect(runtimes, isNotEmpty);
    expect(await service.readUsage(_remoteSession(client), runtimes), isEmpty);
    verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
  });

  test(
    'all installed CLI agents request usage and partial failures can retry',
    () async {
      final client = MockSshClient();
      final commands = <String>[];
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            commands.add(invocation.positionalArguments.first as String);
            return _execOutput(
              '__monkeyssh_usage__={"id":"pi","status":"available",'
              '"windows":[{"label":"Weekly","usedPercent":12}],'
              '"notices":[{"provider":"Anthropic","status":"signInRequired"}]}',
            );
          });
      final session = _remoteSession(client);
      final service = _unlockedManagementService(_MockDiscovery());
      final runtimes = [
        for (final definition in agentCliRuntimeDefinitions)
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.installed,
            executablePath: '/bin/agent',
          ),
      ];
      final result = await service.readUsage(session, runtimes);
      final match = RegExp("'([A-Za-z0-9+/=]+)' 2>/dev/null;")
          .firstMatch(commands.first)!;
      final requested =
          jsonDecode(utf8.decode(base64.decode(match[1]!))) as Map;
      expect(requested.keys.toSet(), {
        'claude',
        'codex',
        'copilot',
        'opencode',
        'antigravity',
        'cursor',
        'pi',
        'hermes',
        'openclaw',
        'grok',
        'muse',
      });
      expect(result['cli:pi']!.status, AgentUsageStatus.available);
      await service.readUsage(session, runtimes);
      expect(commands, hasLength(2));
    },
  );

  test(
    'Windows sends the probe through stdin within the command limit',
    () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      final input = StreamController<Uint8List>();
      final received = <int>[];
      input.stream.listen(received.addAll);
      final exec = _execOutput(
        '__monkeyssh_usage__={"id":"grok","status":"notReported"}',
      ) as _MockExecSession;
      when(() => exec.stdin).thenReturn(input.sink);
      String? command;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            command = invocation.positionalArguments.first as String;
            return exec;
          });
      final service = _unlockedManagementService(_MockDiscovery());
      final definition = agentCliRuntimeDefinitions.firstWhere(
        (d) => d.id == 'cli:grok',
      );
      final result = await service.readUsage(_remoteSession(client), [
        AgentRuntimeInfo(
          definition: definition,
          status: AgentRuntimeStatus.installed,
          executablePath: r'C:\tools\grok.exe',
        ),
      ]);
      expect(command!.length, lessThan(7500));
      expect(
        decodeEncodedPowerShell(command!),
        contains("require(''readline'')"),
      );
      expect(
        utf8.decode(base64.decode(utf8.decode(received).trim())),
        contains('function grokUsage'),
      );
      expect(result['cli:grok']!.status, AgentUsageStatus.notReported);
      await input.close();
    },
  );

  for (final fromManager in [false, true]) {
    test('Pi retains Codex quotas during another provider cooldown after '
        '${fromManager ? 'management' : 'ring'} read', () async {
      var now = DateTime.utc(2026, 9, 12, 12);
      final checkedAt = now;
      final client = MockSshClient();
      var calls = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((call) async {
            calls++;
            final command = call.positionalArguments.first as String;
            return _execOutput(
              command.contains('__monkeyssh_agent_path__')
                  ? '__monkeyssh_agent_runtime__=cli:pi\n__monkeyssh_agent_path__=/bin/pi\n__monkeyssh_agent_runtime_end__\n'
                  : '__monkeyssh_usage__={"id":"pi","status":"available","windows":[{"label":"OpenAI Codex · Weekly","usedPercent":17}], '
                        '"notices":[{"provider":"Anthropic","status":"rateLimited"}],"retryAfterSeconds":900}',
            );
          });
      final service = AgentManagementService(
        _MockDiscovery(),
        canManageAgents: () async => true,
        now: () => now,
      );
      final session = _remoteSession(client);
      final runtime = AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.firstWhere(
          (d) => d.tool == AgentLaunchTool.pi,
        ),
        status: AgentRuntimeStatus.installed,
        executablePath: '/bin/pi',
      );
      final first = fromManager
          ? (await service.readUsage(session, [runtime]))['cli:pi']!
          : (await service.readUsageForTool(session, AgentLaunchTool.pi))!;
      expect(first.status, AgentUsageStatus.available);
      final initialCalls = calls;
      now = now.add(const Duration(minutes: 1));
      final second = (await service.readUsageForTool(
        session,
        AgentLaunchTool.pi,
      ))!;
      expect(second.status, AgentUsageStatus.available);
      expect(second.checkedAt, checkedAt);
      expect(second.retryAt, first.retryAt);
      expect(
        resolveAgentUsageRings(
          AgentLaunchTool.pi,
          second,
          now: now,
          modelProvider: 'openai-codex',
        )!.weekly,
        83,
      );
      expect(
        resolveAgentUsageRings(
          AgentLaunchTool.pi,
          second,
          now: now,
          modelProvider: 'anthropic',
        ),
        isNull,
      );
      expect(
        calls,
        initialCalls,
        reason: 'Cooldown must prevent both path and quota probes',
      );
      now = checkedAt.add(const Duration(minutes: 11));
      final stale = await service.readUsageForTool(session, AgentLaunchTool.pi);
      expect(stale!.checkedAt, checkedAt);
      expect(
        resolveAgentUsageRings(
          AgentLaunchTool.pi,
          stale,
          now: now,
          modelProvider: 'openai-codex',
        ),
        isNull,
      );
      final reconnected = await service.readUsageForTool(
        _remoteSession(client),
        AgentLaunchTool.pi,
      );
      expect(reconnected!.windows, isEmpty);
      expect(reconnected.retryAt, first.retryAt);
      expect(calls, initialCalls);
    });
  }

  test('server cooldown survives cache age, path changes, and reconnects on the same host', () async {
    var now = DateTime.utc(2026, 9, 12, 12);
    final client = MockSshClient();
    var calls = 0;
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          calls++;
          return _execOutput(
            '__monkeyssh_usage__={"id":"claude","status":"rateLimited","retryAfterSeconds":900}',
          );
        });
    final service = AgentManagementService(
      _MockDiscovery(),
      canManageAgents: () async => true,
      now: () => now,
    );
    final session = _remoteSession(client);
    AgentRuntimeInfo runtime(String path) => AgentRuntimeInfo(
      definition: agentCliRuntimeDefinitions.first,
      status: AgentRuntimeStatus.installed,
      executablePath: path,
    );
    final first = (await service.readUsage(session, [
      runtime('/bin/claude'),
    ]))['cli:claude']!;
    expect(first.retryAt, now.add(const Duration(minutes: 15)));
    now = now.add(const Duration(minutes: 3));
    final cached = (await service.readUsage(session, [
      runtime('/new/claude'),
    ]))['cli:claude']!;
    expect(cached.retryAt, first.retryAt);
    final reconnected = _remoteSession(client, connectionId: 78);
    final held = await service.readUsageForTool(
      reconnected,
      AgentLaunchTool.claudeCode,
    );
    expect(held!.retryAt, first.retryAt);
    expect(held.windows, isEmpty);
    expect(calls, 1);
    now = first.retryAt!;
    await service.readUsage(session, [runtime('/bin/claude')]);
    expect(calls, 2);
    await service.readUsage(
      _remoteSession(client, connectionId: 79, hostId: 4),
      [runtime('/bin/claude')],
    );
    expect(calls, 3, reason: 'A different saved host has its own cooldown');
  });

  test('repeated throttles back off and a successful response clears the attempt count', () async {
    var now = DateTime.utc(2026, 9, 12, 12);
    var available = false;
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
      (_) async => _execOutput(
        available
            ? '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"Weekly","usedPercent":25}]}'
            : '__monkeyssh_usage__={"id":"claude","status":"rateLimited"}',
      ),
    );
    final service = AgentManagementService(
      _MockDiscovery(),
      canManageAgents: () async => true,
      now: () => now,
    );
    final session = _remoteSession(client);
    final runtimes = [
      AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.first,
        status: AgentRuntimeStatus.installed,
        executablePath: '/bin/claude',
      ),
    ];
    for (final minutes in [5, 10, 20, 30, 30]) {
      final result = (await service.readUsage(
        session,
        runtimes,
      ))['cli:claude']!;
      expect(result.retryAt, now.add(Duration(minutes: minutes)));
      final cached = (await service.readUsage(
        session,
        runtimes,
      ))['cli:claude']!;
      expect(cached.retryAt, result.retryAt);
      now = result.retryAt!;
    }
    available = true;
    expect(
      (await service.readUsage(session, runtimes))['cli:claude']!.status,
      AgentUsageStatus.available,
    );
    available = false;
    now = now.add(const Duration(minutes: 10));
    expect(
      (await service.readUsage(session, runtimes))['cli:claude']!.retryAt,
      now.add(const Duration(minutes: 5)),
    );
  });

  test(
    'partial throttling ignores elapsed resets until Retry-After ends',
    () async {
      var now = DateTime.utc(2026, 9, 12, 12);
      final client = MockSshClient();
      var calls = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            calls++;
            return _execOutput(
              '__monkeyssh_usage__={"id":"pi","status":"available",'
              '"retryAfterSeconds":900,"windows":[{"label":"Weekly","usedPercent":25,"resetsAt":"2026-09-12T12:01:00Z"}],'
              '"notices":[{"provider":"Anthropic","status":"rateLimited"}]}',
            );
          });
      final service = AgentManagementService(
        _MockDiscovery(),
        canManageAgents: () async => true,
        now: () => now,
      );
      final session = _remoteSession(client);
      final runtimes = [
        AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions.firstWhere(
            (d) => d.id == 'cli:pi',
          ),
          status: AgentRuntimeStatus.installed,
          executablePath: '/bin/pi',
        ),
      ];
      await service.readUsage(session, runtimes);
      now = now.add(const Duration(minutes: 3));
      final held = (await service.readUsage(session, runtimes))['cli:pi']!;
      expect(held.windows.single.usedPercent, 25);
      expect(held.isRateLimited, isTrue);
      expect(calls, 1);
    },
  );

  test('cachedState judges each quota by its own read time', () async {
    var now = DateTime(2026, 9, 29, 9);
    final client = MockSshClient();
    String probed(String id) =>
        '__monkeyssh_agent_runtime__=cli:$id\n'
        '__monkeyssh_agent_path__=/bin/$id\n'
        '__monkeyssh_agent_version__=1.0.0\n'
        '__monkeyssh_agent_runtime_end__\n';
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((call) async {
          final command = call.positionalArguments.first as String;
          if (command.contains('__monkeyssh_agent_path__')) {
            return _execOutput('${probed('claude')}${probed('codex')}');
          }
          if (command.contains('MONKEYSSH_USAGE_PROBE')) {
            return _execOutput(
              '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"Weekly","usedPercent":25}]}\n'
              '__monkeyssh_usage__={"id":"codex","status":"available","windows":[{"label":"Weekly","usedPercent":50}]}',
            );
          }
          return _execOutput('');
        });
    final service = AgentManagementService(
      _MockDiscovery(),
      canManageAgents: () async => true,
      now: () => now,
    );
    final session = _remoteSession(client);
    AgentRuntimeInfo byId(List<AgentRuntimeInfo> runtimes, String id) =>
        runtimes.singleWhere((runtime) => runtime.definition.id == id);

    final runtimes = await service.refreshAll(session);
    await service.readUsage(session, [byId(runtimes, 'cli:claude')]);
    now = now.add(const Duration(minutes: 50));
    // Reading Codex refreshes the shared entry and carries Claude forward.
    await service.readUsage(session, [byId(runtimes, 'cli:codex')]);
    now = now.add(const Duration(minutes: 20));
    await service.refreshAll(session);

    final usage = service.cachedState(session)!.usage;
    expect(usage.keys, ['cli:codex']);
    expect(usage['cli:codex']!.windows.single.usedPercent, 50);
  });

  test('switching agent reads also retains unrelated successful snapshots', () async {
    final client = MockSshClient();
    var calls = 0;
    when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
      _,
    ) async {
      calls++;
      final id = calls.isOdd ? 'claude' : 'codex';
      return _execOutput(
        '__monkeyssh_usage__={"id":"$id","status":"available","windows":[{"label":"Weekly","usedPercent":25}]}',
      );
    });
    final service = _unlockedManagementService(_MockDiscovery());
    final session = _remoteSession(client);
    AgentRuntimeInfo runtime(String id) => AgentRuntimeInfo(
      definition: agentCliRuntimeDefinitions.firstWhere(
        (d) => d.id == 'cli:$id',
      ),
      status: AgentRuntimeStatus.installed,
      executablePath: '/bin/$id',
    );
    final original = await service.readUsage(session, [runtime('claude')]);
    await service.readUsage(session, [runtime('codex')]);
    final cached = await service.readUsage(session, [runtime('claude')]);
    expect(cached['cli:claude'], same(original['cli:claude']));
    expect(calls, 2);
  });

  test('switching agent reads retains the Claude cooldown', () async {
    final client = MockSshClient();
    var calls = 0;
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          calls++;
          return _execOutput(
            calls == 1 || calls == 3
                ? '__monkeyssh_usage__={"id":"claude","status":"rateLimited","retryAfterSeconds":900}'
                : '__monkeyssh_usage__={"id":"codex","status":"available","windows":[{"label":"Weekly","usedPercent":25}]}',
          );
        });
    final service = _unlockedManagementService(_MockDiscovery());
    final session = _remoteSession(client);
    AgentRuntimeInfo runtime(String id) => AgentRuntimeInfo(
      definition: agentCliRuntimeDefinitions.firstWhere(
        (d) => d.id == 'cli:$id',
      ),
      status: AgentRuntimeStatus.installed,
      executablePath: '/bin/$id',
    );
    await service.readUsage(session, [runtime('claude')]);
    await service.readUsage(session, [runtime('codex')]);
    final cached = await service.readUsage(session, [runtime('claude')]);
    expect(cached['cli:claude']!.status, AgentUsageStatus.rateLimited);
    expect(
      calls,
      2,
      reason: 'An unrelated quota read must not erase Claude backoff',
    );
  });

  test('partial quota snapshots respect provider throttling', () async {
    final client = MockSshClient();
    var calls = 0;
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          calls++;
          return _execOutput(
            '__monkeyssh_usage__={"id":"pi","status":"available",'
            '"windows":[{"label":"Weekly","usedPercent":12}],'
            '"notices":[{"provider":"Anthropic","status":"rateLimited"}]}',
          );
        });
    final service = _unlockedManagementService(_MockDiscovery());
    final session = _remoteSession(client);
    final runtimes = [
      AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.firstWhere(
          (d) => d.id == 'cli:pi',
        ),
        status: AgentRuntimeStatus.installed,
        executablePath: '/bin/pi',
      ),
    ];
    await service.readUsage(session, runtimes);
    await service.readUsage(session, runtimes);
    expect(calls, 1);
  });
  test(
    'usage is gated, cached per connection, and excludes matching ACP rows',
    () async {
      var now = DateTime.utc(2026, 9, 10);
      final client = MockSshClient();
      var calls = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            calls++;
            return _execOutput(
              '__monkeyssh_usage__={"id":"copilot","status":"available",'
              '"windows":[{"label":"Premium requests","usedPercent":42}]}',
            );
          });
      final session = _remoteSession(client);
      final runtimes = [
        for (final definition in [
          agentCliRuntimeDefinitions[1],
          agentAcpRuntimeDefinitions.first,
        ])
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.installed,
            executablePath: '/usr/local/bin/copilot',
          ),
      ];
      final locked = AgentManagementService(
        _MockDiscovery(),
        canManageAgents: () async => false,
      );
      expect(await locked.readUsage(session, runtimes), isEmpty);
      expect(calls, 0);
      final service = AgentManagementService(
        _MockDiscovery(),
        canManageAgents: () async => true,
        now: () => now,
      );
      final concurrent = await Future.wait([
        service.readUsage(session, runtimes),
        service.readUsage(session, runtimes),
      ]);
      expect(calls, 1);
      final result = concurrent.first;
      expect(result['cli:copilot']!.status, AgentUsageStatus.available);
      expect(result.keys, ['cli:copilot']);
      now = now.add(const Duration(minutes: 5));
      await service.readUsage(session, runtimes);
      expect(calls, 2);
      await service.readUsage(
        _remoteSession(client, connectionId: 78),
        runtimes,
      );
      expect(calls, 3);
    },
  );

  test(
    'a requested refresh reads usage again, but not twice in a row',
    () async {
      var now = DateTime.utc(2026, 9, 10);
      final client = MockSshClient();
      var calls = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            calls++;
            return _execOutput(
              '__monkeyssh_usage__={"id":"copilot","status":"available",'
              '"windows":[{"label":"Premium requests","usedPercent":42}]}',
            );
          });
      final session = _remoteSession(client);
      final runtimes = [
        AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions[1],
          status: AgentRuntimeStatus.installed,
          executablePath: '/usr/local/bin/copilot',
        ),
      ];
      final service = AgentManagementService(
        _MockDiscovery(),
        canManageAgents: () async => true,
        now: () => now,
      );
      await service.readUsage(session, runtimes);
      now = now.add(const Duration(minutes: 4));
      await service.readUsage(session, runtimes);
      expect(calls, 1, reason: 'Opening the manager reuses a recent read');
      await service.readUsage(session, runtimes, forceRefresh: true);
      expect(calls, 2);
      now = now.add(const Duration(seconds: 29));
      await service.readUsage(session, runtimes, forceRefresh: true);
      expect(calls, 2, reason: 'Repeated taps share one read');
      now = now.add(const Duration(seconds: 1));
      await service.readUsage(session, runtimes, forceRefresh: true);
      expect(calls, 3);
    },
  );

  test('a failed probe keeps what the last one found', () async {
    final client = MockSshClient();
    var fail = false;
    when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
      _,
    ) async {
      if (fail) throw TimeoutException('probe', const Duration(seconds: 20));
      return _execOutput(
        '__monkeyssh_agent_runtime__=cli:claude\n'
        '__monkeyssh_agent_path__=/bin/claude\n'
        '__monkeyssh_agent_version__=1.0.0\n'
        '__monkeyssh_agent_runtime_end__\n',
      );
    });
    final service = _unlockedManagementService(_MockDiscovery());
    final session = _remoteSession(client);
    final found = await service.refreshAll(session);
    fail = true;
    final failed = await service.refreshAll(session);
    expect(
      failed.every((runtime) => runtime.status == AgentRuntimeStatus.failed),
      isTrue,
    );
    expect(failed.first.message, contains('took too long to answer'));
    expect(failed.first.message, isNot(contains('TimeoutException')));
    expect(service.cachedState(session)!.runtimes, found);
  });

  test(
    'a probe that printed no records is a failure, not an empty host',
    () async {
      final client = MockSshClient();
      var output =
          '__monkeyssh_agent_runtime__=cli:claude\n'
          '__monkeyssh_agent_path__=/bin/claude\n'
          '__monkeyssh_agent_version__=1.0.0\n'
          '__monkeyssh_agent_runtime_end__\n';
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => _execOutput(output));
      final service = _unlockedManagementService(_MockDiscovery());
      final session = _remoteSession(client);
      final found = await service.refreshAll(session);
      output = 'mktemp: failed to create directory';
      final failed = await service.refreshAll(session);
      expect(
        failed.every((runtime) => runtime.status == AgentRuntimeStatus.failed),
        isTrue,
      );
      expect(service.cachedState(session)!.runtimes, found);
    },
  );

  test(
    'failed usage checks retry immediately for every supported agent',
    () async {
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenThrow(StateError('SECRET'));
      final session = _remoteSession(client);
      final runtimes = [
        for (final definition in [
          agentCliRuntimeDefinitions.first,
          agentCliRuntimeDefinitions.firstWhere((d) => d.id == 'cli:opencode'),
        ])
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.installed,
            executablePath: '/bin/agent',
          ),
      ];
      final service = _unlockedManagementService(_MockDiscovery());
      final result = await service.readUsage(session, runtimes);
      expect(result['cli:claude']!.status, AgentUsageStatus.unavailable);
      expect(result['cli:opencode']!.status, AgentUsageStatus.unavailable);
      await service.readUsage(session, runtimes);
      verify(() => client.execute(any(), pty: any(named: 'pty'))).called(2);
    },
  );

  test(
    'retrying a failed provider preserves other provider cooldowns',
    () async {
      final client = MockSshClient();
      final commands = <String>[];
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            commands.add(invocation.positionalArguments.first as String);
            return _execOutput(
              '__monkeyssh_usage__={"id":"claude","status":"rateLimited"}\n'
              '__monkeyssh_usage__={"id":"copilot","status":"signInRequired"}',
            );
          });
      final session = _remoteSession(client);
      final service = _unlockedManagementService(_MockDiscovery());
      final runtimes = [
        for (final definition in agentCliRuntimeDefinitions.take(2))
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.installed,
            executablePath: '/bin/${definition.executableNames.first}',
          ),
      ];
      await service.readUsage(session, runtimes);
      await service.readUsage(session, runtimes);
      final input = RegExp("'([A-Za-z0-9+/=]+)' 2>/dev/null")
          .firstMatch(commands.last)!
          .group(1)!;
      final requested =
          jsonDecode(utf8.decode(base64.decode(input))) as Map<String, dynamic>;
      expect(requested.keys, ['copilot']);
    },
  );

  for (final initiallyPast in [false, true]) {
    test('a passed reset bypasses cooldown once (initially past: $initiallyPast)', () async {
      var now = DateTime.utc(2026, 9, 10, 12);
      final reset = initiallyPast
          ? '2026-09-10T11:59:00Z'
          : '2026-09-10T12:01:00Z';
      final client = MockSshClient();
      var calls = 0;
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        _,
      ) async {
        calls++;
        return _execOutput(
          '__monkeyssh_usage__={"id":"claude","status":"available",'
          '"windows":[{"label":"5 hours","usedPercent":100,"resetsAt":"$reset"}]}',
        );
      });
      final session = _remoteSession(client);
      final service = AgentManagementService(
        _MockDiscovery(),
        canManageAgents: () async => true,
        now: () => now,
      );
      final runtimes = [
        AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions.first,
          status: AgentRuntimeStatus.installed,
          executablePath: '/bin/claude',
        ),
      ];
      await service.readUsage(session, runtimes);
      await service.readUsage(session, runtimes);
      expect(calls, initiallyPast ? 2 : 1);
      now = now.add(const Duration(minutes: 1));
      await service.readUsage(session, runtimes);
      await service.readUsage(session, runtimes);
      expect(calls, 2);
    });
  }

  testWidgets('stalled probe open fails and releases its queue slot', (
    tester,
  ) async {
    final opening = Completer<SSHSession>();
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) => opening.future);
    final session = _remoteSession(client);
    final result = _unlockedManagementService(_MockDiscovery())
        .refreshAll(session);
    var completed = false;
    unawaited(
      result.then((_) {
        completed = true;
      }),
    );
    await tester.pump();
    expect(activeQueuedSshExecCountForTesting(session.connectionId), 1);
    await tester.pump(const Duration(milliseconds: 19999));
    expect(completed, isFalse);
    await tester.pump(const Duration(milliseconds: 1));
    expect(completed, isTrue);
    final runtimes = await result;
    expect(runtimes, isNotEmpty);
    expect(
      runtimes.every((runtime) => runtime.status == AgentRuntimeStatus.failed),
      isTrue,
    );
    expect(runtimes.first.message, contains('took too long to answer'));
    expect(activeQueuedSshExecCountForTesting(session.connectionId), 0);
    expect(pendingQueuedSshExecCountForTesting(session.connectionId), 0);
    final late = _execOutput('late');
    opening.complete(late);
    await tester.pump();
    final underlying = late.channel;
    verify(underlying.destroy).called(1);
  });

  testWidgets(
    'timed-out probes close channels even when the peer ignores EOF',
    (tester) async {
      final messages = <Object>[];
      final channel = SSHChannelController(
        localId: 0,
        localMaximumPacketSize: 32768,
        localInitialWindowSize: 65536,
        remoteId: 0,
        remoteInitialWindowSize: 65536,
        remoteMaximumPacketSize: 32768,
        sendMessage: messages.add,
      );
      final exec = SSHSession(channel.channel);
      var closed = false;
      unawaited(exec.done.then((_) => closed = true));
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => exec);
      final session = _remoteSession(client);
      final result = _unlockedManagementService(_MockDiscovery())
          .refreshAll(session);
      await tester.pump();
      expect(closed, isFalse);
      await tester.pump(const Duration(seconds: 20));
      expect((await result).first.status, AgentRuntimeStatus.failed);
      expect(messages.whereType<SSH_Message_Channel_Close>(), hasLength(1));
      expect(closed, isTrue);
      expect(activeQueuedSshExecCountForTesting(session.connectionId), 0);
    },
  );

  tearDown(resetQueuedSshExecsForTesting);
  group('parseAgentVersion', () {
    test('parses common CLI version output', () {
      expect(parseAgentVersion('claude 2.1.29 (Claude Code)'), '2.1.29');
      expect(parseAgentVersion('opencode version v1.2.3'), '1.2.3');
      expect(parseAgentVersion('github-copilot/0.0.371'), '0.0.371');
      expect(parseAgentVersion('codex-cli 0.98.0-alpha.3'), '0.98.0-alpha.3');
      expect(parseAgentVersion('GitHub Copilot CLI 1.0.84-3.'), '1.0.84-3');
      expect(
        parseAgentVersion('\x1b[32mV1.2.3-beta.10+build.4\x1b[0m'),
        '1.2.3-beta.10+build.4',
      );
      expect(parseAgentVersion('no version here'), isNull);
    });
  });

  group('compareAgentVersions', () {
    test('compares numeric segments instead of lexical text', () {
      expect(compareAgentVersions('1.9.0', '1.10.0'), lessThan(0));
      expect(compareAgentVersions('2.0', '2.0.0'), 0);
      expect(compareAgentVersions('2026.8.1', '2026.7.12'), greaterThan(0));
    });

    test('orders prereleases before stable versions', () {
      expect(compareAgentVersions('1.0.0-beta.2', '1.0.0'), lessThan(0));
      expect(compareAgentVersions('v1.0.0', '1.0.0'), 0);
      expect(
        compareAgentVersions('1.0.0-beta.9', '1.0.0-beta.10'),
        lessThan(0),
      );
      expect(compareAgentVersions('1.0.0-1', '1.0.0-alpha'), lessThan(0));
      expect(compareAgentVersions('1.0.0-beta', '1.0.0-beta.1'), lessThan(0));
      expect(compareAgentVersions('1.0.0+one', '1.0.0+two'), 0);
    });
  });

  test('registers every supported CLI and built-in ACP adapter', () {
    expect(agentCliRuntimeDefinitions, hasLength(11));
    expect(agentAcpRuntimeDefinitions, hasLength(11));
    expect(agentStandaloneAcpRuntimeDefinitions, hasLength(4));
    expect(agentRuntimeDefinitions, hasLength(15));
    expect(
      agentStandaloneAcpRuntimeDefinitions.map((definition) => definition.id),
      <String>['acp:claude', 'acp:codex', 'acp:pi', 'acp:muse'],
    );
    final antigravityAcp = agentAcpRuntimeDefinitions.firstWhere(
      (definition) => definition.id == 'acp:antigravity',
    );
    expect(antigravityAcp.sharesCliInstallation, isTrue);
    expect(
      antigravityAcp.executableNames,
      AgentLaunchTool.antigravity.candidateCommandNames,
    );
    final cursorCli = agentCliRuntimeDefinitions.firstWhere(
      (definition) => definition.id == 'cli:cursor',
    );
    final cursorAcp = agentAcpRuntimeDefinitions.firstWhere(
      (definition) => definition.id == 'acp:cursor',
    );
    expect(cursorAcp.sharesCliInstallation, isTrue);
    expect(cursorCli.executableNames, ['cursor-agent', 'agent']);
    expect(cursorAcp.executableNames, ['cursor-agent', 'agent']);
    expect(
      agentCliRuntimeDefinitions.map((definition) => definition.label),
      containsAll(<String>[
        'Claude Code',
        'Copilot CLI',
        'Codex',
        'OpenCode',
        'Antigravity',
        'Cursor Agent',
        'Pi',
        'Hermes',
        'OpenClaw',
        'Grok Build',
        'Muse Code',
      ]),
    );
  });

  group('OpenCode V2 packages', () {
    final definition = agentCliRuntimeDefinitions.singleWhere(
      (definition) => definition.id == 'cli:opencode',
    );

    for (final windows in [false, true]) {
      test(
        'installs V2 and leaves V1 migration explicit, windows=$windows',
        () {
          expect(definition.packageName, '@opencode/cli');
          final install = buildAgentInstallCommand(
            definition,
            windows: windows,
            update: false,
          )!;
          final script = windows ? decodeEncodedPowerShell(install) : install;
          if (windows) {
            expect(script, contains("'@opencode/cli@latest'"));
          } else {
            expect(script, contains('https://opencode.ai/v2/install'));
            expect(script, isNot(contains('npm install')));
          }
          expect(
            buildAgentInstallCommand(
              definition,
              windows: windows,
              update: true,
              executablePath: '/tools/opencode',
              installedVersion: '1.18.33',
            ),
            isNull,
          );
          expect(
            buildAgentInstallCommand(
              definition,
              windows: windows,
              update: true,
              executablePath: '/tools/opencode',
              installedVersion: '2.0.19',
            ),
            isNotNull,
          );
        },
      );
    }
  });

  group('Hermes releases', () {
    final definition = agentCliRuntimeDefinitions.singleWhere(
      (definition) => definition.id == 'cli:hermes',
    );

    // Hermes's --version reports how the running copy was installed.
    for (final (listing, version, method, expectedSource, uninstall) in [
      ('pipx', '0.19.0', 'pip', 'pipx', 'pipx uninstall hermes-agent'),
      // Installed with plain pip: no pipx listing, but still PyPI's copy.
      (null, '0.19.0', 'pip', 'pip', 'python3 -m pip uninstall hermes-agent'),
      // Older copies print no install method; a pipx listing then decides.
      ('pipx', '0.18.2', null, 'pipx', 'pipx uninstall hermes-agent'),
      (null, '0.19.0', 'git', 'PATH', null),
      // pipx still lists an old copy, but the installer's checkout runs.
      ('pipx', '0.19.0', 'git', 'PATH', null),
      ('pipx', '0.21.6', null, 'PATH', null),
      // Homebrew's copy reports no method Hermes knows; the listing decides.
      ('Homebrew', '0.22.4', 'unknown', 'Homebrew', null),
      // Homebrew still lists a formula, but the installer's checkout runs.
      ('Homebrew', '0.22.4', 'git', 'PATH', null),
    ]) {
      test(
        '${listing ?? 'no'} listing, $version via ${method ?? 'unreported'} is $expectedSource',
        () async {
          final client = MockSshClient();
          final session = _remoteSession(client);
          when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
            invocation,
          ) async {
            final script = invocation.positionalArguments.first as String;
            if (script.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:hermes\n'
                '__monkeyssh_agent_path__=/home/dev/.local/bin/hermes\n'
                '__monkeyssh_agent_version__=Hermes Agent v$version '
                'Install directory: /home/dev/.hermes/hermes-agent '
                '${method == null ? '' : 'Install method: $method '}'
                'Python: 3.12.4\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            expect(script, contains('api.github.com/repos/NousResearch'));
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:hermes\n'
              '${listing == null ? '' : '__monkeyssh_agent_source__=$listing\n'}'
              '__monkeyssh_agent_latest__="tag_name": "v0.22.6"\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });
          final runtime = await _unlockedManagementService(_MockDiscovery())
              .inspect(session, definition);

          expect(runtime.status, AgentRuntimeStatus.updateAvailable);
          expect(runtime.installedVersion, version);
          expect(runtime.latestVersion, '0.22.6');
          expect(runtime.detectionSource, expectedSource);
          expect(runtime.managedByPackageManager, uninstall == null);
          if (uninstall == null) {
            expect(runtime.message, isNull);
          } else {
            expect(runtime.message, contains('`$uninstall`'));
          }
          if (expectedSource == 'pip') {
            // Hermes says pip for a uv tool or venv copy too.
            expect(
              runtime.message,
              contains('`uv tool uninstall hermes-agent`'),
            );
          }
        },
      );
    }
  });

  group('Pi package migration', () {
    final definition = agentCliRuntimeDefinitions.singleWhere(
      (definition) => definition.id == 'cli:pi',
    );
    const package = '@earendil-works/pi-coding-agent';

    for (final windows in [false, true]) {
      test(
        'Pi installs with the pi.dev installer and updates itself, windows=$windows',
        () {
          // npm installations are still recognized under the current package.
          expect(definition.registry, AgentPackageRegistry.npm);
          expect(definition.packageName, package);
          final install = buildAgentInstallCommand(
            definition,
            windows: windows,
            update: false,
          )!;
          final installScript = windows
              ? decodeEncodedPowerShell(install)
              : install;
          expect(
            installScript,
            contains(
              windows
                  ? 'https://pi.dev/install.ps1'
                  : 'https://pi.dev/install.sh',
            ),
          );
          expect(installScript, isNot(contains('npm install')));
          expect(
            definition.officialVersionLookup?.url,
            'https://pi.dev/api/latest-version',
          );
          final command = buildAgentInstallCommand(
            definition,
            windows: windows,
            update: true,
            executablePath: windows ? r'C:\tools\pi.cmd' : '/usr/local/bin/pi',
          )!;
          final script = windows ? decodeEncodedPowerShell(command) : command;
          expect(script, contains("'update' '--self'"));
          expect(script, isNot(contains('npm install')));
          expect(
            agentAcpRuntimeDefinitions
                .singleWhere((d) => d.id == 'acp:pi')
                .packageName,
            'pi-acp',
          );
        },
      );

      for (final batched in [false, true]) {
        test('Pi detects 0.85.1 from 0.85.0, windows=$windows, batched=$batched', () async {
          final client = MockSshClient();
          final session = _remoteSession(client);
          when(() => client.remoteVersion).thenReturn(
            windows ? 'SSH-2.0-OpenSSH_for_Windows_9.5' : 'SSH-2.0-OpenSSH_9.9',
          );
          expect(session.remoteIsWindows, windows);
          final commands = <String>[];
          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
            invocation,
          ) async {
            final command = invocation.positionalArguments.first as String;
            final script = windows ? decodeEncodedPowerShell(command) : command;
            commands.add(script);
            if (script.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:pi\n'
                '__monkeyssh_agent_path__=/usr/local/bin/pi\n'
                '__monkeyssh_agent_version__=0.85.0\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            // `pi update` follows pi.dev, not npm's latest tag.
            final currentPackage =
                script.contains('https://pi.dev/api/latest-version') &&
                !script.replaceAll(RegExp("'+"), "'").contains('npm view');
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:pi\n'
              '__monkeyssh_agent_source__=npm global\n'
              '__monkeyssh_agent_installed__=0.85.0\n'
              '__monkeyssh_agent_latest__=${currentPackage ? '0.85.1' : '0.73.1'}\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });
          final service = _unlockedManagementService(_MockDiscovery());
          final runtime = batched
              ? (await service.checkForUpdates(session))
                    .singleWhere((runtime) => runtime.definition.id == 'cli:pi')
              : await service.inspect(session, definition);

          expect(runtime.status, AgentRuntimeStatus.updateAvailable);
          expect(runtime.hasUpdate, isTrue);
          expect(runtime.installedVersion, '0.85.0');
          expect(runtime.latestVersion, '0.85.1');
          expect(runtime.detectionSource, 'npm global');
          expect(runtime.managedByPackageManager, isTrue);
          expect(commands, hasLength(2));
          expect(commands.last, contains("'$package@'"));
          expect(commands.last, isNot(contains('@mariozechner/')));
        });
      }
    }
  });

  group('consistent update detection', () {
    for (final windows in [false, true]) {
      for (final mode in ['inspect', 'refresh', 'background']) {
        test('all runtimes detect updates, $mode, windows=$windows', () async {
          final client = MockSshClient();
          final discovery = _MockDiscovery();
          final session = _remoteSession(client);
          when(() => client.remoteVersion).thenReturn(
            windows ? 'SSH-2.0-OpenSSH_for_Windows_9.5' : 'SSH-2.0-OpenSSH_9.9',
          );
          when(() => discovery.invalidateSession(session)).thenReturn(null);
          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
            invocation,
          ) async {
            final command = invocation.positionalArguments.first as String;
            final script = windows ? decodeEncodedPowerShell(command) : command;
            final output = StringBuffer();
            final probe = script.contains('__monkeyssh_agent_path__');
            for (final definition in agentRuntimeDefinitions) {
              if (!script.contains(definition.id)) continue;
              output.writeln('__monkeyssh_agent_runtime__=${definition.id}');
              if (probe) {
                output.writeln(
                  '__monkeyssh_agent_path__=/bin/${definition.executableNames.first}',
                );
                if (definition.kind == AgentRuntimeKind.cli) {
                  output.writeln('__monkeyssh_agent_version__=1.0.0');
                }
              } else {
                output
                  ..writeln('__monkeyssh_agent_source__=npm global')
                  ..writeln('__monkeyssh_agent_installed__=1.0.0')
                  ..writeln('__monkeyssh_agent_latest__=1.1.0');
              }
              output.writeln('__monkeyssh_agent_runtime_end__');
            }
            return _execOutput(output.toString());
          });
          final service = _unlockedManagementService(discovery);
          final runtimes = switch (mode) {
            'inspect' => [
              for (final definition in agentRuntimeDefinitions)
                await service.inspect(session, definition),
            ],
            'refresh' => await service.refreshAll(session),
            _ => await service.checkForUpdates(session),
          };
          expect(runtimes, hasLength(agentRuntimeDefinitions.length));
          for (final runtime in runtimes) {
            if (runtime.definition.deprecated) {
              expect(
                runtime.status,
                AgentRuntimeStatus.installed,
                reason: runtime.definition.id,
              );
              expect(
                runtime.installedVersion,
                '1.0.0',
                reason: runtime.definition.id,
              );
              expect(
                runtime.latestVersion,
                isNull,
                reason: runtime.definition.id,
              );
              expect(
                runtime.message,
                runtime.definition.deprecationMessage,
                reason: runtime.definition.id,
              );
              continue;
            }
            expect(
              runtime.status,
              AgentRuntimeStatus.updateAvailable,
              reason: runtime.definition.id,
            );
            expect(
              runtime.installedVersion,
              '1.0.0',
              reason: runtime.definition.id,
            );
            expect(
              runtime.latestVersion,
              '1.1.0',
              reason: runtime.definition.id,
            );
          }
          if (mode != 'inspect') {
            final cached = await service.checkForUpdates(session);
            expect(
              cached.map((runtime) => runtime.definition.id),
              agentRuntimeDefinitions.map((definition) => definition.id),
            );
          }
        });
      }
    }

    test(
      'shared adapters use the same package and release source as their CLI',
      () {
        for (final adapter in agentAcpRuntimeDefinitions.where(
          (d) => d.sharesCliInstallation,
        )) {
          final cli = agentCliRuntimeDefinitions.singleWhere(
            (d) => d.tool == adapter.tool,
          );
          expect(adapter.packageName, cli.packageName, reason: adapter.id);
          expect(adapter.registry, cli.registry, reason: adapter.id);
          expect(
            adapter.executableNames,
            cli.executableNames,
            reason: adapter.id,
          );
        }
      },
    );
  });

  test('POSIX metadata reads all registries and official releases without launching adapters', () async {
    final root = await Directory.systemTemp.createTemp(
      'monkeyssh-metadata-test-',
    );
    addTearDown(() => root.delete(recursive: true));
    final bin = Directory('${root.path}/bin')..createSync();
    final npmPackages = agentRuntimeDefinitions
        .where((d) => d.registry == AgentPackageRegistry.npm)
        .map((d) => d.packageName!)
        .toSet();
    final npm = File('${bin.path}/npm')
      ..writeAsStringSync(
        '#!/bin/sh\ncase "\$1" in\n'
        'list) cat <<\'PACKAGES\'\n${npmPackages.map((p) => "├── $p@1.0.0").join('\n')}\nPACKAGES\n;;\n'
        'view) echo 1.1.0;;\n*) exit 1;;\nesac\n',
      );
    final pipx = File('${bin.path}/pipx')
      ..writeAsStringSync('#!/bin/sh\necho "hermes-agent 0.19.0"\n');
    final brew = File('${bin.path}/brew')
      ..writeAsStringSync('#!/bin/sh\nexit 1\n');
    final curl = File('${bin.path}/curl')
      ..writeAsStringSync(r'''
#!/bin/sh
case "$*" in
  *antigravity*/manifests/*) echo '{"version":"1.1.28","url":"https://example.test/1.1.28"}';;
  *api.github.com/repos/NousResearch/hermes-agent/releases/latest*) printf '{\n  "url": "https://api.github.com/x",\n  "tag_name": "v0.21.1",\n  "name": "Hermes Agent v0.21.1"\n}\n';;
  *x.ai/cli/unified/latest*) echo '2.0.13';;
  *pi.dev/api/latest-version*) echo '{"ok":true,"version":"1.3.0","packageName":"@earendil-works/pi-coding-agent"}';;
  *registry.npmjs.org/*/latest*) echo '{"version":"1.2.0"}';;
  *) exit 1;;
esac
''');
    await Process.run('chmod', [
      '+x',
      npm.path,
      pipx.path,
      brew.path,
      curl.path,
    ]);
    final script = File('${root.path}/metadata.sh')
      ..writeAsStringSync(
        buildAgentMetadataProbeCommand(agentRuntimeDefinitions, windows: false),
      );
    for (final shell in [
      'bash',
      if (File('/bin/zsh').existsSync()) '/bin/zsh',
    ]) {
      final result = await Process.run(
        shell,
        [script.path],
        environment: {
          'HOME': root.path,
          'PATH': '${bin.path}:/usr/bin:/bin',
          ...hostScriptShell,
        },
        includeParentEnvironment: false,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final snapshots = parseAgentMetadataProbeOutput(result.stdout as String);
      expect(snapshots, hasLength(agentRuntimeDefinitions.length));
      for (final definition in agentRuntimeDefinitions.where(
        (d) => d.registry == AgentPackageRegistry.npm,
      )) {
        expect(
          snapshots[definition.id]?.installedVersionOutput,
          '1.0.0',
          reason: definition.id,
        );
        if (definition.officialVersionLookup != null) continue;
        // Without a custom npm registry, direct registry HTTP runs first.
        expect(
          parseAgentVersion(
            snapshots[definition.id]?.latestVersionOutput ?? '',
          ),
          '1.2.0',
          reason: definition.id,
        );
      }
      for (final entry in {
        'cli:antigravity': '1.1.28',
        'cli:hermes': '0.21.1',
        'cli:grok': '2.0.13',
        'cli:pi': '1.3.0',
      }.entries) {
        expect(
          parseAgentVersion(snapshots[entry.key]?.latestVersionOutput ?? ''),
          entry.value,
          reason: '$shell: ${entry.key}',
        );
      }
      expect(
        snapshots['cli:cursor']?.latestVersionOutput,
        isNull,
        reason: '$shell: deprecated cli:cursor skips latest-version checks',
      );
    }
    // A custom npm registry prefers `npm view` over direct registry.npmjs.org.
    final customRegistry = await Process.run(
      'bash',
      [script.path],
      environment: {
        'HOME': root.path,
        'PATH': '${bin.path}:/usr/bin:/bin',
        'NPM_CONFIG_REGISTRY': 'https://npm.internal.example',
        ...hostScriptShell,
      },
      includeParentEnvironment: false,
    );
    final customRegistrySnapshots = parseAgentMetadataProbeOutput(
      customRegistry.stdout as String,
    );
    for (final definition in agentRuntimeDefinitions.where(
      (d) =>
          d.registry == AgentPackageRegistry.npm &&
          d.officialVersionLookup == null,
    )) {
      expect(
        customRegistrySnapshots[definition.id]?.latestVersionOutput,
        '1.1.0',
        reason: definition.id,
      );
    }
    // When direct HTTP is unavailable, npm view still answers.
    curl.writeAsStringSync('#!/bin/sh\nexit 22\n');
    final npmFallback = await Process.run(
      'bash',
      [script.path],
      environment: {
        'HOME': root.path,
        'PATH': '${bin.path}:/usr/bin:/bin',
        ...hostScriptShell,
      },
      includeParentEnvironment: false,
    );
    final npmFallbackSnapshots = parseAgentMetadataProbeOutput(
      npmFallback.stdout as String,
    );
    for (final definition in agentRuntimeDefinitions.where(
      (d) =>
          d.registry == AgentPackageRegistry.npm &&
          d.officialVersionLookup == null,
    )) {
      expect(
        npmFallbackSnapshots[definition.id]?.latestVersionOutput,
        '1.1.0',
        reason: definition.id,
      );
    }
    // Offline HTTP with no working npm must not invent a latest version.
    npm.writeAsStringSync('#!/bin/sh\nexit 1\n');
    final offline = await Process.run(
      'bash',
      [script.path],
      environment: {
        'HOME': root.path,
        'PATH': '${bin.path}:/usr/bin:/bin',
        ...hostScriptShell,
      },
      includeParentEnvironment: false,
    );
    final offlineSnapshots = parseAgentMetadataProbeOutput(
      offline.stdout as String,
    );
    expect(offlineSnapshots, hasLength(agentRuntimeDefinitions.length));
    for (final snapshot in offlineSnapshots.values) {
      expect(snapshot.latestVersionOutput, isNull);
    }
  }, skip: Platform.isWindows);

  test('POSIX metadata reports a Pi installer launcher ahead of a leftover npm package', () async {
    final root = await Directory.systemTemp.createTemp('monkeyssh-pi-layout-');
    addTearDown(() => root.delete(recursive: true));
    // The probe's login PATH puts ~/.cargo/bin ahead of the system
    // directories, so these fakes win over a host's real npm and curl; ~/bin
    // stays free for the symlinked-directory case below.
    final bin = Directory('${root.path}/.cargo/bin')
      ..createSync(recursive: true);
    final definition = agentCliRuntimeDefinitions.singleWhere(
      (d) => d.id == 'cli:pi',
    );
    File('${bin.path}/npm').writeAsStringSync(
      '#!/bin/sh\n[ "\$1" = list ] && echo "├── ${definition.packageName}@1.0.0"\n',
    );
    File(
      '${bin.path}/curl',
    ).writeAsStringSync('#!/bin/sh\necho \'{"ok":true,"version":"9.8.7"}\'\n');
    // Shadow host brew/bun so the login PATH prefix never invokes real host
    // package managers during this offline fixture test.
    File('${bin.path}/brew').writeAsStringSync('#!/bin/sh\nexit 1\n');
    File('${bin.path}/bun').writeAsStringSync('#!/bin/sh\nexit 1\n');
    // The installer's layout: ~/.local/bin/pi -> ../../.pi/agent/bin/pi.
    final agent = Directory('${root.path}/.pi/agent');
    Directory('${agent.path}/bin').createSync(recursive: true);
    Directory('${agent.path}/install').createSync();
    File('${agent.path}/bin/pi').writeAsStringSync('#!/bin/sh\necho 1.4.0\n');
    final marker = File('${agent.path}/install/managed-install.json')
      ..writeAsStringSync('{"kind":"pi-managed-install","schemaVersion":1}');
    Directory('${root.path}/.local/bin').createSync(recursive: true);
    Link('${root.path}/.local/bin/pi').createSync('../../.pi/agent/bin/pi');
    await Process.run('chmod', [
      '+x',
      '${bin.path}/npm',
      '${bin.path}/curl',
      '${bin.path}/brew',
      '${bin.path}/bun',
      '${agent.path}/bin/pi',
    ]);
    final script = File('${root.path}/metadata.sh')
      ..writeAsStringSync(
        buildAgentMetadataProbeCommand([definition], windows: false),
      );
    Future<AgentMetadataSnapshot?> probe(String shell) async {
      final result = await Process.run(
        shell,
        [script.path],
        environment: {
          'HOME': root.path,
          'PATH': '${bin.path}:/usr/bin:/bin',
          ...hostScriptShell,
        },
        includeParentEnvironment: false,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return parseAgentMetadataProbeOutput(
        result.stdout as String,
      )[definition.id];
    }

    for (final shell in [
      'bash',
      if (File('/bin/zsh').existsSync()) '/bin/zsh',
    ]) {
      final managed = await probe(shell);
      expect(managed?.detectionSource, 'Pi installer', reason: shell);
      expect(managed?.installedVersionOutput, isNull, reason: shell);
      expect(parseAgentVersion(managed?.latestVersionOutput ?? ''), '9.8.7');
    }
    // A symlinked bin directory: ~/bin -> .pi/agent/bin.
    Link('${root.path}/.local/bin/pi').deleteSync();
    Link('${root.path}/bin').createSync('.pi/agent/bin');
    for (final shell in [
      'bash',
      if (File('/bin/zsh').existsSync()) '/bin/zsh',
      if (File('/bin/dash').existsSync()) '/bin/dash',
    ]) {
      expect(
        (await probe(shell))?.detectionSource,
        'Pi installer',
        reason: shell,
      );
    }
    // Without the installer's marker, the same launcher is an npm package.
    marker.deleteSync();
    final npm = await probe('bash');
    expect(npm?.detectionSource, 'npm global');
    expect(npm?.installedVersionOutput, '1.0.0');
  }, skip: Platform.isWindows);

  test(
    'POSIX metadata reports Homebrew only for a copy in the formula keg',
    () async {
      final root = await Directory.systemTemp.createTemp('monkeyssh-brew-keg-');
      addTearDown(() => root.delete(recursive: true));
      // ~/.cargo/bin comes ahead of the host's real Homebrew in the login PATH.
      final bin = Directory('${root.path}/.cargo/bin')
        ..createSync(recursive: true);
      final definition = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:hermes',
      );
      File('${bin.path}/brew').writeAsStringSync(
        '#!/bin/sh\n[ "\$1 \$2" = "list --versions" ] && echo "hermes-agent 0.22.4"\n',
      );
      File('${bin.path}/pipx').writeAsStringSync('#!/bin/sh\nexit 1\n');
      File('${bin.path}/curl')
          .writeAsStringSync('#!/bin/sh\necho \'{"tag_name": "v0.22.6"}\'\n');
      final keg = Directory('${root.path}/brew/Cellar/hermes-agent/0.22.4/bin')
        ..createSync(recursive: true);
      File('${keg.path}/hermes').writeAsStringSync('#!/bin/sh\nexit 0\n');
      final local = Directory('${root.path}/.local/bin')
        ..createSync(recursive: true);
      final launcher = Link('${local.path}/hermes')
        ..createSync('../../brew/Cellar/hermes-agent/0.22.4/bin/hermes');
      await Process.run('chmod', [
        '+x',
        '${bin.path}/brew',
        '${bin.path}/pipx',
        '${bin.path}/curl',
        '${keg.path}/hermes',
      ]);
      final script = File('${root.path}/metadata.sh')
        ..writeAsStringSync(
          buildAgentMetadataProbeCommand([definition], windows: false),
        );
      Future<AgentMetadataSnapshot?> probe(String shell) async {
        final result = await Process.run(
          shell,
          [script.path],
          environment: {
            'HOME': root.path,
            'PATH': '${bin.path}:/usr/bin:/bin',
            ...hostScriptShell,
          },
          includeParentEnvironment: false,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return parseAgentMetadataProbeOutput(
          result.stdout as String,
        )[definition.id];
      }

      for (final shell in [
        'bash',
        if (File('/bin/zsh').existsSync()) '/bin/zsh',
        if (File('/bin/dash').existsSync()) '/bin/dash',
      ]) {
        final brewed = await probe(shell);
        expect(brewed?.detectionSource, 'Homebrew', reason: shell);
        expect(brewed?.installedVersionOutput, '0.22.4', reason: shell);
      }
      // A cask links its binary from the Caskroom instead (Muse ships as one).
      final cask = Directory('${root.path}/brew/Caskroom/hermes-agent/0.22.4')
        ..createSync(recursive: true);
      File('${cask.path}/hermes').writeAsStringSync('#!/bin/sh\nexit 0\n');
      await Process.run('chmod', ['+x', '${cask.path}/hermes']);
      launcher
        ..deleteSync()
        ..createSync('../../brew/Caskroom/hermes-agent/0.22.4/hermes');
      expect((await probe('bash'))?.detectionSource, 'Homebrew');
      // Homebrew still lists the formula, but another copy runs: it must not
      // be upgraded through brew.
      launcher.deleteSync();
      File('${local.path}/hermes')
        ..writeAsStringSync('#!/bin/sh\nexit 0\n')
        ..createSync();
      await Process.run('chmod', ['+x', '${local.path}/hermes']);
      final other = await probe('bash');
      expect(other?.detectionSource, isNull);
      expect(other?.installedVersionOutput, isNull);
    },
    skip: Platform.isWindows,
  );

  test('the Pi installer sees the user own PATH', () async {
    final definition = agentCliRuntimeDefinitions.singleWhere(
      (d) => d.id == 'cli:pi',
    );
    final root = await Directory.systemTemp.createTemp('monkeyssh-pi-path-');
    addTearDown(() => root.delete(recursive: true));
    final home = '${root.path}/home';
    final fakes = Directory('${root.path}/fakes')..createSync();
    // The installer links `pi` into ~/.local/bin when that is on PATH, as
    // pi.dev's does, records the PATH it saw and exits 3.
    File('${fakes.path}/curl').writeAsStringSync(r'''
#!/bin/sh
while [ "$#" -gt 0 ]; do
  [ "$1" = -o ] && out=$2
  shift
done
cat > "$out" <<'EOF'
printf '%s' "$PATH" > "$HOME/installer-path"
case ":$PATH:" in *":$HOME/.local/bin:"*) : > "$HOME/.local/bin/pi" ;; esac
exit 3
EOF
''');
    // Homebrew's bin is writable; a system-wide one is not, and one that
    // already holds a `pi` (here a dangling link) is taken.
    final brew = Directory('${root.path}/brew')..createSync();
    final systemBrew = Directory('${root.path}/system-brew')..createSync();
    final takenBrew = Directory('${root.path}/taken-brew')..createSync();
    for (final dir in [brew, systemBrew, takenBrew]) {
      File('${dir.path}/brew').writeAsStringSync('#!/bin/sh\nexit 0\n');
    }
    Link('${takenBrew.path}/pi').createSync('${root.path}/gone/pi');
    await Process.run('chmod', [
      '+x',
      '${fakes.path}/curl',
      '${brew.path}/brew',
      '${systemBrew.path}/brew',
      '${takenBrew.path}/brew',
    ]);
    await Process.run('chmod', ['555', systemBrew.path]);
    addTearDown(() => Process.run('chmod', ['755', systemBrew.path]));
    final command = buildAgentInstallCommand(
      definition,
      windows: false,
      update: false,
    )!;
    // With the app's own PATH, a real curl ahead of the fake would fetch and
    // run the real installer, so stop before running anything.
    expect(command, isNot(contains(r'$HOME/.grok/bin')));
    final script = File('${root.path}/install.sh')..writeAsStringSync(command);
    final isolatedZsh = await createIsolatedZsh(fakes);
    const hostBrewScan =
        'for d in /opt/homebrew/bin /usr/local/bin; do '
        r'[ -x "$d/brew" ] && [ -w "$d" ] && [ ! -e "$d/pi" ] && '
        r'[ ! -L "$d/pi" ] && echo 1; done';
    final hostHomebrew = (await Process.run('sh', [
      '-c',
      hostBrewScan,
    ])).stdout.toString().isNotEmpty;
    Future<List<String>> install(
      String shell, {
      required List<Directory> brewDirs,
      String profile = '',
    }) async {
      if (Directory(home).existsSync()) {
        Directory(home).deleteSync(recursive: true);
      }
      Directory(home).createSync();
      File('$home/.profile').writeAsStringSync(profile);
      final result = await Process.run(
        shell,
        [script.path],
        environment: {
          'HOME': home,
          // The real zsh would put /usr/bin, and so the real curl, first.
          'SHELL': shell == '/bin/zsh' ? isolatedZsh : shell,
          'PATH': [
            ...brewDirs.map((dir) => dir.path),
            fakes.path,
            '/usr/bin',
            '/bin',
          ].join(':'),
        },
        includeParentEnvironment: false,
      );
      expect(result.exitCode, 3, reason: '$shell ${result.stderr}');
      return File('$home/installer-path').readAsStringSync().split(':');
    }

    for (final shell in [
      'bash',
      if (File('/bin/zsh').existsSync()) '/bin/zsh',
      if (File('/bin/dash').existsSync()) '/bin/dash',
    ]) {
      // With Homebrew and a profile that never adds ~/.local/bin, the
      // installer must not see the directories the app adds for its own
      // probes, and the empty ~/.local/bin made for the profiles is gone.
      final brewed = await install(shell, brewDirs: [systemBrew, brew]);
      expect(brewed, isNot(contains('$home/.local/bin')), reason: shell);
      expect(brewed, isNot(contains('$home/bin')), reason: shell);
      expect(brewed.first, systemBrew.path, reason: shell);
      expect(brewed, contains('/opt/homebrew/bin'), reason: shell);
      expect(Directory('$home/.local/bin').existsSync(), isFalse);
      // Debian and Ubuntu add ~/.local/bin once it exists, so `pi` goes there.
      final debian = await install(
        shell,
        brewDirs: [brew],
        profile:
            r'if [ -d "$HOME/.local/bin" ]; then '
            r'PATH="$HOME/.local/bin:$PATH"; fi'
            '\n',
      );
      expect(debian.first, '$home/.local/bin', reason: shell);
      expect(File('$home/.local/bin/pi').existsSync(), isTrue, reason: shell);
      // Without a Homebrew bin the installer would take, ~/.local/bin comes
      // last, so `pi` goes where the app finds it, not into ~/.pi/agent/bin.
      // A real Homebrew in the system directories at the end of PATH is one
      // the installer would take, so the host decides which result is right.
      for (final unusable in [systemBrew, takenBrew]) {
        final unbrewed = await install(shell, brewDirs: [unusable]);
        expect(
          unbrewed.last == '$home/.local/bin',
          !hostHomebrew,
          reason: '$shell ${unusable.path}',
        );
        expect(
          File('$home/.local/bin/pi').existsSync(),
          !hostHomebrew,
          reason: shell,
        );
      }
    }
  }, skip: Platform.isWindows);

  test('Windows metadata checks the Pi installer layout before npm', () {
    final definition = agentCliRuntimeDefinitions.singleWhere(
      (d) => d.id == 'cli:pi',
    );
    final script = decodeEncodedPowerShell(
      buildAgentMetadataProbeCommand([definition], windows: true),
    );
    final layout = script.indexOf(r"'install\managed-install.json'");
    expect(layout, greaterThan(0));
    expect(script, contains("'__monkeyssh_agent_source__=Pi installer'"));
    expect(script.indexOf(r'if(!$__flManaged){'), greaterThan(layout));
    expect(script, contains('https://pi.dev/api/latest-version'));
    expect(script, isNot(contains('npm view')));
  });

  test('reads ACP package versions without starting servers and handles a locked Cursor keychain', () async {
    final root = await Directory.systemTemp.createTemp(
      'monkeyssh-adapter-version-',
    );
    addTearDown(() => root.delete(recursive: true));
    final bin = Directory('${root.path}/bin')..createSync();
    final node = await Process.run('which', ['node']);
    expect(
      node.exitCode,
      0,
      reason: 'Node is required to validate npm launcher metadata',
    );
    Link('${bin.path}/node').createSync((node.stdout as String).trim());
    final definitions = [
      ...agentStandaloneAcpRuntimeDefinitions,
      agentCliRuntimeDefinitions.singleWhere((d) => d.id == 'cli:cursor'),
    ];
    final sentinel = File('${root.path}/adapter-started');
    for (final definition in agentStandaloneAcpRuntimeDefinitions) {
      final package = Directory(
        '${root.path}/packages/${definition.packageName}',
      )..createSync(recursive: true);
      File('${package.path}/package.json').writeAsStringSync(
        jsonEncode({'name': definition.packageName, 'version': '1.2.3'}),
      );
      final dist = Directory('${package.path}/dist')..createSync();
      final launcher = File('${dist.path}/index.js')
        ..writeAsStringSync('#!/bin/sh\ntouch "${sentinel.path}"\n');
      await Process.run('chmod', ['+x', launcher.path]);
      Link('${bin.path}/${definition.executableNames.first}')
          .createSync(launcher.path);
    }
    final cursorDir = Directory(
      '${root.path}/.local/share/cursor-agent/versions/2026.09.02-c22c1a3',
    )..createSync(recursive: true);
    final cursor = File('${cursorDir.path}/cursor-agent')
      ..writeAsStringSync(
        '#!/bin/sh\necho "login keychain is locked" >&2\nexit 1\n',
      );
    await Process.run('chmod', ['+x', cursor.path]);
    Link('${bin.path}/cursor-agent').createSync(cursor.path);
    final probe = File('${root.path}/probe.sh')
      ..writeAsStringSync(
        buildAgentBatchProbeCommand(definitions, windows: false),
      );
    for (final shell in [
      'bash',
      if (File('/bin/zsh').existsSync()) '/bin/zsh',
    ]) {
      final result = await Process.run(
        shell,
        [probe.path],
        environment: {
          'HOME': root.path,
          'PATH': '${bin.path}:/usr/bin:/bin',
          ...hostScriptShell,
        },
        includeParentEnvironment: false,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final snapshots = parseAgentBatchProbeOutput(result.stdout as String);
      for (final definition in agentStandaloneAcpRuntimeDefinitions) {
        expect(
          snapshots[definition.id]?.versionOutput,
          '1.2.3',
          reason: '$shell: ${definition.id}',
        );
      }
      expect(snapshots['cli:cursor']?.versionOutput, '2026.09.02-c22c1a3');
      expect(sentinel.existsSync(), isFalse);
    }
  }, skip: Platform.isWindows);

  test('detects Cursor Agent when only the agent alternate executable is installed', () async {
    final cursorCli = agentCliRuntimeDefinitions.singleWhere(
      (d) => d.id == 'cli:cursor',
    );
    final windowsScript = decodeEncodedPowerShell(
      buildAgentBatchProbeCommand([cursorCli], windows: true),
    );
    expect(windowsScript, contains("''cursor-agent'',''agent''"));

    if (Platform.isWindows) return;

    final root = await Directory.systemTemp.createTemp('cursor-agent-only-');
    addTearDown(() => root.delete(recursive: true));
    final bin = Directory('${root.path}/bin')..createSync();
    final agentBin = File('${bin.path}/agent')
      ..writeAsStringSync('#!/bin/sh\necho "2026.09.10-abcdef0"\n');
    await Process.run('chmod', ['+x', agentBin.path]);
    final probe = File('${root.path}/probe.sh')
      ..writeAsStringSync(
        buildAgentBatchProbeCommand([cursorCli], windows: false),
      );
    final result = await Process.run(
      'bash',
      [probe.path],
      environment: {
        'HOME': root.path,
        'PATH': '${bin.path}:/usr/bin:/bin',
        ...hostScriptShell,
      },
      includeParentEnvironment: false,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    final snapshots = parseAgentBatchProbeOutput(result.stdout as String);
    expect(snapshots['cli:cursor']?.executablePath, '${bin.path}/agent');
    expect(snapshots['cli:cursor']?.versionOutput, '2026.09.10-abcdef0');
  });

  test('continues PATH search past Grok aliases when genuine Cursor coexists later on PATH', () async {
    final grokCli = agentCliRuntimeDefinitions.singleWhere(
      (d) => d.id == 'cli:grok',
    );
    final cursorCli = agentCliRuntimeDefinitions.singleWhere(
      (d) => d.id == 'cli:cursor',
    );
    final windowsScript = decodeEncodedPowerShell(
      buildAgentBatchProbeCommand([cursorCli], windows: true),
    );
    expect(
      windowsScript,
      contains(
        r'Get-Command -Name $__flName -All -CommandType Application,ExternalScript',
      ),
    );

    if (Platform.isWindows) return;

    final root = await Directory.systemTemp.createTemp('grok-cursor-coexist-');
    addTearDown(() => root.delete(recursive: true));
    final grokBin = Directory('${root.path}/.grok/bin')
      ..createSync(recursive: true);
    final localBin = Directory('${root.path}/.local/bin')
      ..createSync(recursive: true);
    final agentHost = File('${grokBin.path}/agent-host')
      ..writeAsStringSync('#!/bin/sh\necho "grok 2.0.13"\n');
    await Process.run('chmod', ['+x', agentHost.path]);
    Link('${grokBin.path}/grok').createSync(agentHost.path);
    Link('${grokBin.path}/cursor-agent').createSync(agentHost.path);
    Link('${grokBin.path}/agent').createSync(agentHost.path);

    final realCursor = File('${localBin.path}/cursor-agent')
      ..writeAsStringSync('#!/bin/sh\necho "2026.09.12-feedbee"\n');
    await Process.run('chmod', ['+x', realCursor.path]);

    final probe = File('${root.path}/probe.sh')
      ..writeAsStringSync(
        buildAgentBatchProbeCommand([grokCli, cursorCli], windows: false),
      );
    final result = await Process.run(
      'bash',
      [probe.path],
      environment: {
        'HOME': root.path,
        'PATH': '${grokBin.path}:${localBin.path}:/usr/bin:/bin',
        ...hostScriptShell,
      },
      includeParentEnvironment: false,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    final snapshots = parseAgentBatchProbeOutput(result.stdout as String);
    expect(snapshots['cli:grok']?.executablePath, '${grokBin.path}/grok');
    expect(snapshots['cli:grok']?.versionOutput, 'grok 2.0.13');
    expect(
      snapshots['cli:cursor']?.executablePath,
      '${localBin.path}/cursor-agent',
    );
    expect(snapshots['cli:cursor']?.versionOutput, '2026.09.12-feedbee');

    // Also verify fallback to a later genuine `agent` executable when Grok
    // provides both `cursor-agent` and `agent` aliases earlier on PATH.
    realCursor.deleteSync();
    final realAgent = File('${localBin.path}/agent')
      ..writeAsStringSync('#!/bin/sh\necho "2026.09.14-cafebabe"\n');
    await Process.run('chmod', ['+x', realAgent.path]);
    final agentOnlyResult = await Process.run(
      'bash',
      [probe.path],
      environment: {
        'HOME': root.path,
        'PATH': '${grokBin.path}:${localBin.path}:/usr/bin:/bin',
        ...hostScriptShell,
      },
      includeParentEnvironment: false,
    );
    expect(agentOnlyResult.exitCode, 0, reason: '${agentOnlyResult.stderr}');
    final agentOnlySnapshots = parseAgentBatchProbeOutput(
      agentOnlyResult.stdout as String,
    );
    expect(
      agentOnlySnapshots['cli:cursor']?.executablePath,
      '${localBin.path}/agent',
    );
    expect(
      agentOnlySnapshots['cli:cursor']?.versionOutput,
      '2026.09.14-cafebabe',
    );
  });

  group('buildAgentInstallCommand', () {
    test('Copilot installs with GitHub’s script or WinGet', () {
      final definition = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:copilot',
      );
      final posix = buildAgentInstallCommand(
        definition,
        windows: false,
        update: false,
      );
      expect(posix, contains('https://gh.io/copilot-install'));
      expect(posix, isNot(contains('npm install')));
      final windows = decodeEncodedPowerShell(
        buildAgentInstallCommand(definition, windows: true, update: false)!,
      );
      expect(windows, contains("winget install --id 'GitHub.Copilot' --exact"));
      expect(windows, contains('--disable-interactivity'));
      expect(windows, contains(r'exit $LASTEXITCODE'));
      expect(windows, isNot(contains('npm install')));
    });

    for (final windows in [false, true]) {
      test(
        'existing npm copies keep their updater and repair, windows=$windows',
        () {
          for (final id in [
            'cli:claude',
            'cli:codex',
            'cli:copilot',
            'cli:opencode',
          ]) {
            final definition = agentCliRuntimeDefinitions.singleWhere(
              (d) => d.id == id,
            );
            String command({bool repair = false, String? path}) {
              final result = buildAgentInstallCommand(
                definition,
                windows: windows,
                update: !repair,
                repair: repair,
                detectionSource: 'npm global',
                executablePath: path,
              )!;
              return windows ? decodeEncodedPowerShell(result) : result;
            }

            final executable = definition.executableNames.first;
            expect(
              command(path: executable),
              contains(
                "'$executable' '${definition.selfUpdateArguments.first}'",
              ),
              reason: id,
            );
            // Without a resolved launcher, keep using the known package owner.
            expect(command(), contains('npm install -g'), reason: id);
            expect(
              command(repair: true),
              contains("npm uninstall -g '${definition.packageName}'"),
              reason: id,
            );
          }
        },
      );

      test('enables lifecycle scripts for managed npm installs, windows=$windows', () {
        for (final definition in agentRuntimeDefinitions.where(
          (d) =>
              d.registry == AgentPackageRegistry.npm &&
              (windows
                  ? d.windowsInstallerUrl == null && d.wingetId == null
                  : d.posixInstallerUrl == null),
        )) {
          final command = buildAgentInstallCommand(
            definition,
            windows: windows,
            update: false,
          )!;
          final script = windows ? decodeEncodedPowerShell(command) : command;
          if (windows) {
            expect(script, contains(r'$PROFILE.CurrentUserAllHosts'));
            expect(script, contains("'${definition.packageName}@latest'"));
          } else {
            expect(script, contains(r'export PATH="$HOME/.opencode/bin'));
            expect(script, contains(r'"$SHELL" -lic'));
            expect(script, endsWith("'${definition.packageName}'@latest"));
          }
          // npm 12 runs a global package's install scripts only when named.
          expect(
            script,
            contains(
              "npm install -g --foreground-scripts --ignore-scripts=false '--allow-scripts=${definition.packageName}'",
            ),
            reason: definition.id,
          );
        }
      });
    }

    test('repair reinstalls broken managed packages', () {
      final openCode = agentCliRuntimeDefinitions.firstWhere(
        (definition) => definition.id == 'cli:opencode',
      );
      final posix = buildAgentInstallCommand(
        openCode,
        windows: false,
        update: false,
        repair: true,
      );
      expect(posix, contains("npm uninstall -g '@opencode/cli'"));
      expect(
        posix,
        endsWith(
          "npm install -g --foreground-scripts --ignore-scripts=false '--allow-scripts=@opencode/cli' '@opencode/cli'@latest",
        ),
      );

      final windows = decodeEncodedPowerShell(
        buildAgentInstallCommand(
          openCode,
          windows: true,
          update: false,
          repair: true,
        )!,
      );
      expect(windows, contains("npm uninstall -g '@opencode/cli'"));
      expect(
        windows,
        contains('npm install -g --foreground-scripts --ignore-scripts=false'),
      );

      final hermes = agentCliRuntimeDefinitions.firstWhere(
        (definition) => definition.id == 'cli:hermes',
      );
      // pipx reinstall keeps an older install's spec, so repair reinstalls
      // from the spec to add the `acp` extra.
      expect(
        buildAgentInstallCommand(
          hermes,
          windows: false,
          update: false,
          repair: true,
        ),
        allOf(
          contains("pipx install --force 'hermes-agent[acp]' ||"),
          isNot(contains('pipx reinstall')),
        ),
      );
      expect(
        decodeEncodedPowerShell(
          buildAgentInstallCommand(
            hermes,
            windows: true,
            update: false,
            repair: true,
          )!,
        ),
        contains("& pipx install --force 'hermes-agent[acp]';"),
      );
    });

    test('uses every supported CLI built-in updater', () {
      final cases = <(String, String, List<String>)>[
        ('cli:claude', '/opt/tools/claude', ['update']),
        ('cli:copilot', '/opt/tools/copilot', ['update']),
        ('cli:codex', '/opt/tools/codex', ['update']),
        ('cli:opencode', '/opt/tools/opencode', ['upgrade']),
        ('cli:antigravity', '/opt/tools/agy', ['update']),
        ('cli:pi', '/opt/tools/pi', ['update', '--self']),
        ('cli:hermes', '/opt/tools/hermes', ['update', '--yes']),
        ('cli:openclaw', '/opt/tools/openclaw', ['update', '--yes']),
        ('cli:grok', '/opt/tools/grok', ['update']),
      ];
      expect(
        cases,
        hasLength(
          agentCliRuntimeDefinitions.where((d) => d.supportsSelfUpdate).length,
        ),
      );

      for (final entry in cases) {
        final definition = agentCliRuntimeDefinitions.firstWhere(
          (runtime) => runtime.id == entry.$1,
        );
        expect(definition.selfUpdateArguments, entry.$3);
        final quotedArguments = entry.$3
            .map((argument) => "'$argument'")
            .join(' ');
        final installedVersion = entry.$1 == 'cli:grok' ? '2.0.13' : null;
        final posix = buildAgentInstallCommand(
          definition,
          windows: false,
          update: true,
          detectionSource: 'PATH',
          executablePath: entry.$2,
          installedVersion: installedVersion,
        );
        expect(posix, endsWith("'${entry.$2}' $quotedArguments"));

        final windows = buildAgentInstallCommand(
          definition,
          windows: true,
          update: true,
          detectionSource: 'PATH',
          executablePath: entry.$2,
          installedVersion: installedVersion,
        );
        final script = decodeEncodedPowerShell(windows!);
        expect(script, contains("& '${entry.$2}' $quotedArguments"));
        expect(script, isNot(contains('AGENT_CLI_CREDENTIAL_STORE')));
        expect(posix, isNot(contains('AGENT_CLI_CREDENTIAL_STORE')));
      }
    });

    test('Grok Build migrates 1.x through the unified installer and updates 2.x natively', () {
      final grok = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:grok',
      );
      expect(
        parseAgentVersion(
          'grok 2.0.13 (c886b8920efa, public 1.0.104) [unified]',
        ),
        '2.0.13',
      );

      final posixLegacyUpgrade = buildAgentInstallCommand(
        grok,
        windows: false,
        update: true,
        detectionSource: 'PATH',
        executablePath: '/Users/dev/.grok/bin/grok',
        installedVersion: '1.0.104',
      )!;
      expect(
        posixLegacyUpgrade,
        contains('https://x.ai/cli/unified/install.sh'),
      );
      expect(posixLegacyUpgrade, isNot(endsWith("'update'")));

      final windowsLegacyUpgrade = decodeEncodedPowerShell(
        buildAgentInstallCommand(
          grok,
          windows: true,
          update: true,
          detectionSource: 'PATH',
          executablePath: r'C:\Users\dev\.grok\bin\grok.exe',
          installedVersion: '1.0.104',
        )!,
      );
      expect(
        windowsLegacyUpgrade,
        contains('https://x.ai/cli/unified/install.ps1'),
      );

      final posixUnifiedUpdate = buildAgentInstallCommand(
        grok,
        windows: false,
        update: true,
        detectionSource: 'PATH',
        executablePath: '/Users/dev/.grok/bin/grok',
        installedVersion: '2.0.13',
      )!;
      expect(
        posixUnifiedUpdate,
        endsWith("'/Users/dev/.grok/bin/grok' 'update'"),
      );

      final windowsMetadata = decodeEncodedPowerShell(
        buildAgentMetadataProbeCommand([grok], windows: true),
      );
      expect(
        windowsMetadata,
        contains('https://x.ai/cli/unified/latest-windows'),
      );
    });

    test('deprecated Cursor Agent refuses managed install/update and rejects Grok Build 2.0 aliases', () async {
      final cursor = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:cursor',
      );
      expect(cursor.deprecated, isTrue);
      expect(cursor.supportsManagedInstall, isFalse);
      for (final windows in [false, true]) {
        for (final update in [false, true]) {
          expect(
            buildAgentInstallCommand(
              cursor,
              windows: windows,
              update: update,
              executablePath: '/opt/tools/cursor-agent',
            ),
            isNull,
          );
        }
      }

      if (!Platform.isWindows) {
        final root = await Directory.systemTemp.createTemp(
          'cursor-grok-alias-',
        );
        addTearDown(() => root.delete(recursive: true));
        final localBin = Directory('${root.path}/.local/bin')
          ..createSync(recursive: true);
        final grokBin = Directory('${root.path}/.grok/bin')
          ..createSync(recursive: true);
        final agentHost = File('${grokBin.path}/agent-host')
          ..writeAsStringSync(
            '#!/bin/sh\necho "grok 2.0.13 (c886b8920efa, public 1.0.104) [unified]"\n',
          );
        await Process.run('chmod', ['+x', agentHost.path]);
        Link('${grokBin.path}/grok').createSync(agentHost.path);
        Link('${localBin.path}/cursor-agent').createSync(agentHost.path);
        Link('${localBin.path}/agent').createSync(agentHost.path);

        final grok = agentCliRuntimeDefinitions.singleWhere(
          (d) => d.id == 'cli:grok',
        );
        final probeScript = buildAgentBatchProbeCommand([
          cursor,
          grok,
        ], windows: false);
        final result = await Process.run(
          'bash',
          ['-c', probeScript],
          environment: {
            'HOME': root.path,
            'PATH': '${localBin.path}:${grokBin.path}:/usr/bin:/bin',
            'SHELL': '/bin/bash',
          },
          includeParentEnvironment: false,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final snapshots = parseAgentBatchProbeOutput(result.stdout as String);
        expect(snapshots['cli:cursor']?.executablePath, isNull);
        expect(snapshots['cli:grok']?.executablePath, endsWith('/grok'));
        expect(
          parseAgentVersion(snapshots['cli:grok']?.versionOutput ?? ''),
          '2.0.13',
        );
      }
    });

    test('keeps Homebrew updates with the detected package manager', () {
      // Homebrew owns its copy's files, and `hermes update` refuses one, so
      // brew upgrades it even where the agent has its own updater.
      for (final (id, formula) in [
        ('cli:opencode', 'opencode-v2'),
        ('cli:hermes', 'hermes-agent'),
      ]) {
        final definition = agentCliRuntimeDefinitions.singleWhere(
          (runtime) => runtime.id == id,
        );
        for (final executablePath in [null, '/opt/homebrew/bin/agent']) {
          expect(
            buildAgentInstallCommand(
              definition,
              windows: false,
              update: true,
              detectionSource: 'Homebrew',
              executablePath: executablePath,
            ),
            endsWith("brew upgrade '$formula'"),
          );
        }
        expect(
          buildAgentInstallCommand(
            definition,
            windows: false,
            update: true,
            detectionSource: 'PATH',
            executablePath: '/home/dev/.local/bin/agent',
          ),
          isNot(contains('brew upgrade')),
        );
      }
    });

    test('OpenClaw installs with its installer and no onboarding', () {
      final definition = agentCliRuntimeDefinitions.singleWhere(
        (runtime) => runtime.id == 'cli:openclaw',
      );
      final posix = buildAgentInstallCommand(
        definition,
        windows: false,
        update: false,
      )!;
      expect(
        posix,
        contains(
          "OPENCLAW_NO_ONBOARD=1 OPENCLAW_NO_PROMPT=1 sh -c '__fl_file=",
        ),
      );
      expect(posix, contains('https://openclaw.ai/install.sh'));
      expect(posix, isNot(contains('npm install')));
      final windows = decodeEncodedPowerShell(
        buildAgentInstallCommand(definition, windows: true, update: false)!,
      );
      expect(
        windows,
        contains(
          r"$env:OPENCLAW_NO_ONBOARD='1';$env:OPENCLAW_NO_PROMPT='1';"
          r"$ErrorActionPreference='Stop';",
        ),
      );
      expect(windows, contains('https://openclaw.ai/install.ps1'));
      // npm installations keep their own repair and updater.
      expect(
        buildAgentInstallCommand(
          definition,
          windows: false,
          update: false,
          repair: true,
        ),
        allOf(contains('npm uninstall -g'), isNot(contains('openclaw.ai'))),
      );
      expect(
        buildAgentInstallCommand(
          definition,
          windows: false,
          update: true,
          detectionSource: 'npm global',
          executablePath: '/usr/local/bin/openclaw',
        ),
        endsWith("'/usr/local/bin/openclaw' 'update' '--yes'"),
      );
    });

    test('builds pipx commands with a Python fallback', () {
      const definition = AgentRuntimeDefinition(
        id: 'cli:test-pipx',
        label: 'Pipx agent',
        kind: AgentRuntimeKind.cli,
        executableNames: ['hermes'],
        registry: AgentPackageRegistry.pipx,
        packageName: 'hermes-agent',
        packageExtras: ['acp'],
      );
      // Installs carry the package's extras; pipx upgrade and reinstall take
      // the installed package name.
      final install = buildAgentInstallCommand(
        definition,
        windows: false,
        update: false,
      );
      expect(install, contains("pipx install 'hermes-agent[acp]'"));
      expect(
        install,
        contains("python3 -m pip install --user 'hermes-agent[acp]'"),
      );
      expect(
        buildAgentInstallCommand(definition, windows: false, update: true),
        allOf(
          contains("pipx upgrade 'hermes-agent' ||"),
          contains("pip install --user --upgrade 'hermes-agent[acp]'"),
        ),
      );
      final windows = decodeEncodedPowerShell(
        buildAgentInstallCommand(definition, windows: true, update: true)!,
      );
      expect(windows, contains("& pipx upgrade 'hermes-agent';"));
      expect(
        windows,
        contains("& py -m pip install --user --upgrade 'hermes-agent[acp]'"),
      );
      expect(
        decodeEncodedPowerShell(
          buildAgentInstallCommand(definition, windows: true, update: false)!,
        ),
        contains("& pipx install 'hermes-agent[acp]';"),
      );
    });

    test('Hermes installs with its installer and asks pipx copies to move', () {
      final definition = agentCliRuntimeDefinitions.singleWhere(
        (runtime) => runtime.id == 'cli:hermes',
      );
      expect(
        buildAgentInstallCommand(definition, windows: false, update: false),
        contains("'https://hermes-agent.nousresearch.com/install.sh'"),
      );
      expect(
        decodeEncodedPowerShell(
          buildAgentInstallCommand(definition, windows: true, update: false)!,
        ),
        contains("'https://hermes-agent.nousresearch.com/install.ps1'"),
      );
      for (final windows in [false, true]) {
        // `hermes update` keeps an installer checkout current...
        final update = buildAgentInstallCommand(
          definition,
          windows: windows,
          update: true,
          executablePath: '/home/dev/.local/bin/hermes',
          detectionSource: 'PATH',
        )!;
        expect(
          windows ? decodeEncodedPowerShell(update) : update,
          contains("'update' '--yes'"),
        );
        // ...but refuses a pipx installation, and PyPI stopped at 0.19.0.
        expect(
          buildAgentInstallCommand(
            definition,
            windows: windows,
            update: true,
            executablePath: '/home/dev/.local/bin/hermes',
            detectionSource: 'pipx',
            installedVersion: '0.19.0',
          ),
          isNull,
        );
        expect(
          buildAgentInstallCommand(
            definition,
            windows: windows,
            update: true,
            executablePath: '/home/dev/.local/bin/hermes',
            detectionSource: 'pip',
            installedVersion: '0.19.0',
          ),
          isNull,
        );
      }
    });

    test('quotes apostrophes safely for POSIX shells', () {
      const definition = AgentRuntimeDefinition(
        id: 'test',
        label: 'Test',
        kind: AgentRuntimeKind.cli,
        executableNames: ['test'],
        registry: AgentPackageRegistry.npm,
        packageName: "it's-agent",
      );
      expect(
        buildAgentInstallCommand(definition, windows: false, update: false),
        endsWith(
          r"npm install -g --foreground-scripts --ignore-scripts=false '--allow-scripts=it'\''s-agent' 'it'\''s-agent'@latest",
        ),
      );
    });

    test('does not guess an installer for unsupported packages', () {
      const definition = AgentRuntimeDefinition(
        id: 'cli:unknown',
        label: 'Unknown',
        kind: AgentRuntimeKind.cli,
        executableNames: ['unknown'],
      );
      expect(
        buildAgentInstallCommand(definition, windows: false, update: false),
        isNull,
      );
    });
  });

  group('AgentManagementService', () {
    test(
      'failed update results strip terminal controls across chunks',
      () async {
        final client = MockSshClient();
        final discovery = _MockDiscovery();
        final session = _remoteSession(client);
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
        final exec = _execOutput('', exitCode: 23);
        when(() => exec.stderr).thenAnswer(
          (_) => Stream.fromIterable([
            Uint8List.fromList(utf8.encode('\x1b[3')),
            Uint8List.fromList(
              utf8.encode('3mUpdate failed.\x1b[0m\n\x1b[2KTry again.\n'),
            ),
          ]),
        );
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => exec);
        when(() => discovery.invalidateSession(session)).thenReturn(null);
        final definition = agentCliRuntimeDefinitions.firstWhere(
          (d) => d.id == 'cli:grok',
        );
        final result = await _unlockedManagementService(discovery)
            .installOrUpdate(
              session,
              definition,
              update: true,
              current: AgentRuntimeInfo(
                definition: definition,
                status: AgentRuntimeStatus.updateAvailable,
                installedVersion: '2.0.13',
                executablePath: '/opt/tools/grok',
              ),
            );
        expect(result.succeeded, isFalse);
        expect(result.exitCode, 23);
        expect(result.output, 'Update failed.\nTry again.');
        verify(() => discovery.invalidateSession(session)).called(1);
      },
    );

    test('marks skipped postinstall installations as repairable', () async {
      final client = MockSshClient();
      final discovery = _MockDiscovery();
      final session = _remoteSession(client);
      final definition = agentCliRuntimeDefinitions.firstWhere(
        (runtime) => runtime.id == 'cli:opencode',
      );
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      var executeCount = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            executeCount += 1;
            if (executeCount == 1) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:opencode\n'
                '__monkeyssh_agent_path__=/usr/local/bin/opencode\n'
                '__monkeyssh_agent_repair__\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:opencode\n'
              '__monkeyssh_agent_source__=npm global\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });

      final runtime = await _unlockedManagementService(discovery)
          .inspect(session, definition);

      expect(runtime.status, AgentRuntimeStatus.needsRepair);
      expect(runtime.executablePath, '/usr/local/bin/opencode');
      expect(runtime.message, contains('Required setup scripts'));
    });

    test(
      'forced update checks bypass cache and share in-flight probes',
      () async {
        final client = MockSshClient();
        final session = _remoteSession(client);
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
        var calls = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              calls++;
              return _execOutput('');
            });
        final service = _unlockedManagementService(_MockDiscovery());
        await service.checkForUpdates(session);
        await service.checkForUpdates(session);
        expect(calls, 1);
        await Future.wait([
          service.checkForUpdates(session, forceRefresh: true),
          service.checkForUpdates(session, forceRefresh: true),
        ]);
        expect(calls, 2);
      },
    );

    test('evicts expired connections on lookup and insertion', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      var calls = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            calls++;
            return _execOutput('');
          });
      var now = DateTime.utc(2026);
      final service = AgentManagementService(
        _MockDiscovery(),
        canManageAgents: () async => true,
        now: () => now,
      );
      final older = _remoteSession(client, connectionId: 1);
      final current = _remoteSession(client, connectionId: 2);
      await service.checkForUpdates(older);
      now = now.add(const Duration(minutes: 1));
      await service.checkForUpdates(current);
      now = now.add(const Duration(minutes: 14));
      await service.checkForUpdates(current);
      expect(calls, 2);
      expect(service.cachedConnectionCount, 1);
      now = now.add(const Duration(minutes: 1));
      await service.refreshAll(older);
      expect(calls, 3);
      expect(service.cachedConnectionCount, 1);
    });

    test('bounds the cache and keeps the newest connection cached', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      var calls = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            calls++;
            return _execOutput('');
          });
      final service = _unlockedManagementService(_MockDiscovery());
      for (var id = 0; id < 33; id++) {
        await service.checkForUpdates(_remoteSession(client, connectionId: id));
      }
      expect(service.cachedConnectionCount, 32);
      await service.checkForUpdates(_remoteSession(client, connectionId: 32));
      expect(calls, 33);
      await service.checkForUpdates(_remoteSession(client, connectionId: 0));
      expect(calls, 34);
      expect(service.cachedConnectionCount, 32);
    });

    test('free access blocks every management operation before SSH', () async {
      final client = MockSshClient();
      final session = _remoteSession(client);
      final discovery = _MockDiscovery();
      var allowed = false;
      final service = AgentManagementService(
        discovery,
        canManageAgents: () async => allowed,
      );
      final definition = agentCliRuntimeDefinitions.first;
      expect(await service.checkForUpdates(session), isEmpty);
      expect(
        await service.checkForUpdates(session, forceRefresh: true),
        isEmpty,
      );
      expect(await service.refreshAll(session), isEmpty);
      expect(
        (await service.inspect(session, definition)).status,
        AgentRuntimeStatus.unavailable,
      );
      for (final update in [false, true]) {
        expect(
          (await service.installOrUpdate(
            session,
            definition,
            update: update,
          )).succeeded,
          isFalse,
        );
      }
      final repair = await service.installOrUpdate(
        session,
        definition,
        update: false,
        current: AgentRuntimeInfo(
          definition: definition,
          status: AgentRuntimeStatus.needsRepair,
        ),
      );
      expect(repair.succeeded, isFalse);
      verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
      verifyNever(() => discovery.invalidateSession(session));
      // Revoked access must not return cached Pro results or issue new probes.
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => _execOutput(''));
      allowed = true;
      expect(await service.checkForUpdates(session), isNotEmpty);
      clearInteractions(client);
      allowed = false;
      expect(await service.checkForUpdates(session), isEmpty);
      expect(await service.refreshAll(session), isEmpty);
      verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
    });

    test(
      'automatic update checks include CLIs and standalone adapters',
      () async {
        final client = MockSshClient();
        final discovery = _MockDiscovery();
        final session = _remoteSession(client);
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
        var executeCount = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              executeCount += 1;
              final output = StringBuffer();
              for (final definition in agentCliRuntimeDefinitions) {
                output
                  ..writeln('__monkeyssh_agent_runtime__=${definition.id}')
                  ..writeln('__monkeyssh_agent_runtime_end__');
              }
              return _execOutput(output.toString());
            });

        final runtimes = await _unlockedManagementService(discovery)
            .checkForUpdates(session);

        expect(
          runtimes.map((runtime) => runtime.definition.id),
          agentRuntimeDefinitions.map((definition) => definition.id),
        );
        expect(executeCount, 1);
      },
    );

    test('refresh probes all runtimes through one SSH channel', () async {
      final client = MockSshClient();
      final discovery = _MockDiscovery();
      final session = _remoteSession(client);
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(() => discovery.invalidateSession(session)).thenReturn(null);
      var executeCount = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            executeCount += 1;
            final output = StringBuffer();
            for (final definition in [
              ...agentCliRuntimeDefinitions,
              ...agentStandaloneAcpRuntimeDefinitions,
            ]) {
              output
                ..writeln('__monkeyssh_agent_runtime__=${definition.id}')
                ..writeln('__monkeyssh_agent_runtime_end__');
            }
            return _execOutput(output.toString());
          });

      final runtimes = await _unlockedManagementService(discovery)
          .refreshAll(session);

      expect(runtimes, hasLength(agentRuntimeDefinitions.length));
      expect(
        runtimes,
        everyElement(
          isA<AgentRuntimeInfo>().having(
            (runtime) => runtime.status,
            'status',
            AgentRuntimeStatus.notInstalled,
          ),
        ),
      );
      expect(executeCount, 1);
    });

    test(
      'refresh batches installed metadata into a second SSH channel',
      () async {
        final client = MockSshClient();
        final discovery = _MockDiscovery();
        final session = _remoteSession(client);
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
        when(() => discovery.invalidateSession(session)).thenReturn(null);
        var executeCount = 0;
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          invocation,
        ) async {
          executeCount += 1;
          final command = invocation.positionalArguments.first as String;
          if (command.contains('__monkeyssh_agent_path__')) {
            final output = StringBuffer();
            for (final definition in [
              ...agentCliRuntimeDefinitions,
              ...agentStandaloneAcpRuntimeDefinitions,
            ]) {
              output.writeln('__monkeyssh_agent_runtime__=${definition.id}');
              if (definition.id == 'cli:copilot') {
                output.writeln(
                  '__monkeyssh_agent_path__=/usr/local/bin/copilot',
                );
              }
              output.writeln('__monkeyssh_agent_runtime_end__');
            }
            return _execOutput(output.toString());
          }
          return _execOutput(
            '__monkeyssh_agent_runtime__=cli:copilot\n'
            '__monkeyssh_agent_source__=npm global\n'
            '__monkeyssh_agent_installed__=1.0.0\n'
            '__monkeyssh_agent_latest__=1.1.0\n'
            '__monkeyssh_agent_runtime_end__\n',
          );
        });

        final runtimes = await _unlockedManagementService(discovery)
            .refreshAll(session);

        final copilot = runtimes.firstWhere(
          (runtime) => runtime.definition.id == 'cli:copilot',
        );
        expect(copilot.status, AgentRuntimeStatus.updateAvailable);
        expect(copilot.detectionSource, 'npm global');
        expect(copilot.installedVersion, '1.0.0');
        expect(copilot.latestVersion, '1.1.0');
        expect(
          runtimes.where((runtime) => runtime.definition.id == 'acp:copilot'),
          isEmpty,
        );
        expect(
          runtimes
              .where(
                (runtime) =>
                    runtime.definition.kind == AgentRuntimeKind.acpAdapter,
              )
              .where((runtime) => runtime.hasUpdate),
          isEmpty,
        );
        expect(executeCount, 2);
      },
    );

    for (final packageName in [
      'opencode-ai',
      '@opencode/cli',
      '@opencode-ai/cli',
    ]) {
      test(
        'repairs the detected $packageName Bun package without touching another npm copy',
        () async {
          final root = await Directory.systemTemp.createTemp('agent-repair-');
          addTearDown(() => root.delete(recursive: true));
          final bin = Directory('${root.path}/.bun/bin')
            ..createSync(recursive: true);
          final package = Directory(
            '${root.path}/.bun/install/global/node_modules/$packageName',
          )..createSync(recursive: true);
          final packageBin = Directory('${package.path}/bin')..createSync();
          final executable = File('${packageBin.path}/opencode.exe');
          const broken =
              '#!/bin/sh\necho "postinstall script was not run due to --ignore-scripts" >&2\nexit 1\n';
          File('${package.path}/package.json')
              .writeAsStringSync(jsonEncode({'name': packageName}));
          File('${package.path}/postinstall.mjs').writeAsStringSync(
            "import fs from 'node:fs';\n"
            'fs.writeFileSync("bin/opencode.exe", ${jsonEncode('#!/bin/sh\necho 1.2.3\n')});\n'
            'fs.chmodSync("bin/opencode.exe", 0o755);\n',
          );
          final launcher = Link('${bin.path}/opencode')
            ..createSync(executable.path);
          final node = await Process.run('which', ['node']);
          Link('${bin.path}/node').createSync((node.stdout as String).trim());
          final definition = agentCliRuntimeDefinitions.firstWhere(
            (d) => d.id == 'cli:opencode',
          );
          final command = buildAgentInstallCommand(
            definition,
            windows: false,
            update: false,
            repair: true,
            executablePath: launcher.path,
          )!;
          final script = File('${root.path}/repair.sh')
            ..writeAsStringSync(command);
          final probe = File('${root.path}/probe.sh')
            ..writeAsStringSync(
              buildAgentBatchProbeCommand([definition], windows: false),
            );
          for (final shell in [
            'bash',
            if (File('/bin/zsh').existsSync()) '/bin/zsh',
          ]) {
            executable.writeAsStringSync(broken);
            await Process.run('chmod', ['+x', executable.path]);
            final environment = {
              'HOME': root.path,
              'PATH': '/usr/bin:/bin',
              'TMPDIR': root.path,
              ...hostScriptShell,
            };
            final before = await Process.run(shell, [
              probe.path,
            ], environment: environment);
            expect(before.stdout, contains('__monkeyssh_agent_repair__'));
            final result = await Process.run(shell, [
              script.path,
            ], environment: environment);
            expect(result.exitCode, 0, reason: '${result.stderr}');
            final after = await Process.run(shell, [
              probe.path,
            ], environment: environment);
            expect(
              after.stdout,
              contains('__monkeyssh_agent_version__=1.2.3'),
              reason: shell,
            );
            expect(after.stdout, isNot(contains('__monkeyssh_agent_repair__')));
          }
          // Refuse an unrelated package rather than reporting a repair elsewhere.
          File('${package.path}/package.json')
              .writeAsStringSync('{"name":"other"}');
          final refused = await Process.run(
            'bash',
            [script.path],
            environment: {'HOME': root.path, ...hostScriptShell},
          );
          expect(refused.exitCode, isNot(0));
        },
        skip: Platform.isWindows,
      );
    }

    for (final windows in [false, true]) {
      for (final outcome in [
        'healthy',
        'repair fails',
        'still broken',
        'transport error',
      ]) {
        test('finishes OpenCode update setup: $outcome, windows=$windows', () async {
          final client = MockSshClient();
          final discovery = _MockDiscovery();
          final session = _remoteSession(client);
          when(() => client.remoteVersion).thenReturn(
            windows ? 'SSH-2.0-OpenSSH_for_Windows_9.5' : 'SSH-2.0-OpenSSH_9.9',
          );
          final definition = agentCliRuntimeDefinitions.firstWhere(
            (d) => d.id == 'cli:opencode',
          );
          // The updater may replace the launcher. Repair must use the fresh
          // probe's path rather than the path supplied when Update was tapped.
          final oldPath = windows
              ? 'C:/tools/opencode2.cmd'
              : '/home/dev/.bun/bin/opencode2';
          final newPath = windows
              ? 'C:/bun/bin/opencode2.cmd'
              : '/home/dev/.bun/install/global/node_modules/@opencode/cli/bin/opencode2';
          final current = AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.updateAvailable,
            installedVersion: '2.0.19',
            executablePath: oldPath,
          );
          final updateCommand = buildAgentInstallCommand(
            definition,
            windows: windows,
            update: true,
            executablePath: oldPath,
            installedVersion: current.installedVersion,
          );
          final repairCommand = buildAgentInstallCommand(
            definition,
            windows: windows,
            update: false,
            repair: true,
            executablePath: newPath,
          );
          final probeCommand = buildAgentBatchProbeCommand([
            definition,
          ], windows: windows);
          final commands = <String>[];
          final management = _unlockedManagementService(discovery);
          var repaired = false;
          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
            call,
          ) async {
            final command = call.positionalArguments.first as String;
            commands.add(command);
            if (command == updateCommand) {
              return _execOutput('\x1B[32mupdated OpenCode\x1B[0m\n');
            }
            if (command == repairCommand) {
              repaired = true;
              final duplicate = await management.installOrUpdate(
                session,
                definition,
                update: true,
                current: current,
              );
              expect(duplicate.succeeded, isFalse);
              expect(duplicate.output, contains('already running'));
              if (outcome == 'transport error') {
                throw StateError('repair transport error');
              }
              return _execOutput(
                '\x1B[32msetup output\x1B[0m\n',
                exitCode: outcome == 'repair fails' ? 1 : 0,
              );
            }
            if (command == probeCommand) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:opencode\n'
                '__monkeyssh_agent_path__=$newPath\n'
                '${repaired && outcome == 'healthy' ? '__monkeyssh_agent_version__=2.0.20\n' : '__monkeyssh_agent_repair__\n'}'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            expect(
              command,
              buildAgentMetadataProbeCommand([definition], windows: windows),
            );
            return _execOutput('');
          });
          when(() => discovery.invalidateSession(session)).thenReturn(null);
          final streamed = StringBuffer();
          final result = await management.installOrUpdate(
            session,
            definition,
            update: true,
            current: current,
            onOutput: streamed.write,
          );

          expect(result.succeeded, outcome == 'healthy');
          expect(
            result.exitCode,
            outcome == 'transport error'
                ? null
                : outcome == 'repair fails'
                ? 1
                : 0,
          );
          expect(
            commands.where((command) => command == repairCommand),
            hasLength(1),
          );
          expect(
            commands.where((command) => command == probeCommand),
            hasLength(
              outcome == 'repair fails' || outcome == 'transport error' ? 1 : 2,
            ),
          );
          expect(result.output, contains('updated OpenCode'));
          expect(result.output, contains('Repairing OpenCode automatically'));
          if (outcome == 'transport error') {
            expect(result.output, contains('repair transport error'));
          } else {
            expect(result.output, contains('setup output'));
            expect(streamed.toString(), contains('setup output'));
          }
          expect(result.output, isNot(contains('\x1B')));
          if (outcome != 'healthy') {
            expect(result.output, contains('could not be verified'));
          }
          verify(() => discovery.invalidateSession(session)).called(1);
        });
      }
    }

    for (final outcome in ['success', 'failure', 'exception']) {
      test(
        'blocks duplicate actions and releases the guard after $outcome',
        () async {
          final client = MockSshClient();
          final discovery = _MockDiscovery();
          final session = _remoteSession(client);
          final management = _unlockedManagementService(discovery);
          final definition = agentStandaloneAcpRuntimeDefinitions.first;
          final started = Completer<void>();
          final pending = Completer<SSHSession>();
          var executions = 0;
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) {
                if (++executions == 1) {
                  started.complete();
                  return pending.future;
                }
                return Future.value(_execOutput('installed'));
              });
          when(() => discovery.invalidateSession(session)).thenReturn(null);
          final first = management.installOrUpdate(
            session,
            definition,
            update: false,
          );
          await started.future;
          final duplicate = await management.installOrUpdate(
            session,
            definition,
            update: false,
          );
          expect(duplicate.succeeded, isFalse);
          expect(duplicate.output, contains('already running'));
          expect(executions, 1);
          final otherSession = _remoteSession(client, connectionId: 78);
          when(() => discovery.invalidateSession(otherSession))
              .thenReturn(null);
          expect(
            (await management.installOrUpdate(
              otherSession,
              definition,
              update: false,
            )).succeeded,
            isTrue,
          );
          if (outcome == 'exception') {
            final assertion = expectLater(first, throwsStateError);
            pending.completeError(StateError('transport failed'));
            await assertion;
          } else {
            pending.complete(
              _execOutput(
                'installer output',
                exitCode: outcome == 'failure' ? 1 : 0,
              ),
            );
            expect((await first).succeeded, outcome == 'success');
          }
          expect(
            (await management.installOrUpdate(
              session,
              definition,
              update: false,
            )).succeeded,
            isTrue,
          );
          expect(executions, 3);
        },
      );
    }

    for (final exitCode in [0, 1]) {
      test(
        'does not repair a healthy or failed update, exit=$exitCode',
        () async {
          final client = MockSshClient();
          final discovery = _MockDiscovery();
          final session = _remoteSession(client);
          final definition = agentCliRuntimeDefinitions.firstWhere(
            (d) => d.id == 'cli:opencode',
          );
          var executions = 0;
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async {
                executions++;
                if (executions == 1) {
                  return _execOutput('update output', exitCode: exitCode);
                }
                return _execOutput(
                  '__monkeyssh_agent_runtime__=cli:opencode\n'
                  '__monkeyssh_agent_path__=/tools/opencode2\n'
                  '__monkeyssh_agent_version__=2.0.20\n'
                  '__monkeyssh_agent_runtime_end__\n',
                );
              });
          when(() => discovery.invalidateSession(session)).thenReturn(null);
          final result = await _unlockedManagementService(discovery)
              .installOrUpdate(
                session,
                definition,
                update: true,
                current: AgentRuntimeInfo(
                  definition: definition,
                  status: AgentRuntimeStatus.updateAvailable,
                  installedVersion: '2.0.19',
                  executablePath: '/tools/opencode2',
                ),
              );
          expect(result.succeeded, exitCode == 0);
          expect(executions, exitCode == 0 ? 3 : 1);
          expect(result.output, 'update output');
        },
      );
    }

    test('zero exit does not mean a broken CLI was repaired', () async {
      final client = MockSshClient();
      final discovery = _MockDiscovery();
      final session = _remoteSession(client);
      final definition = agentCliRuntimeDefinitions.firstWhere(
        (d) => d.id == 'cli:opencode',
      );
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      var count = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            count++;
            return _execOutput(
              count == 2
                  ? '__monkeyssh_agent_runtime__=cli:opencode\n'
                        '__monkeyssh_agent_path__=/home/dev/.bun/bin/opencode\n__monkeyssh_agent_repair__\n__monkeyssh_agent_runtime_end__\n'
                  : '',
            );
          });
      when(() => discovery.invalidateSession(session)).thenReturn(null);
      final result = await _unlockedManagementService(discovery)
          .installOrUpdate(
            session,
            definition,
            update: false,
            current: AgentRuntimeInfo(
              definition: definition,
              status: AgentRuntimeStatus.needsRepair,
              executablePath: '/home/dev/.bun/bin/opencode',
            ),
          );
      expect(result.succeeded, isFalse);
      expect(result.output, contains('could not be verified'));
    });

    test(
      'OpenClaw exit 75 means the update is finishing in the background',
      () async {
        final definition = agentCliRuntimeDefinitions.singleWhere(
          (d) => d.id == 'cli:openclaw',
        );
        for (final (exitCode, succeeds) in [(75, true), (1, false)]) {
          final client = MockSshClient();
          final discovery = _MockDiscovery();
          final session = _remoteSession(client);
          when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
          final scripts = <String>[];
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((invocation) async {
                final script = invocation.positionalArguments.first as String;
                scripts.add(script);
                if (scripts.length == 1) {
                  return _execOutput('Update accepted.\n', exitCode: exitCode);
                }
                return _execOutput(
                  script.contains('__monkeyssh_agent_path__')
                      ? '__monkeyssh_agent_runtime__=cli:openclaw\n'
                            '__monkeyssh_agent_path__=/usr/local/bin/openclaw\n'
                            '__monkeyssh_agent_version__=OpenClaw 2026.10.8\n'
                            '__monkeyssh_agent_runtime_end__\n'
                      : '',
                );
              });
          when(() => discovery.invalidateSession(session)).thenReturn(null);
          final result = await _unlockedManagementService(discovery)
              .installOrUpdate(
                session,
                definition,
                update: true,
                current: AgentRuntimeInfo(
                  definition: definition,
                  status: AgentRuntimeStatus.updateAvailable,
                  installedVersion: '2026.10.8',
                  executablePath: '/usr/local/bin/openclaw',
                  detectionSource: 'npm global',
                ),
              );
          expect(scripts.first, endsWith("'update' '--yes'"));
          expect(result.succeeded, succeeds, reason: 'exit $exitCode');
          expect(result.exitCode, exitCode);
          if (succeeds) {
            expect(result.output, contains('finishing it in the background'));
            // Nothing retries the accepted update, and nothing checks the
            // installation while the background helper may be replacing it.
            expect(scripts, hasLength(1));
          } else {
            expect(result.output, isNot(contains('in the background')));
          }
        }
      },
    );

    test('holds a background update across probes until it lands', () async {
      final definition = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:openclaw',
      );
      final client = MockSshClient();
      final discovery = _MockDiscovery();
      final session = _remoteSession(client);
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      var now = DateTime(2026, 11, 4, 12);
      String probeFinding(String version) =>
          '__monkeyssh_agent_runtime__=cli:openclaw\n'
          '__monkeyssh_agent_path__=/usr/local/bin/openclaw\n'
          '__monkeyssh_agent_version__=OpenClaw $version\n'
          '__monkeyssh_agent_runtime_end__\n';
      const nothingFound =
          '__monkeyssh_agent_runtime__=cli:openclaw\n'
          '__monkeyssh_agent_runtime_end__\n';
      // The background helper is replacing the launcher: nothing is found.
      var probe = nothingFound;
      var updates = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final script = invocation.positionalArguments.first as String;
            if (script.endsWith("'update' '--yes'")) {
              updates++;
              return _execOutput('Update accepted.\n', exitCode: 75);
            }
            return _execOutput(probe);
          });
      when(() => discovery.invalidateSession(session)).thenReturn(null);
      final service = AgentManagementService(
        discovery,
        canManageAgents: () async => true,
        now: () => now,
      );
      final current = AgentRuntimeInfo(
        definition: definition,
        status: AgentRuntimeStatus.updateAvailable,
        installedVersion: '2026.10.8',
        latestVersion: '2026.10.9',
        executablePath: '/usr/local/bin/openclaw',
        detectionSource: 'npm global',
      );
      AgentRuntimeInfo openClaw(List<AgentRuntimeInfo> runtimes) =>
          runtimes.singleWhere((r) => r.definition.id == definition.id);
      Future<void> acceptUpdate() async {
        final result = await service.installOrUpdate(
          session,
          definition,
          update: true,
          current: current,
        );
        expect(result.finishingInBackground, isTrue);
      }

      await acceptUpdate();
      // Every probe of the session holds the row, including a reopened
      // screen's discovery, its cached opening state and the periodic check.
      final discovered = <AgentRuntimeInfo>[];
      final held = openClaw(
        await service.refreshAll(session, onDiscovered: discovered.addAll),
      );
      expect(held.status, AgentRuntimeStatus.installed);
      expect(held.installedVersion, '2026.10.8');
      expect(held.executablePath, '/usr/local/bin/openclaw');
      expect(held.message, contains('finishing its update in the background'));
      expect(openClaw(discovered), same(held));
      expect(openClaw(service.cachedState(session)!.runtimes), same(held));
      expect(openClaw(await service.checkForUpdates(session)), same(held));
      // The old version is still the old version.
      probe = probeFinding('2026.10.8');
      expect(openClaw(await service.refreshAll(session)), same(held));
      // A second update waits for the first one.
      final again = await service.installOrUpdate(
        session,
        definition,
        update: true,
        current: current,
      );
      expect(again.succeeded, isFalse);
      expect(again.output, contains('still finishing its last update'));
      expect(updates, 1);
      // The new version ends the hold.
      probe = probeFinding('2026.10.9');
      expect(
        openClaw(await service.refreshAll(session)).installedVersion,
        '2026.10.9',
      );
      probe = nothingFound;
      expect(
        openClaw(await service.refreshAll(session)).status,
        AgentRuntimeStatus.notInstalled,
      );
      // So do Re-check and ten minutes without the new version.
      for (final end in <void Function()>[
        () => service.releaseBackgroundUpdate(session, definition),
        () => now = now.add(const Duration(minutes: 10)),
      ]) {
        await acceptUpdate();
        expect(
          openClaw(await service.refreshAll(session)).status,
          AgentRuntimeStatus.installed,
        );
        end();
        expect(
          openClaw(await service.refreshAll(session)).status,
          AgentRuntimeStatus.notInstalled,
        );
      }
      expect(updates, 3);
    });

    test(
      'keeps completed metadata when a later registry lookup times out',
      () async {
        final client = MockSshClient();
        final session = _remoteSession(client);
        final done = Completer<void>();
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
        var count = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              if (++count == 1) {
                return _execOutput(
                  '__monkeyssh_agent_runtime__=cli:claude\n'
                  '__monkeyssh_agent_path__=/bin/claude\n'
                  '__monkeyssh_agent_runtime_end__\n',
                );
              }
              final exec = _execOutput(
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_installed__=2.0.0\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
              when(() => exec.done).thenAnswer((_) => done.future);
              when(exec.close).thenAnswer((_) {
                if (!done.isCompleted) done.complete();
              });
              return exec;
            });
        final runtimes = await _unlockedManagementService(
          _MockDiscovery(),
          timeouts: const AgentProbeTimeouts(
            metadataProbe: Duration(milliseconds: 50),
            metadataProbeBase: Duration(milliseconds: 50),
            metadataProbePerBatch: Duration.zero,
          ),
        ).refreshAll(session);
        expect(runtimes.first.installedVersion, '2.0.0');
        expect(runtimes.first.status, AgentRuntimeStatus.installed);
      },
    );

    test('registry failure does not hide the installed version', () async {
      final client = MockSshClient();
      final session = _remoteSession(client);
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      var count = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            if (++count == 2) throw StateError('registry unavailable');
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:claude\n'
              '__monkeyssh_agent_path__=/bin/claude\n__monkeyssh_agent_version__=2.0.0\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });
      final info = await _unlockedManagementService(_MockDiscovery())
          .inspect(session, agentCliRuntimeDefinitions.first);
      expect(info.status, AgentRuntimeStatus.installed);
      expect(info.installedVersion, '2.0.0');
    });

    test('streams install output and invalidates provider discovery', () async {
      final client = MockSshClient();
      final discovery = _MockDiscovery();
      final session = _remoteSession(client);
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
        (_) async => _execOutput(
          'installed 1 package\n'
          '__monkeyssh_agent_runtime__=cli:claude\n'
          '__monkeyssh_agent_path__=/bin/claude\n'
          '__monkeyssh_agent_version__=2.0.0\n'
          '__monkeyssh_agent_runtime_end__\n',
        ),
      );
      when(() => discovery.invalidateSession(session)).thenReturn(null);
      final streamed = StringBuffer();

      final result = await _unlockedManagementService(discovery)
          .installOrUpdate(
            session,
            agentCliRuntimeDefinitions.first,
            update: true,
            current: AgentRuntimeInfo(
              definition: agentCliRuntimeDefinitions.first,
              status: AgentRuntimeStatus.updateAvailable,
              detectionSource: 'npm global',
              managedByPackageManager: true,
            ),
            onOutput: streamed.write,
          );

      expect(result.succeeded, isTrue);
      expect(streamed.toString(), contains('installed 1 package'));
      verify(() => discovery.invalidateSession(session)).called(1);
    });
  });

  test('Windows installers suppress progress and request plain text', () {
    for (final definition in agentRuntimeDefinitions) {
      for (final update in [false, true]) {
        final command = buildAgentInstallCommand(
          definition,
          windows: true,
          update: update,
        );
        if (command == null) continue;
        expect(command, contains('-OutputFormat Text'));
        expect(
          decodeEncodedPowerShell(command),
          startsWith(r"$ProgressPreference = 'SilentlyContinue';"),
        );
      }
    }
  });

  group('batch probes', () {
    test(
      'Windows management commands fit cmd.exe and CreateProcess limits',
      () {
        final commands = [
          buildAgentBatchProbeCommand(agentRuntimeDefinitions, windows: true),
          buildAgentMetadataProbeCommand(
            agentRuntimeDefinitions,
            windows: true,
          ),
          for (final definition in agentRuntimeDefinitions)
            buildAgentBatchProbeCommand([definition], windows: true),
        ];
        for (final (index, command) in commands.indexed) {
          expect(command.length, lessThan(7500), reason: 'index $index');
          final script = decodeEncodedPowerShell(command);
          expect(script, contains('__monkeyssh_agent_runtime__='));
        }
      },
    );
    test(
      'full Windows probe executes through cmd and PowerShell',
      () async {
        final root = await Directory.systemTemp.createTemp('agent-probe-');
        addTearDown(() => root.delete(recursive: true));
        final launcher = File('${root.path}/copilot.cmd');
        await launcher.writeAsString('@echo off\r\necho 1.2.3\r\n');
        await File('${root.path}/opencode.cmd').writeAsString(
          '@echo off\r\necho postinstall script was not run 1>&2\r\nexit /b 1\r\n',
        );
        final original = decodeEncodedPowerShell(
          buildAgentBatchProbeCommand(agentRuntimeDefinitions, windows: true),
        );
        // Isolate the fixture from installed agents and user profile side effects.
        final isolated = original.replaceFirst(
          powerShellProfilePathPreamble,
          '\$env:Path=${powerShellSingleQuote(root.path)} + \';\' + '
          r"$env:SystemRoot + '\System32;' + $env:SystemRoot + '\System32\WindowsPowerShell\v1.0';",
        );
        // Force the oversized-command regression independently of future
        // reductions in the catalog or generated probe script.
        final script = '$isolated\n${'# oversized fixture\n' * 1800}';
        expect(
          buildWindowsPowerShellCommand(script).length,
          greaterThan(32767),
        );
        final command = buildCompactWindowsPowerShellCommand(script);
        expect(command.length, lessThan(7500));
        for (final shell in ['cmd.exe', 'powershell.exe']) {
          final batch = File('${root.path}/probe.cmd');
          await batch.writeAsString('@echo off\r\n$command\r\n');
          final result = await Process.run(shell, [
            if (shell == 'cmd.exe') ...[
              '/d',
              '/c',
              batch.path,
            ] else ...[
              '-NoProfile',
              '-NonInteractive',
              '-Command',
              command,
            ],
          ]).timeout(const Duration(seconds: 60));
          expect(result.exitCode, 0, reason: '${result.stderr}');
          final snapshots = parseAgentBatchProbeOutput(result.stdout as String);
          expect(
            snapshots.keys,
            unorderedEquals(agentRuntimeDefinitions.map((d) => d.id)),
            reason: '$shell: ${result.stdout} ${result.stderr}',
          );
          final copilot = snapshots['cli:copilot']!;
          expect(copilot.executablePath, launcher.path.replaceAll('/', r'\'));
          expect(parseAgentVersion(copilot.versionOutput ?? ''), '1.2.3');
          expect(copilot.needsRepair, isFalse);
          expect(snapshots['cli:opencode']!.needsRepair, isTrue, reason: shell);
          expect(snapshots['cli:claude']!.executablePath, isNull);
        }
      },
      skip: !Platform.isWindows,
      tags: ['windows-ci'],
    );

    test(
      'full Windows probe executes through cmd and PowerShell for the Pi installer layout',
      () async {
        final root = await Directory.systemTemp.createTemp('agent-pi-layout-');
        addTearDown(() => root.delete(recursive: true));
        final agent = '${root.path}\\.pi\\agent';
        final bin = Directory('$agent\\bin')..createSync(recursive: true);
        Directory('$agent\\install').createSync();
        File('${bin.path}\\pi.cmd')
            .writeAsStringSync('@echo off\r\necho 1.4.0\r\n');
        final marker = File(
          '$agent\\install\\managed-install.json',
        )..writeAsStringSync('{"kind":"pi-managed-install","schemaVersion":1}');
        final definition = agentCliRuntimeDefinitions.singleWhere(
          (d) => d.id == 'cli:pi',
        );
        final script =
            decodeEncodedPowerShell(
                  buildAgentMetadataProbeCommand([definition], windows: true),
                )
                .replaceFirst(
                  powerShellProfilePathPreamble,
                  '\$env:Path=${powerShellSingleQuote(bin.path)} + \';\' + '
                  r"$env:SystemRoot + '\System32;' + $env:SystemRoot + '\System32\WindowsPowerShell\v1.0';",
                )
                // Offline: the latest-version lookup fails at once.
                .replaceAll(
                  'https://pi.dev/api/latest-version',
                  'http://127.0.0.1:9/',
                );
        final command = buildCompactWindowsPowerShellCommand(script);
        Future<String?> source(String shell) async {
          final batch = File('${root.path}\\metadata.cmd');
          await batch.writeAsString('@echo off\r\n$command\r\n');
          final result = await Process.run(shell, [
            if (shell == 'cmd.exe') ...[
              '/d',
              '/c',
              batch.path,
            ] else ...[
              '-NoProfile',
              '-NonInteractive',
              '-Command',
              command,
            ],
          ]).timeout(const Duration(seconds: 60));
          expect(result.exitCode, 0, reason: '${result.stderr}');
          final snapshots = parseAgentMetadataProbeOutput(
            result.stdout as String,
          );
          expect(snapshots.keys, ['cli:pi'], reason: '${result.stdout}');
          return snapshots['cli:pi']!.detectionSource;
        }

        for (final shell in ['cmd.exe', 'powershell.exe']) {
          expect(await source(shell), 'Pi installer', reason: shell);
        }
        marker.deleteSync();
        expect(await source('powershell.exe'), isNull);
      },
      skip: !Platform.isWindows,
      tags: ['windows-ci'],
    );

    test('parses installed and missing runtimes independently', () {
      final snapshots = parseAgentBatchProbeOutput(
        'profile chatter\n'
        '__monkeyssh_agent_runtime__=cli:claude\n'
        '__monkeyssh_agent_path__=/home/dev/bin/claude\n'
        '__monkeyssh_agent_version__=claude 1.2.3\n'
        '__monkeyssh_agent_runtime_end__\n'
        '__monkeyssh_agent_runtime__=cli:codex\n'
        '__monkeyssh_agent_runtime_end__\n',
      );

      expect(snapshots['cli:claude']?.executablePath, '/home/dev/bin/claude');
      expect(snapshots['cli:claude']?.versionOutput, 'claude 1.2.3');
      expect(snapshots['cli:codex']?.executablePath, isNull);
    });

    test('retains a detected path from an interrupted runtime block', () {
      final snapshots = parseAgentBatchProbeOutput(
        '__monkeyssh_agent_runtime__=cli:claude\n'
        '__monkeyssh_agent_path__=/home/dev/bin/claude\n'
        '__monkeyssh_agent_runtime__=cli:codex\n'
        '__monkeyssh_agent_runtime_end__\n',
      );

      expect(snapshots['cli:claude']?.executablePath, '/home/dev/bin/claude');
      expect(snapshots['cli:codex']?.executablePath, isNull);
    });

    test('retains metadata from an interrupted final block', () {
      final snapshots = parseAgentMetadataProbeOutput(
        '__monkeyssh_agent_runtime__=acp:codex\n'
        '__monkeyssh_agent_source__=npm global\n'
        '__monkeyssh_agent_installed__=1.6.2\n',
      );
      expect(snapshots['acp:codex']?.installedVersionOutput, '1.6.2');
      expect(snapshots['acp:codex']?.latestVersionOutput, isNull);
    });

    test('generated POSIX scripts pass bash syntax validation', () async {
      final definitions = <AgentRuntimeDefinition>[
        ...agentCliRuntimeDefinitions,
        ...agentStandaloneAcpRuntimeDefinitions,
      ];
      final scripts = [
        buildAgentBatchProbeCommand(definitions, windows: false),
        buildAgentMetadataProbeCommand(definitions, windows: false),
        buildAgentInstallCommand(
          agentCliRuntimeDefinitions.first,
          windows: false,
          update: true,
          detectionSource: 'npm global',
        )!,
      ];
      expect(scripts.first, contains('__monkeyssh_agent_repair__'));
      expect(scripts.first, contains('postinstall'));
      expect(scripts.first, contains('--ignore-scripts'));
      final root = await Directory.systemTemp.createTemp(
        'monkeyssh-agent-syntax-test-',
      );
      addTearDown(() => root.delete(recursive: true));
      for (var index = 0; index < scripts.length; index += 1) {
        final file = File('${root.path}/$index.sh');
        await file.writeAsString(scripts[index]);
        final result = await Process.run('bash', ['-n', file.path]);
        expect(result.exitCode, 0, reason: 'script $index: ${result.stderr}');
      }
    });

    test('detects versions without waiting for a hanging CLI', () async {
      final root = await Directory.systemTemp.createTemp(
        'monkeyssh-agent-version-test-',
      );
      addTearDown(() => root.delete(recursive: true));
      final bin = Directory('${root.path}/bin')..createSync();
      final quick = File('${bin.path}/quick-agent')
        ..writeAsStringSync('#!/bin/sh\necho "quick-agent 1.2.3"\n');
      final hanging = File('${bin.path}/hanging-agent')
        ..writeAsStringSync('#!/bin/sh\nsleep 20\n');
      final broken = File('${bin.path}/broken-agent')
        ..writeAsStringSync(
          '#!/bin/sh\n'
          'echo "Error: postinstall script was not run due to --ignore-scripts" >&2\n'
          'exit 1\n',
        );
      await Process.run('chmod', ['+x', quick.path, hanging.path, broken.path]);
      const definitions = <AgentRuntimeDefinition>[
        AgentRuntimeDefinition(
          id: 'cli:quick',
          label: 'Quick',
          kind: AgentRuntimeKind.cli,
          executableNames: ['quick-agent'],
        ),
        AgentRuntimeDefinition(
          id: 'cli:hanging',
          label: 'Hanging',
          kind: AgentRuntimeKind.cli,
          executableNames: ['hanging-agent'],
        ),
        AgentRuntimeDefinition(
          id: 'cli:broken',
          label: 'Broken',
          kind: AgentRuntimeKind.cli,
          executableNames: ['broken-agent'],
        ),
      ];
      // The version deadline both cuts the hanging CLI short and bounds the
      // others, so the rows that must answer get a deadline no loaded machine
      // reaches, and only the hanging batch uses a short one. Neither batch
      // waits out its deadline unless a CLI hangs.
      File probe(
        String name,
        List<AgentRuntimeDefinition> rows,
        int versionTimeoutSeconds,
      ) => File('${root.path}/$name.sh')
        ..writeAsStringSync(
          buildAgentBatchProbeCommand(
            rows,
            windows: false,
            versionTimeoutSeconds: versionTimeoutSeconds,
          ),
        );
      final answers = probe('answers', [
        for (final row in definitions)
          if (row.id != 'cli:hanging') row,
      ], 60);
      final hangs = probe('hangs', definitions, 1);
      final shells = <String>['bash'];
      if (File('/bin/zsh').existsSync()) shells.add('/bin/zsh');
      Future<({Map<String, AgentProbeSnapshot> rows, Duration elapsed})> run(
        String shell,
        File script,
      ) async {
        final stopwatch = Stopwatch()..start();
        final result = await Process.run(
          shell,
          [script.path],
          environment: {
            'HOME': root.path,
            'PATH': '${bin.path}:/usr/bin:/bin',
            'TMPDIR': root.path,
            ...hostScriptShell,
          },
        );
        stopwatch.stop();
        expect(
          result.exitCode,
          0,
          reason: '$shell: ${result.stderr as String}',
        );
        return (
          rows: parseAgentBatchProbeOutput(result.stdout as String),
          elapsed: stopwatch.elapsed,
        );
      }

      // Every batch starts at once, so the answers and the hanging CLI's
      // deadlines are waited for together.
      final runs = [
        for (final shell in shells)
          (shell, run(shell, answers), run(shell, hangs)),
      ];
      for (final (shell, answeredRun, hungRun) in runs) {
        final answered = await answeredRun;
        expect(
          answered.rows['cli:quick']?.versionOutput,
          'quick-agent 1.2.3',
          reason: shell,
        );
        expect(answered.rows['cli:broken']?.needsRepair, isTrue, reason: shell);

        final hung = await hungRun;
        // Far short of the hanging CLI's 20 seconds.
        expect(
          hung.elapsed,
          lessThan(const Duration(seconds: 15)),
          reason: shell,
        );
        expect(
          hung.rows['cli:quick']?.executablePath,
          quick.path,
          reason: shell,
        );
        expect(
          hung.rows['cli:hanging']?.executablePath,
          hanging.path,
          reason: shell,
        );
        expect(hung.rows['cli:hanging']?.versionOutput, isNull, reason: shell);
        expect(
          hung.rows['cli:broken']?.executablePath,
          broken.path,
          reason: shell,
        );
      }
    }, skip: Platform.isWindows);

    for (final windows in [false, true]) {
      test('queries every standalone ACP package, windows=$windows', () {
        for (final definition in agentStandaloneAcpRuntimeDefinitions) {
          final command = buildAgentMetadataProbeCommand([
            definition,
          ], windows: windows);
          final script = windows ? decodeEncodedPowerShell(command) : command;
          expect(script, contains('npm view'));
          expect(script, contains(definition.packageName));
          expect(script, contains('npm list -g'));
        }
      });
    }

    test('builds one POSIX script containing every requested runtime', () {
      final command = buildAgentBatchProbeCommand(
        agentCliRuntimeDefinitions.take(2).toList(),
        windows: false,
      );

      expect(command, contains('__monkeyssh_agent_runtime__='));
      expect(command, contains("'cli:claude'"));
      expect(command, contains("'cli:copilot'"));
      // The login PATH is set up once for the whole batch.
      expect(RegExp('__fl_profile_path=').allMatches(command), hasLength(1));
    });
  });

  group('single-runtime batch probe', () {
    test('sources login profiles and checks candidate paths on POSIX', () {
      final command = buildAgentBatchProbeCommand([
        agentCliRuntimeDefinitions.first,
      ], windows: false);
      expect(command, contains(r'"$HOME/.zprofile"'));
      expect(
        command.replaceAll(r"'\''", "'"),
        contains("'claude' 'claude-code'"),
      );
      expect(command, contains('command -v'));
      expect(command, contains('__monkeyssh_agent_version__='));
      expect(command.replaceAll(r"'\''", "'"), contains("'--version'"));
    });

    test('Windows probe timeouts terminate descendants and handle cleanup failures', () async {
      final script = decodeEncodedPowerShell(
        buildAgentMetadataProbeCommand([], windows: true),
      );
      final root = await Directory.systemTemp.createTemp(
        'monkeyssh-probe-cleanup-',
      );
      addTearDown(() => root.delete(recursive: true));
      final fixture = File('${root.path}/cleanup.ps1')
        ..writeAsStringSync(
          script.substring(0, script.indexOf(r'$__flNpmGlobal =')) +
              r'''
$ErrorActionPreference = 'Stop';
function New-Object([string]$TypeName) {
  if ($TypeName -ne 'System.Diagnostics.Process') { throw "Unexpected type: $TypeName" };
  $process = [pscustomobject]@{
    Id = 12345;
    HasExited = $false;
    ExitCode = if ($script:scenario -eq 'postinstall') { 1 } else { 0 };
    StartInfo = [pscustomobject]@{
      FileName = ''; Arguments = ''; UseShellExecute = $true;
      CreateNoWindow = $false; RedirectStandardOutput = $false;
      RedirectStandardError = $false;
    };
    StandardOutput = [pscustomobject]@{};
    StandardError = [pscustomobject]@{};
  };
  $process.StandardOutput | Add-Member ScriptMethod ReadToEndAsync { [pscustomobject]@{Result = '1.2.3'} };
  $process.StandardError | Add-Member ScriptMethod ReadToEndAsync {
    [pscustomobject]@{Result = if ($script:scenario -eq 'postinstall') { 'postinstall script was not run' } else { '' }}
  };
  $process | Add-Member ScriptMethod Start { return $true };
  $process | Add-Member ScriptMethod WaitForExit {
    param($timeout)
    if ($timeout -ne 5000) { throw 'Unexpected timeout' };
    return $script:scenario -in @('completed', 'postinstall');
  };
  $process | Add-Member ScriptMethod Kill {
    $script:events.Add('kill');
    if ($script:scenario -eq 'exit-race') { throw 'Process already exited' };
    $this.HasExited = $true;
  };
  $process | Add-Member ScriptMethod Dispose { $script:events.Add('dispose') };
  $script:probeProcess = $process;
  return $process;
}
function taskkill.exe {
  if (($args -join ' ') -ne '/PID 12345 /T /F') { throw 'Expected forceful tree cleanup for the probe PID' };
  $script:events.Add('tree');
  if ($script:scenario -eq 'unavailable') { throw 'taskkill unavailable' };
  if ($script:scenario -eq 'tree-success') { $script:probeProcess.HasExited = $true };
  $global:LASTEXITCODE = if ($script:probeProcess.HasExited) { 0 } else { 1 };
  'taskkill output must not become a version';
}
foreach ($scenario in @('tree-success', 'tree-failure', 'unavailable', 'exit-race', 'completed', 'postinstall')) {
  $script:scenario = $scenario;
  $script:events = [System.Collections.Generic.List[string]]::new();
  $output = Invoke-AgentProbe 'unused';
  $expected = if ($scenario -in @('completed', 'postinstall')) { 'dispose' }
    elseif ($scenario -eq 'tree-success') { 'tree,dispose' }
    else { 'tree,kill,dispose' };
  if (($script:events -join ',') -ne $expected) {
    throw "${scenario}: expected $expected, got $script:events";
  };
  if ($scenario -eq 'completed') {
    if ($output -ne '1.2.3') { throw 'Successful version output was lost' };
    if ($null -ne $script:__flProbeFailure) { throw 'A success reported a failure' };
  } elseif ($null -ne $output) { throw 'A failed probe returned output' };
  if ($scenario -eq 'postinstall' -and
      $script:__flProbeFailure -ne '1.2.3postinstall script was not run') {
    throw "Failure diagnostics were lost: $script:__flProbeFailure";
  };
  Write-Output "${scenario}: passed";
}
''',
        );
      final ProcessResult result;
      try {
        result = await Process.run(
          Platform.isWindows ? 'powershell.exe' : 'pwsh',
          [
            '-NoProfile',
            '-NonInteractive',
            '-ExecutionPolicy',
            'Bypass',
            '-File',
            fixture.path,
          ],
        ).timeout(const Duration(seconds: 20));
      } on ProcessException {
        markTestSkipped(
          'PowerShell is required to execute the Windows probe cleanup regression',
        );
        return;
      }
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      for (final scenario in [
        'tree-success',
        'tree-failure',
        'unavailable',
        'exit-race',
        'completed',
        'postinstall',
      ]) {
        expect(result.stdout, contains('$scenario: passed'));
      }
    }, tags: ['windows-ci']);

    test('uses Get-Command and one-line markers on Windows', () {
      final command = buildAgentBatchProbeCommand([
        agentCliRuntimeDefinitions.first,
      ], windows: true);
      final script = decodeEncodedPowerShell(command);
      expect(script, contains(r'$PROFILE.CurrentUserAllHosts'));
      expect(script, contains('Get-Command'));
      expect(
        script,
        contains(r"''__monkeyssh_agent_path__='' + $__flCommand.Source"),
      );
      expect(script, contains('Invoke-AgentProbe'));
      expect(script, contains('__monkeyssh_agent_version__='));
      expect(script, contains('WaitForExit(5000)'));
      // A failed version probe can still report skipped install scripts.
      expect(
        script,
        contains(
          r"elseif($__flProbeFailure -match ''postinstall (script )?(was )?not run|--ignore-scripts''){[void]$__flOut.AppendLine(''__monkeyssh_agent_repair__'')}",
        ),
      );
    });
  });

  group('MonkeyMux control channel routing', () {
    setUpAll(() {
      registerFallbackValue(SshExecPriority.normal);
    });

    test('routes short inspect probes through MonkeyMux and falls back on older helper', () async {
      final client = MockSshClient();
      final session = _remoteSession(client, connectionId: 910)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'work';
      final monkeyMux = _MockMonkeyMuxService();
      when(() => monkeyMux.supportsRunCommandOptions(session, 'work'))
          .thenAnswer((_) async => false);
      when(
        () => monkeyMux.runClientCommand(
          session,
          'work',
          any(),
          priority: any(named: 'priority'),
          stdin: any(named: 'stdin'),
          timeout: any(named: 'timeout'),
          keepPartialOutputOnTimeout: any(named: 'keepPartialOutputOnTimeout'),
        ),
      ).thenAnswer(
        (_) async => const TerminalClientCommandResult(
          output:
              '__monkeyssh_agent_runtime__=cli:claude\n'
              '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
              '__monkeyssh_agent_version__=2.1.0\n'
              '__monkeyssh_agent_runtime_end__\n',
          exitCode: 0,
        ),
      );
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenThrow(SSHChannelOpenError(2, 'open failed'));

      final service = _unlockedManagementService(
        _MockDiscovery(),
        monkeyMux: monkeyMux,
      );
      final info = await service.inspect(
        session,
        agentCliRuntimeDefinitions.first,
      );

      expect(info.status, AgentRuntimeStatus.installed);
      expect(info.executablePath, '/usr/local/bin/claude');
      expect(info.installedVersion, '2.1.0');
      // On an older helper without run-command-options-v1, the 20s inspect
      // probe goes straight to MonkeyMux while the 30s metadata probe tries
      // SSH exec first and falls back to MonkeyMux on SSHChannelOpenError.
      verify(() => monkeyMux.runClientCommand(session, 'work', any()))
          .called(2);
      verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
    });

    test('routes Windows batch, metadata, and stdin usage probes straight through MonkeyMux when supported', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      final session = _remoteSession(client, connectionId: 912)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'main';
      final monkeyMux = _MockMonkeyMuxService();
      when(() => monkeyMux.supportsRunCommandOptions(session, 'main'))
          .thenAnswer((_) async => true);
      when(() => monkeyMux.supportsWindowsRawRunCommand(session, 'main'))
          .thenAnswer((_) async => true);

      final batchOutput = [
        for (final def in agentRuntimeDefinitions) ...[
          '__monkeyssh_agent_runtime__=${def.id}',
          if (def.id == 'cli:claude') ...[
            r'__monkeyssh_agent_path__=C:\Users\dev\.local\bin\claude.exe',
            '__monkeyssh_agent_version__=2.1.1',
          ],
          '__monkeyssh_agent_runtime_end__',
        ],
      ].join('\n');
      final capturedStdin = <String?>[];
      final capturedTimeouts = <Duration?>[];
      final capturedKeepPartial = <bool>[];
      when(
        () => monkeyMux.runClientCommand(
          session,
          'main',
          any(),
          priority: any(named: 'priority'),
          stdin: any(named: 'stdin'),
          timeout: any(named: 'timeout'),
          keepPartialOutputOnTimeout: any(named: 'keepPartialOutputOnTimeout'),
        ),
      ).thenAnswer((invocation) async {
        final stdin = invocation.namedArguments[#stdin] as String?;
        capturedStdin.add(stdin);
        capturedTimeouts.add(invocation.namedArguments[#timeout] as Duration?);
        capturedKeepPartial.add(
          invocation.namedArguments[#keepPartialOutputOnTimeout] as bool,
        );
        if (stdin != null) {
          return const TerminalClientCommandResult(
            output: '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"5h","usedPercent":12}]}',
            exitCode: 0,
          );
        }
        return TerminalClientCommandResult(output: batchOutput, exitCode: 0);
      });

      final service = _unlockedManagementService(
        _MockDiscovery(),
        monkeyMux: monkeyMux,
      );
      final runtimes = await service.refreshAll(session);
      final claude = runtimes.firstWhere(
        (r) => r.definition.id == 'cli:claude',
      );
      expect(claude.status, AgentRuntimeStatus.installed);
      expect(claude.installedVersion, '2.1.1');

      final usage = await service.readUsage(session, [claude]);
      expect(usage['cli:claude']?.status, AgentUsageStatus.available);
      expect(
        capturedStdin.any((value) => value != null && value.isNotEmpty),
        isTrue,
      );
      expect(
        capturedTimeouts.any(
          (duration) =>
              duration != null && duration > const Duration(seconds: 20),
        ),
        isTrue,
      );
      expect(capturedKeepPartial, contains(true));
      verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
    });

    test('falls back to MonkeyMux when Windows batch probe hits SSHChannelOpenError on older helper', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenThrow(SSHChannelOpenError(2, 'open failed'));

      final session = _remoteSession(client, connectionId: 911)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'main';
      final monkeyMux = _MockMonkeyMuxService();
      when(() => monkeyMux.supportsRunCommandOptions(session, 'main'))
          .thenAnswer((_) async => false);
      when(() => monkeyMux.supportsWindowsRawRunCommand(session, 'main'))
          .thenAnswer((_) async => true);
      final batchOutput = [
        for (final def in agentRuntimeDefinitions) ...[
          '__monkeyssh_agent_runtime__=${def.id}',
          if (def.id == 'cli:claude') ...[
            r'__monkeyssh_agent_path__=C:\Users\dev\.local\bin\claude.exe',
            '__monkeyssh_agent_version__=2.1.1',
          ],
          '__monkeyssh_agent_runtime_end__',
        ],
      ].join('\n');
      when(
        () => monkeyMux.runClientCommand(
          session,
          'main',
          any(),
          priority: any(named: 'priority'),
          stdin: any(named: 'stdin'),
          timeout: any(named: 'timeout'),
          keepPartialOutputOnTimeout: any(named: 'keepPartialOutputOnTimeout'),
        ),
      ).thenAnswer(
        (_) async =>
            TerminalClientCommandResult(output: batchOutput, exitCode: 0),
      );

      final service = _unlockedManagementService(
        _MockDiscovery(),
        monkeyMux: monkeyMux,
      );
      final runtimes = await service.refreshAll(session);

      expect(
        runtimes.any((r) => r.status == AgentRuntimeStatus.failed),
        isFalse,
      );
      final claude = runtimes.firstWhere(
        (r) => r.definition.id == 'cli:claude',
      );
      expect(claude.status, AgentRuntimeStatus.installed);
      expect(claude.installedVersion, '2.1.1');
      verify(() => monkeyMux.runClientCommand(session, 'main', any()))
          .called(greaterThanOrEqualTo(1));
    });

    test('bypasses MonkeyMux for quoted Windows probes when helper lacks raw cmd support', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      final batchOutput = [
        for (final def in agentRuntimeDefinitions) ...[
          '__monkeyssh_agent_runtime__=${def.id}',
          if (def.kind == AgentRuntimeKind.cli) ...[
            '__monkeyssh_agent_path__=C:\\Users\\developer\\AppData\\Roaming\\npm\\${def.executableNames.first}.cmd',
            '__monkeyssh_agent_version__=2.1.1',
          ],
          '__monkeyssh_agent_runtime_end__',
        ],
      ].join('\n');
      final executed = <String>[];
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.first as String;
            executed.add(command);
            if (decodeEncodedPowerShell(command)
                .contains('MONKEYSSH_USAGE_PROBE')) {
              final stdinController = StreamController<Uint8List>();
              stdinController.stream.listen((_) {});
              addTearDown(stdinController.close);
              final exec = _execOutput(
                '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"5 hours","usedPercent":10}]}\n',
              ) as _MockExecSession;
              when(() => exec.stdin).thenReturn(stdinController.sink);
              return exec;
            }
            return _execOutput(batchOutput);
          });

      final session = _remoteSession(client, connectionId: 913)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'main';
      final monkeyMux = _MockMonkeyMuxService();
      when(() => monkeyMux.supportsRunCommandOptions(session, 'main'))
          .thenAnswer((_) async => true);
      when(() => monkeyMux.supportsWindowsRawRunCommand(session, 'main'))
          .thenAnswer((_) async => false);

      final service = _unlockedManagementService(
        _MockDiscovery(),
        monkeyMux: monkeyMux,
      );
      final runtimes = await service.refreshAll(session);
      final installedClis = runtimes
          .where((r) => r.definition.kind == AgentRuntimeKind.cli)
          .toList();
      final claude = installedClis.firstWhere(
        (r) => r.definition.id == 'cli:claude',
      );
      expect(claude.status, AgentRuntimeStatus.installed);
      expect(claude.installedVersion, '2.1.1');

      final usage = await service.readUsage(session, installedClis);
      expect(usage['cli:claude']?.status, AgentUsageStatus.available);

      final rechecked = await service.inspect(session, claude.definition);
      expect(rechecked.status, AgentRuntimeStatus.installed);

      verifyNever(
        () => monkeyMux.runClientCommand(
          session,
          'main',
          any(),
          priority: any(named: 'priority'),
          stdin: any(named: 'stdin'),
          timeout: any(named: 'timeout'),
          keepPartialOutputOnTimeout: any(named: 'keepPartialOutputOnTimeout'),
        ),
      );
      expect(executed, everyElement(contains('"')));
    });

    test('bounds MonkeyMux capability lookup so a stalled channel falls back to SSH exec', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      const inspectOutput =
          '__monkeyssh_agent_runtime__=cli:claude\n'
          '__monkeyssh_agent_path__=C:\\Users\\dev\\.local\\bin\\claude.exe\n'
          '__monkeyssh_agent_version__=2.1.1\n'
          '__monkeyssh_agent_runtime_end__\n';
      final executed = <String>[];
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            executed.add(invocation.positionalArguments.first as String);
            return _execOutput(inspectOutput);
          });

      final session = _remoteSession(client, connectionId: 915)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'main';
      final monkeyMux = _MockMonkeyMuxService();
      when(() => monkeyMux.supportsWindowsRawRunCommand(session, 'main'))
          .thenAnswer((_) => Completer<bool>().future);

      final service = _unlockedManagementService(
        _MockDiscovery(),
        monkeyMux: monkeyMux,
        timeouts: const AgentProbeTimeouts(
          batchProbe: Duration(milliseconds: 50),
          metadataProbe: Duration(milliseconds: 50),
          defaultRun: Duration(milliseconds: 50),
        ),
      );
      final claude = agentCliRuntimeDefinitions.firstWhere(
        (d) => d.id == 'cli:claude',
      );
      final rechecked = await service
          .inspect(session, claude)
          .timeout(const Duration(seconds: 2));
      expect(rechecked.status, AgentRuntimeStatus.installed);
      expect(rechecked.installedVersion, '2.1.1');
      expect(executed, hasLength(2));
      verifyNever(
        () => monkeyMux.runClientCommand(
          session,
          'main',
          any(),
          priority: any(named: 'priority'),
          stdin: any(named: 'stdin'),
          timeout: any(named: 'timeout'),
          keepPartialOutputOnTimeout: any(named: 'keepPartialOutputOnTimeout'),
        ),
      );
    });

    test('inspect fails instead of reporting notInstalled when probe emits no record', () async {
      final client = MockSshClient();
      var response = '& ([scriptblock]::Create(...))\n';
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => _execOutput(response));
      final session = _remoteSession(client, connectionId: 914);
      final service = _unlockedManagementService(_MockDiscovery());
      final claude = agentCliRuntimeDefinitions.first;

      final missingRecord = await service.inspect(session, claude);
      expect(missingRecord.status, AgentRuntimeStatus.failed);
      expect(
        missingRecord.message,
        'The host did not run the check. Try again.',
      );

      response =
          '__monkeyssh_agent_runtime__=${claude.id}\n'
          '__monkeyssh_agent_runtime_end__\n';
      final genuinelyAbsent = await service.inspect(session, claude);
      expect(genuinelyAbsent.status, AgentRuntimeStatus.notInstalled);
    });

    test('generalizes repair message, self-managed install methods, retired '
        'npm registry messaging, and official installer PATH binary check', () async {
      // 1. Official installer PATH check uses definition.executableNames.first.
      const customInstallerDef = AgentRuntimeDefinition(
        id: 'cli:custom',
        label: 'Custom Agent',
        kind: AgentRuntimeKind.cli,
        executableNames: ['mycustomcli'],
        posixInstallerUrl: 'https://example.test/install.sh',
        installerPicksBinFromPath: true,
      );
      final installerCmd = buildAgentInstallCommand(
        customInstallerDef,
        windows: false,
        update: false,
      )!;
      expect(installerCmd, contains(r'[ ! -e "$d/mycustomcli" ]'));
      expect(installerCmd, contains(r'[ ! -L "$d/mycustomcli" ]'));
      expect(installerCmd, isNot(contains(r'$d/pi')));

      // 2. selfManagedInstallMethods declaratively overrides Homebrew/registry.
      const selfManagedDef = AgentRuntimeDefinition(
        id: 'cli:selfmanaged',
        label: 'Self Managed',
        kind: AgentRuntimeKind.cli,
        executableNames: ['selfmanaged'],
        selfUpdateArguments: ['update'],
        selfManagedInstallMethods: {'source-checkout'},
      );
      final smClient = MockSshClient();
      final smSession = _remoteSession(smClient);
      when(() => smClient.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(() => smClient.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final script = invocation.positionalArguments.first as String;
            if (script.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:selfmanaged\n'
                '__monkeyssh_agent_path__=/home/dev/.local/bin/selfmanaged\n'
                '__monkeyssh_agent_version__=Self Managed v1.0.0 '
                'Install method: source-checkout\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:selfmanaged\n'
              '__monkeyssh_agent_source__=Homebrew\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });
      final smRuntime = await _unlockedManagementService(_MockDiscovery())
          .inspect(smSession, selfManagedDef);
      expect(smRuntime.detectionSource, 'PATH');
      expect(smRuntime.managedByPackageManager, isTrue);

      // 3. Retired npm registry message uses npm wording and uninstall command.
      const retiredNpmDef = AgentRuntimeDefinition(
        id: 'cli:retirednpm',
        label: 'Retired NPM Agent',
        kind: AgentRuntimeKind.cli,
        executableNames: ['retirednpm'],
        registry: AgentPackageRegistry.npm,
        packageName: '@example/retired-agent',
        retiredRegistry: (lastVersion: '1.2.3', installMethod: 'npm'),
      );
      final npmClient = MockSshClient();
      final npmSession = _remoteSession(npmClient);
      when(() => npmClient.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(() => npmClient.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final script = invocation.positionalArguments.first as String;
            if (script.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:retirednpm\n'
                '__monkeyssh_agent_path__=/usr/local/bin/retirednpm\n'
                '__monkeyssh_agent_version__=1.2.3\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:retirednpm\n'
              '__monkeyssh_agent_source__=npm global\n'
              '__monkeyssh_agent_latest__=2.0.0\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });
      final retiredRuntime = await _unlockedManagementService(_MockDiscovery())
          .inspect(npmSession, retiredNpmDef);
      expect(retiredRuntime.managedByPackageManager, isFalse);
      expect(
        retiredRuntime.message,
        contains('Retired NPM Agent stopped publishing to npm at 1.2.3'),
      );
      expect(
        retiredRuntime.message,
        contains('`npm uninstall -g @example/retired-agent`'),
      );

      // 4. Auto-repair message uses definition.label instead of OpenCode.
      const repairDef = AgentRuntimeDefinition(
        id: 'cli:repairable',
        label: 'Repairable Agent',
        kind: AgentRuntimeKind.cli,
        executableNames: ['repairable'],
        registry: AgentPackageRegistry.npm,
        packageName: 'repairable-cli',
        repairScript: 'postinstall.js',
      );
      final repairClient = MockSshClient();
      final repairDiscovery = _MockDiscovery();
      final repairSession = _remoteSession(repairClient);
      final repairMgmt = _unlockedManagementService(repairDiscovery);
      const current = AgentRuntimeInfo(
        definition: repairDef,
        status: AgentRuntimeStatus.updateAvailable,
        installedVersion: '1.0.0',
        latestVersion: '1.1.0',
        executablePath: '/usr/local/bin/repairable',
        detectionSource: 'npm global',
        managedByPackageManager: true,
      );
      final updateCmd = buildAgentInstallCommand(
        repairDef,
        windows: false,
        update: true,
        detectionSource: current.detectionSource,
        executablePath: current.executablePath,
        installedVersion: current.installedVersion,
      )!;
      final repairCmd = buildAgentInstallCommand(
        repairDef,
        windows: false,
        update: false,
        repair: true,
        executablePath: current.executablePath,
      )!;
      final probeCmd = buildAgentBatchProbeCommand([repairDef], windows: false);
      var repaired = false;
      when(() => repairClient.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(
        () => repairClient.execute(any(), pty: any(named: 'pty')),
      ).thenAnswer((invocation) async {
        final command = invocation.positionalArguments.first as String;
        if (command == updateCmd) return _execOutput('updated Repairable\n');
        if (command == repairCmd) {
          repaired = true;
          return _execOutput('repair ok\n');
        }
        if (command == probeCmd) {
          return _execOutput(
            '__monkeyssh_agent_runtime__=cli:repairable\n'
            '__monkeyssh_agent_path__=/usr/local/bin/repairable\n'
            '${repaired ? '__monkeyssh_agent_version__=1.1.0\n' : '__monkeyssh_agent_repair__\n'}'
            '__monkeyssh_agent_runtime_end__\n',
          );
        }
        return _execOutput('');
      });
      when(() => repairDiscovery.invalidateSession(repairSession))
          .thenReturn(null);
      final repairResult = await repairMgmt.installOrUpdate(
        repairSession,
        repairDef,
        update: true,
        current: current,
      );
      expect(repairResult.succeeded, isTrue);
      expect(
        repairResult.output,
        contains('Repairing Repairable Agent automatically.'),
      );
    });
  });

  group('agent management speed optimizations', () {
    setUpAll(() {
      registerFallbackValue(SshExecPriority.normal);
    });

    test(
      'caches resolved PATH across batch, metadata, and usage probes',
      () async {
        final client = MockSshClient();
        final discovery = _MockDiscovery();
        final session = _remoteSession(client, connectionId: 920);
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
        when(() => discovery.invalidateSession(session)).thenReturn(null);
        final commands = <String>[];
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              final command = invocation.positionalArguments.first as String;
              commands.add(command);
              if (command.contains('__monkeyssh_agent_path__')) {
                return _execOutput(
                  '__monkeyssh_agent_env_path__=/custom/bin:/usr/bin:/bin\n'
                  '__monkeyssh_agent_runtime__=cli:claude\n'
                  '__monkeyssh_agent_path__=/custom/bin/claude\n'
                  '__monkeyssh_agent_version__=2.1.0\n'
                  '__monkeyssh_agent_runtime_end__\n',
                );
              }
              if (command.contains('__monkeyssh_agent_latest__')) {
                return _execOutput(
                  '__monkeyssh_agent_runtime__=cli:claude\n'
                  '__monkeyssh_agent_latest__=2.1.0\n'
                  '__monkeyssh_agent_runtime_end__\n',
                );
              }
              return _execOutput(
                '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"5 hours","usedPercent":10}]}\n',
              );
            });

        final service = _unlockedManagementService(discovery);
        final runtimes = await service.refreshAll(session);
        await service.readUsage(session, runtimes);
        await service.inspect(session, agentCliRuntimeDefinitions.first);

        // Only the initial batch probe sources login profiles; metadata, usage,
        // and subsequent inspect reuse the cached PATH directly.
        expect(commands, hasLength(5));
        expect(commands[0], contains('__fl_profile_path='));
        for (var i = 1; i < commands.length; i++) {
          expect(
            commands[i],
            isNot(contains('__fl_profile_path=')),
            reason: 'cmd $i',
          );
          expect(
            commands[i],
            contains("export PATH='/custom/bin:/usr/bin:/bin'; "),
            reason: 'cmd $i',
          );
        }

        // Explicit invalidation forces the next batch probe to re-source profiles.
        service.invalidateResolvedPath(session);
        await service.inspect(session, agentCliRuntimeDefinitions.first);
        expect(commands[5], contains('__fl_profile_path='));
        expect(commands[6], isNot(contains('__fl_profile_path=')));
      },
    );

    test(
      'refreshAll attaches to an in-flight checkForUpdates without re-probing',
      () async {
        final client = MockSshClient();
        final discovery = _MockDiscovery();
        final session = _remoteSession(client, connectionId: 921);
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
        when(() => discovery.invalidateSession(session)).thenReturn(null);
        final metadataGate = Completer<SSHSession>();
        var executeCount = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) {
              executeCount++;
              final command = invocation.positionalArguments.first as String;
              if (command.contains('__monkeyssh_agent_path__')) {
                return Future.value(
                  _execOutput(
                    '__monkeyssh_agent_runtime__=cli:claude\n'
                    '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
                    '__monkeyssh_agent_version__=1.0.0\n'
                    '__monkeyssh_agent_runtime_end__\n',
                  ),
                );
              }
              return metadataGate.future;
            });

        final service = _unlockedManagementService(discovery);
        final background = service.checkForUpdates(session);
        await pumpEventQueue();
        expect(executeCount, 2);

        final discovered = <AgentRuntimeInfo>[];
        final refresh = service.refreshAll(
          session,
          onDiscovered: discovered.addAll,
        );
        await pumpEventQueue();
        // Discovery was already complete on the in-flight check, so refreshAll
        // fires onDiscovered immediately without starting another SSH probe.
        expect(
          discovered.any(
            (r) =>
                r.definition.id == 'cli:claude' &&
                r.status == AgentRuntimeStatus.installed,
          ),
          isTrue,
        );
        expect(executeCount, 2);

        metadataGate.complete(
          _execOutput(
            '__monkeyssh_agent_runtime__=cli:claude\n'
            '__monkeyssh_agent_latest__=1.2.0\n'
            '__monkeyssh_agent_runtime_end__\n',
          ),
        );
        final results = await Future.wait([background, refresh]);
        expect(executeCount, 2);
        for (final runtimes in results) {
          final claude = runtimes.firstWhere(
            (r) => r.definition.id == 'cli:claude',
          );
          expect(claude.status, AgentRuntimeStatus.updateAvailable);
          expect(claude.latestVersion, '1.2.0');
        }
      },
    );

    test(
      'readUsage streams per-agent updates as lines arrive on SSH stdout',
      () async {
        final client = MockSshClient();
        final discovery = _MockDiscovery();
        final session = _remoteSession(client, connectionId: 922);
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
        final stdout = StreamController<Uint8List>();
        final done = Completer<void>();
        final exec = _MockExecSession();
        when(() => exec.channel).thenReturn(MockUnderlyingSshChannel());
        when(() => exec.stdout).thenAnswer((_) => stdout.stream);
        when(() => exec.stderr)
            .thenAnswer((_) => const Stream<Uint8List>.empty());
        when(() => exec.done).thenAnswer((_) => done.future);
        when(() => exec.exitCode).thenReturn(0);
        when(exec.close).thenReturn(null);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => exec);

        final claude = AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions[0],
          status: AgentRuntimeStatus.installed,
          installedVersion: '2.0.0',
          executablePath: '/usr/local/bin/claude',
        );
        final copilot = AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions[1],
          status: AgentRuntimeStatus.installed,
          installedVersion: '1.0.0',
          executablePath: '/usr/local/bin/copilot',
        );

        final partials = <Map<String, AgentUsage>>[];
        final service = _unlockedManagementService(discovery);
        final pending = service.readUsage(session, [
          claude,
          copilot,
        ], onUpdate: partials.add);
        await pumpEventQueue();

        stdout.add(
          Uint8List.fromList(
            utf8.encode(
              '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"5 hours","usedPercent":20}]}\n',
            ),
          ),
        );
        await pumpEventQueue();

        expect(partials, hasLength(1));
        expect(partials.single.keys, ['cli:claude']);
        expect(
          partials.single['cli:claude']?.status,
          AgentUsageStatus.available,
        );

        stdout.add(
          Uint8List.fromList(
            utf8.encode(
              '__monkeyssh_usage__={"id":"copilot","status":"available","windows":[{"label":"Premium requests","usedPercent":40}]}\n',
            ),
          ),
        );
        await stdout.close();
        done.complete();

        final full = await pending;
        expect(partials, hasLength(2));
        expect(
          partials.last.keys,
          unorderedEquals(['cli:claude', 'cli:copilot']),
        );
        expect(full['cli:claude']?.status, AgentUsageStatus.available);
        expect(full['cli:copilot']?.status, AgentUsageStatus.available);
      },
    );

    test('readUsage replays partial updates to late listeners and stops on revoked access', () async {
      final client = MockSshClient();
      final discovery = _MockDiscovery();
      final session = _remoteSession(client, connectionId: 923);
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      final stdout = StreamController<Uint8List>();
      final stderr = StreamController<Uint8List>();
      final done = Completer<void>();
      final exec = _MockExecSession();
      when(() => exec.channel).thenReturn(MockUnderlyingSshChannel());
      when(() => exec.stdout).thenAnswer((_) => stdout.stream);
      when(() => exec.stderr).thenAnswer((_) => stderr.stream);
      when(() => exec.done).thenAnswer((_) => done.future);
      when(() => exec.exitCode).thenReturn(0);
      when(exec.close).thenReturn(null);
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => exec);

      final claude = AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions[0],
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0.0',
        executablePath: '/usr/local/bin/claude',
      );
      final copilot = AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions[1],
        status: AgentRuntimeStatus.installed,
        installedVersion: '1.0.0',
        executablePath: '/usr/local/bin/copilot',
      );

      var allowed = true;
      final service = AgentManagementService(
        discovery,
        canManageAgents: () async => allowed,
      );
      final firstPartials = <Map<String, AgentUsage>>[];
      final secondPartials = <Map<String, AgentUsage>>[];
      final first = service.readUsage(session, [
        claude,
        copilot,
      ], onUpdate: firstPartials.add);
      await pumpEventQueue();

      // Fragment a stdout record with interleaved stderr noise and an
      // oversized discarded line before the valid record.
      stdout
        ..add(Uint8List.fromList(utf8.encode('${'x' * 70000}\n')))
        ..add(
          Uint8List.fromList(
            utf8.encode('__monkeyssh_usage__={"id":"claude",'),
          ),
        );
      stderr.add(Uint8List.fromList(utf8.encode('stderr warning fragment\n')));
      stdout.add(
        Uint8List.fromList(
          utf8.encode(
            '"status":"available","windows":[{"label":"5 hours","usedPercent":20}]}\n',
          ),
        ),
      );
      await pumpEventQueue();

      expect(firstPartials, hasLength(1));
      expect(firstPartials.single.keys, ['cli:claude']);

      // A second listener joining while the probe is still running gets the
      // already-emitted claude update immediately.
      final second = service.readUsage(session, [
        claude,
        copilot,
      ], onUpdate: secondPartials.add);
      await pumpEventQueue();
      expect(secondPartials, hasLength(1));
      expect(secondPartials.single.keys, ['cli:claude']);

      // Revoking Pro access blocks subsequent partial updates.
      allowed = false;
      stdout.add(
        Uint8List.fromList(
          utf8.encode(
            '__monkeyssh_usage__={"id":"copilot","status":"available","windows":[{"label":"Premium requests","usedPercent":40}]}\n',
          ),
        ),
      );
      await stdout.close();
      await stderr.close();
      done.complete();
      await Future.wait([first, second]);

      expect(firstPartials, hasLength(1));
      expect(secondPartials, hasLength(1));
    });

    test('readUsage replays synchronously cached partial usage to late listeners before stdout arrives', () async {
      final client = MockSshClient();
      final discovery = _MockDiscovery();
      final session = _remoteSession(client, connectionId: 926);
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');

      final claude = AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions[0],
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0.0',
        executablePath: '/usr/local/bin/claude',
      );
      final copilot = AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions[1],
        status: AgentRuntimeStatus.installed,
        installedVersion: '1.0.0',
        executablePath: '/usr/local/bin/copilot',
      );

      final stdout = StreamController<Uint8List>();
      final done = Completer<void>();
      final slowExec = _MockExecSession();
      when(() => slowExec.channel).thenReturn(MockUnderlyingSshChannel());
      when(() => slowExec.stdout).thenAnswer((_) => stdout.stream);
      when(() => slowExec.stderr)
          .thenAnswer((_) => const Stream<Uint8List>.empty());
      when(() => slowExec.done).thenAnswer((_) => done.future);
      when(() => slowExec.exitCode).thenReturn(0);
      when(slowExec.close).thenReturn(null);

      var execCall = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            execCall++;
            if (execCall == 1) {
              return _execOutput(
                '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"5 hours","usedPercent":10}]}\n',
              );
            }
            return slowExec;
          });

      final service = _unlockedManagementService(discovery);
      await service.readUsage(session, [claude]);

      final firstPartials = <Map<String, AgentUsage>>[];
      final secondPartials = <Map<String, AgentUsage>>[];
      final first = service.readUsage(session, [
        claude,
        copilot,
      ], onUpdate: firstPartials.add);
      await pumpEventQueue();
      expect(firstPartials, hasLength(1));
      expect(firstPartials.single.keys, ['cli:claude']);

      // Late-joining listener before any stdout arrives must immediately
      // receive the cached claude snapshot.
      final second = service.readUsage(session, [
        claude,
        copilot,
      ], onUpdate: secondPartials.add);
      await pumpEventQueue();
      expect(secondPartials, hasLength(1));
      expect(secondPartials.single.keys, ['cli:claude']);

      stdout.add(
        Uint8List.fromList(
          utf8.encode(
            '__monkeyssh_usage__={"id":"copilot","status":"available","windows":[{"label":"Premium requests","usedPercent":30}]}\n',
          ),
        ),
      );
      await stdout.close();
      done.complete();
      await Future.wait([first, second]);
      expect(secondPartials, hasLength(2));
    });

    test(
      'Windows metadata probe computes runspace cap outside parentheses',
      () {
        final script = decodeEncodedPowerShell(
          buildAgentMetadataProbeCommand(
            agentRuntimeDefinitions,
            windows: true,
          ),
        );
        expect(script, isNot(contains('(if (')));
        expect(
          script,
          contains(r'$__flMetaRs = if ($__flCustomNpmReg) { 4 } else { 12 };'),
        );
      },
    );

    test(
      'invalidateResolvedPath forgets where native chat agents were',
      () async {
        final client = MockSshClient();
        final discovery = _MockDiscovery();
        final session = _remoteSession(client, connectionId: 925);
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
        when(() => discovery.invalidateSession(session)).thenReturn(null);
        var folder = '/old/bin';
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) async => _execOutput(
            'claude-agent-acp\u001f$folder/claude-agent-acp\n'
            '$acpExecutableProbeCompleteMarker\n',
          ),
        );
        Future<Map<String, String>> launch() => loadAcpRemoteExecutables(
          session,
          launching: acpClaudeAgentProvider,
        );

        expect(await launch(), {
          'claude-agent-acp': '/old/bin/claude-agent-acp',
        });
        folder = '/new/bin';
        expect(await launch(), {
          'claude-agent-acp': '/old/bin/claude-agent-acp',
        });
        _unlockedManagementService(discovery).invalidateResolvedPath(session);
        expect(await launch(), {
          'claude-agent-acp': '/new/bin/claude-agent-acp',
        });
      },
    );

    test('invalidateResolvedPath prevents stale probes from poisoning cache or reusing in-flight refresh', () async {
      final client = MockSshClient();
      final discovery = _MockDiscovery();
      final session = _remoteSession(client, connectionId: 924);
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(() => discovery.invalidateSession(session)).thenReturn(null);
      final staleBatchGate = Completer<SSHSession>();
      final commands = <String>[];
      var batchCalls = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) {
            final command = invocation.positionalArguments.first as String;
            commands.add(command);
            if (command.contains('__monkeyssh_agent_path__')) {
              batchCalls++;
              if (batchCalls == 1) {
                return staleBatchGate.future;
              }
              return Future.value(
                _execOutput(
                  '__monkeyssh_agent_env_path__=/fresh/bin:/usr/bin:/bin\n'
                  '__monkeyssh_agent_runtime__=cli:claude\n'
                  '__monkeyssh_agent_path__=/fresh/bin/claude\n'
                  '__monkeyssh_agent_version__=3.0.0\n'
                  '__monkeyssh_agent_runtime_end__\n',
                ),
              );
            }
            return Future.value(
              _execOutput(
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_latest__=3.0.0\n'
                '__monkeyssh_agent_runtime_end__\n',
              ),
            );
          });

      final service = _unlockedManagementService(discovery);
      final staleCheck = service.checkForUpdates(session);
      await pumpEventQueue();
      expect(batchCalls, 1);

      // Invalidating bumps the probe revision while staleCheck is in flight.
      service.invalidateResolvedPath(session);

      // Starting refreshAll after invalidation must NOT attach to staleCheck.
      final freshFuture = service.refreshAll(session);
      await pumpEventQueue();

      // Let staleCheck finish with stale PATH and version; its revision is
      // stale, so it must not poison caches, and refreshAll must execute its
      // own fresh probe with login profiles (batchCalls == 2).
      staleBatchGate.complete(
        _execOutput(
          '__monkeyssh_agent_env_path__=/stale/bin:/usr/bin:/bin\n'
          '__monkeyssh_agent_runtime__=cli:claude\n'
          '__monkeyssh_agent_path__=/stale/bin/claude\n'
          '__monkeyssh_agent_version__=1.0.0\n'
          '__monkeyssh_agent_runtime_end__\n',
        ),
      );
      await staleCheck;
      final fresh = await freshFuture;

      expect(batchCalls, 2);
      final batchCommands = [
        for (final cmd in commands)
          if (cmd.contains('__monkeyssh_agent_path__')) cmd,
      ];
      expect(batchCommands, hasLength(2));
      expect(batchCommands[1], contains('__fl_profile_path='));
      expect(batchCommands[1], isNot(contains('/stale/bin')));
      expect(
        fresh
            .firstWhere((r) => r.definition.id == 'cli:claude')
            .installedVersion,
        '3.0.0',
      );
      expect(
        service
            .cachedState(session)
            ?.runtimes
            .firstWhere((r) => r.definition.id == 'cli:claude')
            .installedVersion,
        '3.0.0',
      );
    });

    test('readUsage over MonkeyMux returns buffered usage without opening SSH exec', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      final session = _remoteSession(client, connectionId: 925)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'main';
      final monkeyMux = _MockMonkeyMuxService();
      when(() => monkeyMux.supportsRunCommandOptions(session, 'main'))
          .thenAnswer((_) async => true);
      when(
        () => monkeyMux.runClientCommand(
          session,
          'main',
          any(),
          priority: any(named: 'priority'),
          stdin: any(named: 'stdin'),
          timeout: any(named: 'timeout'),
          keepPartialOutputOnTimeout: any(named: 'keepPartialOutputOnTimeout'),
        ),
      ).thenAnswer(
        (_) async => const TerminalClientCommandResult(
          output: '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"5 hours","usedPercent":15}]}\n',
          exitCode: 0,
        ),
      );

      final service = _unlockedManagementService(
        _MockDiscovery(),
        monkeyMux: monkeyMux,
      );
      final claude = AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions[0],
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0.0',
        executablePath: '/usr/local/bin/claude',
      );
      final usage = await service.readUsage(session, [claude]);
      expect(usage['cli:claude']?.status, AgentUsageStatus.available);
      verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
    });

    test('POSIX probes avoid npm list, brew list, and cursor-agent --version on fast paths and parse JSON safely', () async {
      final nodePath = (Process.runSync('which', ['node']).stdout as String)
          .trim();
      expect(nodePath, isNotEmpty, reason: 'node must be available on PATH');
      final root = await Directory.systemTemp.createTemp(
        'monkeyssh-fast-path-',
      );
      addTearDown(() => root.delete(recursive: true));
      final npmRoot = Directory('${root.path}/node');
      final bin = Directory('${npmRoot.path}/bin')..createSync(recursive: true);
      final nm = Directory('${npmRoot.path}/lib/node_modules')
        ..createSync(recursive: true);
      Directory('${nm.path}/npm').createSync(recursive: true);
      final acpDef = agentStandaloneAcpRuntimeDefinitions.first;
      final acpPkg = Directory('${nm.path}/${acpDef.packageName}')
        ..createSync(recursive: true);
      // Put a nested "version" field before the top-level "version" to ensure
      // JSON parsing reads the real package version rather than a regex match.
      File('${acpPkg.path}/package.json').writeAsStringSync(
        jsonEncode({
          'name': acpDef.packageName,
          'scripts': {'version': '9.9.9'},
          'version': '2.3.4',
        }),
      );
      final acpEntry = File('${acpPkg.path}/index.js')
        ..writeAsStringSync('#!/bin/sh\nexit 1\n');
      Link('${bin.path}/${acpDef.executableNames.first}')
          .createSync(acpEntry.path);

      // Symlink real node for JSON package.json parsing; sentinels fail the
      // test if npm list, brew list, or cursor-agent --version are invoked.
      Link('${bin.path}/node').createSync(nodePath);
      final slowCalled = File('${root.path}/slow-called');
      final npmBin = File('${bin.path}/npm')
        ..writeAsStringSync(
          '#!/bin/sh\necho "npm \$*" >> "${slowCalled.path}"\nexit 1\n',
        );
      final brewBin = File('${bin.path}/brew')
        ..writeAsStringSync(
          '#!/bin/sh\necho "brew \$*" >> "${slowCalled.path}"\nexit 1\n',
        );
      final curlBin = File('${bin.path}/curl')
        ..writeAsStringSync('#!/bin/sh\necho \'{"version":"2.5.0"}\'\n');

      final cursorDir = Directory(
        '${root.path}/.local/share/cursor-agent/versions/2026.12.04-abc1234',
      )..createSync(recursive: true);
      final cursorTarget = File('${cursorDir.path}/cursor-agent')
        ..writeAsStringSync(
          '#!/bin/sh\necho "cursor \$*" >> "${slowCalled.path}"\nexit 1\n',
        );
      Link('${bin.path}/cursor-agent').createSync(cursorTarget.path);

      final hermesKeg = Directory(
        '${root.path}/brew/Cellar/hermes-agent/0.25.0/bin',
      )..createSync(recursive: true);
      final hermesTarget = File('${hermesKeg.path}/hermes')
        ..writeAsStringSync('#!/bin/sh\necho 0.25.0\n');
      Link('${bin.path}/hermes').createSync(hermesTarget.path);

      await Process.run('chmod', [
        '+x',
        acpEntry.path,
        npmBin.path,
        brewBin.path,
        curlBin.path,
        cursorTarget.path,
        hermesTarget.path,
      ]);

      final cursorDef = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:cursor',
      );
      final hermesDef = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:hermes',
      );
      final batchScript = File('${root.path}/batch.sh')
        ..writeAsStringSync(
          buildAgentBatchProbeCommand(
            [acpDef, cursorDef],
            windows: false,
            resolvedPath: '${bin.path}:/usr/bin:/bin',
          ),
        );
      final batchResult = await Process.run(
        'bash',
        [batchScript.path],
        environment: {
          'HOME': root.path,
          'PATH': '${bin.path}:/usr/bin:/bin',
          ...hostScriptShell,
        },
        includeParentEnvironment: false,
      );
      expect(batchResult.exitCode, 0, reason: '${batchResult.stderr}');
      final batchSnapshots = parseAgentBatchProbeOutput(
        batchResult.stdout as String,
      );
      expect(batchSnapshots[acpDef.id]?.versionOutput, '2.3.4');
      expect(batchSnapshots[cursorDef.id]?.versionOutput, '2026.12.04-abc1234');

      final metaScript = File('${root.path}/meta.sh')
        ..writeAsStringSync(
          buildAgentMetadataProbeCommand(
            [acpDef, hermesDef],
            windows: false,
            resolvedPath: '${bin.path}:/usr/bin:/bin',
          ),
        );
      final metaResult = await Process.run(
        'bash',
        [metaScript.path],
        environment: {
          'HOME': root.path,
          'PATH': '${bin.path}:/usr/bin:/bin',
          ...hostScriptShell,
        },
        includeParentEnvironment: false,
      );
      expect(metaResult.exitCode, 0, reason: '${metaResult.stderr}');
      final metaSnapshots = parseAgentMetadataProbeOutput(
        metaResult.stdout as String,
      );
      expect(metaSnapshots[acpDef.id]?.detectionSource, 'npm global');
      expect(metaSnapshots[acpDef.id]?.installedVersionOutput, '2.3.4');
      expect(
        parseAgentVersion(metaSnapshots[acpDef.id]?.latestVersionOutput ?? ''),
        '2.5.0',
      );
      expect(metaSnapshots[hermesDef.id]?.detectionSource, 'Homebrew');
      expect(metaSnapshots[hermesDef.id]?.installedVersionOutput, '0.25.0');
      expect(
        slowCalled.existsSync(),
        isFalse,
        reason: slowCalled.existsSync() ? slowCalled.readAsStringSync() : null,
      );
    }, skip: Platform.isWindows);

    test(
      'POSIX metadata expands ~/.npm-global and ${r'${HOME}'} prefixes and never leaks to public curl under custom npm config',
      () async {
        final nodePath = (Process.runSync('which', ['node']).stdout as String)
            .trim();
        expect(nodePath, isNotEmpty);
        final root = await Directory.systemTemp.createTemp(
          'monkeyssh-npm-config-',
        );
        addTearDown(() => root.delete(recursive: true));
        final bin = Directory('${root.path}/bin')..createSync(recursive: true);
        Link('${bin.path}/node').createSync(nodePath);

        final acpDef = agentStandaloneAcpRuntimeDefinitions.first;
        for (final prefix in ['~/.npm-global', r'${HOME}/.npm-global']) {
          final prefixDir = Directory(
            '${root.path}/.npm-global/lib/node_modules/${acpDef.packageName}',
          )..createSync(recursive: true);
          File('${prefixDir.path}/package.json').writeAsStringSync(
            jsonEncode({'name': acpDef.packageName, 'version': '4.1.0'}),
          );
          File('${root.path}/.npmrc').writeAsStringSync('prefix=$prefix\n');

          final curlCalled = File('${root.path}/curl-called');
          if (curlCalled.existsSync()) curlCalled.deleteSync();
          final curlBin = File('${bin.path}/curl')
            ..writeAsStringSync(
              '#!/bin/sh\necho "curl \$*" >> "${curlCalled.path}"\necho \'{"version":"9.9.9"}\'\n',
            );
          final npmBin = File('${bin.path}/npm')
            ..writeAsStringSync('#!/bin/sh\nexit 1\n');
          await Process.run('chmod', ['+x', curlBin.path, npmBin.path]);

          final metaScript = File('${root.path}/meta.sh')
            ..writeAsStringSync(
              buildAgentMetadataProbeCommand(
                [acpDef],
                windows: false,
                resolvedPath: '${bin.path}:/usr/bin:/bin',
              ),
            );
          // 1. Default registry: resolves ~/ and ${HOME} prefix via disk without npm list.
          final defaultResult = await Process.run(
            'sh',
            [metaScript.path],
            environment: {
              'HOME': root.path,
              'PATH': '${bin.path}:/usr/bin:/bin',
              ...hostScriptShell,
            },
            includeParentEnvironment: false,
          );
          expect(defaultResult.exitCode, 0, reason: '${defaultResult.stderr}');
          final defaultSnapshots = parseAgentMetadataProbeOutput(
            defaultResult.stdout as String,
          );
          expect(
            defaultSnapshots[acpDef.id]?.detectionSource,
            'npm global',
            reason: 'prefix=$prefix',
          );
          expect(
            defaultSnapshots[acpDef.id]?.installedVersionOutput,
            '4.1.0',
            reason: 'prefix=$prefix',
          );

          // 2. Custom registry via NPM_CONFIG_REGISTRY: npm view fails and
          // must NOT fall through to public curl.
          if (curlCalled.existsSync()) curlCalled.deleteSync();
          final privateResult = await Process.run(
            'sh',
            [metaScript.path],
            environment: {
              'HOME': root.path,
              'PATH': '${bin.path}:/usr/bin:/bin',
              'NPM_CONFIG_REGISTRY': 'https://npm.internal.example/',
              ...hostScriptShell,
            },
            includeParentEnvironment: false,
          );
          expect(privateResult.exitCode, 0, reason: '${privateResult.stderr}');
          final privateSnapshots = parseAgentMetadataProbeOutput(
            privateResult.stdout as String,
          );
          expect(privateSnapshots[acpDef.id]?.latestVersionOutput, isNull);
          expect(
            curlCalled.existsSync(),
            isFalse,
            reason: curlCalled.existsSync()
                ? curlCalled.readAsStringSync()
                : null,
          );
        }
      },
      skip: Platform.isWindows,
    );

    test('readUsage streams incremental lines over MonkeyMux when run-command-stream-v1 is supported', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      final session = _remoteSession(client, connectionId: 926)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'main';
      final monkeyMux = _MockMonkeyMuxService();
      final releaseSecond = Completer<void>();
      final firstDelivered = Completer<void>();
      when(() => monkeyMux.supportsRunCommandStream(session, 'main'))
          .thenAnswer((_) async => true);
      when(
        () => monkeyMux.runStreamingClientCommand(
          session,
          'main',
          any(),
          priority: any(named: 'priority'),
          stdin: any(named: 'stdin'),
          timeout: any(named: 'timeout'),
          keepPartialOutputOnTimeout: any(named: 'keepPartialOutputOnTimeout'),
          stdoutOnly: any(named: 'stdoutOnly'),
          onStdoutChunk: any(named: 'onStdoutChunk'),
          onStderrChunk: any(named: 'onStderrChunk'),
        ),
      ).thenAnswer((invocation) async {
        final onStdout =
            invocation.namedArguments[#onStdoutChunk] as void Function(String)?;
        const firstLine =
            '__monkeyssh_usage__={"id":"claude","status":"available","windows":[{"label":"5 hours","usedPercent":20}]}\n';
        const secondLine =
            '__monkeyssh_usage__={"id":"codex","status":"available","windows":[{"label":"Weekly","usedPercent":40}]}\n';
        onStdout?.call(firstLine);
        await releaseSecond.future;
        onStdout?.call(secondLine);
        return const TerminalClientCommandResult(
          output: '$firstLine$secondLine',
          exitCode: 0,
        );
      });

      final service = _unlockedManagementService(
        _MockDiscovery(),
        monkeyMux: monkeyMux,
      );
      final claude = AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.singleWhere(
          (d) => d.id == 'cli:claude',
        ),
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0.0',
        executablePath: '/usr/local/bin/claude',
      );
      final codex = AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.singleWhere(
          (d) => d.id == 'cli:codex',
        ),
        status: AgentRuntimeStatus.installed,
        installedVersion: '0.50.0',
        executablePath: '/usr/local/bin/codex',
      );
      final partialUpdates = <Map<String, AgentUsage>>[];
      final pending = service.readUsage(
        session,
        [claude, codex],
        onUpdate: (partial) {
          partialUpdates.add(partial);
          if (partial.containsKey('cli:claude') &&
              !firstDelivered.isCompleted) {
            firstDelivered.complete();
          }
        },
      );
      await firstDelivered.future;
      expect(
        partialUpdates.last['cli:claude']?.status,
        AgentUsageStatus.available,
      );
      expect(partialUpdates.last.containsKey('cli:codex'), isFalse);
      releaseSecond.complete();
      final usage = await pending;
      expect(usage['cli:claude']?.status, AgentUsageStatus.available);
      expect(usage['cli:codex']?.status, AgentUsageStatus.available);
      verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
    });

    test('local HTTP latest cache and ownership cache skip Phase 2 on repeat checks and fail closed under custom npm', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      final session = _remoteSession(client, connectionId: 927, hostId: 51);
      final commands = <String>[];
      var customNpmMarker = '0';
      final claudeDef = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:claude',
      );
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final command = invocation.positionalArguments.first as String;
        commands.add(command);
        if (command.contains('__monkeyssh_agent_path__')) {
          return _execOutput(
            '__monkeyssh_agent_env_path__=/usr/local/bin:/usr/bin:/bin\n'
            '__monkeyssh_agent_platform__=darwin_arm64\n'
            '__monkeyssh_agent_npm_custom__=$customNpmMarker\n'
            '__monkeyssh_agent_runtime__=${claudeDef.id}\n'
            '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
            '__monkeyssh_agent_version__=2.0.0\n'
            '__monkeyssh_agent_runtime_end__\n',
          );
        }
        return _execOutput(
          '__monkeyssh_agent_runtime__=${claudeDef.id}\n'
          '__monkeyssh_agent_source__=npm global\n'
          '__monkeyssh_agent_installed__=2.0.0\n'
          '${customNpmMarker == '1' ? '__monkeyssh_agent_latest__=2.9.0\n' : ''}'
          '__monkeyssh_agent_runtime_end__\n',
        );
      });

      final httpRequests = <Uri>[];
      final mockHttp = MockClient((request) async {
        httpRequests.add(request.url);
        return http.Response('{"version":"2.5.0"}', 200);
      });
      addTearDown(mockHttp.close);

      final service = AgentManagementService(
        _MockDiscovery(),
        httpClient: mockHttp,
        canManageAgents: () async => true,
      );

      // First probe: Phase 1 + local HTTP latest + local-only Phase 2 (no remote curl/npm view).
      final first = await service.refreshAll(session);
      final firstClaude = first.singleWhere(
        (r) => r.definition.id == 'cli:claude',
      );
      expect(firstClaude.status, AgentRuntimeStatus.updateAvailable);
      expect(firstClaude.installedVersion, '2.0.0');
      expect(firstClaude.latestVersion, '2.5.0');
      expect(firstClaude.detectionSource, 'npm global');
      expect(commands, hasLength(2));
      expect(commands[1], isNot(contains('curl -fsSL')));
      expect(commands[1], isNot(contains('npm view')));
      expect(httpRequests, hasLength(1));

      // Second probe on unchanged binary: skips Phase 2 and hits HTTP cache (1 SSH call, 0 new HTTP).
      final second = await service.refreshAll(session);
      expect(
        second
            .singleWhere((r) => r.definition.id == 'cli:claude')
            .latestVersion,
        '2.5.0',
      );
      expect(commands, hasLength(3));
      expect(httpRequests, hasLength(1));

      // Explicit invalidation clears ownership + bypasses latest cache; custom npm=1
      // must never query public registry.npmjs.org locally.
      customNpmMarker = '1';
      service.invalidateResolvedPath(session);
      final third = await service.refreshAll(session);
      final thirdClaude = third.singleWhere(
        (r) => r.definition.id == 'cli:claude',
      );
      expect(thirdClaude.latestVersion, '2.9.0');
      expect(commands, hasLength(5));
      expect(httpRequests, hasLength(1));
    });

    test('persists host snapshots to SettingsService across service restarts while keeping quotas session-bound', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settings = SettingsService(db);
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      final session1 = _remoteSession(client, connectionId: 930, hostId: 88);
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.first as String;
            if (command.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
                '__monkeyssh_agent_version__=2.1.0\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:claude\n'
              '__monkeyssh_agent_source__=npm global\n'
              '__monkeyssh_agent_latest__=2.2.0\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });

      final service1 = AgentManagementService(
        _MockDiscovery(),
        settings: settings,
        canManageAgents: () async => true,
      );
      await service1.ensureDiskCacheLoaded();
      await service1.refreshAll(session1);
      await pumpEventQueue();

      // Simulate app restart with a fresh service and new connectionId to same hostId.
      final service2 = AgentManagementService(
        _MockDiscovery(),
        settings: settings,
        canManageAgents: () async => true,
      );
      await service2.ensureDiskCacheLoaded();
      final session2 = _remoteSession(client, connectionId: 931, hostId: 88);
      final hydrated = service2.cachedState(session2);
      expect(hydrated, isNotNull);
      final claude = hydrated!.runtimes.singleWhere(
        (r) => r.definition.id == 'cli:claude',
      );
      expect(claude.status, AgentRuntimeStatus.updateAvailable);
      expect(claude.installedVersion, '2.1.0');
      expect(claude.latestVersion, '2.2.0');
      expect(claude.executablePath, '/usr/local/bin/claude');
      expect(hydrated.usage, isEmpty);
    });

    test(
      'POSIX batch probe streams fast agents before slow agents exit',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'monkeyssh-stream-batch-',
        );
        addTearDown(() => root.delete(recursive: true));
        final bin = Directory('${root.path}/bin')..createSync(recursive: true);
        final gate = File('${root.path}/release-slow');
        final fastBin = File('${bin.path}/fast-cli')
          ..writeAsStringSync('#!/bin/sh\necho "1.0.0"\n');
        final slowBin = File('${bin.path}/slow-cli')
          ..writeAsStringSync(
            '#!/bin/sh\n'
            'while [ ! -f "${gate.path}" ]; do sleep 0.02; done\n'
            'echo "2.0.0"\n',
          );
        await Process.run('chmod', ['+x', fastBin.path, slowBin.path]);

        const fastDef = AgentRuntimeDefinition(
          id: 'cli:fast',
          label: 'Fast',
          kind: AgentRuntimeKind.cli,
          executableNames: ['fast-cli'],
        );
        const slowDef = AgentRuntimeDefinition(
          id: 'cli:slow',
          label: 'Slow',
          kind: AgentRuntimeKind.cli,
          executableNames: ['slow-cli'],
        );

        final command = buildAgentBatchProbeCommand(
          const [slowDef, fastDef],
          windows: false,
          resolvedPath: '${bin.path}:/usr/bin:/bin',
        );
        final process = await Process.start('sh', ['-c', command]);
        final fastSeen = Completer<void>();
        final stdoutDone = Completer<void>();
        final buffer = StringBuffer();
        final sub = process.stdout
            .transform(utf8.decoder)
            .listen(
              (chunk) {
                buffer.write(chunk);
                final parsed = parseAgentBatchProbeOutput(buffer.toString());
                if (parsed.containsKey('cli:fast') && !fastSeen.isCompleted) {
                  fastSeen.complete();
                }
              },
              onDone: stdoutDone.complete,
              onError: stdoutDone.completeError,
            );
        addTearDown(sub.cancel);

        // Fast agent must arrive while slow agent is still blocked on the gate.
        await fastSeen.future.timeout(const Duration(seconds: 3));
        expect(
          parseAgentBatchProbeOutput(buffer.toString()).containsKey('cli:slow'),
          isFalse,
        );
        gate.writeAsStringSync('go');
        expect(await process.exitCode.timeout(const Duration(seconds: 5)), 0);
        await stdoutDone.future.timeout(const Duration(seconds: 5));
        final all = parseAgentBatchProbeOutput(buffer.toString());
        expect(all['cli:fast']?.versionOutput, '1.0.0');
        expect(all['cli:slow']?.versionOutput, '2.0.0');
      },
      skip: Platform.isWindows,
    );

    test('POSIX parallel discovery serializes records without interleaving under stdout backpressure', () async {
      final root = Directory.systemTemp.createTempSync(
        'monkeyssh_agent_serialize_',
      );
      addTearDown(() => root.deleteSync(recursive: true));
      final bin = Directory('${root.path}/bin')..createSync();
      final definitions = <AgentRuntimeDefinition>[];
      final expectedVersions = <String, String>{};
      // 12 KB per worker x 8 workers = 96 KB > default 64 KB OS pipe buffer,
      // forcing stdout backpressure while all workers finish concurrently.
      final padding = 'x' * 12000;
      for (var i = 0; i < 8; i += 1) {
        final id = 'cli:worker$i';
        final name = 'worker-$i-cli';
        final version = '1.0.$i-$padding';
        expectedVersions[id] = version;
        final script = File('${bin.path}/$name')
          ..writeAsStringSync('#!/bin/sh\nprintf "%s\\n" "$version"\n');
        await Process.run('chmod', ['+x', script.path]);
        definitions.add(
          AgentRuntimeDefinition(
            id: id,
            label: 'Worker $i',
            kind: AgentRuntimeKind.cli,
            executableNames: [name],
          ),
        );
      }

      final command = buildAgentBatchProbeCommand(
        definitions,
        windows: false,
        resolvedPath: '${bin.path}:/usr/bin:/bin',
      );
      expect(command, isNot(contains('__fl_emit')));
      expect(command, isNot(contains('.lock')));

      // The shells run side by side, so that their pauses overlap.
      final runs = <(String, Process, Future<String>)>[];
      for (final shell in [
        '/bin/sh',
        'bash',
        if (File('/bin/zsh').existsSync()) '/bin/zsh',
      ]) {
        final process = await Process.start(shell, ['-c', command]);
        final done = Completer<String>();
        final buffer = StringBuffer();
        var pausedOnce = false;
        late final StreamSubscription<String> sub;
        sub = process.stdout
            .transform(utf8.decoder)
            .listen(
              (chunk) {
                buffer.write(chunk);
                if (!pausedOnce) {
                  pausedOnce = true;
                  sub.pause(
                    Future<void>.delayed(const Duration(milliseconds: 250)),
                  );
                }
              },
              onDone: () => done.complete(buffer.toString()),
              onError: done.completeError,
            );
        addTearDown(sub.cancel);
        runs.add((shell, process, done.future));
      }

      for (final (shell, process, done) in runs) {
        expect(
          await process.exitCode.timeout(const Duration(seconds: 10)),
          0,
          reason: 'shell=$shell',
        );
        final output = await done.timeout(const Duration(seconds: 5));

        // Verify strict non-interleaved record framing line by line.
        String? activeId;
        final seenIds = <String>{};
        for (final line in const LineSplitter().convert(output)) {
          if (line.startsWith('__monkeyssh_agent_runtime__=')) {
            expect(
              activeId,
              isNull,
              reason:
                  'shell=$shell interleaved record start before previous end',
            );
            activeId = line.substring('__monkeyssh_agent_runtime__='.length);
            expect(seenIds.add(activeId), isTrue, reason: 'shell=$shell');
          } else if (line == '__monkeyssh_agent_runtime_end__') {
            expect(activeId, isNotNull, reason: 'shell=$shell');
            activeId = null;
          } else if (line.startsWith('__monkeyssh_agent_version__=')) {
            expect(activeId, isNotNull, reason: 'shell=$shell');
            expect(
              line.substring('__monkeyssh_agent_version__='.length).trim(),
              expectedVersions[activeId],
              reason: 'shell=$shell id=$activeId',
            );
          }
        }
        expect(activeId, isNull, reason: 'shell=$shell');
        expect(seenIds, expectedVersions.keys.toSet(), reason: 'shell=$shell');

        final parsed = parseAgentBatchProbeOutput(output);
        for (final entry in expectedVersions.entries) {
          expect(
            parsed[entry.key]?.versionOutput,
            entry.value,
            reason: 'shell=$shell id=${entry.key}',
          );
        }
      }
    }, skip: Platform.isWindows);

    test('Windows batch probe emits npm custom marker with a PowerShell subexpression', () {
      final script = decodeEncodedPowerShell(
        buildAgentBatchProbeCommand([
          agentCliRuntimeDefinitions.first,
        ], windows: true),
      );
      expect(script, contains(r'$(if($__flCustomNpmReg){"1"}else{"0"})'));
      expect(script, isNot(contains(r'+(if($__flCustomNpmReg)')));
    });

    test('cachedState falls back to host snapshot when reconnected connection cache only has failed rows', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      final session1 = _remoteSession(client, connectionId: 940, hostId: 77);
      var failProbes = false;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            if (failProbes) {
              throw Exception('network hiccup');
            }
            final command = invocation.positionalArguments.first as String;
            if (command.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
                '__monkeyssh_agent_version__=2.1.0\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:claude\n'
              '__monkeyssh_agent_source__=npm global\n'
              '__monkeyssh_agent_latest__=2.2.0\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });

      final service = _unlockedManagementService(_MockDiscovery());
      await service.refreshAll(session1);

      // Reconnect with a new connectionId where the first probe fails.
      failProbes = true;
      final session2 = _remoteSession(client, connectionId: 941, hostId: 77);
      final failed = await service.refreshAll(session2);
      expect(
        failed.every((r) => r.status == AgentRuntimeStatus.failed),
        isTrue,
      );

      final cached = service.cachedState(session2);
      expect(cached, isNotNull);
      final claude = cached!.runtimes.singleWhere(
        (r) => r.definition.id == 'cli:claude',
      );
      expect(claude.status, AgentRuntimeStatus.updateAvailable);
      expect(claude.installedVersion, '2.1.0');
      expect(cached.usage, isEmpty);
    });

    test('superseded background probe stops emitting discovery progress after revision bump', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      final session = _remoteSession(client, connectionId: 942, hostId: 78)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'main';
      final monkeyMux = _MockMonkeyMuxService();
      when(() => monkeyMux.supportsRunCommandStream(session, 'main'))
          .thenAnswer((_) async => true);

      final releaseSecond = Completer<void>();
      final firstEmitted = Completer<void>();
      when(
        () => monkeyMux.runStreamingClientCommand(
          session,
          'main',
          any(),
          priority: any(named: 'priority'),
          stdin: any(named: 'stdin'),
          timeout: any(named: 'timeout'),
          keepPartialOutputOnTimeout: any(named: 'keepPartialOutputOnTimeout'),
          stdoutOnly: any(named: 'stdoutOnly'),
          onStdoutChunk: any(named: 'onStdoutChunk'),
          onStderrChunk: any(named: 'onStderrChunk'),
        ),
      ).thenAnswer((invocation) async {
        final onStdout =
            invocation.namedArguments[#onStdoutChunk] as void Function(String)?;
        const first =
            '__monkeyssh_agent_runtime__=cli:claude\n'
            '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
            '__monkeyssh_agent_version__=1.0.0\n'
            '__monkeyssh_agent_runtime_end__\n';
        const second =
            '__monkeyssh_agent_runtime__=cli:codex\n'
            '__monkeyssh_agent_path__=/usr/local/bin/codex\n'
            '__monkeyssh_agent_version__=0.1.0\n'
            '__monkeyssh_agent_runtime_end__\n';
        onStdout?.call(first);
        await releaseSecond.future;
        onStdout?.call(second);
        return const TerminalClientCommandResult(
          output: '$first$second',
          exitCode: 0,
        );
      });

      final service = _unlockedManagementService(
        _MockDiscovery(),
        monkeyMux: monkeyMux,
      );
      final progressEvents = <List<AgentRuntimeInfo>>[];
      final sub = service.watchDiscoveryProgress(session)!.listen((partial) {
        progressEvents.add(partial);
        if (!firstEmitted.isCompleted) firstEmitted.complete();
      });
      addTearDown(sub.cancel);

      final bgProbe = service.checkForUpdates(session);
      await firstEmitted.future;
      expect(progressEvents, hasLength(1));

      // Explicit Refresh invalidates the probe revision before the second chunk arrives.
      service.invalidateResolvedPath(session);
      releaseSecond.complete();
      await bgProbe;
      await pumpEventQueue();

      expect(progressEvents, hasLength(1));
    });

    test('ownership cache does not cache empty detectionSource from failed metadata reads', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      final session = _remoteSession(client, connectionId: 943, hostId: 79);
      var metadataAttempt = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.first as String;
            if (command.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_platform__=darwin_arm64\n'
                '__monkeyssh_agent_npm_custom__=0\n'
                '__monkeyssh_agent_runtime__=acp:claude\n'
                '__monkeyssh_agent_path__=/usr/local/bin/claude-agent-acp\n'
                '__monkeyssh_agent_version__=0.10.0\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            metadataAttempt++;
            if (metadataAttempt == 1) {
              // Simulate a failed/timed-out ownership read: record emitted without source.
              return _execOutput(
                '__monkeyssh_agent_runtime__=acp:claude\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=acp:claude\n'
              '__monkeyssh_agent_source__=npm global\n'
              '__monkeyssh_agent_installed__=0.10.0\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });

      final mockHttp = MockClient(
        (_) async => http.Response('{"version":"0.12.0"}', 200),
      );
      addTearDown(mockHttp.close);

      final service = AgentManagementService(
        _MockDiscovery(),
        httpClient: mockHttp,
        canManageAgents: () async => true,
      );

      final first = await service.refreshAll(session);
      final firstAcp = first.singleWhere(
        (r) => r.definition.id == 'acp:claude',
      );
      expect(firstAcp.detectionSource, 'PATH');
      expect(firstAcp.managedByPackageManager, isFalse);
      expect(metadataAttempt, 1);

      // Next probe must retry ownership because the first read had no positive source.
      final second = await service.refreshAll(session);
      final secondAcp = second.singleWhere(
        (r) => r.definition.id == 'acp:claude',
      );
      expect(metadataAttempt, 2);
      expect(secondAcp.detectionSource, 'npm global');
      expect(secondAcp.managedByPackageManager, isTrue);

      // Third probe now has positively cached ownership and skips Phase 2.
      await service.refreshAll(session);
      expect(metadataAttempt, 2);
    });

    test('readUsage separates in-flight and cached reads when installedVersion changes at the same path', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      final session = _remoteSession(client, connectionId: 944, hostId: 80);
      final releaseFirst = Completer<void>();
      final firstStarted = Completer<void>();
      final observedCommands = <String>[];

      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.first as String;
            observedCommands.add(command);
            if (observedCommands.length == 1) {
              firstStarted.complete();
              await releaseFirst.future;
              return _execOutput(
                '__monkeyssh_usage__={"id":"opencode","status":"available","windows":[{"label":"Daily","usedPercent":10}]}\n',
              );
            }
            return _execOutput(
              '__monkeyssh_usage__={"id":"opencode","status":"available","windows":[{"label":"Daily","usedPercent":55}]}\n',
            );
          });

      final opencodeDef = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:opencode',
      );
      final v1 = AgentRuntimeInfo(
        definition: opencodeDef,
        status: AgentRuntimeStatus.installed,
        installedVersion: '1.2.0',
        executablePath: '/usr/local/bin/opencode',
      );
      final v2 = AgentRuntimeInfo(
        definition: opencodeDef,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0.0',
        executablePath: '/usr/local/bin/opencode',
      );

      final service = _unlockedManagementService(_MockDiscovery());
      final firstFuture = service.readUsage(session, [v1]);
      await firstStarted.future;

      // Different version at the same path must not join the in-flight v1 read
      // and must not reuse v1's cached usage once v1 finishes.
      final secondFuture = service.readUsage(session, [v2]);
      releaseFirst.complete();

      final firstResult = await firstFuture;
      final secondResult = await secondFuture;
      expect(observedCommands, hasLength(2));
      expect(firstResult['cli:opencode']?.windows.first.usedPercent, 10);
      expect(secondResult['cli:opencode']?.windows.first.usedPercent, 55);
    });

    test('host snapshot cache evicts the oldest checkedAt host after newest-first disk hydration', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settings = SettingsService(db);
      final base = DateTime(2026, 12, 6, 12);
      final claudeDef = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:claude',
      );
      final seeded = <int, AgentHostRuntimeSnapshot>{
        for (var hostId = 1; hostId <= agentMaxPersistedHosts; hostId++)
          hostId: (
            checkedAt: base.add(Duration(minutes: hostId)),
            endpointFingerprint: buildAgentHostEndpointFingerprint(
              hostId: hostId,
              config: const SshConnectionConfig(
                hostname: 'agent.example.com',
                port: 22,
                username: 'dev',
              ),
            ),
            runtimes: [
              AgentRuntimeInfo(
                definition: claudeDef,
                status: AgentRuntimeStatus.installed,
                installedVersion: '2.0.$hostId',
                executablePath: '/usr/local/bin/claude',
              ),
            ],
          ),
      };
      await settings.setJson(
        SettingKeys.agentRuntimeSnapshots,
        serializeAllHostRuntimeSnapshots(seeded),
      );

      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.first as String;
            if (command.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_platform__=darwin_arm64\n'
                '__monkeyssh_agent_npm_custom__=0\n'
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
                '__monkeyssh_agent_version__=2.9.9\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:claude\n'
              '__monkeyssh_agent_source__=npm global\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });

      final now = base.add(const Duration(minutes: agentMaxPersistedHosts + 1));
      final service = AgentManagementService(
        _MockDiscovery(),
        settings: settings,
        now: () => now,
        canManageAgents: () async => true,
      );
      await service.ensureDiskCacheLoaded();

      final newHostSession = _remoteSession(
        client,
        connectionId: 945,
        hostId: 99,
      );
      await service.refreshAll(newHostSession);
      await pumpEventQueue();

      // Host 1 had the oldest checkedAt; host 32 (newest previously persisted)
      // and host 99 (newly probed) must both remain cached and persisted.
      expect(
        service.cachedState(
          _remoteSession(client, connectionId: 946, hostId: 1),
        ),
        isNull,
      );
      expect(
        service.cachedState(
          _remoteSession(
            client,
            connectionId: 947,
            hostId: agentMaxPersistedHosts,
          ),
        ),
        isNotNull,
      );
      expect(
        service.cachedState(
          _remoteSession(client, connectionId: 948, hostId: 99),
        ),
        isNotNull,
      );

      final persisted = await settings.getJson(
        SettingKeys.agentRuntimeSnapshots,
      );
      expect(persisted, isNotNull);
      expect(persisted!.containsKey('1'), isFalse);
      expect(persisted.containsKey('$agentMaxPersistedHosts'), isTrue);
      expect(persisted.containsKey('99'), isTrue);
    });

    test('host snapshot persistence waits for disk hydration before writing merged map', () async {
      final base = DateTime(2026, 12, 6, 12);
      final claudeDef = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:claude',
      );
      final hydratedPayload = serializeAllHostRuntimeSnapshots({
        10: (
          checkedAt: base,
          endpointFingerprint: buildAgentHostEndpointFingerprint(
            hostId: 10,
            config: const SshConnectionConfig(
              hostname: 'agent.example.com',
              port: 22,
              username: 'dev',
            ),
          ),
          runtimes: [
            AgentRuntimeInfo(
              definition: claudeDef,
              status: AgentRuntimeStatus.installed,
              installedVersion: '2.0.10',
              executablePath: '/usr/local/bin/claude',
            ),
          ],
        ),
      });

      final hydrationCompleter = Completer<Map<String, dynamic>?>();
      final writtenPayloads = <Map<String, dynamic>>[];
      final mockSettings = _MockSettingsService();
      when(() => mockSettings.getJson(SettingKeys.agentRuntimeSnapshots))
          .thenAnswer((_) => hydrationCompleter.future);
      when(
        () => mockSettings.setJson(SettingKeys.agentRuntimeSnapshots, any()),
      ).thenAnswer((invocation) async {
        writtenPayloads.add(
          Map<String, dynamic>.from(invocation.positionalArguments[1] as Map),
        );
      });

      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.first as String;
            if (command.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_platform__=darwin_arm64\n'
                '__monkeyssh_agent_npm_custom__=0\n'
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
                '__monkeyssh_agent_version__=2.0.20\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:claude\n'
              '__monkeyssh_agent_source__=npm global\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });

      final service = AgentManagementService(
        _MockDiscovery(),
        settings: mockSettings,
        now: () => base.add(const Duration(minutes: 5)),
        canManageAgents: () async => true,
      );

      // Finish a live probe for host 20 before disk hydration completes.
      await service.refreshAll(
        _remoteSession(client, connectionId: 949, hostId: 20),
      );
      await pumpEventQueue();
      expect(writtenPayloads, isEmpty);

      // Complete hydration containing host 10; the deferred write must persist
      // both host 10 and host 20 together.
      hydrationCompleter.complete(hydratedPayload);
      await service.ensureDiskCacheLoaded();
      await pumpEventQueue();

      expect(writtenPayloads, hasLength(1));
      expect(writtenPayloads.single.keys, unorderedEquals(['10', '20']));
    });

    test(
      'cached POSIX PATH preserves trailing space in _envPathMarker',
      () async {
        final client = MockSshClient();
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
        final session = _remoteSession(client, connectionId: 950, hostId: 81);
        final observedCommands = <String>[];

        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              final command = invocation.positionalArguments.first as String;
              observedCommands.add(command);
              if (command.contains('__monkeyssh_agent_path__')) {
                return _execOutput(
                  '__monkeyssh_agent_env_path__=/usr/bin:/opt/agent-bin \n'
                  '__monkeyssh_agent_platform__=darwin_arm64\n'
                  '__monkeyssh_agent_npm_custom__=0\n'
                  '__monkeyssh_agent_runtime__=cli:claude\n'
                  '__monkeyssh_agent_path__=/opt/agent-bin /claude\n'
                  '__monkeyssh_agent_version__=2.1.0\n'
                  '__monkeyssh_agent_runtime_end__\n',
                );
              }
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_source__=npm global\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            });

        final service = _unlockedManagementService(_MockDiscovery());
        await service.refreshAll(session);

        expect(observedCommands.length, greaterThanOrEqualTo(2));
        expect(
          observedCommands[1],
          startsWith("export PATH='/usr/bin:/opt/agent-bin ';"),
        );
      },
    );

    test(r'Windows host env and metadata probes inspect NPM_CONFIG_PREFIX etc\npmrc and fail closed on unresolved prefixes', () {
      final batchScript = decodeEncodedPowerShell(
        buildAgentBatchProbeCommand(agentRuntimeDefinitions, windows: true),
      );
      final metaScript = decodeEncodedPowerShell(
        buildAgentMetadataProbeCommand(agentRuntimeDefinitions, windows: true),
      );

      for (final script in [batchScript, metaScript]) {
        expect(script, contains(r'$env:NPM_CONFIG_PREFIX'));
        expect(script, contains(r"Join-Path $__flNpmPrefix 'etc\npmrc'"));
        expect(script, contains(r'$__flNpmPrefixUnresolved = $true'));
        expect(
          script,
          contains(r'if ($__flNpmOverride -or $__flNpmPrefixUnresolved -or'),
        );
      }
    });

    test(
      r'Windows batch probe reports custom npm marker when NPM_CONFIG_PREFIX etc\npmrc sets a private registry',
      () async {
        final root = await Directory.systemTemp.createTemp('agent-npm-prefix-');
        addTearDown(() => root.delete(recursive: true));
        final prefixDir = Directory('${root.path}\\custom-prefix')
          ..createSync(recursive: true);
        final etcDir = Directory('${prefixDir.path}\\etc')..createSync();
        final npmrc = File('${etcDir.path}\\npmrc');

        final rawScript = decodeEncodedPowerShell(
          buildAgentBatchProbeCommand([
            agentCliRuntimeDefinitions.first,
          ], windows: true),
        );
        expect(rawScript, contains(powerShellProfilePathPreamble));
        final script = rawScript.replaceFirst(
          powerShellProfilePathPreamble,
          r"$ErrorActionPreference='SilentlyContinue'; "
          r"$ProgressPreference='SilentlyContinue'; "
          '\$env:Path=${powerShellSingleQuote(root.path)} + \';\' + '
          r"$env:SystemRoot + '\System32;' + $env:SystemRoot + '\System32\WindowsPowerShell\v1.0';",
        );
        final command = buildCompactWindowsPowerShellCommand(script);
        final batch = File('${root.path}\\probe.cmd');
        await batch.writeAsString('@echo off\r\n$command\r\n');
        final env = Map<String, String>.from(Platform.environment)
          ..removeWhere((key, _) {
            final lower = key.toLowerCase();
            return lower.startsWith('npm_config_') ||
                lower == 'userprofile' ||
                lower == 'appdata' ||
                lower == 'programdata';
          })
          ..['USERPROFILE'] = root.path
          ..['APPDATA'] = '${root.path}\\appdata'
          ..['ProgramData'] = '${root.path}\\programdata'
          ..['NPM_CONFIG_PREFIX'] = prefixDir.path;

        Future<String> runProbe(String shell) async {
          final result = await Process.run(shell, [
            if (shell == 'cmd.exe') ...[
              '/d',
              '/c',
              batch.path,
            ] else ...[
              '-NoProfile',
              '-NonInteractive',
              '-Command',
              command,
            ],
          ], environment: env).timeout(const Duration(seconds: 60));
          expect(result.exitCode, 0, reason: '$shell: ${result.stderr}');
          return result.stdout as String;
        }

        final baseline = await runProbe('cmd.exe');
        expect(
          baseline,
          contains('__monkeyssh_agent_npm_custom__=0'),
          reason: baseline,
        );

        npmrc.writeAsStringSync('registry=https://private.corp.example/npm/\n');
        for (final shell in ['cmd.exe', 'powershell.exe']) {
          final stdout = await runProbe(shell);
          expect(
            stdout,
            contains('__monkeyssh_agent_npm_custom__=1'),
            reason: '$shell: $stdout',
          );
        }
      },
      skip: !Platform.isWindows,
      tags: ['windows-ci'],
    );

    test('rejects cached host snapshots when SSH endpoint identity changes on the same hostId', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settings = SettingsService(db);
      final posixClient = MockSshClient();
      when(() => posixClient.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(() => posixClient.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.first as String;
            if (command.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_path__=/opt/old-host/claude\n'
                '__monkeyssh_agent_version__=2.1.0\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:claude\n'
              '__monkeyssh_agent_source__=npm global\n'
              '__monkeyssh_agent_latest__=2.2.0\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });

      final service1 = AgentManagementService(
        _MockDiscovery(),
        settings: settings,
        canManageAgents: () async => true,
      );
      await service1.ensureDiskCacheLoaded();
      await service1.refreshAll(
        _remoteSession(posixClient, connectionId: 960, hostId: 88),
      );
      await pumpEventQueue();

      // Reload in a fresh service to exercise both disk hydration and in-memory checks.
      final service2 = AgentManagementService(
        _MockDiscovery(),
        settings: settings,
        canManageAgents: () async => true,
      );
      await service2.ensureDiskCacheLoaded();

      // Same endpoint with different hostname casing still hits cache.
      expect(
        service2.cachedState(
          _remoteSession(
            posixClient,
            connectionId: 961,
            hostId: 88,
            hostname: 'AGENT.EXAMPLE.COM',
          ),
        ),
        isNotNull,
      );

      // Changing hostname, port, username (including case), jump host, or
      // remote OS family on the same hostId must reject the cached snapshot.
      expect(
        service2.cachedState(
          _remoteSession(
            posixClient,
            connectionId: 962,
            hostId: 88,
            hostname: 'other.example.com',
          ),
        ),
        isNull,
      );
      expect(
        service2.cachedState(
          _remoteSession(
            posixClient,
            connectionId: 963,
            hostId: 88,
            port: 2222,
          ),
        ),
        isNull,
      );
      expect(
        service2.cachedState(
          _remoteSession(
            posixClient,
            connectionId: 964,
            hostId: 88,
            username: 'ops',
          ),
        ),
        isNull,
      );
      expect(
        service2.cachedState(
          _remoteSession(
            posixClient,
            connectionId: 965,
            hostId: 88,
            username: 'Dev',
          ),
        ),
        isNull,
      );
      expect(
        service2.cachedState(
          _remoteSession(
            posixClient,
            connectionId: 966,
            hostId: 88,
            jumpHost: const SshConnectionConfig(
              hostname: 'bastion.example.com',
              port: 22,
              username: 'jump',
            ),
          ),
        ),
        isNull,
      );

      final windowsClient = MockSshClient();
      when(() => windowsClient.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      expect(
        service2.cachedState(
          _remoteSession(windowsClient, connectionId: 967, hostId: 88),
        ),
        isNull,
      );

      // Legacy v1 snapshots without an endpoint fingerprint are rejected.
      expect(
        deserializeHostRuntimeSnapshot(
          <String, Object?>{
            'v': 1,
            'at': DateTime(2026, 12, 6, 12).millisecondsSinceEpoch,
            'r': [
              <String, Object?>{
                'id': 'cli:claude',
                's': AgentRuntimeStatus.installed.name,
                'iv': '2.1.0',
                'p': '/opt/old-host/claude',
              },
            ],
          },
          agentRuntimeDefinitions,
          now: DateTime(2026, 12, 6, 12, 5),
        ),
        isNull,
      );
    });

    test('action verification does not merge into a stale host snapshot from a different endpoint', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settings = SettingsService(db);
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.first as String;
            if (command.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_path__=/opt/old-host/claude\n'
                '__monkeyssh_agent_version__=2.1.0\n'
                '__monkeyssh_agent_runtime_end__\n'
                '__monkeyssh_agent_runtime__=cli:codex\n'
                '__monkeyssh_agent_path__=/opt/old-host/codex\n'
                '__monkeyssh_agent_version__=0.40.0\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            if (command.contains('__monkeyssh_agent_source__') ||
                command.contains('__monkeyssh_agent_latest__')) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_source__=npm global\n'
                '__monkeyssh_agent_latest__=2.1.0\n'
                '__monkeyssh_agent_runtime_end__\n'
                '__monkeyssh_agent_runtime__=cli:codex\n'
                '__monkeyssh_agent_source__=npm global\n'
                '__monkeyssh_agent_latest__=0.40.0\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput('ok\n');
          });

      final service = AgentManagementService(
        _MockDiscovery(),
        settings: settings,
        canManageAgents: () async => true,
      );
      await service.ensureDiskCacheLoaded();

      // Populate hostId 89 for the old endpoint.
      await service.refreshAll(
        _remoteSession(
          client,
          connectionId: 968,
          hostId: 89,
          hostname: 'old.example.com',
        ),
      );
      await pumpEventQueue();

      // Reconnect to an edited endpoint for hostId 89 and run install directly
      // without a prior full probe on the new connection.
      final editedSession = _remoteSession(
        client,
        connectionId: 969,
        hostId: 89,
        hostname: 'new.example.com',
      );
      final claudeDef = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:claude',
      );
      final actionResult = await service.installOrUpdate(
        editedSession,
        claudeDef,
        update: false,
      );
      await pumpEventQueue();
      expect(actionResult.verifiedRuntime, isNotNull);

      // The new endpoint must still have no cached snapshot rather than
      // inheriting codex's path/ownership from old.example.com.
      expect(service.cachedState(editedSession), isNull);
    });

    test('local upstream cache separates Grok POSIX and Windows feeds and skips deprecated Cursor', () async {
      final requestedUrls = <String>[];
      final mockHttp = MockClient((request) async {
        requestedUrls.add(request.url.toString());
        if (request.url.toString() == 'https://x.ai/cli/unified/latest') {
          return http.Response('2.0.14\n', 200);
        }
        if (request.url.toString() ==
            'https://x.ai/cli/unified/latest-windows') {
          return http.Response('2.0.13\n', 200);
        }
        return http.Response('not found', 404);
      });
      final posixClient = MockSshClient();
      when(() => posixClient.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
      when(() => posixClient.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final cmd = invocation.positionalArguments.first as String;
            if (cmd.contains('__monkeyssh_agent_path__')) {
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:grok\n'
                '__monkeyssh_agent_path__=/home/dev/.grok/bin/grok\n'
                '__monkeyssh_agent_version__=grok 2.0.12 (abc)\n'
                '__monkeyssh_agent_runtime_end__\n'
                '__monkeyssh_agent_runtime__=cli:cursor\n'
                '__monkeyssh_agent_path__=/home/dev/.local/bin/cursor-agent\n'
                '__monkeyssh_agent_version__=2026.12.01\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:grok\n'
              '__monkeyssh_agent_source__=official installer\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });
      final winClient = MockSshClient();
      when(() => winClient.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      when(() => winClient.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final cmd = decodeEncodedPowerShell(
          invocation.positionalArguments.first as String,
        );
        if (cmd.contains('__monkeyssh_agent_path__')) {
          return _execOutput(
            '__monkeyssh_agent_runtime__=cli:grok\n'
            '__monkeyssh_agent_path__=C:\\Users\\dev\\.grok\\bin\\grok.exe\n'
            '__monkeyssh_agent_version__=grok 2.0.12 (abc)\n'
            '__monkeyssh_agent_runtime_end__\n',
          );
        }
        return _execOutput(
          '__monkeyssh_agent_runtime__=cli:grok\n'
          '__monkeyssh_agent_source__=official installer\n'
          '__monkeyssh_agent_runtime_end__\n',
        );
      });

      final service = AgentManagementService(
        _MockDiscovery(),
        httpClient: mockHttp,
        canManageAgents: () async => true,
      );

      final posixRuntimes = await service.refreshAll(
        _remoteSession(posixClient, connectionId: 970, hostId: 90),
      );
      final winRuntimes = await service.refreshAll(
        _remoteSession(winClient, connectionId: 971, hostId: 91),
      );

      final posixGrok = posixRuntimes.singleWhere(
        (runtime) => runtime.definition.id == 'cli:grok',
      );
      final winGrok = winRuntimes.singleWhere(
        (runtime) => runtime.definition.id == 'cli:grok',
      );
      final posixCursor = posixRuntimes.singleWhere(
        (runtime) => runtime.definition.id == 'cli:cursor',
      );
      expect(posixGrok.latestVersion, '2.0.14');
      expect(winGrok.latestVersion, '2.0.13');
      expect(posixCursor.status, AgentRuntimeStatus.installed);
      expect(posixCursor.latestVersion, isNull);
      expect(
        requestedUrls,
        containsAll(<String>[
          'https://x.ai/cli/unified/latest',
          'https://x.ai/cli/unified/latest-windows',
        ]),
      );
      expect(requestedUrls.where((url) => url.contains('cursor')), isEmpty);
    });

    test('deserializeHostRuntimeSnapshot sanitizes deprecated Cursor and rejects Grok alias paths', () {
      final now = DateTime(2026, 12, 6, 12, 5);
      final legacyCursor = deserializeHostRuntimeSnapshot(
        <String, Object?>{
          'v': 2,
          'at': DateTime(2026, 12, 6, 12).millisecondsSinceEpoch,
          'fp': 'fp-cursor',
          'r': [
            <String, Object?>{
              'id': 'cli:cursor',
              's': AgentRuntimeStatus.updateAvailable.name,
              'iv': '2026.11.01',
              'lv': '2026.12.04',
              'p': '/home/dev/.local/bin/cursor-agent',
              'm': true,
            },
          ],
        },
        agentRuntimeDefinitions,
        now: now,
      );
      expect(legacyCursor, isNotNull);
      final cursorRow = legacyCursor!.runtimes.singleWhere(
        (runtime) => runtime.definition.id == 'cli:cursor',
      );
      expect(cursorRow.status, AgentRuntimeStatus.installed);
      expect(cursorRow.latestVersion, isNull);
      expect(cursorRow.managedByPackageManager, isFalse);
      expect(cursorRow.message, contains('Grok Build'));

      final aliasedCursor = deserializeHostRuntimeSnapshot(
        <String, Object?>{
          'v': 2,
          'at': DateTime(2026, 12, 6, 12).millisecondsSinceEpoch,
          'fp': 'fp-alias',
          'r': [
            <String, Object?>{
              'id': 'cli:claude',
              's': AgentRuntimeStatus.installed.name,
              'iv': '2.1.0',
              'p': '/usr/local/bin/claude',
            },
            <String, Object?>{
              'id': 'cli:cursor',
              's': AgentRuntimeStatus.installed.name,
              'iv': '2.0.13',
              'p': r'C:\Users\dev\.grok\bin\agent-host.exe',
            },
          ],
        },
        agentRuntimeDefinitions,
        now: now,
      );
      expect(aliasedCursor, isNotNull);
      final aliasedRow = aliasedCursor!.runtimes.singleWhere(
        (runtime) => runtime.definition.id == 'cli:cursor',
      );
      expect(aliasedRow.status, AgentRuntimeStatus.checking);
      expect(aliasedRow.executablePath, isNull);
    });
  });
}
