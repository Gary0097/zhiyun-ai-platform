# Runs on a disposable Windows Server VM, before any test executes the candidate.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$Artifacts)
$ErrorActionPreference = 'Stop'
$path = (Resolve-Path -LiteralPath $Artifacts).Path
$files = @(Get-ChildItem -LiteralPath $path -File -Filter '*-setup.exe')
if ($files.Count -ne 1) { throw 'Expected one final installer.' }
$exe = $files[0]
$hash = (Get-FileHash -LiteralPath $exe.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
if ((Get-Content -LiteralPath ($exe.FullName + '.sha256') -Raw).Trim() -cne ($hash + '  ' + $exe.Name)) { throw 'Candidate digest mismatch.' }
$report = [ordered]@{ name=$exe.Name; sha256=$hash; result='incomplete' }
try {
    $feature = Get-WindowsFeature -Name Windows-Defender
    if (-not $feature.Installed) {
        $installation = Install-WindowsFeature -Name Windows-Defender
        if (-not $installation.Success -or $installation.RestartNeeded -eq 'Yes') { throw 'Defender installation requires a preconfigured runner or a reboot.' }
    }
    $service = Get-Service WinDefend
    if ($service.Status -ne 'Running') {
        if ($service.StartType -eq 'Disabled') { Set-Service -Name WinDefend -StartupType Automatic }
        Start-Service -Name WinDefend
    }
    $status = Get-MpComputerStatus
    if (-not $status.AntivirusEnabled) { throw 'Microsoft Defender Antivirus is unavailable.' }
    try { Update-MpSignature -UpdateSource MMPC }
    catch {
        Write-Warning 'The Microsoft security intelligence feed was unavailable. Trying Microsoft Update.'
        Update-MpSignature -UpdateSource MicrosoftUpdateServer
    }
    $status = Get-MpComputerStatus
    if (-not $status.AntivirusSignatureVersion -or $status.DefenderSignaturesOutOfDate) { throw 'Defender definition check failed.' }
    $report['signatureVersion'] = $status.AntivirusSignatureVersion
    $report['signatureLastUpdated'] = $status.AntivirusSignatureLastUpdated.ToUniversalTime().ToString('o')
    $report['engineVersion'] = $status.AMEngineVersion
    $mp = Get-ChildItem -Path "$env:ProgramData\Microsoft\Windows Defender\Platform\*\MpCmdRun.exe" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $scanner = if ($mp) { $mp.FullName } else { Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe' }
    # A custom scan without remediation reports detections without consuming the candidate.
    # In this mode MpCmdRun reports details on stdout and sets a nonzero status on detection.
    & $scanner -Scan -ScanType 3 -File $exe.FullName -DisableRemediation
    $report['scanExitCode'] = $LASTEXITCODE
    if ($report.scanExitCode -ne 0) { throw "Defender failed or detected a threat (exit $($report.scanExitCode))." }
    $report['result'] = 'clean'
    Write-Output "PASS Microsoft Defender scan for $hash"
} finally {
    $report | ConvertTo-Json | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $path 'scan.json')
}
