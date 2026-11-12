<#
.SYNOPSIS
    Checks one or more Tenable plugin IDs across many Tenable Vulnerability
    Management (Tenable.io) containers, e.g. all of an MSP's child accounts.

.DESCRIPTION
    Two ways to get access to the child containers:

    1) -GenerateKeys  (needs MSSP Portal API keys with the Administrator role)
       Lists your child accounts from the MSSP Portal, asks the portal to
       generate short-lived read-only API keys for each child container
       (POST /mssp/accounts/mssp-child-keys), and uses them straight away.
       The keys are held in memory only and are never written to disk.

    2) -KeyFile  (no portal keys needed)
       A CSV you maintain yourself, with header: Name,AccessKey,SecretKey
       (optional extra column: BaseUrl, for a child in a different region).
       If you also supply portal keys, the script compares the file with the
       portal's child account list and warns about children that have no keys
       on file (and so will NOT be checked).

    For each child it then starts a vulnerability export filtered to the
    plugin ID(s), waits for the exports to finish, downloads the chunks, and
    writes a per-child summary CSV and a per-finding detail CSV.

.PARAMETER PluginId
    One or more plugin IDs, e.g. 156032 or 156032,156105

.PARAMETER KeyFile
    CSV of per-child VM API keys (see above). Not needed with -GenerateKeys.

.PARAMETER GenerateKeys
    Generate read-only child keys through the MSSP Portal (see above).
    Asks for confirmation first unless -Force is given.

.PARAMETER ChildName
    Only process child accounts whose portal name matches one of these
    wildcard patterns, e.g. -ChildName 'Acme*'. Handy for testing on one child
    first. Used with -GenerateKeys.

.PARAMETER PortalAccessKey
.PARAMETER PortalSecretKey
    MSSP Portal API keys (parent account). Can also be supplied through the
    environment variables TENABLE_MSSP_ACCESS_KEY and TENABLE_MSSP_SECRET_KEY,
    which keeps the secret out of your command history.

.PARAMETER KeyValiditySeconds
    How long generated child keys stay valid. 0 (default) = the run timeout
    plus 30 minutes. -1 = don't send a value and use Tenable's default.

.PARAMETER SiteBaseUrl
    Optional map of child container site (as returned by the portal, shown in
    the Site column) to API base URL, if some children live in a different
    region from -BaseUrl. Example: @{ 'eu-1' = 'https://<that-region-host>' }

.PARAMETER PluginListSeparator
    Separator used in the PluginsSeen column of the summary CSV when a child
    has several plugin IDs. Default is a comma followed by a space. A bare
    comma ("172178,172179") looks like a number to Excel, which silently turns
    it into 172178172179 when the CSV is opened directly.

.PARAMETER State
    Finding states to include. Default: open, reopened. Add 'fixed' to see
    remediated findings too.

.PARAMETER Grid
    Also open the summary in Out-GridView for quick sorting/filtering.

.EXAMPLE
    .\Get-TenablePluginImpact.ps1 -PluginId 156032 -GenerateKeys -ChildName 'Acme*'

.EXAMPLE
    .\Get-TenablePluginImpact.ps1 -PluginId 156032,156105 -GenerateKeys -Grid

.EXAMPLE
    .\Get-TenablePluginImpact.ps1 -PluginId 156032 -KeyFile .\children.csv
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)] [int[]] $PluginId,
    [string]    $KeyFile,
    [switch]    $GenerateKeys       = $true,
    [string[]]  $ChildName          = '*',
    [ValidateSet('open', 'reopened', 'fixed')]
    [string[]]  $State              = @('open', 'reopened'),
    [string]    $OutputDir          = "$env:SystemDrive\temp",
    [string]    $BaseUrl            = 'https://cloud.tenable.com',
    [hashtable] $SiteBaseUrl        = @{},
    [int]       $TimeoutMinutes     = 30,
    [int]       $KeyValiditySeconds = 0,
    [string]    $PortalAccessKey    = $env:TENABLE_MSSP_ACCESS_KEY,
    [string]    $PortalSecretKey    = $env:TENABLE_MSSP_SECRET_KEY,
    [string]    $PluginListSeparator = ', ',
    [switch]    $Force,
    [switch]    $Grid
)

# Windows PowerShell 5.1 needs TLS 1.2 explicitly
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Stop at the first unexpected error rather than carrying on with bad data
$ErrorActionPreference = 'Stop'

