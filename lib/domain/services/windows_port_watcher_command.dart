/// PowerShell commands that report a Windows host's TCP listeners.
library;

import 'windows_remote_powershell.dart';

/// Lists reachable listeners as `LISTEN address:port` lines.
///
/// This asks the TCP table directly. `Get-NetTCPConnection` goes through WMI,
/// where one query takes about a hundred times as long and keeps the host's
/// shared WMI service busy, and the watcher asks twice a second.
const _windowsListenerLinesPipeline =
    '[System.Net.NetworkInformation.IPGlobalProperties]::'
    'GetIPGlobalProperties().GetActiveTcpListeners() | ForEach-Object { '
    r'$__flAddress=$_.Address.ToString(); '
    r"if($__flAddress -eq '0.0.0.0' -or $__flAddress -eq '::' -or "
    r"$__flAddress -eq '::1' -or $__flAddress -like '127.*'){ "
    r"'LISTEN ' + $__flAddress + ':' + [string]$_.Port } } | "
    'Sort-Object -Unique';

/// Builds the one-off listener scan for a Windows host.
String buildWindowsPortDiscoveryCommand() {
  const body =
      'try{$_windowsListenerLinesPipeline | ForEach-Object { '
      r'[void]$__flOut.AppendLine($_) }} catch { '
      r"[void]$__flOut.AppendLine('__monkeyssh_port_discovery_unavailable__')};"
      r"[void]$__flOut.AppendLine('__monkeyssh_port_discovery_done__');";
  return buildWindowsPowerShellCommand(powerShellUtf8OutputScript(body));
}

/// Builds the watcher that streams listener snapshots from a Windows host.
String buildWindowsPortWatcherCommand() {
  // Windows socket APIs expose owning PIDs but not the inherited environment
  // marker needed to associate descendants with this SSH shell. Keep Windows
  // detections host-level rather than guessing shell ancestry.
  //
  // Windows OpenSSH does not end a command when its channel closes, and it
  // holds the session, one of the server's MaxSessions, until the command
  // exits. This loop writes only when the listeners change, so it would
  // never notice a closed pipe. It waits on stdin instead: the app never
  // writes there, so the read completes only when the channel ends.
  //
  // A connection that drops can end sshd without that EOF, which left the
  // watcher polling for days. So it also watches the process that started
  // its shell, and exits when that process is gone.
  const script =
      r'''
$ErrorActionPreference='SilentlyContinue'
$ProgressPreference='SilentlyContinue'
$__flUtf8=New-Object System.Text.UTF8Encoding($false)
$__flStream=[System.Console]::OpenStandardOutput()
function __flWrite([string]$value){
  $bytes=$__flUtf8.GetBytes($value+"`n")
  $__flStream.Write($bytes,0,$bytes.Length)
  $__flStream.Flush()
}
$__flBuf=[byte[]]::new(2)
$__flEnded=$null
try{
  $__flEnded=[System.Console]::OpenStandardInput().ReadAsync($__flBuf,0,1)
}catch{}
$__flOwner=$null
$__flOwnerKnown=$false
$previous=$null
while($true){
  try{
    $lines=@('''
      '$_windowsListenerLinesPipeline)\n'
      r'''
    $snapshot=[string]::Join("`n",$lines)
  }catch{
    $snapshot='__monkeyssh_port_discovery_unavailable__'
  }
  if($snapshot -ne $previous){
    __flWrite '__monkeyssh_port_snapshot_begin__'
    if($snapshot){__flWrite $snapshot}
    __flWrite '__monkeyssh_port_snapshot_end__'
    $previous=$snapshot
  }
  if($snapshot -eq '__monkeyssh_port_discovery_unavailable__'){break}
  if(-not $__flOwnerKnown){
    $__flOwnerKnown=$true
    # An owner that cannot be found is gone, or cannot be watched. Ending here
    # makes the app fall back to its own polling, which cannot be orphaned.
    try{
      $__flId=$PID
      foreach($__flStep in 1,2){
        $__flId=(Get-CimInstance Win32_Process -Filter "ProcessId=$__flId" -Property ParentProcessId -ErrorAction Stop).ParentProcessId
        if(-not $__flId){break}
      }
      if($__flId){$__flOwner=[System.Diagnostics.Process]::GetProcessById($__flId)}
    }catch{}
    if(-not $__flOwner){break}
    # Holding the handle keeps Windows from reusing the process id. These are
    # method calls because a property that fails reads as $null, not an error.
    try{$null=$__flOwner.get_Handle()}catch{break}
  }
  try{if($__flOwner.get_HasExited()){break}}catch{break}
  try{
    if($__flEnded){
      if($__flEnded.Wait(500)){break}
    }else{
      break
    }
  }catch{break}
}
''';
  return buildWindowsPowerShellCommand(script);
}
