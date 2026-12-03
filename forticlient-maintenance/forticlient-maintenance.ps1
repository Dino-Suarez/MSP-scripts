#This script requires two input variables in Datto RMM:
#  Action           (Selection: Update / Install)
#                   Update  = update an existing FortiClient VPN installation. Default if left blank.
#                   Install = fresh install of FortiClient VPN on an endpoint that doesn't have it yet.
#  RebootOnSuccess  (Selection: Yes / No / Force)
#                   Yes = normal reboot, No = don't reboot, Force = forced reboot (e.g., user sessions open)

#Registry locations to check for existing VPN/other software installations
$RegistryInstallLocations = @(
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\',
    'HKLM:\Software\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall\'
)

#DisplayName of the VPN client in the registry when it's installed (regex)
$InstalledDisplayName = 'FortiClient'

#Description of the VPN network adapter (regex) - used to detect an active VPN connection
$VPNAdapterPattern = 'Fortinet SSL VPN'

#FCConfig.exe expected location on disk - used for backup/restore of VPN settings
$FCCPath = "$ENV:SystemDrive\Program Files\Fortinet\FortiClient\FCConfig.exe"

#The custom temp folder and file name(s) we'll be working with
$SavePath = "$ENV:SystemDrive\temp"
$OnlineInstallerName = 'FortiClientVPNInstaller.exe'
$SettingsBackupFilename = 'FCTSettingsEnc.xml'
$OnlineInstallerPath = "$SavePath\$OnlineInstallerName"
$SettingsBackupPath = "$SavePath\$SettingsBackupFilename"
$OnlineInstallerProcessName = [System.IO.Path]::GetFileNameWithoutExtension($OnlineInstallerName)

#The URL to download the online installer. This was found at fortinet.com by going to
#the FortiClient download page and using the 'inspect element' and 'developer tools'
#browser features during a manual download
$OnlineInstallerURL = "https://filestore.fortinet.com/forticlient/downloads/$OnlineInstallerName"

#The folder the online installer drops its files into. %TEMP% resolves to C:\Windows\Temp when running
#as SYSTEM and to %localappdata%\Temp when running as a logged-on user, so no manual switching is needed.
$InstallerDir = $ENV:TEMP
$OfflineInstallerName = 'FortiClientVPN.exe'
$OfflineInstallerPath = "$InstallerDir\$OfflineInstallerName"

#Max time to wait for the online installer to finish downloading the offline installer
$DownloadTimeoutSeconds = 1200

#A downloaded file smaller than this is assumed to still be in the middle of being created
$MinInstallerBytes = 1MB

#How many fields of the version number to compare: 4 = 7.4.3.6002, 3 = 7.4.3
$VersionPartsToCompare = 4

#Installer exit codes treated as success (0 = OK, 1641/3010 = OK but a reboot is required)
$InstallSuccessCodes = @(0, 1641, 3010)

#Keep Invoke-WebRequest fast on Windows PowerShell 5.1 and make sure TLS 1.2 is available for the download
$ProgressPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

#Set to $true once we start touching the online installer's temp folder, so cleanup knows it's ours to clean
$StartedOnlineInstaller = $false


#-------------------------------------------------- Functions --------------------------------------------------

function Remove-WorkingFiles {
    #Remove the downloaded online installer and the (encrypted) settings backup. Installer logs are left in
    #place for troubleshooting - they get cleared at the start of the next run.
    Remove-Item -Path $OnlineInstallerPath, $SettingsBackupPath -Force -ErrorAction SilentlyContinue
    if ($StartedOnlineInstaller) {
        Remove-Item -Path $OfflineInstallerPath -Force -ErrorAction SilentlyContinue
    }
}

function Exit-Script {
    param([int]$Code = 0)
    Remove-WorkingFiles
    exit $Code
}

function Get-InstalledFortiClient {
    #Returns an object with Name and Version for the installed FortiClient (highest version if more than one
    #registry entry matches), or $null if it isn't installed. Version is $null if it couldn't be parsed.
    try {
        $Locations = $RegistryInstallLocations | Where-Object { Test-Path $_ }
        $Entries = @(
            Get-ChildItem -Path $Locations -ErrorAction Stop |
                Get-ItemProperty -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -match $InstalledDisplayName }
        )
    } catch {
        Write-Host 'There was a problem checking the registry for existing VPN installations.'
        Write-Host $_
        Exit-Script 1
    }

    if ($Entries.Count -eq 0) { return $null }

    $Results = foreach ($Entry in $Entries) {
        $Parsed = $null
        [void][version]::TryParse([string]$Entry.DisplayVersion, [ref]$Parsed)
        [pscustomobject]@{ Name = $Entry.DisplayName; Version = $Parsed }
    }
    return ($Results | Sort-Object -Property Version -Descending | Select-Object -First 1)
}

