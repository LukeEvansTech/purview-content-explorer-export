# Offline end-to-end tests. Every service command is a local stand-in.
Describe 'Content Explorer export and resume' {
    BeforeAll {
        $script:sweep = Join-Path $PSScriptRoot '../Invoke-CESweep.ps1'
        $script:fileName = 'items_SensitiveInformationType_Sample.csv'
        function Get-ConnectionInformation {
            [pscustomobject]@{ State = 'Connected'; ConnectionUri = 'https://compliance.example' }
        }
        function Connect-IPPSSession { throw 'Unexpected connection attempt' }
        function Get-Label { throw 'Unexpected connection probe' }
        function Get-DlpSensitiveInformationType {
            foreach ($name in $scenario.Names) { [pscustomobject]@{ Name = $name } }
        }
        function Export-ContentExplorerData {
            [CmdletBinding()]
            param($TagType, $TagName, $Workload, $PageSize, $PageCookie)
            if ($TagType -ne 'SensitiveInformationType' -or $TagName -notin $scenario.Names -or $PageSize -lt 1) {
                throw 'Unexpected query'
            }
            $scenario.Calls++
            if ($scenario.Fault -eq 'all') { throw 'Service unavailable' }
            if ($scenario.Fault -eq 'empty') {
                [pscustomobject]@{ RecordsReturned = 0; MorePagesAvailable = $false }
            } elseif ($Workload -eq 'EXO') {
                [pscustomobject]@{ RecordsReturned = 1; MorePagesAvailable = $false }
                [pscustomobject]@{ FileName = '=mail'; UserPrincipalName = 'user@example.test' }
            } elseif (-not $PageCookie) {
                [pscustomobject]@{ RecordsReturned = 1; MorePagesAvailable = $true; PageCookie = 'next' }
                [pscustomobject]@{ FileName = 'first'; SiteUrl = 'https://site.example' }
            } elseif ($scenario.Fault -eq 'short') {
                [pscustomobject]@{ RecordsReturned = 1; MorePagesAvailable = $false }
            } elseif ($scenario.Fault -in 'truncated', 'extra', 'noCookie' -and $scenario.Calls -eq 3) {
                if ($scenario.Fault -eq 'truncated') {
                    [pscustomobject]@{ RecordsReturned = 2; MorePagesAvailable = $false }
                } elseif ($scenario.Fault -eq 'extra') {
                    [pscustomobject]@{ RecordsReturned = 0; MorePagesAvailable = $false }
                } else {
                    [pscustomobject]@{ RecordsReturned = 1; MorePagesAvailable = $true }
                }
                [pscustomobject]@{ FileName = 'usable'; SiteUrl = 'https://site.example' }
            } elseif ($scenario.Fault -eq 'repeat' -and $scenario.Calls -eq 3) {
                [pscustomobject]@{ RecordsReturned = 0; MorePagesAvailable = $true; PageCookie = 'next' }
            } elseif ($scenario.Fault -eq 'blank' -and $scenario.Calls -eq 3) {
                [pscustomobject]@{ RecordsReturned = 0; MorePagesAvailable = $true; PageCookie = '  ' }
            } elseif ($scenario.Fault -eq 'cycle' -and $scenario.Calls -le 4) {
                $cookie = if ($PageCookie -eq 'next') { 'another' } else { 'next' }
                [pscustomobject]@{ RecordsReturned = 0; MorePagesAvailable = $true; PageCookie = $cookie }
            } elseif ($scenario.Fault -eq 'second') {
                throw 'Second page unavailable'
            } else {
                [pscustomobject]@{ RecordsReturned = 1; MorePagesAvailable = $false }
                [pscustomobject]@{ FileName = 'last'; SiteUrl = 'https://site.example' }
            }
        }
    }
    BeforeEach {
        $script:scenario = @{ Names = @('Sample'); Calls = 0; Fault = '' }
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $null = New-Item -ItemType Directory -Path $dir
        $script:csv = Join-Path $dir $fileName
        $script:rollup = Join-Path $dir 'items_all.csv'
        $script:log = Join-Path $dir 'sweep.log'
        $script:options = @{ Workloads = @('EXO', 'SPO'); OutDir = $dir }
    }

    It 'exports the available catalogue and reports failed discovery separately' {
        $output = & $sweep @options -TagTypes Sensitivity, SensitiveInformationType 6>&1
        $LASTEXITCODE | Should -Be 1
        $scenario.Calls | Should -Be 3
        $csv | Should -Exist
        $rollup | Should -Exist
        $log | Should -FileContentMatch 'fail +Sensitivity +"" +Get-Label enumeration failed'
        $log | Should -FileContentMatch 'ok +SensitiveInformationType +"Sample"'
        ($output -join ' ') | Should -Match 'succeeded=1 skipped=0 failed=0 discoveryFailed=1'
    }

    It 'fails when every catalogue throws or is unavailable' {
        Mock Get-Command { $null } -ParameterFilter { $Name -eq 'Get-ComplianceTag' }
        $output = & $sweep @options -TagTypes Sensitivity, Retention 6>&1
        $LASTEXITCODE | Should -Be 1
        $scenario.Calls | Should -Be 0
        $log | Should -FileContentMatch 'fail +Sensitivity +"" +Get-Label enumeration failed'
        $log | Should -FileContentMatch 'fail +Retention .*not available'
        ($output -join ' ') | Should -Match 'processed=0 .*discoveryFailed=2'
    }

    It 'keeps a dry run read-only when a catalogue fails' {
        $output = & $sweep @options -DryRun -TagTypes Sensitivity, SensitiveInformationType 3>&1 6>&1
        ($output -join ' ') | Should -Match 'Sensitivity enumeration failed'
        ($output -join ' ') | Should -Match 'Sample'
        $scenario.Calls | Should -Be 0
        $log | Should -Not -Exist
        $rollup | Should -Not -Exist
    }

    It 'counts a failed worker and a later catalogue failure separately' {
        $scenario.Fault = 'all'
        $output = & $sweep @options -TagTypes SensitiveInformationType, Sensitivity 6>&1
        $LASTEXITCODE | Should -Be 1
        $log | Should -FileContentMatch 'fail +SensitiveInformationType +"Sample"'
        $log | Should -FileContentMatch 'fail +Sensitivity +"" +Get-Label enumeration failed'
        ($output -join ' ') | Should -Match 'processed=1 .*failed=1 discoveryFailed=1'
    }

    It 'accepts a successful empty catalogue' {
        $scenario.Names = @()
        $output = & $sweep @options 6>&1
        $LASTEXITCODE | Should -Be 0
        $scenario.Calls | Should -Be 0
        ($output -join ' ') | Should -Match 'processed=0 .*discoveryFailed=0'
    }

    It 'reports only unselected patterns with <First> first' -ForEach @(
        @{ First = 'Sample'; Second = 'Sam*' }
        @{ First = 'Sam*'; Second = 'Sample' }
    ) {
        $names = Join-Path $dir 'names.csv'
        $scenario.Names = @('Sample', 'Excluded')
        'Name', $First, $Second, 'Other', 'Excluded' | Set-Content -LiteralPath $names
        $output = & $sweep @options -NamesFile $names -NameNotLike 'Excluded' 3>&1 6>&1
        $LASTEXITCODE | Should -Be 0
        $scenario.Calls | Should -Be 3
        ($output -join ' ') | Should -Match '2 of 4 .*did not match any selected tag'
        @($output -match 'unmatched:' | ForEach-Object { "$_".Trim() }) |
            Should -Be @('unmatched: Other', 'unmatched: Excluded')
    }

    It 'keeps partial pages out of completed files and retries the whole tag once' {
        $scenario.Fault = 'second'
        & $sweep @options
        $LASTEXITCODE | Should -Be 1
        $csv | Should -Not -Exist
        $rollup | Should -Not -Exist
        (Import-Csv "$csv.partial").FileName | Should -Be @("'=mail", 'first')
        $log | Should -FileContentMatch 'fail .*SPO'

        $scenario.Fault = ''
        & $sweep @options
        $LASTEXITCODE | Should -Be 0
        (Import-Csv $csv).FileName | Should -Be @("'=mail", 'first', 'last')
        (Import-Csv $rollup).FileName | Should -Be @("'=mail", 'first', 'last')
        "$csv.partial" | Should -Not -Exist
        $scenario.Calls = 0
        & $sweep @options
        $scenario.Calls | Should -Be 0
        $log | Should -FileContentMatch 'skip .*Sample'
    }

    It 'rejects a <_> page without completing the tag' -ForEach @('short', 'repeat', 'blank', 'cycle') {
        $scenario.Fault = $_
        & $sweep @options
        $LASTEXITCODE | Should -Be 1
        $expectedCalls = if ($_ -eq 'cycle') { 4 } else { 3 }
        $scenario.Calls | Should -Be $expectedCalls
        $csv | Should -Not -Exist
        (Import-Csv "$csv.partial").FileName | Should -Be @("'=mail", 'first')
    }

    It 'retains the usable rows of an inconsistent <_> page' -ForEach @('truncated', 'extra', 'noCookie') {
        $scenario.Fault = $_
        & $sweep @options
        $LASTEXITCODE | Should -Be 1
        $scenario.Calls | Should -Be 3
        $csv | Should -Not -Exist
        (Import-Csv "$csv.partial").FileName | Should -Be @("'=mail", 'first', 'usable')
        $log | Should -FileContentMatch 'fail .*SPO'
    }

    It 'backs up the newest completed export when previous cleanup was interrupted' {
        & $sweep @options
        $latest = Get-Content $csv -Raw
        '"TagName","FileName"', '"Sample","stale"' | Set-Content "$csv.previous"
        $scenario.Fault = 'second'
        & $sweep @options -Force
        $LASTEXITCODE | Should -Be 1
        $csv | Should -Not -Exist
        (Get-Content "$csv.previous" -Raw) | Should -BeExactly $latest
        $rollup | Should -Not -Exist
    }

    It 'protects the last good file through repeated failed forced refreshes' {
        & $sweep @options
        $original = Get-Content $csv -Raw
        foreach ($fault in 'second', 'all') {
            $scenario.Fault = $fault
            & $sweep @options -Force
            $LASTEXITCODE | Should -Be 1
            $csv | Should -Not -Exist
            (Get-Content "$csv.previous" -Raw) | Should -BeExactly $original
            (Import-Csv "$csv.partial").FileName | Should -Be @("'=mail", 'first')
            $rollup | Should -Not -Exist
        }
        Mock Move-Item { throw 'Write interrupted' } -ParameterFilter {
            $scenario.Fault -eq 'publish' -and $Destination -eq $csv
        }
        $scenario.Fault = 'publish'
        & $sweep @options
        $LASTEXITCODE | Should -Be 1
        $csv | Should -Not -Exist
        $log | Should -FileContentMatch 'Write interrupted'
        (Get-Content "$csv.previous" -Raw) | Should -BeExactly $original
        (Import-Csv "$csv.partial").FileName | Should -Be @("'=mail", 'first')
        $scenario.Fault = ''
        & $sweep @options
        $LASTEXITCODE | Should -Be 0
        "$csv.previous" | Should -Not -Exist
        (Import-Csv $rollup).Count | Should -Be 3
    }

    It 'excludes partial and previous files even with other completed tags present' {
        '"TagName","FileName"', '"Other","only complete row"' |
            Set-Content (Join-Path $dir 'items_SensitiveInformationType_Other.csv')
        '"TagName","FileName"', '"Sample","previous"' | Set-Content $csv
        $scenario.Fault = 'second'
        & $sweep @options -Force
        $LASTEXITCODE | Should -Be 1
        (Import-Csv $rollup).FileName | Should -Be 'only complete row'
    }

    It 'keeps every column and quotes text once with <First> first' -ForEach @(
        @{ First = 'EXO'; Second = 'SPO' }
        @{ First = 'SPO'; Second = 'EXO' }
    ) {
        & $sweep -Workloads $First,$Second -OutDir $dir
        $LASTEXITCODE | Should -Be 0
        foreach ($path in $csv, $rollup) {
            $rows = @(Import-Csv $path)
            $rows.Count | Should -Be 3
            $mail = $rows | Where-Object Workload -eq 'EXO'
            $mail.FileName | Should -BeExactly "'=mail"
            $mail.CEQuotedFields | Should -Be 'FileName'
            $mail.UserPrincipalName | Should -Be 'user@example.test'
            $mail.SiteUrl | Should -BeExactly ''
            $site = $rows | Where-Object FileName -eq 'last'
            $site.SiteUrl | Should -Be 'https://site.example'
            $site.UserPrincipalName | Should -BeExactly ''
        }
    }

    It 'skips a complete header-only export' {
        $scenario.Fault = 'empty'
        & $sweep @options
        $LASTEXITCODE | Should -Be 0
        @(Get-Content $csv).Count | Should -Be 1
        $scenario.Calls = 0
        & $sweep @options
        $scenario.Calls | Should -Be 0
    }

    It 'rejects a filename belonging to a tag that left the inventory' {
        $scenario.Names = @('A_B')
        $existing = Join-Path $dir 'items_SensitiveInformationType_A_B.csv'
        '"TagName","FileName"', '"A B","original"' | Set-Content $existing
        { & $sweep @options } | Should -Throw '*belongs to*'
        { & $sweep @options -Force } | Should -Throw '*belongs to*'
        Move-Item $existing "$existing.partial"
        { & $sweep @options -Force } | Should -Throw '*belongs to*'
        Move-Item "$existing.partial" "$existing.previous"
        { & $sweep @options -Force } | Should -Throw '*belongs to*'
        $scenario.Calls | Should -Be 0
        (Import-Csv "$existing.previous").FileName | Should -Be 'original'
    }

    It 'recognises the exact legacy escaped name only when the marker column is absent' {
        $scenario.Names = @('=Sample')
        $existing = Join-Path $dir 'items_SensitiveInformationType__Sample.csv'
        [pscustomobject]@{ TagName = "'=Sample" } | Export-Csv $existing -NoTypeInformation
        & $sweep @options
        $LASTEXITCODE | Should -Be 0
        $scenario.Calls | Should -Be 0

        [pscustomobject]@{ TagName = "'+Sample" } | Export-Csv $existing -NoTypeInformation
        { & $sweep @options -Force } | Should -Throw '*belongs to*'
        [pscustomobject]@{ TagName = "'=Sample"; CEQuotedFields = '' } | Export-Csv $existing -NoTypeInformation
        { & $sweep @options -Force } | Should -Throw '*belongs to*'
        $scenario.Calls | Should -Be 0
    }

    It 'recognises the same escaped tag on resume' {
        $scenario.Names = @('=Sample', '=Sample')
        & $sweep @options
        $LASTEXITCODE | Should -Be 0
        $scenario.Calls | Should -Be 3
        & $sweep @options
        $scenario.Calls | Should -Be 3
        (Import-Csv $rollup)[0].TagName | Should -BeExactly "'=Sample"
    }

    It 'rejects colliding names before dispatch, skip or overwrite' {
        $scenario.Names = @('Sample', 'A B', 'A_B')
        $existing = Join-Path $dir 'items_SensitiveInformationType_A_B.csv'
        { & $sweep @options } | Should -Throw '*A B*A_B*'
        $existing | Should -Not -Exist
        'unchanged' | Set-Content $existing
        { & $sweep @options } | Should -Throw '*A B*A_B*'
        { & $sweep @options -Force } | Should -Throw '*A B*A_B*'
        { & $sweep @options -NameLike 'A_B' } | Should -Throw '*A B*A_B*'
        $scenario.Calls | Should -Be 0
        $csv | Should -Not -Exist
        $log | Should -Not -Exist
        Get-Content $existing | Should -Be 'unchanged'
    }
}

