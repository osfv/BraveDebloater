#requires -Version 5.1

Describe 'Policy write safeguards at the command line' {
    BeforeAll {
        $scriptPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Invoke-BraveDebloat.ps1'
    }

    BeforeEach {
        $directory = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
        $policyPath = Join-Path $directory 'policies.json'
        $original = '{"DnsOverHttpsMode":"automatic","Unrelated":"keep"}'
        [IO.File]::WriteAllText($policyPath, $original)
        $options = @{
            Platform = 'Linux'
            PolicyPath = $policyPath
            BackupDirectory = Join-Path $directory 'backups'
            ProfileRoot = Join-Path $directory 'profiles'
        }
    }

    It 'refuses <Problem> before writing a backup or modifying any file' -TestCases @(
        @{ Problem = 'a conflicting feature selection'; Flags = @{ IncludeFeature = 'Rewards'; ExcludeFeature = 'rewards' }; Expected = '*both -IncludeFeature and -ExcludeFeature*' }
        @{ Problem = 'an unknown feature'; Flags = @{ OnlyFeature = 'Misspelled' }; Expected = "*Unknown feature 'Misspelled'*" }
        @{ Problem = 'profile cleanup without a backup'; Flags = @{ OnlyFeature = 'Rewards'; IncludeProfilePreferences = $true; NoBackup = $true }; Expected = '*profile preference cleanup requires backups*' }
    ) {
        $profileDirectory = New-Item -ItemType Directory -Path (Join-Path $options.ProfileRoot 'Default') -Force
        $file = Join-Path $profileDirectory.FullName 'Preferences'
        $settings = '{"brave":{"rewards":{"enabled":true}}}'
        [IO.File]::WriteAllText($file, $settings)

        { & $scriptPath @options @Flags -Apply 6>$null } | Should -Throw $Expected
        [IO.File]::ReadAllText($policyPath) | Should -BeExactly $original
        [IO.File]::ReadAllText($file) | Should -BeExactly $settings
        $options.BackupDirectory | Should -Not -Exist
    }

    It 'rejects a directory named like an HTML report before applying any policy' {
        $folder = New-Item -ItemType Directory -Path (Join-Path $directory 'report.html')
        { & $scriptPath @options -Apply -ReportPath $folder.FullName -NoOpenReport 6>$null } | Should -Throw '*is a folder*'
        [IO.File]::ReadAllText($policyPath) | Should -BeExactly $original
        $options.BackupDirectory | Should -Not -Exist
    }

    It 'distinguishes a failed preview report from a failed report after a reversible write' {
        $blocked = Join-Path $directory 'not-a-folder'
        [IO.File]::WriteAllText($blocked, 'keep')
        $report = Join-Path $blocked 'report.html'
        $run = @{ OnlyFeature = 'Rewards'; ReportPath = $report; NoOpenReport = $true }

        { & $scriptPath @options @run 6>$null } | Should -Throw '*Could not write the report*No policy, backup, or profile files were changed*'
        [IO.File]::ReadAllText($policyPath) | Should -BeExactly $original
        $options.BackupDirectory | Should -Not -Exist

        $warnings = & $scriptPath @options @run -Apply 3>&1 6>$null | Out-String
        $warnings | Should -BeLike '*changes above were made*report could not be written*'
        (Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json).BraveRewardsDisabled | Should -BeTrue
        [IO.File]::ReadAllText($blocked) | Should -BeExactly 'keep'

        & $scriptPath @options -UndoFromBackup Latest -Apply 6>$null
        $restored = Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json
        $restored.PSObject.Properties.Name | Should -Not -Contain 'BraveRewardsDisabled'
        $restored.DnsOverHttpsMode | Should -Be 'automatic'
        $restored.Unrelated | Should -Be 'keep'
    }

    It 'does not back up or rewrite anything when every selected setting is already in place' {
        $profileDirectory = New-Item -ItemType Directory -Path (Join-Path $options.ProfileRoot 'Default') -Force
        $file = Join-Path $profileDirectory.FullName 'Preferences'
        [IO.File]::WriteAllText($file, '{"brave":{"rewards":{"enabled":true}}}')
        $run = @{ OnlyFeature = 'Rewards'; IncludeProfilePreferences = $true; Apply = $true }
        & $scriptPath @options @run 6>$null
        $applied = [IO.File]::ReadAllText($policyPath)
        $cleaned = [IO.File]::ReadAllText($file)
        $report = Join-Path $directory 'report.html'

        $output = & $scriptPath @options @run -ReportPath $report -NoOpenReport 6>&1 | Out-String
        $output | Should -BeLike '*Nothing to change. All 1 selected policy value(s) are already set.*'
        $output | Should -Not -BeLike '*Backup written*'
        $html = Get-Content -LiteralPath $report -Raw
        $html | Should -BeLike '*0 changes were made. 2 already set.*'
        $html | Should -BeLike '*Nothing to undo. This run changed nothing.*'
        [IO.File]::ReadAllText($policyPath) | Should -BeExactly $applied
        [IO.File]::ReadAllText($file) | Should -BeExactly $cleaned
        @(Get-ChildItem -LiteralPath $options.BackupDirectory -Filter '*.json') | Should -HaveCount 1

        & $scriptPath @options -UndoFromBackup Latest -Apply 6>$null
        (Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json).PSObject.Properties.Name | Should -Not -Contain 'BraveRewardsDisabled'
        (Get-Content -LiteralPath $file -Raw | ConvertFrom-Json).brave.rewards.enabled | Should -BeTrue
    }

    It 'keeps the profile warning and report row when nothing else changes' {
        [IO.File]::WriteAllText($policyPath, '{"BraveRewardsDisabled":true}')
        $profileDirectory = New-Item -ItemType Directory -Path (Join-Path $options.ProfileRoot 'Default') -Force
        [IO.File]::WriteAllText((Join-Path $profileDirectory.FullName 'Preferences'), '{broken')
        $report = Join-Path $directory 'report.html'
        $output = & $scriptPath @options -OnlyFeature Rewards -IncludeProfilePreferences -Apply -ReportPath $report -NoOpenReport 3>&1 6>&1 | Out-String -Width 4096
        [regex]::Matches($output, 'Skipping invalid profile Preferences file').Count | Should -Be 1
        $output | Should -BeLike '*Nothing to change.*'
        Get-Content -LiteralPath $report -Raw | Should -BeLike '*Invalid Preferences file.*'
        $options.BackupDirectory | Should -Not -Exist
    }

    It 'still backs up and applies when only <Problem>' -TestCases @(
        @{ Problem = 'a profile preference differs'; Policy = '{"BraveRewardsDisabled":true}'; Preference = 'true' }
        @{ Problem = 'the stored JSON type is wrong'; Policy = '{"BraveRewardsDisabled":1}'; Preference = 'false' }
        @{ Problem = 'an obsolete policy is left over'; Policy = '{"BraveRewardsDisabled":true,"IPFSEnabled":false}'; Preference = 'false' }
    ) {
        $profileDirectory = New-Item -ItemType Directory -Path (Join-Path $options.ProfileRoot 'Default') -Force
        $file = Join-Path $profileDirectory.FullName 'Preferences'
        [IO.File]::WriteAllText($file, '{"brave":{"rewards":{"enabled":' + $Preference + '}}}')
        [IO.File]::WriteAllText($policyPath, $Policy)
        & $scriptPath @options -OnlyFeature Rewards -IncludeProfilePreferences -Apply 6>$null
        @(Get-ChildItem -LiteralPath $options.BackupDirectory -Filter '*.json') | Should -HaveCount 1
        $current = Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json
        $current.BraveRewardsDisabled | Should -BeOfType [bool]
        $current.PSObject.Properties.Name | Should -Not -Contain 'IPFSEnabled'
        (Get-Content -LiteralPath $file -Raw | ConvertFrom-Json).brave.rewards.enabled | Should -BeFalse
    }

    It 'returns to the values from before the first of several runs with -UndoFromBackup Original' {
        [IO.File]::WriteAllText($policyPath, '{"BraveRewardsDisabled":false,"DnsOverHttpsMode":"automatic","Unrelated":"keep"}')
        & $scriptPath @options -OnlyFeature Rewards -DnsOverHttps Off -Apply 6>$null
        & $scriptPath @options -Preset Standard -Apply 6>$null
        & $scriptPath @options -Preset Extreme -Apply 6>$null
        $applied = [IO.File]::ReadAllText($policyPath)

        & $scriptPath @options -UndoFromBackup Latest 6>&1 | Out-String -Width 4096 | Should -BeLike '*use -UndoFromBackup Original*'
        $preview = & $scriptPath @options -UndoFromBackup Original 6>&1 | Out-String
        $preview | Should -BeLike '*using 3 backup(s)*'
        [regex]::Matches($preview, 'BraveRewardsDisabled').Count | Should -Be 1
        [IO.File]::ReadAllText($policyPath) | Should -BeExactly $applied

        & $scriptPath @options -UndoFromBackup Original -Apply 6>$null
        $restored = Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json
        @($restored.PSObject.Properties.Name | Sort-Object) | Should -Be @('BraveRewardsDisabled', 'DnsOverHttpsMode', 'Unrelated')
        $restored.BraveRewardsDisabled | Should -BeFalse
        $restored.DnsOverHttpsMode | Should -Be 'automatic'
    }

    It 'restores each profile preference from the oldest backup that changed it' {
        $profileDirectory = New-Item -ItemType Directory -Path (Join-Path $options.ProfileRoot 'Default') -Force
        $file = Join-Path $profileDirectory.FullName 'Preferences'
        [IO.File]::WriteAllText($file, '{"brave":{"rewards":{"enabled":"first"},"wallet":{"show_wallet_icon_on_toolbar":true}}}')
        & $scriptPath @options -OnlyFeature Rewards -IncludeProfilePreferences -Apply 6>$null
        $edited = [IO.File]::ReadAllText($file) | ConvertFrom-Json
        $edited.brave.rewards.enabled = 'second'
        $edited | Add-Member -NotePropertyName later -NotePropertyValue 'keep'
        [IO.File]::WriteAllText($file, (ConvertTo-Json $edited -Depth 10))
        & $scriptPath @options -OnlyFeature Rewards,Wallet -IncludeProfilePreferences -Apply 6>$null

        & $scriptPath @options -UndoFromBackup Original -Apply 6>$null
        $restored = [IO.File]::ReadAllText($file) | ConvertFrom-Json
        $restored.brave.rewards.enabled | Should -Be 'first'
        $restored.brave.wallet.show_wallet_icon_on_toolbar | Should -BeTrue
        $restored.later | Should -Be 'keep'
    }

    It 'leaves other policy targets alone and stops on an unreadable backup with -UndoFromBackup Original' {
        & $scriptPath @options -OnlyFeature Rewards -Apply 6>$null
        $other = $options.Clone()
        $other.PolicyPath = Join-Path $directory 'other.json'
        & $scriptPath @other -OnlyFeature Wallet -Apply 6>$null
        $output = & $scriptPath @options -UndoFromBackup Original -Apply 6>&1 | Out-String
        $output | Should -BeLike '*using 1 backup(s)*Left out 1 backup(s)*'
        (Get-Content -LiteralPath $other.PolicyPath -Raw | ConvertFrom-Json).BraveWalletDisabled | Should -BeTrue

        $before = [IO.File]::ReadAllText($other.PolicyPath)
        [IO.File]::WriteAllText((Join-Path $options.BackupDirectory 'BraveDebloater-broken.json'), '{')
        { & $scriptPath @other -UndoFromBackup Original -Apply 6>$null } | Should -Throw '*BraveDebloater-broken.json*could not be read*Nothing was restored*'
        [IO.File]::ReadAllText($other.PolicyPath) | Should -BeExactly $before
    }

    It 'reports the previous value for a DNS removal without offering Undo for -NoBackup' {
        $report = Join-Path $directory 'report.html'
        & $scriptPath @options -OnlyFeature Rewards -DnsOverHttps Unmanaged -Apply -NoBackup -ReportPath $report -NoOpenReport 6>$null
        $html = Get-Content -LiteralPath $report -Raw
        $html | Should -BeLike '*DnsOverHttpsMode*automatic &rarr; removed*'
        $html | Should -BeLike '*No backup was written*'
        $html | Should -Not -BeLike '*-UndoFromBackup*'
        $options.BackupDirectory | Should -Not -Exist
        $current = Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json
        $current.PSObject.Properties.Name | Should -Not -Contain 'DnsOverHttpsMode'
        $current.Unrelated | Should -Be 'keep'
    }

    It 'rejects local policy writes to <Mobile>' -TestCases @(@{ Mobile = 'Android' }, @{ Mobile = 'iOS' }) {
        $options.Platform = $Mobile
        { & $scriptPath @options -OnlyFeature Rewards -Apply 6>$null } | Should -Throw '*require MDM deployment*'
        $options.BackupDirectory | Should -Not -Exist
    }
}

