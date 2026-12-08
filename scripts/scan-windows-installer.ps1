# Run in a dedicated Windows runner before the candidate is executed.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Artifacts,
    [switch]$DisposableHostedRunner,
    [switch]$Probe
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'qa/defender-scan-result.ps1')
. (Join-Path $PSScriptRoot 'qa/defender-runner-path.ps1')
if ($DisposableHostedRunner) { Assert-DisposableDefenderRunner }
if ($Probe -and -not $DisposableHostedRunner) { throw 'Use -DisposableHostedRunner to qualify an isolated scan VM.' }
$path = [IO.Path]::GetFullPath($Artifacts)
$begin = Get-Date
$report = [ordered]@{
    result='incomplete'; startedUtc=$begin.ToUniversalTime().ToString('o')
    name=$null; expectedSha256=$null; sha256=$null; postScanSha256=$null
    scanExitCode=$null; exclusionCheckExitCode=$null; errors=@(); detections=@(); detectionEvents=@()
}
$exePath = $null
$log = 'Microsoft-Windows-Windows Defender/Operational'
try {
    if ($Probe) {
        $path = Initialize-DefenderScanDirectory $path (Get-DefenderScanner) $report
        $report['probeDirectory'] = $path
        $trusted = @("$env:WINDIR\System32\whoami.exe", (Get-DefenderScanner)) | Where-Object {
            $signature = Get-AuthenticodeSignature -LiteralPath $_
            $signature.Status -eq 'Valid' -and $signature.SignerCertificate.Subject -match 'O=Microsoft Corporation'
        } | Select-Object -First 1
        if (-not $trusted) { throw 'No trusted Microsoft executable available for the runner scan.' }
        $report['trustedProbeSource'] = $trusted
        $probeName = 'defender-host-probe-setup.exe'
        $probeFile = Join-Path $path $probeName
        $probeDigest = (Get-FileHash -LiteralPath $trusted -Algorithm SHA256).Hash.ToLowerInvariant()
        Set-Content -Encoding ASCII -LiteralPath ($probeFile + '.sha256') -Value ($probeDigest + '  ' + $probeName)
        Copy-Item -LiteralPath $trusted -Destination $probeFile -ErrorAction Stop
    }
    # The sidecar survives if real-time protection removes the candidate on arrival.
    $digests = @(Get-ChildItem -LiteralPath $path -File -Filter '*-setup.exe.sha256')
    if ($digests.Count -ne 1) { throw 'Expected exactly one installer digest.' }
    $report.name = $digests[0].BaseName
    $exePath = Join-Path $path $report.name
    $expected = (Get-Content -LiteralPath $digests[0].FullName -Raw).Trim()
    if ($expected -cnotmatch ('^([0-9a-f]{64})  ' + [regex]::Escape($report.name) + '$')) {
        throw 'Invalid candidate digest file.'
    }
    $report.expectedSha256 = $Matches[1]
    $files = @(Get-ChildItem -LiteralPath $path -File -Filter '*-setup.exe')
    if ($files.Count -ne 1) { throw 'Expected exactly one final installer.' }
    $exe = $files[0]
    if ($exe.Name -cne $report.name) { throw 'Candidate name differs from digest.' }
    $hash = (Get-FileHash -LiteralPath $exe.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    $report.sha256 = $hash
    $report['size'] = $exe.Length
    if ($hash -cne $report.expectedSha256) {
        throw 'Candidate digest mismatch.'
    }

    # Install the official Windows Server feature when needed. The scan runner
    # may also be a Windows client where ServerManager is not installed.
    if (Get-Command Get-WindowsFeature -ErrorAction SilentlyContinue) {
        $feature = Get-WindowsFeature -Name Windows-Defender
        if (-not $feature.Installed) {
            $installation = Install-WindowsFeature -Name Windows-Defender
            if (-not $installation.Success -or $installation.RestartNeeded -eq 'Yes') {
                throw 'Defender installation requires a preconfigured runner or a reboot.'
            }
        }
    }
    $service = Get-Service WinDefend
    if ($service.Status -ne 'Running') {
        if ($service.StartType -eq 'Disabled') { Set-Service -Name WinDefend -StartupType Automatic }
        Start-Service -Name WinDefend
    }
    $status = Get-MpComputerStatus
    $report['antivirusEnabled'] = $status.AntivirusEnabled
    $report['realTimeProtectionEnabled'] = $status.RealTimeProtectionEnabled
    $report['runningMode'] = $status.AMRunningMode
    if (-not $status.AntivirusEnabled -or -not $status.RealTimeProtectionEnabled) {
        throw 'An active Microsoft Defender Antivirus runner with real-time protection is required.'
    }
    $report['archiveScanningEnabled'] = -not (Get-MpPreference).DisableArchiveScanning
    if (-not $report.archiveScanningEnabled) { throw 'Archive scanning must be enabled.' }

    try { Update-MpSignature -UpdateSource MMPC }
    catch {
        Write-Warning 'The Microsoft security intelligence feed was unavailable. Trying Microsoft Update.'
        Update-MpSignature -UpdateSource MicrosoftUpdateServer
    }
    $status = Get-MpComputerStatus
    if (-not $status.AntivirusSignatureVersion -or $status.DefenderSignaturesOutOfDate) {
        throw 'Defender definition check failed.'
    }
    $report['signatureVersion'] = $status.AntivirusSignatureVersion
    $report['signatureLastUpdated'] = $status.AntivirusSignatureLastUpdated.ToUniversalTime().ToString('o')
    $report['engineVersion'] = $status.AMEngineVersion
    $scanner = Get-DefenderScanner
    $report['scanner'] = $scanner
    # All scan subjects must pass the engine's coverage check at their final path.
    $report.exclusionCheckExitCode = Get-DefenderPathCheck $scanner $exe.FullName
    if ($report.exclusionCheckExitCode -ne 1) { throw 'Could not verify that the installer path is scanned.' }

    if (-not (Get-WinEvent -ListLog $log).IsEnabled) { throw 'Defender Operational log is disabled.' }
    $scanStart = Get-Date
    $report['scanStartUtc'] = $scanStart.ToUniversalTime().ToString('o')
    & $scanner -Scan -ScanType 3 -File $exe.FullName
    $report.scanExitCode = $LASTEXITCODE
    $after = Get-MpComputerStatus
    $report['finalRealTimeProtectionEnabled'] = $after.RealTimeProtectionEnabled
    if (-not $after.RealTimeProtectionEnabled -or -not $after.AntivirusEnabled) {
        throw 'Microsoft Defender Antivirus protection changed during qualification.'
    }
} catch {
    $report.errors += $_.Exception.Message
}

try {
    # Defender may report exit 0 after successful remediation. Include target
    # detections on download as well as every new detection on this dedicated VM.
    $report.detections = @(Get-MpThreatDetection -ErrorAction Stop | Where-Object {
        $resources = [string]::Join(' ', [string[]]$_.Resources)
        $_.InitialDetectionTime -ge $begin -or ($report.name -and $resources.IndexOf($report.name, [StringComparison]::OrdinalIgnoreCase) -ge 0)
    } | ForEach-Object {
        [ordered]@{id=[string]$_.DetectionID; threat=[string]$_.ThreatID; actionSuccess=$_.ActionSuccess; resources=@($_.Resources)}
    })
} catch {
    $report.errors += "Detection history unavailable. $($_.Exception.Message)"
}
try {
    $report.detectionEvents = @(Get-WinEvent -FilterHashtable @{
        LogName=$log; Id=@(1006,1007,1008,1009,1116,1117,1118,1119); StartTime=$begin
    } -ErrorAction Stop | ForEach-Object {
        [ordered]@{eventId=$_.Id; recordId=$_.RecordId; timeUtc=$_.TimeCreated.ToUniversalTime().ToString('o'); detail=$_.Message}
    })
} catch {
    if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound,*') {
        $report.errors += "Operational log unavailable. $($_.Exception.Message)"
    }
}
try {
    if ($exePath -and (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        $report.postScanSha256 = (Get-FileHash -LiteralPath $exePath -Algorithm SHA256).Hash.ToLowerInvariant()
    }
} catch {
    $report.errors += "Cannot verify final candidate hash. $($_.Exception.Message)"
}

$report.result = Get-DefenderScanResult $report
$report['finishedUtc'] = (Get-Date).ToUniversalTime().ToString('o')
$receipt = if ($Probe) { Join-Path $env:RUNNER_TEMP 'defender-runner-probe.json' } else { Join-Path $path 'scan.json' }
$report | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 -LiteralPath $receipt
if ($report.result -ne 'clean') {
    throw "Defender qualification failed ($($report.result)). See $receipt. $($report.errors -join ' ')"
}
if ($Probe) {
    Remove-Item -LiteralPath $probeFile, ($probeFile + '.sha256')
    if ($env:GITHUB_OUTPUT) { "directory=$path" | Out-File -Encoding utf8 -Append -FilePath $env:GITHUB_OUTPUT }
}
Write-Output "PASS Microsoft Defender scan for $($report.sha256)"
