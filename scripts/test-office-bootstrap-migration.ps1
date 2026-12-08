# Run in a fresh Windows acceptance VM. This exercises the published 1.6.1 setup
# and the final new EXE in one install directory. Synthetic credentials remain local.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$Artifacts,
      [ValidateSet('usb','exe')][string]$BaselineMedia = 'usb')
$ErrorActionPreference = 'Stop'
$assets = (Resolve-Path -LiteralPath $Artifacts).Path
$incoming = @(Get-ChildItem -LiteralPath $assets -Filter '*-setup.exe' -File)
if ($incoming.Count -ne 1) { throw 'Expected a single candidate setup.exe' }
$exe = $incoming[0].FullName
$digest = (Get-FileHash -LiteralPath $exe).Hash.ToLowerInvariant()
if ((Get-Content -LiteralPath ($exe + '.sha256') -Raw).Trim() -cne ($digest + '  ' + $incoming[0].Name)) { throw 'Candidate hash mismatch.' }
$release = 'https://github.com/Gary0097/zhiyun-ai-platform/releases/download/aios-office-v1.6.1/'
$metadata = @{
    usb = @('offline-usb.zip','5D9C5BE4D3DEDFE8E31E7BAB78A0C5B1808383502E50B5E9D71106D7D12D9F3F','zip')
    exe = @('setup.exe','CC005165B192A6C2CC872E6FA310CEFDBCDDE9982E150D29DC358A2A086BA6F6','exe')
}
$media = $metadata[$BaselineMedia]
$baseline = Join-Path $env:RUNNER_TEMP ('aios-office-1.6.1.' + $media[2])
$target = Join-Path $env:RUNNER_TEMP 'AIOS migration'
$state = Join-Path $env:RUNNER_TEMP 'synthetic-login.json'
if ((Test-Path -LiteralPath $target) -or (Test-Path -LiteralPath $state)) { throw 'Expected an unused synthetic installation.' }
& curl.exe --location --fail --retry 2 --output $baseline ($release + 'zhiyun-ai-os-v2.2.2-office-1.6.1-' + $media[0])
if ($LASTEXITCODE -ne 0 -or (Get-FileHash -LiteralPath $baseline).Hash -ne $media[1]) { throw 'Published 1.6.1 media failed verification.' }

function Invoke-Setup([string]$program) {
    $proc = Start-Process -FilePath $program -ArgumentList ('--dir "' + $target + '"') -PassThru
    if (-not $proc.WaitForExit(3600000) -or $proc.ExitCode -ne 0) {
        foreach ($name in 'install-log.txt','install-runtime.log') {
            $log = Join-Path $target $name
            if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Encoding UTF8 -Tail 60 }
        }
        $installLog = Join-Path $target 'install-log.txt'
        if ($program -eq $baseline -and $proc.HasExited -and [IO.File]::Exists($installLog)) {
            $script:legacyIntegrationFailure = [IO.File]::ReadAllText($installLog).Contains('failed: 系统集成失败。')
        }
        if ($program -eq $baseline -and $proc.HasExited -and $env:GITHUB_ACTIONS -eq 'true') {
            try {
                & (Join-Path $PSScriptRoot 'acceptance\trace-legacy-integration.ps1') -Installer $program -InstallRoot $target
            } catch {
                Write-Warning ('Legacy integration diagnosis: ' + $_.Exception.Message)
            }
        }
        throw "Migration installation failed: $program"
    }
}