Describe 'CSV helper failures under Continue' {
    BeforeAll {
        $script:helpers = Import-Module (Join-Path $PSScriptRoot '../lib/CEHelpers.psm1') -Force -PassThru
    }
    It 'stops on a nonterminating CSV <_> error' -ForEach @('read', 'write') {
        $operation = $_
        $file = Join-Path $TestDrive 'existing.csv'
        'TagName', 'Sample' | Set-Content $file
        {
            # Use a local alias so the failure inherits the helper's preference,
            # even when the test runner sets its own preference elsewhere.
            & $helpers {
                param($Path, $Operation)
                $ErrorActionPreference = 'Continue'
                function Write-FileError { Write-Error 'CSV unavailable' }
                if ($Operation -eq 'read') {
                    Set-Alias -Scope Local -Name Import-Csv -Value Write-FileError
                    Assert-CEExportOwner -Path $Path -TagName Sample
                } else {
                    Set-Alias -Scope Local -Name Export-Csv -Value Write-FileError
                    Export-CECsv -Rows ([pscustomobject]@{ TagName = 'Sample' }) -Path $Path
                }
            } $file $operation
        } | Should -Throw '*CSV unavailable*'
    }

    It 'rejects a directory as the roll-up output file' {
        $ErrorActionPreference = 'Continue'
        $row = [pscustomobject]@{ TagName = 'Sample' }
        { Export-CECsv -Rows $row -Path $TestDrive } | Should -Throw
    }
}

