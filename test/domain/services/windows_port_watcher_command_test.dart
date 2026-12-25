import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/windows_port_watcher_command.dart';
import 'package:monkeyssh/domain/services/windows_remote_powershell.dart';

void main() {
  test(
    'Windows watcher exits when sshd dies without an EOF',
    () async {
      // The outer cmd.exe stands in for sshd. The harness keeps the write end
      // of stdin open after killing it, so only the owner check can end the
      // watcher.
      final command = buildWindowsPortWatcherCommand();
      final harness =
          '''
\$psi=New-Object System.Diagnostics.ProcessStartInfo
\$psi.FileName='cmd.exe'
\$psi.Arguments='/c "cmd.exe /c $command"'
\$psi.UseShellExecute=\$false
\$psi.RedirectStandardInput=\$true
\$psi.RedirectStandardOutput=\$true
\$owner=[System.Diagnostics.Process]::Start(\$psi)
do{
  \$line=\$owner.StandardOutput.ReadLine()
}while(\$null -ne \$line -and \$line -ne '__monkeyssh_port_snapshot_end__')
'snapshot=' + (\$null -ne \$line)
\$rest=\$owner.StandardOutput.ReadToEndAsync()
'aliveBeforeKill=' + (-not \$rest.Wait(3000))
\$owner.Kill()
'exitedAfterKill=' + \$rest.Wait(10000)
\$owner.StandardInput.Close()
''';
      final process = await Process.start('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-EncodedCommand',
        encodePowerShellCommand(harness),
      ]);
      addTearDown(
        () => Process.run('taskkill', ['/PID', '${process.pid}', '/T', '/F']),
      );
      process.stderr.drain<void>().ignore();
      final output = await process.stdout
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 45));

      expect(const LineSplitter().convert(output), [
        'snapshot=True',
        'aliveBeforeKill=True',
        'exitedAfterKill=True',
      ]);
    },
    tags: ['windows-ci'],
    skip: Platform.isWindows ? false : 'Needs Windows PowerShell',
  );

  test(
    'Windows watcher exits when its channel sends EOF',
    () async {
      // Windows OpenSSH runs an exec command through `cmd.exe /c` with a
      // pipe for stdin. Closing the stdin that Dart gives a child process
      // does not reach the watcher, so a PowerShell harness owns the
      // watcher's pipes and reports what it sees.
      final command = buildWindowsPortWatcherCommand();
      final harness =
          '''
\$psi=New-Object System.Diagnostics.ProcessStartInfo
\$psi.FileName='cmd.exe'
\$psi.Arguments='/c "$command"'
\$psi.UseShellExecute=\$false
\$psi.RedirectStandardInput=\$true
\$psi.RedirectStandardOutput=\$true
\$watcher=[System.Diagnostics.Process]::Start(\$psi)
\$unavailable=\$false
do{
  \$line=\$watcher.StandardOutput.ReadLine()
  if(\$line -eq '__monkeyssh_port_discovery_unavailable__'){\$unavailable=\$true}
}while(\$null -ne \$line -and \$line -ne '__monkeyssh_port_snapshot_end__')
'snapshot=' + (\$null -ne \$line)
'unavailable=' + \$unavailable
Start-Sleep -Seconds 2
'aliveBeforeEof=' + (-not \$watcher.HasExited)
\$watcher.StandardInput.Close()
'exitedAfterEof=' + \$watcher.WaitForExit(${abandonedSshExecCloseGrace.inMilliseconds})
if(-not \$watcher.HasExited){& taskkill.exe /PID \$watcher.Id /T /F *> \$null}
''';
      final process = await Process.start('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-EncodedCommand',
        encodePowerShellCommand(harness),
      ]);
      addTearDown(
        () => Process.run('taskkill', ['/PID', '${process.pid}', '/T', '/F']),
      );
      process.stderr.drain<void>().ignore();
      final output = await process.stdout
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 30));

      // Nothing changes on a quiet host, so the watcher writes nothing after
      // its first snapshot and only stdin can tell it the channel is gone.
      expect(const LineSplitter().convert(output), [
        'snapshot=True',
        'unavailable=False',
        'aliveBeforeEof=True',
        'exitedAfterEof=True',
      ]);
    },
    tags: ['windows-ci'],
    skip: Platform.isWindows ? false : 'Needs Windows PowerShell',
  );
}