$env:UV_OFFLINE='1'
$env:UV_PYTHON_DOWNLOADS='never'
$env:HTTP_PROXY='http://127.0.0.1:9'
$env:HTTPS_PROXY=$env:HTTP_PROXY
$env:ALL_PROXY=$env:HTTP_PROXY
$env:NO_PROXY='127.0.0.1,localhost,::1'
$env:PYTHONUTF8='1'
$env:Path="$env:SystemRoot\system32;$env:SystemRoot;$env:SystemRoot\system32\WindowsPowerShell\v1.0"
. (Join-Path $PSScriptRoot 'acceptance\windows-shell-integration.ps1')
$env:QWENPAW_TELEMETRY_DISABLED = '1'
$scenario = 'complete original ' + $BaselineMedia + ' installation'
if ($BaselineMedia -eq 'usb') {
    $null = New-Item -ItemType Directory -Path $target
    & "$env:SystemRoot\System32\tar.exe" -xf $baseline -C $target
    if ($LASTEXITCODE -ne 0 -or -not [IO.File]::Exists((Join-Path $target 'install-usb.cmd'))) { throw 'Cannot extract the original USB package.' }
    $install = Start-Process -FilePath $env:ComSpec -WorkingDirectory $target -ArgumentList '/d /c install-usb.cmd <nul' -PassThru
    if (-not $install.WaitForExit(3600000) -or $install.ExitCode -ne 0) { throw 'Published install-usb.cmd failed.' }
} else {
    Initialize-AiosTestShellFolders -PrepareLegacy
    $script:legacyIntegrationFailure = $false
    try { Invoke-Setup $baseline } catch {
        if (-not $script:legacyIntegrationFailure) { throw }
        $scenario = 'repair after failed original EXE shell integration'
        Write-Warning 'The original 1.6.1 EXE failed its shell registration. Testing only repair of its residual workspace.'
        # Launch the original installed service to put a real synthetic account and documents in that residual workspace.
        $null = Start-Process -FilePath $env:ComSpec -WorkingDirectory $target -ArgumentList '/d /c start-ai-os.cmd'
    }
    if (-not $script:legacyIntegrationFailure) { Assert-AiosTestShellIntegration -InstallRoot $target -Legacy }
}
# The USB launcher starts the local service asynchronously.
$deadline = [DateTime]::UtcNow.AddMinutes(10)
do {
    try { $ready = Invoke-RestMethod -Uri 'http://127.0.0.1:8088/api/version' -TimeoutSec 5 } catch { $ready = $null }
    if ($ready) { break }
    Start-Sleep -Seconds 2
} while ([DateTime]::UtcNow -lt $deadline)
if (-not $ready -or $ready.version -ne '2.2.2') { throw 'A real 1.6.1 runtime using QwenPaw 2.2.2 did not become ready.' }
# Release the downloaded fixture before unpacking the new multi-GB installer.
if ($BaselineMedia -eq 'usb') { Remove-Item -LiteralPath $baseline -ErrorAction Stop }
$app = Join-Path $target 'apps\zhizaoyunAIOS'
$python = Join-Path $app 'runtime\zhizaoyunAIOS\venv\Scripts\python.exe'
$authProbe = Join-Path $PSScriptRoot 'acceptance\probe-auth.py'
& $python -I $authProbe --url http://127.0.0.1:8088 --state $state --allow-test-registration
if ($LASTEXITCODE) { throw 'Unable to register synthetic baseline account.' }
. (Join-Path $PSScriptRoot 'updates\recovery.ps1')
Stop-UpdateServices $target
$workspace = Join-Path $app 'workspace'
$configPath = Join-Path $workspace 'config.json'
$config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
$utf8 = New-Object System.Text.UTF8Encoding($false)
if (-not $config.PSObject.Properties['plugins']) {
    $config | Add-Member -NotePropertyName 'plugins' -NotePropertyValue ([pscustomobject]@{})
}
foreach ($backend in 'codex','qoder') {
    $id = 'synthetic-' + $backend
    $dir = Join-Path $workspace ('workspaces\' + $id)
    $null = New-Item -ItemType Directory -Path $dir -ErrorAction Stop
    $agent = @{ id=$id; name=$id; workspace_dir=$dir; backend=$backend; backend_config=@{ fixture='preserve' } }
    [IO.File]::WriteAllText((Join-Path $dir 'agent.json'), ($agent | ConvertTo-Json -Depth 8), $utf8)
    # Disabled agent instances preserve the original backend without starting either CLI.
    $config.agents.profiles | Add-Member -NotePropertyName $id -NotePropertyValue @{ id=$id; workspace_dir=$dir; enabled=$false }
    $config.plugins | Add-Member -NotePropertyName ('qwenpaw-harness-' + $backend) -NotePropertyValue @{ enabled=($backend -eq 'codex') }
}
[IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json -Depth 100), $utf8)
$sentinel = Join-Path $app 'workspace\synthetic-upgrade-preserve.txt'
$customSkill = Join-Path $app 'workspace\workspaces\default\skills\office-word\SKILL.md'
if (-not (Test-Path -LiteralPath $customSkill)) { throw 'Missing baseline Word skill' }
[IO.File]::WriteAllText($sentinel, [guid]::NewGuid().ToString())
[IO.File]::AppendAllText($customSkill, [Environment]::NewLine + 'Synthetic customer-owned modification')
$hashes = @{}
foreach ($file in @($customSkill, $sentinel, (Join-Path $target 'hub.yaml'), (Join-Path $app 'workspace\secret\auth.json'))) {
    $hashes[$file] = (Get-FileHash -LiteralPath $file).Hash
}
Invoke-Setup $exe
Assert-AiosTestShellIntegration -InstallRoot $target
$updated = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
foreach ($backend in 'codex','qoder') {
    $id = 'synthetic-' + $backend
    $profile = $updated.agents.profiles.PSObject.Properties[$id].Value
    $dir = Join-Path $workspace ('workspaces\' + $id)
    $settings = $updated.plugins.PSObject.Properties['qwenpaw-harness-' + $backend].Value
    $agent = Get-Content -LiteralPath (Join-Path $dir 'agent.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($profile.workspace_dir -ne $dir -or $profile.enabled -ne $false -or $agent.backend -ne $backend -or
        $agent.backend_config.fixture -ne 'preserve' -or $settings.enabled -ne ($backend -eq 'codex')) {
        throw "Legacy $backend agent configuration changed during upgrade."
    }
}
foreach ($file in $hashes.Keys) {
    if ((Get-FileHash -LiteralPath $file).Hash -ne $hashes[$file]) { throw "Lost existing file during upgrade: $file" }
}
& $python -I $authProbe --url http://127.0.0.1:8088 --state $state
if ($LASTEXITCODE) { throw 'Original account login failed after upgrade.' }
$summary = "PASS next EXE upgraded the $scenario. Original 1.6.1 account, workspace, custom Word skill, Codex/Qoder settings and Hub config were retained."
Write-Output $summary
if ($env:GITHUB_STEP_SUMMARY) { $summary | Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Append -Encoding UTF8 }
