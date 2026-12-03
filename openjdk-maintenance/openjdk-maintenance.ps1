# Datto RMM component: install / update / uninstall OpenJDK (Eclipse Temurin by Adoptium)
# API docs: https://api.adoptium.net/q/swagger-ui/

# Invoke-WebRequest without the progress bar
$ProgressPreference = 'SilentlyContinue'

# Registry locations to check for installed software
$Global:REG_NATIVE  = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\'                  # 64-bit apps on 64-bit Windows
$Global:REG_WOW6432 = 'HKLM:\Software\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall\'      # 32-bit apps on 64-bit Windows

# Details for Eclipse Temurin
# Registry display names look like: "Eclipse Temurin JDK with Hotspot 17.0.9+9 (x64)"
# Older builds (pre-2021) were branded AdoptOpenJDK: "AdoptOpenJDK JDK with Hotspot 11.0.11.9 (x64)".
# Both are matched, so Update and Uninstall cover them. (AdoptOpenJDK's OpenJ9 builds are NOT matched.)
$Global:INSTALLED_TEMURIN_DISPLAY_NAME   = '^(Eclipse Temurin|AdoptOpenJDK) (JDK|JRE) with Hotspot'
$Global:LEGACY_ADOPTOPENJDK_DISPLAY_NAME = '^AdoptOpenJDK'
# {0}=feature version, {1}=architecture (x64/x86), {2}=image type (jdk/jre)
$Global:TEMURIN_API_FORMAT = 'https://api.adoptium.net/v3/assets/latest/{0}/hotspot?os=windows&architecture={1}&image_type={2}&vendor=eclipse'
# MSI features to install. Trim this list if you don't want JAVA_HOME / PATH / .jar association set.
# Others available: FeatureOracleJavaSoft (JavaSoft registry keys, for apps that look for them)
$Global:TEMURIN_MSI_FEATURES = 'FeatureMain,FeatureEnvironment,FeatureJarFileRunWith,FeatureJavaHome'

# Details for (Oracle) Java, used by the "remove Java" option
$Global:INSTALLED_JAVA_DISPLAY_NAME = "^Java.+(Development)?.*\d+(Update)?.+\d+"

# Where to save downloaded files
$Global:SavePath = "$($ENV:SystemDrive)\Temp"

# Runtime preferences - configure these as variables (combo boxes) in the Datto component config.
# Datto exposes them as environment variables; the values below are only fallbacks.

$RequestedAction       = $env:Action        # Update/Install/Uninstall
$RequestedVersion      = $env:Version       # 8/11/17/21/25 (any feature release Adoptium publishes)
$RequestedArchitecture = $env:Architecture  # x64/x86/both
$RequestedEdition      = $env:Edition       # jdk/jre
$RequestedRemoveJava   = $env:RemoveJava    # true/false (Boolean/checkbox)
# Update mode only: skip the download if the installed build is already >= the latest one.
$SkipIfCurrent         = 'false'

Function Find-InstalledSoftware() {
    # Return installed instances of the search string on this PC
    param (
        $SearchString
    )
    try {
        # Check for software in both registry locations
        $Packages = @(Get-ItemProperty "$REG_NATIVE*", "$REG_WOW6432*" -ErrorAction SilentlyContinue |
                        Where-Object { $_.DisplayName -match $SearchString })
    } catch {
        Write-Host 'Failed to query the registry.'
        Write-Host $_
        exit 1
    }

    # Report what was found for the admin's review
    if ($Packages.Count -eq 0) {
        Write-Host 'Found no instances installed.'
    } else {
        if ($Packages.Count -eq 1) {
            Write-Host 'Found one instance installed:'
        } else {
            Write-Host "Found $($Packages.Count) instances installed:"
        }
        foreach ($Package in $Packages) {
            Write-Host " - $($Package.DisplayName); version $($Package.DisplayVersion)"
        }
    }

    # Return whatever was found (callers should wrap the call in @() to get an array)
    return $Packages
}

Function New-SavePath {
    # Create the target save directory if it doesn't already exist
    if (-not (Test-Path -Path $SavePath)) {
        try {
            New-Item -ItemType Directory -Path $SavePath | Out-Null
        } catch {
            Write-Host "Failed to create destination folder $SavePath."
            Write-Host $_
            exit 1
        }
    }
}

