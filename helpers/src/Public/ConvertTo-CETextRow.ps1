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