function ConvertTo-ComparableVersion {
    #Pads missing fields with 0 (7.4.3 -> 7.4.3.0) and zeroes any fields beyond $VersionPartsToCompare
    param([Parameter(Mandatory)][version]$Version)
    $Parts = @($Version.Major, $Version.Minor, $Version.Build, $Version.Revision) | ForEach-Object { [Math]::Max(0, $_) }
    for ($i = $VersionPartsToCompare; $i -lt 4; $i++) { $Parts[$i] = 0 }
    return [version]($Parts -join '.')
}

function Stop-FortiInstallerProcesses {
    #Stops the online installer, the offline installer it downloads, and every child process either one started.
    #Anything running out of Program Files (i.e., the installed FortiClient) is never touched.
    $ImageNames = @($OnlineInstallerName, $OfflineInstallerName)
    $AllProcesses = @(Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue)
    $KillIds = New-Object 'System.Collections.Generic.HashSet[int]'

    foreach ($Proc in $AllProcesses) {
        if (($Proc.Name -in $ImageNames) -and ($Proc.ExecutablePath -notlike "$ENV:ProgramFiles*")) {
            [void]$KillIds.Add([int]$Proc.ProcessId)
        }
    }

    #Add all descendants of those processes, repeating until no new ones are found
    do {
        $Added = $false
        foreach ($Proc in $AllProcesses) {
            if ($KillIds.Contains([int]$Proc.ParentProcessId) -and $KillIds.Add([int]$Proc.ProcessId)) { $Added = $true }
        }
    } while ($Added)

    [void]$KillIds.Remove($PID)
    foreach ($Id in $KillIds) {
        Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue
    }
}


#-------------------------------------------------- Main --------------------------------------------------

#Work out whether we're updating an existing installation or installing fresh
$Action = "$ENV:Action".Trim()
if ([string]::IsNullOrEmpty($Action)) {
    Write-Host "No 'Action' variable was provided - defaulting to Update."
    $Action = 'Update'
}
switch -Wildcard ($Action) {
    'Update*'  { $Mode = 'Update' }
    'Install*' { $Mode = 'Install' }
    default {
        Write-Host "Unrecognized Action '$Action' - expected 'Update' or 'Install'."
        Exit-Script 1
    }
}
Write-Host "Mode: $Mode"

#Check the registry for an existing installation of the VPN client
$Installed = Get-InstalledFortiClient
if ($Installed) {
    if ($Installed.Version) {
        Write-Host "$($Installed.Name) $($Installed.Version) is installed."
    } else {
        Write-Host "$($Installed.Name) is installed, but its version could not be read."
    }
} else {
    Write-Host "$InstalledDisplayName is not currently installed."
}

#Make sure the current state of the endpoint matches what this job was asked to do
if ($Mode -eq 'Update') {
    if (-not $Installed) {
        Write-Host "Nothing to update. Run this job with Action = Install to install $InstalledDisplayName."
        Exit-Script 1
    }
    if (-not $Installed.Version) {
        Write-Host 'Cannot determine the installed version, so cannot tell whether an update is needed.'
        Exit-Script 1
    }
    $InstalledVersion = ConvertTo-ComparableVersion $Installed.Version
} elseif ($Installed) {
    Write-Host "Nothing to install - $InstalledDisplayName is already present. Run this job with Action = Update to update it."
    Exit-Script 0
}

#Update-only checks: no active VPN connection, and FCConfig.exe available for the config export/import
if ($Mode -eq 'Update') {
    $ActiveVPNConnections = Get-NetIPConfiguration -ErrorAction SilentlyContinue |
        Where-Object { ($_.InterfaceDescription -match $VPNAdapterPattern) -and ($_.NetAdapter.Status -eq 'Up') }
    if ($ActiveVPNConnections) {
        Write-Host 'Active VPN connection detected - opting not to proceed with update.'
        Exit-Script 1
    } else {
        Write-Host 'No active VPN connections detected, OK to proceed.'
    }

    if (-not (Test-Path -Path $FCCPath)) {
        Write-Host 'Failed to find FCConfig.exe - this is needed to preserve the VPN configuration.'
        Exit-Script 1
    }
}

#Create the temp folder if it doesn't already exist
try {
    if (-not (Test-Path -Path $SavePath)) { New-Item -ItemType Directory -Path $SavePath -ErrorAction Stop | Out-Null }
} catch {
    Write-Host "Failed to create $SavePath."
    Write-Host $_
    Exit-Script 1
}

