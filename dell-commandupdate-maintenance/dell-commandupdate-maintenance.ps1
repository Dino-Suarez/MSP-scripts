<#
.SYNOPSIS
    Installs, updates, or uninstalls Dell Command | Update (DCU). Built for use as a Datto RMM component.

.DESCRIPTION
    Action (single argument):
      Install   - Finds the latest DCU release and installs it (skips if the latest or newer is already installed).
      Update    - Only acts if DCU is already installed; installs the latest release if the installed version is lower.
      Uninstall - Removes DCU (Classic and Universal/UWP variants, any version) plus leftover files, registry keys and tasks.

    Datto RMM usage:
      Create a component variable named "Action" of type Selection (Install, Update, Uninstall).
      Datto exposes component variables as environment variables, so $env:Action is read automatically.
      The script can also be run directly:  .\Manage-DellCommandUpdate.ps1 Install

    Latest-version discovery:
      Dell's download page is JavaScript-rendered and has no stable "latest" URL, so the script reads the
      community-maintained winget-pkgs manifests for Dell.CommandUpdate (version, Dell CDN URL, SHA256).
      To bypass discovery, set the env variables DCU_URL (and optionally DCU_VERSION / DCU_SHA256).

    Exit codes: 0 = success / nothing to do, 1 = failure.
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Action
)

# ----------------------------------------------------------------------------------------------
# Setup
# ----------------------------------------------------------------------------------------------
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$WorkDir = "$env:SystemDrive\temp"
$LogFile = Join-Path $WorkDir 'DCU-Component.log'
New-Item -Path $WorkDir -ItemType Directory -Force | Out-Null

# DCU 5.7.2+ requires .NET Desktop Runtime 10.0.8+ (silent install aborts without it).
$DotNetRequiredFromDcu = [version]'5.7.2'
$DotNetMinimum         = [version]'10.0.8'

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    try { Add-Content -Path $LogFile -Value $line } catch { }
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-OsArch {
    # Works from 32-bit or 64-bit PowerShell hosts.
    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    switch ($arch.ToUpper()) {
        'ARM64' { 'arm64' }
        'AMD64' { 'x64' }
        default { throw "Unsupported processor architecture: $arch" }
    }
}

function ConvertTo-SafeVersion {
    param([string]$Text)
    if (-not $Text) { return $null }
    $m = [regex]::Match($Text, '\d+(\.\d+){1,3}')
    if ($m.Success) { try { return [version]$m.Value } catch { } }
    return $null
}

# ----------------------------------------------------------------------------------------------
# Detection
# ----------------------------------------------------------------------------------------------
function Get-MsiProductVersion {
    <# Reads the Windows Installer ProductVersion (what Get-Package's msi provider reports). #>
    param([string]$ProductCode)
    if ($ProductCode -notmatch '^\{[0-9A-Fa-f\-]{36}\}$') { return $null }
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $v = $installer.ProductInfo($ProductCode, 'VersionString')
        if ($v) { return [string]$v }
    } catch { }
    return $null
}

