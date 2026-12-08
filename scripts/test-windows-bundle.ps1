# Run on a disposable Windows VM against the exact candidate bytes.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Artifacts,
    [Parameter(Mandatory=$true)][string]$InstallRoot
)
$ErrorActionPreference = 'Stop'
$inspectionPython = (Get-Command python.exe).Source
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
    $env:HTTP_PROXY='http://127.0.0.1:9'
    $env:HTTPS_PROXY=$env:HTTP_PROXY
    $env:ALL_PROXY=$env:HTTP_PROXY
    $env:NO_PROXY='127.0.0.1,localhost,::1'
    $env:UV_OFFLINE='1'
    $env:UV_PYTHON_DOWNLOADS='never'
    $env:PYTHONUTF8='1'
    $env:Path="$env:SystemRoot\system32;$env:SystemRoot;$env:SystemRoot\system32\WindowsPowerShell\v1.0"
    Remove-Item Env:PYTHONPATH,Env:PYTHONHOME -ErrorAction SilentlyContinue
    $firewallGroup = 'AIOS offline acceptance ' + [guid]::NewGuid().ToString('N')
    $remote = @('0.0.0.1-126.255.255.255','128.0.0.0-255.255.255.255','::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff')
    $app = Join-Path $InstallRoot 'apps\zhizaoyunAIOS'
    $runtime = Join-Path $app 'runtime'
    $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
    if (@($profiles | Where-Object { $_.Enabled -ne 'True' }).Count) {
        Set-NetFirewallProfile -Profile Domain,Private,Public -Enabled True
        $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
    }
    if ($profiles.Count -eq 0 -or @($profiles | Where-Object { $_.Enabled -ne 'True' }).Count) { throw 'Windows Firewall profiles are not active.' }
    function Block-ProgramEgress([string]$program) {
        $null = New-NetFirewallRule -DisplayName ('AIOS offline ' + $program) -Group $firewallGroup -Program $program -RemoteAddress $remote -Action Block -Direction Outbound -Profile Any
    }
    Block-ProgramEgress $exe
    foreach ($name in @('extras\node\node.exe','extras\libreoffice\program\soffice.exe','extras\libreoffice\program\soffice.bin')) {
        Block-ProgramEgress (Join-Path $InstallRoot $name)
    }
    foreach ($name in @('cache\bin\uv.exe','zhizaoyunAIOS\venv\Scripts\python.exe','qwenpaw-hub\venv\Scripts\python.exe','zhizaoyunAIOS\venv\Scripts\qwenpaw.exe','qwenpaw-hub\venv\Scripts\qwenpaw.exe')) {
        Block-ProgramEgress (Join-Path $runtime $name)
    }
    # Python's zipfile supports the prefix attached by our executable stub.
    $inspectZip = @'
import re, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as package:
    for name in package.namelist():
        match = re.search(r'(?:^|/)(apps/zhizaoyunAIOS/runtime/cache/python/[A-Za-z0-9._+-]+/pythonw?\.exe)$', name)
        if match:
            print(match.group(1))