#Grab the VPN online installer from the web
try {
    Invoke-WebRequest -Uri $OnlineInstallerURL -OutFile $OnlineInstallerPath -UseBasicParsing -ErrorAction Stop
} catch {
    Write-Host 'Failed to download online VPN installer from fortinet.com. It is needed to determine the latest available VPN version.'
    Write-Host $_
    Exit-Script 1
}

#Stop anything left over from a previous attempt, then clear out stale FortiClient files (old logs and,
#importantly, an old FortiClientVPN.exe that would otherwise be mistaken for the one we're about to download)
Stop-FortiInstallerProcesses
$StartedOnlineInstaller = $true
Remove-Item -Path "$InstallerDir\FortiClient*.*" -Force -ErrorAction SilentlyContinue
if (Test-Path -LiteralPath $OfflineInstallerPath) {
    Write-Host "Failed to remove the old $OfflineInstallerPath left over from a previous run."
    Exit-Script 1
}

#Run the online installer ONCE. It downloads the offline installer (FortiClientVPN.exe) into its temp folder and
#then immediately runs it, which would update FortiClient and force a reboot, ignoring any switches. So we
#watch for that file, grab it the moment the download completes, and kill the online installer before it can
#launch it. That file is then used both to read the latest available version and to deploy the update.
try {
    $OnlineInstallerProcess = Start-Process -FilePath $OnlineInstallerPath -WindowStyle Hidden -PassThru -ErrorAction Stop
} catch {
    Write-Host 'Failed to run the VPN online installer.'
    Write-Host $_
    Exit-Script 1
}

