<#
.SYNOPSIS
    Uninstalls Dell Peripheral Manager (DPM), both per-machine and per-user installs.

.NOTES
    - Per-user installs are found by scanning HKEY_USERS for logged-in users and temporarily
      loading NTUSER.DAT for every other profile on the machine.
    - Exit codes: 0 = removed or not present, 1 = one or more removals failed.
    - 3010 / 1641 from an uninstaller are treated as success (reboot pending).
    - Verbose diagnostics are written to stdout so failures can be understood from the Datto job output.
#>

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$DisplayNamePattern = '^Dell Peripheral Manager'   # anchored, so DDPM is excluded
$UninstallTimeoutMs = 10 * 60 * 1000               # 10 minutes per uninstaller
$VerifyTimeoutSec   = 90                           # how long to wait for the registration to disappear
$UninstallSubKey    = 'Microsoft\Windows\CurrentVersion\Uninstall'
$script:LoadedHives = @()                          # hives this script loaded (to unload later)
$script:LastExitCode = $null
$script:Notes       = New-Object System.Collections.Generic.List[string]

$OutputFolder = "$env:SystemDrive\temp"

# ----------------------------------------------------------------------------
# Registry hive handling
# ----------------------------------------------------------------------------
function Get-RegistryRoots {
    $roots = @()
    $roots += [pscustomobject]@{ Scope = 'Machine'; User = $null; ProfilePath = $null
                                 Software = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE' }

    $profileList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
    $profiles = Get-ChildItem $profileList -ErrorAction SilentlyContinue |
                Where-Object { $_.PSChildName -match '^S-1-5-21-\d+-\d+-\d+-\d+$' }

    foreach ($p in $profiles) {
        $sid         = $p.PSChildName
        $profilePath = [Environment]::ExpandEnvironmentVariables(
                           (Get-ItemProperty $p.PSPath).ProfileImagePath)
        $userLabel   = Split-Path $profilePath -Leaf

        if (Test-Path "Registry::HKEY_USERS\$sid") {
            $hiveRoot = "Registry::HKEY_USERS\$sid"
        }
        else {
            $ntuser = Join-Path $profilePath 'NTUSER.DAT'
            if (-not (Test-Path -LiteralPath $ntuser)) { continue }

            $tempName = "DPM_$sid"
            $null = & reg.exe load "HKU\$tempName" $ntuser 2>&1
            if ($LASTEXITCODE -ne 0) {
                Write-Host "Could not load hive for $userLabel ($sid); skipping."
                continue
            }
            $script:LoadedHives += $tempName
            $hiveRoot = "Registry::HKEY_USERS\$tempName"
        }

        $roots += [pscustomobject]@{ Scope = 'User'; User = $userLabel; ProfilePath = $profilePath
                                     Software = "$hiveRoot\SOFTWARE" }
    }
    return $roots
}

function Dismount-LoadedHives {
    if ($script:LoadedHives.Count -eq 0) { return }
    [gc]::Collect(); [gc]::WaitForPendingFinalizers()
    foreach ($h in $script:LoadedHives) {
        for ($i = 1; $i -le 5; $i++) {
            $null = & reg.exe unload "HKU\$h" 2>&1
            if ($LASTEXITCODE -eq 0) { break }
            Start-Sleep -Seconds 1
            [gc]::Collect(); [gc]::WaitForPendingFinalizers()
        }
        if ($LASTEXITCODE -ne 0) { Write-Host "Warning: could not unload temporary hive HKU\$h" }
    }
    $script:LoadedHives = @()
}

function Get-DpmEntries {
    param($Roots)
    foreach ($r in $Roots) {
        $paths = @("$($r.Software)\$UninstallSubKey\*",
                   "$($r.Software)\WOW6432Node\$UninstallSubKey\*")
        foreach ($path in $paths) {
            Get-ItemProperty -Path $path -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -match $DisplayNamePattern } |
                ForEach-Object {
                    [pscustomobject]@{
                        Name                 = $_.DisplayName
                        Version              = $_.DisplayVersion
                        KeyName              = $_.PSChildName
                        KeyPath              = $_.PSPath
                        UninstallString      = $_.UninstallString
                        QuietUninstallString = $_.QuietUninstallString
                        InstallLocation      = $_.InstallLocation
                        Scope                = $r.Scope
                        User                 = $r.User
                        ProfilePath          = $r.ProfilePath
                    }
                }
        }
    }
}

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
function Get-EntryLabel {
    param($Entry)
    $who = if ($Entry.User) { "User: $($Entry.User)" } else { 'Machine' }
    return "$($Entry.Name) $($Entry.Version) [$who]"
}

