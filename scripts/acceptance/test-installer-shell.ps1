# Compile the new installer and exercise the real Windows shell before packaging.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:RUNNER_OS -ne 'Windows') {
    throw 'The shell integration smoke test requires a disposable hosted Windows account.'
}
. (Join-Path $PSScriptRoot 'windows-shell-integration.ps1')
Initialize-AiosTestShellFolders
$registry = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ZhizaoyunAIOS'
if (Test-Path -LiteralPath $registry) { throw 'This profile already has an AIOS installation.' }
$folders = foreach ($kind in 'DesktopDirectory','Programs') {
    [Environment]::GetFolderPath($kind, 'DoNotVerify')
}
foreach ($dir in $folders) {
    if ($dir -and (Test-Path -LiteralPath (Join-Path $dir '智造云 AI-OS.lnk'))) {
        throw 'This profile already has an AIOS shortcut.'
    }
}
$repo = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '..\..')).FullName
$srcDir = Join-Path $repo 'scripts\exe-installer'
$root = Join-Path $env:RUNNER_TEMP ('AIOS shell 验收 ' + [guid]::NewGuid().ToString('N'))
$target = Join-Path $root '中文 体验'
$source = Join-Path $root 'ShellTest.cs'
$exe = Join-Path $root 'ShellTest.exe'
$entry = @'
using System;
using System.IO;
public static class ShellTest
{
    [STAThread]
    public static void Main(string[] args)
    {
        if (args[0] == "install") Installer.RegisterIntegration(args[1]);
        else if (args[0] == "remove") Uninstaller.RemoveIntegration(args[1]);
        else throw new ArgumentException("Unexpected test action");
    }
}
static class VersionInfo { public const string AppVersion = "1.8.0"; }
'@
try {
    $null = [IO.Directory]::CreateDirectory((Join-Path $target 'branding'))
    [IO.File]::WriteAllText($source, $entry)
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    & $csc /nologo /codepage:65001 /target:exe /main:ShellTest "/out:$exe" /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll /r:System.Windows.Forms.dll /r:System.Drawing.dll (Join-Path $srcDir 'bootstrap.cs') (Join-Path $srcDir 'wizard.cs') (Join-Path $srcDir 'uninstaller.cs') $source
    if ($LASTEXITCODE) { throw 'Native shortcut smoke test did not compile.' }
    Copy-Item -LiteralPath (Join-Path $repo 'branding\app.ico') -Destination (Join-Path $target 'branding\app.ico')
    foreach ($name in '智造云AI-OS.exe','Uninstall.exe') { Copy-Item -LiteralPath $exe -Destination (Join-Path $target $name) }
    & $exe install $target
    if ($LASTEXITCODE) { throw 'Native Windows shell integration failed.' }
    Assert-AiosTestShellIntegration -InstallRoot $target
    & $exe remove $target
    if ($LASTEXITCODE) { throw 'Native Windows shell integration removal failed.' }
    foreach ($kind in 'DesktopDirectory','Programs') {
        $dir = [Environment]::GetFolderPath($kind)
        if (Test-Path -LiteralPath (Join-Path $dir '智造云 AI-OS.lnk')) { throw "Owned shortcut remained in $dir" }
    }
    if (Test-Path -LiteralPath $registry) { throw 'Owned uninstall registration remained.' }
    Write-Host 'PASS Windows .NET compile, native shell link install and removal, both independent WSH read-backs and HKCU registration.'
} finally {
    if ([IO.Directory]::Exists($root)) { Remove-Item -LiteralPath $root -Recurse -Force }
}
