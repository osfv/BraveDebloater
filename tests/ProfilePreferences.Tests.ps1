#requires -Version 5.1

Describe 'Profile preference safety' {
    BeforeAll {
        $root = Split-Path -Parent $PSScriptRoot
        . (Join-Path $root 'src/Common.ps1')
        . (Join-Path $root 'src/PlatformPolicy.ps1')
        . (Join-Path $root 'src/Backup.ps1')
        . (Join-Path $root 'src/ProfilePreferences.ps1')
        $manifest = Get-JsonFileContent (Join-Path $root 'config/policies.json')
        $original = '{"brave":{"rewards":{"enabled":true}}}'
    }

    It 'leaves <Case> intact when the preference cannot be set' -TestCases @(
        @{ Case = 'a missing parent'; Json = '{}' }
        @{ Case = 'a missing key'; Json = '{"brave":{"rewards":{}}}' }
        @{ Case = 'a scalar parent'; Json = '{"brave":{"rewards":"keep"}}' }
    ) {
        $settings = ConvertFrom-JsonText $Json
        Set-JsonPathValue -Object $settings -Path 'brave.rewards.enabled' -Value $false | Should -BeFalse
        ConvertTo-Json -InputObject $settings -Compress | Should -BeExactly $Json
    }

    It 'treats a <Problem> profile root as busy while Brave is running' -TestCases @(
        @{ Problem = 'blank'; RootPath = ' ' }
        @{ Problem = 'non-filesystem'; RootPath = 'Env:PATH' }
    ) {
        Mock Test-BraveRunning { $true }
        Test-BraveUsingProfileRoot -Root $RootPath | Should -BeTrue
    }

    Context 'Cleanup' {
        BeforeEach {
            $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $profiles = Join-Path $directory 'Profiles'
            $preferences = Join-Path $profiles 'Default/Preferences'
            $backup = Join-Path $directory 'backup.json'
            Set-TextFileContent $preferences $original
            Set-TextFileContent $backup '{"profileFiles":[]}'
            $rows = [System.Collections.Generic.List[object]]::new()
            $cleanup = @{
                Root = $profiles
                BackupPath = $backup
                Manifest = $manifest
                SelectedFeatureIds = @('Rewards')
                UseFeatureFilter = $true
                DoApply = $true
                ReportRows = $rows
            }
            Mock Test-BraveUsingProfileRoot { $false }
        }

        It 'rejects a singleton array even if the JSON parser unwraps its object' {
            Set-TextFileContent $preferences "[$original]"
            Invoke-ProfilePreferenceCleanup @cleanup -WarningAction SilentlyContinue

            Get-Utf8FileContent $preferences | Should -BeExactly "[$original]"
            (Get-JsonFileContent $backup).profileFiles | Should -BeNullOrEmpty
            $rows[0].Reason | Should -Be 'Invalid Preferences file.'
            $rows[0].Status | Should -Be 'Skipped'
        }

        It 'skips a linked profile pointing outside the selected root' {
            $cleanup.Root = Join-Path $directory 'OtherProfiles'
            New-DirectoryLiteral $cleanup.Root
            $link = Join-Path $cleanup.Root 'Linked'
            $linkType = if ([IO.Path]::DirectorySeparatorChar -eq '\') { 'Junction' } else { 'SymbolicLink' }
            New-Item -ItemType $linkType -Path $link -Target (Split-Path -Parent $preferences) -ErrorAction Stop | Out-Null
            try {
                Invoke-ProfilePreferenceCleanup @cleanup -WarningAction SilentlyContinue
                $rows[0].Reason | Should -Be 'Linked profile path.'
                Get-Utf8FileContent $preferences | Should -BeExactly $original
                (Get-JsonFileContent $backup).profileFiles | Should -BeNullOrEmpty
            }
            finally { [IO.Directory]::Delete($link) }
        }

        It 'rejects a Shields patch before committing any pending changes' {
            $patches = @(Get-SelectedProfilePreferencePatches $manifest Rewards -UseFeatureFilter)
            $patches += [pscustomobject]@{ path = 'brave.Shields'; value = $true; createMissing = $true }
            { Invoke-ProfilePreferenceCleanup @cleanup -Patches $patches } | Should -Throw '*mentions Shields*'
            Get-Utf8FileContent $preferences | Should -BeExactly $original
            (Get-JsonFileContent $backup).profileFiles | Should -BeNullOrEmpty
        }

        It 'reports a skipped write under WhatIf and leaves no recovery copy' {
            Invoke-ProfilePreferenceCleanup @cleanup -WhatIf
            $rows[0].Name | Should -Be 'brave.rewards.enabled'
            $rows[0].Status | Should -Be 'Skipped'
            Get-Utf8FileContent $preferences | Should -BeExactly $original
            Get-ProfileBackupDirectory $backup | Should -Not -Exist
        }

        It 'preserves the live file and recovery copy if <Event> after backup' -TestCases @(
            @{ Event = 'Brave opens'; Opened = $true }
            @{ Event = 'the file changes'; Opened = $false }
        ) {
            $edited = '{"profile":{"name":"later edit"}}'
            $browser = @{ Running = $false }
            Mock Test-BraveUsingProfileRoot { $browser.Running }
            $recordBackup = (Get-Command Update-BackupProfileFiles).ScriptBlock
            Mock Update-BackupProfileFiles {
                & $recordBackup -BackupPath $BackupPath -ProfileFiles $ProfileFiles
                if ($Opened) { $browser.Running = $true }
                else { [IO.File]::WriteAllText($preferences, $edited) }
            }

            { Invoke-ProfilePreferenceCleanup @cleanup } | Should -Throw '*changed or opened during cleanup*'
            $expected = if ($Opened) { $original } else { $edited }
            Get-Utf8FileContent $preferences | Should -BeExactly $expected
            $record = (Get-JsonFileContent $backup).profileFiles[0]
            Get-Utf8FileContent (Resolve-ProfileBackupCopy $record $backup) | Should -BeExactly $original
        }
    }

    It 'keeps current settings if an invalid Undo answer is followed by an input error' {
        $answers = [System.Collections.Generic.Queue[string]]::new()
        $answers.Enqueue('maybe')
        Mock Read-Host { $answers.Dequeue() }
        Mock Write-Host {}
        Mock Write-Warning {}

        Confirm-LegacyProfileReplacement -Path (Join-Path $TestDrive 'Preferences') | Should -BeFalse
        Should -Invoke Read-Host -Times 2 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Keeping current settings*' }
    }

    It 'rejects Undo when this JSON parser would rewrite a date in an unrelated array' -Skip:($PSVersionTable.PSVersion.Major -lt 6) {
        Mock Test-JsonDateKindSupported { $false }
        $preferences = Join-Path $TestDrive 'Preferences'
        $saved = Join-Path $TestDrive 'Preferences.bak'
        $current = '{"brave":{"rewards":{"enabled":false}},"history":["2024-01-03T11:00:00+13:00"]}'
        Set-TextFileContent $preferences $current
        Set-TextFileContent $saved $original
        $record = [pscustomobject]@{
            originalPath = $preferences
            changedPreferences = @([pscustomobject]@{ path = 'brave.rewards.enabled'; value = $false })
        }

        { Get-ProfileRestorePlan -ProfileFile $record -Source $saved -Manifest $manifest } | Should -Throw '*preserve date strings*'
        Get-Utf8FileContent $preferences | Should -BeExactly $current
    }
}