Function Get-TemurinRelease() {
    # Ask the Adoptium API for the latest Windows MSI for a feature version / architecture / edition.
    # Returns $null if there isn't one (e.g. no x86 builds exist for newer releases).
    param (
        $vers,
        $arch,
        $ed
    )
    $Uri = $TEMURIN_API_FORMAT -f $vers, $arch, $ed
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]'Tls12'
        $Results = Invoke-RestMethod -Uri $Uri -UseBasicParsing -ErrorAction Stop
    } catch {
        Write-Host " - Adoptium API query failed for $vers $arch $($ed.ToUpper())."
        Write-Host $_
        return $null
    }

    $Match = @($Results) | Where-Object {
        $_.binary.installer.link -and ($_.binary.heap_size -eq 'normal')
    } | Select-Object -First 1
    if ($null -eq $Match) { return $null }

    # Build a comparable version (MSI ProductVersion style: major.minor.security.build)
    $ParsedVersion = $null
    try {
        $v = $Match.version
        $ParsedVersion = [System.Version]"$($v.major).$($v.minor).$($v.security).$($v.build)"
    } catch { }

    return [PSCustomObject]@{
        Link     = $Match.binary.installer.link
        Checksum = $Match.binary.installer.checksum
        Name     = $Match.binary.installer.name
        Version  = $ParsedVersion
        Display  = $Match.version.openjdk_version
    }
}

Function Invoke-MsiExec() {
    # Run msiexec and report success/failure. 0 = OK, 1641/3010 = OK but a reboot is pending.
    param (
        $ArgumentList
    )
    $Process = Start-Process -FilePath msiexec.exe -ArgumentList $ArgumentList -Wait -PassThru
    switch ($Process.ExitCode) {
        0       { return $true }
        1641    { Write-Host ' - Reboot was initiated/required by the installer.'; return $true }
        3010    { Write-Host ' - Success; a reboot is required to finish.'; return $true }
        default { Write-Host " - msiexec exit code: $($Process.ExitCode)"; return $false }
    }
}

Function Install-Temurin() {
    # Returns $true on success, $false on failure
    param (
        $vers,
        $arch,
        $ed,
        [System.Version]$installed = $null,  # Update mode: the currently installed Temurin version, if known
        $legacy = @()                        # Update mode: legacy AdoptOpenJDK registry entries to replace
    )

    $Release = Get-TemurinRelease $vers $arch $ed
    if (($null -eq $Release) -and ($ed -eq 'jre')) {
        Write-Host " - No JRE build found for Temurin $vers $arch; trying JDK instead."
        $ed = 'jdk'
        $Release = Get-TemurinRelease $vers $arch $ed
    }
    if ($null -eq $Release) {
        Write-Host "No Temurin $vers $arch $($ed.ToUpper()) Windows installer was found."
        Write-Host '(Note: Adoptium does not publish x86 builds for newer releases - use x64 for those.)'
        return $false
    }

    Write-Host "Latest available: Temurin $($Release.Display) $arch $($ed.ToUpper())."

    if ($SkipIfCurrent -and $installed -and $Release.Version -and ($installed -ge $Release.Version)) {
        Write-Host " - Installed version $installed is already current; skipping."
        return $true
    }

    New-SavePath
    $FileDestination = "$SavePath\temurin_$($vers)_$($arch)_$($ed).msi"
    $LogDestination  = "$SavePath\temurin_$($vers)_$($arch)_$($ed)_install.log"

    if (Test-Path -Path $FileDestination) {
        Remove-Item $FileDestination -Force
    }

    try {
        # Download the install package
        Write-Host "Downloading $($Release.Name)..."
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]'Tls12'
        Invoke-WebRequest -Uri $Release.Link -OutFile $FileDestination -UseBasicParsing
    } catch {
        Write-Host 'Failed to download Temurin from the Adoptium release host.'
        Write-Host $_
        return $false
    }

    # Verify the download against the checksum published by the API
    if ($Release.Checksum) {
        $Actual = (Get-FileHash -Path $FileDestination -Algorithm SHA256).Hash
        if ($Actual -ne $Release.Checksum) {
            Write-Host "Checksum mismatch on $FileDestination (expected $($Release.Checksum), got $Actual)."
            Remove-Item $FileDestination -Force
            return $false
        }
        Write-Host ' - Checksum verified.'
    }

    # Replace legacy AdoptOpenJDK installs. The download is already verified at this point, so the window
    # with no Java installed is as short as possible. Removing the old build BEFORE installing the new one
    # also avoids the old MSI's uninstall stripping JAVA_HOME/PATH entries the new install just set.
    $LegacyRemoved = $false
    foreach ($Old in $legacy) {
        Write-Host " - Removing legacy $($Old.DisplayName) (version $($Old.DisplayVersion))..."
        if (Invoke-MsiExec "/quiet /norestart /x$($Old.PSChildName)") {
            $LegacyRemoved = $true
        } else {
            Write-Host ' - Failed to remove it; leaving the existing install in place and skipping this upgrade.'
            return $false
        }
    }

    Write-Host ' - Installing...'
    $MsiArgs = "/i `"$FileDestination`" /qn /norestart ADDLOCAL=$TEMURIN_MSI_FEATURES /l*v `"$LogDestination`""
    try {
        $Ok = Invoke-MsiExec $MsiArgs
    } catch {
        Write-Host 'Failed to launch the Temurin installer.'
        Write-Host $_
        $Ok = $false
    }

    if ($Ok) {
        Write-Host ' - Temurin successfully installed.'
        Remove-Item $FileDestination -Force -ErrorAction SilentlyContinue   # don't leave ~40 MB behind on every PC
        return $true
    } else {
        Write-Host "Failed to install Temurin. See $LogDestination for details."
        if ($LegacyRemoved) {
            Write-Host 'WARNING: the legacy AdoptOpenJDK install was already removed, so this PC may have no Java right now.'
        }
        return $false
    }
}

