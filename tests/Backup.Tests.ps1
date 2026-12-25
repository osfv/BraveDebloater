#requires -Version 5.1

BeforeAll {
    $ProjectRoot = Split-Path -Parent $PSScriptRoot
    . (Join-Path $ProjectRoot 'src/Common.ps1')
    . (Join-Path $ProjectRoot 'src/Manifest.ps1')
    . (Join-Path $ProjectRoot 'src/PlatformPolicy.ps1')
    . (Join-Path $ProjectRoot 'src/Backup.ps1')
    . (Join-Path $ProjectRoot 'src/ProfilePreferences.ps1')
    $manifest = Get-Manifest
}

Describe 'Backup and restore on an isolated policy file' {
    BeforeEach {
        $directory = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
        $backupPath = Join-Path $directory 'BraveDebloater-test.json'
        $policyPath = Join-Path $directory 'policy.json'
        $original = '{"BraveRewardsDisabled":true,"BraveWalletDisabled":true,"Other":17}'
        [IO.File]::WriteAllText($policyPath, $original)
        $backup = @{
            schemaVersion = 1
            platform = 'Linux'
            policyKind = 'JsonFile'
            registryPath = $policyPath
            policies = @(@{ name = 'BraveRewardsDisabled'; existed = $false })
        }
        $restore = @{ BackupPath = $backupPath; Manifest = $manifest; AllowedPolicyPath = $policyPath; DoApply = $true }
    }

    It 'validates the entire backup before removing a policy when <Problem>' -TestCases @(
        @{ Problem = 'existed is a string'; Entry = @{ name = 'BraveWalletDisabled'; existed = 'false' }; Expected = '*non-boolean*' }
        @{ Problem = 'a DWord is fractional'; Entry = @{ name = 'BraveWalletDisabled'; existed = $true; kind = 'DWord'; value = 1.5 }; Expected = '*non-integer*' }
        @{ Problem = 'a string is numeric'; Entry = @{ name = 'DnsOverHttpsMode'; existed = $true; kind = 'String'; value = 1 }; Expected = '*non-string*' }
    ) {
        $backup.policies += $Entry
        Set-JsonFileContent $backupPath $backup
        { Restore-RegistryBackup @restore } | Should -Throw $Expected
        [IO.File]::ReadAllText($policyPath) | Should -BeExactly $original
    }

    It 'rejects a <Problem> policy list without changing the target' -TestCases @(
        @{ Problem = 'missing'; Fields = @{}; Expected = "*missing required property 'policies'*" }
        @{ Problem = 'non-array'; Fields = @{ policies = @{ name = 'BraveRewardsDisabled'; existed = $false } }; Expected = "*'policies' must be an array*" }
    ) {
        $backup.Remove('policies')
        Set-JsonFileContent $backupPath ($backup + $Fields)
        { Restore-RegistryBackup @restore } | Should -Throw $Expected
        [IO.File]::ReadAllText($policyPath) | Should -BeExactly $original
    }

    It 'leaves an unreadable original value alone while undoing the other policy' {
        $backup.policies += @{ name = 'BraveWalletDisabled'; existed = $false; readError = $true }
        Set-JsonFileContent $backupPath $backup
        $output = Restore-RegistryBackup @restore 3>&1 6>&1 | Out-String
        $output | Should -BeLike "*Skipping 'BraveWalletDisabled'*could not be read*"
        $output | Should -BeLike '*Processed 1 of 2 policy entries*'
        $current = Get-JsonFileContent $policyPath
        $current.PSObject.Properties.Name | Should -Not -Contain 'BraveRewardsDisabled'
        $current.BraveWalletDisabled | Should -BeTrue
        $current.Other | Should -Be 17
    }

    It 'keeps the first snapshot when two backups have the same timestamp' {
        Mock Get-Date { '20260101-120000-000' } -ParameterFilter { $Format -eq 'yyyyMMdd-HHmmss-fff' }
        $options = @{
            Directory = $directory
            Target = [pscustomobject]@{ Platform = 'Linux'; Kind = 'JsonFile'; Path = $policyPath }
            PolicyNames = @('BraveRewardsDisabled')
            Manifest = $manifest
        }
        $first = New-Backup @options
        [IO.File]::WriteAllText($policyPath, '{}')
        $second = New-Backup @options
        $second | Should -Not -Be $first
        (Get-JsonFileContent $first).policies[0].existed | Should -BeTrue
        (Get-JsonFileContent $second).policies[0].existed | Should -BeFalse
    }

    It 'refuses a missing backup record instead of creating a partial one' {
        { Restore-RegistryBackup @restore } | Should -Throw '*Backup file not found*'
        { Update-BackupProfileFiles -BackupPath $backupPath -ProfileFiles @() } | Should -Throw '*backup record is missing*'
        $backupPath | Should -Not -Exist
        [IO.File]::ReadAllText($policyPath) | Should -BeExactly $original
    }

    It 'does not infer profile files to prune from an unreadable backup' {
        $copies = Get-ProfileBackupDirectory $backupPath
        @(Get-BackupFiles $copies) | Should -HaveCount 0
        New-Item -ItemType Directory -Path $copies -Force | Out-Null
        $copy = Join-Path $copies 'Preferences.bak'
        [IO.File]::WriteAllText($copy, '{"keep":true}')
        [IO.File]::WriteAllText($backupPath, ' ')
        (Get-BackupDescription $backupPath $manifest) | Should -Be 'unreadable'
        Invoke-BackupRetention -Directory $directory -Manifest $manifest -KeepLatest 0 -DoApply
        $backupPath | Should -Not -Exist
        [IO.File]::ReadAllText($copy) | Should -BeExactly '{"keep":true}'
    }

    Context 'Profile recovery' {
        BeforeEach {
            $restore.ProfileRoot = Join-Path $directory 'User Data'
            $profileDirectory = Join-Path $restore.ProfileRoot 'Default'
            $copies = Get-ProfileBackupDirectory $backupPath
            New-Item -ItemType Directory -Path $profileDirectory, $copies -Force | Out-Null
            $preferences = Join-Path $profileDirectory 'Preferences'
            $copy = Join-Path $copies 'Preferences.bak'
            [IO.File]::WriteAllText($preferences, '{"current":true}')
            [IO.File]::WriteAllText($copy, '{"old":true}')
            $backup.profileFiles = @(@{ originalPath = $preferences; backupPath = $copy })
        }

        It 'requires a profile root and rejects relative references in a legacy backup' {
            $backup.profileFiles[0].backupPath = 'Preferences.bak'
            Set-JsonFileContent $backupPath $backup
            { Restore-RegistryBackup @restore } | Should -Throw '*Invalid relative profile backup reference*'
            $restore.Remove('ProfileRoot')
            { Restore-RegistryBackup @restore } | Should -Throw '*no Brave profile root*'
            [IO.File]::ReadAllText($policyPath) | Should -BeExactly $original
            [IO.File]::ReadAllText($preferences) | Should -BeExactly '{"current":true}'
        }

        It 'stops before the first policy write if <Problem> after planning legacy Undo' -TestCases @(
            @{ Problem = 'Brave opens'; Opened = $true; Expected = '*Brave opened during restore*' }
            @{ Problem = 'Preferences changes'; Opened = $false; Expected = '*changed while preparing Undo*' }
        ) {
            Set-JsonFileContent $backupPath $backup
            $browser = @{ Running = $false }
            Mock Test-BraveUsingProfileRoot { $browser.Running }
            $planRestore = (Get-Command Get-ProfileRestorePlan).ScriptBlock
            Mock Get-ProfileRestorePlan {
                $plan = & $planRestore -ProfileFile $ProfileFile -Source $Source -Manifest $Manifest
                if ($Opened) { $browser.Running = $true }
                else { [IO.File]::WriteAllText($preferences, '{"later":true}') }
                return $plan
            }
            { Restore-RegistryBackup @restore -RestoreLegacyProfileFiles } | Should -Throw $Expected
            $expectedText = if ($Opened) { '{"current":true}' } else { '{"later":true}' }
            [IO.File]::ReadAllText($preferences) | Should -BeExactly $expectedText
            [IO.File]::ReadAllText($policyPath) | Should -BeExactly $original
            @(Get-ChildItem -LiteralPath $directory -Filter '*.bak') | Should -HaveCount 0
        }
    }
}