if (-not $KeyFile -and -not $GenerateKeys) {
    throw "Specify -KeyFile <csv> or -GenerateKeys (which needs MSSP Portal keys)."
}
if ($GenerateKeys -and -not ($PortalAccessKey -and $PortalSecretKey)) {
    throw "-GenerateKeys needs -PortalAccessKey and -PortalSecretKey (or the TENABLE_MSSP_* environment variables)."
}

# Normalise the plugin IDs to plain integers now, before anything is generated or started
$pluginIdList = @(foreach ($rawId in $PluginId) {
    $idText  = "$rawId".Trim()
    $idValue = 0
    if (-not [int]::TryParse($idText, [ref]$idValue)) {
        $typeName = if ($null -ne $rawId) { $rawId.GetType().Name } else { 'null' }
        throw "Invalid plugin ID '$idText' (received as type $typeName). Pass plain numbers, e.g. -PluginId 339708 or -PluginId 339708,156032"
    }
    $idValue
})
$pluginIdList = @($pluginIdList | Sort-Object -Unique)
Write-Verbose "Plugin IDs: $($pluginIdList -join ', ')"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Get-ErrMsg {
    param($ErrRec)
    $m = $ErrRec.Exception.Message
    if ($ErrRec.ErrorDetails -and $ErrRec.ErrorDetails.Message) { $m = "$m $($ErrRec.ErrorDetails.Message)" }
    $m
}

function Invoke-Tenable {
    param($Child, [string]$Method, [string]$Path, $Body)
    $root = if ($Child.BaseUrl) { $Child.BaseUrl } else { $BaseUrl }
    $req = @{
        Uri             = "$root$Path"
        Method          = $Method
        UseBasicParsing = $true
        Headers         = @{
            'X-ApiKeys' = "accessKey=$($Child.AccessKey);secretKey=$($Child.SecretKey)"
            'Accept'    = 'application/json'
        }
    }
    if ($Body) {
        if ($Body -is [string]) { $req.Body = $Body }                       # ready-made JSON
        else                    { $req.Body = ($Body | ConvertTo-Json -Depth 5) }
        $req.ContentType = 'application/json'
    }
    # Invoke-WebRequest + ConvertFrom-Json avoids the 2 MB JSON limit that
    # Invoke-RestMethod has in Windows PowerShell 5.1 (chunks can be large).
    $resp = Invoke-WebRequest @req

    # Some responses (e.g. export chunks) can arrive as raw bytes rather than
    # text. Piping bytes into ConvertFrom-Json turns every byte into its own
    # "object", so decode to a string first and parse it as ONE document.
    $content = $resp.Content
    if ($content -is [byte[]]) { $content = [System.Text.Encoding]::UTF8.GetString($content) }
    Write-Verbose ("{0} {1} -> HTTP {2}, content type '{3}', {4} character(s)" -f $Method, $Path, [int]$resp.StatusCode, $resp.Headers['Content-Type'], ("$content").Length)
    if ($content) { ConvertFrom-Json -InputObject $content }
}

# NOTE: PowerShell unrolls a one-item result into a bare object, and a bare
# object may have no .Count - so always call this as @(Get-PendingJobs).
function Get-PendingJobs { $jobs | Where-Object { $_.Status -in 'QUEUED', 'PROCESSING' } }

$portalCreds = [pscustomobject]@{ AccessKey = $PortalAccessKey; SecretKey = $PortalSecretKey }

# True if ANY of the account's names matches ANY of the wildcard patterns
function Test-AccountMatchesPattern {
    param($PortalAccount, [string[]]$Patterns)
    foreach ($pattern in $Patterns) {
        foreach ($candidateName in $PortalAccount.AllNames) {
            if ($candidateName -like $pattern) { return $true }
        }
    }
    return $false
}