Function Uninstall-Software() {
    # Returns $true if any uninstall FAILED (matches the Corretto script's behavior), $false otherwise
    param (
        $name
    )

    $InstalledSoftware = @(Find-InstalledSoftware $name)

    if ($InstalledSoftware.Count -eq 0) {
        Write-Host 'No action needed.'
        return $false
    }

    $UninstallFailure = $false
    foreach ($Instance in $InstalledSoftware) {
        try {
            Write-Host "Uninstalling $($Instance.DisplayName)..."
            $Ok = Invoke-MsiExec "/quiet /norestart /x$($Instance.PSChildName)"
            if ($Ok) {
                Write-Host ' - Done.'
            } else {
                Write-Host ' - Failed to uninstall.'
                $UninstallFailure = $true
            }
        } catch {
            Write-Host ' - Failed to uninstall.'
            $UninstallFailure = $true
        }
    }

    # Show the updated list to the admin
    $null = Find-InstalledSoftware $name

    return $UninstallFailure
}

# ----------------------------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------------------------
$AnyFailure = $false

if ($RequestedRemoveJava -eq $true) {
    Write-Host 'Job configured to uninstall Java.'
    $FailureDetected = Uninstall-Software $INSTALLED_JAVA_DISPLAY_NAME
    if ($FailureDetected) {
        Write-Host 'Please remove Java manually.'
    }
}