Describe 'Policy selection' {
    BeforeAll {
        $ProjectRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $ProjectRoot 'src/Common.ps1')
        . (Join-Path $ProjectRoot 'src/Manifest.ps1')
        . (Join-Path $ProjectRoot 'src/PlatformPolicy.ps1')
        $manifest = Get-Manifest
    }

    It 'blocks <Name> during selection and flags it in an existing policy set' -TestCases @(
        @{ Name = 'ComponentUpdatesEnabled'; Expected = '*protected policy*' }
        @{ Name = 'ExampleUpdatesDisabled'; Expected = '*protected pattern*' }
    ) {
        $names = @('BraveRewardsDisabled', $Name)
        { Assert-PolicySafety -PolicyNames $names -Manifest $manifest } | Should -Throw $Expected
        $entries = @($names | ForEach-Object { [pscustomobject]@{ Name = $_; Value = 1 } })
        $findings = @(Get-PolicySafetyFinding -Entries $entries -Manifest $manifest)
        $findings | Should -HaveCount 1
        $findings[0] | Should -BeLike "*$Name*"
    }

    It 'refuses to write <Name> whatever its value' -TestCases @(
        @{ Name = 'SafeBrowsingProtectionLevel' }
        @{ Name = 'SafeBrowsingEnabled' }
    ) {
        { Assert-PolicySafety -PolicyNames $Name -Manifest $manifest } | Should -Throw '*protected policy*'
    }

    It 'judges <Name> = <Value> by its value (safe: <Safe>)' -TestCases @(
        @{ Name = 'SafeBrowsingProtectionLevel'; Value = 0; Safe = $false }
        @{ Name = 'SafeBrowsingProtectionLevel'; Value = 1; Safe = $true }
        @{ Name = 'SafeBrowsingProtectionLevel'; Value = 2; Safe = $true }
        @{ Name = 'safebrowsingenabled'; Value = $false; Safe = $false }
        @{ Name = 'SafeBrowsingEnabled'; Value = $true; Safe = $true }
        @{ Name = 'DefaultBraveAdblockSetting'; Value = 1; Safe = $false }
        @{ Name = 'DefaultBraveAdblockSetting'; Value = 2; Safe = $true }
        @{ Name = 'DefaultBraveFingerprintingV2Setting'; Value = 1; Safe = $false }
        @{ Name = 'DefaultBraveHttpsUpgradeSetting'; Value = 1; Safe = $false }
        @{ Name = 'DefaultBraveHttpsUpgradeSetting'; Value = 2; Safe = $true }
        @{ Name = 'DefaultBraveReferrersSetting'; Value = 1; Safe = $false }
    ) {
        $findings = @(Get-PolicySafetyFinding -Entries ([pscustomobject]@{ Name = $Name; Value = $Value }) -Manifest $manifest)
        $findings | Should -HaveCount ([int](-not $Safe))
        if ($Name -like 'DefaultBrave*') {
            $check = { Assert-PolicySafety -PolicyNames $Name -Manifest $manifest -PolicyDefinitions @{ $Name = [pscustomobject]@{ value = $Value } } }
            if ($Safe) { $check | Should -Not -Throw } else { $check | Should -Throw '*unsafe value*' }
        }
    }

    It 'applies both opt-outs and opt-ins to the policies selected for backup' {
        $features = @($manifest.features | Where-Object { $_.id -in 'Rewards', 'Wallet' })
        $names = [System.Collections.Generic.List[string]]::new()
        $names.Add('BraveRewardsDisabled')
        Mock Read-FeatureChoice { -not $Default }
        $selected = Resolve-FeatureSelection -Features $features -FeatureMap (Get-FeatureMap $features) -PolicyNames $names -PresetName Standard -UsePrompt
        $selected | Should -Be 'Wallet'
        $names.ToArray() | Should -Be 'BraveWalletDisabled'
    }
}
