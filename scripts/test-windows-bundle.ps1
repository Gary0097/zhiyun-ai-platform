# Run on a disposable Windows VM against the exact candidate bytes.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Artifacts,
    [Parameter(Mandatory=$true)][string]$InstallRoot
)
$ErrorActionPreference = 'Stop'
$artifactsPath = (Resolve-Path -LiteralPath $Artifacts).Path
$InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
if (Test-Path -LiteralPath $InstallRoot) { throw 'Acceptance requires an unused installation directory.' }

function Get-VerifiedCandidate([string]$filter) {
    $files = @(Get-ChildItem -LiteralPath $artifactsPath -File -Filter $filter)
    if ($files.Count -ne 1) { throw "Expected exactly one candidate matching $filter" }
    $file = $files[0]
    $receipt = (Get-Content -LiteralPath ($file.FullName + '.sha256') -Raw).Trim()
    $digest = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($receipt -cne ($digest + '  ' + $file.Name)) { throw "Candidate digest mismatch: $($file.Name)" }
    return $file.FullName
}

$exe = Get-VerifiedCandidate '*-setup.exe'
$component = Get-VerifiedCandidate 'aios-runtime-*.zip'
$metadata = Get-Content -LiteralPath (Join-Path $artifactsPath 'runtime-build.json') -Raw | ConvertFrom-Json
$before = @{}
foreach ($name in 'PATH','HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY','UV_OFFLINE','UV_PYTHON_DOWNLOADS','PYTHONPATH','PYTHONHOME','PYTHONUTF8','SOFFICE') {
    $before[$name] = [Environment]::GetEnvironmentVariable($name)
}
Start-Transcript -LiteralPath (Join-Path $artifactsPath 'acceptance.txt') | Out-Null
try {
    $status = Get-MpComputerStatus -ErrorAction Stop
    if (-not $status.AntivirusEnabled) { throw 'Final installer requires an available Microsoft Defender scan.' }
    $mp = Get-ChildItem -Path "$env:ProgramData\Microsoft\Windows Defender\Platform\*\MpCmdRun.exe" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $scanner = if ($mp) { $mp.FullName } else { Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe' }
    $scanStart = Get-Date
    & $scanner -Scan -ScanType 3 -File $exe
    $scanExitCode = $LASTEXITCODE
    $detections = @(Get-MpThreatDetection -ErrorAction Stop | Where-Object { $_.InitialDetectionTime -ge $scanStart -and ($_.Resources -like "*$exe*") })
    $scan = [ordered]@{ scanExitCode=$scanExitCode; detected=$detections.Count; signatureVersion=$status.AntivirusSignatureVersion; scannedSHA256=(Get-FileHash -LiteralPath $exe).Hash }
    $scan | ConvertTo-Json | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $artifactsPath 'scan.json')
    if ($scanExitCode -ne 0 -or $detections.Count -gt 0) { throw 'Defender indicated an issue with the final executable.' }

    $env:HTTP_PROXY='http://127.0.0.1:9'
    $env:HTTPS_PROXY=$env:HTTP_PROXY
    $env:ALL_PROXY=$env:HTTP_PROXY
    $env:NO_PROXY='127.0.0.1,localhost,::1'
    $env:UV_OFFLINE='1'
    $env:UV_PYTHON_DOWNLOADS='never'
    $env:PYTHONUTF8='1'
    $env:Path="$env:SystemRoot\system32;$env:SystemRoot;$env:SystemRoot\system32\WindowsPowerShell\v1.0"
    Remove-Item Env:PYTHONPATH,Env:PYTHONHOME -ErrorAction SilentlyContinue
    $process = Start-Process -FilePath $exe -ArgumentList ('--dir "' + $InstallRoot + '"') -PassThru
    if (-not $process.WaitForExit(3600000)) { throw 'Final EXE timed out during offline installation.' }
    if ($process.ExitCode -ne 0) {
        foreach ($name in 'install-log.txt','install-runtime.log') {
            $log = Join-Path $InstallRoot $name
            if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 80 }
        }
        throw "Final EXE failed with exit code $($process.ExitCode)"
    }

    $app = Join-Path $InstallRoot 'apps\zhizaoyunAIOS'
    $python = Join-Path $app 'runtime\zhizaoyunAIOS\venv\Scripts\python.exe'
    $hubPython = Join-Path $app 'runtime\qwenpaw-hub\venv\Scripts\python.exe'
    $env:SOFFICE = Join-Path $InstallRoot 'extras\libreoffice\program\soffice.com'
    & $python -I -c "from importlib.metadata import version;import sys;assert version('qwenpaw') == sys.argv[1]" $metadata.componentVersion
    if ($LASTEXITCODE) { throw 'Installed runtime identity differs from the verified wheelhouse.' }
    $deployed = (Get-Content -LiteralPath (Join-Path $InstallRoot 'skills\office\office-pack.json') -Raw -Encoding UTF8 | ConvertFrom-Json).skills
    if ($deployed.Count -ne 11) { throw 'Offline package does not contain the 11 office skills.' }
    foreach ($id in $deployed) {
        if (-not (Test-Path -LiteralPath (Join-Path $app "workspace\skill_pool\$id\SKILL.md"))) { throw "Unprovisioned skill: $id" }
    }
    & $python -I (Join-Path $InstallRoot 'scripts\test-office-capabilities.py') --output (Join-Path $env:RUNNER_TEMP 'samples-office')
    if ($LASTEXITCODE) { throw 'Offline Office file generation or formula recalculation failed.' }
    & $python -I (Join-Path $InstallRoot 'scripts\test-offline-documents.py') --installed --cjk-font (Join-Path $InstallRoot 'extras\libreoffice\share\fonts\truetype\NotoSansSC.ttf')
    if ($LASTEXITCODE) { throw 'Installed local OCR or document conversion failed.' }

    . (Join-Path $PSScriptRoot 'updates\recovery.ps1')
    Stop-UpdateServices $InstallRoot
    [IO.File]::WriteAllText((Join-Path $InstallRoot '.synthetic-runtime-acceptance'), 'synthetic-only')
    & $hubPython (Join-Path $InstallRoot 'scripts\test-hub-office-windows.py') --root $InstallRoot --output (Join-Path $InstallRoot 'hub-acceptance')
    if ($LASTEXITCODE) { throw 'Native Hub tenant isolation or offline conversion failed.' }
    & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -File (Join-Path $PSScriptRoot 'test-runtime-update-windows.ps1') -InstallRoot $InstallRoot -Component $component
    if ($LASTEXITCODE) { throw 'Offline runtime update or recovery failed.' }
    Write-Output 'PASS final installer, bundled dependencies, offline OCR/Office, Hub isolation and signed runtime update.'
} finally {
    foreach ($key in $before.Keys) { [Environment]::SetEnvironmentVariable($key, $before[$key]) }
    Stop-Transcript | Out-Null
}
