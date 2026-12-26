# Assemble a portable release tree, or package that tree after Authenticode
# signing. The release workflow verifies the signature before packaging.
param(
    [Parameter(Mandatory)][ValidateSet('stage', 'package')][string]$Phase,
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [string]$Compiler = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$desktop = Join-Path $root 'build\desktop'
$bundle = Join-Path $desktop 'windows'
if ($Phase -eq 'stage') {
    $release = Join-Path $root 'build\windows\x64\runner\Release'
    $helper = Join-Path $root 'build\monkeyssh-update.exe'
    # A clean staging directory keeps symbols, import libraries and any
    # leftover files from earlier builds out of the distribution.
    New-Item -ItemType Directory -Path $bundle | Out-Null
    Copy-Item -LiteralPath "$release\monkeyssh.exe" -Destination $bundle
    Copy-Item -LiteralPath "$release\data" -Destination $bundle -Recurse
    Copy-Item -LiteralPath $helper -Destination $bundle
    Set-Content -LiteralPath "$bundle\data\desktop-version" -Value $Version -NoNewline -Encoding ascii
    Get-ChildItem -LiteralPath $release -File -Filter '*.dll' |
        Copy-Item -Destination $bundle

    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (!$vs) { throw 'Visual Studio x64 tools not found.' }
    $crt = Get-ChildItem -Path "$vs\VC\Redist\MSVC\*\x64\Microsoft.VC*.CRT" -Directory |
        Sort-Object { [version]$_.Parent.Parent.Name } -Descending | Select-Object -First 1
    if (!$crt) { throw 'MSVC x64 redistributable files not found.' }
    Get-ChildItem -LiteralPath $crt.FullName -File -Filter '*.dll' |
        Copy-Item -Destination $bundle
}
foreach ($file in @('monkeyssh.exe', 'monkeyssh-update.exe', 'data\desktop-version', 'flutter_windows.dll', 'vcruntime140.dll', 'msvcp140.dll',
        'data\icudtl.dat', 'data\app.so', 'data\flutter_assets\assets\monkeymux\manifest.json')) {
    if (!(Test-Path -LiteralPath (Join-Path $bundle $file) -PathType Leaf)) { throw "Missing $file" }
}
if ($Phase -eq 'package') {
    $base = "MonkeySSH-$Version-windows-x64"
    [System.IO.Compression.ZipFile]::CreateFromDirectory($bundle, (Join-Path $desktop "$base.zip"))
    & $Compiler /Qp "/DAppVersion=$Version" "/DBundle=$bundle" "/O$desktop" "/F$base-setup" "$root\windows\installer.iss"
    if ($LASTEXITCODE -ne 0) { throw "Installer compilation failed ($LASTEXITCODE)" }
}