# Lists child accounts from the MSSP Portal (read-only call).
# Returns one object per account with: DisplayName, ContainerName, CustomName,
# AllNames (every non-empty name), Uuid, Raw (the original portal object).
# Run the script with -Verbose to see what is read from each account.
function Get-PortalAccounts {
    $portalResponse = Invoke-Tenable -Child $portalCreds -Method GET -Path '/mssp/accounts'

    # Response may be wrapped in an "accounts" property or be a bare list
    $accountList = @()
    if     ($portalResponse.accounts) { $accountList = @($portalResponse.accounts) }
    elseif ($portalResponse)          { $accountList = @($portalResponse) }
    Write-Verbose "Portal response held $($accountList.Count) account object(s)."
    if ($accountList.Count -eq 0) {
        Write-Warning "The MSSP Portal returned no child accounts."
        return
    }

    foreach ($account in $accountList) {
        # Read each name field explicitly (an account may have only some of them)
        $containerName = "$($account.container_name)".Trim()
        $customName    = "$($account.custom_name)".Trim()
        $otherName     = "$($account.name)".Trim()

        # Every non-empty, distinct name this account is known by (used for matching)
        $allNames = @()
        foreach ($candidateName in @($containerName, $customName, $otherName)) {
            if ($candidateName -and ($allNames -notcontains $candidateName)) { $allNames += $candidateName }
        }

        # The child container UUID: first of these fields that has a value
        $childUuid = ''
        foreach ($uuidProperty in 'child_container_uuid', 'container_uuid', 'uuid') {
            if (-not $childUuid -and $account.$uuidProperty) { $childUuid = "$($account.$uuidProperty)" }
        }

        # Friendly label for output: custom name, else container name, else other, else UUID
        $displayName = $childUuid
        if     ($customName)    { $displayName = $customName }
        elseif ($containerName) { $displayName = $containerName }
        elseif ($otherName)     { $displayName = $otherName }

        Write-Verbose ("Account: container_name='{0}' custom_name='{1}' uuid='{2}' -> display='{3}'" -f $containerName, $customName, $childUuid, $displayName)

        [pscustomobject]@{
            DisplayName   = $displayName
            ContainerName = $containerName
            CustomName    = $customName
            AllNames      = $allNames
            Uuid          = $childUuid
            Raw           = $account
        }
    }
}

# ---------------------------------------------------------------------------
# Build the list of child containers to check
# ---------------------------------------------------------------------------
$unchecked = @()   # portal children we know about but are not checking
$keyFailed = @()   # children where key generation failed

