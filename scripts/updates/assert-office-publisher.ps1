[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Installer,
    [Parameter(Mandatory=$true)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$PublisherCertSha256,
    [switch]$AssetReceipt
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSHOME 'Modules/Microsoft.PowerShell.Security/Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
$file = [IO.File]::Open($Installer,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
try {
    # Windows Authenticode verifies the PE signature, code-signing trust and timestamp.
    $signature = Microsoft.PowerShell.Security\Get-AuthenticodeSignature -LiteralPath $Installer -ErrorAction Stop
    if ($signature.Status -ne 'Valid' -or $signature.SignatureType -ne 'Authenticode' -or -not $signature.SignerCertificate) {
        throw "Windows did not validate an embedded Authenticode publisher signature ($($signature.Status)). Installation stopped."
    }
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $actual = [BitConverter]::ToString($hash.ComputeHash($signature.SignerCertificate.RawData)).Replace('-','').ToLowerInvariant()
        if ($actual -cne $PublisherCertSha256.ToLowerInvariant()) {
            throw 'The Authenticode signer differs from the certificate authorized by the signed Office update manifest. Installation stopped.'
        }
        if ($AssetReceipt) {
            $digest = [BitConverter]::ToString($hash.ComputeHash($file)).Replace('-','').ToLowerInvariant()
            return ([ordered]@{publisherCertSha256=$actual; sha256=$digest; size=$file.Length} | ConvertTo-Json -Compress)
        }
        return $actual
    } finally { $hash.Dispose() }
} finally { $file.Dispose() }
