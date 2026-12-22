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
        $manifest = Get-Manifest
    }

    It 'blocks <Name> during selection and flags it in an existing policy set' -TestCases @(
        @{ Name = 'ComponentUpdatesEnabled'; Expected = '*protected policy*' }
        @{ Name = 'ExampleUpdatesDisabled'; Expected = '*protected pattern*' }
    ) {
        $names = @('BraveRewardsDisabled', $Name)
        { Assert-PolicySafety -PolicyNames $names -Manifest $manifest } | Should -Throw $Expected
        $findings = @(Get-PolicySafetyFinding -PolicyNames $names -Manifest $manifest)
        $findings | Should -HaveCount 1
        $findings[0] | Should -BeLike "*$Name*"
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
