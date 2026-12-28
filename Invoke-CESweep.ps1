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

    $failures = [ordered]@{}
    $fileOwners = @{}
    foreach ($tt in $TagTypes) {
        $map = Get-CETagTypeEnumeration -TagType $tt
        $cmdlet = $map.Cmdlet
        $nameProp = $map.NameProperty

        if (-not (Get-Command $cmdlet -ErrorAction SilentlyContinue)) {
            $failures[$tt] = "cmdlet '$cmdlet' not available in this session"
            Write-Warning "${tt}: $($failures[$tt])"
            continue
        }

        Write-Host "enumerating $tt via $cmdlet..."
        try {
            $items = & $cmdlet -ErrorAction Stop
        } catch {
            $failures[$tt] = "$cmdlet enumeration failed"
            Write-Warning "$tt enumeration failed: $($_.Exception.Message)"
            continue
        }

        foreach ($item in $items) {
            $name = $item.$nameProp
            if (-not $name) { continue }
            if (-not $seen.Add("${tt}|${name}")) { continue }
            # A filtered-out tag can own the same file from an earlier run.
            $file = Get-CEExportFileName -TagType $tt -TagName $name
            $selected = Test-CETagNameFilter -Name $name -NameLike $NameLike -NameNotLike $NameNotLike
            $prior = $fileOwners[$file]
            if ($prior -and ($selected -or $prior.Selected)) {
                throw "Tags '$($prior.Name)' and '$name' share the filename '$file'. Use separate output directories for individual exports."
            }
            $fileOwners[$file] = @{ Name = $name; Selected = $selected }
            if ($selected) {
                $inventory.Add([pscustomobject]@{ TagType = $tt; TagName = $name; FileName = $file })
            }
        }
    }
    return [pscustomobject]@{ Tags = $inventory.ToArray(); Failures = $failures }
}

$discovery = Get-CETagInventory -TagTypes $TagTypes -NameLike $NameLike -NameNotLike $NameNotLike
$inventory = $discovery.Tags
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
            }
        }
    }
    $unmatched = @($namesFromFile | Where-Object { -not $matchedNames.Contains($_) })
    if ($unmatched.Count -gt 0) {
        Write-Warning ("{0} of {1} name(s) from '{2}' did not match any discovered tag:" -f $unmatched.Count, $namesFromFile.Count, $NamesFile)
        foreach ($n in $unmatched) { Write-Host "  unmatched: $n" }
    } else {
        Write-Host "all $($namesFromFile.Count) name(s) from NamesFile matched at least one discovered tag."
    }
}

if ($DryRun) {
    $inventory | Format-Table -AutoSize | Out-String | Write-Host
    return
}

# Check historical filenames before dispatching any tag, including on -Force.
foreach ($tag in $inventory) {
    Assert-CEExportOwner -Path (Join-Path $OutDir $tag.FileName) -TagName $tag.TagName
}
if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir | Out-Null
}

$logFile = Join-Path $OutDir 'sweep.log'
$workerScript = Join-Path $PSScriptRoot 'Export-CEItems.ps1'

$hasPrevious = $false
$counts = @{ processed = 0; succeeded = 0; skipped = 0; failed = 0 }

function Write-SweepLog {
    param([string]$Status, [string]$TagType, [string]$TagName, [string]$Detail)
    $ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $line = "{0}  {1,-7} {2,-26} {3,-50} {4}" -f $ts, $Status, $TagType, ('"' + $TagName + '"'), $Detail
    Add-Content -LiteralPath $logFile -Value $line
    Write-Host $line
}

foreach ($tt in $discovery.Failures.Keys) {
    Write-SweepLog -Status 'fail' -TagType $tt -TagName '' -Detail $discovery.Failures[$tt]
}

foreach ($tag in $inventory) {
    $counts.processed++
    $expectedFile = Join-Path $OutDir $tag.FileName

    if ((Test-Path -LiteralPath $expectedFile) -and -not $Force) {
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
        if (Test-Path -LiteralPath $expectedFile) {
            # Subtract 1 for the header row.
            $rowCount = [Math]::Max(0, (Get-Content -LiteralPath $expectedFile | Measure-Object -Line).Lines - 1)
        }
        Write-SweepLog -Status 'ok' -TagType $tag.TagType -TagName $tag.TagName -Detail "rows=$rowCount"
        $counts.succeeded++
    }
    catch {
        if (Test-Path -LiteralPath "$expectedFile.previous") { $hasPrevious = $true }
        Write-SweepLog -Status 'fail' -TagType $tag.TagType -TagName $tag.TagName -Detail $_.Exception.Message
        $counts.failed++
    }
}

# --- Roll-up: concatenate all per-tag CSVs into items_all.csv ---
$rollupFile = Join-Path $OutDir 'items_all.csv'
# @(...) wrap forces an array even when Get-ChildItem returns a single FileInfo -
# Set-StrictMode -Version Latest rejects .Count on a scalar.
$perTagFiles = @(Get-ChildItem -LiteralPath $OutDir -File -Filter 'items_*.csv' |
    Where-Object { $_.Extension -eq '.csv' -and $_.Name -ne 'items_all.csv' })

if ($perTagFiles.Count -gt 0) {
    Write-Host "rolling up $($perTagFiles.Count) per-tag file(s) into $rollupFile..."
    $rollupRows = foreach ($f in $perTagFiles) {
        Import-Csv -LiteralPath $f.FullName
    }
    if ($rollupRows) {
        # Apply text conversion here too for exports from earlier versions.
        Export-CECsv -Rows $rollupRows -Path $rollupFile
    } else {
        # All per-tag files were empty (header-only). Write an empty roll-up.
        Set-Content -LiteralPath $rollupFile -Value '' -Encoding UTF8
    }
} elseif ($hasPrevious -and (Test-Path -LiteralPath $rollupFile -PathType Leaf)) {
    # A failed refresh of the only tag must not leave its old rows in the roll-up.
    Remove-Item -LiteralPath $rollupFile
} else {
    Write-Host 'no per-tag files found; roll-up not generated.'
}

Write-Host ('processed={0} succeeded={1} skipped={2} failed={3} discoveryFailed={4}' -f `
    $counts.processed, $counts.succeeded, $counts.skipped, $counts.failed, $discovery.Failures.Count)

if ($counts.failed -gt 0 -or $discovery.Failures.Count -gt 0) { exit 1 } else { exit 0 }
