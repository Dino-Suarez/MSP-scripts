# Tenable Plugin Impact Check

### Summary

**Requires PowerShell 5.1+ on Windows**

This script walks multiple **Tenable.io** child accounts from the parent MSP level and exports the list of findings for one or more plugin IDs. It outputs two CSVs:

1.  A “per-child” summary CSV showing which child containers have Findings and Affected Assets
2.  A detailed per-finding CSV showing exactly what assets are affected by which plugins, per child

### Parameters

| Name | Required | Description |
|---|---|---|
| **PluginId** | Yes | One or more plugin IDs (integers). E.g. `-PluginId 156032,156105` |
| **KeyFile** | No | A CSV of child accounts with columns `Name`, `AccessKey`, `SecretKey`. Optional if you (`-GenerateKeys`) |
| **GenerateKeys** | No (default true) | POSTs to the MSP Portal API to generate read-only keys per child |
| **ChildName** | No | A wildcard pattern (e.g. `-ChildName 'Acme*'`, `-ChildName '*'`) to restrict which account(s) are processed |
| **PortalAccessKey / SecretKey** | Yes with **GenerateKeys**, optional with key file | Set your environment variables `TENABLE_MSSP_ACCESS_KEY` and `TENABLE_MSSP_SECRET_KEY` MSP parent account creds |
| **KeyValiditySeconds** | No (default 0) | How many seconds the generated keys should last. Set to `-1` for Tenable's default behavior (long-lived). Default is a long duration if not set |
| **SiteBaseUrl** | No | Map portal `site` values (e.g. `'eu-1'`) to base URLs (if children are in different regions). E.g. `@{ 'eu-1' = 'https://<that-region-host>' }` |
| **TimeoutMinutes** | No (default 30) | Maximum time to wait for exports to finish |
| **State** | No (default `open`, `reopened`) | Plugin state. Add `fixed` if you want remediated findings |
| **OutputDir** | No (default `$env:SystemDrive\temp`) | Where to write the output CSVs |
| **Grid** | No | Opens the summary in Out-GridView |

---

### How it works

1.  Set your `$env:TENABLE_MSSP_ACCESS_KEY` and `$env:TENABLE_MSSP_SECRET_KEY` to have the script (`-GenerateKeys`), or provide a CSV `-KeyFile`

3.  For each selected `-ChildName`, the script:
    *   Starts an export filtered to the `-PluginId`(s) and `-State`(s)
    *   Waits up to `-TimeoutMinutes` for the export to finish
    *   Downloads all the chunks
    *   Writes each finding into the detailed CSV

4.  After all jobs finish, generates a “per-child” summary of Findings and Affected Assets

---

### Output

CSVs are written to the `-OutputDir` (default `c:\temp`):

*   **Summary**: `plugin-impact-summary-yyyyMMdd-HHmmss.csv`
    *   Columns: `Child`, `Site`, `Status`, `Findings` (count), `AffectedAssets` (unique asset UUID count), `PluginsSeen` (list of plugin IDs found)
*   **Detail**: `plugin-impact-detail-yyyyMMdd-HHmmss.csv`
    *   Columns: `Child`, `PluginId`, `PluginName`, `Severity`, `State`, `Hostname`, `Fqdn`, `IPv4`, `AssetUuid`, `Port`, `FirstFound`, `LastFound`

On failure to **GenerateKeys**, accounts go in the summary with a status like:
```
STATUS: KEY ERROR: <error message>
```

---

### Examples

#### Option A: Use Tenable MSP Portal to generate child keys automatically
```powershell
.\Get-TenablePluginImpact.ps1 -PluginId 156032 -GenerateKeys -ChildName 'Acme*'
```

#### Option B: Maintain a CSV of child keys yourself
```powershell
.\Get-TenablePluginImpact.ps1 -PluginId 156032,156105 -KeyFile .\children.csv -Grid
```

#### Option C: Generate keys AND compare against your key file to find mismatches
If you give portal keys and a key file, it barks about matching rows

```powershell
.\Get-TenablePluginImpact.ps1 -PluginId 156032 -GenerateKeys -KeyFile .\children.csv
```