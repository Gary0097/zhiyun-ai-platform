# Hosted Windows acceptance uses the same account and shell registration as the installer.
function Initialize-AiosTestShellFolders {
    [CmdletBinding()]
    param([switch]$PrepareLegacy)
    foreach ($kind in 'DesktopDirectory','ApplicationData','Programs') {
        $location = [Environment]::GetFolderPath($kind, 'DoNotVerify')
        $exists = [IO.Directory]::Exists($location)
        Write-Host "Windows known folder $kind=<$location>, exists=$exists"
        if ($PrepareLegacy) {
            $resolved = [Environment]::GetFolderPath($kind, 'Create')
            if (-not [IO.Path]::IsPathRooted($resolved) -or -not [IO.Directory]::Exists($resolved)) {
                throw "Cannot create Windows shell folder $kind for this account."
            }
        }
    }
    if ($PrepareLegacy) {
        # v1.6.1 builds this path from Roaming AppData even if Programs is redirected.
        $oldPrograms = Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'Microsoft\Windows\Start Menu\Programs'
        $null = [IO.Directory]::CreateDirectory($oldPrograms)
        $destinations = ([Environment]::GetFolderPath('DesktopDirectory')), $oldPrograms
        $shell = New-Object -ComObject WScript.Shell
        foreach ($dir in $destinations) {
            $probe = Join-Path $dir ('AIOS acceptance ' + [guid]::NewGuid().ToString('N') + '.lnk')
            try {
                $link = $shell.CreateShortcut($probe)
                $program = (Get-Process -Id $PID).Path
                $link.TargetPath = $program
                $link.WorkingDirectory = Split-Path -Parent $program
                $link.IconLocation = $program + ',0'
                $link.Save()
                if (-not [IO.File]::Exists($probe) -or $shell.CreateShortcut($probe).TargetPath -ne $program) {
                    throw "Shell shortcut failed read-back at $probe"
                }
            } catch {
                $inner = $_.Exception.GetBaseException()
                throw ('WSH shortcut preflight in <{0}> failed, HRESULT 0x{1:X8}: {2}' -f $dir,$inner.HResult,$inner.Message)
            } finally {
                if ([IO.File]::Exists($probe)) { [IO.File]::Delete($probe) }
            }
        }
    }
}

function Assert-AiosTestShellIntegration {
    [CmdletBinding()]
    param([Parameter(Mandatory=$true)][string]$InstallRoot, [switch]$Legacy)
    $desktop = [Environment]::GetFolderPath('DesktopDirectory')
    $programs = if ($Legacy) {
        Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'Microsoft\Windows\Start Menu\Programs'
    } else {
        [Environment]::GetFolderPath('Programs')
    }
    $target = Join-Path $InstallRoot '智造云AI-OS.exe'
    $uninstall = Join-Path $InstallRoot 'Uninstall.exe'
    if (-not [IO.File]::Exists($target) -or -not [IO.File]::Exists($uninstall)) { throw 'Missing launcher or uninstaller.' }
    # Read through the Unicode Windows Shell API used by Explorer. Legacy WSH
    # rejects Chinese target paths on some English-language installations.
    $explorer = New-Object -ComObject Shell.Application
    foreach ($dir in $desktop,$programs) {
        if (-not [IO.Path]::IsPathRooted($dir)) { throw 'Installer did not initialize a user shell folder.' }
        $path = Join-Path $dir '智造云 AI-OS.lnk'
        if (-not [IO.File]::Exists($path)) { throw "Missing installed shortcut $path" }
        $item = $explorer.NameSpace($dir).ParseName([IO.Path]::GetFileName($path))
        if (-not $item -or -not $item.IsLink) { throw "Windows Shell did not recognize the real shortcut at <$path>." }
        $shortcut = $item.GetLink
        if ($shortcut.Path -ne $target -or $shortcut.WorkingDirectory -ne $InstallRoot) {
            throw "Incorrect shortcut at <$path> pointing to <$($shortcut.Path)> in <$($shortcut.WorkingDirectory)>."
        }
    }
    $key = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ZhizaoyunAIOS' -ErrorAction Stop
    if ($key.InstallLocation -ne $InstallRoot -or $key.UninstallString -ne ('"' + $uninstall + '"') -or
        [string]::IsNullOrWhiteSpace($key.DisplayName) -or [string]::IsNullOrWhiteSpace($key.DisplayVersion)) {
        throw 'Current-user uninstall registration is incomplete or points to another installation.'
    }
    Write-Host 'PASS both real user shortcuts and the current-user uninstall registration.'
}