$OfflineInstallerLock = $null
$WaitTimer = [Diagnostics.Stopwatch]::StartNew()
while ($null -eq $OfflineInstallerLock) {
    if ($WaitTimer.Elapsed.TotalSeconds -ge $DownloadTimeoutSeconds) {
        Write-Host 'Failed to download the VPN installer - timeout reached.'
        Stop-Process -Id $OnlineInstallerProcess.Id -Force -ErrorAction SilentlyContinue
        Stop-FortiInstallerProcesses
        Exit-Script 1
    }

    if (Test-Path -LiteralPath $OfflineInstallerPath) {
        try {
            #Opening with FileShare.None only succeeds once the online installer has finished writing the file.
            #Holding it open also stops the online installer from being able to launch it.
            $Stream = [System.IO.File]::Open($OfflineInstallerPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
            if ($Stream.Length -ge $MinInstallerBytes) {
                $OfflineInstallerLock = $Stream
            } else {
                $Stream.Dispose()
            }
        } catch {
            #Still being written - try again on the next pass
        }
    }

    if ($null -eq $OfflineInstallerLock) {
        if ($OnlineInstallerProcess.HasExited -and -not (Get-Process -Name $OnlineInstallerProcessName -ErrorAction SilentlyContinue)) {
            Write-Host 'The online installer exited before the VPN installer was downloaded.'
            Stop-FortiInstallerProcesses
            Exit-Script 1
        }
        Start-Sleep -Milliseconds 100
    }
}
$WaitTimer.Stop()

if ($OnlineInstallerProcess.HasExited) {
    Write-Host 'WARNING: the online installer had already exited when the VPN installer was captured - it may have launched it. Check this endpoint.'
}

#We have the offline installer and a lock on it. Kill the online installer right away, then sweep for anything
#it (or the offline installer) managed to start, twice to catch stragglers.
Stop-Process -Id $OnlineInstallerProcess.Id -Force -ErrorAction SilentlyContinue
Stop-FortiInstallerProcesses
$OfflineInstallerLock.Dispose()
Start-Sleep -Seconds 2
Stop-FortiInstallerProcesses
Write-Host 'Online installer terminated.'

#Read the latest available version from the downloaded installer's file properties (e.g., 7.4.3.6002)
try {
    $VersionInfo = (Get-Item -LiteralPath $OfflineInstallerPath -ErrorAction Stop).VersionInfo
    $LatestVersionRaw = [System.Version]::new($VersionInfo.FileMajorPart, $VersionInfo.FileMinorPart, $VersionInfo.FileBuildPart, $VersionInfo.FilePrivatePart)
} catch {
    Write-Host "Unable to read the file version of $OfflineInstallerPath."
    Write-Host $_
    Exit-Script 1
}
if ($LatestVersionRaw.Major -eq 0) {
    Write-Host "$OfflineInstallerPath has no usable version information, cannot determine the latest available VPN client version."
    Exit-Script 1
}
$LatestVersion = ConvertTo-ComparableVersion $LatestVersionRaw
Write-Host "Latest version available for download: $LatestVersion."

#Compare versions and quit if no update is needed
if ($Mode -eq 'Update') {
    if ($LatestVersion -le $InstalledVersion) {
        Write-Host "Installed version $InstalledVersion is current - no update needed."
        Exit-Script 0 #Not an error, as the app is already up to date
    }
    Write-Host "Newer client version available for download: $LatestVersion (installed: $InstalledVersion)."
}

#Update only: back up the existing VPN config
if ($Mode -eq 'Update') {
    #Generate a random password to encrypt the exported settings file
    $RandomBytes = New-Object byte[] 32
    $Rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $Rng.GetBytes($RandomBytes)
    $Rng.Dispose()
    $ExportPassword = [System.Convert]::ToBase64String($RandomBytes)

    try {
        $ExportProcess = Start-Process -FilePath $FCCPath -WindowStyle Hidden -ArgumentList "-m all -f $SettingsBackupPath -o export -q -i 1 -p $ExportPassword" -Wait -PassThru -ErrorAction Stop
    } catch {
        Write-Host 'There was a problem backing up the existing VPN client settings.'
        Write-Host $_
        Exit-Script 1
    }
    if (-not (Test-Path -LiteralPath $SettingsBackupPath)) {
        Write-Host "FCConfig.exe finished (exit code $($ExportProcess.ExitCode)) but no settings backup was created - not proceeding with the update."
        Exit-Script 1
    }
    Write-Host "Settings backed up to $SettingsBackupPath."
}

#Run the offline installer from the online installer's temp folder
Write-Host "Starting VPN client $($Mode.ToLower())..."
try {
    $InstallProcess = Start-Process -FilePath $OfflineInstallerPath -WindowStyle Hidden -ArgumentList '/quiet /norestart' -Wait -PassThru -ErrorAction Stop
} catch {
    Write-Host 'There was a problem running the VPN offline installer.'
    Write-Host $_
    Exit-Script 1
}
if ($InstallProcess.ExitCode -notin $InstallSuccessCodes) {
    Write-Host "The VPN offline installer failed with exit code $($InstallProcess.ExitCode)."
    Exit-Script 1
}

#Confirm FortiClient is actually present now
$InstalledNow = Get-InstalledFortiClient
if (-not $InstalledNow) {
    Write-Host "The installer reported success (exit code $($InstallProcess.ExitCode)) but $InstalledDisplayName was not found in the registry."
    Exit-Script 1
}
Write-Host "VPN client $($Mode.ToLower()) successful - $($InstalledNow.Name) $($InstalledNow.Version) is installed. A reboot will be needed."

#Update only: re-import the previously saved VPN config
if ($Mode -eq 'Update') {
    try {
        $ImportProcess = Start-Process -FilePath $FCCPath -WindowStyle Hidden -ArgumentList "-m all -f $SettingsBackupPath -o import -q -i 1 -p $ExportPassword" -Wait -PassThru -ErrorAction Stop
    } catch {
        Write-Host 'There was a problem restoring the VPN configuration.'
        Write-Host $_
        Exit-Script 1
    }
    if ($ImportProcess.ExitCode -ne 0) {
        Write-Host "FCConfig.exe reported exit code $($ImportProcess.ExitCode) while restoring the VPN configuration."
        Exit-Script 1
    }
    Write-Host 'Original VPN settings successfully restored.'
}

#Clean up before a possible reboot ends the script
Remove-WorkingFiles

#Reboot if requested and suspend BitLocker for one reboot if needed
if ($ENV:RebootOnSuccess -ne 'No') {
    Write-Host 'Job configured for reboot - rebooting now.'

    #Check if any drives are using encryption and try to suspend it
    try {
        $BitLockerDrives = @(Get-BitLockerVolume -ErrorAction Stop | Where-Object { $_.ProtectionStatus -eq 'On' })
        if ($BitLockerDrives.Count -gt 0) {
            Suspend-BitLocker -MountPoint $BitLockerDrives.MountPoint -RebootCount 1 -ErrorAction Stop | Out-Null
            Write-Host "BitLocker suspended for one reboot on: $($BitLockerDrives.MountPoint -join ', ')"
        }
    } catch {
        Write-Host 'There was a problem suspending BitLocker. Rebooting anyway.'
        Write-Host $_
    }

    #Force reboot if requested, e.g., when user sessions are open on this machine
    $RestartParams = @{}
    if ($ENV:RebootOnSuccess -eq 'Force') { $RestartParams['Force'] = $true }
    try {
        Restart-Computer @RestartParams -ErrorAction Stop
    } catch {
        Write-Host 'Reboot failed.'
        Write-Host $_
    }
} else {
    Write-Host 'Job configured not to reboot - a reboot is still needed to finish the VPN client setup.'
}

exit 0