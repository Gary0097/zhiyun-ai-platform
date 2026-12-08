function Assert-DisposableDefenderRunner {
    if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:RUNNER_OS -ne 'Windows') {
        throw 'Defender workspace preparation requires an explicitly requested disposable GitHub-hosted Windows runner.'
    }
}

function Get-DefenderScanner {
    $platform = Join-Path $env:ProgramData 'Microsoft\Windows Defender\Platform\*\MpCmdRun.exe'
    $mp = Get-ChildItem -Path $platform -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($mp) { return $mp.FullName }
    return (Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe')
}

function Get-DefenderPathCheck($Scanner, $Target) {
    & $Scanner -CheckExclusion -Path $Target | Out-Host
    $result = $LASTEXITCODE
    if ($result -notin @(0,1)) { throw "Defender could not check path coverage for $Target (exit $result)." }
    return $result
}

function Get-DefenderImageExclusions($Preferences, [string]$Target) {
    # The GitHub Windows runner image preconfigures volume-root exclusions on C: and D:.
    $root = [IO.Path]::GetPathRoot($Target)
    foreach ($rule in $Preferences.ExclusionPath) {
        if ($root -in @('C:\','D:\') -and $rule -eq $root) {
            [pscustomobject]@{kind='ExclusionPath'; value=$rule}
        }
    }
    foreach ($rule in $Preferences.ExclusionExtension) {
        if ($rule -in @('exe','.exe','*.exe')) {
            [pscustomobject]@{kind='ExclusionExtension'; value=$rule}
        }
    }
}

function New-DefenderDataVolume {
    # Diskpart selects only this newly created, unique VHD. Its volume and
    # backing file have the same lifetime as this disposable hosted VM.
    $letter = 'S','T','U','V','W' | Where-Object { -not (Get-PSDrive -Name $_ -ErrorAction SilentlyContinue) } | Select-Object -First 1
    if (-not $letter) { throw 'No free scan-volume drive letter.' }
    $vhd = Join-Path $env:RUNNER_TEMP ("defender-scan-" + [guid]::NewGuid() + ".vhdx")
    $plan = "$vhd.txt"
    @(
        "create vdisk file=`"$vhd`" maximum=8192 type=expandable",
        "select vdisk file=`"$vhd`"",
        'attach vdisk',
        'create partition primary',
        'format fs=ntfs quick label=AIOSScan',
        "assign letter=$letter"
    ) | Set-Content -Encoding ASCII -LiteralPath $plan
    & "$env:WINDIR\System32\diskpart.exe" /s $plan | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Could not attach the disposable NTFS data volume.' }
    $volume = Get-Volume -DriveLetter $letter
    if ($volume.FileSystem -ne 'NTFS' -or $volume.FileSystemLabel -ne 'AIOSScan') { throw 'Scan volume verification failed.' }
    return ("${letter}:\AIOS-Defender-Input")
}

function Test-DefenderScanDirectory($Scanner, $Directory) {
    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $probe = Join-Path $Directory ("workspace-" + [guid]::NewGuid() + ".exe")
    # Use plain text solely to ask the engine about this extension and path.
    [IO.File]::WriteAllText($probe, 'AIOS scanner path readiness probe')
    try { return (Get-DefenderPathCheck $Scanner $probe) -eq 1 }
    finally { if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe } }
}

function Initialize-DefenderScanDirectory([string]$Preferred, $Scanner, $Report) {
    Assert-DisposableDefenderRunner
    $state = Get-MpComputerStatus
    if (-not $state.AntivirusEnabled -or -not $state.RealTimeProtectionEnabled) { throw 'An active protected VM is required.' }
    $preferredPath = [IO.Path]::GetFullPath($Preferred)
    $paths = @($preferredPath)
    foreach ($drive in [IO.DriveInfo]::GetDrives()) {
        if ($drive.IsReady -and $drive.DriveType -eq 'Fixed') {
            $other = Join-Path $drive.RootDirectory.FullName 'AIOS-Defender-Input'
            if ($other -notin $paths) { $paths += $other }
        }
    }
    $prefs = Get-MpPreference
    $Report['hostExclusions'] = [ordered]@{
        paths=@($prefs.ExclusionPath); extensions=@($prefs.ExclusionExtension)
        processes=@($prefs.ExclusionProcess); automaticExclusionsDisabled=$prefs.DisableAutoExclusions
    }
    Write-Host ("Defender workspace settings: " + ($Report.hostExclusions | ConvertTo-Json -Compress))
    foreach ($path in $paths) {
        if (Test-DefenderScanDirectory $Scanner $path) { return $path }
    }
    $Report['removedExclusions'] = @()
    foreach ($rule in @(Get-DefenderImageExclusions $prefs $preferredPath)) {
        # Remove only an existing exclusion matching the selected volume or EXE extension.
        $options = @{}
        $options[$rule.kind] = $rule.value
        try {
            Remove-MpPreference @options -ErrorAction Stop
            $Report.removedExclusions += $rule
            Write-Host "Removed runner $($rule.kind) $($rule.value); waiting for Defender to apply it."
        } catch { Write-Warning "Runner policy rejected removing $($rule.kind) $($rule.value): $($_.Exception.Message)" }
    }
    if ($Report.removedExclusions.Count) {
        foreach ($attempt in 1..5) {
            if (Test-DefenderScanDirectory $Scanner $preferredPath) { return $preferredPath }
            Start-Sleep -Seconds 2
        }
    }
    $fresh = New-DefenderDataVolume
    if (Test-DefenderScanDirectory $Scanner $fresh) { return $fresh }
    throw 'Defender could not confirm coverage on any scan volume. The installer is withheld.'
}
