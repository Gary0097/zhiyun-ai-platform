[CmdletBinding()]
param([switch]$Offline, [string]$CacheDir = "", [switch]$RepairOffice)
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = [Console]::OutputEncoding
$ProjectRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$EmbeddedRoot = Join-Path $ProjectRoot "apps\zhizaoyunAIOS"
$Lock = Get-Content -LiteralPath (Join-Path $EmbeddedRoot "qwenpaw.lock.json") -Raw | ConvertFrom-Json
$RuntimeRoot = Join-Path $EmbeddedRoot ($Lock.runtime_dir -replace '/', '\')
$StateDir = Join-Path $EmbeddedRoot 'runtime'
if (Test-Path -LiteralPath (Join-Path $StateDir 'runtime-update.pending.json')) { throw '内核更新事务尚未结束。请稍后重试，或运行 runtime-update.ps1 -Recover。' }
if (Test-Path -LiteralPath (Join-Path $StateDir 'active-runtime.json')) {
  $RuntimeNode = Join-Path $ProjectRoot 'extras\node\node.exe'
  if (-not (Test-Path -LiteralPath $RuntimeNode)) { $RuntimeNode = (Get-Command node -ErrorAction Stop).Source }
  $InstalledVersion = & $RuntimeNode (Join-Path $ProjectRoot 'scripts\updates\runtime-client.mjs') expected-version
  if ($LASTEXITCODE -ne 0 -or $InstalledVersion -notmatch '^\d+\.\d+\.\d+(?:\.post\d+)?$') { throw '无法验证已安装内核的版本记录，已停止配置。' }
  $Lock.version = [string]$InstalledVersion
}
$RuntimeCache = if ($CacheDir) { $CacheDir } else { Join-Path $EmbeddedRoot "runtime\cache" }
$VenvRoot = Join-Path $RuntimeRoot "venv"
$QwenPawCommand = Join-Path $VenvRoot "Scripts\qwenpaw.exe"
$PythonCommand = Join-Path $VenvRoot "Scripts\python.exe"
$CachedUv = Join-Path $RuntimeCache "bin\uv.exe"
if (Test-Path -LiteralPath (Join-Path $RuntimeCache 'OFFLINE-PACKAGE')) { $Offline = $true }

function Invoke-OfficeSetup {
  $OfficeScript = Join-Path $EmbeddedRoot 'scripts\setup-office.mjs'
  if (-not (Test-Path -LiteralPath $OfficeScript)) { return }
  $BundledNode = Join-Path $ProjectRoot 'extras\node\node.exe'
  $OfficeNode = if (Test-Path -LiteralPath $BundledNode) { $BundledNode } else { (Get-Command node -ErrorAction Stop).Source }
  # Source checkouts do not carry the release-only LibreOffice payload.
  # A damaged packaged installation must still fail instead of silently skipping it.
  if ((Test-Path -LiteralPath (Join-Path $ProjectRoot '.git')) -and
      -not (Test-Path -LiteralPath (Join-Path $ProjectRoot 'INSTALLER-VERSION.txt')) -and
      -not (Test-Path -LiteralPath (Join-Path $ProjectRoot 'extras\libreoffice\office-bundle.manifest.json'))) {
    $DependencyArgs = @((Join-Path $EmbeddedRoot 'scripts\ensure-office-deps.mjs'))
    if ($Offline) { $DependencyArgs += '--offline' }
    & $OfficeNode @DependencyArgs
    if ($LASTEXITCODE -ne 0) { throw 'Source office dependency setup failed.' }
    Write-Warning 'Source checkout: office libraries ready; LibreOffice conversion requires the full Windows installer or a separately configured LibreOffice.'
    return
  }
  $OfficeArgs = @($OfficeScript)
  if ($Offline) { $OfficeArgs += '--offline' }
  if ($RepairOffice) { $OfficeArgs += '--repair' }
  & $OfficeNode @OfficeArgs
  if ($LASTEXITCODE -ne 0) { throw 'Office setup failed. See the diagnostic above; installation is incomplete.' }
  # The complete Windows package provisions Hub and member conversion support
  # during installation, not during a member's first office task.
  $HubArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $ProjectRoot 'setup-hub.ps1'), '-CacheDir', $RuntimeCache)
  if ($Offline) { $HubArgs += '-Offline' }
  if ($RepairOffice) { $HubArgs += '-RepairOffice' }
  & powershell.exe @HubArgs
  if ($LASTEXITCODE -ne 0) { throw 'Bundled Hub setup failed.' }
  if (Test-Path -LiteralPath (Join-Path $ProjectRoot 'INSTALLER-VERSION.txt')) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $ProjectRoot 'runtime-update.ps1') -Register
    if ($LASTEXITCODE -ne 0) { throw '运行时自动更新任务注册失败。' }
  }
}