function Get-DcuInstallation {
    <# Returns every DCU installation found (Classic MSI, and Universal/UWP). #>
    $results = @()

    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($item in (Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue)) {
        if ($item.DisplayName -like 'Dell Command*Update*') {
            # DisplayVersion can carry an internal build number (e.g. 5.7.28.0 for release 5.7.1),
            # so prefer the Windows Installer ProductVersion and fall back to DisplayVersion.
            $msiVer  = Get-MsiProductVersion $item.PSChildName
            $display = [string]$item.DisplayVersion
            $chosen  = if ($msiVer) { $msiVer } else { $display }
            $raw     = if ($msiVer -and $display -and $msiVer -ne $display) { "$msiVer (MSI ProductVersion; registry DisplayVersion is $display)" } else { $chosen }
            $results += [pscustomobject]@{
                Source          = 'Registry'
                Name            = $item.DisplayName
                Version         = ConvertTo-SafeVersion $chosen
                RawVersion      = $raw
                UninstallString = $item.UninstallString
                KeyName         = $item.PSChildName
                Variant         = $(if ($item.DisplayName -like '*Universal*') { 'Universal' } else { 'Classic' })
            }
        }
    }

    try {
        foreach ($pkg in (Get-AppxPackage -AllUsers -Name 'DellInc.DellCommandUpdate*' -ErrorAction SilentlyContinue)) {
            $results += [pscustomobject]@{
                Source          = 'Appx'
                Name            = $pkg.Name
                Version         = ConvertTo-SafeVersion $pkg.Version
                RawVersion      = [string]$pkg.Version
                UninstallString = $null
                KeyName         = $pkg.PackageFullName
                Variant         = 'Universal'
            }
        }
    } catch {
        Write-Log "Appx query failed (non-fatal): $($_.Exception.Message)" 'WARN'
    }

    return $results
}

function Get-HighestInstalledVersion {
    param($Installs)
    $Installs | Where-Object Version | Sort-Object Version -Descending | Select-Object -First 1
}

# ----------------------------------------------------------------------------------------------
# Latest-version discovery
# ----------------------------------------------------------------------------------------------
function Get-LatestDcuRelease {
    $arch = Get-OsArch

    # Manual override
    if ($env:DCU_URL) {
        Write-Log "Using DCU_URL override: $($env:DCU_URL)"
        $ver = ConvertTo-SafeVersion $env:DCU_VERSION
        if (-not $ver) { $ver = ConvertTo-SafeVersion ([IO.Path]::GetFileName($env:DCU_URL)) }
        if (-not $ver) { throw 'DCU_URL was supplied but the version could not be determined. Also set DCU_VERSION.' }
        return [pscustomobject]@{ Version = $ver; Url = $env:DCU_URL; Sha256 = $env:DCU_SHA256 }
    }

    $headers = @{ 'User-Agent' = 'DCU-Datto-Component' }
    $api     = 'https://api.github.com/repos/microsoft/winget-pkgs/contents/manifests/d/Dell/CommandUpdate'
    $raw     = 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/d/Dell/CommandUpdate'

    Write-Log 'Querying winget-pkgs for the latest Dell.CommandUpdate version...'
    $listing = Invoke-RestMethod -Uri $api -Headers $headers -UseBasicParsing

    $versions = $listing |
        Where-Object { $_.type -eq 'dir' -and $_.name -match '^\d+(\.\d+)+$' } |
        ForEach-Object { [version]$_.name } |
        Sort-Object -Descending

    if (-not $versions) { throw 'No version folders found in the winget-pkgs manifest listing.' }

    # Walk from newest to oldest until a manifest with an installer for this architecture is found.
    foreach ($v in $versions | Select-Object -First 5) {
        $manifestUrl = "$raw/$v/Dell.CommandUpdate.installer.yaml"
        try {
            $yaml = (Invoke-WebRequest -Uri $manifestUrl -Headers $headers -UseBasicParsing).Content
        } catch {
            Write-Log "No installer manifest for $v, trying next." 'WARN'
            continue
        }

        # Minimal YAML parsing: split into installer entries on "- Architecture:" lines.
        $entries = @()
        $current = $null
        foreach ($line in ($yaml -split "`r?`n")) {
            if ($line -match '^\s*-?\s*Architecture:\s*(\S+)') {
                $current = @{ Arch = $Matches[1].Trim('"''') }
                $entries += $current
            }
            elseif ($current -and $line -match '^\s*InstallerUrl:\s*(\S+)')    { $current.Url  = $Matches[1].Trim('"''') }
            elseif ($current -and $line -match '^\s*InstallerSha256:\s*(\S+)') { $current.Sha  = $Matches[1].Trim('"''') }
        }

        $pick = $entries | Where-Object { $_.Arch -eq $arch -and $_.Url } | Select-Object -First 1
        if (-not $pick -and $arch -eq 'x64') {
            # Some manifests list a single installer without architecture-specific entries
            $pick = $entries | Where-Object { $_.Url } | Select-Object -First 1
        }
        if ($pick) {
            Write-Log "Latest available version for $arch is $v."
            return [pscustomobject]@{ Version = $v; Url = $pick.Url; Sha256 = $pick.Sha }
        }
        Write-Log "Version $v has no $arch installer, trying next." 'WARN'
    }

    throw "Could not find a Dell Command | Update installer for architecture '$arch'."
}

