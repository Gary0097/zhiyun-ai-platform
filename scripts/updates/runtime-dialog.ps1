[CmdletBinding()]
param([switch]$Offline)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$root = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '..\..')).FullName
$entry = Join-Path $root 'runtime-update.ps1'
$title = '智造云 AIOS 内核更新'
$source = @{}
try {
    if ($Offline) {
        $picker = New-Object Windows.Forms.FolderBrowserDialog
        $picker.Description = '选择含内核 ZIP、更新清单和签名的文件夹'
        try {
            if ($picker.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { return }
            $source.BundleDirectory = $picker.SelectedPath
            $metadata = Get-Item -LiteralPath (Join-Path $picker.SelectedPath 'aios-runtime.json')
            if ($metadata.PSIsContainer -or $metadata.Length -gt 65536) { throw '离线清单无效。' }
            $hint = (Get-Content -LiteralPath $metadata.FullName -Raw -Encoding UTF8 | ConvertFrom-Json).channel
            if ($hint -notin 'stable','pilot') { throw '离线更新渠道无效。' }
            $source.Channel = $hint
        } finally { $picker.Dispose() }
    }

    $status = (& $entry -CheckOnly @source) | ConvertFrom-Json
    if (-not $status.available) {
        [void][Windows.Forms.MessageBox]::Show("当前内核 $($status.current) 已是本渠道可用版本。", $title)
        return
    }
    $sizeMiB = [Math]::Round($status.bytes / 1MB, 1)
    $label = if ($status.channel -eq 'pilot') { '试点' } else { '稳定' }
    $message = "更新渠道：$label`r`n本机内核：$($status.current)`r`n候选内核：$($status.version)`r`n组件大小：$sizeMiB MiB`r`n`r`n现在准备更新？正在运行的服务会继续工作，安装将在服务停止后进行。"
    if ([Windows.Forms.MessageBox]::Show($message, $title, 'YesNo', 'Question') -ne 'Yes') { return }
    & $entry @source | Out-Null
    $receipt = Join-Path $root 'apps\zhizaoyunAIOS\runtime\active-runtime.json'
    $installed = $null
    if (Test-Path -LiteralPath $receipt) {
        $installed = Get-Content -LiteralPath $receipt -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    if ($installed -and $installed.componentSequence -eq $status.componentSequence -and $installed.version -eq $status.version) {
        $message = "内核 $($status.version) 已安装。"
    } else {
        $message = '组件已准备好。保存工作并停止本安装的单机与 Hub 服务后可安装。'
        if ($Offline -and $status.channel -eq 'pilot') { $message += '停服后可再次导入该目录，安装本次选定的试点版本。' }
    }
    [void][Windows.Forms.MessageBox]::Show($message, $title)
} catch {
    [void][Windows.Forms.MessageBox]::Show("此次更新未完成。`r`n$($_.Exception.Message)", $title, 'OK', 'Warning')
    exit 1
}
