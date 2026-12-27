#!/usr/bin/env pwsh
#Requires -Version 5.1
<#
.SYNOPSIS
Sweeps Content Explorer item-level data across all (or filtered) tags and workloads.

.EXAMPLE
./Invoke-CESweep.ps1 -DryRun
#>
[CmdletBinding()]
param(
    # Defaults to SensitiveInformationType only - the typical use case. Pass
    # -TagTypes Retention,Sensitivity,TrainableClassifier (or any subset) to widen.
    [ValidateSet('Retention','SensitiveInformationType','Sensitivity','TrainableClassifier')]
    [string[]]$TagTypes = @('SensitiveInformationType'),

    [string[]]$NameLike = @('*'),
    [string[]]$NameNotLike = @(),

    # Path to a CSV file whose 'Name' column (or -NamesColumn) holds the tag names to sweep.
    # When set, replaces -NameLike entirely. After enumeration, names from this file that
    # didn't match anything in the tenant are listed as a warning so you can spot typos /
    # tenant gaps. Names are case-insensitive (PowerShell -like semantics).
    [string]$NamesFile,
    [string]$NamesColumn = 'Name',

    [ValidateSet('EXO','ODB','SPO','Teams')]
    [string[]]$Workloads = @('EXO','ODB','SPO','Teams'),

    [string]$OutDir = (Join-Path $PSScriptRoot 'output'),

    [switch]$Force,

    [ValidateRange(1, 10000)]
    [int]$PageSize = 1000,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'lib/CEHelpers.psm1') -Force

