function ConvertFrom-CEText {
    <#
    .SYNOPSIS
        Return an exported text value without the single quote that ConvertTo-CETextRow added.

    .DESCRIPTION
        Use the export marker for comparisons. An unmarked quote is literal.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position=0)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Value,
        [Parameter(Mandatory)][psobject]$Row,
        [Parameter(Mandatory)][string]$Field
    )
    $marker = $Row.PSObject.Properties['CEQuotedFields']
    if (-not $marker -or $Field -notin ([string]$marker.Value -split ',')) { return $Value }
    return ($Value -replace "^'(?=\s*[=+\-@\t\r])", '')
}