Describe 'Restoring original values from several backups' {
    BeforeEach {
        $directory = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
        $policyPath = Join-Path $directory 'policy.json'
        $original = '{"BraveRewardsDisabled":true}'
        [IO.File]::WriteAllText($policyPath, $original)
        $profileRoot = Join-Path $directory 'User Data'
        $preferences = Join-Path $profileRoot 'Default/Preferences'
        $applied = '{"brave":{"rewards":{"enabled":false}}}'
        Set-TextFileContent -Path $preferences -Content $applied
        $paths = foreach ($name in 'newer', 'older') {
            $path = Join-Path $directory "BraveDebloater-$name.json"
            Set-TextFileContent -Path (Join-Path (Get-ProfileBackupDirectory $path) 'Preferences.bak') -Content '{"brave":{"rewards":{"enabled":true}}}'
            $path
        }
        $newBackup = {
            param($ProfileFile)
            @{
                schemaVersion = 1; platform = 'Linux'; policyKind = 'JsonFile'; registryPath = $policyPath
                policies = @(@{ name = 'BraveRewardsDisabled'; existed = $false })
                profileFiles = @(@{ originalPath = $preferences; backupPath = 'Preferences.bak' } + $ProfileFile)
            }
        }
        $rewards = @{ changedPreferences = @(@{ path = 'brave.rewards.enabled'; value = $false }) }
        $wallet = @{ changedPreferences = @(@{ path = 'brave.wallet.show_wallet_icon_on_toolbar'; value = $false }) }
        $restore = @{ BackupPath = $paths[0]; OlderBackupPaths = @($paths[1]); Manifest = $manifest; ProfileRoot = $profileRoot; AllowedPolicyPath = $policyPath; DoApply = $true; Original = $true }
    }

    It 'explains where to look when the folder holds no backups' {
        { Resolve-OriginalBackupPaths -Directory (Join-Path $directory 'none') } | Should -Throw '*No backups found*-BackupDirectory*'
    }

    It 'names an older backup that fails validation and changes nothing' {
        Set-JsonFileContent $paths[0] (& $newBackup $rewards)
        $invalid = & $newBackup $rewards
        $invalid.schemaVersion = 2
        Set-JsonFileContent $paths[1] $invalid
        { Restore-RegistryBackup @restore } | Should -Throw '*BraveDebloater-older.json*cannot be used*schema version*'
        [IO.File]::ReadAllText($policyPath) | Should -BeExactly $original
        [IO.File]::ReadAllText($preferences) | Should -BeExactly $applied
    }

    It 'rejects a malformed preference list before changing anything' {
        Set-JsonFileContent $paths[0] (& $newBackup $rewards)
        Set-JsonFileContent $paths[1] (& $newBackup @{ changedPreferences = 'brave.rewards.enabled' })
        { Restore-RegistryBackup @restore } | Should -Throw '*Invalid changedPreferences*'
        [IO.File]::ReadAllText($policyPath) | Should -BeExactly $original
        [IO.File]::ReadAllText($preferences) | Should -BeExactly $applied
    }

    It 'leaves out a whole-file copy with a warning and still restores the policies' {
        Set-JsonFileContent $paths[0] (& $newBackup $rewards)
        $legacy = & $newBackup @{}
        $legacy.profileFiles[0].backupPath = Join-Path (Get-ProfileBackupDirectory $paths[1]) 'Preferences.bak'
        Set-JsonFileContent $paths[1] $legacy
        $output = Restore-RegistryBackup @restore 3>&1 6>&1 | Out-String -Width 4096
        $output | Should -BeLike '*Left out the whole-file copy*v0.9.4 or earlier*'
        (Get-JsonFileContent $policyPath).PSObject.Properties.Name | Should -Not -Contain 'BraveRewardsDisabled'
        (Get-JsonFileContent $preferences).brave.rewards.enabled | Should -BeTrue
    }

    It 'leaves out a whole-file copy when it is in the only backup, even with -RestoreLegacyProfileFiles' {
        $legacy = & $newBackup @{}
        $legacy.profileFiles[0].backupPath = Join-Path (Get-ProfileBackupDirectory $paths[0]) 'Preferences.bak'
        Set-JsonFileContent $paths[0] $legacy
        $restore.OlderBackupPaths = @()
        $output = Restore-RegistryBackup @restore -RestoreLegacyProfileFiles 3>&1 6>&1 | Out-String -Width 4096
        $output | Should -BeLike '*Left out the whole-file copy*'
        [IO.File]::ReadAllText($preferences) | Should -BeExactly $applied
        (Get-JsonFileContent $policyPath).PSObject.Properties.Name | Should -Not -Contain 'BraveRewardsDisabled'
    }

    It 'keeps a later edit to one preference while restoring another from a different backup' {
        Set-TextFileContent -Path (Join-Path (Get-ProfileBackupDirectory $paths[0]) 'Preferences.bak') -Content '{"brave":{"rewards":{"enabled":false},"wallet":{"show_wallet_icon_on_toolbar":true}}}'
        Set-JsonFileContent $paths[0] (& $newBackup $wallet)
        Set-JsonFileContent $paths[1] (& $newBackup $rewards)
        Set-TextFileContent -Path $preferences -Content '{"brave":{"rewards":{"enabled":"edited"},"wallet":{"show_wallet_icon_on_toolbar":false}}}'
        Restore-RegistryBackup @restore 6>$null
        $current = Get-JsonFileContent $preferences
        $current.brave.rewards.enabled | Should -Be 'edited'
        $current.brave.wallet.show_wallet_icon_on_toolbar | Should -BeTrue
    }

    It 'keeps profiles apart when their folders differ only in case on a case-sensitive host' {
        Mock Get-FileSystemPathComparison { [StringComparison]::Ordinal }
        $files = foreach ($name in 'Default', 'default') {
            [pscustomobject]@{ originalPath = Join-Path $profileRoot "$name/Preferences"; sourcePath = $name; changedPreferences = @([pscustomobject]@{ path = 'brave.rewards.enabled'; value = $false }) }
        }
        $merged = Merge-BackupHistory -Backups ([pscustomobject]@{ policies = @(); profileFiles = @($files) })
        $merged.profileFiles.sourcePath | Should -BeExactly @('Default', 'default')
    }

    It 'groups backups that record a link with backups of the real policy file' {
        $real = (New-Item -ItemType Directory -Path (Join-Path $directory 'real')).FullName
        $link = Join-Path $directory 'link'
        $linkType = if ([IO.Path]::DirectorySeparatorChar -eq '\') { 'Junction' } else { 'SymbolicLink' }
        New-Item -ItemType $linkType -Path $link -Target $real | Out-Null
        $created = 1
        foreach ($record in @(@{ Name = 'a'; Path = Join-Path $link 'policy.json' }, @{ Name = 'b'; Path = Join-Path $real 'policy.json' }, @{ Name = 'c'; Path = $policyPath })) {
            Set-JsonFileContent (Join-Path $directory "BraveDebloater-$($record.Name).json") @{ registryPath = $record.Path; createdAt = "2026-01-0${created}T00:00:00Z" }
            $created++
        }
        foreach ($selected in $real, $link) {
            $found = @(Resolve-OriginalBackupPaths -Directory $directory -SelectedPolicyPath (Join-Path $selected 'policy.json') 6>$null)
            ($found | Split-Path -Leaf) | Should -Be @('BraveDebloater-b.json', 'BraveDebloater-a.json')
        }
    }

    It 'groups registry backups by exact key' {
        $user = Get-RegistryPolicyPath -ScopeName CurrentUser
        Test-SamePolicyTarget $user $user | Should -BeTrue
        Test-SamePolicyTarget $user (Get-RegistryPolicyPath -ScopeName LocalMachine) | Should -BeFalse
        Test-SamePolicyTarget $user $policyPath | Should -BeFalse
    }

    It 'skips a deleted profile once when several backups changed it' {
        Set-JsonFileContent $paths[0] (& $newBackup $rewards)
        Set-JsonFileContent $paths[1] (& $newBackup $wallet)
        Remove-Item -LiteralPath $preferences
        $output = Restore-RegistryBackup @restore 6>&1 | Out-String -Width 4096
        $output | Should -BeLike '*Skipped 1 of 1 profile files*'
        $preferences | Should -Not -Exist
        (Get-JsonFileContent $policyPath).PSObject.Properties.Name | Should -Not -Contain 'BraveRewardsDisabled'
    }
}

Describe 'Stored policy comparison' {
    It 'treats a registry <Kind> as stored: <Stored>' -TestCases @(
        @{ Kind = 'DWord'; Stored = $true }
        @{ Kind = 'QWord'; Stored = $false }
    ) {
        Mock Get-PolicyValue { [pscustomobject]@{ Exists = $true; Value = 1; Kind = $Kind; ReadError = $false } }
        $definitions = Get-ManifestMap $manifest.policies
        Test-PoliciesStored -Target ([pscustomobject]@{ Kind = 'Registry'; Path = 'unused' }) -PolicyNames 'BraveRewardsDisabled' -PolicyDefinitions $definitions | Should -Be $Stored
    }

    It 'accepts the registry text form of a structured policy' {
        $definitions = Get-ManifestMap $manifest.policies
        $text = ConvertTo-Json -InputObject $definitions['AutofillSettings'].value -Depth 10 -Compress
        Mock Get-PolicyValue { [pscustomobject]@{ Exists = $true; Value = $text; Kind = 'String'; ReadError = $false } }
        Test-PoliciesStored -Target ([pscustomobject]@{ Kind = 'Registry'; Path = 'unused' }) -PolicyNames 'AutofillSettings' -PolicyDefinitions $definitions | Should -BeTrue
    }
}

Describe 'Restore target checks' {
    It 'permits preview but refuses an unelevated restore to <ScopeName> <Sid>' -TestCases @(
        @{ ScopeName = 'LocalMachine'; Sid = ''; Expected = '*LocalMachine backup needs an elevated*' }
        @{ ScopeName = 'CurrentUser'; Sid = 'S-1-5-21-1001'; Expected = '*target-user backup needs an elevated*' }
    ) {
        Mock Test-IsAdministrator { $false }
        $path = Get-RegistryPolicyPath -ScopeName $ScopeName -UserSid $Sid
        $allowed = if ($Sid) { $path }
        { Assert-BackupRegistryPath $path -AllowedUserPolicyPath $allowed } | Should -Not -Throw
        { Assert-BackupRegistryPath $path -AllowedUserPolicyPath $allowed -DoApply } | Should -Throw $Expected
    }

    It 'requires the selected user hive to be loaded even when elevated' {
        $sid = 'S-1-5-21-1001'
        $path = Get-RegistryPolicyPath -UserSid $sid
        Mock Test-IsAdministrator { $true }
        Mock Test-Path { $false } -ParameterFilter { $LiteralPath -eq "Registry::HKEY_USERS\$sid" }
        { Assert-BackupRegistryPath $path -AllowedUserPolicyPath $path -DoApply } | Should -Throw '*hive*not loaded*'
    }

    It 'refuses to resolve a non-filesystem path as a policy override' {
        Test-AllowedPolicyPathMatches 'Env:PATH' 'Env:PATH' | Should -BeFalse
    }

    It 'refuses to apply <Kind> policies on a Linux host' -TestCases @(
        @{ Kind = 'Registry'; TargetPath = 'Registry::HKEY_CURRENT_USER\Software\Policies\BraveSoftware\Brave'; Expected = '*Windows registry policies*' }
        @{ Kind = 'MacOSDefaults'; TargetPath = 'com.brave.Browser'; Expected = '*macOS policies*' }
    ) {
        Mock Resolve-PlatformName { 'Linux' }
        Mock Remove-PolicyValue { throw 'Unexpected write' }
        $path = Join-Path $TestDrive 'other-platform.json'
        Set-JsonFileContent $path @{
            schemaVersion = 1; policyKind = $Kind; registryPath = $TargetPath
            policies = @(@{ name = 'BraveRewardsDisabled'; existed = $false })
        }
        { Restore-RegistryBackup -BackupPath $path -Manifest $manifest -DoApply } | Should -Throw $Expected
        Should -Invoke Remove-PolicyValue -Times 0 -Exactly
    }
}