# ----------------------------------------------------------------------------------------------
# Prerequisites
# ----------------------------------------------------------------------------------------------
function Get-DotNetDesktopVersions {
    param([ValidateSet('x64', 'arm64')][string]$Arch)
    $osArch = Get-OsArch
    $pf     = $env:ProgramW6432
    $paths  = @()
    if ($Arch -eq $osArch) { $paths += Join-Path $pf 'dotnet\shared\Microsoft.WindowsDesktop.App' }
    if ($Arch -eq 'x64' -and $osArch -eq 'arm64') { $paths += Join-Path $pf 'dotnet\x64\shared\Microsoft.WindowsDesktop.App' }

    foreach ($p in $paths) {
        if (Test-Path $p) {
            Get-ChildItem $p -Directory | ForEach-Object { ConvertTo-SafeVersion $_.Name } | Where-Object { $_ }
        }
    }
}

function Confirm-DotNetPrerequisite {
    param([version]$TargetDcuVersion)
    if ($TargetDcuVersion -lt $DotNetRequiredFromDcu) { return }

    $osArch   = Get-OsArch
    $required = if ($osArch -eq 'arm64') { @('arm64', 'x64') } else { @('x64') }

    foreach ($arch in $required) {
        $ok = Get-DotNetDesktopVersions -Arch $arch | Where-Object { $_.Major -eq 10 -and $_ -ge $DotNetMinimum }
        if ($ok) { Write-Log ".NET Desktop Runtime >= $DotNetMinimum ($arch) present."; continue }

        Write-Log ".NET Desktop Runtime >= $DotNetMinimum ($arch) missing; installing it (required by DCU $TargetDcuVersion)."
        $url  = "https://aka.ms/dotnet/10.0/windowsdesktop-runtime-win-$arch.exe"
        $file = Join-Path $WorkDir "windowsdesktop-runtime-$arch.exe"
        Invoke-WebRequest -Uri $url -OutFile $file -UseBasicParsing -UserAgent 'Mozilla/5.0'

        $sig = Get-AuthenticodeSignature $file
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Microsoft') {
            throw ".NET runtime installer signature check failed ($($sig.Status))."
        }
        $p = Start-Process -FilePath $file -ArgumentList '/install', '/quiet', '/norestart' -Wait -PassThru
        if ($p.ExitCode -notin 0, 3010) { throw ".NET runtime installer failed with exit code $($p.ExitCode)." }

        $ok = Get-DotNetDesktopVersions -Arch $arch | Where-Object { $_.Major -eq 10 -and $_ -ge $DotNetMinimum }
        if (-not $ok) {
            throw ".NET Desktop Runtime >= $DotNetMinimum ($arch) still not detected after install. The 'latest 10.0' build from Microsoft may be older than required."
        }
        Remove-Item $file -Force -ErrorAction SilentlyContinue
    }
}

# ----------------------------------------------------------------------------------------------
# Uninstall
# ----------------------------------------------------------------------------------------------
function Stop-DcuProcesses {
    foreach ($name in 'DellCommandUpdate', 'dcu-cli', 'DCUService', 'DellCommandUpdateService') {
        Get-Process -Name $name -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    # Any DCU-named service
    Get-Service -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'DellCommandUpdate*' -or $_.DisplayName -like 'Dell Command*Update*' } |
        ForEach-Object {
            Write-Log "Stopping service $($_.Name)"
            Stop-Service -Name $_.Name -Force -ErrorAction SilentlyContinue
        }
}

