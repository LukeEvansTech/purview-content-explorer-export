#!/usr/bin/env pwsh
#Requires -Version 5.1
<#
.SYNOPSIS
Exports Microsoft Purview Content Explorer item-level data for one (TagType, TagName) across one or more workloads.

Returns one row per item - file/email-level detail with paths, names, creators, etc.

.EXAMPLE
./Export-CEItems.ps1 -TagType SensitiveInformationType -TagName 'Credit Card Number'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Retention','SensitiveInformationType','Sensitivity','TrainableClassifier')]
    [string]$TagType,

    [Parameter(Mandatory)]
    [string]$TagName,

    [ValidateSet('EXO','ODB','SPO','Teams')]
    [string[]]$Workloads = @('EXO','ODB','SPO','Teams'),

    [string]$OutDir = (Join-Path $PSScriptRoot 'output'),

    [switch]$Force,

    [ValidateRange(1, 10000)]
    [int]$PageSize = 1000
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'lib/CEHelpers.psm1') -Force

if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir | Out-Null
}

$outFile = Join-Path $OutDir (Get-CEExportFileName -TagType $TagType -TagName $TagName)
Assert-CEExportOwner -Path $outFile -TagName $TagName
$previous = "$outFile.previous"
$partial = "$outFile.partial"
if (Test-Path -LiteralPath $outFile) {
    if (-not $Force) {
        Write-Host "skip (exists): $outFile"
        return
    }
    # The final name is the resume marker. Keep the old data available but
    # outside the roll-up even if the worker stops during the refresh.
    # A crash after publication can leave an older backup behind.
    Move-Item -LiteralPath $outFile -Destination $previous -Force
}

$allRecords = New-Object System.Collections.Generic.List[object]
$failedWorkloads = New-Object System.Collections.Generic.List[string]

# Enumerate every tenant SIT once to build a GUID -> name map. Used to (a) populate the
# SensitiveInfoTypeNames column for every row (SIT GUIDs appear in the data for any tag type,
# so this is built unconditionally) and (b) resolve this sweep's target SIT GUID for
# TargetConfidence. Bundle SITs (e.g. "All Credential Types") have a GUID that isn't present
# in the per-item data, so TargetConfidence stays N/A for them - ItemMaxConfidence is the
# signal there.
$sitNameMap = @{}
$targetGuid = $null
try {
    foreach ($sit in @(Get-DlpSensitiveInformationType -ErrorAction Stop)) {
        $guid = $null
        foreach ($prop in 'Guid', 'Id', 'Identity') {
            if ($sit.PSObject.Properties[$prop]) {
                $val = [string]$sit.$prop
                if ($val -match '^[0-9a-fA-F-]{36}$') { $guid = $val; break }
            }
        }
        if (-not $guid) { continue }
        $sitNameMap[$guid] = [string]$sit.Name
        if ($TagType -eq 'SensitiveInformationType' -and [string]$sit.Name -eq $TagName) {
            $targetGuid = $guid
        }
    }
} catch {
    Write-Warning "could not enumerate SITs for name/GUID resolution ($($_.Exception.Message)); SensitiveInfoTypeNames will be blank and TargetConfidence N/A"
}

foreach ($workload in $Workloads) {
    Write-Host "  workload=$workload"
    try {
        $pageCookie = $null
        $cookies = [System.Collections.Generic.HashSet[string]]::new()
        do {
            $params = @{
                TagType     = $TagType
                TagName     = $TagName
                Workload    = $workload
                PageSize    = $PageSize
                ErrorAction = 'Stop'
            }
            if ($pageCookie) { $params.PageCookie = $pageCookie }

            $response = Export-ContentExplorerData @params

            # Defensive: if the cmdlet emits Write-Error but doesn't terminate (we've seen
            # this with "A server side error has occurred"), $response may be $null. Surface
            # a clearer message than "Cannot index into a null array" via the catch below.
            if ($null -eq $response -or @($response).Count -eq 0) {
                throw 'Export-ContentExplorerData returned no response (likely a server-side error the cmdlet did not throw).'
            }

            # Save actual rows before checking the advertised count or cookie.
            # A truncated page still contributes useful data to the partial file.
            $meta = $response[0]
            $received = @($response).Count - 1
            if ($received -gt 0) {
                foreach ($rec in $response[1..$received]) {
                    # Convert PSCustomObject to a hashtable we can extend, then emit a new object
                    # so TagType/TagName/Workload land in the CSV columns.
                    $row = [ordered]@{
                        TagType  = $TagType
                        TagName  = $TagName
                        Workload = $workload
                    }
                    foreach ($prop in $rec.PSObject.Properties) {
                        $row[$prop.Name] = $prop.Value
                    }
                    # Derived, sortable confidence columns from SensitiveInfoTypesData.
                    $conf = Get-CEConfidenceSummary -Data ([string]$row['SensitiveInfoTypesData']) -TargetGuid $targetGuid
                    $row['TargetConfidence']  = $conf.TargetConfidence
                    $row['ItemMaxConfidence'] = $conf.ItemMaxConfidence
                    # Friendly names for the SensitiveInfoTypes GUIDs (same order).
                    $row['SensitiveInfoTypeNames'] = Get-CESitName -Guids ([string]$row['SensitiveInfoTypes']) -NameMap $sitNameMap
                    $allRecords.Add([pscustomobject]$row)
                }
            }
            if ([int]$meta.RecordsReturned -ne $received) {
                throw 'The page did not contain the advertised number of rows.'
            }
            $morePages = [bool]$meta.MorePagesAvailable
            $pageCookie = if ($morePages) { [string]$meta.PageCookie } else { $null }
            if ($morePages -and ([string]::IsNullOrWhiteSpace($pageCookie) -or -not $cookies.Add($pageCookie))) {
                throw 'A continuation cookie was missing or repeated.'
            }
        } while ($morePages)
    }
    catch {
        $failedWorkloads.Add($workload)
        Write-Warning "    workload=$workload failed: $($_.Exception.Message)"
    }
}

# Never expose a partly written file under the name that means complete.
# A retry starts from page one, so no rows are appended to an earlier attempt.
$staged = Join-Path $OutDir ([IO.Path]::GetRandomFileName() + '.tmp')
try {
    if ($allRecords.Count -gt 0) {
        Export-CECsv -Rows $allRecords -Path $staged
    }
    if ($failedWorkloads.Count -gt 0) {
        # A failed retry with no rows must not discard an earlier partial export.
        if ($allRecords.Count -gt 0) {
            Move-Item -LiteralPath $staged -Destination $partial -Force
        }
        throw "Incomplete workloads: $($failedWorkloads -join ', '). Retry this tag."
    }
    if ($allRecords.Count -eq 0) {
        # A header alone marks a successful empty result.
        [pscustomobject]@{ TagType = ''; TagName = ''; Workload = '' } |
            ConvertTo-Csv -NoTypeInformation | Select-Object -First 1 |
            Set-Content -LiteralPath $staged -Encoding UTF8
    }
    Move-Item -LiteralPath $staged -Destination $outFile
} finally {
    if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged }
}
foreach ($old in $partial, $previous) {
    if (Test-Path -LiteralPath $old -PathType Leaf) { Remove-Item -LiteralPath $old }
}
Write-Host "wrote $($allRecords.Count) row(s) to $outFile"