function Test-QwenPawRuntime {
  if (-not (Test-Path -LiteralPath $QwenPawCommand) -or -not (Test-Path -LiteralPath $PythonCommand)) { return $false }
  $venvConfig = Get-Content -Encoding UTF8 -LiteralPath (Join-Path $VenvRoot "pyvenv.cfg") -ErrorAction SilentlyContinue
  $pythonHome = ($venvConfig | Where-Object { $_ -match '^home\s*=' } | Select-Object -First 1) -replace '^home\s*=\s*', ''
  if ($pythonHome -match '\\Microsoft\\WindowsApps\\') { return $false }
  if (-not $pythonHome -or -not (Test-Path -LiteralPath (Join-Path $pythonHome "python.exe"))) { return $false }
  & cmd.exe /d /c "`"$PythonCommand`" --version >nul 2>&1"
  if ($LASTEXITCODE -ne 0) { return $false }
  $versionOutput = & $QwenPawCommand --version 2>&1 | Out-String
  return $LASTEXITCODE -eq 0 -and $versionOutput -match ("version\s+" + [regex]::Escape($Lock.version) + "\s*$")
}
if (Test-QwenPawRuntime) {
  Invoke-OfficeSetup
  Write-Host "QwenPaw $($Lock.version) 项目运行环境已就绪：$RuntimeRoot"; exit 0
}

New-Item -ItemType Directory -Force -Path (Split-Path -Parent $CachedUv), (Join-Path $RuntimeCache "uv"), (Join-Path $RuntimeCache "python") | Out-Null
$UvCommand = if (Test-Path -LiteralPath $CachedUv) { $CachedUv } else { (Get-Command uv -ErrorAction SilentlyContinue).Source }
if (-not $UvCommand) {
  if ($Offline) { throw "离线缓存中没有 uv：$CachedUv。请先在联网环境运行一次 setup-ai-os.ps1。" }
  $bootstrap = Join-Path $RuntimeCache "uv-install.ps1"
  Invoke-WebRequest -Uri "https://astral.sh/uv/install.ps1" -OutFile $bootstrap -UseBasicParsing
  $env:UV_INSTALL_DIR = Split-Path -Parent $CachedUv
  $env:UV_NO_MODIFY_PATH = "1"
  & $bootstrap
  $UvCommand = $CachedUv
} elseif ($UvCommand -ne $CachedUv) { Copy-Item -LiteralPath $UvCommand -Destination $CachedUv -Force; $UvCommand = $CachedUv }

$previous = @{
  UV_CACHE_DIR = $env:UV_CACHE_DIR; UV_PYTHON_INSTALL_DIR = $env:UV_PYTHON_INSTALL_DIR
  UV_PYTHON_PREFERENCE = $env:UV_PYTHON_PREFERENCE; UV_OFFLINE = $env:UV_OFFLINE
  TEMP = $env:TEMP; TMP = $env:TMP
}
try {
  $env:UV_CACHE_DIR = Join-Path $RuntimeCache "uv"
  $env:UV_PYTHON_INSTALL_DIR = Join-Path $RuntimeCache "python"
  $env:UV_PYTHON_PREFERENCE = "only-managed"
  if ($Offline) { $env:UV_OFFLINE = "1" }
  # uv creates Windows trampoline executables while installing wheels. A
  # user TEMP under a non-ASCII profile or a locked-down/monitored temp
  # directory can reject uv's PE-resource update with access denied. Keep
  # this temporary staging directory inside the installer cache (which we
  # already create and own), while restoring the caller's environment below.
  $InstallTemp = Join-Path $RuntimeCache "tmp"
  New-Item -ItemType Directory -Force -Path $InstallTemp | Out-Null
  $env:TEMP = $InstallTemp
  $env:TMP = $InstallTemp
  & $UvCommand venv $VenvRoot --python 3.12 --clear
  if ($LASTEXITCODE -ne 0) { throw "uv venv 退出码：$LASTEXITCODE" }
  $WheelArgs = @()
  if (Test-Path -LiteralPath (Join-Path $EmbeddedRoot 'runtime\active-runtime.json')) {
    $Wheels = Join-Path $EmbeddedRoot 'runtime\runtime-wheels'
    if (-not (Test-Path -LiteralPath $Wheels -PathType Container)) { throw 'Installed runtime component wheelhouse is missing.' }
    $WheelArgs = @('--offline', '--no-index', '--find-links', $Wheels)
  } elseif (Test-Path -LiteralPath (Join-Path $RuntimeCache 'wheels') -PathType Container) {
    $WheelArgs = @('--offline', '--no-index', '--find-links', (Join-Path $RuntimeCache 'wheels'))
  }
  & $UvCommand pip install @WheelArgs --python $PythonCommand "qwenpaw==$($Lock.version)"
  if ($LASTEXITCODE -ne 0) { throw "uv pip install 退出码：$LASTEXITCODE" }
} finally {
  foreach ($name in $previous.Keys) {
    if ($null -eq $previous[$name] -or $previous[$name] -eq '') { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue }
    else { Set-Item -Path "env:$name" -Value $previous[$name] }
  }
}
if (-not (Test-QwenPawRuntime)) { throw "项目运行环境安装后版本校验失败。" }
Invoke-OfficeSetup
Write-Host "QwenPaw $($Lock.version) 项目运行环境安装完成：$RuntimeRoot"
