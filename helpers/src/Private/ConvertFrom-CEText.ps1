function ConvertFrom-CEText {
    <#
    .SYNOPSIS
        Return an exported text value without the single quote that ConvertTo-CETextRow added.

    .DESCRIPTION
        Used only to compare values. Per-tag files from earlier runs are kept, so one folder can
        hold the same name with and without the added quote; both must count as the same name.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position=0)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Value
    )
    return ($Value -replace "^'(?=\s*[=+\-@\t\r])", '')
}