if ($GenerateKeys) {
    if ($KeyFile) { Write-Warning "-KeyFile is ignored when -GenerateKeys is used." }

    Write-Host "Listing child accounts from the MSSP Portal..."
    $allPortalAccounts = @(Get-PortalAccounts)
    Write-Host "Portal returned $($allPortalAccounts.Count) child account(s)."

    # Optionally narrow to accounts whose container name OR custom name matches
    $selectedAccounts = $allPortalAccounts
    if ($ChildName) {
        $selectedAccounts = @($allPortalAccounts | Where-Object {
            Test-AccountMatchesPattern -PortalAccount $_ -Patterns $ChildName
        })
        Write-Host "-ChildName matched $($selectedAccounts.Count) of $($allPortalAccounts.Count) account(s)."
    }
    if ($selectedAccounts.Count -eq 0) {
        if ($allPortalAccounts.Count -gt 0) {
            Write-Warning "No portal account matched -ChildName '$($ChildName -join ', ')'. Names the portal returned:"
            $allPortalAccounts | Select-Object DisplayName, ContainerName, CustomName, Uuid | Format-Table -AutoSize | Out-Host
        }
        throw "No child accounts to process."
    }

    $accountsWithoutUuid = @($selectedAccounts | Where-Object { -not $_.Uuid })
    if ($accountsWithoutUuid.Count -gt 0) {
        $fieldNames = (($accountsWithoutUuid[0].Raw | Get-Member -MemberType NoteProperty).Name -join ', ')
        Write-Warning "$($accountsWithoutUuid.Count) account(s) have no recognisable UUID field and will be skipped. Fields seen: $fieldNames"
        $selectedAccounts = @($selectedAccounts | Where-Object { $_.Uuid })
    }
    if ($selectedAccounts.Count -eq 0) { throw "No child accounts with a usable UUID." }

    $selectedAccounts | Select-Object DisplayName, ContainerName, CustomName, Uuid | Format-Table -AutoSize | Out-Host
    Write-Host ("About to generate read-only API keys for {0} child container(s) via the MSSP Portal." -f $selectedAccounts.Count)
    if (-not $Force) {
        $answer = Read-Host "Continue? (y/N)"
        if ($answer -notmatch '^(y|yes)$') { Write-Host "Cancelled."; return }
    }

    $validitySeconds = if ($KeyValiditySeconds -eq 0) { ($TimeoutMinutes + 30) * 60 } else { $KeyValiditySeconds }
    $children = @(foreach ($portalAccount in $selectedAccounts) {
        $requestBody = @{ child_container_uuid = $portalAccount.Uuid }
        if ($KeyValiditySeconds -ge 0) { $requestBody.keys_validity_duration_seconds = $validitySeconds }
        try {
            $keyResponse = Invoke-Tenable -Child $portalCreds -Method POST -Path '/mssp/accounts/mssp-child-keys' -Body $requestBody
            if (-not ($keyResponse.access_key -and $keyResponse.secret_key)) { throw "Response contained no keys." }
            $childSite    = $keyResponse.child_container_site
            $childBaseUrl = $BaseUrl
            if ($childSite -and $SiteBaseUrl.ContainsKey($childSite)) { $childBaseUrl = $SiteBaseUrl[$childSite] }
            [pscustomobject]@{
                Name      = $portalAccount.DisplayName
                AccessKey = $keyResponse.access_key
                SecretKey = $keyResponse.secret_key
                BaseUrl   = $childBaseUrl
                Site      = $childSite
            }
        }
        catch {
            $errorText = Get-ErrMsg $_
            Write-Warning "$($portalAccount.DisplayName) : key generation failed - $errorText"
            $keyFailed += [pscustomobject]@{ Name = $portalAccount.DisplayName; Error = $errorText }
        }
    })
    if ($children.Count -eq 0) { throw "Key generation failed for every child container." }
}
else {
    $children = @(Import-Csv -Path $KeyFile)
    if ($children.Count -eq 0) { throw "No rows found in $KeyFile" }
    foreach ($c in $children) {
        if (-not ($c.Name -and $c.AccessKey -and $c.SecretKey)) {
            throw "Key file needs columns Name, AccessKey, SecretKey (check row for '$($c.Name)')."
        }
    }

    # Optional: compare the key file with the MSSP Portal child account list
    if ($PortalAccessKey -and $PortalSecretKey) {
        Write-Host "Comparing key file with MSSP Portal child accounts..."
        try {
            $portalAccounts = @(Get-PortalAccounts)
            $accountsWithNames = @($portalAccounts | Where-Object { $_.AllNames.Count -gt 0 })

            if ($portalAccounts.Count -gt 0 -and $accountsWithNames.Count -eq 0) {
                $fieldNames = (($portalAccounts[0].Raw | Get-Member -MemberType NoteProperty).Name -join ', ')
                Write-Warning "Could not find a name field on the portal accounts, so no comparison was done. Fields seen: $fieldNames"
            }
            elseif ($portalAccounts.Count -gt 0) {
                $keyFileNames = @($children | ForEach-Object { $_.Name.Trim() })

                # Portal accounts where none of the account's names appear in the key file
                $unchecked = @()
                foreach ($portalAccount in $portalAccounts) {
                    $isCovered = $false
                    foreach ($candidateName in $portalAccount.AllNames) {
                        if ($keyFileNames -contains $candidateName) { $isCovered = $true }
                    }
                    if (-not $isCovered) { $unchecked += $portalAccount }
                }

                # Key file rows whose name matches no portal account
                $allPortalNames = @($portalAccounts | ForEach-Object { $_.AllNames })
                $notInPortal    = @($children | Where-Object { $allPortalNames -notcontains $_.Name.Trim() })

                Write-Host ("Portal lists {0} child account(s); key file has {1} row(s)." -f $portalAccounts.Count, $children.Count)
                if ($unchecked.Count -gt 0) {
                    Write-Warning ("{0} portal child account(s) have NO keys in the key file and will NOT be checked:" -f $unchecked.Count)
                    $unchecked | ForEach-Object { Write-Warning "   - $($_.DisplayName)" }
                }
                else {
                    Write-Host "All portal child accounts are covered by the key file."
                }
                if ($notInPortal.Count -gt 0) {
                    Write-Warning "In key file but not matched to any portal account (typo, renamed, or removed?): $((($notInPortal | ForEach-Object { $_.Name }) -join '; '))"
                }
            }
        }
        catch {
            Write-Warning "Portal comparison skipped - could not list child accounts: $(Get-ErrMsg $_)"
        }
        Write-Host ""
    }
}

