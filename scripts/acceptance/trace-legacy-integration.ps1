# Diagnostic replay of the released managed stub, solely after its genuine failure.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Installer,
    [Parameter(Mandatory=$true)][string]$InstallRoot
)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:RUNNER_OS -ne 'Windows' -or $env:GITHUB_JOB -ne 'bootstrap-migration') {
    throw 'Legacy integration tracing is restricted to the disposable hosted migration job.'
}
$exe = (Get-Item -LiteralPath $Installer).FullName
$root = (Get-Item -LiteralPath $InstallRoot).FullName
$tempRoot = (Get-Item -LiteralPath $env:RUNNER_TEMP).FullName
if ($exe -ne (Join-Path $tempRoot 'aios-office-1.6.1.exe') -or $root -ne (Join-Path $tempRoot 'AIOS migration')) {
    throw 'Unexpected locations for legacy migration diagnostics.'
}
if ((Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash -ne 'CC005165B192A6C2CC872E6FA310CEFDBCDDE9982E150D29DC358A2A086BA6F6') {
    throw 'Unexpected legacy executable.'
}
$installLog = [IO.File]::ReadAllText((Join-Path $root 'install-log.txt'))
if (-not $installLog.Contains('failed: 系统集成失败。')) {
    Write-Output 'The published installer did not report a system integration failure.'
    return
}

# The old executable deliberately returns false and discards the real exception.
# Record first-chance exceptions within the replay thread before that old catch runs.
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Reflection;
using System.Runtime.ExceptionServices;
using System.Threading;

public static class LegacyIntegrationTrace
{
    public static void Run(string exe, string root)
    {
        var installer = Assembly.LoadFile(exe).GetType("Installer", true);
        var integrate = installer.GetMethod("RegisterIntegration", BindingFlags.Static | BindingFlags.NonPublic);
        if (integrate == null) throw new MissingMethodException("RegisterIntegration");
        int threadId = Thread.CurrentThread.ManagedThreadId;
        var recent = new Queue<Exception>();
        EventHandler<FirstChanceExceptionEventArgs> record = delegate(object sender, FirstChanceExceptionEventArgs args) {
            if (Thread.CurrentThread.ManagedThreadId != threadId) return;
            if (recent.Count == 16) recent.Dequeue();
            recent.Enqueue(args.Exception);
        };
        AppDomain.CurrentDomain.FirstChanceException += record;
        try {
            var result = integrate.Invoke(null, new object[] { root, true });
            Console.WriteLine("Original RegisterIntegration diagnostic replay returned {0}", result);
        } finally {
            AppDomain.CurrentDomain.FirstChanceException -= record;
            foreach (Exception error in recent)
                Console.WriteLine("Original integration first-chance 0x{0:X8}: {1}", error.HResult, error);
        }
    }
}
'@
[LegacyIntegrationTrace]::Run($exe, $root)
