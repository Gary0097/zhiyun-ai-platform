[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSHOME 'Modules/Microsoft.PowerShell.Security/Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
$helper = Join-Path $PSScriptRoot 'assert-office-publisher.ps1'
function Assert-Rejected([string]$Path, [string]$Pin) {
    try { & $helper -Installer $Path -PublisherCertSha256 $Pin | Out-Null }
    catch { return }
    throw "Publisher guard accepted an unauthorized file: $Path"
}

# The hosted Windows image already has vendor-signed executables and trusted roots.
foreach ($command in @('node.exe', 'pwsh.exe', 'git.exe', 'powershell.exe', 'msiexec.exe')) {
    $candidate = Get-Command $command -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (!$candidate) { continue }
    $signature = Microsoft.PowerShell.Security\Get-AuthenticodeSignature -LiteralPath $candidate.Source
    if ($signature.Status -eq 'Valid' -and $signature.SignatureType -eq 'Authenticode' -and $signature.SignerCertificate) {
        $signedFile = $candidate.Source
        break
    }
}
if (!$signedFile) { throw 'No embedded vendor-signed executable found in the Windows test image.' }
$hash = [Security.Cryptography.SHA256]::Create()
try { $pin = [BitConverter]::ToString($hash.ComputeHash($signature.SignerCertificate.RawData)).Replace('-','').ToLowerInvariant() }
finally { $hash.Dispose() }
$handle = [IO.File]::Open($signedFile,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
try {
    if ((& $helper -Installer $signedFile -PublisherCertSha256 $pin) -cne $pin) { throw 'Trusted publisher did not match.' }
    $receipt = (& $helper -Installer $signedFile -PublisherCertSha256 $pin -AssetReceipt) | ConvertFrom-Json
    $expected = (Get-FileHash -LiteralPath $signedFile -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($receipt.sha256 -cne $expected -or $receipt.size -ne $handle.Length -or $receipt.publisherCertSha256 -cne $pin) { throw 'Release asset receipt mismatch.' }
    $other = '0' * 64
    if ($pin -ceq $other) { $other = '1' * 64 }
    Assert-Rejected $signedFile $other
} finally { $handle.Dispose() }
$temp = Join-Path ([IO.Path]::GetTempPath()) ('aios-cert-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temp) | Out-Null
try {
    $unsigned = Join-Path $temp 'unsigned.exe'
    [IO.File]::WriteAllText($unsigned, 'unsigned fixture')
    Assert-Rejected $unsigned $pin
    $tampered = Join-Path $temp 'modified.exe'
    [IO.File]::Copy($signedFile,$tampered)
    $stream = [IO.File]::Open($tampered,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        $stream.Position = 4096
        $before = $stream.ReadByte()
        if ($before -lt 0) { throw 'Signed fixture too short.' }
        $stream.Position--
        $stream.WriteByte([byte]($before -bxor 1))
    } finally { $stream.Dispose() }
    Assert-Rejected $tampered $pin
} finally { [IO.Directory]::Delete($temp,$true) }
Write-Host 'Office publisher checks passed for trusted, wrong-publisher, unsigned, and modified files.'
