<#
.SYNOPSIS
Require a valid, timestamped Authenticode signature from one publisher on both
Windows MonkeyMux helpers. Artifact Signing rotates its certificates daily, so
check the publisher name, not a certificate thumbprint.
#>
param(
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][string]$Publisher
)
$ErrorActionPreference = 'Stop'

$helpers = @(Get-ChildItem -LiteralPath $Directory -Recurse -File)
if ($helpers.Count -ne 2) { throw "Expected two signed helpers, found $($helpers.Count)." }
foreach ($helper in $helpers) {
    $signature = Get-AuthenticodeSignature -LiteralPath $helper.FullName
    if ($signature.Status -ne 'Valid' -or $signature.SignatureType -ne 'Authenticode') {
        throw "$($helper.FullName): signature is $($signature.Status). $($signature.StatusMessage)"
    }
    $name = $signature.SignerCertificate.GetNameInfo('SimpleName', $false)
    if ($name -cne $Publisher) { throw "$($helper.FullName): signed by '$name', expected '$Publisher'." }
    # Without a timestamp the signature dies with its three-day certificate.
    if (-not $signature.TimeStamperCertificate) { throw "$($helper.FullName): signature has no timestamp." }
    Write-Host "$($helper.FullName): signed by $name"
}
