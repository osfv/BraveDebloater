#requires -Version 5.1

BeforeAll {
    $root = Split-Path -Parent $PSScriptRoot
    . (Join-Path $root 'src/Common.ps1')
    . (Join-Path $root 'src/PlatformPolicy.ps1')
}

Describe 'Windows policy targets' {
    It 'checks both numeric limits of a target account SID' {
        Assert-UserSid -UserSid 'S-1-281474976710655-4294967295'
        { Assert-UserSid -UserSid 'S-1-281474976710656-1' } | Should -Throw '*identifier authority is out of range*'
        { Assert-UserSid -UserSid 'S-1-5-4294967296' } | Should -Throw '*sub-authorities must be 32-bit*'
    }

    It 'refuses a target account combined with machine scope' {
        { Get-RegistryBasePath -ScopeName LocalMachine -UserSid S-1-5-21-1001 } | Should -Throw '*cannot be combined*'
    }

    It 'requires elevation to write machine policies but allows a preview' {
        Mock Test-IsAdministrator { $false }
        Get-RegistryBasePath -ScopeName LocalMachine -ReadOnly | Should -BeLike 'Registry::HKEY_LOCAL_MACHINE\*'
        { Get-RegistryBasePath -ScopeName LocalMachine -Apply } | Should -Throw '*LocalMachine scope needs an elevated*'
    }

    It 'refuses to write an unloaded user hive even when elevated' {
        Mock Test-IsAdministrator { $true }
        Mock Test-Path { $false } -ParameterFilter { $LiteralPath -eq 'Registry::HKEY_USERS\S-1-5-21-1001' }
        { Get-RegistryBasePath -ScopeName CurrentUser -UserSid S-1-5-21-1001 -Apply } | Should -Throw '*S-1-5-21-1001*not loaded*'
    }
}

Describe 'Registry policy reads and removals' {
    BeforeEach {
        $target = [pscustomobject]@{ Kind = 'Registry'; Path = $TestDrive }
        $key = [pscustomobject]@{
            Values = [ordered]@{ '' = 'Default'; BraveRewardsDisabled = 0; DnsOverHttpsMode = 'automatic' }
            Unreadable = $null
        }
        $key | Add-Member ScriptMethod GetValueNames { @($this.Values.Keys) }
        $key | Add-Member ScriptMethod GetValue {
            param($Name)
            if ($Name -eq $this.Unreadable) { throw 'Access denied' }
            $this.Values[$Name]
        }
        $key | Add-Member ScriptMethod GetValueKind {
            param($Name)
            if ($this.Values[$Name] -is [int]) { 'DWord' } else { 'String' }
        }
        Mock Get-RegistryPolicyPath { $target.Path }
        Mock Get-Item { $key } -ParameterFilter { $LiteralPath -eq $target.Path }
    }

    It 'backs up a stored zero separately from an absent policy' {
        $snapshot = Get-PolicySnapshot -Target $target -PolicyNames BraveRewardsDisabled,BraveWalletDisabled
        $snapshot[0].existed | Should -BeTrue
        $snapshot[0].value | Should -Be 0
        $snapshot[0].kind | Should -Be DWord
        $snapshot[1].existed | Should -BeFalse
    }

    It 'skips the unnamed registry value when reporting policies' {
        $report = Get-PolicyReport -Target $target -ScopeName CurrentUser
        $report.CanRead | Should -BeTrue
        $report.Entries.Name | Should -Be @('BraveRewardsDisabled', 'DnsOverHttpsMode')
        $report.Entries.Kind | Should -Be @('DWord', 'String')
    }

    It 'discards partial doctor results and refuses a backup when a value cannot be read' {
        $key.Unreadable = 'DnsOverHttpsMode'
        $report = Get-PolicyReport -Target $target -ScopeName CurrentUser
        $report.CanRead | Should -BeFalse
        $report.ErrorMessage | Should -BeLike '*Access denied*'
        $report.Entries | Should -HaveCount 0
        { Get-PolicySnapshot -Target $target -PolicyNames BraveRewardsDisabled,DnsOverHttpsMode } |
            Should -Throw '*Could not back up policy*DnsOverHttpsMode*Access denied*'
    }

    It 'ignores absent values but surfaces a failure to remove a stored zero' {
        Mock Remove-ItemProperty { throw 'Removal denied' }
        Remove-PolicyValue -Target $target -Name BraveWalletDisabled
        Should -Invoke Remove-ItemProperty -Times 0 -Exactly
        { Remove-PolicyValue -Target $target -Name BraveRewardsDisabled } | Should -Throw 'Removal denied'
        Should -Invoke Remove-ItemProperty -Times 1 -Exactly -ParameterFilter {
            $LiteralPath -eq $target.Path -and $Name -eq 'BraveRewardsDisabled' -and $ErrorAction -eq 'Stop'
        }
    }
}

