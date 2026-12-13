import 'windows_remote_powershell.dart';

/// Best-effort background cleanup after a verified Windows launcher update.
///
/// Keep two prior versions and builds installed or used in the last week.
/// Windows refuses deletion of loaded executables; those remain for a later
/// connection to prune. Only recognized files and empty directories are removed.
String buildMonkeyMuxWindowsCleanupScript({
  required String installRoot,
  required String executablePath,
  required String platform,
  String? pointerPath,
  String? relativeTarget,
}) =>
    '''
& {
  \$ErrorActionPreference = 'Stop'
  \$pointer = ${pointerPath == null ? r'$null' : powerShellSingleQuote(pointerPath)}
  \$target = ${relativeTarget == null ? r'$null' : powerShellSingleQuote(relativeTarget)}
  \$cleanupRoot = ${powerShellSingleQuote(installRoot)}
  \$cleanupCurrent = ${powerShellSingleQuote(executablePath)}
  \$cleanupPlatform = ${powerShellSingleQuote(platform)}
$_cleanupBody
}
''';

const _cleanupBody = r'''
  $removed = 0
  $retained = 0
  function Get-PlainItem([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
      return $item
    }
  }
  function Remove-EmptyDirectory([string]$Path) {
    try { [IO.Directory]::Delete($Path, $false) } catch { }
  }
  try {
    $cleanupRoot = [IO.Path]::GetFullPath($cleanupRoot)
    $cleanupCurrent = [IO.Path]::GetFullPath($cleanupCurrent)
    # Do not traverse junctions or symbolic links, including root ancestors.
    $ancestor = [IO.DirectoryInfo]::new([IO.Path]::GetDirectoryName($cleanupCurrent))
    while ($null -ne $ancestor) {
      if ($null -eq (Get-PlainItem $ancestor.FullName)) { return }
      $ancestor = $ancestor.Parent
    }
    $current = Get-PlainItem $cleanupCurrent
    if ($null -eq $current -or $current.PSIsContainer) { return }
    $currentDirectory = $current.Directory.FullName
    $currentLease = Join-Path $currentDirectory '.last-used'
    if (Test-Path -LiteralPath $currentLease) {
      $marker = Get-PlainItem $currentLease
      if ($null -eq $marker -or $marker.PSIsContainer -or $marker.Length -ne 0) { return }
      [IO.File]::SetLastWriteTimeUtc($currentLease, [DateTime]::UtcNow)
    } else {
      [IO.File]::Open($currentLease, [IO.FileMode]::CreateNew).Dispose()
    }
    if ($pointer -and [IO.File]::ReadAllText($pointer).Trim() -ne $target) { return }
    $cutoff = [DateTime]::UtcNow.AddDays(-7)
    $platform = $current.Directory
    if ($platform.Name -match '^[0-9a-fA-F]{64}$') { $platform = $platform.Parent }
    $active = $platform.Parent.Name -as [version]
    if ($null -eq $active -or $platform.Name -ne $cleanupPlatform) { return }
    $previous = 0
    $versions = Get-ChildItem -LiteralPath $cleanupRoot -Directory -Force |
      Where-Object { $_.Name -match '^[0-9]+[.][0-9]+[.][0-9]+$' -and
        ($_.Name -as [version]) -and $null -ne (Get-PlainItem $_.FullName) } |
      Sort-Object { [version]$_.Name } -Descending
    foreach ($version in $versions) {
      $number = [version]$version.Name
      if ($number -gt $active) { continue }
      $keepVersion = $false
      $platformDirectory = Get-PlainItem (Join-Path $version.FullName $cleanupPlatform)
      if ($null -eq $platformDirectory -or -not $platformDirectory.PSIsContainer) { continue }
      # Include the original version/platform/monkeymux.exe layout.
      $directories = @($platformDirectory) + @(
        Get-ChildItem -LiteralPath $platformDirectory.FullName -Directory -Force |
          Where-Object { $_.Name -match '^[0-9a-fA-F]{64}$' -and
            $null -ne (Get-PlainItem $_.FullName) }
      )
      foreach ($directory in $directories) {
        $candidate = Join-Path $directory.FullName 'monkeymux.exe'
        if ([string]::Equals($candidate, $cleanupCurrent, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $binary = Get-PlainItem $candidate
        if ($null -eq $binary -or $binary.PSIsContainer) { continue }
        # Count a version once, only after finding a real helper for this platform.
        if ($number -lt $active -and $previous -lt 2 -and -not $keepVersion) {
          $previous++
          $keepVersion = $true
        }
        if ($keepVersion) { continue }
        $leasePath = Join-Path $directory.FullName '.last-used'
        $lease = Get-PlainItem $leasePath
        if ((Test-Path -LiteralPath $leasePath) -and ($null -eq $lease -or $lease.PSIsContainer -or $lease.Length -ne 0)) { continue }
        if ($binary.LastWriteTimeUtc -ge $cutoff -or
            ($null -ne $lease -and $lease.LastWriteTimeUtc -ge $cutoff)) { continue }
        try {
          # No force, process termination, or recursive directory deletion.
          # DeleteFile refuses loaded images and handles without delete sharing.
          if ($pointer -and [IO.File]::ReadAllText($pointer).Trim() -ne $target) { return }
          [IO.File]::Delete($candidate)
          $removed++
          if ($null -ne $lease) { [IO.File]::Delete($leasePath) }
          if ($directory.FullName -ne $platformDirectory.FullName) {
            Remove-EmptyDirectory $directory.FullName
          }
        } catch { $retained++ }
      }
      Remove-EmptyDirectory $platformDirectory.FullName
      Remove-EmptyDirectory $version.FullName
    }
  } catch { $retained++ }
  Write-Output "MONKEYMUX_CLEANUP:$removed`:$retained"
''';
