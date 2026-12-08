[CmdletBinding(DefaultParameterSetName='Apply')]
param(
  [Parameter(ParameterSetName='Register', Mandatory=$true)][switch]$Register,
  [Parameter(ParameterSetName='Remove', Mandatory=$true)][switch]$Unregister,
  [Parameter(ParameterSetName='Check', Mandatory=$true)][switch]$CheckOnly,
  [Parameter(ParameterSetName='Idle', Mandatory=$true)][switch]$VerifyIdle,
  [Parameter(ParameterSetName='BeforeStart', Mandatory=$true)][switch]$BeforeStart,
  [Parameter(ParameterSetName='Download', Mandatory=$true)][switch]$DownloadOnly,
  [Parameter(ParameterSetName='Recover', Mandatory=$true)][switch]$Recover,
  [Parameter(ParameterSetName='Export', Mandatory=$true)][string]$ExportUsb,
  [Parameter(ParameterSetName='Scheduled', Mandatory=$true)][switch]$Scheduled,
  [Parameter(ParameterSetName='Check')][Parameter(ParameterSetName='Apply')][Parameter(ParameterSetName='Download')][string]$BundleDirectory,
  [ValidateSet('stable','pilot')][string]$Channel='stable',
  [ValidateRange(0,23)][int]$WindowStartHour=2
)
$ErrorActionPreference = 'Stop'
$root = (Get-Item -LiteralPath $PSScriptRoot).FullName.TrimEnd('\')
if (Test-Path -LiteralPath (Join-Path $root '.git')) { throw 'Runtime update is available in installed releases only.' }
$node = Join-Path $root 'extras\node\node.exe'
$client = Join-Path $root 'scripts\updates\runtime-client.mjs'
if (-not (Test-Path -LiteralPath $node)) { throw 'Bundled node.exe missing. Repair the installation first.' }
if ($PSCmdlet.ParameterSetName -eq 'Export') {
  & $node (Join-Path $root 'scripts\updates\export-usb.mjs') $Channel $ExportUsb
  if ($LASTEXITCODE -ne 0) { throw 'USB component export failed.' }
  return
}
. (Join-Path $root 'scripts\updates\recovery.ps1')
$rootDigest = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($root.ToLowerInvariant()))
$taskName = 'AIOS-Runtime-' + ([BitConverter]::ToString($rootDigest).Replace('-','').Substring(0,16))
if ($Register) {
  if (-not $PSBoundParameters.ContainsKey('Channel') -and -not $PSBoundParameters.ContainsKey('WindowStartHour') -and (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) { return }
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $PSCommandPath + '" -Scheduled -Channel ' + $Channel + ' -WindowStartHour ' + $WindowStartHour
  $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -Argument $arguments
  $triggers = @(foreach ($offset in 0,6,12,18) {
    New-ScheduledTaskTrigger -Daily -At ([datetime]::Today.AddHours(($WindowStartHour+$offset)%24))
  })
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 3)
  $principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType Interactive -RunLevel Limited
  Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Settings $settings -Principal $principal -Force | Out-Null
  $cache = Get-UpdatePath $root '.aios-updates'
  [IO.Directory]::CreateDirectory($cache) | Out-Null
  [IO.File]::WriteAllText((Get-UpdatePath $root '.aios-updates/runtime-channel.txt'),$Channel)
  return
}
if ($Unregister) {
  if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
  }
  return
}

if ($BeforeStart -and -not $PSBoundParameters.ContainsKey('Channel')) {
  $configured = Get-UpdatePath $root '.aios-updates/runtime-channel.txt'
  if (Test-Path -LiteralPath $configured) {
    $Channel = [IO.File]::ReadAllText($configured).Trim()
    if ($Channel -notin 'stable','pilot') { throw 'Invalid configured component channel.' }
  }
}