function Expand-EntryPath {
    # Expands %LOCALAPPDATA% etc. in the context of the owning user (we run as SYSTEM)
    param([string]$Text, $Entry)
    if (-not $Text) { return $Text }
    if ($Entry.ProfilePath) {
        $Text = $Text -replace '(?i)%USERPROFILE%',  ($Entry.ProfilePath.Replace('$','$$'))
        $Text = $Text -replace '(?i)%LOCALAPPDATA%', ((Join-Path $Entry.ProfilePath 'AppData\Local').Replace('$','$$'))
        $Text = $Text -replace '(?i)%APPDATA%',      ((Join-Path $Entry.ProfilePath 'AppData\Roaming').Replace('$','$$'))
    }
    return [Environment]::ExpandEnvironmentVariables($Text)
}

function Split-CommandLine {
    param([string]$Command)
    $Command = $Command.Trim()
    if ($Command -match '^"([^"]+)"\s*(.*)$')  { return @{ Exe = $Matches[1]; Args = $Matches[2] } }
    if ($Command -match '^(.+?\.exe)\s*(.*)$') { return @{ Exe = $Matches[1]; Args = $Matches[2] } }
    return @{ Exe = $Command; Args = '' }
}

function Get-ExitCodeHint {
    param([int]$Code)
    switch ($Code) {
        0    { 'success' }
        1605 { 'product not installed (stale registration?)' }
        1618 { 'another installation is already in progress' }
        1603 { 'fatal MSI error' }
        1641 { 'success, reboot initiated' }
        3010 { 'success, reboot required' }
        default { 'unrecognized exit code' }
    }
}

function Wait-UninstallHelpers {
    # Self-extracting uninstallers (e.g. NSIS) relaunch themselves from %TEMP% and exit immediately.
    # Wait for those helper processes so we don't check the registry too early.
    param([int]$TimeoutSec = 300)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    do {
        $helpers = @(Get-Process -ErrorAction SilentlyContinue |
                     Where-Object { $_.Name -eq 'Au_' -or $_.Path -like '*\~nsu*' })
        if ($helpers.Count -eq 0) { return }
        Write-Host "  Waiting for uninstall helper process(es): $($helpers.Name -join ', ')"
        Start-Sleep -Seconds 3
    } while ((Get-Date) -lt $deadline)
    Write-Host "  Helper process(es) still running after $TimeoutSec s; continuing."
}

