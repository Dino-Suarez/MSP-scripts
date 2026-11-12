<#
    Uninstall Dell SupportAssist (all variants) - Datto RMM component
    Handles: MSI products, EXE/Burn bundle uninstallers, AppX/Store packages,
             stale registry entries, and reports an exit code.
#>

$RemoveStaleEntries = $true     # delete uninstall keys that msiexec says (1605) aren't installed
$Pattern            = 'SupportAssist'
$LogDir             = "$env:SystemDrive\temp"
New-Item -Path $LogDir -ItemType Directory -Force | Out-Null

function Get-DSAEntries {
    $paths = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
             'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    foreach ($p in $paths) {
        if (-not (Test-Path $p)) { continue }
        Get-ChildItem $p -ErrorAction SilentlyContinue | ForEach-Object {
            $props = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
            if ($props.DisplayName -match $Pattern) {
                [pscustomobject]@{
                    KeyPath         = $_.PSPath
                    KeyName         = $_.PSChildName
                    Name            = $props.DisplayName
                    Version         = $props.DisplayVersion
                    UninstallString = $props.UninstallString
                    QuietString     = $props.QuietUninstallString
                    WindowsInstaller= $props.WindowsInstaller
                }
            }
        }
    }
}

function Invoke-Uninstaller {
    param([string]$File, [string]$Arguments, [int]$TimeoutSec = 900)
    Write-Host "  > $File $Arguments"
    try {
        $proc = Start-Process -FilePath $File -ArgumentList $Arguments -PassThru -WindowStyle Hidden -ErrorAction Stop
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            Write-Host "  ! Timed out after $TimeoutSec seconds, killing process."
            $proc | Stop-Process -Force -ErrorAction SilentlyContinue
            return -1
        }
        $proc.WaitForExit()
        return $proc.ExitCode
    } catch {
        Write-Host "  ! Failed to launch: $($_.Exception.Message)"
        return -2
    }
}

function Split-CommandLine {
    param([string]$Cmd)
    if ($Cmd -match '^\s*"([^"]+)"\s*(.*)$')            { return @($Matches[1], $Matches[2]) }
    if ($Cmd -match '^\s*(.+?\.exe)\s*(.*)$')           { return @($Matches[1], $Matches[2]) }
    return @($Cmd, '')
}

# ---------------------------------------------------------------- 1. Stop services/processes
Write-Host '=== Stopping SupportAssist services and processes ==='
Get-Service -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match $Pattern -or $_.DisplayName -match $Pattern } |
    ForEach-Object {
        Write-Host "Stopping service: $($_.DisplayName)"
        Stop-Service -InputObject $_ -Force -ErrorAction SilentlyContinue
    }
Get-Process -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match $Pattern } |
    ForEach-Object {
        Write-Host "Killing process: $($_.Name) ($($_.Id))"
        Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
    }

# ---------------------------------------------------------------- 2. AppX / Store versions
Write-Host "`n=== Removing AppX packages ==="
try {
    Get-AppxPackage -AllUsers -ErrorAction Stop | Where-Object { $_.Name -match $Pattern } | ForEach-Object {
        Write-Host "Removing AppX: $($_.PackageFullName)"
        Remove-AppxPackage -Package $_.PackageFullName -AllUsers -ErrorAction SilentlyContinue
    }
    Get-AppxProvisionedPackage -Online -ErrorAction Stop | Where-Object { $_.DisplayName -match $Pattern } | ForEach-Object {
        Write-Host "Removing provisioned AppX: $($_.DisplayName)"
        Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName -ErrorAction SilentlyContinue | Out-Null
    }
} catch {
    Write-Host "AppX query failed (non-fatal): $($_.Exception.Message)"
}

# ---------------------------------------------------------------- 3. Registry-based uninstalls
Write-Host "`n=== Uninstalling registered SupportAssist products ==="
$stale = @()

# Two passes: some components can't be removed until their parent bundle is gone.
foreach ($pass in 1..2) {
    $entries = @(Get-DSAEntries | Where-Object { $stale -notcontains $_.KeyPath })
    if ($entries.Count -eq 0) { break }
    Write-Host "--- Pass $pass : $($entries.Count) entr$(if($entries.Count -eq 1){'y'}else{'ies'}) ---"

    foreach ($e in $entries) {
        Write-Host "`n[$($e.Name)] version $($e.Version) key $($e.KeyName)"
        $isMsi = ($e.WindowsInstaller -eq 1) -or ($e.UninstallString -match 'msiexec')

        if ($isMsi) {
            $guid = $null
            if     ($e.KeyName -match '^\{[0-9A-Fa-f\-]{36}\}$')              { $guid = $e.KeyName }
            elseif ($e.UninstallString -match '(\{[0-9A-Fa-f\-]{36}\})')      { $guid = $Matches[1] }
            if (-not $guid) { Write-Host '  ! Could not determine product code, skipping.'; continue }

            $log = Join-Path $LogDir ("msi_{0}_{1}.log" -f ($guid -replace '[{}]',''), (Get-Date -Format 'yyyyMMdd_HHmmss'))
            $code = 0
            foreach ($try in 1..3) {
                $code = Invoke-Uninstaller -File "$env:SystemRoot\System32\msiexec.exe" `
                            -Arguments "/x $guid /qn /norestart /L*v `"$log`""
                if ($code -ne 1618) { break }     # 1618 = another install in progress
                Write-Host '  Another installation in progress, waiting 30s...'
                Start-Sleep -Seconds 30
            }
        }
        else {
            $cmd = if ($e.QuietString) { $e.QuietString } else { $e.UninstallString }
            if (-not $cmd) { Write-Host '  ! No uninstall string, skipping.'; continue }
            $file, $uargs = Split-CommandLine $cmd
            if (-not $e.QuietString) {
                # Typical for Burn bundles; add silent switches if none already present
                if ($uargs -notmatch '/(quiet|silent|s\b|qn)') { $uargs = "$uargs /quiet /norestart" }
                if ($uargs -notmatch '/uninstall|/remove|/x\b')   { $uargs = "/uninstall $uargs" }
            }
            $code = Invoke-Uninstaller -File $file -Arguments $uargs.Trim()
        }

        switch ($code) {
            { $_ -in 0, 3010, 1641 } { Write-Host "  OK (exit code $code)" }
            1605 {
                Write-Host '  Exit 1605: product not actually installed (stale registry entry).'
                $stale += $e.KeyPath
                if ($RemoveStaleEntries) {
                    Write-Host '  Removing stale uninstall key.'
                    Remove-Item -Path $e.KeyPath -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            default { Write-Host "  FAILED (exit code $code)" }
        }
    }
}

# ---------------------------------------------------------------- 4. Verify
Write-Host "`n=== Verification ==="
$remaining = @(Get-DSAEntries | Where-Object { $stale -notcontains $_.KeyPath })
$appx      = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $Pattern })

if ($remaining.Count -eq 0 -and $appx.Count -eq 0) {
    Write-Host 'SupportAssist is no longer installed.'
    Write-Host "Logs: $LogDir"
    exit 0
} else {
    $remaining | ForEach-Object { Write-Host "STILL PRESENT: $($_.Name) $($_.Version)" }
    $appx      | ForEach-Object { Write-Host "STILL PRESENT (AppX): $($_.PackageFullName)" }
    Write-Host "Logs: $LogDir"
    exit 1
}