# ---------------------------------------------------------------------------
# Phase 1: start an export for every child
# ---------------------------------------------------------------------------
Write-Host "Starting exports for $($children.Count) child container(s), plugin(s): $($pluginIdList -join ', ')"
# Build the JSON by hand so plugin_id is always a JSON array of numbers,
# e.g. {"num_assets":100,"filters":{"plugin_id":[339708],"state":["open","reopened"]}}
$pluginIdJson      = $pluginIdList -join ','
$stateJson         = (@($State | ForEach-Object { '"' + $_.ToLower() + '"' })) -join ','
$exportRequestJson = '{"num_assets":100,"filters":{"plugin_id":[' + $pluginIdJson + '],"state":[' + $stateJson + ']}}'
Write-Verbose "Export request body: $exportRequestJson"

$jobs = foreach ($c in $children) {
    try {
        $r = Invoke-Tenable -Child $c -Method POST -Path '/vulns/export' -Body $exportRequestJson
        [pscustomobject]@{ Child = $c; ExportUuid = $r.export_uuid; Status = 'QUEUED'; Chunks = @(); Error = $null }
    }
    catch {
        $msg = Get-ErrMsg $_
        Write-Warning "$($c.Name): could not start export - $msg"
        [pscustomobject]@{ Child = $c; ExportUuid = $null; Status = 'ERROR'; Chunks = @(); Error = $msg }
    }
}

# ---------------------------------------------------------------------------
# Phase 2: poll until all exports finish
# ---------------------------------------------------------------------------
# Work out the timeout in seconds (falls back to 30 minutes if the value is unusable)
$timeoutValue = 0
if (-not [int]::TryParse("$TimeoutMinutes".Trim(), [ref]$timeoutValue) -or $timeoutValue -lt 1) {
    Write-Warning "-TimeoutMinutes was '$TimeoutMinutes' which is not usable; using 30."
    $timeoutValue = 30
}
$timeoutSeconds = $timeoutValue * 60
$stopwatch      = [System.Diagnostics.Stopwatch]::StartNew()
Write-Host "Polling export status (timeout: $timeoutValue minute(s))..."

# Always polls at least once, then repeats every 5 seconds until all exports
# have finished or the timeout is reached.
do {
    $pendingJobs = @(Get-PendingJobs)
    Write-Host ("Waiting on {0} export(s)... ({1}s elapsed)" -f $pendingJobs.Count, [int]$stopwatch.Elapsed.TotalSeconds)

    foreach ($job in $pendingJobs) {
        try {
            $statusResponse = Invoke-Tenable -Child $job.Child -Method GET -Path "/vulns/export/$($job.ExportUuid)/status"
            Write-Verbose ("{0}: export status response: {1}" -f $job.Child.Name, ($statusResponse | ConvertTo-Json -Compress -Depth 4))
            $job.Status = "$($statusResponse.status)".ToUpper()
            if ($job.Status -eq 'FINISHED') { $job.Chunks = @($statusResponse.chunks_available) }
        }
        catch {
            $job.Status = 'ERROR'
            $job.Error  = Get-ErrMsg $_
        }
    }

    $stillPending = @(Get-PendingJobs).Count -gt 0
    $timeLeft     = $stopwatch.Elapsed.TotalSeconds -lt $timeoutSeconds
    if ($stillPending -and $timeLeft) { Start-Sleep -Seconds 5 }
} while ($stillPending -and $timeLeft)

# Anything still queued/processing has run out of time; say how long we waited
foreach ($job in @(Get-PendingJobs)) {
    $job.Error  = "still {0} after {1}s (limit {2} min)" -f $job.Status, [int]$stopwatch.Elapsed.TotalSeconds, $timeoutValue
    $job.Status = 'TIMEOUT'
}