function Test-RuntimeBusy {
  $prefix = $root + '\'
  $installRuntime = Join-Path $root 'apps\zhizaoyunAIOS\runtime'
  $processes = @(Get-CimInstance Win32_Process -ErrorAction Stop)
  $ancestors = @{}
  if ($BeforeStart -or $env:AIOS_RUNTIME_BEFORE_START -eq '1') {
    $id = $PID
    while ($id -and -not $ancestors.ContainsKey($id)) {
      $ancestors[$id] = $true
      $item = $processes | Where-Object { $_.ProcessId -eq $id } | Select-Object -First 1
      if (-not $item) { break }
      $id = [int]$item.ParentProcessId
    }
  }
  $live = @($processes | Where-Object {
    $exe = $_.ExecutablePath
    $command = $_.CommandLine
    ($exe -and ($exe.StartsWith((Join-Path $installRuntime 'zhizaoyunAIOS\venv') + '\', [StringComparison]::OrdinalIgnoreCase) -or
                $exe.StartsWith((Join-Path $installRuntime 'qwenpaw-hub\venv') + '\', [StringComparison]::OrdinalIgnoreCase))) -or
    (-not $ancestors.ContainsKey([int]$_.ProcessId) -and $command -and $command.IndexOf($prefix, [StringComparison]::OrdinalIgnoreCase) -ge 0 -and
     $command -match '(start-ai-os\.(cmd|ps1)|start-hub\.(cmd|ps1)|setup-(ai-os|hub)\.ps1|scripts[\\/]start\.mjs)')
  })
  if ($live.Count) { return $true }
  return (@(Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object { $_.LocalPort -in 8088,8000 }).Count -gt 0)
}

function Invoke-RuntimeClient([string]$Operation) {
  $arguments = @($client,$Operation,$Channel)
  if ($BundleDirectory) { $arguments += (Resolve-Path -LiteralPath $BundleDirectory -ErrorAction Stop).Path }
  & $node @arguments
  if ($LASTEXITCODE -ne 0) { throw "Runtime component $Operation failed (exit $LASTEXITCODE)." }
}
if ($VerifyIdle) { if (Test-RuntimeBusy) { throw 'An AIOS service or installer is active.' }; return }
if ($CheckOnly) { Invoke-RuntimeClient 'check'; return }
$mutex = New-Object Threading.Mutex($false,'Local\ZhizaoyunAIOS.Update')
$held = $false
$fileLock = $null
try {
  try { $held = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
  if (-not $held -and $BeforeStart) { throw 'Another installation transaction is running. Retry launch after it finishes.' }
  if (-not $held) { throw 'Another product update or recovery is in progress.' }
  $cache = Get-UpdatePath $root '.aios-updates'
  [IO.Directory]::CreateDirectory($cache) | Out-Null
  $fileLock = [IO.File]::Open((Get-UpdatePath $root '.aios-updates/runtime.lock'),'OpenOrCreate','ReadWrite','None')
  $private = Get-UpdatePath $root '.aios-updates/runtime-private'
  [IO.Directory]::CreateDirectory($private) | Out-Null
  $acl = New-Object Security.AccessControl.DirectorySecurity
  $acl.SetAccessRuleProtection($true, $false)
  foreach ($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User, (New-Object Security.Principal.SecurityIdentifier('S-1-5-18')))) {
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow')))
  }
  Set-Acl -LiteralPath $private -AclObject $acl
  $env:AIOS_RUNTIME_UPDATE_MUTEX = '1'
  if ($BeforeStart) { $env:AIOS_RUNTIME_BEFORE_START = '1' }
  $pending = Test-Path -LiteralPath (Get-UpdatePath $root 'apps/zhizaoyunAIOS/runtime/runtime-update.pending.json')
  if ($pending -or $Recover) {
    if (Test-RuntimeBusy) { throw 'Close both managed runtimes before recovering the interrupted update.' }
    Invoke-RuntimeClient 'recover'
    if ($Recover) { return }
  }
  # Downloading can run while users work. Runtime swaps only run outside active
  # sessions; services with no trusted task-drain interface remain online.
  if ($BeforeStart) {
    $ready = Get-UpdatePath $root ('.aios-updates/runtime-ready-' + $Channel + '.json')
    if (-not (Test-Path -LiteralPath $ready) -or (Test-RuntimeBusy)) { return }
    try { Invoke-RuntimeClient 'apply-cached' }
    catch {
      if (Test-Path -LiteralPath (Get-UpdatePath $root 'apps/zhizaoyunAIOS/runtime/runtime-update.pending.json')) { throw }
      # Preserve diagnostics and let this verified, recovered installation launch.
      Move-Item -LiteralPath $ready -Destination ($ready + '.failed-' + [guid]::NewGuid().ToString('N'))
      Write-Warning ('Cached runtime was not installed: ' + $_.Exception.Message)
    }
    return
  }
  $downloadAction = if ($Scheduled) { 'scheduled-download' } else { 'download' }
  $status = Invoke-RuntimeClient $downloadAction | ConvertFrom-Json
  if ($DownloadOnly -or -not $status.available) { $status | ConvertTo-Json; return }
  $windowOpen = (((Get-Date).Hour - $WindowStartHour + 24) % 24) -lt 2
  if (($Scheduled -and -not $windowOpen) -or (Test-RuntimeBusy)) {
    Write-Output 'Runtime component cached. Installation will run at the next safe service start or maintenance window after both services stop.'
    return
  }
  Invoke-RuntimeClient 'apply-cached'
} finally {
  Remove-Item Env:AIOS_RUNTIME_UPDATE_MUTEX -ErrorAction SilentlyContinue
  Remove-Item Env:AIOS_RUNTIME_BEFORE_START -ErrorAction SilentlyContinue
  if ($fileLock) { $fileLock.Dispose() }
  if ($held) { $mutex.ReleaseMutex() }
  $mutex.Dispose()
}