if ($RequestedAction -eq 'Update') {
    Write-Host 'Job configured to update existing Eclipse Temurin installs.'

    # Fetch the list of Temurin products installed
    $InstalledTemurin = @(Find-InstalledSoftware $INSTALLED_TEMURIN_DISPLAY_NAME)

    if ($InstalledTemurin.Count -eq 0) {
        Write-Host 'No action needed.'
    } else {
        # Determine the version, architecture, and edition for each instance. Instances that map to the
        # same target (e.g. an old AdoptOpenJDK 11 plus a Temurin 11) are grouped so each target is
        # only downloaded and installed once.
        $Targets = [ordered]@{}
        foreach ($Instance in $InstalledTemurin) {
            # Major version: first segment of DisplayVersion (e.g. 17.0.9.9 / 8.0.392.8), falling back to the name
            $Version = $null
            if ($Instance.DisplayVersion -match '^(\d+)\.') {
                $Version = $Matches[1]
                if ($Version -eq '1') { $Version = '8' }   # in case of 1.8.x-style numbering
            } elseif ($Instance.DisplayName -match 'Hotspot (\d+)') {
                $Version = $Matches[1]
            }
            if ($null -eq $Version) {
                Write-Host " - Could not determine the major version of '$($Instance.DisplayName)'; skipping."
                $AnyFailure = $true
                continue
            }

            if (($Instance.DisplayName -match 'x86') -or ($Instance.PSParentPath -match 'Wow6432Node')) {
                $Architecture = 'x86'
            } else {
                $Architecture = 'x64'
            }
            if ($Instance.DisplayName -match 'JRE') {
                $Edition = 'jre'
            } else {
                $Edition = 'jdk'
            }

            $InstalledVersion = $null
            try { $InstalledVersion = [System.Version]$Instance.DisplayVersion } catch { }

            $Key = "$Version|$Architecture|$Edition"
            if (-not $Targets.Contains($Key)) {
                $Targets[$Key] = [PSCustomObject]@{
                    Version      = $Version
                    Architecture = $Architecture
                    Edition      = $Edition
                    Installed    = $null   # highest installed Temurin version for this target
                    Legacy       = @()     # AdoptOpenJDK entries to replace
                }
            }
            if ($Instance.DisplayName -match $LEGACY_ADOPTOPENJDK_DISPLAY_NAME) {
                $Targets[$Key].Legacy += $Instance
            } elseif (($null -eq $Targets[$Key].Installed) -or ($InstalledVersion -gt $Targets[$Key].Installed)) {
                $Targets[$Key].Installed = $InstalledVersion
            }
        }

        foreach ($Target in $Targets.Values) {
            if ($Target.Legacy.Count -gt 0) {
                Write-Host "Migrating legacy AdoptOpenJDK $($Target.Version) $($Target.Architecture) $($Target.Edition.ToUpper()) to Eclipse Temurin."
                $SkipCheckVersion = $null   # SkipIfCurrent never applies when a legacy install needs replacing
            } else {
                $SkipCheckVersion = $Target.Installed
            }

            # Grab the latest package matching those parameters. Temurin's MSI upgrades Temurin in place,
            # but legacy AdoptOpenJDK entries are uninstalled first (inside Install-Temurin).
            if (-not (Install-Temurin $Target.Version $Target.Architecture $Target.Edition $SkipCheckVersion $Target.Legacy)) {
                $AnyFailure = $true
            }
        }

        # Get installed version(s) once more to display updated list to the admin
        $null = Find-InstalledSoftware $INSTALLED_TEMURIN_DISPLAY_NAME
    }
} elseif ($RequestedAction -eq 'Install') {
    # Verify we have all the information we need (we should if the Datto component was configured correctly)
    if (($null -eq $RequestedVersion) -or ($null -eq $RequestedArchitecture) -or ($null -eq $RequestedEdition)) {
        Write-Host 'Job configured to install Eclipse Temurin, but not enough detail to proceed.'
        Write-Host 'Please provide target Temurin version, architecture, and edition next time.'
        exit 1
    }
    if ($RequestedVersion -notmatch '^\d+$') {
        Write-Host "Invalid version '$RequestedVersion'. Use a feature release number such as 8, 11, 17, 21 or 25."
        exit 1
    }
    if ($RequestedEdition -notin @('jdk', 'jre')) {
        Write-Host "Invalid edition '$RequestedEdition'. Use jdk or jre."
        exit 1
    }

    # Announce what was requested
    Write-Host "Job configured to install Eclipse Temurin $RequestedVersion $RequestedArchitecture $($RequestedEdition.ToUpper())."
    $Version = $RequestedVersion
    $Architecture = $RequestedArchitecture
    $Edition = $RequestedEdition

    # Download/install Temurin
    if (($Architecture -eq 'x86') -or ($Architecture -eq 'x64')) {
        if (-not (Install-Temurin $Version $Architecture $Edition)) { $AnyFailure = $true }
    } else { # Both architectures were requested
        if (-not (Install-Temurin $Version 'x86' $Edition)) { $AnyFailure = $true }
        if (-not (Install-Temurin $Version 'x64' $Edition)) { $AnyFailure = $true }
    }

    # Get installed version(s) once more to display updated list to the admin
    $null = Find-InstalledSoftware $INSTALLED_TEMURIN_DISPLAY_NAME
} elseif ($RequestedAction -eq 'Uninstall') {
    Write-Host 'Job configured to uninstall Eclipse Temurin.'
    $FailureDetected = Uninstall-Software $INSTALLED_TEMURIN_DISPLAY_NAME
    if ($FailureDetected) { $AnyFailure = $true }
} else {
    Write-Host "Unknown action '$RequestedAction'. Use Install, Update or Uninstall."
    exit 1
}

if ($AnyFailure) { exit 1 }
exit 0