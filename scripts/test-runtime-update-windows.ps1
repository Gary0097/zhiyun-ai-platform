[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$InstallRoot,[Parameter(Mandatory=$true)][string]$Component)
$ErrorActionPreference='Stop'
$root=(Get-Item -LiteralPath $InstallRoot).FullName
if ([IO.File]::ReadAllText((Join-Path $root '.synthetic-runtime-acceptance')).Trim() -ne 'synthetic-only' -or (Test-Path -LiteralPath (Join-Path $root '.git'))) {
  throw 'Refusing to change trust in a real installation. Run in a disposable synthetic test installation.'
}
$power=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$node=Join-Path $root 'extras\node\node.exe'
$update=Join-Path $root 'runtime-update.ps1'
$runtime=Join-Path $root 'apps\zhizaoyunAIOS\runtime'
$active=Join-Path $runtime 'active-runtime.json'
$conf=Join-Path $root 'scripts\updates\channel.json'
if (Test-Path -LiteralPath $active) { throw 'Component acceptance requires a fresh synthetic installation.' }
$original=[IO.File]::ReadAllBytes($conf)
$work=Join-Path ([IO.Path]::GetTempPath()) ('aios-component-qa-' + [guid]::NewGuid().ToString('N'))
$good=Join-Path $work 'good'
$broken=Join-Path $work 'broken'
$fixture=Join-Path $work 'missing-wheels.zip'
$pilotFile=Join-Path $root 'apps\zhizaoyunAIOS\workspace\runtime-qa.txt'
[IO.Directory]::CreateDirectory($good) | Out-Null
[IO.Directory]::CreateDirectory($broken) | Out-Null
Add-Type -AssemblyName System.IO.Compression
$zip=[IO.Compression.ZipArchive]::new([IO.File]::Create($fixture),[IO.Compression.ZipArchiveMode]::Create)
try { $null=$zip.CreateEntry('wheels/unrelated-0.1-py3-none-any.whl') } finally { $zip.Dispose() }
try {
  if (Test-Path -LiteralPath $pilotFile) { throw 'Synthetic workspace sentinel already exists.' }
  [IO.File]::WriteAllText($pilotFile,'preserve-me')
  & $node (Join-Path $PSScriptRoot 'updates\component-test-fixture.mjs') $root $work $Component $fixture
  if ($LASTEXITCODE) { throw 'Unable to sign synthetic test feeds' }
  & $power -NoProfile -ExecutionPolicy Bypass -File $update -DownloadOnly -BundleDirectory $good
  if ($LASTEXITCODE -or (Test-Path -LiteralPath $active)) { throw 'Staging should cache a verified package without replacing the runtime.' }
  [IO.Directory]::Move($good,($good + '-disconnected'))
  & $power -NoProfile -ExecutionPolicy Bypass -File $update -BeforeStart -Channel stable
  if ($LASTEXITCODE -or -not (Test-Path -LiteralPath $active)) { throw 'Offline staged component did not activate.' }
  $receipt=[IO.File]::ReadAllText($active)
  $installed=$receipt | ConvertFrom-Json
  if ($installed.componentSequence -ne 100) { throw 'Component activation receipt mismatch.' }
  & $power -NoProfile -ExecutionPolicy Bypass -File $update -DownloadOnly -BundleDirectory $broken
  if ($LASTEXITCODE) { throw 'Unable to stage the signed broken component.' }
  [IO.Directory]::Move($broken,($broken + '-disconnected'))
  $oldPreference=$ErrorActionPreference
  $ErrorActionPreference='Continue'
  try {
    # The parent acceptance blocks all external network for bundled node.exe.
    & $power -NoProfile -ExecutionPolicy Bypass -File $update -Scheduled -WindowStartHour (Get-Date).Hour
    $failed=$LASTEXITCODE
  } finally { $ErrorActionPreference=$oldPreference }
  if ($failed -eq 0 -or (Test-Path -LiteralPath (Join-Path $runtime 'runtime-update.pending.json'))) {
    throw 'Incomplete candidate must fail cleanly and roll back.'
  }
  if ([IO.File]::ReadAllText($active) -cne $receipt -or [IO.File]::ReadAllText($pilotFile) -cne 'preserve-me') { throw 'Rollback changed verified receipt or workspace.' }
  foreach ($role in 'zhizaoyunAIOS','qwenpaw-hub') {
    $python=Join-Path $runtime ($role + '\venv\Scripts\python.exe')
    & $python -I -c "from importlib.metadata import version;import sys;assert version('qwenpaw')==sys.argv[1];import aios_documents" $installed.version
    if ($LASTEXITCODE) { throw "Failed to recover $role" }
  }
  $transactions=@(Get-ChildItem -Directory -LiteralPath (Join-Path $root '.aios-updates\runtime-private'))
  if ($transactions.Count -lt 2) { throw 'Installation and failure transactions must both exist.' }
  Write-Output 'PASS signed predownload, disconnected activation, offline scheduled rollback, both virtualenvs and user workspace.'
} finally {
  [IO.File]::WriteAllBytes($conf,$original)
  # Only in this disposable acceptance install; clear receipts signed with the
  # ephemeral test key once the checks finish. This sandbox must never be shipped.
  Remove-Item -LiteralPath $active,$pilotFile -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