function Invoke-Uninstaller {
    param([string]$Exe, [string]$Arguments, [string]$Label)

    Write-Host "Running: $Label"
    Write-Host "  Command: `"$Exe`" $Arguments"
    $script:LastExitCode = $null
    try {
        $psi = @{ FilePath = $Exe; PassThru = $true; WindowStyle = 'Hidden' }
        if ($Arguments) { $psi.ArgumentList = $Arguments }
        $proc = Start-Process @psi
        if (-not $proc.WaitForExit($UninstallTimeoutMs)) {
            Write-Host "  Timed out after $($UninstallTimeoutMs/60000) min; killing uninstaller process."
            $proc | Stop-Process -Force -ErrorAction SilentlyContinue
            $script:Notes.Add("$Label : uninstaller timed out")
            return $false
        }
        $code = $proc.ExitCode
        $script:LastExitCode = $code
        Write-Host "  Exit code: $code ($(Get-ExitCodeHint $code))"
        Wait-UninstallHelpers
        if ($code -notin 0, 3010, 1641) { $script:Notes.Add("$Label : exit code $code ($(Get-ExitCodeHint $code))") }
        return ($code -in 0, 3010, 1641)
    }
    catch {
        Write-Host "  Error launching uninstaller: $($_.Exception.Message)"
        $script:Notes.Add("$Label : failed to launch - $($_.Exception.Message)")
        return $false
    }
}

function Stop-DpmServices {
    # Services can auto-restart killed processes (recovery options), so stop and disable them first
    Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
        Where-Object { $_.PathName -like '*\Dell Peripheral Manager\*' } |
        ForEach-Object {
            Write-Host "Stopping and disabling service: $($_.Name) (state: $($_.State))"
            & sc.exe config $_.Name start= disabled | Out-Null
            Stop-Service -Name $_.Name -Force -ErrorAction SilentlyContinue
        }
}

function Remove-LeftoverDpmServices {
    Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
        Where-Object { $_.PathName -like '*\Dell Peripheral Manager\*' } |
        ForEach-Object {
            Write-Host "Removing leftover service registration: $($_.Name)"
            & sc.exe delete $_.Name | Out-Null
        }
}

function Test-EntryGone {
    param($Entry)
    return (-not (Test-Path -LiteralPath $Entry.KeyPath))
}

function Uninstall-DpmEntry {
    param($Entry)

    $label  = Get-EntryLabel $Entry
    $uninst = Expand-EntryPath $Entry.UninstallString $Entry
    $quiet  = Expand-EntryPath $Entry.QuietUninstallString $Entry

    Write-Host ""
    Write-Host "=== $label ==="
    Write-Host "  Registry key:          $($Entry.KeyPath -replace '^.*::','')"
    Write-Host "  UninstallString:       $uninst"
    Write-Host "  QuietUninstallString:  $quiet"
    Write-Host "  InstallLocation:       $($Entry.InstallLocation)"

    $ok = $false

    # --- Primary method ---
    if ($uninst -match '(?i)msiexec') {
        $guid = if ($Entry.KeyName -match '^\{[0-9A-Fa-f-]{36}\}$') { $Entry.KeyName }
                elseif ($uninst -match '(\{[0-9A-Fa-f-]{36}\})')    { $Matches[1] }
        if ($guid) {
            $msiLog = Join-Path $OutputFolder "DPM_uninstall_$($guid.Trim('{}')).log"
            $ok = Invoke-Uninstaller -Exe "$env:SystemRoot\System32\msiexec.exe" `
                    -Arguments "/x $guid /qn /norestart /l*v `"$msiLog`"" -Label $label
            if (-not $ok -and (Test-Path $msiLog)) {
                Write-Host "  --- MSI log excerpt (errors) ---"
                Select-String -Path $msiLog -Pattern 'Return value 3|Error \d+\.|CustomAction .* returned actual error' -ErrorAction SilentlyContinue |
                    Select-Object -Last 10 | ForEach-Object { Write-Host "  $($_.Line.Trim())" }
                Write-Host "  Full log: $msiLog"
            }
        }
    }
    elseif ($quiet) {
        $cmd = Split-CommandLine $quiet
        if (Test-Path -LiteralPath $cmd.Exe) {
            $ok = Invoke-Uninstaller -Exe $cmd.Exe -Arguments $cmd.Args -Label $label
        } else {
            Write-Host "  Quiet uninstaller not found on disk: $($cmd.Exe)"
            $script:Notes.Add("$label : uninstaller missing: $($cmd.Exe)")
        }
    }
    elseif ($uninst) {
        $cmd   = Split-CommandLine $uninst
        $uArgs = $cmd.Args
        if ($uArgs -notmatch '(?i)(^|\s)(/S|/silent|/quiet|/qn)(\s|$)') { $uArgs = "$uArgs /S".Trim() }
        if (Test-Path -LiteralPath $cmd.Exe) {
            $ok = Invoke-Uninstaller -Exe $cmd.Exe -Arguments $uArgs -Label $label
        } else {
            Write-Host "  Uninstaller not found on disk: $($cmd.Exe)"
            $script:Notes.Add("$label : uninstaller missing: $($cmd.Exe)")
        }
    }
    else {
        Write-Host "  No uninstall string found."
        $script:Notes.Add("$label : no uninstall string in registry")
    }

    # Give the registration time to disappear (some uninstallers finish asynchronously)
    if ($ok) {
        $deadline = (Get-Date).AddSeconds(30)
        while (-not (Test-EntryGone $Entry) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 3 }
        if (-not (Test-EntryGone $Entry)) {
            Write-Host "  Uninstaller reported success but the registration is still present."
            $ok = $false
        }
    }
    if ($ok) { return $true }

    # --- Fallback 1: Uninstall.exe /S from likely install folders ---
    $candidates = @()
    if ($Entry.InstallLocation) { $candidates += Join-Path (Expand-EntryPath $Entry.InstallLocation $Entry) 'Uninstall.exe' }
    if ($Entry.Scope -eq 'User') {
        $candidates += Join-Path $Entry.ProfilePath 'AppData\Local\Programs\Dell\Dell Peripheral Manager\Uninstall.exe'
        $candidates += Join-Path $Entry.ProfilePath 'AppData\Local\Dell\Dell Peripheral Manager\Uninstall.exe'
    } else {
        $candidates += "$env:ProgramFiles\Dell\Dell Peripheral Manager\Uninstall.exe"
        $candidates += "${env:ProgramFiles(x86)}\Dell\Dell Peripheral Manager\Uninstall.exe"
    }
    $candidates = @($candidates | Select-Object -Unique | Where-Object { Test-Path -LiteralPath $_ })

    foreach ($c in $candidates) {
        Write-Host "Trying fallback uninstaller: $c"
        $null = Invoke-Uninstaller -Exe $c -Arguments '/S' -Label "$label (fallback)"
        $deadline = (Get-Date).AddSeconds(30)
        while (-not (Test-EntryGone $Entry) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 3 }
        if (Test-EntryGone $Entry) { return $true }
    }

    # --- Fallback 2: synchronous NSIS-style run (_?= keeps the uninstaller in place and waits) ---
    foreach ($c in $candidates) {
        $dir = Split-Path $c -Parent
        Write-Host "Trying in-place (synchronous) uninstall: $c"
        $res = Invoke-Uninstaller -Exe $c -Arguments "/S _?=$dir" -Label "$label (in-place)"
        if ($res) {
            # In-place mode leaves the uninstaller and folder behind; clean up
            Remove-Item -LiteralPath $c -Force -ErrorAction SilentlyContinue
            if ($dir -match 'Dell Peripheral Manager') {
                Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
            }
            if (Test-EntryGone $Entry) { return $true }
        }
    }

    # --- Fallback 3: orphaned registration (no uninstaller left on disk) ---
    if (-not (Test-EntryGone $Entry) -and $candidates.Count -eq 0 -and $uninst -notmatch '(?i)msiexec') {
        $exeToCheck     = if ($uninst) { (Split-CommandLine $uninst).Exe } else { $null }
        $installDirGone = (-not $Entry.InstallLocation) -or
                          (-not (Test-Path -LiteralPath (Expand-EntryPath $Entry.InstallLocation $Entry)))
        if ((-not $exeToCheck -or -not (Test-Path -LiteralPath $exeToCheck)) -and $installDirGone) {
            Write-Host "Application files are gone; removing orphaned uninstall registration."
            Remove-Item -LiteralPath $Entry.KeyPath -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    return (Test-EntryGone $Entry)
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
$exitCode = 1
try {
    # Stop services first (so they can't respawn processes), then kill remaining processes
    Stop-DpmServices
    $procNames = 'DellPeripheralManager', 'DPM', 'DPMService', 'DPMCrashHandler', 'DellPeripheralMgr', 'DellPeripheralManagerService'
    Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $procNames -contains $_.Name -or $_.Path -like '*\Dell Peripheral Manager\*' } |
        ForEach-Object {
            Write-Host "Stopping process: $($_.Name) (PID $($_.Id))"
            Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
        }

    $roots   = Get-RegistryRoots
    $entries = @(Get-DpmEntries -Roots $roots)

    if ($entries.Count -eq 0) {
        Write-Host "Dell Peripheral Manager is not installed (machine or any user profile). Nothing to do."
        $exitCode = 0
        return
    }

    Write-Host "Found $($entries.Count) Dell Peripheral Manager instance(s):"
    $entries | ForEach-Object { Write-Host "  - $(Get-EntryLabel $_)" }

    foreach ($entry in $entries) { $null = Uninstall-DpmEntry -Entry $entry }

    # Verify (hives are still loaded, so per-user keys are visible). Poll rather than a fixed wait.
    Write-Host ""
    $deadline  = (Get-Date).AddSeconds($VerifyTimeoutSec)
    do {
        $remaining = @(Get-DpmEntries -Roots $roots)
        if ($remaining.Count -eq 0) { break }
        Start-Sleep -Seconds 5
    } while ((Get-Date) -lt $deadline)

    if ($remaining.Count -eq 0) { Remove-LeftoverDpmServices }

    if ($remaining.Count -gt 0) {
        Write-Host "FAILED: Dell Peripheral Manager still present after uninstall attempt:"
        $remaining | ForEach-Object { Write-Host "  - $(Get-EntryLabel $_)" }
        if ($script:Notes.Count -gt 0) {
            Write-Host "Failure details:"
            $script:Notes | ForEach-Object { Write-Host "  * $_" }
        } else {
            Write-Host "Uninstallers reported success but the registration remains. Review the command output above."
        }
        $exitCode = 1
    }
    else {
        Write-Host "Dell Peripheral Manager successfully removed."
        $exitCode = 0
    }
}
finally {
    Dismount-LoadedHives
}

exit $exitCode