Describe 'Merge-CECsv' {
    BeforeAll {
        $script:helpers = Import-Module (Join-Path $PSScriptRoot '../lib/CEHelpers.psm1') -Force -PassThru
    }
    BeforeEach {
        $script:dir = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $null = New-Item -ItemType Directory -Path $dir
        $script:merged = Join-Path $dir 'items_all.csv'
        $script:sources = foreach ($name in 'mail', 'empty', 'site') { Join-Path $dir "items_$name.csv" }
    }

    It 'combines different columns in file order and keeps the cell text' {
        [pscustomobject]@{ FileName = '=sum'; User = 'a, b' },
        [pscustomobject]@{ FileName = "two`nlines"; User = 'say "hi"' } |
            Export-Csv $sources[0] -NoTypeInformation
        '"HeaderOnly"' | Set-Content $sources[1]
        [pscustomobject]@{ 'Site[1]' = 'x'; fileName = 'last'; Keys = 'k' } |
            Export-Csv $sources[2] -NoTypeInformation

        Merge-CECsv -SourcePath $sources -Path $merged

        $rows = @(Import-Csv $merged)
        $rows[0].PSObject.Properties.Name |
            Should -Be @('FileName', 'User', 'Site[1]', 'Keys', 'CEQuotedFields')
        $rows.FileName | Should -Be @("'=sum", "two`nlines", 'last')
        $rows.User | Should -Be @('a, b', 'say "hi"', '')
        $rows.'Site[1]' | Should -Be @('', '', 'x')
        $rows.Keys | Should -Be @('', '', 'k')
        $rows.CEQuotedFields | Should -Be @('FileName', '', '')
        @(Get-ChildItem $dir -Filter '*.tmp').Count | Should -Be 0
    }

    It 'keeps the rows when a column has the name of a dictionary property' {
        [pscustomobject]@{ Count = '7'; Keys = 'k'; Values = 'v' } | Export-Csv $sources[0] -NoTypeInformation
        Merge-CECsv -SourcePath $sources[0] -Path $merged
        $rows = @(Import-Csv $merged)
        $rows.Count | Should -Be 1
        $rows[0].PSObject.Properties['Count'].Value | Should -Be '7'
    }

    It 'writes a file without rows when every source is header-only' {
        '"TagName"' | Set-Content $sources[0]
        '"Other"' | Set-Content $sources[1]
        'old' | Set-Content $merged
        Merge-CECsv -SourcePath $sources[0, 1] -Path $merged
        (Get-Content $merged -Raw).Trim() | Should -BeExactly ''
    }

    It 'keeps the earlier file when a source cannot be read' {
        '"TagName"', '"Sample"' | Set-Content $sources[0]
        'earlier' | Set-Content $merged
        { Merge-CECsv -SourcePath $sources[0], (Join-Path $dir 'missing.csv') -Path $merged } | Should -Throw
        Get-Content $merged | Should -Be 'earlier'
        @(Get-ChildItem $dir -Filter '*.tmp').Count | Should -Be 0
    }

    It 'rejects a directory as the output file' {
        '"TagName"', '"Sample"' | Set-Content $sources[0]
        { Merge-CECsv -SourcePath $sources[0] -Path $dir } | Should -Throw '*Expected a file*'
    }

    It 'does not hold earlier rows in memory' {
        # Write enough data to fill the CSV writer's buffer well before the last row.
        $text = 'x' * 100
        @('FileName,Text') + (1..4000 | ForEach-Object { "file-$_,$text" }) | Set-Content $sources[0]
        $probe = & $helpers {
            param($Source, $Path)
            $result = @{ Sampled = 0; Retained = 0; OutputStarted = $false }
            function Read-MeasuredCsv {
                param($LiteralPath)
                # The pipeline copies rows but passes their unescaped strings through.
                # Weak references let us check those strings without keeping them alive.
                $samples = [System.Collections.Generic.List[WeakReference]]::new()
                Microsoft.PowerShell.Utility\Import-Csv -LiteralPath $LiteralPath | ForEach-Object {
                    if ($_.FileName -in 'file-100', 'file-1000', 'file-2000', 'file-3000') {
                        $samples.Add([WeakReference]::new($_.FileName))
                    } elseif ($_.FileName -eq 'file-4000') {
                        [GC]::Collect()
                        # Count every pass. Only the merge should reach the last row.
                        $result.Sampled += $samples.Count
                        $result.Retained += @($samples | Where-Object IsAlive).Count
                        # Serialised lines could accumulate even after the input strings are gone.
                        $staged = Get-ChildItem -LiteralPath (Split-Path -Parent $Path) -Filter '*.tmp'
                        if ($staged) {
                            $result.OutputStarted = @(Get-Content -LiteralPath $staged.FullName -TotalCount 2).Count -eq 2
                        }
                    }
                    $_
                }
            }
            Set-Alias -Scope Local -Name Import-Csv -Value Read-MeasuredCsv
            Merge-CECsv -SourcePath $Source -Path $Path
            $result
        } $sources[0] $merged

        $probe.Sampled | Should -Be 4
        $probe.Retained | Should -Be 0
        $probe.OutputStarted | Should -BeTrue
        (Import-Csv $merged | Measure-Object).Count | Should -Be 4000
    }
}