Describe 'Registry policy writes' {
    BeforeEach {
        $target = [pscustomobject]@{ Kind = 'Registry'; Path = (Join-Path $TestDrive 'Brave') }
        Mock New-Item { if ($Path -ne $target.Path) { throw "Unexpected registry path '$Path'." } }
        Mock New-ItemProperty {}
    }

    It 'creates a missing key and preserves the <Kind> registry type' -TestCases @(
        @{ Policy = 'BraveRewardsDisabled'; Kind = 'DWord'; InputValue = $false; Expected = 0 }
        @{ Policy = 'DnsOverHttpsMode'; Kind = 'String'; InputValue = 'automatic'; Expected = 'automatic' }
    ) {
        Set-PolicyValue -Target $target -Name $Policy -Definition ([pscustomobject]@{ type = $Kind; value = $InputValue })
        Should -Invoke New-Item -Times 1 -Exactly -ParameterFilter { $Path -eq $target.Path -and $Force }
        Should -Invoke New-ItemProperty -Times 1 -Exactly -ParameterFilter {
            $LiteralPath -eq $target.Path -and $Name -eq $Policy -and $PropertyType -eq $Kind -and
                $Value.GetType() -eq $Expected.GetType() -and $Value -ceq $Expected
        }
    }

    It 'refuses unsupported registry types without writing a value' {
        { Set-PolicyValue -Target $target -Name Probe -Definition ([pscustomobject]@{ type = 'Binary'; value = 0 }) } |
            Should -Throw '*Unsupported registry type*Binary*'
        Should -Invoke New-ItemProperty -Times 0 -Exactly
    }
}

