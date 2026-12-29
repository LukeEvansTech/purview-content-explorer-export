# Shared Content Explorer file and row helpers. Service calls stay in the scripts.

function Get-CESafeName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position=0)]
        [AllowEmptyString()]
        [string]$Name
    )
    return [regex]::Replace($Name, '[^A-Za-z0-9._-]', '_')
}

function Get-CEExportFileName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$TagType,
        [Parameter(Mandatory)][string]$TagName
    )
    return 'items_{0}_{1}.csv' -f $TagType, (Get-CESafeName $TagName)
}

function Assert-CEExportOwner {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$TagName
    )
    $ErrorActionPreference = 'Stop'
    # Another tag may have owned this filename in a previous inventory.
    # Header-only files and legacy placeholders contain no name to compare.
    foreach ($candidate in $Path, "$Path.partial", "$Path.previous") {
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            throw "Expected a file at '$candidate'."
        }
        $row = Import-Csv -LiteralPath $candidate | Select-Object -First 1
        if (-not $row -or -not $row.PSObject.Properties['TagName']) { continue }
        $stored = $row.TagName
        if (-not $row.PSObject.Properties['CEQuotedFields']) {
            # Early exports escaped names without recording which fields changed.
            $escaped = [pscustomobject]@{ TagName = $TagName } | ConvertTo-CETextRow
            if ([string]::Equals($stored, $escaped.TagName, [StringComparison]::Ordinal)) { continue }
        } elseif ('TagName' -in ($row.CEQuotedFields -split ',')) {
            $stored = $stored -replace "^'(?=\s*[=+\-@\t\r])", ''
        }
        if ($stored -and -not [string]::Equals($stored, $TagName, [StringComparison]::OrdinalIgnoreCase)) {
            throw "File '$candidate' belongs to '$stored'. Use a separate output directory for '$TagName'."
        }
    }
}

function Select-CEColumn {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Columns,
        [Parameter(Mandatory, ValueFromPipeline)][psobject]$InputObject
    )
    process {
        # Match property names literally (including brackets).
        $record = [ordered]@{}
        foreach ($name in $Columns) {
            $prop = $InputObject.PSObject.Properties[$name]
            $record[$name] = $null
            if ($null -ne $prop) { $record[$name] = $prop.Value }
        }
        [pscustomobject]$record
    }
}

function Export-CECsv {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)][string]$Path
    )
    $ErrorActionPreference = 'Stop'
    # Export-Csv takes its schema from the first row. Project the first-seen
    # union of columns.
    $columns = [ordered]@{}
    foreach ($row in $Rows) {
        foreach ($prop in $row.PSObject.Properties) { $columns[$prop.Name] = $null }
    }
    $Rows | Select-CEColumn -Columns @($columns.psbase.Keys) |
        ConvertTo-CETextRow -TrackEscapes |
        Export-Csv -LiteralPath $Path -Encoding UTF8 -NoTypeInformation
}

function Merge-CECsv {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$SourcePath,
        [Parameter(Mandatory)][string]$Path
    )
    $ErrorActionPreference = 'Stop'
    if (Test-Path -LiteralPath $Path -PathType Container) {
        throw "Expected a file at '$Path'."
    }
    $Path = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
    # Every row of a CSV has the columns of its header, so one row per file is
    # enough to find the union. Header-only files add no columns.
    $columns = [ordered]@{}
    foreach ($source in $SourcePath) {
        $first = Import-Csv -LiteralPath $source | Select-Object -First 1
        if ($null -eq $first) { continue }
        foreach ($prop in $first.PSObject.Properties) { $columns[$prop.Name] = $null }
    }
    # Write next to the target, so a failed read leaves an earlier file as it was.
    $staged = '{0}.{1}.tmp' -f $Path, [IO.Path]::GetRandomFileName()
    try {
        # psbase: a CSV column named Count hides the dictionary's own property.
        if ($columns.psbase.Count -gt 0) {
            # Keep this one pipeline: collecting the rows would hold the whole export in memory.
            $SourcePath | ForEach-Object { Import-Csv -LiteralPath $_ } |
                Select-CEColumn -Columns @($columns.psbase.Keys) |
                ConvertTo-CETextRow -TrackEscapes |
                Export-Csv -LiteralPath $staged -Encoding UTF8 -NoTypeInformation
        } else {
            # All files were empty (header-only). Write an empty file.
            Set-Content -LiteralPath $staged -Value '' -Encoding UTF8
        }
        if (Test-Path -LiteralPath $Path) {
            # Move-Item -Force deletes the old file first. Replace does not (and on Windows keeps its permissions).
            [IO.File]::Replace($staged, $Path, [NullString]::Value)
        } else {
            Move-Item -LiteralPath $staged -Destination $Path
        }
    } finally {
        if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged }
    }
}

