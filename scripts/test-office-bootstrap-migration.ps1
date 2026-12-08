# Run in a fresh Windows acceptance VM. This exercises the published 1.6.1 setup
# and the final new EXE in one install directory. Synthetic credentials remain local.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$Artifacts)
$ErrorActionPreference = 'Stop'
$assets = (Resolve-Path -LiteralPath $Artifacts).Path
$incoming = @(Get-ChildItem -LiteralPath $assets -Filter '*-setup.exe' -File)
if ($incoming.Count -ne 1) { throw 'Expected a single candidate setup.exe' }
$exe = $incoming[0].FullName
$digest = (Get-FileHash -LiteralPath $exe).Hash.ToLowerInvariant()
if ((Get-Content -LiteralPath ($exe + '.sha256') -Raw).Trim() -cne ($digest + '  ' + $incoming[0].Name)) { throw 'Candidate hash mismatch.' }
$baseline = Join-Path $env:RUNNER_TEMP 'aios-office-1.6.1.exe'
$target = Join-Path $env:RUNNER_TEMP 'AIOS migration'
$state = Join-Path $env:RUNNER_TEMP 'synthetic-login.json'
if ((Test-Path -LiteralPath $target) -or (Test-Path -LiteralPath $state)) { throw 'Expected an unused synthetic installation.' }
& curl.exe --location --fail --retry 2 --output $baseline 'https://github.com/Gary0097/zhiyun-ai-platform/releases/download/aios-office-v1.6.1/zhiyun-ai-os-v2.2.2-office-1.6.1-setup.exe'
if ($LASTEXITCODE -ne 0 -or (Get-FileHash -LiteralPath $baseline).Hash -ne 'CC005165B192A6C2CC872E6FA310CEFDBCDDE9982E150D29DC358A2A086BA6F6') { throw 'Published 1.6.1 baseline failed verification.' }

function Invoke-Setup([string]$program) {
    $proc = Start-Process -FilePath $program -ArgumentList ('--dir "' + $target + '"') -PassThru
    if (-not $proc.WaitForExit(3600000) -or $proc.ExitCode -ne 0) {
        foreach ($name in 'install-log.txt','install-runtime.log') {
            $log = Join-Path $target $name
            if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 60 }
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
Invoke-Setup $baseline
$app = Join-Path $target 'apps\zhizaoyunAIOS'
$python = Join-Path $app 'runtime\zhizaoyunAIOS\venv\Scripts\python.exe'
$authProbe = Join-Path $PSScriptRoot 'acceptance\probe-auth.py'
& $python -I $authProbe --url http://127.0.0.1:8088 --state $state --allow-test-registration
if ($LASTEXITCODE) { throw 'Unable to register synthetic baseline account.' }
. (Join-Path $PSScriptRoot 'updates\recovery.ps1')
Stop-UpdateServices $target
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
foreach ($file in $hashes.Keys) {
    if ((Get-FileHash -LiteralPath $file).Hash -ne $hashes[$file]) { throw "Lost existing file during upgrade: $file" }
}
& $python -I $authProbe --url http://127.0.0.1:8088 --state $state
if ($LASTEXITCODE) { throw 'Original account login failed after upgrade.' }
Write-Output 'PASS existing 1.6.1 account, workspace, custom Word skill and Hub config retained after full EXE upgrade.'
