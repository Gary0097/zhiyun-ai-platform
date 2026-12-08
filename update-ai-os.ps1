[CmdletBinding()]
param([switch]$CheckOnly, [string]$Recover = '')
$ErrorActionPreference = 'Stop'
# A launcher inherited from PowerShell 7 can carry its module search path.
# Load the Windows PowerShell security module explicitly for Set-Acl/Get-FileHash.
Import-Module (Join-Path $PSHOME 'Modules/Microsoft.PowerShell.Security/Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
$Root = [IO.Path]::GetFullPath($PSScriptRoot)
. (Join-Path $Root 'scripts/updates/recovery.ps1')
Add-Type -AssemblyName System.Windows.Forms
$mutex = New-Object Threading.Mutex($false, 'Local\ZhizaoyunAIOS.Update')
$locked = $false
$transaction = $null
$progressForm = $null
$officeInstaller = $null
function Show-UpdateStatus([string]$Text) {
    if ($CheckOnly) { return }
    if (-not $script:progressForm) {
        $script:progressForm = New-Object Windows.Forms.Form
        $script:progressForm.Text = '智造云 AIOS 更新'
        $script:progressForm.Width = 460; $script:progressForm.Height = 150
        $script:progressForm.StartPosition = 'CenterScreen'
        $script:progressForm.ControlBox = $false
        $script:progressLabel = New-Object Windows.Forms.Label
        $script:progressLabel.Dock = 'Fill'
        $script:progressLabel.Padding = New-Object Windows.Forms.Padding(16)
        $script:progressForm.Controls.Add($script:progressLabel)
        $bar = New-Object Windows.Forms.ProgressBar
        $bar.Dock = 'Bottom'; $bar.Style = 'Marquee'
        $script:progressForm.Controls.Add($bar)
        $script:progressForm.Show()
    }
    $script:progressLabel.Text = $Text
    [Windows.Forms.Application]::DoEvents()
}
function Invoke-UpdateClient([string]$Action) {
    $node = Join-Path $Root 'extras/node/node.exe'
    if (-not (Test-Path -LiteralPath $node)) { $node = (Get-Command node -ErrorAction Stop).Source }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $node
    $psi.Arguments = '"' + (Join-Path $Root 'scripts/updates/client.mjs') + '" ' + $Action
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $child = [Diagnostics.Process]::Start($psi)
    $stdout = $child.StandardOutput.ReadToEndAsync(); $stderr = $child.StandardError.ReadToEndAsync()
    while (-not $child.WaitForExit(100)) { [Windows.Forms.Application]::DoEvents() }
    if ($child.ExitCode -ne 0) { throw $stderr.Result }
    return ($stdout.Result | ConvertFrom-Json)
}
try {
    $locked = $mutex.WaitOne(0)
    if (-not $locked) { throw '另一个更新任务正在运行。' }
    if (Test-Path -LiteralPath (Join-Path $Root '.git')) { throw '源码工作目录请通过 PR 升级；在线安装器仅用于已安装的软件。' }
    $cache = Get-UpdatePath $Root '.aios-updates'
    New-Item -ItemType Directory -Force -Path $cache | Out-Null
    # Backups include secrets: restrict inheritance before writing any backup.
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User, (New-Object Security.Principal.SecurityIdentifier('S-1-5-18')))) {
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $cache -AclObject $acl
    if ($Recover) {
        if ($Recover -notmatch '^transaction-[a-f0-9]{32}$') { throw '恢复编号无效。' }
        $transaction = Get-UpdatePath $Root ".aios-updates/$Recover"
        Assert-UpdateStopped $Root
        Restore-UpdatePrograms $Root $transaction
        [Windows.Forms.MessageBox]::Show('旧程序已恢复。用户数据未覆盖；若新版做过数据迁移，请按备份恢复说明核对后再启动。', '智造云 AIOS') | Out-Null
        exit 0
    }
    Show-UpdateStatus '正在检查经过审核的智造云正式版本…'
    $info = Invoke-UpdateClient 'check'
    if ($CheckOnly) { $info | ConvertTo-Json; exit 0 }
    if (-not $info.available) { [Windows.Forms.MessageBox]::Show($info.message, '智造云 AIOS') | Out-Null; exit 0 }
    $answer = [Windows.Forms.MessageBox]::Show("发现智造云 AIOS $($info.version)，当前 $($info.current)。`n将下载更新、停止本安装服务、完整备份后覆盖安装。请先保存工作。`n更新包约 $([math]::Ceiling($info.size / 1MB)) MB；备份需要额外磁盘空间。`n是否继续？", '智造云 AIOS 更新', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { exit 0 }
    Show-UpdateStatus '正在下载并校验更新包，请稍候…'
    $package = Invoke-UpdateClient 'download'
    if (-not $package.available -or $package.version -ne $info.version -or $package.edition -ne $info.edition -or $package.sha256 -ne $info.sha256) { throw '更新版本已变化，请重新检查。' }
    if ($info.edition -eq 'office') {
        if ($package.publisherCertSha256 -cne $info.publisherCertSha256) { throw '授权发布者证书已变化，请重新检查更新。' }
        # Hold the actual downloaded EXE against replacement or modification through CreateProcess.
        $officeInstaller = [IO.File]::Open($package.path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        & (Join-Path $Root 'scripts/updates/assert-office-publisher.ps1') -Installer $package.path -PublisherCertSha256 $info.publisherCertSha256 | Out-Null
    }
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $package.path).Hash.ToLowerInvariant() -ne $package.sha256) { throw '安装前校验失败。' }
    Show-UpdateStatus '正在停止本安装服务，准备完整备份…'
    Stop-UpdateServices $Root
    $transaction = Join-Path $cache ('transaction-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $transaction | Out-Null
    Show-UpdateStatus '正在备份程序、工作区和账号数据，请勿关闭电脑…'
    New-UpdateSnapshot $Root $transaction { [Windows.Forms.Application]::DoEvents() }
    # This process has loaded all recovery functions before the installer can replace scripts.
    Assert-UpdateStopped $Root
    Show-UpdateStatus '正在安装更新并等待服务启动，首次准备可能需要数分钟…'
    $installInfo = New-Object Diagnostics.ProcessStartInfo
    $installInfo.FileName = $package.path; $installInfo.Arguments = '--dir "' + $Root.TrimEnd('\') + '"'
    $installInfo.UseShellExecute = $false; $installInfo.CreateNoWindow = $true
    $installInfo.EnvironmentVariables['AIOS_UPDATE_TRANSACTION'] = $transaction
    $installer = [Diagnostics.Process]::Start($installInfo)
    if ($officeInstaller) { $officeInstaller.Dispose(); $officeInstaller = $null }
    while (-not $installer.WaitForExit(100)) { [Windows.Forms.Application]::DoEvents() }
    if ($installer.ExitCode -ne 0) { throw "安装器失败（$($installer.ExitCode)），请使用保留的备份恢复。" }
    $appRoot = Join-Path $Root 'apps/zhizaoyunAIOS'
    $bootstrapVersion = (Get-Content -Raw (Join-Path $appRoot 'qwenpaw.lock.json') | ConvertFrom-Json).version
    if ($package.edition -eq 'office') {
        $product = Get-Content -Raw (Join-Path $appRoot 'product.json') | ConvertFrom-Json
        if ($product.id -ne 'zhiyun-ai-os' -or $product.edition -ne 'office' -or $product.version -ne $package.version) { throw '安装后办公发行版本不一致。' }
        $actual = $product.version
        $node = Join-Path $Root 'extras/node/node.exe'
        $expectedRuntime = & $node (Join-Path $Root 'scripts/updates/runtime-client.mjs') expected-version
        if ($LASTEXITCODE -ne 0 -or -not $expectedRuntime) { throw '无法核验安装后的内核版本记录。' }
    } else {
        $actual = $bootstrapVersion
        if ($actual -ne $package.version) { throw '安装后标准版版本不一致。' }
        $expectedRuntime = $bootstrapVersion
    }
    $envs = @('zhizaoyunAIOS')
    if ($package.edition -eq 'office') { $envs += 'qwenpaw-hub' }
    foreach ($name in $envs) {
        $python = Join-Path $appRoot "runtime/$name/venv/Scripts/python.exe"
        $observed = & $python -I -c "from importlib.metadata import version; print(version('qwenpaw'))"
        if ($LASTEXITCODE -ne 0 -or $observed -ne $expectedRuntime) { throw "安装后 $name 的实际内核版本核验失败。" }
    }
    [Windows.Forms.MessageBox]::Show("更新到 $actual 完成。`n备份保留于 $transaction。`nHub 请按原入口重新启动。", '智造云 AIOS') | Out-Null
} catch {
    $message = $_.Exception.Message
    if ($transaction -and (Test-Path -LiteralPath (Join-Path $transaction 'state.json'))) {
        # Do not automatically restore databases after a newer runtime may have migrated them.
        $message += "`n完整备份：$transaction`n停止所有服务后，用 PowerShell 运行备份目录内的 restore.ps1 恢复程序。数据恢复请参照在线更新说明。"
    }
    if ($CheckOnly) { Write-Error $message } else { [Windows.Forms.MessageBox]::Show($message, '更新未完成', 'OK', 'Error') | Out-Null }
    exit 1
} finally {
    if ($officeInstaller) { $officeInstaller.Dispose() }
    if ($progressForm) { $progressForm.Dispose() }
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