function Test-CETagNameFilter {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$NameLike,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$NameNotLike
    )
    # Wrap pipeline results in @() before .Count: on Windows PowerShell 5.1 a Where-Object
    # that matches nothing returns $null, and $null.Count throws under Set-StrictMode -Latest.
    # @(...) coerces to an array so .Count is always 0+. (PS 7 tolerates it either way.)
    $included = ($NameLike.Count -eq 0) -or @($NameLike | Where-Object { $Name -like $_ }).Count -gt 0
    if (-not $included) { return $false }
    $excluded = @($NameNotLike | Where-Object { $Name -like $_ }).Count -gt 0
    return -not $excluded
}

function Get-CETagTypeEnumeration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Retention','SensitiveInformationType','Sensitivity','TrainableClassifier')]
        [string]$TagType
    )
    switch ($TagType) {
        'SensitiveInformationType' { @{ Cmdlet = 'Get-DlpSensitiveInformationType'; NameProperty = 'Name' } }
        'Sensitivity'              { @{ Cmdlet = 'Get-Label';                       NameProperty = 'DisplayName' } }
        'Retention'                { @{ Cmdlet = 'Get-ComplianceTag';               NameProperty = 'Name' } }
        'TrainableClassifier'      { @{ Cmdlet = 'Get-DlpTrainableClassifier';      NameProperty = 'Name' } }
    }
}

function Get-CEConfidenceSummary {
    # Summarise the per-SIT confidence counts in a Content Explorer item's
    # SensitiveInfoTypesData JSON into two sortable labels:
    #   ItemMaxConfidence - strongest confidence of ANY SIT in the item.
    #   TargetConfidence  - confidence of the swept SIT (matched by GUID), or
    #                       'N/A' when no GUID is given or it's not in the item
    #                       (e.g. bundle SITs, whose own GUID is absent).
    # Labels are '3-High' / '2-Medium' / '1-Low' / '0-None' so a plain sort
    # orders by strength. Tolerant of empty/malformed input (returns defaults).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position=0)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Data,

        [string]$TargetGuid
    )

    # Highest non-zero bucket for one entry -> ordered label.
    function ConvertTo-CELevel($entry) {
        if ([int]$entry.HighConfidenceMatch   -gt 0) { return '3-High' }
        if ([int]$entry.MediumConfidenceMatch -gt 0) { return '2-Medium' }
        if ([int]$entry.LowConfidenceMatch    -gt 0) { return '1-Low' }
        return '0-None'
    }

    $itemMax = '0-None'
    $target  = 'N/A'

    $entries = @()
    if (-not [string]::IsNullOrWhiteSpace($Data)) {
        try {
            # Assign the parse to a variable BEFORE piping. On Windows PowerShell 5.1,
            # ConvertFrom-Json writes a top-level JSON array to the pipeline as a SINGLE
            # object (PS 7 unrolls it). Piping it straight into Where-Object there collapses
            # every entry into one nested Object[] element, which then breaks per-entry member
            # access ([int]$e.HighConfidenceMatch becomes [int] of an Object[] -> a cast error).
            # Capturing to $parsed first, then piping the variable, enumerates correctly on both
            # editions. Do NOT fold this back into a single `$Data | ConvertFrom-Json | ...` pipe.
            $parsed = ConvertFrom-Json $Data
            $entries = @($parsed | Where-Object { $null -ne $_ })
        } catch {
            $entries = @()  # malformed JSON: keep defaults rather than break the export
        }
    }

    $maxRank = 0
    foreach ($e in $entries) {
        $lvl  = ConvertTo-CELevel $e
        $rank = [int]$lvl.Substring(0, 1)
        if ($rank -gt $maxRank) { $maxRank = $rank; $itemMax = $lvl }

        # -eq on strings is case-insensitive in PowerShell.
        if ($TargetGuid -and $e.Id -and ([string]$e.Id -eq $TargetGuid)) {
            $target = $lvl
        }
    }

    return [pscustomobject]@{
        ItemMaxConfidence = $itemMax
        TargetConfidence  = $target
    }
}

