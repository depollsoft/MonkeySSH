import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/domain/services/shell_completion_service.dart';
import 'package:monkeyssh/domain/services/windows_remote_powershell.dart';

/// Decodes a UTF-16LE `-EncodedCommand` payload back to its script text.
String _decodeUtf16le(String base64Text) {
  final bytes = base64.decode(base64Text);
  final buffer = StringBuffer();
  for (var i = 0; i + 1 < bytes.length; i += 2) {
    buffer.writeCharCode(bytes[i] | (bytes[i + 1] << 8));
  }
  return buffer.toString();
}

/// Registers tests from windows_remote_powershell_test.dart.
void registerDomainServicesWindowsRemotePowershellTests() {
  group('windows_remote_powershell', () {
    group('encodePowerShellCommand', () {
      test('round-trips through UTF-16LE base64', () {
        const script = 'Write-Output "café — 1 + 2 = 3"';
        expect(_decodeUtf16le(encodePowerShellCommand(script)), script);
      });

      test(
        'buildWindowsPowerShellCommand wraps an EncodedCommand invocation',
        () {
          const script = "Get-ChildItem 'x'";
          final command = buildWindowsPowerShellCommand(script);
          expect(command, startsWith('powershell -NoProfile -NonInteractive '));
          expect(command, contains('-EncodedCommand '));
          final encoded = command.split('-EncodedCommand ').last;
          expect(_decodeUtf16le(encoded), script);
        },
      );
    });

    group('buildCompactWindowsPowerShellCommand', () {
      test('leaves small scripts unchanged', () {
        const script = "Write-Output 'hello'";
        expect(
          buildCompactWindowsPowerShellCommand(script),
          buildWindowsPowerShellCommand(script),
        );
      });

      test(
        'transport boundary matches encoded size including UTF-16 surrogates',
        () {
          for (final value in ['x', 'é', '🐒']) {
            for (var count = 1380; count <= 2820; count++) {
              final script = value * count;
              final encoded = buildWindowsPowerShellCommand(script);
              final compact = buildCompactWindowsPowerShellCommand(script);
              if (encoded.length < 7500) {
                expect(compact, encoded);
              } else {
                expect(compact, contains('GZipStream'));
              }
            }
          }
        },
      );

      test('round-trips large Unicode scripts without shell interpolation', () {
        final script = "Write-Output 'café 🐒';\n" * 2000;
        final command = buildCompactWindowsPowerShellCommand(script);
        expect(command.length, lessThan(7500));
        expect(command, isNot(contains(r'$')));
        expect(command, isNot(contains('`')));
        final payload = RegExp(r"FromBase64String\('([^']+)'\)")
            .firstMatch(command)![1]!;
        expect(utf8.decode(gzip.decode(base64.decode(payload))), script);
      });
    });

    test('profile probes suppress progress before loading modules', () {
      expect(
        powerShellProfilePathPreamble,
        startsWith(r"$ProgressPreference = 'SilentlyContinue';"),
      );
    });

    test(
      'Windows PATH refresh discovers new user entries without duplicates',
      () async {
        // Exercise the exact refresh fragment without loading real user profiles or
        // changing the registry. The literal represents a freshly read User PATH.
        final refresh = powerShellProfilePathPreamble
            .split(r'$__flProfilePaths')
            .first
            .replaceFirst(
              "[Environment]::GetEnvironmentVariable('Path','User')",
              r"'C:\existing;%LOCALAPPDATA%\agy\bin;;C:\new tools'",
            );
        final script =
            r"$env:Path='C:\existing';$env:LOCALAPPDATA='C:\Local';" +
            refresh +
            refresh +
            r'[Console]::WriteLine($env:Path);';
        final command = buildWindowsPowerShellCommand(script);
        final result = await Process.run('powershell.exe', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          command,
        ]).timeout(const Duration(seconds: 20));
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect(
          (result.stdout as String).trim(),
          r'C:\existing;C:\Local\agy\bin;C:\new tools;C:\Local\Programs\muse',
        );
      },
      skip: !Platform.isWindows,
      tags: ['windows-ci'],
    );

    for (final large in [false, true]) {
      test(
        'Windows output is plain text and retains errors, large=$large',
        () async {
          final root = await Directory.systemTemp.createTemp(
            'powershell-output-',
          );
          addTearDown(() => root.delete(recursive: true));
          // No user profiles or real installers: exercise small and large scripts
          // with the same progress, success, PowerShell error and native error streams.
          final script =
              r'''
$ProgressPreference = 'SilentlyContinue';
Write-Progress -Activity 'Preparing modules for first use' -Status 'fixture';
Write-Output 'installer stdout';
Write-Error 'installer PowerShell error' -ErrorAction Continue;
[Console]::Error.WriteLine('installer native stderr');
exit 7;
''' +
              (large ? '# padding\n' * 1500 : '');
          final command = buildCompactWindowsPowerShellCommand(
            script,
            plainTextOutput: true,
          );
          expect(command, contains('-OutputFormat Text'));
          expect(command, contains('GZipStream'));
          final batch = File('${root.path}/probe.cmd');
          await batch.writeAsString('@echo off\r\n$command\r\n');
          final result = await Process.run('cmd.exe', [
            '/d',
            '/c',
            batch.path,
          ]).timeout(const Duration(seconds: 20));
          expect(result.exitCode, 7);
          expect(result.stdout, contains('installer stdout'));
          expect(result.stderr, contains('installer PowerShell error'));
          expect(result.stderr, contains('installer native stderr'));
          final output = '${result.stdout}\n${result.stderr}';
          expect(output, isNot(contains('#< CLIXML')));
          expect(output, isNot(contains('<Objs')));
          expect(output, isNot(contains('<PR ')));
        },
        skip: !Platform.isWindows,
        tags: ['windows-ci'],
      );
    }

    group('powerShellSingleQuote', () {
      test('wraps in single quotes and doubles embedded quotes', () {
        expect(powerShellSingleQuote('plain'), "'plain'");
        expect(powerShellSingleQuote("it's"), "'it''s'");
      });

      test(
        'doubles every PowerShell single-quote variant (injection-safe)',
        () {
          // U+2018/2019/201A/201B are also single-quote delimiters in PowerShell's
          // tokenizer; a lone one would otherwise let the remainder execute.
          expect(powerShellSingleQuote('a\u2019b'), "'a\u2019\u2019b'");
          expect(powerShellSingleQuote('a\u2018b'), "'a\u2018\u2018b'");
          expect(powerShellSingleQuote('a\u201ab'), "'a\u201a\u201ab'");
          expect(powerShellSingleQuote('a\u201bb'), "'a\u201b\u201bb'");
          final payload = powerShellSingleQuote(
            '\u2019; Write-Output x; \u2018',
          );
          expect(payload, "'\u2019\u2019; Write-Output x; \u2018\u2018'");
        },
      );
    });

    group('windowsSnapshotPathBatches', () {
      test('bounds each batch by command length and count', () {
        final paths = List.generate(
          60,
          (i) =>
              'C:/Users/x/.codex/sessions/2026/07/05/rollout-$i-'
              '${'a' * 40}.jsonl',
        );
        String script(List<String> batch) =>
            windowsFileSnapshotScript(batch, maxLines: 1);
        final batches = windowsSnapshotPathBatches(paths, script);
        expect(batches.map((batch) => batch.length), [40, 20]);
        for (final batch in batches) {
          final command = buildCompactWindowsPowerShellCommand(script(batch));
          expect(command.length, lessThanOrEqualTo(windowsCommandMaxLength));
        }
        expect(batches.expand((b) => b).toList(), paths);
      });

      test('reads a picker full of transcripts with two commands', () {
        // The bucket name repeats the working directory, and the ids do not
        // compress.
        final random = math.Random(7);
        String hex(int length) => List.generate(
          length,
          (_) => random.nextInt(16).toRadixString(16),
        ).join();
        final paths = List.generate(
          48,
          (i) =>
              'C:/Users/firstname.lastname/.claude/projects/'
              'C--Users-firstname-lastname-Code-project-worktrees-${i % 9}/'
              '${hex(8)}-${hex(4)}-4${hex(3)}-8${hex(3)}-${hex(12)}.jsonl',
        );
        String script(List<String> batch) => _claudeReadScript(batch);
        final batches = windowsSnapshotPathBatches(paths, script);
        expect(batches.map((batch) => batch.length), [40, 8]);
        for (final batch in batches) {
          final command = buildCompactWindowsPowerShellCommand(script(batch));
          expect(command.length, lessThanOrEqualTo(windowsCommandMaxLength));
        }
      });

      test('keeps head-and-tail reads under the cmd.exe limit', () {
        // Two dozen untitled Cursor chats: the tail read roughly doubles the
        // per-file script, so a path-length budget alone overflows cmd.exe.
        final paths = List.generate(
          24,
          (i) =>
              'C:/Users/firstname.lastname/.cursor/chats/'
              '${'0123456789abcdef' * 2}/'
              '${'$i'.padLeft(8, '0')}-1111-4222-8333-444455556666/'
              'prompt_history.json',
        );
        String script(List<String> batch) =>
            windowsFileSnapshotScript(batch, maxLines: 1, tailLines: 8);
        final batches = windowsSnapshotPathBatches(paths, script, maxFiles: 10);
        for (final batch in batches) {
          expect(batch.length, lessThanOrEqualTo(10));
          final command = buildCompactWindowsPowerShellCommand(script(batch));
          expect(command.length, lessThanOrEqualTo(windowsCommandMaxLength));
        }
        expect(batches.expand((b) => b).toList(), paths);
      });

      test('measures the command length it will send', () {
        // Non-ASCII text, including a surrogate pair, counts per UTF-16 unit.
        const script = r'$a="é 😀";';
        expect(
          windowsPowerShellCommandLength(script),
          buildWindowsPowerShellCommand(script).length,
        );
        final long = 'Write-Output 1;' * 400;
        expect(
          windowsPowerShellCommandLength(long),
          buildWindowsPowerShellCommand(long).length,
        );
      });

      test('keeps a single over-long path in its own batch', () {
        final random = math.Random(7);
        final long =
            'C:/${List.generate(9000, (_) => random.nextInt(36).toRadixString(36)).join()}.jsonl';
        final paths = [long, 'C:/a.jsonl', 'C:/b.jsonl'];
        final batches = windowsSnapshotPathBatches(
          paths,
          windowsFileSnapshotScript,
        );
        expect(batches, [
          [long],
          ['C:/a.jsonl', 'C:/b.jsonl'],
        ]);
      });
    });

    group('windowsListNewestFilesScript', () {
      test('lists the size a transcript has while its agent writes', () async {
        final home = await Directory.systemTemp.createTemp('windows-size-');
        Directory('${home.path}/logs').createSync();
        File('${home.path}/logs/empty.jsonl').createSync();
        final writer = File('${home.path}/logs/open.jsonl')
            .openSync(mode: FileMode.append);
        addTearDown(() async {
          writer.closeSync();
          await home.delete(recursive: true);
        });
        // The folder's own copy of the size stays behind until this closes.
        writer.writeStringSync('x' * 1234);

        final output = await _runPowerShell(
          windowsListNewestFilesScript(
            relativeRoot: 'logs',
            includeGlobs: const ['*.jsonl'],
            limit: 5,
          ),
          environment: {'USERPROFILE': home.path},
        );
        if (output == null) {
          markTestSkipped('PowerShell is required to run the listing script');
          return;
        }
        final fields = {
          for (final line in output.trim().split('\n'))
            line.split('/').last: line.split('\t').skip(1).toList(),
        };
        expect(fields['open.jsonl'], hasLength(2));
        expect(fields['open.jsonl']!.first, '1234');
        expect(fields['empty.jsonl'], hasLength(1), reason: 'no size to trust');
      }, tags: ['windows-ci']);

      test('filters by name via Where-Object, not -Include (5.1 safe)', () {
        final script = windowsListNewestFilesScript(
          relativeRoot: '.codex/sessions',
          includeGlobs: const ['rollout-*.jsonl'],
          limit: 120,
        );
        // -Include is silently ignored with -LiteralPath on Windows PowerShell
        // 5.1, so it must never be used for name filtering.
        expect(script, isNot(contains('-Include ')));
        expect(script, contains('Get-ChildItem -LiteralPath'));
        expect(script, contains(r"$__flN -like 'rollout-*.jsonl'"));
        expect(script, contains('Sort-Object LastWriteTimeUtc -Descending'));
        expect(script, contains('Select-Object -First 120'));
        expect(script, contains("'.codex/sessions'"));
        // Emits `<epoch seconds>\t<forward-slash path>` lines.
        expect(script, contains(r"-replace '\\','/'"));
        expect(
          script,
          contains(r'($__flF.LastWriteTimeUtc-$__flEpoch).TotalSeconds'),
        );
        expect(script, contains(r'[void]$__flOut.Append([char]9);'));
      });

      test('includes path-like filters when provided', () {
        final script = windowsListNewestFilesScript(
          relativeRoot: '.gemini/tmp',
          includeGlobs: const ['session-*.json', 'session-*.jsonl'],
          limit: 40,
          pathLikeFilters: const ['*/chats/*'],
        );
        expect(script, contains(r"$__flN -like 'session-*.json'"));
        expect(script, contains(r"$__flN -like 'session-*.jsonl'"));
        expect(script, contains(r"$__flFn -like '*/chats/*'"));
      });

      test('can search app-data roots and additional relative roots', () {
        final script = windowsListNewestFilesScript(
          relativeRoot: '.local/share/opencode/storage/session',
          additionalRelativeRoots: const ['opencode/storage/session'],
          includeGlobs: const ['*.json'],
          limit: 24,
          rootEnvironmentVariables: const [
            'USERPROFILE',
            'LOCALAPPDATA',
            'APPDATA',
          ],
        );

        expect(script, contains(r'$env:USERPROFILE'));
        expect(script, contains(r'$env:LOCALAPPDATA'));
        expect(script, contains(r'$env:APPDATA'));
        expect(script, contains("'.local/share/opencode/storage/session'"));
        expect(script, contains("'opencode/storage/session'"));
        expect(script, contains(r'$__flSeen.ContainsKey($__flPath)'));
      });

      test(
        'uses a non-empty environment override instead of fallback roots',
        () {
          final script = windowsListNewestFilesScript(
            relativeRoot: '.grok/sessions',
            includeGlobs: const ['summary.json'],
            limit: 40,
            overrideRootEnvironmentVariable: 'GROK_HOME',
            overrideRelativeRoot: 'sessions',
          );

          expect(script, contains(r'$__flRootBases=@($env:USERPROFILE);'));
          expect(script, contains(r'$__flOverrideBase=$env:GROK_HOME;'));
          expect(
            script,
            contains(
              r'if(![string]::IsNullOrWhiteSpace([string]$__flOverrideBase)){',
            ),
          );
          expect(script, contains(r"$__flRelRoots=@('sessions');"));
          expect(
            script,
            contains(r'$__flRootBases=@(([string]$__flOverrideBase).Trim())}'),
          );
        },
      );
    });

    group('windowsTailFileScript', () {
      test('reads the last N lines of a USERPROFILE-relative file', () {
        final script = windowsTailFileScript(
          relativePath: '.claude/history.jsonl',
          lines: 200,
        );
        expect(script, contains(r'Join-Path $env:USERPROFILE'));
        expect(script, contains("'.claude/history.jsonl'"));
        expect(
          script,
          contains(
            r'Get-Content -LiteralPath $__flPath -Tail 200 -Encoding UTF8',
          ),
        );
      });

      test(
        'honors a non-empty environment override instead of USERPROFILE',
        () {
          final script = windowsTailFileScript(
            relativePath: '.codex/session_index.jsonl',
            lines: 100,
            overrideRootEnvironmentVariable: 'CODEX_HOME',
            overrideRelativePath: 'session_index.jsonl',
          );
          expect(
            script,
            contains(
              r"Join-Path $env:USERPROFILE '.codex/session_index.jsonl'",
            ),
          );
          expect(script, contains(r'$__flOverrideBase=$env:CODEX_HOME;'));
          expect(
            script,
            contains(
              r'if(![string]::IsNullOrWhiteSpace([string]$__flOverrideBase)){'
              r"$__flPath=Join-Path ([string]$__flOverrideBase).Trim() 'session_index.jsonl'}",
            ),
          );
        },
      );

      test(
        'Codex Windows CODEX_HOME rollout and session_index scripts execute in PowerShell',
        () async {
          final temp = await Directory.systemTemp.createTemp(
            'codex windows home ',
          );
          addTearDown(() => temp.delete(recursive: true));
          // Resolve symlinks and Windows 8.3 short paths (e.g. RUNNER~1) so
          // PowerShell's expanded FullName matches the Dart File paths.
          final tempPath = await temp.resolveSymbolicLinks();
          final defaultProfile = Directory('$tempPath/user profile')
            ..createSync(recursive: true);
          final customCodexHome = Directory('$tempPath/custom codex home')
            ..createSync(recursive: true);

          final defaultRollout = File(
            '${defaultProfile.path}/.codex/sessions/2026/12/05/'
            'rollout-2026-12-05T01-00-00-11111111-1111-1111-1111-111111111111.jsonl',
          )..parent.createSync(recursive: true);
          await defaultRollout.writeAsString('{"id":"default-1"}\n');
          await defaultRollout.setLastModified(DateTime.utc(2026, 12, 5, 1));

          final defaultIndex = File(
            '${defaultProfile.path}/.codex/session_index.jsonl',
          );
          await defaultIndex.writeAsString(
            '{"id":"old-0","thread_name":"Oldest"}\n'
            '{"id":"default-1","thread_name":"Default one"}\n'
            '{"id":"default-2","thread_name":"Default two"}\n',
          );

          final customOlderRollout = File(
            '${customCodexHome.path}/sessions/2026/12/04/'
            'rollout-2026-12-04T10-00-00-22222222-2222-2222-2222-222222222222.jsonl',
          )..parent.createSync(recursive: true);
          await customOlderRollout.writeAsString('{"id":"custom-old"}\n');
          await customOlderRollout.setLastModified(
            DateTime.utc(2026, 12, 4, 10),
          );

          final customNewerRollout = File(
            '${customCodexHome.path}/sessions/2026/12/05/'
            'rollout-2026-12-05T12-00-00-33333333-3333-3333-3333-333333333333.jsonl',
          )..parent.createSync(recursive: true);
          await customNewerRollout.writeAsString('{"id":"custom-new"}\n');
          await customNewerRollout.setLastModified(
            DateTime.utc(2026, 12, 5, 12),
          );

          final customIndex = File(
            '${customCodexHome.path}/session_index.jsonl',
          );
          await customIndex.writeAsString(
            '{"id":"custom-old","thread_name":"Custom older"}\n'
            '{"id":"custom-new","thread_name":"Custom newer"}\n',
          );

          Future<String> runScript(
            String script,
            Map<String, String> environment,
          ) async {
            final result = await Process.run('powershell.exe', [
              '-NoProfile',
              '-NonInteractive',
              '-ExecutionPolicy',
              'Bypass',
              '-EncodedCommand',
              encodePowerShellCommand(script),
            ], environment: environment).timeout(const Duration(seconds: 20));
            expect(result.exitCode, 0, reason: '${result.stderr}');
            return result.stdout as String;
          }

          List<String> listedPaths(String stdout) => stdout
              .trim()
              .split('\n')
              .where((line) => line.trim().isNotEmpty)
              .map((line) => line.trim().split('\t').last.replaceAll(r'\', '/'))
              .toList();

          // 1. Default %USERPROFILE%\.codex when CODEX_HOME is empty or blank.
          for (final blankOverride in ['', '   ']) {
            final env = {
              'USERPROFILE': defaultProfile.path,
              'CODEX_HOME': blankOverride,
            };
            final rolloutOut = await runScript(
              buildWindowsCodexRolloutsListScript(10),
              env,
            );
            expect(listedPaths(rolloutOut), [
              defaultRollout.path.replaceAll(r'\', '/'),
            ]);

            final indexOut = await runScript(
              buildWindowsCodexSessionIndexTailScript(2),
              env,
            );
            expect(indexOut.trim().split('\n'), [
              '{"id":"default-1","thread_name":"Default one"}',
              '{"id":"default-2","thread_name":"Default two"}',
            ]);
          }

          // 2. Custom CODEX_HOME (with spaces in path and outer whitespace)
          // replaces %USERPROFILE%\.codex for both rollouts and session_index.
          final customEnv = {
            'USERPROFILE': defaultProfile.path,
            'CODEX_HOME': '  ${customCodexHome.path}  ',
          };
          final customRolloutOut = await runScript(
            buildWindowsCodexRolloutsListScript(10),
            customEnv,
          );
          expect(listedPaths(customRolloutOut), [
            customNewerRollout.path.replaceAll(r'\', '/'),
            customOlderRollout.path.replaceAll(r'\', '/'),
          ]);

          final customIndexOut = await runScript(
            buildWindowsCodexSessionIndexTailScript(10),
            customEnv,
          );
          expect(customIndexOut.trim().split('\n'), [
            '{"id":"custom-old","thread_name":"Custom older"}',
            '{"id":"custom-new","thread_name":"Custom newer"}',
          ]);
        },
        skip: !Platform.isWindows,
        tags: ['windows-ci'],
      );
    });

    group('windowsOpenCodeSessionListScript', () {
      test('runs the native CLI session list command when available', () {
        final script = windowsOpenCodeSessionListScript(12);

        expect(script, contains("'opencode2','opencode','open-code'"));
        expect(script, contains('session list --format json -n 12'));
        expect(script, contains(r'$__flOut.Append([string]$__flL)'));
      });
    });

    group('windowsFileSnapshotScript', () {
      test('emits the SEP-delimited snapshot format', () {
        final script = windowsFileSnapshotScript(const ['C:/x/y.jsonl']);
        expect(script, contains(r'$SEP=[char]0x1f'));
        expect(script, contains("'C:/x/y.jsonl'"));
        expect(script, contains('ReadAllBytes'));
        expect(script, contains('ToBase64String'));
      });

      test('reads the first N bytes for maxBytes', () {
        final script = windowsFileSnapshotScript(const [
          'C:/x/y.json',
        ], maxBytes: 65536);
        expect(script, contains('New-Object byte[] 65536'));
        expect(script, contains(r'$fs.Read($buf,0,$buf.Length)'));
      });

      test('reads head lines for maxLines and tail lines in the same pass', () {
        final head = windowsFileSnapshotScript(const [
          'C:/x/y.jsonl',
        ], maxLines: 80);
        expect(head, contains(r'while($n -lt 80'));
        expect(head, isNot(contains('SeekOrigin')));
        final both = windowsFileSnapshotScript(
          const ['C:/x/y.jsonl'],
          maxLines: 80,
          tailLines: 40,
        );
        expect(both, contains(r'while($n -lt 80'));
        expect(both, contains(r'if($n -ge 40)'));
      });

      test('gives transcripts the same title as whole lines would', () async {
        final root = await Directory.systemTemp.createTemp('windows-filter-');
        addTearDown(() => root.delete(recursive: true));
        String user(Object content, {String more = ''}) =>
            '{"isSidechain":false,"cwd":"/w","type":"user",'
            '"message":{"role":"user","content":${jsonEncode(content)}}$more}';
        String tool(int length) =>
            '{"cwd":"/w","type":"user","message":{"role":"user","content":'
            '[{"type":"tool_result","content":"${'r' * length}"}]}}';
        final long = 'Pasted log\n${r'line "1" \ é😀' * 9000}';
        final window = snapshotSegmentMaxBytes(1, withTail: true);
        final transcripts = <String, List<int>>{
          'prompt': utf8.encode('${user('Fix it')}\n${tool(900)}\n'),
          'late title': utf8.encode(
            '${user('Old')}\n${tool(window * 2)}\n{"aiTitle":"Näme 日本"}\n',
          ),
          'early title': utf8.encode(
            '{"customTitle":"Early"}\n${'${tool(4000)}\n' * 200}',
          ),
          'long prompt': utf8.encode('${user(long)}\n${user('Later')}\n'),
          'image first': utf8.encode(
            '${user([
              {
                'type': 'image',
                'source': {'data': 'A' * 90000},
              },
              {'type': 'text', 'text': 'What is this?'},
            ])}\n',
          ),
          'meta after a long text': utf8.encode(
            '${user(long, more: ',"isMeta":true')}\n${user('Typed')}\n',
          ),
          'no title': utf8.encode('{"type":"summary"}\n${tool(5000)}\n'),
          'sidechain': utf8.encode(
            '{"type":"x"}\n{"type":"y"}\n{"type":"z","isSidechain":true}\n',
          ),
          'crlf': utf8.encode('${user('Windows')}\r\n{"aiTitle":"T"}\r\n'),
          'byte order mark': [0xef, 0xbb, 0xbf, ...utf8.encode(user('B'))],
          'edge inside a character': utf8.encode(
            '${user('é' * window)}\n${user('日' * window)}\n',
          ),
          'cut last line': utf8.encode('${user('Whole')}\n{"aiTitle":"Ha'),
          // An agent writes this line right now, full of escaped quotes.
          'torn long line': utf8.encode(
            '${user('Whole')}\n${user(long).substring(0, 100000)}',
          ),
          'empty': const [],
          "it's [1] \u2019 \$a": utf8.encode('${user('Odd name')}\n'),
        };
        final paths = [
          for (final MapEntry(key: name, value: bytes) in transcripts.entries)
            (File('${root.path}/$name.jsonl')..writeAsBytesSync(bytes)).path,
        ];
        final outputs = await _runSnapshotScripts([
          for (final path in paths)
            windowsFileSnapshotScript([path], maxLines: 120, tailLines: 120),
          _claudeReadScript([...paths, '${root.path}/missing.jsonl']),
        ]);
        if (outputs == null) {
          markTestSkipped('PowerShell is required to run the snapshot script');
          return;
        }
        final whole = outputs.take(paths.length).toList();
        final filtered = outputs.skip(paths.length).toList();
        expect(filtered.map((record) => record.path), paths);
        for (final (index, name) in transcripts.keys.indexed) {
          Object? row(List<List<int>> fields) => parseClaudeSessionMetadata(
            fields
                .map((field) => utf8.decode(field, allowMalformed: true))
                .join('\n'),
          );
          // The whole-line read leaves the record that its limit splits to the
          // parser of its output.
          final [head, tail] = whole[index].fields;
          expect(
            row(filtered[index].fields),
            row([
              if (head.length < window)
                head
              else
                head.sublist(0, head.lastIndexOf(10) + 1),
              if (tail.length < window)
                tail
              else
                tail.sublist(tail.indexOf(10) + 1),
            ]),
            reason: name,
          );
        }
        int sent(List<_SnapshotRecord> records) => records
            .expand((record) => record.fields)
            .fold(0, (sum, field) => sum + field.length);
        expect(sent(whole), greaterThan(1500000));
        expect(sent(filtered), lessThan(60000));
      }, tags: ['windows-ci']);

      test('keeps a batch of long prompts within one answer', () async {
        final root = await Directory.systemTemp.createTemp('windows-heavy-');
        addTearDown(() => root.delete(recursive: true));
        // Every line is a prompt just short enough to be sent whole.
        final line = '{"message":{"role":"user","content":"${'p' * 2040}"}}\n';
        final paths = [
          for (var index = 0; index < 20; index++)
            (File(
              '${root.path}/$index.jsonl',
            )..writeAsStringSync('${line * 240}{"aiTitle":"T$index"}\n')).path,
        ];
        final outputs = await _runSnapshotScripts([_claudeReadScript(paths)]);
        if (outputs == null) {
          markTestSkipped('PowerShell is required to run the snapshot script');
          return;
        }
        final sizes = [
          for (final record in outputs)
            record.fields.fold<int>(0, (sum, field) => sum + field.length),
        ];
        expect(sizes, hasLength(20));
        expect(sizes.first, greaterThan(2 * 119 * line.length));
        expect(
          sizes.reduce((a, b) => a + b),
          allOf(greaterThan(3 * 1024 * 1024), lessThan(5 * 1024 * 1024)),
        );
        // What is left out is older than the title at the end.
        expect(
          utf8.decode(outputs.last.fields.last),
          endsWith('{"aiTitle":"T19"}\n'),
        );
      }, tags: ['windows-ci']);

      test('reads a transcript its agent holds open', () async {
        final root = await Directory.systemTemp.createTemp('windows-open-');
        final file = File('${root.path}/s.jsonl');
        final writer = file.openSync(mode: FileMode.append)
          ..writeStringSync('{"aiTitle":"Running"}\n');
        addTearDown(() async {
          writer.closeSync();
          await root.delete(recursive: true);
        });
        final outputs = await _runSnapshotScripts([
          _claudeReadScript([file.path]),
          windowsFileSnapshotScript([file.path], maxBytes: 4096),
        ]);
        if (outputs == null) {
          markTestSkipped('PowerShell is required to run the snapshot script');
          return;
        }
        expect(outputs.map((record) => utf8.decode(record.fields.first)), [
          '{"aiTitle":"Running"}\n',
          '{"aiTitle":"Running"}\n',
        ]);
      }, tags: ['windows-ci']);

      test('reads head and tail lines within the byte ceiling', () async {
        final root = await Directory.systemTemp.createTemp('windows-snapshot-');
        addTearDown(() => root.delete(recursive: true));
        final ceiling = snapshotSegmentMaxBytes(1, withTail: true);
        final file = File('${root.path}/s.jsonl')
          ..writeAsStringSync('a\nb\nc\n${'x' * (ceiling * 2)}\nd\ne\n');
        // One PowerShell process runs every read, one output line for each.
        Future<List<List<String>>?> read(List<(int, int)> limits) async {
          final ProcessResult result;
          try {
            result = await Process.run(
              Platform.isWindows ? 'powershell.exe' : 'pwsh',
              [
                '-NoProfile',
                '-NonInteractive',
                '-Command',
                [
                  for (final (maxLines, tailLines) in limits)
                    windowsFileSnapshotScript(
                      [file.path],
                      maxLines: maxLines,
                      tailLines: tailLines,
                    ),
                ].join(),
              ],
            );
          } on ProcessException {
            return null;
          }
          return [
            for (final line in (result.stdout as String).split('\n'))
              if (line.contains('\x1f'))
                [
                  for (final field in line.trim().split('\x1f').skip(1))
                    utf8.decode(base64Decode(field)),
                ],
          ];
        }

        final reads = await read([(2, 2), (10, 3)]);
        if (reads == null) {
          markTestSkipped('PowerShell is required to run the snapshot script');
          return;
        }
        final [small, capped] = reads;
        expect(small, ['a\nb\n', 'd\ne\n']);
        // Both reads stop at the ceiling inside the long record, which the
        // parser then drops as a partial boundary record.
        expect(capped.map((field) => field.length), [ceiling, ceiling]);
        expect(capped.first, startsWith('a\nb\nc\nxxx'));
        expect(capped.last, endsWith('xxx\nd\ne\n'));
      }, tags: ['windows-ci']);
    });

    group('buildWindowsShellCompletionScript', () {
      test('command mode queries Get-Command with the token', () {
        const invocation = ShellCompletionInvocation(
          commandLine: 'gi',
          cursorOffset: 2,
          token: 'gi',
          tokenStart: 0,
          mode: ShellCompletionMode.command,
          workingDirectory: r'C:\Users\x',
        );
        final script = buildWindowsShellCompletionScript(invocation);
        expect(script, contains(r"$__flMode='command'"));
        expect(script, contains(r"$__flToken='gi'"));
        expect(script, contains('Get-Command -Name'));
        expect(script, contains(r"__flEmit 'command' $__n"));
      });

      test('argument mode uses native PowerShell TabExpansion2', () {
        const invocation = ShellCompletionInvocation(
          commandLine: 'git ch',
          cursorOffset: 6,
          token: 'ch',
          tokenStart: 4,
          mode: ShellCompletionMode.argument,
          commandName: 'git',
          shellCommand: 'PWSH.EXE',
          words: ['git', 'ch'],
          wordIndex: 1,
          workingDirectory: r'C:\Users\x',
        );
        final script = buildWindowsShellCompletionScript(invocation);
        expect(script, contains(r"$__flMode='argument'"));
        expect(script, contains(r"$__flCommandLine='git ch'"));
        expect(script, contains(r'$__flCursorOffset=6'));
        expect(script, contains(r"$__flShell='pwsh'"));
        expect(script, contains('Get-Command TabExpansion2'));
        expect(script, contains(r'TabExpansion2 $__flCommandLine'));
        expect(script, contains(r'$__m.CompletionText'));
        expect(script, contains(r'__flEmit $__flKind $__flText'));
        expect(script, isNot(contains('(__flTryTabExpansion)){return}')));
      });

      test(
        'argument mode does not use PowerShell completers for cmd panes',
        () {
          const invocation = ShellCompletionInvocation(
            commandLine: 'git ch',
            cursorOffset: 6,
            token: 'ch',
            tokenStart: 4,
            mode: ShellCompletionMode.argument,
            commandName: 'git',
            shellCommand: 'cmd.exe',
            words: ['git', 'ch'],
            wordIndex: 1,
            workingDirectory: r'C:\Users\x',
          );
          final script = buildWindowsShellCompletionScript(invocation);
          expect(script, contains(r"$__flShell='cmd'"));
          expect(script, contains(r"if($__flShell -eq 'cmd'){return $false}"));
        },
      );

      for (final shell in ['cmd.exe', 'pwsh.exe']) {
        test(
          '$shell argument fallback emits directories and regular files',
          () {
            final invocation = buildShellCompletionInvocation(
              terminalText: r'C:\Users\x>type rea',
              terminalCursorOffset: r'C:\Users\x>type rea'.length,
              promptPrefix: r'C:\Users\x>',
              shellCommand: shell,
              workingDirectory: r'C:\Users\x',
            )!;
            expect(invocation.mode, ShellCompletionMode.argument);
            final script = buildWindowsShellCompletionScript(invocation);
            expect(script, contains(r"$__flMode='argument'"));
            expect(script, contains(r"$__flToken='rea'"));
            expect(
              script,
              contains(r"if($__flShell -eq 'cmd'){return $false}"),
            );
            expect(script, contains('Get-ChildItem -LiteralPath'));
            expect(script, contains(r"__flEmit 'directory' $__val"));
            expect(
              script,
              contains(
                r"elseif($__flMode -ne 'directory'){if(!(__flEmit 'file' $__val)){break}}",
              ),
            );
          },
        );
      }

      test('escapes wildcard tokens and handles drive roots', () {
        const invocation = ShellCompletionInvocation(
          commandLine: 'type C:/Us',
          cursorOffset: 10,
          token: 'C:/Us',
          tokenStart: 5,
          mode: ShellCompletionMode.argument,
          workingDirectory: r'C:\Users\x',
        );
        final script = buildWindowsShellCompletionScript(invocation);
        // Wildcard chars in the token must be escaped before -like/-Name.
        expect(script, contains('WildcardPattern]::Escape'));
        expect(script, isNot(contains(r"-like ($__flBase+'*')")));
        // A drive-letter directory must keep its trailing slash for Get-ChildItem.
        expect(script, contains(r"$__flDir -match '^[A-Za-z]:$'"));
      });
    });

    group('escapeWindowsCompletionToken', () {
      test('quotes only values with spaces or metacharacters', () {
        expect(escapeWindowsCompletionToken('git'), 'git');
        expect(escapeWindowsCompletionToken('src/main.dart'), 'src/main.dart');
        expect(
          escapeWindowsCompletionToken('C:/Program Files'),
          '"C:/Program Files"',
        );
        expect(escapeWindowsCompletionToken(''), '""');
      });
    });

    group('windows working-directory + resume', () {
      test('normalizes Windows working directories for comparison', () {
        expect(
          normalizeWorkingDirectoryForComparison(r'C:\Proj\App'),
          normalizeWorkingDirectoryForComparison('C:/proj/app'),
        );
        expect(normalizeWorkingDirectoryForComparison('/C:/Proj'), 'c:/proj');
        // POSIX paths keep their case.
        expect(
          normalizeWorkingDirectoryForComparison('/home/User/Proj'),
          '/home/User/Proj',
        );
      });

      test('buildResumeCommand omits cd for Windows working directories', () {
        final service = AgentSessionDiscoveryService();
        final windows = ToolSessionInfo(
          toolName: 'Codex',
          sessionId: 's',
          workingDirectory: r'C:\proj',
          summary: 'x',
          lastActive: DateTime(2026),
        );
        expect(service.buildResumeCommand(windows), isNot(contains('cd ')));
        final posix = ToolSessionInfo(
          toolName: 'Codex',
          sessionId: 's',
          workingDirectory: '/home/u/proj',
          summary: 'x',
          lastActive: DateTime(2026),
        );
        expect(service.buildResumeCommand(posix), startsWith('cd '));
      });
    });

    group('buildWindowsShellHistoryScript', () {
      test('reads PSReadLine history and emits bash-sourced lines', () {
        const invocation = ShellCompletionInvocation(
          commandLine: '',
          cursorOffset: 0,
          token: '',
          tokenStart: 0,
          mode: ShellCompletionMode.command,
          shellCommand: 'powershell.exe',
          workingDirectory: r'C:\Users\x',
        );
        final script = buildWindowsShellHistoryScript(invocation);
        expect(script, contains(r"$__flShell='powershell'"));
        expect(script, contains('DefaultShell'));
        expect(script, contains(r"if($__flShell -ne 'cmd')"));
        expect(script, contains('Get-PSReadLineOption'));
        expect(script, contains('HistorySavePath'));
        expect(script, contains('ConsoleHost_history.txt'));
        expect(script, contains(r'Microsoft\PowerShell\PSReadLine'));
        expect(script, contains("Append('__FLUTTY_HISTORY_START__')"));
        expect(script, contains("Append('__FLUTTY_HISTORY_DONE__')"));
        expect(script, contains("Append('bash')"));
        expect(
          script,
          contains(
            r'Get-Content -LiteralPath $__flHist -Tail 1200 -Encoding UTF8',
          ),
        );
      });

      test('detects cmd shells before deciding whether to read PSReadLine', () {
        const invocation = ShellCompletionInvocation(
          commandLine: '',
          cursorOffset: 0,
          token: '',
          tokenStart: 0,
          mode: ShellCompletionMode.command,
          shellCommand: 'cmd.exe',
          workingDirectory: r'C:\Users\x',
        );
        final script = buildWindowsShellHistoryScript(invocation);
        expect(script, contains(r"$__flShell='cmd'"));
        expect(script, contains(r"if($__flShell -ne 'cmd')"));
      });
    });
  });
}

typedef _SnapshotRecord = ({String path, List<List<int>> fields});

/// The read of Claude's transcripts, with filters shaped like its adapter's.
String _claudeReadScript(List<String> paths) => windowsFileSnapshotScript(
  paths,
  maxLines: 120,
  tailLines: 120,
  lineFilter: const ['"customTitle"', '"aiTitle"', '"role":"user","content":"'],
  lineCompoundFilters: const [
    (
      require: ['"role":"user","content":[', '"type":"text"'],
      exclude: ['"type":"tool_result"'],
    ),
  ],
);

/// Runs [script] and returns what it prints, or null without PowerShell.
Future<String?> _runPowerShell(
  String script, {
  Map<String, String>? environment,
}) async {
  final folder = await Directory.systemTemp.createTemp('windows-script-');
  addTearDown(() => folder.delete(recursive: true));
  // Windows PowerShell reads a script file without a mark as ANSI.
  final file = File('${folder.path}/s.ps1')..writeAsStringSync('\uFEFF$script');
  try {
    final result = await Process.run(
      Platform.isWindows ? 'powershell.exe' : 'pwsh',
      [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        file.path,
      ],
      environment: environment,
      stdoutEncoding: utf8,
    );
    return result.stdout as String;
  } on ProcessException {
    return null;
  }
}

/// Runs snapshot [scripts] in one PowerShell process, or returns null without
/// PowerShell.
Future<List<_SnapshotRecord>?> _runSnapshotScripts(List<String> scripts) async {
  final output = await _runPowerShell(scripts.join('\n'));
  if (output == null) return null;
  return [
    for (final line in output.split('\n'))
      if (line.contains('\x1f'))
        (
          path: line.split('\x1f').first,
          fields: [
            for (final field in line.trim().split('\x1f').skip(1))
              base64Decode(field),
          ],
        ),
  ];
}
