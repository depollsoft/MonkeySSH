/// Installs one public key through Windows PowerShell 5.1. Only the fixed
/// program goes on the command line. The validated ASCII key arrives on stdin.
library;

import 'windows_remote_powershell.dart';

/// Refuse to cross from a personal file to the shared administrators file
/// until the caller has explained the broader access and received consent.
String windowsAuthorizedKeyCommand({required bool forAdministrators}) =>
    buildCompactWindowsPowerShellCommand(
      '\$confirmed = ${forAdministrators ? r"$true" : r"$false"}\n'
      r'''
$ErrorActionPreference = 'Stop'
function result($status) {
  [Console]::WriteLine("MONKEYSSH_KEY_INSTALL=$status")
  exit 0
}

# Use the effective Match rules when sshd can read its configuration and
# host keys. Ordinary users usually cannot, so fall back to Windows defaults.
function configuredKeysFile($account) {
  # A separate inbox sshd can read different defaults from the service.
  # Only probe known OpenSSH installations. Never evaluate the ImagePath or
  # replay arbitrary service arguments. A custom -f must be readable by -T.
  try {
    $image = Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\sshd' -Name ImagePath
  } catch { result custom_file }
  if ($image.Trim() -notmatch '^(?:"([^"]+\.exe)"|([^"]+?\.exe))(?:\s+-f\s+(?:"([^"]+)"|(\S+)))?$') {
    result custom_file
  }
  $sshd = $Matches[1] + $Matches[2]
  $config = $Matches[3] + $Matches[4]
  $programs = [Environment]::GetFolderPath('ProgramFiles')
  $known = @(
    (Join-Path ([Environment]::SystemDirectory) 'OpenSSH\sshd.exe'),
    (Join-Path $programs 'OpenSSH\sshd.exe'),
    (Join-Path $programs 'OpenSSH-Win64\sshd.exe')
  )
  if ($known -notcontains $sshd -or ![IO.File]::Exists($sshd)) { result custom_file }
  $options = @()
  if ($config) {
    if ($config -notmatch '^[a-z]:[\\/]') { result custom_file }
    $options = @('-f', $config)
  }
  $peer = $env:SSH_CONNECTION -split ' '
  if ($peer.Count -eq 4) {
    # USERDOMAIN can describe the launching environment rather than the
    # logged-in account. Match local users by name and keep domain prefixes.
    $domain, $name = $account.Split('\', 2)
    $user = if ($domain -eq [Environment]::MachineName) { $name } else { $account }
    $match = "user=$($user.ToLowerInvariant()),addr=$($peer[0]),host=$($peer[0]),laddr=$($peer[2]),lport=$($peer[3])"
    $settings = try { & $sshd -T @options -C $match 2>$null } catch { $null }
    if ($settings -and $LASTEXITCODE -eq 0) {
      # The connection gives us an address, not the name sshd resolved for
      # Match Host. An IP-only probe cannot reproduce that decision.
      if ($settings -contains 'usedns yes') { result custom_file }
      $entry = @($settings) -like 'authorizedkeysfile *'
      if (!$entry) { result custom_file }
      return $entry -replace '^authorizedkeysfile ', ''
    }
  }
  if ($config) { result custom_file }
}

function keyScope($admin, $account) {
  $configured = configuredKeysFile $account
  if ($configured) {
    $path = $configured -replace '\\', '/'
    if ($path -eq '.ssh/authorized_keys' -or $path -eq '%h/.ssh/authorized_keys') { return 'user' }
    if ($path -eq '__PROGRAMDATA__/ssh/administrators_authorized_keys' -or
        $path -eq "$($env:ProgramData -replace '\\', '/')/ssh/administrators_authorized_keys") { return 'shared' }
    # Never write to an arbitrary path from a custom AuthorizedKeysFile.
    result custom_file
  }
  if ($admin) { return 'shared' }
  return 'user'
}

$failure = 'write_failed'
try {
  $key = [Console]::ReadLine()
  $type, $blob, $comment = $key -split ' '
  if (!$type -or !$blob -or !$comment) { result read_failed }
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $admins = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
  $system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
  $admin = [Security.Principal.WindowsPrincipal]::new($identity).IsInRole($admins)
  $shared = (keyScope $admin $identity.Name) -eq 'shared'
  if ($shared -and !$confirmed) { result confirm_administrators }
  if ($shared -ne $confirmed) { result custom_file }
  if ($shared) {
    if (!$admin) { result write_failed }
    $root = $env:ProgramData
    $folder = 'ssh'
    $name = 'administrators_authorized_keys'
  } else {
    $root = $env:USERPROFILE
    $folder = '.ssh'
    $name = 'authorized_keys'
  }
  if (![IO.Directory]::Exists($root)) { result no_home }
  $failure = 'mkdir_failed'
  $dir = [IO.Directory]::CreateDirectory([IO.Path]::Combine($root, $folder))
  if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { result mkdir_failed }
  $failure = 'write_failed'
  $file = [IO.FileInfo]::new([IO.Path]::Combine($dir.FullName, $name))
  if ($file.Exists -and ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { result write_failed }

  # Apply a protected DACL at creation, before any key bytes are written.
  # Use SIDs so this works on localized Windows installations.
  $acl = [Security.AccessControl.FileSecurity]::new()
  $acl.SetAccessRuleProtection($true, $false)
  $allowed = @($system, $admins)
  if (!$shared) { $allowed += $identity.User }
  foreach ($sid in $allowed) {
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow'))
  }
  # One exclusive handle covers both the duplicate check and the append.
  $rights = [Security.AccessControl.FileSystemRights]'Read, Write, Synchronize'
  if ($shared) { $rights = $rights -bor [Security.AccessControl.FileSystemRights]::ChangePermissions }
  $stream = [IO.FileStream]::new($file.FullName, 'OpenOrCreate', $rights, 'None', 4096, 'None', $acl)
  try {
    if ($shared) {
      # Do not make an untrusted file acceptable to sshd by tightening its
      # permissions after someone else could have populated it.
      $security = $stream.GetAccessControl()
      $sidType = [Security.Principal.SecurityIdentifier]
      $trusted = $allowed + $identity.User
      if ($trusted -notcontains $security.GetOwner($sidType)) { result write_failed }
      # OWNER RIGHTS applies only to the owner just checked.
      $trusted += [Security.Principal.SecurityIdentifier]::new('S-1-3-4')
      $write = [Security.AccessControl.FileSystemRights]'Write, ChangePermissions, TakeOwnership'
      foreach ($rule in $security.GetAccessRules($true, $true, $sidType)) {
        if ($rule.AccessControlType -eq 'Allow' -and ($rule.FileSystemRights -band $write) -and
            $trusted -notcontains $rule.IdentityReference) { result write_failed }
      }
    }
    $failure = 'read_failed'
    $reader = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false), $false, 4096, $true)
    $present = $false
    while ($null -ne ($line = $reader.ReadLine())) {
      if ($line.Contains([char]0)) { result read_failed }
      if ($line -match '^\s*#') { continue }
      $fields = $line.Trim() -split '\s+'
      if ($fields[0] -ceq $type -and $fields[1] -ceq $blob) {
        $present = $true
      } elseif ($fields -ccontains $blob) {
        result restricted
      }
    }
    $reader.Dispose()
    $failure = 'write_failed'
    if ($shared) { $stream.SetAccessControl($acl) }
    if ($present) { result present }
    $prefix = ''
    if ($stream.Length -gt 0) {
      $stream.Position = $stream.Length - 1
      if ($stream.ReadByte() -ne 10) { $prefix = "`r`n" }
    }
    $bytes = [Text.Encoding]::ASCII.GetBytes("$prefix$key`r`n")
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
  } finally {
    $stream.Dispose()
  }
  result added
} catch {
  if (($_.Exception.GetBaseException().HResult -band 0xffff) -eq 32) { result busy }
  result $failure
}
''',
    );