if (-not (Test-Path $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir | Out-Null
}

# --- Load names from CSV if requested ---
$namesFromFile = $null
if ($NamesFile) {
    if (-not (Test-Path $NamesFile)) {
        throw "NamesFile not found: $NamesFile"
    }
    # Don't use Import-Csv directly: it treats lines starting with '#' as comments
    # (so a CSV with a '#' column header silently loses the header row). Read the
    # header line explicitly and pass it to ConvertFrom-Csv via -Header.
    # @() so a single-line file is still an array (otherwise $rawLines[0] would index into
    # the string and .Count would behave differently across PS 5.1 / 7).
    $rawLines = @(Get-Content -Path $NamesFile)
    if ($rawLines.Count -lt 2) {
        throw "NamesFile '$NamesFile' has fewer than 2 lines - expected header + at least one row."
    }
    $headers = $rawLines[0].Split(',') | ForEach-Object { ($_ -replace '^"|"$', '').Trim() }
    if ($headers -notcontains $NamesColumn) {
        throw "NamesFile '$NamesFile' has no '$NamesColumn' column. Columns found: $($headers -join ', ')"
    }
    $namesFromFile = @(
        $rawLines | Select-Object -Skip 1 |
            ConvertFrom-Csv -Header $headers |
            ForEach-Object { $_.$NamesColumn } |
            Where-Object { $_ -and $_.Trim() -ne '' } |
            ForEach-Object { $_.Trim() }
    )
    if ($namesFromFile.Count -eq 0) {
        throw "NamesFile '$NamesFile' has no values in column '$NamesColumn'."
    }
    Write-Host "loaded $($namesFromFile.Count) name(s) from $NamesFile (column '$NamesColumn')"
    $NameLike = $namesFromFile
}

# --- Connection check ---
function Test-CEConnected {
    # Get-ConnectionInformation is the documented health-check (no API call required).
    # If it's missing or returns no active S&C connection, fall back to a cheap real
    # cmdlet call. Get-Label has no -ResultSize parameter (that's an Exchange-cmdlet
    # convention; S&C label cmdlets don't accept it), so just call it and pipe to
    # Select-Object -First 1.
    try {
        $info = Get-ConnectionInformation -ErrorAction Stop
        if ($info | Where-Object { $_.State -eq 'Connected' -and $_.ConnectionUri -match 'compliance|protection' }) {
            return $true
        }
    } catch {
        # Get-ConnectionInformation not available - fall through to the live probe.
    }
    try {
        Get-Label -ErrorAction Stop | Select-Object -First 1 | Out-Null
        return $true
    } catch {
        return $false
    }
}

if (-not $DryRun) {
    if (-not (Test-CEConnected)) {
        Write-Host 'Not connected to Security & Compliance PowerShell - running Connect-IPPSSession...'
        Connect-IPPSSession | Out-Null
        if (-not (Test-CEConnected)) {
            throw 'Connect-IPPSSession appeared to succeed but Get-Label is still failing. Aborting.'
        }
    }
}

function Get-CETagInventory {
    param(
        [string[]]$TagTypes,
        [string[]]$NameLike,
        [string[]]$NameNotLike
    )
    $inventory = New-Object System.Collections.Generic.List[object]
    # Some Get-* cmdlets (notably Get-Label) return multiple objects with the same DisplayName
    # - e.g. published vs scoped variants. Track (TagType, Name) pairs so we don't dispatch
    # the worker twice and overwrite the same per-tag CSV.
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($tt in $TagTypes) {
        $map = Get-CETagTypeEnumeration -TagType $tt
        $cmdlet = $map.Cmdlet
        $nameProp = $map.NameProperty

        if (-not (Get-Command $cmdlet -ErrorAction SilentlyContinue)) {
            Write-Warning "${tt}: cmdlet '$cmdlet' not available in this session. Skipping. (For TrainableClassifier, supply names via -NameLike against a known list, or omit this TagType.)"
            continue
        }

        Write-Host "enumerating $tt via $cmdlet..."
        try {
            $items = & $cmdlet -ErrorAction Stop
        } catch {
            Write-Warning "$tt enumeration failed: $($_.Exception.Message)"
            continue
        }

        foreach ($item in $items) {
            $name = $item.$nameProp
            if (-not $name) { continue }
            if (-not (Test-CETagNameFilter -Name $name -NameLike $NameLike -NameNotLike $NameNotLike)) { continue }
            if (-not $seen.Add("${tt}|${name}")) { continue }
            $inventory.Add([pscustomobject]@{ TagType = $tt; TagName = $name })
        }
    }
    return ,$inventory.ToArray()
}

$inventory = Get-CETagInventory -TagTypes $TagTypes -NameLike $NameLike -NameNotLike $NameNotLike
Write-Host ("found {0} tag(s) after filtering:" -f $inventory.Count)
$inventory | Group-Object TagType | ForEach-Object {
    Write-Host ("  {0}: {1}" -f $_.Name, $_.Count)
}

# --- Report names from -NamesFile that didn't match any tenant tag ---
if ($namesFromFile) {
    $matchedNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($tag in $inventory) {
        foreach ($pattern in $namesFromFile) {
            if ($tag.TagName -like $pattern) {
                [void]$matchedNames.Add($pattern)
                break
            }
        }
    }
    $unmatched = @($namesFromFile | Where-Object { -not $matchedNames.Contains($_) })
    if ($unmatched.Count -gt 0) {
        Write-Warning ("{0} of {1} name(s) from '{2}' did not match any tenant tag:" -f $unmatched.Count, $namesFromFile.Count, $NamesFile)
        foreach ($n in $unmatched) { Write-Host "  unmatched: $n" }
    } else {
        Write-Host "all $($namesFromFile.Count) name(s) from NamesFile matched at least one tenant tag."
    }
}

if ($DryRun) {
    $inventory | Format-Table -AutoSize | Out-String | Write-Host
    return
}

$logFile = Join-Path $OutDir 'sweep.log'
$workerScript = Join-Path $PSScriptRoot 'Export-CEItems.ps1'

$counts = @{ processed = 0; succeeded = 0; skipped = 0; failed = 0 }

function Write-SweepLog {
    param([string]$Status, [string]$TagType, [string]$TagName, [string]$Detail)
    $ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $line = "{0}  {1,-7} {2,-26} {3,-50} {4}" -f $ts, $Status, $TagType, ('"' + $TagName + '"'), $Detail
    Add-Content -Path $logFile -Value $line
    Write-Host $line
}

foreach ($tag in $inventory) {
    $counts.processed++
    $safeName = Get-CESafeName $tag.TagName
    $expectedFile = Join-Path $OutDir ("items_{0}_{1}.csv" -f $tag.TagType, $safeName)

    if ((Test-Path $expectedFile) -and -not $Force) {
        Write-SweepLog -Status 'skip' -TagType $tag.TagType -TagName $tag.TagName -Detail 'exists'
        $counts.skipped++
        continue
    }

    try {
        & $workerScript `
            -TagType $tag.TagType `
            -TagName $tag.TagName `
            -Workloads $Workloads `
            -OutDir $OutDir `
            -PageSize $PageSize `
            -Force:$Force

        $rowCount = 0
        if (Test-Path $expectedFile) {
            # Subtract 1 for the header row.
            $rowCount = [Math]::Max(0, (Get-Content $expectedFile | Measure-Object -Line).Lines - 1)
        }
        Write-SweepLog -Status 'ok' -TagType $tag.TagType -TagName $tag.TagName -Detail "rows=$rowCount"
        $counts.succeeded++
    }
    catch {
        Write-SweepLog -Status 'fail' -TagType $tag.TagType -TagName $tag.TagName -Detail $_.Exception.Message
        $counts.failed++
    }
}

# --- Roll-up: concatenate all per-tag CSVs into items_all.csv ---
$rollupFile = Join-Path $OutDir 'items_all.csv'
# @(...) wrap forces an array even when Get-ChildItem returns a single FileInfo -
# Set-StrictMode -Version Latest rejects .Count on a scalar.
$perTagFiles = @(Get-ChildItem -Path $OutDir -Filter 'items_*.csv' |
    Where-Object { $_.Name -ne 'items_all.csv' })

if ($perTagFiles.Count -gt 0) {
    Write-Host "rolling up $($perTagFiles.Count) per-tag file(s) into $rollupFile..."
    $rollupRows = foreach ($f in $perTagFiles) {
        Import-Csv -Path $f.FullName
    }
    if ($rollupRows) {
        # Column union: collect every property name across all rows before re-emitting.
        # Without this, Import-Csv | Export-Csv adopts the first object's schema and silently
        # drops columns that exist on later objects - e.g. SPO's SiteUrl when EXO files
        # (which have UserPrincipalName instead) sort first.
        $allColumns = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($row in $rollupRows) {
            foreach ($prop in $row.PSObject.Properties) { [void]$allColumns.Add($prop.Name) }
        }
        # ConvertTo-CETextRow runs here as well as in the worker: per-tag files from earlier runs
        # are kept, and a value that already has the leading quote does not get a second one.
        $rollupRows |
            Select-Object -Property ([string[]]$allColumns) |
            ConvertTo-CETextRow -TrackEscapes |
            Export-Csv -Path $rollupFile -Encoding UTF8 -NoTypeInformation
    } else {
        # All per-tag files were empty (header-only). Write an empty roll-up.
        Set-Content -Path $rollupFile -Value '' -Encoding UTF8
    }
} else {
    Write-Host 'no per-tag files found; roll-up not generated.'
}

Write-Host ('processed={0} succeeded={1} skipped={2} failed={3}' -f $counts.processed, $counts.succeeded, $counts.skipped, $counts.failed)

if ($counts.failed -gt 0) { exit 1 } else { exit 0 }