'@
    $pythonHomes = @(& $inspectionPython -I -c $inspectZip $exe)
    if ($LASTEXITCODE -or $pythonHomes.Count -eq 0) { throw 'Missing managed Python in installer.' }
    foreach ($relative in $pythonHomes) { Block-ProgramEgress (Join-Path $InstallRoot $relative) }
    Write-Output 'PASS per-program non-loopback egress blocks for installer, Node, uv, Python, QwenPaw and LibreOffice. Runner management remains online.'
    . (Join-Path $PSScriptRoot 'acceptance\windows-shell-integration.ps1')
    Initialize-AiosTestShellFolders
    $process = Start-Process -FilePath $exe -ArgumentList ('--dir "' + $InstallRoot + '"') -PassThru
    if (-not $process.WaitForExit(3600000)) { throw 'Final EXE timed out during offline installation.' }
    if ($process.ExitCode -ne 0) {
        foreach ($name in 'install-log.txt','install-runtime.log') {
            $log = Join-Path $InstallRoot $name
            if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Encoding UTF8 -Tail 80 }
        }
        throw "Final EXE failed with exit code $($process.ExitCode)"
    }

    Assert-AiosTestShellIntegration -InstallRoot $InstallRoot
    Write-Output 'PASS final Windows EXE installed locally.'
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
    $node = Join-Path $InstallRoot 'extras\node\node.exe'
    foreach ($role in 'zhizaoyunAIOS','qwenpaw-hub') {
        $console = Join-Path $runtime ($role + '\venv\Lib\site-packages\qwenpaw\console')
        if (-not (Test-Path -LiteralPath (Join-Path $console 'index.html'))) { throw "Missing deployed console for $role" }
        & $node (Join-Path $app 'scripts\patch-console-ui.mjs') --console-dir $console --check
        if ($LASTEXITCODE) { throw "Console branding failed for $role" }
    }
    Write-Output 'PASS both installed branded consoles and all eleven skill definitions.'
    & $python -I (Join-Path $InstallRoot 'scripts\test-office-capabilities.py') --output (Join-Path $env:RUNNER_TEMP 'samples-office')
    if ($LASTEXITCODE) { throw 'Offline Office file generation or formula recalculation failed.' }
    Write-Output 'PASS installed Office tools and formula recalculation.'
    & $python -I (Join-Path $InstallRoot 'scripts\test-runtime-policy-migration.py')
    if ($LASTEXITCODE) { throw 'Office COM policy or legacy harness preservation failed.' }
    & $python -I (Join-Path $InstallRoot 'scripts\test-offline-documents.py') --installed --cjk-font (Join-Path $InstallRoot 'extras\libreoffice\share\fonts\truetype\NotoSansSC.ttf')
    if ($LASTEXITCODE) { throw 'Installed local OCR or document conversion failed.' }

    Write-Output 'PASS Chinese OCR, mixed PDF, images and Office conversion.'
    & $python -I -m aios_office_browser --check
    if ($LASTEXITCODE) { throw 'Offline local browser integration failed.' }
    Write-Output 'PASS installed QwenPaw browser SDK against a local test page.'

    . (Join-Path $PSScriptRoot 'updates\recovery.ps1')
    Stop-UpdateServices $InstallRoot
    [IO.File]::WriteAllText((Join-Path $InstallRoot '.synthetic-runtime-acceptance'), 'synthetic-only')
    & $python (Join-Path $InstallRoot 'scripts\test-runtime-upgrade.py') --root $InstallRoot --output (Join-Path $env:RUNNER_TEMP 'isolated-kernel-auth')
    if ($LASTEXITCODE) { throw 'Native runtime login, version, file download or restart failed.' }
    Write-Output 'PASS single-user and Hub login, authorized download, version and restart.'
    & $hubPython (Join-Path $InstallRoot 'scripts\test-hub-office-windows.py') --root $InstallRoot --output (Join-Path $InstallRoot 'hub-acceptance')
    if ($LASTEXITCODE) { throw 'Native Hub tenant isolation or offline conversion failed.' }
    Write-Output 'PASS native Hub tenant isolation and offline conversion.'
    & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -File (Join-Path $PSScriptRoot 'test-runtime-update-windows.ps1') -InstallRoot $InstallRoot -Component $component
    if ($LASTEXITCODE) { throw 'Offline runtime update or recovery failed.' }
    Write-Output 'PASS final installer, bundled dependencies, offline OCR/Office, Hub isolation and signed runtime update.'
} finally {
    if ($firewallGroup) { Get-NetFirewallRule -Group $firewallGroup -ErrorAction SilentlyContinue | Remove-NetFirewallRule }
    foreach ($key in $before.Keys) { [Environment]::SetEnvironmentVariable($key, $before[$key]) }
    Stop-Transcript | Out-Null
}