function Uninstall-Dcu {
    $installs = @(Get-DcuInstallation)
    if (-not $installs) { Write-Log 'No Dell Command | Update installation registered; will still sweep for leftovers.' }

    Stop-DcuProcesses

    foreach ($i in $installs) {
        Write-Log "Removing: $($i.Name) $($i.RawVersion) [$($i.Variant)/$($i.Source)]"
        try {
            if ($i.Source -eq 'Appx') {
                Get-AppxPackage -AllUsers -Name 'DellInc.DellCommandUpdate*' | Remove-AppxPackage -AllUsers -ErrorAction Stop
            }
            else {
                $guid = [regex]::Match("$($i.UninstallString) $($i.KeyName)", '\{[0-9A-Fa-f\-]{36}\}').Value
                if ($guid) {
                    $log = Join-Path $WorkDir ("uninstall-{0}.log" -f ($guid -replace '[{}]', ''))
                    $p = Start-Process msiexec.exe -ArgumentList "/x $guid /qn /norestart /l*v `"$log`"" -Wait -PassThru
                    if ($p.ExitCode -notin 0, 1605, 1641, 3010) { Write-Log "msiexec exit code $($p.ExitCode) for $guid" 'WARN' }
                }
                elseif ($i.UninstallString) {
                    # Non-MSI uninstaller: try Dell's silent switch
                    $exe = [regex]::Match($i.UninstallString, '^\s*"?([^"]+?\.exe)"?').Groups[1].Value
                    if ($exe -and (Test-Path $exe)) {
                        $p = Start-Process $exe -ArgumentList '/s' -Wait -PassThru
                        Write-Log "Uninstaller exit code $($p.ExitCode)"
                    }
                }
            }
        } catch {
            Write-Log "Removal of $($i.Name) reported an error: $($_.Exception.Message)" 'WARN'
        }
    }

    # Universal variant: also remove the provisioned (all-new-users) package
    try {
        Get-AppxProvisionedPackage -Online -ErrorAction Stop |
            Where-Object DisplayName -like 'DellInc.DellCommandUpdate*' |
            ForEach-Object { Write-Log "Removing provisioned package $($_.DisplayName)"; Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName | Out-Null }
    } catch { Write-Log "Provisioned package cleanup skipped: $($_.Exception.Message)" 'WARN' }

    Stop-DcuProcesses

    # Leftover services
    Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'DellCommandUpdate*' } | ForEach-Object {
        Write-Log "Deleting leftover service $($_.Name)"
        & sc.exe delete $_.Name | Out-Null
    }

    # Leftover scheduled tasks
    try {
        Get-ScheduledTask -ErrorAction SilentlyContinue |
            Where-Object { $_.TaskName -like '*DellCommandUpdate*' -or $_.TaskName -like 'Dell Command*Update*' -or $_.TaskPath -like '*DellCommandUpdate*' } |
            ForEach-Object { Write-Log "Removing scheduled task $($_.TaskPath)$($_.TaskName)"; Unregister-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath -Confirm:$false }
    } catch { Write-Log "Scheduled task cleanup skipped: $($_.Exception.Message)" 'WARN' }

    # Leftover folders (machine-wide)
    $folders = @(
        (Join-Path $env:ProgramW6432 'Dell\CommandUpdate'),
        (Join-Path ${env:ProgramFiles(x86)} 'Dell\CommandUpdate'),
        (Join-Path $env:ProgramData 'Dell\CommandUpdate'),
        (Join-Path $env:ProgramData 'Dell\UpdateService'),
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Dell Command Update'),
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Dell\Dell Command Update')
    )
    # Per-user data
    foreach ($u in (Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue)) {
        $folders += Join-Path $u.FullName 'AppData\Local\Dell\CommandUpdate'
        $folders += Join-Path $u.FullName 'AppData\Local\Packages\DellInc.DellCommandUpdate*'
    }
    foreach ($f in $folders) {
        foreach ($match in (Get-Item -Path $f -Force -ErrorAction SilentlyContinue)) {
            Write-Log "Deleting folder $($match.FullName)"
            Remove-Item -LiteralPath $match.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    # Dell parent folders: remove only if now empty
    foreach ($parent in @((Join-Path $env:ProgramW6432 'Dell'), (Join-Path ${env:ProgramFiles(x86)} 'Dell'), (Join-Path $env:ProgramData 'Dell'))) {
        if ((Test-Path $parent) -and -not (Get-ChildItem $parent -Force -ErrorAction SilentlyContinue)) {
            Remove-Item $parent -Force -ErrorAction SilentlyContinue
        }
    }

    # Leftover registry
    $regPaths = @(
        'HKLM:\SOFTWARE\Dell\UpdateService',
        'HKLM:\SOFTWARE\WOW6432Node\Dell\UpdateService',
        'HKLM:\SOFTWARE\Dell\CommandUpdate',
        'HKLM:\SOFTWARE\WOW6432Node\Dell\CommandUpdate'
    )
    foreach ($r in $regPaths) {
        if (Test-Path $r) { Write-Log "Deleting registry key $r"; Remove-Item $r -Recurse -Force -ErrorAction SilentlyContinue }
    }
    # Orphaned Add/Remove Programs entries
    foreach ($base in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall') {
        Get-ChildItem $base -ErrorAction SilentlyContinue | Where-Object {
            (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DisplayName -like 'Dell Command*Update*'
        } | ForEach-Object { Write-Log "Deleting orphaned uninstall entry $($_.PSChildName)"; Remove-Item $_.PSPath -Recurse -Force -ErrorAction SilentlyContinue }
    }

    # Verify
    $left = @(Get-DcuInstallation)
    if ($left) { throw "Dell Command | Update is still registered after uninstall: $(($left | ForEach-Object { $_.Name }) -join ', ')" }
    Write-Log 'Dell Command | Update has been removed.'
}

# ----------------------------------------------------------------------------------------------
# Install
# ----------------------------------------------------------------------------------------------
function Install-Dcu {
    param($Release)

    Confirm-DotNetPrerequisite -TargetDcuVersion $Release.Version

    # The Universal (UWP) and Classic variants should not coexist; remove Universal first.
    $universal = @(Get-DcuInstallation | Where-Object Variant -eq 'Universal')
    if ($universal) {
        Write-Log 'Universal (UWP) variant detected; removing it before installing the Classic variant.'
        Uninstall-Dcu
    }

    $file = Join-Path $WorkDir ([IO.Path]::GetFileName(([uri]$Release.Url).LocalPath))
    Write-Log "Downloading $($Release.Url)"
    Invoke-WebRequest -Uri $Release.Url -OutFile $file -UseBasicParsing -UserAgent 'Mozilla/5.0'

    if ($Release.Sha256) {
        $actual = (Get-FileHash -Path $file -Algorithm SHA256).Hash
        if ($actual -ne $Release.Sha256) { Remove-Item $file -Force; throw "SHA256 mismatch. Expected $($Release.Sha256), got $actual." }
        Write-Log 'SHA256 verified.'
    } else {
        Write-Log 'No SHA256 available to verify; relying on signature check only.' 'WARN'
    }

    $sig = Get-AuthenticodeSignature $file
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Dell') {
        Remove-Item $file -Force
        throw "Installer signature check failed (status: $($sig.Status))."
    }
    Write-Log 'Authenticode signature is valid and issued to Dell.'

    $installLog = Join-Path $WorkDir "install-$($Release.Version).log"
    Write-Log "Running installer silently (version $($Release.Version))..."
    $p = Start-Process -FilePath $file -ArgumentList '/s', "/l=`"$installLog`"" -Wait -PassThru
    Write-Log "Installer exit code: $($p.ExitCode)"

    # Dell installers: 0 = success, 2 = success/reboot required, 3010 = reboot required
    if ($p.ExitCode -notin 0, 2, 3010) { throw "Installer failed with exit code $($p.ExitCode). See $installLog" }

    Remove-Item $file -Force -ErrorAction SilentlyContinue

    $now = Get-HighestInstalledVersion @(Get-DcuInstallation)
    if (-not $now) { throw "Installer returned success but DCU is not registered. See $installLog" }
    if ($now.Version -lt $Release.Version) { throw "Installed version is $($now.Version), expected $($Release.Version)." }

    Write-Log "Dell Command | Update $($now.Version) installed successfully."
    if ($p.ExitCode -in 2, 3010) { Write-Log 'A reboot is required to finish the installation.' 'WARN' }
}

# ----------------------------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------------------------
try {
    if (-not $Action) { $Action = $env:Action }
    if (-not $Action) { throw "No action supplied. Pass 'Install', 'Update' or 'Uninstall' (or set the Datto variable 'Action')." }
    $Action = (Get-Culture).TextInfo.ToTitleCase($Action.Trim().ToLower())
    if ($Action -notin 'Install', 'Update', 'Uninstall') { throw "Invalid action '$Action'. Use Install, Update or Uninstall." }
    if (-not (Test-IsAdmin)) { throw 'This script must run elevated (Datto runs components as SYSTEM).' }

    Write-Log "=== Dell Command | Update component - Action: $Action on $env:COMPUTERNAME ==="

    $mfr = (Get-CimInstance Win32_ComputerSystem).Manufacturer
    if ($mfr -notmatch 'Dell' -and $Action -ne 'Uninstall') {
        Write-Log "Manufacturer is '$mfr', not Dell. Dell Command | Update only supports Dell hardware; nothing to do." 'WARN'
        exit 1
    }

    switch ($Action) {
        'Uninstall' {
            Uninstall-Dcu
        }

        'Install' {
            $release   = Get-LatestDcuRelease
            $installed = Get-HighestInstalledVersion @(Get-DcuInstallation)
            if ($installed -and ($installed.Variant -eq 'Classic') -and ($installed.Version -ge $release.Version)) {
                Write-Log "Version $($installed.Version) is already installed (latest is $($release.Version)). Nothing to do."
            } else {
                if ($installed) { Write-Log "Found $($installed.Variant) $($installed.RawVersion); installing $($release.Version)." }
                Install-Dcu -Release $release
            }
        }

        'Update' {
            $all = @(Get-DcuInstallation)
            if (-not $all) {
                Write-Log 'Dell Command | Update is not installed; nothing to update. Use the Install action to deploy it.'
                break
            }
            $installed = Get-HighestInstalledVersion $all
            if ($installed) { Write-Log "Detected: $($installed.Name) $($installed.RawVersion) [$($installed.Variant)]" }
            $release   = Get-LatestDcuRelease
            if (-not $installed) {
                Write-Log 'DCU is registered but its version could not be read; reinstalling latest.' 'WARN'
                Install-Dcu -Release $release
            }
            elseif ($installed.Version -lt $release.Version) {
                Write-Log "Installed $($installed.Version) < latest $($release.Version). Updating."
                Install-Dcu -Release $release
            }
            else {
                Write-Log "Installed $($installed.Version) is current (latest $($release.Version)). Nothing to do."
            }
        }
    }

    Write-Log '=== Completed successfully ==='
    exit 0
}
catch {
    Write-Log $_.Exception.Message 'ERROR'
    Write-Log "Script log: $LogFile" 'ERROR'
    exit 1
}