function Get-CESitName {
    # Resolve a comma-separated list of SIT GUIDs (the SensitiveInfoTypes column) to a
    # comma-separated list of friendly names, preserving order. Unknown GUIDs fall back to
    # the raw GUID so nothing is silently dropped (e.g. a SIT deleted since the data was made).
    # $NameMap is a GUID -> name hashtable; PowerShell hashtable key lookup is case-insensitive.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position=0)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Guids,

        [Parameter(Mandatory, Position=1)]
        [hashtable]$NameMap
    )
    if ([string]::IsNullOrWhiteSpace($Guids)) { return '' }
    $names = foreach ($g in ($Guids -split ',')) {
        $key = $g.Trim()
        if ($key -eq '') { continue }
        $name = $NameMap[$key]
        if ($name) { $name } else { $key }
    }
    return ($names -join ', ')
}

function ConvertTo-CETextRow {
    <#
    .SYNOPSIS
        Copy a row object for Export-Csv so that every text value stays text in a spreadsheet.

    .DESCRIPTION
        A text value that starts with =, +, -, @, a tab or a carriage return, also after leading
        white space, gets a leading single quote. A value that already has one, and any value
        that is not a string, is copied as it is. The input object is not changed.

        This function exists twice, in lib/CEHelpers.psm1 and in the helpers/ module, because
        each loads without the other. Keep the copies equal; a Pester test compares them.

    .EXAMPLE
        Find-UnlabeledPII -Path ./output/ | ConvertTo-CETextRow | Export-Csv ./unlabeled-pii.csv -NoTypeInformation
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline)][psobject]$InputObject,
        [switch]$TrackEscapes
    )
    process {
        $row = [ordered]@{}
        $escaped = @()
        foreach ($prop in $InputObject.PSObject.Properties) {
            $value = $prop.Value
            if ($value -is [string] -and $value -match '^\s*[=+\-@\t\r]') {
                $value = "'" + $value
                if ($TrackEscapes -and $prop.Name -in 'FileName','FileSourceUrl','FileUrl','TagName') {
                    $escaped += $prop.Name
                }
            }
            $row[$prop.Name] = $value
        }
        if ($TrackEscapes) {
            # A roll-up can contain both newly escaped rows and previously marked rows.
            $marked = [string]$row['CEQuotedFields'] -split ','
            $row['CEQuotedFields'] = (@('FileName','FileSourceUrl','FileUrl','TagName') |
                Where-Object { $_ -in $escaped -or $_ -in $marked }) -join ','
        }
        [pscustomobject]$row
    }
}

Export-ModuleMember -Function Get-CESafeName, Get-CEExportFileName, Assert-CEExportOwner, Export-CECsv, Merge-CECsv, Test-CETagNameFilter, Get-CETagTypeEnumeration, Get-CEConfidenceSummary, Get-CESitName, ConvertTo-CETextRow