# ---------------------------------------------------------------------------
# Phase 3: download chunks
# ---------------------------------------------------------------------------
$rows = foreach ($j in ($jobs | Where-Object { $_.Status -eq 'FINISHED' })) {
    foreach ($chunk in $j.Chunks) {
        try {
            $chunkData = Invoke-Tenable -Child $j.Child -Method GET -Path "/vulns/export/$($j.ExportUuid)/chunks/$chunk"
        }
        catch {
            Write-Warning "$($j.Child.Name): chunk $chunk failed - $(Get-ErrMsg $_)"
            $j.Error = "One or more chunks failed"
            continue
        }

        $notFindingCount = 0
        $notFindingType  = ''
        foreach ($finding in $chunkData) {
            # A real finding always has "plugin" and "asset" sections. Anything
            # else means the data was not parsed as expected - skip it rather
            # than writing a blank row.
            if ($null -eq $finding.plugin -and $null -eq $finding.asset) {
                $notFindingCount++
                if ($null -ne $finding) { $notFindingType = $finding.GetType().Name }
                continue
            }
            $port = if ($null -ne $finding.port.port) { $finding.port.port } else { $finding.port }
            [pscustomobject]@{
                Child      = $j.Child.Name
                PluginId   = $finding.plugin.id
                PluginName = $finding.plugin.name
                Severity   = $finding.severity
                State      = $finding.state
                Hostname   = $finding.asset.hostname
                Fqdn       = $finding.asset.fqdn
                IPv4       = $finding.asset.ipv4
                AssetUuid  = $finding.asset.uuid
                Port       = $port
                FirstFound = $finding.first_found
                LastFound  = $finding.last_found
            }
        }
        if ($notFindingCount -gt 0) {
            Write-Warning "$($j.Child.Name): chunk $chunk contained $notFindingCount item(s) that were not findings (type '$notFindingType'); they were ignored."
            $j.Error = "Chunk $chunk returned unexpected data"
        }
    }
}
$rows = @($rows)

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
$summary = @(foreach ($j in $jobs) {
    $mine = @($rows | Where-Object { $_.Child -eq $j.Child.Name })
    $status = if ($j.Status -eq 'FINISHED' -and -not $j.Error) { 'OK' }
              elseif ($j.Error) { "$($j.Status): $($j.Error)" }
              else { $j.Status }
    [pscustomobject]@{
        Child          = $j.Child.Name
        Site           = $j.Child.Site
        Status         = $status
        Findings       = $mine.Count
        AffectedAssets = @($mine | Select-Object -ExpandProperty AssetUuid -Unique).Count
        PluginsSeen    = (@($mine | ForEach-Object { $_.PluginId } | Sort-Object -Unique) -join $PluginListSeparator)
    }
})
# Children we could not get keys for are listed too, with blank counts
$summary += @(foreach ($f in $keyFailed) {
    [pscustomobject]@{
        Child = $f.Name; Site = $null; Status = "KEY ERROR: $($f.Error)"
        Findings = $null; AffectedAssets = $null; PluginsSeen = ''
    }
})

$stamp       = Get-Date -Format 'yyyyMMdd-HHmmss'
$summaryPath = Join-Path $OutputDir "plugin-impact-summary-$stamp.csv"
$detailPath  = Join-Path $OutputDir "plugin-impact-detail-$stamp.csv"
$summary | Export-Csv -Path $summaryPath -NoTypeInformation
if ($rows.Count -gt 0) { $rows | Export-Csv -Path $detailPath -NoTypeInformation }

Write-Host ""
$summary | Sort-Object Findings -Descending | Format-Table -AutoSize
Write-Host ("Children with findings: {0} of {1}   Total findings: {2}" -f
    @($summary | Where-Object { $_.Findings -gt 0 }).Count, $summary.Count, $rows.Count)
Write-Host "Summary CSV: $summaryPath"
if ($rows.Count -gt 0) { Write-Host "Detail CSV:  $detailPath" }

$notOk = @($summary | Where-Object { $_.Status -ne 'OK' })
if ($notOk.Count -gt 0) {
    Write-Warning ("{0} child account(s) did NOT complete cleanly - check the Status column before treating a zero as 'not affected'." -f $notOk.Count)
}

if ($unchecked.Count -gt 0) {
    $uncheckedPath = Join-Path $OutputDir "plugin-impact-UNCHECKED-$stamp.csv"
    $unchecked | Select-Object @{ n = 'Name'; e = { $_.DisplayName } }, Uuid | Export-Csv -Path $uncheckedPath -NoTypeInformation
    Write-Warning ("{0} child account(s) in the MSSP Portal were NOT checked (no keys in key file). See: {1}" -f $unchecked.Count, $uncheckedPath)
}

if ($Grid) { $summary | Out-GridView -Title "Plugin $($pluginIdList -join ',') impact by child" }