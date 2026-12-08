[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Installer,
    [Parameter(Mandatory=$true)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$PublisherCertSha256
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSHOME 'Modules/Microsoft.PowerShell.Security/Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
$signature = Microsoft.PowerShell.Security\Get-AuthenticodeSignature -LiteralPath $Installer -ErrorAction Stop
# Windows Authenticode verifies the PE signature, code-signing trust and timestamp.
if ($signature.Status -ne 'Valid' -or $signature.SignatureType -ne 'Authenticode' -or -not $signature.SignerCertificate) {
    throw "Windows did not validate an embedded Authenticode publisher signature ($($signature.Status)). Installation stopped."
}
$hash = [Security.Cryptography.SHA256]::Create()
try {
    $actual = [BitConverter]::ToString($hash.ComputeHash($signature.SignerCertificate.RawData)).Replace('-','').ToLowerInvariant()
} finally { $hash.Dispose() }
if ($actual -cne $PublisherCertSha256.ToLowerInvariant()) {
    throw 'The Authenticode signer differs from the certificate authorized by the signed Office update manifest. Installation stopped.'
}
$actual