Describe 'Managed policy files' {
    It 'handles a missing Linux policy file and a whitespace-only placeholder' {
        $target = [pscustomobject]@{ Kind = 'JsonFile'; Path = (Join-Path $TestDrive 'policies.json') }
        $report = Get-PolicyReport -Target $target
        $report.CanRead | Should -BeTrue
        $report.KeyExists | Should -BeFalse

        Set-Content -LiteralPath $target.Path -Value '   ' -Encoding UTF8
        Set-PolicyValue -Target $target -Name BraveRewardsDisabled -Definition ([pscustomobject]@{ type = 'DWord'; value = 1 })
        (Get-Content -LiteralPath $target.Path -Raw | ConvertFrom-Json).BraveRewardsDisabled | Should -BeTrue
    }

    It 'keeps booleans, large integers and real numbers distinct in a structured plist policy' {
        $policy = [pscustomobject]@{ Flags = @($true, $false); Limit = 2147483648L; Rate = 1.25 }
        $xml = ConvertTo-PlistDocument -Payload ([ordered]@{ Rules = $policy })
        $stored = ConvertFrom-PlistXml -Text $xml -Key Rules
        $stored.Flags | Should -Be @($true, $false)
        $stored.Limit | Should -BeOfType ([long])
        $stored.Limit | Should -Be $policy.Limit
        $stored.Rate | Should -BeOfType ([double])
        $stored.Rate | Should -Be $policy.Rate
    }

    It 'rejects ambiguous or unsupported plist values' {
        { ConvertFrom-PlistXml -Text '<plist><true/><false/></plist>' } | Should -Throw '*one value*'
        { ConvertFrom-PlistXml -Text '<plist><data>AA==</data></plist>' } | Should -Throw '*Unsupported plist value type*data*'
    }

    It 'discards partial results if reading the next plist policy throws' {
        $target = [pscustomobject]@{ Kind = 'MacOSPlist'; Path = (Join-Path $TestDrive 'Brave.plist') }
        $names = @('BraveRewardsDisabled', 'BraveWalletDisabled')
        Mock Get-PolicyValue {
            if ($Name -eq 'BraveWalletDisabled') { throw 'Read interrupted' }
            [pscustomobject]@{ Exists = $true; Value = 1; Kind = 'DWord'; ReadError = $false }
        }
        Get-PolicyValueMap -Target $target -PolicyNames $names | Should -BeNullOrEmpty
        { Get-PresentPolicyNames -Target $target -PolicyNames $names } | Should -Throw '*Could not read existing policies*Read interrupted*'
        $report = Get-PolicyReport -Target $target -ScopeName CurrentUser -PolicyNames $names
        $report.CanRead | Should -BeFalse
        $report.Entries | Should -HaveCount 0
        $report.ErrorMessage | Should -Be 'Read interrupted'
    }

    It 'refuses removal if the plist is unreadable' {
        $target = [pscustomobject]@{ Kind = 'MacOSPlist'; Path = (Join-Path $TestDrive 'Brave.plist') }
        Mock Get-PolicyValue { [pscustomobject]@{ ReadError = $true; ErrorMessage = 'Invalid plist' } }
        { Remove-PolicyValue -Target $target -Name BraveRewardsDisabled } | Should -Throw '*before removing it*Invalid plist*'
    }

    It 'fails verification if the removed policy is still present in the plist' {
        $target = [pscustomobject]@{ Kind = 'MacOSPlist'; Path = (Join-Path $TestDrive 'Brave.plist') }
        Mock Get-PolicyValue { [pscustomobject]@{ Exists = $true; ReadError = $false } }
        { Assert-MacOSPolicyWritten -Target $target -Name BraveRewardsDisabled -Removed } | Should -Throw '*still reports policy*after removing it*'
    }

    It 'keeps <Platform> policies export-only' -TestCases @(@{ Platform = 'Android' }, @{ Platform = 'iOS' }) {
        $target = Get-PolicyTarget -PlatformName $Platform
        (Get-PolicyValue -Target $target -Name BraveRewardsDisabled).Exists | Should -BeFalse
        { Set-PolicyValue -Target $target -Name BraveRewardsDisabled -Definition ([pscustomobject]@{ type = 'DWord'; value = 1 }) } |
            Should -Throw "$Platform policies are managed by MDM*"
    }
}

Describe 'Doctor feature status' {
    It 'counts invalid JSON as a mismatch, even when another policy matches' {
        $feature = [pscustomobject]@{ policies = @('AutofillSettings', 'BraveRewardsDisabled') }
        $definitions = @{
            AutofillSettings = @{ type = 'Json'; value = @() }
            BraveRewardsDisabled = @{ type = 'DWord'; value = 1 }
        }
        $entries = @{ AutofillSettings = @{ Value = '[invalid' } }
        Get-FeaturePolicyStatus -Feature $feature -PolicyEntries $entries -PolicyDefinitions $definitions | Should -Be 'Different'
        $entries.BraveRewardsDisabled = @{ Value = 1 }
        Get-FeaturePolicyStatus -Feature $feature -PolicyEntries $entries -PolicyDefinitions $definitions | Should -Be 'Partial'
    }
}
