import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/agent_runtime_info.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/windows_remote_powershell.dart';

import '../../helpers/host_script_shell.dart';
import '../../helpers/powershell_test_helpers.dart';

void main() {
  final ps = Platform.isWindows
      ? 'powershell.exe'
      : Platform.environment['MONKEYSSH_TEST_POWERSHELL'];
  for (final metadata in [false, true]) {
    test(
      'Windows ${metadata ? 'metadata' : 'versions'} run concurrently and retain separate records',
      () async {
        final root = await Directory.systemTemp.createTemp('parallel-probes-');
        addTearDown(() => root.delete(recursive: true));
        if (!Platform.isWindows) {
          await Link('${root.path}/powershell.exe').create(ps!);
        }
        final barrier =
            '''
param([string]\$name)
\$ready = ${powerShellSingleQuote(root.path)} + '/' + \$name + '.ready';
[IO.File]::WriteAllText(\$ready, '');
\$until=[DateTime]::UtcNow.AddSeconds(12);
while (@(Get-ChildItem -LiteralPath ${powerShellSingleQuote(root.path)} -Filter '*.ready').Count -lt 2) {
  if ([DateTime]::UtcNow -gt \$until) {
    Remove-Item -LiteralPath \$ready -ErrorAction SilentlyContinue;
    exit 1;
  };
  Start-Sleep -Milliseconds 20;
}; Write-Output '1.2.3'; exit 0;
''';
        final gate = File('${root.path}/barrier.ps1');
        await gate.writeAsString(barrier);
        for (final name in ['alpha', 'beta']) {
          await File('${root.path}/$name.ps1').writeAsString(
            '& ${powerShellSingleQuote(gate.path)} $name; exit \$LASTEXITCODE',
          );
        }
        await File('${root.path}/npm.ps1').writeAsString(
          "if (\$args[0] -eq 'view') { & ${powerShellSingleQuote(gate.path)} \$args[1]; exit \$LASTEXITCODE }; exit 0;",
        );
        final definitions = [
          for (final name in ['alpha', 'beta'])
            AgentRuntimeDefinition(
              id: 'cli:$name',
              label: name,
              kind: AgentRuntimeKind.cli,
              executableNames: ['$name.ps1'],
              registry: AgentPackageRegistry.npm,
              packageName: name,
            ),
        ];
        final command = metadata
            ? buildAgentMetadataProbeCommand(definitions, windows: true)
            : buildAgentBatchProbeCommand(definitions, windows: true);
        var script = decodeEncodedPowerShell(command).replaceFirst(
          powerShellProfilePathPreamble,
          '\$env:Path=${powerShellSingleQuote(root.path)} + [IO.Path]::PathSeparator + \$env:Path;'
          '${metadata ? r"$env:NPM_CONFIG_REGISTRY='https://npm.internal.test';" : ''}',
        );
        // Under parallel Windows CI load, cold-starting two nested
        // powershell.exe processes can exceed the 5s production probe cap;
        // widen it in the test script so the concurrency barrier decides
        // pass/fail instead of VM startup jitter.
        expect(script, contains('WaitForExit(5000)'));
        script = script.replaceAll('WaitForExit(5000)', 'WaitForExit(15000)');
        if (!Platform.isWindows) {
          script = '\$env:Path=\$env:PATH; $script';
          // .NET process startup uses the case-sensitive Unix PATH variable.
          script = script.replaceFirst(
            'function ConvertTo-AgentLiteral',
            r'$env:PATH=$env:Path; function ConvertTo-AgentLiteral',
          );
          // Metadata invokes npm by name; PowerShell only resolves .ps1 suffixes
          // implicitly on Windows, so make that platform difference explicit.
          script = script.replaceAll('& npm ', '& npm.ps1 ');
        }
        final probeFile = File('${root.path}/probe.ps1');
        // Prefix with a UTF-8 BOM so Windows PowerShell 5.1 reads UTF-8 paths
        // reliably when launched via -File (avoiding CreateProcess's 32 KiB
        // command-line limit when re-encoding an uncompressed test script).
        await probeFile.writeAsString('\uFEFF$script');
        final result = await Process.run(ps!, [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          probeFile.path,
        ]).timeout(const Duration(seconds: 40));
        expect(result.exitCode, 0, reason: '${result.stderr}');
        if (metadata) {
          final values = parseAgentMetadataProbeOutput(result.stdout as String);
          expect(values.keys, unorderedEquals(['cli:alpha', 'cli:beta']));
          expect(
            values.values.map((v) => v.latestVersionOutput),
            everyElement('1.2.3'),
            reason: '${result.stdout} ${result.stderr}',
          );
        } else {
          final values = parseAgentBatchProbeOutput(result.stdout as String);
          expect(values.keys, unorderedEquals(['cli:alpha', 'cli:beta']));
          expect(
            values.values.map((v) => v.versionOutput),
            everyElement('1.2.3'),
            reason: '${result.stdout} ${result.stderr}',
          );
        }
      },
      skip: ps == null,
      tags: ['windows-ci'],
      timeout: const Timeout(Duration(seconds: 45)),
    );
  }

  test('POSIX metadata requests overlap without mixing records', () async {
    final root = await Directory.systemTemp.createTemp('parallel-metadata-');
    addTearDown(() => root.delete(recursive: true));
    final bin = Directory('${root.path}/.local/bin')
      ..createSync(recursive: true);
    final curl = File('${bin.path}/curl');
    await curl.writeAsString('''
#!/bin/sh
pkg=\$(printf '%s\n' "\$*" | sed -nE 's@.*registry\\.npmjs\\.org/([^/]+)/latest.*@\\1@p')
[ -n "\$pkg" ] || exit 1
touch '${root.path}/'"\$pkg".ready
attempt=0
while [ "\$(find '${root.path}' -name '*.ready' | wc -l | tr -d ' ')" -lt 2 ]; do
  attempt=\$((attempt+1)); [ "\$attempt" -lt 300 ] || exit 1; sleep 0.01
done
echo '{"version":"1.2.3"}'
''');
    final npm = File('${bin.path}/npm')
      ..writeAsStringSync('#!/bin/sh\nexit 1\n');
    await Process.run('chmod', ['+x', curl.path, npm.path]);
    final definitions = [
      for (final name in ['alpha', 'beta'])
        AgentRuntimeDefinition(
          id: 'cli:$name',
          label: name,
          kind: AgentRuntimeKind.cli,
          executableNames: [name],
          registry: AgentPackageRegistry.npm,
          packageName: name,
        ),
    ];
    final file = File('${root.path}/probe.sh');
    await file.writeAsString(
      buildAgentMetadataProbeCommand(definitions, windows: false),
    );
    final result = await Process.run(
      '/bin/sh',
      [file.path],
      environment: {
        'HOME': root.path,
        'PATH': '${root.path}:/usr/bin:/bin',
        ...hostScriptShell,
      },
      includeParentEnvironment: false,
    ).timeout(const Duration(seconds: 20));
    expect(result.exitCode, 0, reason: '${result.stderr}');
    final values = parseAgentMetadataProbeOutput(result.stdout as String);
    expect(values.keys, unorderedEquals(['cli:alpha', 'cli:beta']));
    expect(
      values.values.map((v) => parseAgentVersion(v.latestVersionOutput ?? '')),
      everyElement('1.2.3'),
    );
  }, skip: Platform.isWindows);
}
