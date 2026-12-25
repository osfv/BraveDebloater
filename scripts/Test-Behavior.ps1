#requires -Version 5.1
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'Invoke-BraveDebloat.ps1'
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('BraveDebloaterBehavior-{0}' -f [guid]::NewGuid().ToString('N'))

function Assert-TextContains {
    param(
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][string]$Expected,
        [Parameter(Mandatory = $true)][string]$Context
    )

    if (-not $Text.Contains($Expected)) {
        throw "$Context did not contain expected text: $Expected"
    }
}

function Assert-TextDoesNotContain {
    param(
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][string]$Unexpected,
        [Parameter(Mandatory = $true)][string]$Context
    )

    if ($Text.Contains($Unexpected)) {
        throw "$Context contained unexpected text: $Unexpected"
    }
}

try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

    $missingProfileRoot = Join-Path $tempRoot 'MissingProfileRoot'
    $listOutput = (& $scriptPath -Preset Core -List -IncludeProfilePreferences -ProfileRoot $missingProfileRoot *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $listOutput -Expected 'Profile preference patches' -Context '-List output'
    Assert-TextContains -Text $listOutput -Expected 'brave.new_tab_page.show_branded_background_image' -Context '-List output'
    Assert-TextContains -Text $listOutput -Expected 'brave.brave_ads.sponsored.enabled' -Context '-List output'
    Assert-TextDoesNotContain -Text $listOutput -Unexpected '[dry-run]' -Context '-List output'

    $featureOutput = (& $scriptPath -Preset Extreme -ListFeatures *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $featureOutput -Expected 'LeoAI' -Context '-ListFeatures output'
    Assert-TextContains -Text $featureOutput -Expected 'Brave Rewards' -Context '-ListFeatures output'

    $doctorBackupDirectory = Join-Path $tempRoot 'DoctorBackups'
    New-Item -ItemType Directory -Path $doctorBackupDirectory -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $doctorBackupDirectory 'BraveDebloater-20260101-010101-001.json') -Value '{}' -Encoding UTF8

    $doctorOutput = (& $scriptPath -Doctor -ProfileRoot $missingProfileRoot -BackupDirectory $doctorBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $doctorOutput -Expected 'Doctor report (read-only)' -Context '-Doctor output'
    Assert-TextContains -Text $doctorOutput -Expected 'LocalMachine policies' -Context '-Doctor output'
    # Linux exposes a single machine-wide managed policy file, so both scopes resolve to the
    # same path and the report lists it once. Platforms with a distinct user scope still show both.
    $isLinuxPlatform = $false
    $isLinuxVariable = Get-Variable -Name IsLinux -Scope Global -ErrorAction SilentlyContinue
    if ($isLinuxVariable -and $isLinuxVariable.Value) {
        $isLinuxPlatform = $true
    }
    if (-not $isLinuxPlatform) {
        Assert-TextContains -Text $doctorOutput -Expected 'CurrentUser policies' -Context '-Doctor output'
    }
    Assert-TextContains -Text $doctorOutput -Expected 'Feature status' -Context '-Doctor output'
    Assert-TextContains -Text $doctorOutput -Expected 'Backups: 1 found' -Context '-Doctor output'
    Assert-TextContains -Text $doctorOutput -Expected 'Profile root: missing' -Context '-Doctor output'
    Assert-TextDoesNotContain -Text $doctorOutput -Unexpected '[dry-run]' -Context '-Doctor output'
    Assert-TextDoesNotContain -Text $doctorOutput -Unexpected 'Would set' -Context '-Doctor output'

    Assert-TextContains -Text $doctorOutput -Expected 'DNS over HTTPS:' -Context '-Doctor output'

    $dnsDoctorDirectory = Join-Path $tempRoot 'DnsDoctor'
    New-Item -ItemType Directory -Path $dnsDoctorDirectory -Force | Out-Null
    $dnsDoctorWithoutPath = Join-Path $dnsDoctorDirectory 'without-policies.json'
    $dnsDoctorWithPath = Join-Path $dnsDoctorDirectory 'with-policies.json'
    $dnsDoctorModeOnlyPath = Join-Path $dnsDoctorDirectory 'mode-only.json'
    '{}' | Set-Content -LiteralPath $dnsDoctorWithoutPath -Encoding UTF8
    [ordered]@{
        DnsOverHttpsMode = 'secure'
        DnsOverHttpsTemplates = 'https://dns.quad9.net/dns-query'
    } | ConvertTo-Json | Set-Content -LiteralPath $dnsDoctorWithPath -Encoding UTF8
    [ordered]@{
        DnsOverHttpsMode = 'off'
    } | ConvertTo-Json | Set-Content -LiteralPath $dnsDoctorModeOnlyPath -Encoding UTF8

    $dnsDoctorWithoutOutput = (& $scriptPath -Doctor -Platform Linux -PolicyPath $dnsDoctorWithoutPath -ProfileRoot $missingProfileRoot -BackupDirectory $doctorBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsDoctorWithoutOutput -Expected 'DNS over HTTPS: not managed' -Context 'Doctor target without DNS policies'
    Assert-TextDoesNotContain -Text $dnsDoctorWithoutOutput -Unexpected 'CurrentUser' -Context 'Doctor report for the single Linux policy file'
    Assert-TextDoesNotContain -Text $dnsDoctorWithoutOutput -Unexpected 'Would set' -Context 'Doctor target without DNS policies'
    Assert-TextDoesNotContain -Text $dnsDoctorWithoutOutput -Unexpected '[dry-run]' -Context 'Doctor target without DNS policies'

    $dnsDoctorWithOutput = (& $scriptPath -Doctor -Platform Linux -PolicyPath $dnsDoctorWithPath -ProfileRoot $missingProfileRoot -BackupDirectory $doctorBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsDoctorWithOutput -Expected 'DNS over HTTPS: secure (https://dns.quad9.net/dns-query)' -Context 'Doctor target with DNS policies'
    Assert-TextDoesNotContain -Text $dnsDoctorWithOutput -Unexpected 'DNS over HTTPS: not managed' -Context 'Doctor target with DNS policies'
    Assert-TextDoesNotContain -Text $dnsDoctorWithOutput -Unexpected 'Would set' -Context 'Doctor target with DNS policies'
    $dnsDoctorWithJson = Get-Content -LiteralPath $dnsDoctorWithPath -Raw | ConvertFrom-Json
    if ([string]$dnsDoctorWithJson.DnsOverHttpsMode -ne 'secure' -or [string]$dnsDoctorWithJson.DnsOverHttpsTemplates -ne 'https://dns.quad9.net/dns-query') {
        throw 'Doctor read changed the DNS policy target.'
    }

    $dnsDoctorModeOnlyOutput = (& $scriptPath -Doctor -Platform Linux -PolicyPath $dnsDoctorModeOnlyPath -ProfileRoot $missingProfileRoot -BackupDirectory $doctorBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsDoctorModeOnlyOutput -Expected 'DNS over HTTPS: off' -Context 'Doctor target with DNS mode and no resolver'

    # Point the default Linux target at a fixture directory so Doctor exercises its normal discovery path.
    function Get-LinuxDirectoryDoctorOutput {
        param([string]$Directory)
        foreach ($module in @('Common', 'Manifest', 'PlatformPolicy', 'Backup', 'ProfilePreferences', 'Reports')) {
            . (Join-Path $root "src/$module.ps1")
        }
        function Get-PolicyTarget { return [pscustomobject]@{ Kind = 'JsonFile'; Path = (Join-Path $Directory 'BraveDebloater.json') } }
        $catalog = Get-JsonFileContent (Join-Path $root 'config/policies.json')
        Show-DoctorReport -Manifest $catalog -Features @($catalog.features) -PolicyDefinitions (Get-ManifestMap $catalog.policies) -ProfileRoot $missingProfileRoot -BackupDirectory $doctorBackupDirectory -PlatformName Linux *>&1 | Out-String -Width 4096
    }
    $linuxDirectory = Join-Path $tempRoot 'LinuxDoctorDirectory'
    [void][IO.Directory]::CreateDirectory($linuxDirectory)
    [IO.File]::WriteAllText((Join-Path $linuxDirectory 'BraveDebloater.json'), '{"BraveRewardsDisabled":false,"DnsOverHttpsMode":"off"}')
    $siblingFile = Join-Path $linuxDirectory 'z-company-policy'
    [IO.File]::WriteAllText($siblingFile, '{"BraveRewardsDisabled":true,"DnsOverHttpsMode":"secure","DnsOverHttpsTemplates":"https://example.test/dns-query","IPFSEnabled":false,"BraveShieldsDisabledForUrls":[]}')
    $linuxDoctor = Get-LinuxDirectoryDoctorOutput $linuxDirectory
    foreach ($expected in @('DNS over HTTPS: secure (https://example.test/dns-query)', "Obsolete leftover policies: detected in $siblingFile", "Safety issue: Protected policy 'BraveShieldsDisabledForUrls'")) {
        Assert-TextContains $linuxDoctor $expected 'Linux managed directory'
    }
    if ($linuxDoctor -notmatch '(?m)^Rewards\s+Applied\b') { throw 'Linux Doctor missed the later file overriding Rewards.' }
    $brokenFile = Join-Path $linuxDirectory '00-broken'
    [IO.File]::WriteAllText($brokenFile, '[{"invalidRoot":true}]')
    $partialDoctor = Get-LinuxDirectoryDoctorOutput $linuxDirectory
    foreach ($expected in @($brokenFile, 'Safety check incomplete:', "Safety issue: Protected policy 'BraveShieldsDisabledForUrls'", 'DNS over HTTPS: unknown (policy scan incomplete)')) {
        Assert-TextContains $partialDoctor $expected 'partial Linux managed directory'
    }
    Assert-TextContains $dnsDoctorWithoutOutput 'limits this report to' 'explicit Linux policy file'

    $doctorApplyBackupDirectory = Join-Path $tempRoot 'DoctorApplyBackups'
    $doctorApplyOutput = (& $scriptPath -Doctor -Apply -ProfileRoot $missingProfileRoot -BackupDirectory $doctorApplyBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $doctorApplyOutput -Expected '-Doctor is read-only. -Apply was ignored. No policy, backup, or profile files will be changed.' -Context '-Doctor -Apply output'
    Assert-TextContains -Text $doctorApplyOutput -Expected 'Doctor report (read-only)' -Context '-Doctor -Apply output'
    Assert-TextDoesNotContain -Text $doctorApplyOutput -Unexpected 'Backup written' -Context '-Doctor -Apply output'
    Assert-TextDoesNotContain -Text $doctorApplyOutput -Unexpected 'Would set' -Context '-Doctor -Apply output'
    if (Test-Path -LiteralPath $doctorApplyBackupDirectory) {
        throw '-Doctor -Apply created a backup directory.'
    }

    # macOS policies are read one name at a time, so -Doctor must also ask for obsolete and protected
    # names instead of reporting "no protected Brave policy names" without ever reading them.
    function Get-MacOSDoctorOutput {
        param([string]$TargetKind = 'MacOSDefaults', [switch]$ReadFailure, [switch]$EmptyDomain)
        foreach ($module in @('Common', 'Manifest', 'PlatformPolicy', 'Backup', 'ProfilePreferences', 'Reports')) {
            . (Join-Path $root "src/$module.ps1")
        }
        $doctorManifest = Get-JsonFileContent -Path (Join-Path $root 'config/policies.json')
        $macDomain = @{ BraveRewardsDisabled = $true; DnsOverHttpsMode = 'secure'; IPFSEnabled = $false; BraveShieldsDisabledForUrls = 'https://example.com' }
        function Get-PolicyValue {
            param($Target, [string]$Name)
            if ($Target.Kind -eq $TargetKind) {
                if ($ReadFailure -and $Name -eq 'BraveShieldsDisabledForUrls') {
                    return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $true; ErrorMessage = 'Injected policy read failure' }
                }
                if (-not $EmptyDomain -and $macDomain.ContainsKey($Name)) {
                    return [pscustomobject]@{ Exists = $true; Value = $macDomain[$Name]; Kind = 'String'; ReadError = $false }
                }
            }
            return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $false }
        }
        return (Show-DoctorReport -Manifest $doctorManifest -Features @($doctorManifest.features) -PolicyDefinitions (Get-ManifestMap -Object $doctorManifest.policies) -ProfileRoot $missingProfileRoot -BackupDirectory $doctorBackupDirectory -PlatformName macOS *>&1 | Out-String -Width 4096)
    }
    foreach ($targetKind in @('MacOSDefaults', 'MacOSPlist')) {
        $macDoctorOutput = Get-MacOSDoctorOutput -TargetKind $targetKind
        if ($targetKind -eq 'MacOSDefaults' -and ($macDoctorOutput -match '(?m)^Rewards\s+Applied' -or $macDoctorOutput -match 'DNS over HTTPS:.*secure')) {
            throw 'Doctor reported a mandatory-only policy from macOS user defaults as active.'
        }
        Assert-TextContains -Text $macDoctorOutput -Expected "Safety issue: Protected policy 'BraveShieldsDisabledForUrls' is present." -Context "macOS $targetKind -Doctor output"
        Assert-TextContains -Text $macDoctorOutput -Expected 'Obsolete leftover policies: detected' -Context "macOS $targetKind -Doctor output"
        if ($targetKind -eq 'MacOSPlist') {
            Assert-TextDoesNotContain -Text $macDoctorOutput -Unexpected 'Rerun with -Apply to remove them.' -Context 'macOS machine profile obsolete hint'
        }
        Assert-TextContains -Text $macDoctorOutput -Expected 'IPFSEnabled' -Context "macOS $targetKind -Doctor output"
        Assert-TextDoesNotContain -Text $macDoctorOutput -Unexpected 'Safety: no protected Brave policy names or unsafe values were detected.' -Context "macOS $targetKind -Doctor output"
        Assert-TextContains -Text $macDoctorOutput -Expected 'Other names, including pattern-only matches, were not checked.' -Context "macOS $targetKind scan limits"

        $failedDoctorOutput = Get-MacOSDoctorOutput -TargetKind $targetKind -ReadFailure
        Assert-TextContains -Text $failedDoctorOutput -Expected 'Safety check incomplete:' -Context "macOS $targetKind read failure"
        Assert-TextContains -Text $failedDoctorOutput -Expected 'Injected policy read failure' -Context "macOS $targetKind read failure"
        Assert-TextContains -Text $failedDoctorOutput -Expected 'Read failed' -Context "macOS $targetKind feature status"
        Assert-TextContains -Text $failedDoctorOutput -Expected 'IPFSEnabled' -Context "macOS $targetKind partial results"
        Assert-TextDoesNotContain -Text $failedDoctorOutput -Unexpected 'Safety: no protected Brave policy names or unsafe values were detected.' -Context "macOS $targetKind read failure"
    }
    $emptyMacDoctorOutput = Get-MacOSDoctorOutput -EmptyDomain
    Assert-TextContains -Text $emptyMacDoctorOutput -Expected 'Safety: no explicitly blocked names or unsafe values were found among the policies checked.' -Context 'macOS empty policy scan'
    Assert-TextContains -Text $emptyMacDoctorOutput -Expected 'Other names, including pattern-only matches, were not checked.' -Context 'macOS empty scan limits'
    Assert-TextContains -Text $emptyMacDoctorOutput -Expected 'Unknown Brave policies: not fully checked.' -Context 'macOS unknown policy coverage'

    # A User-level profile from an old export fills /Library/Managed Preferences/<user>/. macOS also copies
    # System profile values there, so -Doctor must report only values the machine-wide plist lacks.
    function Get-MacOSUserProfileDoctorOutput {
        param([hashtable]$UserValues = @{}, [hashtable]$MachineValues = @{}, [switch]$ReadFailure, [string]$PolicyPath)
        foreach ($module in @('Common', 'Manifest', 'PlatformPolicy', 'Backup', 'ProfilePreferences', 'Reports')) {
            . (Join-Path $root "src/$module.ps1")
        }
        $doctorManifest = Get-JsonFileContent -Path (Join-Path $root 'config/policies.json')
        $userProfilePath = Join-Path $tempRoot 'user-managed-preferences.plist'
        Set-Content -LiteralPath $userProfilePath -Value '' -Encoding ASCII
        function Get-MacOSUserProfilePolicyPath { return $userProfilePath }
        function Get-PolicyValue {
            param($Target, [string]$Name)
            $values = if ($Target.Path -eq $userProfilePath) { $UserValues } elseif ($Target.Kind -eq 'MacOSPlist') { $MachineValues } else { @{} }
            if ($ReadFailure -and $Target.Path -eq $userProfilePath) {
                return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $true; ErrorMessage = 'Injected profile read failure' }
            }
            if ($values.ContainsKey($Name)) {
                return [pscustomobject]@{ Exists = $true; Value = $values[$Name]; Kind = 'String'; ReadError = $false }
            }
            return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $false }
        }
        return (Show-DoctorReport -Manifest $doctorManifest -Features @($doctorManifest.features) -PolicyDefinitions (Get-ManifestMap -Object $doctorManifest.policies) -ProfileRoot $missingProfileRoot -BackupDirectory $doctorBackupDirectory -PlatformName macOS -PolicyPath $PolicyPath *>&1 | Out-String -Width 4096)
    }
    $userProfileValues = @{ BraveRewardsDisabled = 1; IPFSEnabled = $false; DnsOverHttpsMode = 'secure'; DnsOverHttpsTemplates = 'https://dns.quad9.net/dns-query' }
    $userProfileDoctor = Get-MacOSUserProfileDoctorOutput -UserValues $userProfileValues
    Assert-TextContains -Text $userProfileDoctor -Expected 'CurrentUser profile policies: found 4 value(s).' -Context 'macOS user profile -Doctor output'
    Assert-TextContains -Text $userProfileDoctor -Expected 'CurrentUser profile: a configuration profile installed for this user only sets 4 value(s)' -Context 'macOS user profile -Doctor output'
    Assert-TextContains -Text $userProfileDoctor -Expected 'CurrentUser profile secure (https://dns.quad9.net/dns-query)' -Context 'macOS user profile DNS status'
    Assert-TextContains -Text $userProfileDoctor -Expected 'Obsolete leftover policies: detected in a configuration profile, which -Apply cannot change.' -Context 'macOS user profile obsolete hint'
    Assert-TextDoesNotContain -Text $userProfileDoctor -Unexpected 'Rerun with -Apply to remove them.' -Context 'macOS user profile obsolete hint'
    Assert-TextDoesNotContain -Text $userProfileDoctor -Unexpected 'remove the old profile' -Context 'macOS profile replacement'
    if ($userProfileDoctor -notmatch '(?m)^Rewards\s+Applied\s+Not applied\b') {
        throw "macOS -Doctor did not count user profile values in the CurrentUser feature status: $userProfileDoctor"
    }

    # The System profile copy can list dictionary keys in another order than the machine-wide plist.
    $machineAutofill = [pscustomobject][ordered]@{ url_pattern = '*'; blocked_types = @('contact_info', 'payments') }
    $copiedAutofill = [pscustomobject][ordered]@{ blocked_types = @('contact_info', 'payments'); url_pattern = '*' }
    $machineCopyDoctor = Get-MacOSUserProfileDoctorOutput -UserValues @{ BraveRewardsDisabled = 1; AutofillSettings = @($copiedAutofill) } -MachineValues @{ BraveRewardsDisabled = 1; AutofillSettings = @($machineAutofill) }
    Assert-TextDoesNotContain -Text $machineCopyDoctor -Unexpected 'CurrentUser profile' -Context 'macOS System profile copy'
    Assert-TextContains -Text $machineCopyDoctor -Expected 'LocalMachine policies: found 2 value(s).' -Context 'macOS System profile copy'

    $policyPathDoctor = Get-MacOSUserProfileDoctorOutput -UserValues $userProfileValues -PolicyPath (Join-Path $tempRoot 'doctor-override.plist')
    Assert-TextDoesNotContain -Text $policyPathDoctor -Unexpected 'CurrentUser profile' -Context 'macOS -Doctor -PolicyPath'

    $failedProfileDoctor = Get-MacOSUserProfileDoctorOutput -UserValues $userProfileValues -ReadFailure
    Assert-TextContains -Text $failedProfileDoctor -Expected 'CurrentUser profile policies: could not be read' -Context 'macOS user profile read failure'
    Assert-TextContains -Text $failedProfileDoctor -Expected 'Safety check incomplete: CurrentUser profile' -Context 'macOS user profile read failure'
    if ($failedProfileDoctor -notmatch '(?m)^Rewards\s+Read failed\b') {
        throw "macOS -Doctor did not mark the CurrentUser feature status as unreadable: $failedProfileDoctor"
    }

    function Test-MissingMacOSReader {
        . (Join-Path $root 'src/Common.ps1')
        . (Join-Path $root 'src/PlatformPolicy.ps1')
        function Test-Path { param([string]$LiteralPath) return $false }
        foreach ($kind in @('MacOSDefaults', 'MacOSPlist')) {
            $report = Get-PolicyReport -Target ([pscustomobject]@{ Kind = $kind; Path = 'com.brave.Browser' }) -ScopeName CurrentUser -PolicyNames BraveShieldsDisabledForUrls
            if ($report.CanRead -or $report.ErrorMessage -notlike '*/usr/bin/*unavailable on this host*') {
                throw 'macOS policy inspection reported success without the native reader.'
            }
        }
    }
    Test-MissingMacOSReader

    $excludeOutput = (& $scriptPath -Preset Extreme -ExcludeFeature News,LeoAI -List *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $excludeOutput -Expected 'BraveRewardsDisabled' -Context '-ExcludeFeature output'
    Assert-TextDoesNotContain -Text $excludeOutput -Unexpected 'BraveNewsDisabled' -Context '-ExcludeFeature output'
    Assert-TextDoesNotContain -Text $excludeOutput -Unexpected 'BraveAIChatEnabled' -Context '-ExcludeFeature output'

    $includeOutput = (& $scriptPath -Preset Standard -IncludeFeature Translate -List *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $includeOutput -Expected 'TranslateEnabled' -Context '-IncludeFeature output'

    $onlyOutput = (& $scriptPath -OnlyFeature Rewards,Wallet -List *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $onlyOutput -Expected 'BraveRewardsDisabled' -Context '-OnlyFeature output'
    Assert-TextContains -Text $onlyOutput -Expected 'BraveWalletDisabled' -Context '-OnlyFeature output'
    Assert-TextDoesNotContain -Text $onlyOutput -Unexpected 'BraveVPNDisabled' -Context '-OnlyFeature output'
    Assert-TextDoesNotContain -Text $onlyOutput -Unexpected 'BraveAIChatEnabled' -Context '-OnlyFeature output'

    $extremeListOutput = (& $scriptPath -Preset Extreme -List *>&1 | Out-String -Width 4096)
    Assert-TextDoesNotContain -Text $extremeListOutput -Unexpected 'PrivacySandboxPromptEnabled' -Context 'Extreme -List output'
    Assert-TextDoesNotContain -Text $extremeListOutput -Unexpected 'PromotionalTabsEnabled' -Context 'Extreme -List output'
    Assert-TextDoesNotContain -Text $extremeListOutput -Unexpected 'IPFSEnabled' -Context 'Extreme -List output'

    $onlyPatchOutput = (& $scriptPath -OnlyFeature Rewards -List -IncludeProfilePreferences *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $onlyPatchOutput -Expected 'brave.rewards.enabled' -Context '-OnlyFeature profile patch output'
    Assert-TextDoesNotContain -Text $onlyPatchOutput -Unexpected 'brave.new_tab_page.show_branded_background_image' -Context '-OnlyFeature profile patch output'
    Assert-TextDoesNotContain -Text $onlyPatchOutput -Unexpected 'brave.wallet.show_wallet_icon_on_toolbar' -Context '-OnlyFeature profile patch output'

    & {
        $profileRoot = Join-Path $tempRoot 'profile-write-eligibility'
        $profile = New-Item -ItemType Directory -Path (Join-Path $profileRoot 'Default') -Force
        $preferences = Join-Path $profile.FullName 'Preferences'
        [IO.File]::WriteAllText($preferences, '{"brave":{"rewards":{"enabled":false}}}')
        $policy = Join-Path $tempRoot 'profile-write-eligibility.json'
        $run = @{ Platform = 'Linux'; PolicyPath = $policy; ProfileRoot = $profileRoot; IncludeProfilePreferences = $true; BackupDirectory = (Join-Path $tempRoot 'eligible-backups') }
        $state = @{ RootChecks = 0; BraveRunning = $false }
        function Deny-TestProfileWrite { $state.RootChecks++; throw 'Profile root refused.' }
        function Test-ProfileInUse { return $state.BraveRunning }
        Set-Alias -Name Assert-UnixProfileWriteRoot -Value Deny-TestProfileWrite
        Set-Alias -Name Test-BraveUsingProfileRoot -Value Test-ProfileInUse

        foreach ($apply in @($false, $true)) {
            & $scriptPath @run -OnlyFeature SearchSuggestions -Apply:$apply *> $null
            if ($state.RootChecks -ne 0 -or (Test-Path -LiteralPath $policy) -ne $apply) { throw 'A policy-only feature consulted the profile root or wrote during preview.' }
        }
        $values = [IO.File]::ReadAllText($policy) | ConvertFrom-Json
        if ($values.SearchSuggestEnabled -ne $false) { throw 'The policy-only feature was not applied.' }

        & $scriptPath @run -OnlyFeature Rewards -Apply *> $null
        if (([IO.File]::ReadAllText($policy) | ConvertFrom-Json).BraveRewardsDisabled -ne $true) { throw 'An already-matching preference blocked the policy write.' }
        [IO.File]::WriteAllText($preferences, '{"brave":{"rewards":{"enabled":true}}}')
        $state.BraveRunning = $true
        foreach ($apply in @($false, $true)) {
            $reportPath = Join-Path $tempRoot "running-profile-preflight-$apply.html"
            $output = & $scriptPath @run -OnlyFeature Rewards -Apply:$apply -ReportPath $reportPath -NoOpenReport *>&1 | Out-String -Width 4096
            Assert-TextContains -Text $output -Expected 'Brave is running, so profile preference cleanup was skipped. Close Brave' -Context 'running profile preflight warning'
            $report = [IO.File]::ReadAllText($reportPath)
            Assert-TextContains -Text $report -Expected 'Brave was running; close it and rerun.' -Context 'running profile preflight report reason'
            Assert-TextContains -Text $report -Expected 'Profile preferences: Skipped (' -Context 'running profile preflight report summary'
        }
        if (([IO.File]::ReadAllText($preferences) | ConvertFrom-Json).brave.rewards.enabled -ne $true) { throw 'A running profile was changed.' }

        $state.BraveRunning = $false
        $run.PolicyPath = Join-Path $tempRoot 'refused-preset-policy.json'
        foreach ($apply in @($false, $true)) {
            $failure = ''
            try { & $scriptPath @run -Preset Core -Apply:$apply *> $null }
            catch { $failure = $_.Exception.Message }
            if ($failure -cne 'Profile root refused.' -or (Test-Path -LiteralPath $run.PolicyPath)) { throw 'An eligible preset bypassed profile containment.' }
        }
    }

    $onlyDryRunOutput = (& $scriptPath -OnlyFeature Rewards *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $onlyDryRunOutput -Expected 'Preset: (none - OnlyFeature mode)' -Context '-OnlyFeature dry-run output'
    Assert-TextContains -Text $onlyDryRunOutput -Expected 'Custom features: Rewards' -Context '-OnlyFeature dry-run output'
    Assert-TextDoesNotContain -Text $onlyDryRunOutput -Unexpected 'Preset: Extreme' -Context '-OnlyFeature dry-run output'

    $targetUserSid = 'S-1-5-21-1000-2000-3000-1001'
    $targetUserPath = "Registry::HKEY_USERS\$targetUserSid\Software\Policies\BraveSoftware\Brave"
    $targetUserOutput = (& $scriptPath -Platform Windows -UserSid $targetUserSid -OnlyFeature Rewards -ProfileRoot $missingProfileRoot *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $targetUserOutput -Expected 'Scope: CurrentUser' -Context '-UserSid dry-run output'
    Assert-TextContains -Text $targetUserOutput -Expected $targetUserPath -Context '-UserSid dry-run output'
    Assert-TextContains -Text $targetUserOutput -Expected 'Dry-run mode. No policy, backup, or profile files will be changed.' -Context '-UserSid dry-run output'
    Assert-TextContains -Text $targetUserOutput -Expected 'Would set BraveRewardsDisabled' -Context '-UserSid dry-run output'

    $targetUserListModeCommands = @(
        { & $scriptPath -Platform Windows -UserSid $targetUserSid -List | Out-Null },
        { & $scriptPath -Platform Windows -UserSid $targetUserSid -ListFeatures | Out-Null },
        { & $scriptPath -Platform Windows -UserSid $targetUserSid -ListBackups | Out-Null }
    )
    foreach ($targetUserListModeCommand in $targetUserListModeCommands) {
        $targetUserListModeFailed = $false
        try {
            & $targetUserListModeCommand
        }
        catch {
            $targetUserListModeFailed = $_.Exception.Message -match 'cannot be combined with -List'
        }
        if (-not $targetUserListModeFailed) {
            throw '-UserSid did not reject a non-target-specific list mode.'
        }
    }

    $invalidUserSidFailed = $false
    try {
        & $scriptPath -Platform Windows -UserSid 'S-1-5-21-1000\Software' -OnlyFeature Rewards | Out-Null
    }
    catch {
        $invalidUserSidFailed = $_.Exception.Message -match 'Invalid user SID'
    }
    if (-not $invalidUserSidFailed) {
        throw '-UserSid did not reject a path-like value.'
    }

    $nonWindowsUserSidFailed = $false
    try {
        & $scriptPath -Platform Linux -UserSid $targetUserSid -OnlyFeature Rewards | Out-Null
    }
    catch {
        $nonWindowsUserSidFailed = $_.Exception.Message -match 'supported only for Windows registry policies'
    }
    if (-not $nonWindowsUserSidFailed) {
        throw '-UserSid did not reject a non-Windows target.'
    }

    $machineScopeUserSidFailed = $false
    try {
        & $scriptPath -Platform Windows -Scope LocalMachine -UserSid $targetUserSid -OnlyFeature Rewards | Out-Null
    }
    catch {
        $machineScopeUserSidFailed = $_.Exception.Message -match 'cannot be combined with -Scope LocalMachine'
    }
    if (-not $machineScopeUserSidFailed) {
        throw '-UserSid did not reject LocalMachine scope.'
    }

    $blankTargetProfileRootFailed = $false
    try {
        & $scriptPath -Platform Windows -UserSid $targetUserSid -IncludeProfilePreferences -ProfileRoot '' -OnlyFeature Rewards | Out-Null
    }
    catch {
        $blankTargetProfileRootFailed = $_.Exception.Message -match 'requires an explicit -ProfileRoot'
    }
    if (-not $blankTargetProfileRootFailed) {
        throw '-UserSid did not reject a blank profile root for profile cleanup.'
    }

    function Test-UnelevatedUserSidTarget {
        . (Join-Path $root 'src/PlatformPolicy.ps1')
        function Test-IsAdministrator { return $false }

        try {
            Get-PolicyTarget -PlatformName Windows -ScopeName CurrentUser -OverridePath '' -UserSid $targetUserSid -Apply | Out-Null
        }
        catch {
            return ($_.Exception.Message -match 'needs an elevated PowerShell session')
        }

        return $false
    }

    if (-not (Test-UnelevatedUserSidTarget)) {
        throw '-UserSid apply target construction did not require elevation.'
    }

    $blankOnlyFeatureFailed = $false
    try {
        & $scriptPath -OnlyFeature ' ' | Out-Null
    }
    catch {
        $blankOnlyFeatureFailed = $_.Exception.Message -match 'Specified -OnlyFeature contains only blank entries'
    }
    if (-not $blankOnlyFeatureFailed) {
        throw '-OnlyFeature did not reject blank-only input.'
    }

    $issueHint = 'Found a bug, or a Brave feature this misses? Report it at https://github.com/osfv/BraveDebloater/issues/new/choose'
    $issueErrorHint = 'This run stopped with an error. If the error message does not say how to fix it, report it at https://github.com/osfv/BraveDebloater/issues/new/choose'
    Assert-TextContains -Text $onlyDryRunOutput -Expected $issueHint -Context 'dry-run issue hint'

    $brokenInstallRoot = Join-Path $tempRoot 'BrokenInstall'
    New-Item -ItemType Directory -Path (Join-Path $brokenInstallRoot 'src') -Force | Out-Null
    Copy-Item -LiteralPath $scriptPath -Destination $brokenInstallRoot
    Copy-Item -LiteralPath (Join-Path $root 'src/Common.ps1') -Destination (Join-Path $brokenInstallRoot 'src')
    $hostPath = (Get-Process -Id $PID).Path
    $issueHintCases = @(
        @{ Context = 'run-body error'; Script = $scriptPath; Arguments = @('-Platform', 'Linux', '-UserSid', $targetUserSid, '-OnlyFeature', 'Rewards'); ExitCode = 1; Message = 'supported only for Windows registry policies'; Hint = $issueErrorHint; OtherHint = $issueHint }
        @{ Context = 'missing src file'; Script = (Join-Path $brokenInstallRoot 'Invoke-BraveDebloat.ps1'); Arguments = @('-Version'); ExitCode = 1; Message = 'Manifest.ps1'; Hint = $issueErrorHint; OtherHint = $issueHint }
        @{ Context = '-Version'; Script = $scriptPath; Arguments = @('-Version'); ExitCode = 0; Message = 'Policy template version:'; Hint = $issueHint; OtherHint = $issueErrorHint }
    )
    foreach ($case in $issueHintCases) {
        $ErrorActionPreference = 'Continue'
        try {
            $caseOutput = (& $hostPath -NoProfile -ExecutionPolicy Bypass -File $case.Script @($case.Arguments) 2>&1 | Out-String -Width 4096)
            $caseExitCode = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = 'Stop'
        }
        if ($caseExitCode -ne $case.ExitCode) {
            throw "$($case.Context) exited with $caseExitCode instead of $($case.ExitCode). Output: $caseOutput"
        }
        Assert-TextContains -Text $caseOutput -Expected $case.Hint -Context "$($case.Context) output"
        Assert-TextContains -Text $caseOutput -Expected $case.Message -Context "$($case.Context) output"
        Assert-TextDoesNotContain -Text $caseOutput -Unexpected $case.OtherHint -Context "$($case.Context) output"
    }

    $onlyConflictCommands = @(
        { & $scriptPath -OnlyFeature Rewards -ExcludeFeature Wallet -List | Out-Null },
        { & $scriptPath -OnlyFeature Rewards -IncludeFeature Wallet -List | Out-Null },
        { & $scriptPath -OnlyFeature Rewards -Customize -List | Out-Null }
    )
    foreach ($command in $onlyConflictCommands) {
        $onlyConflictFailed = $false
        try {
            & $command
        }
        catch {
            $onlyConflictFailed = $_.Exception.Message -match 'OnlyFeature cannot be combined'
        }
        if (-not $onlyConflictFailed) {
            throw '-OnlyFeature did not reject a conflicting custom feature switch.'
        }
    }

    # -Customize must stop with a clear message, not a null-method error, when no answer can be read
    # (stdin redirected or closed, for example in a scheduled task or CI).
    function Get-CustomizeWithoutInputMessage {
        . (Join-Path $root 'src/Common.ps1')
        . (Join-Path $root 'src/Manifest.ps1')
        function Read-Host { return $null }
        try {
            Read-FeatureChoice -Feature ([pscustomobject]@{ label = 'Brave Rewards' }) -Default $true | Out-Null
        }
        catch {
            return $_.Exception.Message
        }
        return ''
    }
    $customizeWithoutInputMessage = Get-CustomizeWithoutInputMessage
    if ($customizeWithoutInputMessage -notlike '-Customize needs an answer for each feature*No changes were made.') {
        throw "-Customize without input did not explain how to continue: $customizeWithoutInputMessage"
    }

    function Test-CustomizeAnswers {
        . (Join-Path $root 'src/Manifest.ps1')
        foreach ($case in @(
            @{ Answers = @(''); Default = $true; Expected = $true },
            @{ Answers = @('   '); Default = $false; Expected = $false },
            @{ Answers = @(' YES '); Default = $false; Expected = $true },
            @{ Answers = @(' no '); Default = $true; Expected = $false },
            @{ Answers = @('invalid', 'n'); Default = $true; Expected = $false }
        )) {
            $answers = New-Object System.Collections.Generic.Queue[string]
            foreach ($answer in $case.Answers) { $answers.Enqueue($answer) }
            function Read-Host { return $answers.Dequeue() }
            $choice = Read-FeatureChoice -Feature ([pscustomobject]@{ label = 'Brave Rewards' }) -Default $case.Default
            if ($choice -isnot [bool] -or $choice -ne $case.Expected -or $answers.Count -ne 0) {
                throw '-Customize did not honor a supplied answer or its blank-answer default.'
            }
        }
    }
    Test-CustomizeAnswers *> $null

    $filteredPatchOutput = (& $scriptPath -Preset Extreme -ExcludeFeature News,Rewards,Wallet -List -IncludeProfilePreferences *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $filteredPatchOutput -Expected 'brave.new_tab_page.show_branded_background_image' -Context 'filtered profile patch output'
    Assert-TextDoesNotContain -Text $filteredPatchOutput -Unexpected 'brave.today.should_show_toolbar_button' -Context 'filtered profile patch output'
    Assert-TextDoesNotContain -Text $filteredPatchOutput -Unexpected 'brave.rewards.enabled' -Context 'filtered profile patch output'
    Assert-TextDoesNotContain -Text $filteredPatchOutput -Unexpected 'brave.wallet.show_wallet_icon_on_toolbar' -Context 'filtered profile patch output'

    $whatIfBackupDirectory = Join-Path $tempRoot 'WhatIfBackups'
    $whatIfOutput = (& $scriptPath -Preset Core -Apply -WhatIf -BackupDirectory $whatIfBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $whatIfOutput -Expected 'WhatIf mode. No policy, backup, or profile files will be changed.' -Context '-WhatIf output'
    Assert-TextDoesNotContain -Text $whatIfOutput -Unexpected 'Backup written' -Context '-WhatIf output'
    Assert-TextDoesNotContain -Text $whatIfOutput -Unexpected 'Done. Restart Brave' -Context '-WhatIf output'
    Assert-TextDoesNotContain -Text $whatIfOutput -Unexpected 'starring it on GitHub' -Context '-WhatIf output'
    if (Test-Path -LiteralPath $whatIfBackupDirectory) {
        throw '-WhatIf created a backup directory.'
    }

    $channelOutput = (& $scriptPath -Preset Core -Channel Beta -ProfileRoot '' *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $channelOutput -Expected 'Channel: Beta' -Context '-Channel Beta output'

    $retentionDirectory = Join-Path $tempRoot 'RetentionBackups'
    New-Item -ItemType Directory -Path $retentionDirectory -Force | Out-Null
    $oldBackup = Join-Path $retentionDirectory 'BraveDebloater-20240101-010101-001.json'
    $newBackup = Join-Path $retentionDirectory 'BraveDebloater-20260101-010101-001.json'
    Set-Content -LiteralPath $oldBackup -Value '{}' -Encoding UTF8
    Set-Content -LiteralPath $newBackup -Value '{}' -Encoding UTF8
    (Get-Item -LiteralPath $oldBackup).LastWriteTime = (Get-Date).AddDays(-60)
    (Get-Item -LiteralPath $newBackup).LastWriteTime = Get-Date

    $listBackupsOutput = (& $scriptPath -BackupDirectory $retentionDirectory -ListBackups *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $listBackupsOutput -Expected 'Backups: 2 found' -Context '-ListBackups output'
    Assert-TextDoesNotContain -Text $listBackupsOutput -Unexpected 'Backup cleanup: nothing to remove.' -Context '-ListBackups output'

    $retentionPreview = (& $scriptPath -BackupDirectory $retentionDirectory -PruneBackupsOlderThanDays 30 *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $retentionPreview -Expected 'Would remove backup BraveDebloater-20240101-010101-001.json' -Context 'backup retention preview'
    if (-not (Test-Path -LiteralPath $oldBackup)) {
        throw 'Backup retention preview deleted a backup.'
    }

    $retentionApply = (& $scriptPath -BackupDirectory $retentionDirectory -KeepLatestBackups 1 -Apply *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $retentionApply -Expected 'Removed backup BraveDebloater-20240101-010101-001.json.' -Context 'backup retention apply'
    if (Test-Path -LiteralPath $oldBackup) {
        throw 'Backup retention apply did not remove the old backup.'
    }

    $tamperedBackup = Join-Path $tempRoot 'tampered-backup.json'
    [ordered]@{
        schemaVersion = 1
        registryPath = 'Registry::HKEY_CURRENT_USER\Software\Policies\Microsoft\Windows'
        policies = @()
        profileFiles = @()
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $tamperedBackup -Encoding UTF8

    $failedAsExpected = $false
    try {
        & $scriptPath -UndoFromBackup $tamperedBackup | Out-Null
    }
    catch {
        $failedAsExpected = $_.Exception.Message -match 'untrusted registry path'
    }
    if (-not $failedAsExpected) {
        throw 'Tampered backup did not fail with the expected restore validation error.'
    }

    $validBackup = Join-Path $tempRoot 'valid-backup.json'
    [ordered]@{
        schemaVersion = 1
        registryPath = 'Registry::HKEY_CURRENT_USER\Software\Policies\BraveSoftware\Brave'
        policies = @(
            [ordered]@{
                name = 'BraveRewardsDisabled'
                existed = $false
                value = $null
                kind = $null
            }
        )
        profileFiles = @()
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $validBackup -Encoding UTF8

    $restoreOutput = (& $scriptPath -UndoFromBackup $validBackup *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $restoreOutput -Expected 'Would remove BraveRewardsDisabled' -Context 'restore dry-run output'

    $targetUserBackup = Join-Path $tempRoot 'target-user-backup.json'
    [ordered]@{
        schemaVersion = 1
        registryPath = $targetUserPath
        policies = @(
            [ordered]@{
                name = 'BraveRewardsDisabled'
                existed = $false
                value = $null
                kind = $null
            }
        )
        profileFiles = @()
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $targetUserBackup -Encoding UTF8

    $targetUserRestoreRejected = $false
    try {
        & $scriptPath -Platform Windows -ProfileRoot $missingProfileRoot -UndoFromBackup $targetUserBackup | Out-Null
    }
    catch {
        $targetUserRestoreRejected = $_.Exception.Message -match 'untrusted registry path'
    }
    if (-not $targetUserRestoreRejected) {
        throw 'Target-user backup restore did not require the matching -UserSid.'
    }

    $targetUserRestoreOutput = (& $scriptPath -Platform Windows -UserSid $targetUserSid -ProfileRoot $missingProfileRoot -UndoFromBackup $targetUserBackup *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $targetUserRestoreOutput -Expected 'Would remove BraveRewardsDisabled' -Context 'target-user restore dry-run output'

    $unsafeTargetUserBackup = Join-Path $tempRoot 'unsafe-target-user-backup.json'
    [ordered]@{
        schemaVersion = 1
        registryPath = "Registry::HKEY_USERS\$targetUserSid\Software\Microsoft"
        policies = @()
        profileFiles = @()
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $unsafeTargetUserBackup -Encoding UTF8

    $unsafeTargetUserRestoreRejected = $false
    try {
        & $scriptPath -Platform Windows -ProfileRoot $missingProfileRoot -PolicyPath "Registry::HKEY_USERS\$targetUserSid\Software\Microsoft" -UndoFromBackup $unsafeTargetUserBackup | Out-Null
    }
    catch {
        $unsafeTargetUserRestoreRejected = $_.Exception.Message -match 'untrusted registry path'
    }
    if (-not $unsafeTargetUserRestoreRejected) {
        throw 'Target-user restore accepted a path outside the exact Brave policy suffix.'
    }

    $policyPathTargetUserRestoreRejected = $false
    try {
        & $scriptPath -Platform Windows -ProfileRoot $missingProfileRoot -PolicyPath $targetUserPath -UndoFromBackup $targetUserBackup | Out-Null
    }
    catch {
        $policyPathTargetUserRestoreRejected = $_.Exception.Message -match 'untrusted registry path'
    }
    if (-not $policyPathTargetUserRestoreRejected) {
        throw '-PolicyPath authorized a target-user restore without the matching -UserSid.'
    }

    $mixedProfileRoot = Join-Path $tempRoot 'MixedProfileRoot'
    $invalidProfileDirectory = Join-Path $mixedProfileRoot 'Default'
    $emptyProfileDirectory = Join-Path $mixedProfileRoot 'Profile 1'
    $validProfileDirectory = Join-Path $mixedProfileRoot 'Profile 2'
    New-Item -ItemType Directory -Path $invalidProfileDirectory -Force | Out-Null
    New-Item -ItemType Directory -Path $emptyProfileDirectory -Force | Out-Null
    New-Item -ItemType Directory -Path $validProfileDirectory -Force | Out-Null
    $invalidPreferences = Join-Path $invalidProfileDirectory 'Preferences'
    $emptyPreferences = Join-Path $emptyProfileDirectory 'Preferences'
    $validPreferences = Join-Path $validProfileDirectory 'Preferences'
    Set-Content -LiteralPath $invalidPreferences -Value '{ this is not valid json' -Encoding UTF8 -NoNewline
    Set-Content -LiteralPath $emptyPreferences -Value '' -Encoding UTF8 -NoNewline
    Set-Content -LiteralPath $validPreferences -Value '{}' -Encoding UTF8 -NoNewline

    $invalidJsonOutput = (& $scriptPath -Preset Core -IncludeProfilePreferences -ProfileRoot $mixedProfileRoot *>&1 | Out-String -Width 4096)
    $skipCount = ([regex]::Matches($invalidJsonOutput, 'Skipping invalid profile Preferences file')).Count
    if ($skipCount -ne 2) {
        throw "Expected 2 skipped profile Preferences files, found $skipCount."
    }
    # A fresh profile gets the preference current Brave reads, not the one Brave deletes on launch.
    Assert-TextContains -Text $invalidJsonOutput -Expected 'Would create brave.brave_ads.sponsored.enabled' -Context 'valid Preferences dry-run output'
    Assert-TextDoesNotContain -Text $invalidJsonOutput -Unexpected 'brave.new_tab_page.show_branded_background_image' -Context 'valid Preferences dry-run output'
    Assert-TextContains -Text $invalidJsonOutput -Expected 'Dry-run complete.' -Context 'invalid Preferences dry-run output'

    $invalidJsonContentBefore = Get-Content -LiteralPath $invalidPreferences -Raw
    if ($invalidJsonContentBefore -ne '{ this is not valid json') {
        throw 'Dry-run modified an invalid profile Preferences file.'
    }

    $linuxPolicyPath = Join-Path $tempRoot 'BraveDebloater-linux-policy.json'
    $linuxBackupDirectory = Join-Path $tempRoot 'LinuxBackups'
    $linuxApplyOutput = (& $scriptPath -Platform Linux -PolicyPath $linuxPolicyPath -OnlyFeature Rewards -Apply -BackupDirectory $linuxBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $linuxApplyOutput -Expected 'Platform: Linux' -Context 'Linux policy apply output'
    Assert-TextContains -Text $linuxApplyOutput -Expected 'Backup written' -Context 'Linux policy apply output'
    Assert-TextContains -Text $linuxApplyOutput -Expected 'Set BraveRewardsDisabled.' -Context 'Linux policy apply output'
    Assert-TextContains -Text $linuxApplyOutput -Expected 'Show support by starring it on GitHub :) https://github.com/osfv/BraveDebloater' -Context 'Linux policy apply output'
    if (-not (Test-Path -LiteralPath $linuxPolicyPath)) {
        throw 'Linux policy apply did not create the policy JSON file.'
    }
    if (@(Get-ChildItem -LiteralPath $linuxBackupDirectory -Filter 'BraveDebloater-*.json').Count -ne 1) {
        throw 'Linux policy apply did not create exactly one backup.'
    }
    $linuxPolicyJson = Get-Content -LiteralPath $linuxPolicyPath -Raw | ConvertFrom-Json
    if ($linuxPolicyJson.BraveRewardsDisabled -isnot [bool] -or -not $linuxPolicyJson.BraveRewardsDisabled) {
        throw 'Linux policy apply did not write BraveRewardsDisabled = true.'
    }
    Assert-TextDoesNotContain -Text $linuxApplyOutput -Unexpected 'obsolete' -Context 'Linux policy apply output'
    $linuxBackup = @(Get-ChildItem -LiteralPath $linuxBackupDirectory -Filter 'BraveDebloater-*.json')[0].FullName
    $linuxHint = [regex]::Match($linuxApplyOutput, 'To undo this run, rerun BraveDebloater with: (.+) -Apply').Groups[1].Value
    Assert-TextContains -Text $linuxHint -Expected '-PolicyPath ' -Context 'Linux policy apply undo hint'
    Assert-TextDoesNotContain -Text $linuxHint -Unexpected '-ProfileRoot' -Context 'Linux policy apply undo hint'
    $linuxHintRestoreOutput = (Invoke-Expression "& `$scriptPath $linuxHint" *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $linuxHintRestoreOutput -Expected 'Would remove BraveRewardsDisabled' -Context 'pasted Linux policy undo hint'

    # The printed undo arguments must survive being pasted into PowerShell, even with $, quotes, and backticks in paths.
    $quotedUndoRoot = Join-Path $tempRoot 'Undo $HOME ''quoted'' `n'
    $quotedPolicyPath = Join-Path $quotedUndoRoot 'policy.json'
    $quotedApplyOutput = (& $scriptPath -Platform Linux -PolicyPath $quotedPolicyPath -OnlyFeature Rewards -BackupDirectory (Join-Path $quotedUndoRoot 'backups') -Apply *>&1 | Out-String -Width 4096)
    $quotedHint = [regex]::Match($quotedApplyOutput, 'rerun BraveDebloater with: (.+) -Apply').Groups[1].Value
    $quotedRestoreOutput = (Invoke-Expression "& `$scriptPath $quotedHint" *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $quotedRestoreOutput -Expected 'Would remove BraveRewardsDisabled' -Context 'pasted undo hint with special characters'

    # Through BraveDebloat.exe the hint is meant for cmd.exe, which only understands double quotes.
    $launcherUndoRoot = Join-Path $tempRoot 'Launcher Undo'
    $launcherPolicyPath = Join-Path $launcherUndoRoot 'policy.json'
    $env:BRAVEDEBLOATER_LAUNCHER = '1'
    try {
        $launcherApplyOutput = (& $scriptPath -Platform Linux -PolicyPath $launcherPolicyPath -OnlyFeature Rewards -BackupDirectory (Join-Path $launcherUndoRoot 'backups') -Apply *>&1 | Out-String -Width 4096)
    }
    finally {
        Remove-Item -LiteralPath Env:BRAVEDEBLOATER_LAUNCHER
    }
    Assert-TextContains -Text $launcherApplyOutput -Expected "-PolicyPath `"$launcherPolicyPath`" -Apply" -Context 'launcher undo hint'

    # No quoting is safe in both cmd.exe and PowerShell for %NAME%, !NAME!, $, or backticks, so the launcher
    # hint lists the values instead of printing a command that would change the path when pasted.
    foreach ($unsafeName in @('Launcher %TEMP%', 'Launcher !TEMP!', 'Launcher $HOME')) {
        $unsafeRoot = Join-Path $tempRoot $unsafeName
        $env:BRAVEDEBLOATER_LAUNCHER = '1'
        try {
            $unsafeOutput = (& $scriptPath -Platform Linux -PolicyPath (Join-Path $unsafeRoot 'policy.json') -OnlyFeature Rewards -BackupDirectory (Join-Path $unsafeRoot 'backups') -Apply *>&1 | Out-String -Width 4096)
        }
        finally {
            Remove-Item -LiteralPath Env:BRAVEDEBLOATER_LAUNCHER
        }
        Assert-TextContains -Text $unsafeOutput -Expected 'Quote each path for your shell yourself' -Context "launcher undo hint for '$unsafeName'"
        Assert-TextContains -Text $unsafeOutput -Expected "-PolicyPath = $(Join-Path $unsafeRoot 'policy.json')" -Context "launcher undo hint for '$unsafeName'"
        Assert-TextDoesNotContain -Text $unsafeOutput -Unexpected 'rerun BraveDebloater with: ' -Context "launcher undo hint for '$unsafeName'"
    }

    $linuxListBackupsOutput = (& $scriptPath -ListBackups -BackupDirectory $linuxBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $linuxListBackupsOutput -Expected "- 1 policy value(s), 0 profile file(s), target $linuxPolicyPath" -Context '-ListBackups backup details'
    Assert-TextContains -Text $listBackupsOutput -Expected "- not restorable: Backup is missing required property 'schemaVersion'." -Context '-ListBackups placeholder backup details'
    $unmanagedBackupDirectory = Join-Path $tempRoot 'UnmanagedPolicyBackups'
    New-Item -ItemType Directory -Path $unmanagedBackupDirectory -Force | Out-Null
    [ordered]@{
        schemaVersion = 1
        registryPath = 'Registry::HKEY_CURRENT_USER\Software\Policies\BraveSoftware\Brave'
        policies = @([ordered]@{ name = 'NotABravePolicy'; existed = $false; value = $null; kind = $null })
        profileFiles = @()
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $unmanagedBackupDirectory 'BraveDebloater-20260101-010101-001.json') -Encoding UTF8
    $unmanagedListOutput = (& $scriptPath -ListBackups -BackupDirectory $unmanagedBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $unmanagedListOutput -Expected "- not restorable: Backup policy 'NotABravePolicy' is not managed by this manifest." -Context '-ListBackups unrestorable backup details'

    $latestRestoreOutput = (& $scriptPath -UndoFromBackup Latest -BackupDirectory $linuxBackupDirectory -PolicyPath $linuxPolicyPath *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $latestRestoreOutput -Expected "Latest backup: $linuxBackup" -Context '-UndoFromBackup Latest output'
    Assert-TextContains -Text $latestRestoreOutput -Expected 'Would remove BraveRewardsDisabled' -Context '-UndoFromBackup Latest output'
    $latestMissingMessage = ''
    try {
        & $scriptPath -UndoFromBackup Latest -BackupDirectory (Join-Path $tempRoot 'NoBackupsHere') | Out-Null
    }
    catch {
        $latestMissingMessage = $_.Exception.Message
    }
    Assert-TextContains -Text $latestMissingMessage -Expected 'No backups found in' -Context '-UndoFromBackup Latest without backups'

    $leftoverPolicyPath = Join-Path $tempRoot 'leftover-obsolete-policy.json'
    $leftoverBackupDirectory = Join-Path $tempRoot 'LeftoverBackups'
    [ordered]@{
        PrivacySandboxPromptEnabled = $false
        PromotionalTabsEnabled = $false
    } | ConvertTo-Json | Set-Content -LiteralPath $leftoverPolicyPath -Encoding UTF8

    $leftoverDoctorOutput = (& $scriptPath -Doctor -Platform Linux -PolicyPath $leftoverPolicyPath -ProfileRoot $missingProfileRoot -BackupDirectory $leftoverBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $leftoverDoctorOutput -Expected 'Obsolete leftover policies: detected. Rerun with -Apply to remove them.' -Context 'Doctor obsolete leftover output'
    Assert-TextContains -Text $leftoverDoctorOutput -Expected 'PrivacySandboxPromptEnabled' -Context 'Doctor obsolete leftover output'
    Assert-TextContains -Text $leftoverDoctorOutput -Expected 'PromotionalTabsEnabled' -Context 'Doctor obsolete leftover output'

    $leftoverDryRunOutput = (& $scriptPath -Platform Linux -PolicyPath $leftoverPolicyPath -OnlyFeature Rewards -BackupDirectory $leftoverBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $leftoverDryRunOutput -Expected 'Would remove PrivacySandboxPromptEnabled because Brave marks it obsolete.' -Context 'obsolete leftover dry-run output'
    Assert-TextContains -Text $leftoverDryRunOutput -Expected 'Would remove PromotionalTabsEnabled because Brave marks it obsolete.' -Context 'obsolete leftover dry-run output'
    Assert-TextContains -Text $leftoverDryRunOutput -Expected '2 obsolete leftover(s) to remove' -Context 'obsolete leftover dry-run output'
    $leftoverDryRunJson = Get-Content -LiteralPath $leftoverPolicyPath -Raw | ConvertFrom-Json
    if ($null -eq $leftoverDryRunJson.PSObject.Properties['PrivacySandboxPromptEnabled'] -or $null -eq $leftoverDryRunJson.PSObject.Properties['PromotionalTabsEnabled']) {
        throw 'Dry-run removed leftover obsolete policies.'
    }

    $leftoverApplyOutput = (& $scriptPath -Platform Linux -PolicyPath $leftoverPolicyPath -OnlyFeature Rewards -Apply -BackupDirectory $leftoverBackupDirectory *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $leftoverApplyOutput -Expected 'Removed obsolete PrivacySandboxPromptEnabled.' -Context 'obsolete leftover apply output'
    Assert-TextContains -Text $leftoverApplyOutput -Expected 'Removed obsolete PromotionalTabsEnabled.' -Context 'obsolete leftover apply output'
    Assert-TextContains -Text $leftoverApplyOutput -Expected 'Removed 2 obsolete leftover(s).' -Context 'obsolete leftover apply output'
    $leftoverApplyJson = Get-Content -LiteralPath $leftoverPolicyPath -Raw | ConvertFrom-Json
    if ($null -ne $leftoverApplyJson.PSObject.Properties['PrivacySandboxPromptEnabled']) {
        throw 'Linux policy apply left PrivacySandboxPromptEnabled in place.'
    }
    if ($null -ne $leftoverApplyJson.PSObject.Properties['PromotionalTabsEnabled']) {
        throw 'Linux policy apply left PromotionalTabsEnabled in place.'
    }
    if ($leftoverApplyJson.BraveRewardsDisabled -isnot [bool] -or -not $leftoverApplyJson.BraveRewardsDisabled) {
        throw 'Linux leftover apply did not write BraveRewardsDisabled = true.'
    }
    $leftoverBackups = @(Get-ChildItem -LiteralPath $leftoverBackupDirectory -Filter 'BraveDebloater-*.json')
    if ($leftoverBackups.Count -ne 1) {
        throw "Linux leftover apply did not create exactly one backup, found $($leftoverBackups.Count)."
    }
    $leftoverBackup = Get-Content -LiteralPath $leftoverBackups[0].FullName -Raw | ConvertFrom-Json
    $leftoverBackupNames = @($leftoverBackup.policies | ForEach-Object { [string]$_.name })
    if ($leftoverBackupNames -notcontains 'PrivacySandboxPromptEnabled' -or $leftoverBackupNames -notcontains 'PromotionalTabsEnabled') {
        throw 'Linux leftover backup did not snapshot the obsolete policies.'
    }

    $leftoverRestoreOutput = (& $scriptPath -UndoFromBackup $leftoverBackups[0].FullName -PolicyPath $leftoverPolicyPath *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $leftoverRestoreOutput -Expected 'Would restore PrivacySandboxPromptEnabled' -Context 'obsolete leftover restore dry-run output'
    Assert-TextContains -Text $leftoverRestoreOutput -Expected 'Would restore PromotionalTabsEnabled' -Context 'obsolete leftover restore dry-run output'

    $oldDeprecatedBackup = Join-Path $tempRoot 'old-deprecated-backup.json'
    [ordered]@{
        schemaVersion = 1
        platform = 'Linux'
        policyKind = 'JsonFile'
        registryPath = $leftoverPolicyPath
        policies = @(
            [ordered]@{
                name = 'PrivacySandboxPromptEnabled'
                existed = $true
                value = 0
                kind = 'DWord'
            }
        )
        profileFiles = @()
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $oldDeprecatedBackup -Encoding UTF8
    $oldDeprecatedRestoreOutput = (& $scriptPath -UndoFromBackup $oldDeprecatedBackup -PolicyPath $leftoverPolicyPath *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $oldDeprecatedRestoreOutput -Expected 'Would restore PrivacySandboxPromptEnabled' -Context 'old deprecated backup restore dry-run output'

    $malformedPolicyPath = Join-Path $tempRoot 'malformed-linux-policy.json'
    $malformedPolicyContent = '{ this is not valid json'
    Set-Content -LiteralPath $malformedPolicyPath -Value $malformedPolicyContent -Encoding UTF8 -NoNewline
    $malformedDryRunOutput = (& $scriptPath -Platform Linux -PolicyPath $malformedPolicyPath -OnlyFeature Rewards *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $malformedDryRunOutput -Expected 'Would set BraveRewardsDisabled' -Context 'malformed Linux policy dry-run output'
    Assert-TextContains -Text $malformedDryRunOutput -Expected 'leftover obsolete policies were not checked' -Context 'malformed Linux policy dry-run output'
    Assert-TextContains -Text $malformedDryRunOutput -Expected 'Dry-run complete.' -Context 'malformed Linux policy dry-run output'
    Assert-TextDoesNotContain -Text $malformedDryRunOutput -Unexpected 'Would remove PrivacySandboxPromptEnabled' -Context 'malformed Linux policy dry-run output'
    $malformedAfterDryRun = Get-Content -LiteralPath $malformedPolicyPath -Raw
    if ($malformedAfterDryRun -ne $malformedPolicyContent) {
        throw 'Dry-run modified a malformed Linux policy JSON file.'
    }
    $malformedWhatIfOutput = (& $scriptPath -Platform Linux -PolicyPath $malformedPolicyPath -OnlyFeature Rewards -Apply -WhatIf *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $malformedWhatIfOutput -Expected 'Would set BraveRewardsDisabled' -Context 'malformed Linux policy WhatIf output'
    Assert-TextContains -Text $malformedWhatIfOutput -Expected 'WhatIf complete.' -Context 'malformed Linux policy WhatIf output'
    $malformedAfterWhatIf = Get-Content -LiteralPath $malformedPolicyPath -Raw
    if ($malformedAfterWhatIf -ne $malformedPolicyContent) {
        throw 'WhatIf modified a malformed Linux policy JSON file.'
    }
    $malformedApplyBackupDirectory = Join-Path $tempRoot 'MalformedApplyBackups'
    $malformedApplyFailed = $false
    try {
        & $scriptPath -Platform Linux -PolicyPath $malformedPolicyPath -OnlyFeature Rewards -Apply -BackupDirectory $malformedApplyBackupDirectory *>&1 | Out-Null
    }
    catch {
        $malformedApplyFailed = $true
    }
    if (-not $malformedApplyFailed) {
        throw 'Apply did not fail on malformed Linux policy JSON.'
    }
    if ((Test-Path -LiteralPath $malformedApplyBackupDirectory) -and (@(Get-ChildItem -LiteralPath $malformedApplyBackupDirectory -Filter 'BraveDebloater-*.json').Count -gt 0)) {
        throw 'Apply wrote a backup before failing on malformed Linux policy JSON.'
    }
    $malformedAfterApply = Get-Content -LiteralPath $malformedPolicyPath -Raw
    if ($malformedAfterApply -ne $malformedPolicyContent) {
        throw 'Apply modified a malformed Linux policy JSON file.'
    }

    $customLinuxBackup = Join-Path $tempRoot 'custom-linux-backup.json'
    [ordered]@{
        schemaVersion = 1
        platform = 'Linux'
        policyKind = 'JsonFile'
        registryPath = $linuxPolicyPath
        policies = @(
            [ordered]@{
                name = 'BraveRewardsDisabled'
                existed = $false
                value = $null
                kind = $null
            }
        )
        profileFiles = @()
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $customLinuxBackup -Encoding UTF8

    $customRestoreRejected = $false
    try {
        & $scriptPath -UndoFromBackup $customLinuxBackup | Out-Null
    }
    catch {
        $customRestoreRejected = $_.Exception.Message -match 'untrusted registry path'
    }
    if (-not $customRestoreRejected) {
        throw 'Custom Linux backup restore did not require the matching -PolicyPath.'
    }

    $customRestoreOutput = (& $scriptPath -UndoFromBackup $customLinuxBackup -PolicyPath $linuxPolicyPath *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $customRestoreOutput -Expected 'Would remove BraveRewardsDisabled' -Context 'custom Linux restore dry-run output'

    $androidDryRunOutput = (& $scriptPath -Platform Android -OnlyFeature Rewards *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $androidDryRunOutput -Expected 'Platform: Android' -Context 'Android dry-run output'
    Assert-TextContains -Text $androidDryRunOutput -Expected 'MDM profile' -Context 'Android dry-run output'
    Assert-TextContains -Text $androidDryRunOutput -Expected 'Would set BraveRewardsDisabled' -Context 'Android dry-run output'

    $androidPolicyPath = Join-Path $tempRoot 'brave-android-mdm.json'
    $androidExportOutput = (& $scriptPath -Platform Android -OnlyFeature Rewards -ExportPolicyPath $androidPolicyPath *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $androidExportOutput -Expected 'Exported 1 policy value(s) for Android' -Context 'Android export output'
    $androidPolicyJson = Get-Content -LiteralPath $androidPolicyPath -Raw | ConvertFrom-Json
    if ($androidPolicyJson.BraveRewardsDisabled -isnot [bool] -or -not $androidPolicyJson.BraveRewardsDisabled) {
        throw 'Android policy export did not write BraveRewardsDisabled = true.'
    }

    $iosPolicyPath = Join-Path $tempRoot 'brave-ios.plist'
    $iosExportOutput = (& $scriptPath -Platform iOS -OnlyFeature Rewards -ExportPolicyPath $iosPolicyPath *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $iosExportOutput -Expected 'Exported 1 policy value(s) for iOS' -Context 'iOS export output'
    [xml]$iosAppConfig = Get-Content -LiteralPath $iosPolicyPath -Raw
    if ($iosAppConfig.SelectNodes('/plist/dict/key').Count -ne 1 -or $null -eq $iosAppConfig.SelectSingleNode('/plist/dict/key[text()="BraveRewardsDisabled"]/following-sibling::*[1][self::true]')) {
        throw 'The iOS app configuration must contain the selected policy key and its typed value at the top level.'
    }
    $invalidIosExport = Join-Path $tempRoot 'brave-ios.mobileconfig'
    $iosFormatError = ''
    try { & $scriptPath -Platform iOS -OnlyFeature Rewards -ExportPolicyPath $invalidIosExport *> $null }
    catch { $iosFormatError = $_.Exception.Message }
    Assert-TextContains -Text $iosFormatError -Expected 'managed app configuration' -Context 'iOS mobileconfig refusal'
    if (Test-Path -LiteralPath $invalidIosExport) { throw 'An invalid iOS export created a file.' }

    $iosUnsupportedFailed = $false
    try {
        & $scriptPath -Platform iOS -Preset Extreme -ExportPolicyPath (Join-Path $tempRoot 'unsupported.mobileconfig') | Out-Null
    }
    catch {
        $iosUnsupportedFailed = $_.Exception.Message -match 'unsupported selected policies'
    }
    if (-not $iosUnsupportedFailed) {
        throw 'iOS export did not reject unsupported policies.'
    }

    foreach ($listPlan in @($false, $true)) {
        $iosDryRunRejected = $false
        try { & $scriptPath -Platform iOS -Preset Extreme -List:$listPlan | Out-Null }
        catch { $iosDryRunRejected = $_.Exception.Message -match 'unsupported selected policies' }
        if (-not $iosDryRunRejected) { throw 'The iOS policy preview accepted an unsupported policy.' }
    }

    $iosSupportedDryRun = (& $scriptPath -Platform iOS -OnlyFeature Rewards *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $iosSupportedDryRun -Expected 'Would set BraveRewardsDisabled' -Context 'iOS supported dry-run output'

    $regExportPath = Join-Path $tempRoot 'brave-policies.reg'
    $regExportOutput = (& $scriptPath -Platform Windows -OnlyFeature Rewards,NetworkPrediction -ProfileRoot $missingProfileRoot -ExportPolicyPath $regExportPath *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $regExportOutput -Expected 'Exported 2 policy value(s) for Windows' -Context 'Windows .reg export output'
    Assert-TextContains -Text $regExportOutput -Expected 'reg import' -Context 'Windows .reg export output'
    $regBytes = [System.IO.File]::ReadAllBytes($regExportPath)
    if ($regBytes.Length -lt 2 -or $regBytes[0] -ne 0xff -or $regBytes[1] -ne 0xfe) {
        throw 'Windows .reg export was not written as UTF-16LE with a byte order mark.'
    }
    $regExport = [System.IO.File]::ReadAllText($regExportPath, [System.Text.Encoding]::Unicode)
    Assert-TextContains -Text $regExport -Expected 'Windows Registry Editor Version 5.00' -Context 'Windows .reg export'
    Assert-TextContains -Text $regExport -Expected '[HKEY_CURRENT_USER\Software\Policies\BraveSoftware\Brave]' -Context 'Windows .reg export'
    Assert-TextContains -Text $regExport -Expected '"BraveRewardsDisabled"=dword:00000001' -Context 'Windows .reg export'
    Assert-TextContains -Text $regExport -Expected '"NetworkPredictionOptions"=dword:00000002' -Context 'Windows .reg export'
    Assert-TextDoesNotContain -Text $regExport -Unexpected '<plist' -Context 'Windows .reg export'

    $regExportMachinePath = Join-Path $tempRoot 'brave-policies-machine.reg'
    & $scriptPath -Platform Windows -Scope LocalMachine -OnlyFeature Rewards -ProfileRoot $missingProfileRoot -ExportPolicyPath $regExportMachinePath *>&1 | Out-Null
    $regExportMachine = [System.IO.File]::ReadAllText($regExportMachinePath, [System.Text.Encoding]::Unicode)
    Assert-TextContains -Text $regExportMachine -Expected '[HKEY_LOCAL_MACHINE\Software\Policies\BraveSoftware\Brave]' -Context 'Windows LocalMachine .reg export'

    $regExportNonWindowsFailed = $false
    try {
        & $scriptPath -Platform Linux -OnlyFeature Rewards -ExportPolicyPath (Join-Path $tempRoot 'wrong-platform.reg') | Out-Null
    }
    catch {
        $regExportNonWindowsFailed = $_.Exception.Message -match 'needs a Windows registry target'
    }
    if (-not $regExportNonWindowsFailed) {
        throw '.reg export did not reject a non-registry target.'
    }

    # Previews must work without elevation on every platform; only -Apply performs the admin/root checks.
    $machinePreview = (& $scriptPath -Platform Windows -Scope LocalMachine -OnlyFeature Rewards -ProfileRoot $missingProfileRoot *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $machinePreview -Expected 'Scope: LocalMachine (Registry::HKEY_LOCAL_MACHINE\Software\Policies\BraveSoftware\Brave)' -Context 'unelevated LocalMachine preview'
    Assert-TextContains -Text $machinePreview -Expected 'Dry-run complete.' -Context 'unelevated LocalMachine preview'
    $macMachinePreview = (& $scriptPath -Platform macOS -Scope LocalMachine -OnlyFeature Rewards -ProfileRoot $missingProfileRoot *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $macMachinePreview -Expected 'Dry-run complete.' -Context 'unelevated macOS LocalMachine preview'
    Assert-TextContains -Text $macMachinePreview -Expected '-Apply cannot write /Library/Managed Preferences/com.brave.Browser.plist.' -Context 'macOS LocalMachine preview'
    $macMachineBackupDirectory = Join-Path $tempRoot 'MacMachineBackups'
    $macMachineRefusal = ''
    try {
        & $scriptPath -Platform macOS -Scope LocalMachine -OnlyFeature Rewards -ProfileRoot $missingProfileRoot -BackupDirectory $macMachineBackupDirectory -Apply *> $null
    }
    catch {
        $macMachineRefusal = $_.Exception.Message
    }
    if ($macMachineRefusal -notlike 'macOS only keeps machine-wide Brave policies from a configuration profile*-ExportPolicyPath ./brave.mobileconfig*replaces the BraveDebloater profile for this channel*') {
        throw "macOS LocalMachine -Apply was not refused: $macMachineRefusal"
    }
    if (Test-Path -LiteralPath $macMachineBackupDirectory) {
        throw 'A refused macOS LocalMachine -Apply wrote a backup.'
    }

    $macUserAutofillPreview = (& $scriptPath -Platform macOS -OnlyFeature Autofill -ProfileRoot $missingProfileRoot *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $macUserAutofillPreview -Expected 'Skipped AutofillSettings.' -Context 'macOS current-user Autofill preview'
    Assert-TextDoesNotContain -Text $macUserAutofillPreview -Unexpected 'Would set AutofillSettings' -Context 'macOS current-user Autofill preview'
    # With every selected policy skipped, the run must not promise that -Apply would change something.
    # On a Mac this preview reads the real Brave domain, where leftovers to remove are a valid plan too.
    if (-not $macUserAutofillPreview.Contains('Would remove ')) {
        Assert-TextContains -Text $macUserAutofillPreview -Expected 'Nothing to change: every selected policy was skipped' -Context 'macOS current-user Autofill preview'
        Assert-TextDoesNotContain -Text $macUserAutofillPreview -Unexpected 'Rerun with -Apply' -Context 'macOS current-user Autofill preview'
    }
    else {
        Assert-TextContains -Text $macUserAutofillPreview -Expected 'to remove, no changes were made. Rerun with -Apply' -Context 'macOS current-user Autofill preview with leftovers'
        Assert-TextDoesNotContain -Text $macUserAutofillPreview -Unexpected 'Nothing to change' -Context 'macOS current-user Autofill preview with leftovers'
    }
    # -List and the report show the plan that runs: the skipped policy is named, not listed as set.
    $macUserAutofillList = (& $scriptPath -Platform macOS -OnlyFeature Autofill,SearchSuggestions -List *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $macUserAutofillList -Expected 'Skipped AutofillSettings' -Context 'macOS current-user Autofill -List'
    Assert-TextContains -Text $macUserAutofillList -Expected 'Policy plan: 1 to set' -Context 'macOS current-user Autofill -List'
    $macAutofillReport = Join-Path $tempRoot 'mac-autofill-report.html'
    & $scriptPath -Platform macOS -OnlyFeature Autofill,SearchSuggestions -ProfileRoot $missingProfileRoot -ReportPath $macAutofillReport -NoOpenReport *> $null
    $macAutofillReportText = [System.IO.File]::ReadAllText($macAutofillReport)
    Assert-TextContains -Text $macAutofillReportText -Expected '<code>AutofillSettings</code></div><span>Requires a configuration profile on macOS.</span>' -Context 'macOS current-user Autofill report'
    Assert-TextContains -Text $macAutofillReportText -Expected '1 skipped' -Context 'macOS current-user Autofill report'
    $macAutofillProfile = Join-Path $tempRoot 'autofill.mobileconfig'
    $macAutofillExport = (& $scriptPath -Platform macOS -OnlyFeature Autofill -ExportPolicyPath $macAutofillProfile *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $macAutofillExport -Expected 'Installing it replaces the BraveDebloater profile for this channel, so export every policy you want in one command.' -Context 'macOS configuration profile export'
    Assert-TextContains -Text (Get-Content -LiteralPath $macAutofillProfile -Raw) -Expected '<key>AutofillSettings</key>' -Context 'macOS Autofill configuration profile'
    Assert-TextContains -Text $macAutofillExport -Expected 'It applies to every user on this Mac, so macOS asks for an administrator password.' -Context 'macOS configuration profile export'
    [xml]$macAutofillProfileXml = Get-Content -LiteralPath $macAutofillProfile -Raw
    # Without PayloadScope=System, macOS installs the profile for one user, outside the plist -Doctor -Scope LocalMachine reads.
    if ($macAutofillProfileXml.SelectSingleNode('/plist/dict/key[text()="PayloadScope"]/following-sibling::*[1]').InnerText -cne 'System') {
        throw 'The macOS configuration profile export did not set PayloadScope to System.'
    }
    $macFileAutofillPreview = (& $scriptPath -Platform macOS -Scope LocalMachine -PolicyPath (Join-Path $tempRoot 'autofill.plist') -OnlyFeature Autofill -ProfileRoot $missingProfileRoot *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $macFileAutofillPreview -Expected 'Would set AutofillSettings' -Context 'macOS plist file Autofill preview'

    $macStandard = (& $scriptPath -Platform macOS -Preset Standard -List *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $macStandard -Expected 'Policy plan: 0 to set, 13 to remove if present.' -Context 'macOS Standard recommended policy support'
    Assert-TextContains -Text $macStandard -Expected '-ExportPolicyPath ./brave.mobileconfig' -Context 'macOS Standard profile guidance'
    $macDns = (& $scriptPath -Platform macOS -OnlyFeature SearchSuggestions -DnsOverHttps Secure -DnsOverHttpsTemplates https://dns.quad9.net/dns-query -LockShields *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $macDns -Expected 'Would set SearchSuggestEnabled' -Context 'supported macOS recommended policy'
    Assert-TextDoesNotContain -Text $macDns -Unexpected 'Would set DnsOverHttps' -Context 'dynamic DNS policies require mandatory level'
    Assert-TextContains -Text $macDns -Expected 'Shield baseline: skipped.' -Context 'macOS Shield baseline level'
    $macUnmanaged = (& $scriptPath -Platform macOS -OnlyFeature NewTabBackgrounds -DnsOverHttps Unmanaged -List *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $macUnmanaged -Expected 'Policy plan: 0 to set, 2 to remove if present.' -Context 'macOS DNS cleanup'
    $macMixedProfile = Join-Path $tempRoot 'mixed-mac.mobileconfig'
    & $scriptPath -Platform macOS -OnlyFeature Wallet,BackgroundMode -ExportPolicyPath $macMixedProfile *> $null
    $macExportText = Get-Content -Raw -LiteralPath $macMixedProfile
    Assert-TextContains -Text $macExportText -Expected '<key>BraveWalletDisabled</key>' -Context 'macOS managed Wallet export'
    Assert-TextDoesNotContain -Text $macExportText -Unexpected 'BackgroundModeEnabled' -Context 'macOS unsupported background mode'
    foreach ($feature in @('BackgroundMode', 'NewTabBackgrounds')) {
        $refusal = ''
        try { & $scriptPath -Platform macOS -OnlyFeature $feature -ExportPolicyPath $macMixedProfile *> $null }
        catch { $refusal = $_.Exception.Message }
        if ($refusal -notlike 'None of the selected policies can be exported for macOS*' -or (Get-Content -Raw -LiteralPath $macMixedProfile) -cne $macExportText) {
            throw "An empty macOS policy selection ($feature) must keep the previous export."
        }
    }
    $linuxDefaultPreview = (& $scriptPath -Platform Linux -OnlyFeature Rewards -ProfileRoot $missingProfileRoot *>&1 | Out-String -Width 4096)
    # Linux has one policy location for every user, so the run never calls it CurrentUser.
    foreach ($linuxScopePreview in @($linuxDefaultPreview, (& $scriptPath -Platform Linux -Scope CurrentUser -OnlyFeature Rewards -ProfileRoot $missingProfileRoot *>&1 | Out-String -Width 4096))) {
        Assert-TextContains -Text $linuxScopePreview -Expected 'Scope: LocalMachine (/etc/brave/policies/managed/BraveDebloater.json)' -Context 'unelevated Linux default path preview'
        Assert-TextContains -Text $linuxScopePreview -Expected 'this file applies to every user on this computer as mandatory policy' -Context 'unelevated Linux default path preview'
        Assert-TextDoesNotContain -Text $linuxScopePreview -Unexpected 'CurrentUser' -Context 'unelevated Linux default path preview'
    }
    Assert-TextContains -Text $linuxDefaultPreview -Expected 'Dry-run complete.' -Context 'unelevated Linux default path preview'
    Assert-TextDoesNotContain -Text $linuxDefaultPreview -Unexpected 'starring it on GitHub' -Context 'unelevated Linux default path preview'

    $ignoredPolicyPathOutput = (& $scriptPath -Platform Windows -OnlyFeature Rewards -ProfileRoot $missingProfileRoot -PolicyPath (Join-Path $tempRoot 'ignored.json') *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $ignoredPolicyPathOutput -Expected '-PolicyPath is ignored for Windows CurrentUser policies' -Context 'ignored -PolicyPath output'
    $linuxPolicyPathOutput = (& $scriptPath -Platform Linux -OnlyFeature Rewards -ProfileRoot $missingProfileRoot -PolicyPath (Join-Path $tempRoot 'used.json') *>&1 | Out-String -Width 4096)
    Assert-TextDoesNotContain -Text $linuxPolicyPathOutput -Unexpected '-PolicyPath is ignored' -Context 'Linux -PolicyPath output'
    Assert-TextContains -Text $linuxPolicyPathOutput -Expected 'Scope: LocalMachine (' -Context 'Linux -PolicyPath output'
    Assert-TextDoesNotContain -Text $linuxPolicyPathOutput -Unexpected 'applies to every user' -Context 'Linux -PolicyPath output'

    # A forced Windows platform on another OS has no LOCALAPPDATA; the run must still preview cleanly.
    $forcedWindowsOutput = (& $scriptPath -Platform Windows -OnlyFeature Rewards *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $forcedWindowsOutput -Expected 'Would set BraveRewardsDisabled' -Context 'forced Windows platform preview'

    $utf8ProfileRoot = Join-Path $tempRoot 'Utf8ProfileRoot'
    $utf8ProfileDirectory = Join-Path $utf8ProfileRoot 'Default'
    New-Item -ItemType Directory -Path $utf8ProfileDirectory -Force | Out-Null
    $utf8Preferences = Join-Path $utf8ProfileDirectory 'Preferences'
    $utf8Name = [char]0x004A + [char]0x006F + [char]0x0073 + [char]0x00E9 + ' ' + [char]0x2713
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($utf8Preferences, ('{"profile":{"name":"' + $utf8Name + '"},"brave":{"rewards":{"enabled":true}}}'), $utf8NoBom)
    $utf8PolicyPath = Join-Path $tempRoot 'utf8-policy.json'
    $utf8BackupDirectory = Join-Path $tempRoot 'Utf8Backups'
    $utf8ApplyOutput = (& $scriptPath -Platform Linux -PolicyPath $utf8PolicyPath -OnlyFeature Rewards -IncludeProfilePreferences -ProfileRoot $utf8ProfileRoot -BackupDirectory $utf8BackupDirectory -Apply *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $utf8ApplyOutput -Expected 'Updated profile preferences in' -Context 'UTF-8 profile apply output'
    $utf8Bytes = [System.IO.File]::ReadAllBytes($utf8Preferences)
    if ($utf8Bytes.Length -ge 3 -and $utf8Bytes[0] -eq 0xef -and $utf8Bytes[1] -eq 0xbb -and $utf8Bytes[2] -eq 0xbf) {
        throw 'Profile preference cleanup wrote a UTF-8 BOM to Preferences.'
    }
    $utf8Json = [System.IO.File]::ReadAllText($utf8Preferences, $utf8NoBom) | ConvertFrom-Json
    if ([string]$utf8Json.profile.name -ne $utf8Name) {
        throw "Profile preference cleanup changed non-ASCII text from '$utf8Name' to '$($utf8Json.profile.name)'."
    }
    if ($utf8Json.brave.rewards.enabled -ne $false) {
        throw 'Profile preference cleanup did not apply the Rewards patch.'
    }
    $utf8PolicyBytes = [System.IO.File]::ReadAllBytes($utf8PolicyPath)
    if ($utf8PolicyBytes.Length -ge 3 -and $utf8PolicyBytes[0] -eq 0xef -and $utf8PolicyBytes[1] -eq 0xbb -and $utf8PolicyBytes[2] -eq 0xbf) {
        throw 'Linux policy apply wrote a UTF-8 BOM to the managed policy file.'
    }
    $utf8Backup = @(Get-ChildItem -LiteralPath $utf8BackupDirectory -Filter 'BraveDebloater-*.json')[0].FullName
    # Profile copies are named after their path under the profile root, so a deep backup folder does not
    # push the copy past the 260-character limit of Windows PowerShell 5.1 file APIs.
    $utf8ProfileCopyName = Split-Path -Leaf ([string]@((Get-Content -LiteralPath $utf8Backup -Raw | ConvertFrom-Json).profileFiles)[0].backupPath)
    if ([string](Get-Content -LiteralPath $utf8Backup -Raw | ConvertFrom-Json).scope -ne 'LocalMachine') {
        throw 'A Linux backup did not record the machine-wide scope.'
    }
    if ($utf8ProfileCopyName -ne 'Default_Preferences.bak') {
        throw "Profile backup copy should be named after its path under the profile root, got '$utf8ProfileCopyName'."
    }
    $utf8RestoreOutput = (& $scriptPath -UndoFromBackup $utf8Backup -PolicyPath $utf8PolicyPath -ProfileRoot $utf8ProfileRoot -Apply *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $utf8RestoreOutput -Expected 'Restored profile file' -Context 'UTF-8 profile restore output'
    Assert-TextDoesNotContain -Text $utf8RestoreOutput -Unexpected 'starring it on GitHub' -Context 'UTF-8 profile restore output'

    # A profile-only feature selects no policies, so an updated Preferences file is the run's only change.
    $profileOnlyRoot = Join-Path $tempRoot 'ProfileOnlyRoot'
    New-Item -ItemType Directory -Path (Join-Path $profileOnlyRoot 'Default') -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $profileOnlyRoot 'Default/Preferences'), '{"brave":{"new_tab_page":{"show_sponsored_sites":true}}}', $utf8NoBom)
    $profileOnlyRun = { & $scriptPath -Platform Linux -PolicyPath (Join-Path $tempRoot 'profile-only-policy.json') -OnlyFeature NewTabBackgrounds -IncludeProfilePreferences -ProfileRoot $profileOnlyRoot -BackupDirectory (Join-Path $tempRoot 'ProfileOnlyBackups') -Apply *>&1 | Out-String -Width 4096 }
    $profileOnlyOutput = & $profileOnlyRun
    Assert-TextContains -Text $profileOnlyOutput -Expected 'Updated profile preferences in' -Context 'profile-only apply output'
    Assert-TextContains -Text $profileOnlyOutput -Expected 'starring it on GitHub' -Context 'profile-only apply output'
    # A profile from Brave older than 1.96 gets its stored old preference turned off too. Updated Brave
    # would otherwise copy it over the new one on its first launch. The old one it lacks is not created.
    $profileOnlyJson = [System.IO.File]::ReadAllText((Join-Path $profileOnlyRoot 'Default/Preferences'), $utf8NoBom) | ConvertFrom-Json
    if ($profileOnlyJson.brave.brave_ads.sponsored.enabled -ne $false -or $profileOnlyJson.brave.new_tab_page.show_sponsored_sites -ne $false) {
        throw 'NewTabBackgrounds cleanup left a sponsored new tab preference on.'
    }
    if ($null -ne $profileOnlyJson.brave.new_tab_page.PSObject.Properties['show_branded_background_image']) {
        throw 'NewTabBackgrounds cleanup created the preference that Brave deletes on launch.'
    }
    $profileOnlyRerunOutput = & $profileOnlyRun
    Assert-TextContains -Text $profileOnlyRerunOutput -Expected 'No profile preference changes needed' -Context 'unchanged profile-only apply output'
    Assert-TextDoesNotContain -Text $profileOnlyRerunOutput -Unexpected 'starring it on GitHub' -Context 'unchanged profile-only apply output'
    $restoredJson = [System.IO.File]::ReadAllText($utf8Preferences, $utf8NoBom) | ConvertFrom-Json
    if ([string]$restoredJson.profile.name -ne $utf8Name -or $restoredJson.brave.rewards.enabled -ne $true) {
        throw 'Profile restore did not bring back the original Preferences content.'
    }
    $utf8Hint = [regex]::Match($utf8ApplyOutput, 'rerun BraveDebloater with: (.+) -Apply').Groups[1].Value
    Assert-TextContains -Text $utf8Hint -Expected '-ProfileRoot ' -Context 'profile apply undo hint'
    Assert-TextContains -Text (Invoke-Expression "& `$scriptPath $utf8Hint" *>&1 | Out-String -Width 4096) -Expected 'No matching profile changes to undo' -Context 'pasted profile undo hint'

    # Rewriting Preferences must keep unrelated date strings exactly as written. PowerShell 7 before
    # 7.5 cannot parse them as text, so those versions skip the file instead of changing it.
    $dateProfileRoot = Join-Path $tempRoot 'DateProfileRoot'
    $datePreferences = Join-Path (Join-Path $dateProfileRoot 'Default') 'Preferences'
    New-Item -ItemType Directory -Path (Split-Path -Parent $datePreferences) -Force | Out-Null
    $dateStamp = '2023-01-01T12:00:00.1234567+13:00'
    $dateOriginal = '{"sync":{"last_synced":"' + $dateStamp + '"},"brave":{"rewards":{"enabled":true}}}'
    [System.IO.File]::WriteAllText($datePreferences, $dateOriginal, $utf8NoBom)
    $dateApplyOutput = (& $scriptPath -Platform Linux -PolicyPath (Join-Path $tempRoot 'date-policy.json') -OnlyFeature Rewards -IncludeProfilePreferences -ProfileRoot $dateProfileRoot -BackupDirectory (Join-Path $tempRoot 'DateBackups') -Apply *>&1 | Out-String -Width 4096)
    $dateText = [System.IO.File]::ReadAllText($datePreferences, $utf8NoBom)
    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) {
        Assert-TextContains -Text $dateApplyOutput -Expected 'it contains date values' -Context 'date Preferences apply output'
        if ($dateText -cne $dateOriginal) {
            throw 'Profile preference cleanup changed a Preferences file it could not rewrite safely.'
        }
    }
    else {
        Assert-TextContains -Text $dateApplyOutput -Expected 'Updated profile preferences in' -Context 'date Preferences apply output'
        Assert-TextContains -Text $dateText -Expected "`"$dateStamp`"" -Context 'date Preferences content'
        if (($dateText | ConvertFrom-Json).brave.rewards.enabled -ne $false) {
            throw 'Profile preference cleanup did not apply the Rewards patch next to a date value.'
        }
    }

    $versionOutput = (& $scriptPath -Version *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $versionOutput -Expected 'BraveDebloater 0.12.0' -Context '-Version output'
    Assert-TextContains -Text $versionOutput -Expected "Policy template version: $((Get-Content -LiteralPath (Join-Path $root 'config/policies.json') -Raw | ConvertFrom-Json).policyTemplateVersion)" -Context '-Version output'
    Assert-TextContains -Text $versionOutput -Expected 'PowerShell: ' -Context '-Version output'
    Assert-TextDoesNotContain -Text $versionOutput -Unexpected '[dry-run]' -Context '-Version output'

    function Test-RegFileStringEscaping {
        . (Join-Path $root 'src/Common.ps1')
        . (Join-Path $root 'src/PlatformPolicy.ps1')

        $payload = [ordered]@{ Sample = 'C:\Brave "quoted"'; Flag = $true; Level = 2 }
        return (ConvertTo-RegFileDocument -RegistryPath 'Registry::HKEY_CURRENT_USER\Software\Policies\BraveSoftware\Brave' -Payload $payload)
    }
    $regDocument = Test-RegFileStringEscaping
    Assert-TextContains -Text $regDocument -Expected '"Sample"="C:\\Brave \"quoted\""' -Context '.reg string escaping'
    Assert-TextDoesNotContain -Text $regDocument -Unexpected '\\\\' -Context '.reg string escaping'
    Assert-TextContains -Text $regDocument -Expected '"Flag"=dword:00000001' -Context '.reg boolean value'
    Assert-TextContains -Text $regDocument -Expected '"Level"=dword:00000002' -Context '.reg integer value'

    # Two apply runs against the same profile must keep two distinct Preferences copies so the
    # first backup still restores the original content.
    $collisionProfileRoot = Join-Path $tempRoot 'CollisionProfileRoot'
    $collisionProfileDirectory = Join-Path $collisionProfileRoot 'Default'
    New-Item -ItemType Directory -Path $collisionProfileDirectory -Force | Out-Null
    $collisionPreferences = Join-Path $collisionProfileDirectory 'Preferences'
    [System.IO.File]::WriteAllText($collisionPreferences, '{"brave":{"rewards":{"enabled":true}}}', $utf8NoBom)
    $collisionPolicyPath = Join-Path $tempRoot 'collision-policy.json'
    $collisionBackupDirectory = Join-Path $tempRoot 'CollisionBackups'
    & $scriptPath -Platform Linux -PolicyPath $collisionPolicyPath -OnlyFeature Rewards -IncludeProfilePreferences -ProfileRoot $collisionProfileRoot -BackupDirectory $collisionBackupDirectory -Apply *>&1 | Out-Null
    $firstCollisionBackup = @(Get-ChildItem -LiteralPath $collisionBackupDirectory -Filter 'BraveDebloater-*.json')[0]
    Start-Sleep -Milliseconds 1200
    [System.IO.File]::WriteAllText($collisionPreferences, '{"brave":{"rewards":{"enabled":true}},"marker":"second-run"}', $utf8NoBom)
    & $scriptPath -Platform Linux -PolicyPath $collisionPolicyPath -OnlyFeature Rewards -IncludeProfilePreferences -ProfileRoot $collisionProfileRoot -BackupDirectory $collisionBackupDirectory -Apply *>&1 | Out-Null
    $collisionBackups = @(Get-ChildItem -LiteralPath $collisionBackupDirectory -Filter 'BraveDebloater-*.json' | Sort-Object LastWriteTime)
    if ($collisionBackups.Count -ne 2) {
        throw "Expected 2 backups after two profile apply runs, found $($collisionBackups.Count)."
    }
    $firstCollisionJson = Get-Content -LiteralPath $firstCollisionBackup.FullName -Raw | ConvertFrom-Json
    $secondCollisionJson = Get-Content -LiteralPath ($collisionBackups | Where-Object { $_.Name -ne $firstCollisionBackup.Name } | Select-Object -First 1).FullName -Raw | ConvertFrom-Json
    $firstProfileBackup = Join-Path (Join-Path $collisionBackupDirectory "profile-files/$($firstCollisionBackup.BaseName)") $firstCollisionJson.profileFiles[0].backupPath
    $secondProfileBackup = Join-Path (Join-Path $collisionBackupDirectory "profile-files/$($collisionBackups[1].BaseName)") $secondCollisionJson.profileFiles[0].backupPath
    if ($firstProfileBackup -eq $secondProfileBackup) {
        throw 'Two apply runs shared the same profile Preferences backup file.'
    }
    if (-not (Test-Path -LiteralPath $firstProfileBackup) -or -not (Test-Path -LiteralPath $secondProfileBackup)) {
        throw 'A profile Preferences backup file is missing after two apply runs.'
    }
    Assert-TextDoesNotContain -Text ([System.IO.File]::ReadAllText($firstProfileBackup, $utf8NoBom)) -Unexpected 'second-run' -Context 'first profile backup content'
    Assert-TextContains -Text ([System.IO.File]::ReadAllText($secondProfileBackup, $utf8NoBom)) -Expected 'second-run' -Context 'second profile backup content'
    $firstRestoreOutput = (& $scriptPath -UndoFromBackup $firstCollisionBackup.FullName -PolicyPath $collisionPolicyPath -ProfileRoot $collisionProfileRoot -Apply *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $firstRestoreOutput -Expected 'Restored profile file' -Context 'first backup restore output'
    $restoredCollisionText = [System.IO.File]::ReadAllText($collisionPreferences, $utf8NoBom)
    Assert-TextContains -Text $restoredCollisionText -Expected 'second-run' -Context 'preserved later profile edit'
    if (($restoredCollisionText | ConvertFrom-Json).brave.rewards.enabled -ne $true) {
        throw 'Restoring the first backup did not bring back the original Rewards preference.'
    }

    # Pruning a backup also removes the profile Preferences copies that belong only to it.
    $collisionPrunePreview = (& $scriptPath -BackupDirectory $collisionBackupDirectory -KeepLatestBackups 1 *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $collisionPrunePreview -Expected "Would remove backup $($firstCollisionBackup.Name)" -Context 'profile backup prune preview'
    Assert-TextContains -Text $collisionPrunePreview -Expected 'Would remove profile backup' -Context 'profile backup prune preview'
    if (-not (Test-Path -LiteralPath $firstProfileBackup)) {
        throw 'Backup prune preview deleted a profile Preferences backup.'
    }
    $collisionPruneApply = (& $scriptPath -BackupDirectory $collisionBackupDirectory -KeepLatestBackups 1 -Apply *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $collisionPruneApply -Expected "Removed backup $($firstCollisionBackup.Name)." -Context 'profile backup prune apply'
    Assert-TextContains -Text $collisionPruneApply -Expected 'Removed profile backup' -Context 'profile backup prune apply'
    if (Test-Path -LiteralPath $firstProfileBackup) {
        throw 'Backup prune did not remove the pruned backup profile Preferences copy.'
    }
    if (Test-Path -LiteralPath (Split-Path -Parent $firstProfileBackup)) {
        throw 'Backup prune left an empty per-backup profile-files folder behind.'
    }
    if (-not (Test-Path -LiteralPath $secondProfileBackup)) {
        throw 'Backup prune removed a profile Preferences copy that belongs to a kept backup.'
    }

    # A pruned backup that points at another backup's Preferences copy must not take it along.
    $decoyBackup = Join-Path $collisionBackupDirectory 'BraveDebloater-20000101-000000-000.json'
    [ordered]@{
        schemaVersion = 1
        platform = 'Linux'
        policyKind = 'JsonFile'
        registryPath = $collisionPolicyPath
        policies = @()
        profileFiles = @([ordered]@{ backupPath = $secondProfileBackup; originalPath = $collisionPreferences })
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $decoyBackup -Encoding UTF8
    (Get-Item -LiteralPath $decoyBackup).LastWriteTime = (Get-Date).AddDays(-30)
    $decoyPruneOutput = (& $scriptPath -BackupDirectory $collisionBackupDirectory -KeepLatestBackups 1 -Apply *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $decoyPruneOutput -Expected 'Removed backup BraveDebloater-20000101-000000-000.json.' -Context 'decoy backup prune output'
    Assert-TextDoesNotContain -Text $decoyPruneOutput -Unexpected 'Removed profile backup' -Context 'decoy backup prune output'
    if (-not (Test-Path -LiteralPath $secondProfileBackup)) {
        throw 'Pruning a backup removed a profile Preferences copy stored under another backup''s folder.'
    }

    # Profile paths with wildcard characters must be handled literally on every PowerShell version.
    $bracketProfileRoot = Join-Path $tempRoot 'Bracket [Profile] Root'
    $bracketProfileDirectory = Join-Path $bracketProfileRoot 'Profile [1]'
    [System.IO.Directory]::CreateDirectory($bracketProfileDirectory) | Out-Null
    $bracketPreferences = Join-Path $bracketProfileDirectory 'Preferences'
    [System.IO.File]::WriteAllText($bracketPreferences, '{"brave":{"rewards":{"enabled":true}}}', $utf8NoBom)
    $bracketPolicyPath = Join-Path (Join-Path $tempRoot 'Bracket [Policies]') 'brave-policy.json'
    $bracketBackupDirectory = Join-Path $tempRoot 'Bracket [Backups]'
    $bracketApplyOutput = (& $scriptPath -Platform Linux -PolicyPath $bracketPolicyPath -OnlyFeature Rewards -IncludeProfilePreferences -ProfileRoot $bracketProfileRoot -BackupDirectory $bracketBackupDirectory -Apply *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $bracketApplyOutput -Expected 'Updated profile preferences in' -Context 'bracket path apply output'
    if (-not (Test-Path -LiteralPath $bracketPolicyPath)) {
        throw 'Apply did not create the policy JSON file under a bracket path.'
    }
    if (([System.IO.File]::ReadAllText($bracketPreferences, $utf8NoBom) | ConvertFrom-Json).brave.rewards.enabled -ne $false) {
        throw 'Profile preference cleanup did not patch a Preferences file under a bracket path.'
    }
    $bracketBackup = @(Get-ChildItem -LiteralPath $bracketBackupDirectory -Filter 'BraveDebloater-*.json')[0].FullName
    $bracketBackupJson = Get-Content -LiteralPath $bracketBackup -Raw | ConvertFrom-Json
    $bracketCopy = Join-Path (Join-Path $bracketBackupDirectory "profile-files/$([IO.Path]::GetFileNameWithoutExtension($bracketBackup))") $bracketBackupJson.profileFiles[0].backupPath
    if (-not (Test-Path -LiteralPath $bracketCopy)) {
        throw 'Profile Preferences backup copy is missing for a bracket path.'
    }
    $bracketRestoreOutput = (& $scriptPath -UndoFromBackup $bracketBackup -PolicyPath $bracketPolicyPath -ProfileRoot $bracketProfileRoot -Apply *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $bracketRestoreOutput -Expected 'Restored profile file' -Context 'bracket path restore output'
    if (([System.IO.File]::ReadAllText($bracketPreferences, $utf8NoBom) | ConvertFrom-Json).brave.rewards.enabled -ne $true) {
        throw 'Restore did not bring back the original Preferences under a bracket path.'
    }

    # Restore refuses a backup whose policy kind does not match its recorded path.
    $kindMismatchBackup = Join-Path $tempRoot 'kind-mismatch-backup.json'
    [ordered]@{
        schemaVersion = 1
        platform = 'Linux'
        policyKind = 'JsonFile'
        registryPath = 'Registry::HKEY_CURRENT_USER\Software\Policies\BraveSoftware\Brave'
        policies = @()
        profileFiles = @()
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $kindMismatchBackup -Encoding UTF8
    $kindMismatchRejected = $false
    try {
        & $scriptPath -UndoFromBackup $kindMismatchBackup | Out-Null
    }
    catch {
        $kindMismatchRejected = $_.Exception.Message -match 'does not match its policy path'
    }
    if (-not $kindMismatchRejected) {
        throw 'Restore accepted a backup whose policy kind does not match its path.'
    }
    if (Test-Path -LiteralPath (Join-Path (Get-Location).Path 'HKEY_CURRENT_USER')) {
        throw 'Restore wrote a registry-named file into the working directory.'
    }

    # File kinds only pair with their own platform's default path, so JSON is never written into the
    # macOS managed plist and `defaults` never targets the Linux managed JSON file.
    $crossKindCases = @(
        @{ Kind = 'JsonFile'; Path = '/Library/Managed Preferences/com.brave.Browser.plist' },
        @{ Kind = 'MacOSPlist'; Path = '/etc/brave/policies/managed/BraveDebloater.json' }
    )
    foreach ($crossKindCase in $crossKindCases) {
        $crossKindBackup = Join-Path $tempRoot "cross-kind-$($crossKindCase.Kind).json"
        [ordered]@{
            schemaVersion = 1
            policyKind = $crossKindCase.Kind
            registryPath = $crossKindCase.Path
            policies = @()
            profileFiles = @()
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $crossKindBackup -Encoding UTF8
        $crossKindRejected = $false
        try {
            & $scriptPath -UndoFromBackup $crossKindBackup | Out-Null
        }
        catch {
            $crossKindRejected = $_.Exception.Message -match 'does not match its policy path'
        }
        if (-not $crossKindRejected) {
            throw "Restore accepted a $($crossKindCase.Kind) backup that points at $($crossKindCase.Path)."
        }
    }

    $unknownKindBackup = Join-Path $tempRoot 'unknown-kind-backup.json'
    [ordered]@{
        schemaVersion = 1
        policyKind = 'Mystery'
        registryPath = 'Registry::HKEY_CURRENT_USER\Software\Policies\BraveSoftware\Brave'
        policies = @()
        profileFiles = @()
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $unknownKindBackup -Encoding UTF8
    $unknownKindRejected = $false
    try {
        & $scriptPath -UndoFromBackup $unknownKindBackup | Out-Null
    }
    catch {
        $unknownKindRejected = $_.Exception.Message -match 'unsupported policy kind'
    }
    if (-not $unknownKindRejected) {
        throw 'Restore accepted a backup with an unknown policy kind.'
    }

    function Test-UnelevatedLinuxDefaultRestore {
        . (Join-Path $root 'src/Common.ps1')
        . (Join-Path $root 'src/PlatformPolicy.ps1')
        . (Join-Path $root 'src/Backup.ps1')
        function Test-IsAdministrator { return $false }

        try {
            Assert-BackupRegistryPath -RegistryPath '/etc/brave/policies/managed/BraveDebloater.json' -DoApply
        }
        catch {
            return ($_.Exception.Message -match 'needs root')
        }

        return $false
    }
    if (-not (Test-UnelevatedLinuxDefaultRestore)) {
        throw 'Restoring the Linux default policy file did not require root.'
    }

    # Previews annotate each policy with its current state when the target is readable.
    $statePolicyPath = Join-Path $tempRoot 'state-policy.json'
    [ordered]@{
        BraveRewardsDisabled = $true
        BraveWalletDisabled = $false
    } | ConvertTo-Json | Set-Content -LiteralPath $statePolicyPath -Encoding UTF8
    $stateOutput = (& $scriptPath -Platform Linux -PolicyPath $statePolicyPath -OnlyFeature Rewards,Wallet,VPN *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $stateOutput -Expected 'Would set BraveRewardsDisabled = 1' -Context 'state annotation output'
    Assert-TextContains -Text $stateOutput -Expected 'Already set, no change.' -Context 'state annotation output'
    Assert-TextContains -Text $stateOutput -Expected 'Would set BraveWalletDisabled = 1' -Context 'state annotation output'
    Assert-TextContains -Text $stateOutput -Expected 'Currently 0.' -Context 'state annotation output'
    Assert-TextContains -Text $stateOutput -Expected 'Would set BraveVPNDisabled = 1' -Context 'state annotation output'
    Assert-TextContains -Text $stateOutput -Expected 'Currently not set.' -Context 'state annotation output'
    Assert-TextContains -Text $stateOutput -Expected '3 policy value(s) planned (1 already set)' -Context 'state annotation summary'
    Assert-TextDoesNotContain -Text $malformedDryRunOutput -Unexpected 'Currently' -Context 'malformed policy file state annotations'

    # Restores write managed values back with their recorded JSON type: an integer policy that was
    # 0 must not come back as `false`, and a boolean policy must stay a boolean.
    $typePolicyPath = Join-Path $tempRoot 'type-policy.json'
    $typeBackupDirectory = Join-Path $tempRoot 'TypeBackups'
    [System.IO.File]::WriteAllText($typePolicyPath, '{"BraveRewardsDisabled":false,"NetworkPredictionOptions":0}', $utf8NoBom)
    $typeDryRun = (& $scriptPath -Platform Linux -PolicyPath $typePolicyPath -OnlyFeature Rewards,NetworkPrediction *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $typeDryRun -Expected 'Would set NetworkPredictionOptions = 2 (Disable network prediction and preconnect.) Currently 0.' -Context 'integer policy state annotation'
    & $scriptPath -Platform Linux -PolicyPath $typePolicyPath -OnlyFeature Rewards,NetworkPrediction -BackupDirectory $typeBackupDirectory -Apply *>&1 | Out-Null
    $typeAppliedJson = Get-Content -LiteralPath $typePolicyPath -Raw | ConvertFrom-Json
    if ($typeAppliedJson.BraveRewardsDisabled -isnot [bool] -or $typeAppliedJson.NetworkPredictionOptions -is [bool] -or [int]$typeAppliedJson.NetworkPredictionOptions -ne 2) {
        throw 'Apply did not write BraveRewardsDisabled as a boolean and NetworkPredictionOptions as the integer 2.'
    }
    $typeBackup = @(Get-ChildItem -LiteralPath $typeBackupDirectory -Filter 'BraveDebloater-*.json')[0].FullName
    & $scriptPath -UndoFromBackup $typeBackup -PolicyPath $typePolicyPath -Apply *>&1 | Out-Null
    $typeRestoredJson = Get-Content -LiteralPath $typePolicyPath -Raw | ConvertFrom-Json
    if ($typeRestoredJson.BraveRewardsDisabled -isnot [bool] -or $typeRestoredJson.BraveRewardsDisabled) {
        throw 'Restore did not bring BraveRewardsDisabled back to boolean false.'
    }
    if ($typeRestoredJson.NetworkPredictionOptions -is [bool] -or [int]$typeRestoredJson.NetworkPredictionOptions -ne 0) {
        throw "Restore wrote NetworkPredictionOptions as '$($typeRestoredJson.NetworkPredictionOptions)' instead of the integer 0."
    }

    # The profile preference hint appears only when a selected feature has profile patches.
    Assert-TextContains -Text $onlyDryRunOutput -Expected 'Add -IncludeProfilePreferences' -Context 'profile preference hint'
    $vpnOnlyOutput = (& $scriptPath -OnlyFeature VPN *>&1 | Out-String -Width 4096)
    Assert-TextDoesNotContain -Text $vpnOnlyOutput -Unexpected 'Add -IncludeProfilePreferences' -Context 'profile preference hint for VPN'
    Assert-TextDoesNotContain -Text $utf8ApplyOutput -Unexpected 'Add -IncludeProfilePreferences' -Context 'profile preference hint when included'

    # A forced platform with no known profile root explains what to pass instead of printing an empty path.
    # The Windows root comes from LOCALAPPDATA, so clear it while this runs to get the same result on Windows.
    $savedLocalAppData = $env:LOCALAPPDATA
    try {
        $env:LOCALAPPDATA = ''
        $blankRootOutput = (& $scriptPath -Platform Windows -OnlyFeature Rewards -IncludeProfilePreferences *>&1 | Out-String -Width 4096)
        $blankRootDoctorOutput = (& $scriptPath -Doctor -Platform Windows -BackupDirectory (Join-Path $tempRoot 'BlankRootDoctorBackups') *>&1 | Out-String -Width 4096)
    }
    finally {
        $env:LOCALAPPDATA = $savedLocalAppData
    }
    Assert-TextContains -Text $blankRootOutput -Expected 'No Brave profile root is known for this platform' -Context 'blank profile root output'
    Assert-TextContains -Text $blankRootOutput -Expected 'Dry-run complete.' -Context 'blank profile root output'
    Assert-TextContains -Text $blankRootDoctorOutput -Expected 'Profile root: unknown for this platform' -Context 'blank profile root Doctor output'

    # Exports never write to the policy target, so -Apply is ignored instead of demanding elevation or MDM.
    $androidApplyExportPath = Join-Path $tempRoot 'brave-android-apply-export.json'
    $androidApplyExportOutput = (& $scriptPath -Platform Android -OnlyFeature Rewards -Apply -ExportPolicyPath $androidApplyExportPath *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $androidApplyExportOutput -Expected '-Apply was ignored' -Context 'Android export with -Apply output'
    Assert-TextContains -Text $androidApplyExportOutput -Expected 'Exported 1 policy value(s) for Android' -Context 'Android export with -Apply output'
    if (-not (Test-Path -LiteralPath $androidApplyExportPath)) {
        throw 'Android export with -Apply did not write the export file.'
    }
    function Test-UnelevatedExportTarget {
        . (Join-Path $root 'src/Common.ps1')
        . (Join-Path $root 'src/PlatformPolicy.ps1')
        function Test-IsAdministrator { return $false }

        $writeRejected = $false
        try {
            Get-PolicyTarget -PlatformName Linux -ScopeName LocalMachine -OverridePath '' -Apply | Out-Null
        }
        catch {
            $writeRejected = $_.Exception.Message -match 'need root'
        }
        if (-not $writeRejected) {
            return $false
        }

        $target = Get-PolicyTarget -PlatformName Linux -ScopeName LocalMachine -OverridePath '' -ReadOnly
        return ($target.Path -eq '/etc/brave/policies/managed/BraveDebloater.json')
    }
    if (-not (Test-UnelevatedExportTarget)) {
        throw 'Unelevated target construction did not reject writes and allow read-only exports for the Linux default path.'
    }

    # A relative -PolicyPath resolves to the same full path for the target, backups, and restores.
    $relativePolicyName = 'relative-policy.json'
    $relativeBackupDirectory = Join-Path $tempRoot 'RelativeBackups'
    Push-Location -LiteralPath $tempRoot
    try {
        $relativeApplyOutput = (& $scriptPath -Platform Linux -PolicyPath (Join-Path '.' $relativePolicyName) -OnlyFeature Rewards -BackupDirectory $relativeBackupDirectory -Apply *>&1 | Out-String -Width 4096)
        Assert-TextContains -Text $relativeApplyOutput -Expected (Join-Path $tempRoot $relativePolicyName) -Context 'relative -PolicyPath apply output'
        $relativeBackup = @(Get-ChildItem -LiteralPath $relativeBackupDirectory -Filter 'BraveDebloater-*.json')[0].FullName
        $relativeBackupJson = Get-Content -LiteralPath $relativeBackup -Raw | ConvertFrom-Json
        if ([string]$relativeBackupJson.registryPath -ne (Join-Path $tempRoot $relativePolicyName)) {
            throw "Backup recorded '$($relativeBackupJson.registryPath)' instead of the full policy path."
        }
        $relativeRestoreOutput = (& $scriptPath -UndoFromBackup $relativeBackup -PolicyPath (Join-Path '.' $relativePolicyName) *>&1 | Out-String -Width 4096)
        Assert-TextContains -Text $relativeRestoreOutput -Expected 'Would remove BraveRewardsDisabled' -Context 'relative -PolicyPath restore output'
    }
    finally {
        Pop-Location
    }

    # Doctor reports the value kind of managed JSON entries from their JSON type.
    $doctorKindPolicyPath = Join-Path $tempRoot 'doctor-kind-policy.json'
    [ordered]@{
        BraveRewardsDisabled = $true
        HomepageLocation = 'https://example.invalid'
    } | ConvertTo-Json | Set-Content -LiteralPath $doctorKindPolicyPath -Encoding UTF8
    $doctorKindOutput = (& $scriptPath -Doctor -Platform Linux -PolicyPath $doctorKindPolicyPath -ProfileRoot $missingProfileRoot -BackupDirectory (Join-Path $tempRoot 'DoctorKindBackups') *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $doctorKindOutput -Expected 'Unknown Brave policies: detected' -Context 'Doctor JSON kind output'
    Assert-TextContains -Text $doctorKindOutput -Expected 'HomepageLocation' -Context 'Doctor JSON kind output'
    Assert-TextContains -Text $doctorKindOutput -Expected 'String' -Context 'Doctor JSON kind output'
    Assert-TextDoesNotContain -Text $doctorKindOutput -Unexpected 'CurrentUser policies:' -Context 'Doctor Linux -PolicyPath output'

    # A quoted launcher hint must not end in a backslash, which would escape the closing double quote.
    function Get-LauncherQuotedArgument {
        param([string]$Text)

        . (Join-Path $root 'src/Common.ps1')
        . (Join-Path $root 'src/Backup.ps1')
        $env:BRAVEDEBLOATER_LAUNCHER = '1'
        try {
            return (ConvertTo-CommandLineArgument -Text $Text)
        }
        finally {
            Remove-Item -LiteralPath Env:BRAVEDEBLOATER_LAUNCHER
        }
    }
    $trailingSlashQuoted = Get-LauncherQuotedArgument -Text 'C:\Users\me\BraveSoftware\Brave-Browser\User Data\'
    if ($trailingSlashQuoted -ne '"C:\Users\me\BraveSoftware\Brave-Browser\User Data"') {
        throw "Launcher undo hint quoted a trailing backslash path as $trailingSlashQuoted, which escapes the closing quote."
    }

    # DNS control is opt-in and never part of a preset.
    $defaultDryRun = (& $scriptPath -Platform Linux -PolicyPath (Join-Path $tempRoot 'dns-absent.json') *>&1 | Out-String -Width 4096)
    Assert-TextDoesNotContain -Text $defaultDryRun -Unexpected 'DnsOverHttps' -Context 'default preset dry-run'

    $dnsPolicyPath = Join-Path $tempRoot 'dns-policy.json'
    $dnsBackupDirectory = Join-Path $tempRoot 'DnsBackups'
    $dnsResolver = 'https://dns.quad9.net/dns-query'
    $dnsSecurePreview = (& $scriptPath -Platform Linux -PolicyPath $dnsPolicyPath -OnlyFeature Rewards -DnsOverHttps Secure -DnsOverHttpsTemplates $dnsResolver *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsSecurePreview -Expected "DNS over HTTPS: Secure with resolver $dnsResolver." -Context 'DNS secure preview'
    Assert-TextContains -Text $dnsSecurePreview -Expected 'Would set DnsOverHttpsMode = secure' -Context 'DNS secure preview'
    Assert-TextContains -Text $dnsSecurePreview -Expected "Would set DnsOverHttpsTemplates = $dnsResolver" -Context 'DNS secure preview'
    Assert-TextContains -Text $dnsSecurePreview -Expected '3 policy value(s) planned' -Context 'DNS secure preview summary'
    if (Test-Path -LiteralPath $dnsPolicyPath) {
        throw 'DNS control dry-run wrote the policy file.'
    }

    & $scriptPath -Platform Linux -PolicyPath $dnsPolicyPath -OnlyFeature Rewards -DnsOverHttps Secure -DnsOverHttpsTemplates $dnsResolver -BackupDirectory $dnsBackupDirectory -Apply *>&1 | Out-Null
    $dnsAppliedJson = Get-Content -LiteralPath $dnsPolicyPath -Raw | ConvertFrom-Json
    if ([string]$dnsAppliedJson.DnsOverHttpsMode -ne 'secure' -or [string]$dnsAppliedJson.DnsOverHttpsTemplates -ne $dnsResolver) {
        throw 'Apply did not write the DNS-over-HTTPS mode and resolver template as strings.'
    }

    # Switching to a mode without templates removes a leftover custom resolver.
    $dnsAutomaticPreview = (& $scriptPath -Platform Linux -PolicyPath $dnsPolicyPath -OnlyFeature Rewards -DnsOverHttps Automatic *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsAutomaticPreview -Expected 'Would set DnsOverHttpsMode = automatic' -Context 'DNS automatic preview'
    Assert-TextContains -Text $dnsAutomaticPreview -Expected 'Currently secure.' -Context 'DNS automatic preview'
    Assert-TextContains -Text $dnsAutomaticPreview -Expected 'Would remove DnsOverHttpsTemplates so Brave settings control it again.' -Context 'DNS automatic preview'
    Assert-TextContains -Text $dnsAutomaticPreview -Expected '1 DNS policy value(s) to remove' -Context 'DNS automatic preview summary'
    $dnsAutomaticApply = (& $scriptPath -Platform Linux -PolicyPath $dnsPolicyPath -OnlyFeature Rewards -DnsOverHttps Automatic -BackupDirectory $dnsBackupDirectory -Apply *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsAutomaticApply -Expected 'Removed 1 DNS policy value(s).' -Context 'DNS automatic apply'
    $dnsAutomaticJson = Get-Content -LiteralPath $dnsPolicyPath -Raw | ConvertFrom-Json
    if ([string]$dnsAutomaticJson.DnsOverHttpsMode -ne 'automatic' -or $null -ne $dnsAutomaticJson.PSObject.Properties['DnsOverHttpsTemplates']) {
        throw 'Switching to Automatic did not update the mode and remove the resolver template.'
    }

    # Unmanaged removes both policies; the backup taken first restores the previous state.
    $dnsUnmanagedApply = (& $scriptPath -Platform Linux -PolicyPath $dnsPolicyPath -OnlyFeature Rewards -DnsOverHttps Unmanaged -BackupDirectory $dnsBackupDirectory -Apply *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsUnmanagedApply -Expected 'DNS over HTTPS: Unmanaged.' -Context 'DNS unmanaged apply'
    Assert-TextContains -Text $dnsUnmanagedApply -Expected 'Removed DnsOverHttpsMode.' -Context 'DNS unmanaged apply'
    $dnsUnmanagedJson = Get-Content -LiteralPath $dnsPolicyPath -Raw | ConvertFrom-Json
    if ($null -ne $dnsUnmanagedJson.PSObject.Properties['DnsOverHttpsMode'] -or $null -ne $dnsUnmanagedJson.PSObject.Properties['DnsOverHttpsTemplates']) {
        throw 'Unmanaged did not remove the DNS-over-HTTPS policies.'
    }
    $dnsBackups = @(Get-ChildItem -LiteralPath $dnsBackupDirectory -Filter 'BraveDebloater-*.json' | Sort-Object Name)
    if ($dnsBackups.Count -ne 3) {
        throw "Expected 3 DNS control backups, found $($dnsBackups.Count)."
    }
    & $scriptPath -UndoFromBackup $dnsBackups[1].FullName -PolicyPath $dnsPolicyPath -Apply *>&1 | Out-Null
    $dnsRestoredJson = Get-Content -LiteralPath $dnsPolicyPath -Raw | ConvertFrom-Json
    if ([string]$dnsRestoredJson.DnsOverHttpsMode -ne 'secure' -or [string]$dnsRestoredJson.DnsOverHttpsTemplates -ne $dnsResolver) {
        throw 'Restoring the pre-Automatic backup did not bring back the secure mode and resolver template.'
    }

    # .reg exports carry the string policies.
    $dnsRegExportPath = Join-Path $tempRoot 'dns-export.reg'
    & $scriptPath -Platform Windows -OnlyFeature Rewards -ProfileRoot $missingProfileRoot -DnsOverHttps Secure -DnsOverHttpsTemplates $dnsResolver -ExportPolicyPath $dnsRegExportPath *>&1 | Out-Null
    $dnsRegDocument = [System.IO.File]::ReadAllText($dnsRegExportPath, [System.Text.Encoding]::Unicode)
    Assert-TextContains -Text $dnsRegDocument -Expected '"DnsOverHttpsMode"="secure"' -Context 'DNS .reg export'
    Assert-TextContains -Text $dnsRegDocument -Expected "`"DnsOverHttpsTemplates`"=`"$dnsResolver`"" -Context 'DNS .reg export'

    # .reg exports delete the policies a mode removes; other formats say the removal must be done by hand.
    $dnsRegRemovePath = Join-Path $tempRoot 'dns-remove.reg'
    $dnsRegRemoveOutput = (& $scriptPath -Platform Windows -OnlyFeature Rewards -ProfileRoot $missingProfileRoot -DnsOverHttps Unmanaged -ExportPolicyPath $dnsRegRemovePath *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsRegRemoveOutput -Expected 'also deletes DnsOverHttpsMode and DnsOverHttpsTemplates when imported' -Context 'DNS Unmanaged .reg export output'
    $dnsRegRemoveDocument = [System.IO.File]::ReadAllText($dnsRegRemovePath, [System.Text.Encoding]::Unicode)
    Assert-TextContains -Text $dnsRegRemoveDocument -Expected '"DnsOverHttpsMode"=-' -Context 'DNS Unmanaged .reg export'
    Assert-TextContains -Text $dnsRegRemoveDocument -Expected '"DnsOverHttpsTemplates"=-' -Context 'DNS Unmanaged .reg export'
    $dnsRegAutomaticPath = Join-Path $tempRoot 'dns-automatic.reg'
    & $scriptPath -Platform Windows -OnlyFeature Rewards -ProfileRoot $missingProfileRoot -DnsOverHttps Automatic -ExportPolicyPath $dnsRegAutomaticPath *>&1 | Out-Null
    $dnsRegAutomaticDocument = [System.IO.File]::ReadAllText($dnsRegAutomaticPath, [System.Text.Encoding]::Unicode)
    Assert-TextContains -Text $dnsRegAutomaticDocument -Expected '"DnsOverHttpsMode"="automatic"' -Context 'DNS Automatic .reg export'
    Assert-TextContains -Text $dnsRegAutomaticDocument -Expected '"DnsOverHttpsTemplates"=-' -Context 'DNS Automatic .reg export'
    $dnsJsonExportPath = Join-Path $tempRoot 'dns-automatic-export.json'
    $dnsJsonExportOutput = (& $scriptPath -Platform Linux -OnlyFeature Rewards -DnsOverHttps Automatic -ExportPolicyPath $dnsJsonExportPath *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsJsonExportOutput -Expected 'export cannot remove policies. Remove DnsOverHttpsTemplates' -Context 'DNS JSON export warning'

    # iOS exports reject DNS control even when it only removes policies.
    $dnsIosRejected = ''
    try {
        & $scriptPath -Platform iOS -OnlyFeature Rewards -DnsOverHttps Unmanaged -ExportPolicyPath (Join-Path $tempRoot 'dns-ios.mobileconfig') | Out-Null
    }
    catch {
        $dnsIosRejected = $_.Exception.Message
    }
    Assert-TextContains -Text $dnsIosRejected -Expected 'DnsOverHttpsMode' -Context 'iOS DNS Unmanaged export rejection'

    # Invalid DNS control combinations stop before anything is planned.
    $dnsErrorCases = @(
        @{ Arguments = @{ DnsOverHttps = 'Secure' }; Expected = 'needs -DnsOverHttpsTemplates' },
        @{ Arguments = @{ DnsOverHttpsTemplates = $dnsResolver }; Expected = 'needs -DnsOverHttps Secure or Automatic' },
        @{ Arguments = @{ DnsOverHttps = 'Off'; DnsOverHttpsTemplates = $dnsResolver }; Expected = 'has no effect with -DnsOverHttps Off' },
        @{ Arguments = @{ DnsOverHttps = 'Unmanaged'; DnsOverHttpsTemplates = $dnsResolver }; Expected = 'cannot be combined with -DnsOverHttps Unmanaged' },
        @{ Arguments = @{ DnsOverHttps = 'Secure'; DnsOverHttpsTemplates = 'http://insecure.invalid/dns-query' }; Expected = 'is not an https:// URI' },
        @{ Arguments = @{ DnsOverHttps = 'Secure'; DnsOverHttpsTemplates = 'https://dns.example/dns query' }; Expected = 'is not an https:// URI' },
        @{ Arguments = @{ DnsOverHttps = 'Secure'; DnsOverHttpsTemplates = 'https:///dns-query' }; Expected = 'is not an https:// URI' },
        @{ Arguments = @{ DnsOverHttps = 'Secure'; DnsOverHttpsTemplates = 'https://' }; Expected = 'is not an https:// URI' }
    )
    # `powershell -File` and BraveDebloat.exe pass a comma-separated list as one string.
    $dnsSecondResolver = 'https://cloudflare-dns.com/dns-query'
    $dnsCommaOutput = (& $scriptPath -Platform Linux -PolicyPath $dnsPolicyPath -OnlyFeature Rewards -DnsOverHttps Secure -DnsOverHttpsTemplates "$dnsResolver,$dnsSecondResolver" *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsCommaOutput -Expected "Would set DnsOverHttpsTemplates = $dnsResolver $dnsSecondResolver" -Context 'comma-separated DNS templates'
    $dnsTemplatedOutput = (& $scriptPath -Platform Linux -PolicyPath $dnsPolicyPath -OnlyFeature Rewards -DnsOverHttps Secure -DnsOverHttpsTemplates "https://dns.google/dns-query{?dns},$dnsSecondResolver" *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsTemplatedOutput -Expected "Would set DnsOverHttpsTemplates = https://dns.google/dns-query{?dns} $dnsSecondResolver" -Context 'comma-separated RFC 8484 DNS templates'
    # After a query string, ",https://" could be part of the URL or a second resolver, so it is rejected, not guessed.
    foreach ($dnsAmbiguousTemplate in @('https://dns.example/dns-query?upstreams=https://one.example,https://two.example', "https://resolver.example/dns-query?token=x,$dnsSecondResolver")) {
        $dnsAmbiguousRejected = $false
        try {
            & $scriptPath -Platform Linux -PolicyPath $dnsPolicyPath -OnlyFeature Rewards -DnsOverHttps Secure -DnsOverHttpsTemplates $dnsAmbiguousTemplate *>&1 | Out-Null
        }
        catch {
            $dnsAmbiguousRejected = $_.Exception.Message -like '*comma before https://*'
        }
        if (-not $dnsAmbiguousRejected) {
            throw "Ambiguous DNS template $dnsAmbiguousTemplate was not rejected."
        }
    }

    $dnsTemplateVariantOutput = (& $scriptPath -Platform Linux -PolicyPath $dnsPolicyPath -OnlyFeature Rewards -DnsOverHttps Secure -DnsOverHttpsTemplates 'https://dns.google/dns-query{?dns}' *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dnsTemplateVariantOutput -Expected 'Would set DnsOverHttpsTemplates = https://dns.google/dns-query{?dns}' -Context 'DNS template with URI variable'
    foreach ($dnsErrorCase in $dnsErrorCases) {
        $dnsErrorMessage = ''
        $dnsErrorArguments = $dnsErrorCase.Arguments
        try {
            & $scriptPath -Platform Linux -PolicyPath $dnsPolicyPath -OnlyFeature Rewards @dnsErrorArguments | Out-Null
        }
        catch {
            $dnsErrorMessage = $_.Exception.Message
        }
        Assert-TextContains -Text $dnsErrorMessage -Expected $dnsErrorCase.Expected -Context "DNS control error for $(($dnsErrorArguments.GetEnumerator() | ForEach-Object { "-$($_.Key) $($_.Value)" }) -join ' ')"
    }

    # `powershell -File` and the BraveDebloat.exe launcher pass "News,LeoAI" as one literal string.
    $commaExcludeOutput = (& $scriptPath -Preset Extreme -ExcludeFeature 'News,LeoAI' -List *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $commaExcludeOutput -Expected 'BraveRewardsDisabled' -Context 'comma-separated -ExcludeFeature output'
    Assert-TextDoesNotContain -Text $commaExcludeOutput -Unexpected 'BraveNewsDisabled' -Context 'comma-separated -ExcludeFeature output'
    Assert-TextDoesNotContain -Text $commaExcludeOutput -Unexpected 'BraveAIChatEnabled' -Context 'comma-separated -ExcludeFeature output'
    $commaOnlyOutput = (& $scriptPath -OnlyFeature 'Rewards, Wallet' -List *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $commaOnlyOutput -Expected 'BraveRewardsDisabled' -Context 'comma-separated -OnlyFeature output'
    Assert-TextContains -Text $commaOnlyOutput -Expected 'BraveWalletDisabled' -Context 'comma-separated -OnlyFeature output'
    Assert-TextDoesNotContain -Text $commaOnlyOutput -Unexpected 'BraveVPNDisabled' -Context 'comma-separated -OnlyFeature output'

    # install.ps1 from a local release archive: checksum verification, extraction, upgrades that keep backups/.
    $installScriptPath = Join-Path $root 'install.ps1'
    $installRoot = Join-Path $tempRoot 'Install'
    New-Item -ItemType Directory -Path $installRoot -Force | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    function New-FakeReleaseArchive {
        param([string]$Version, [string]$Folder, [switch]$IncludeBackups)
        $treeRoot = Join-Path $Folder "tree-$Version"
        $tree = Join-Path $treeRoot "BraveDebloater-v$Version"
        New-Item -ItemType Directory -Path (Join-Path $tree 'src') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $tree 'Invoke-BraveDebloat.ps1') -Value "`$ToolVersion = '$Version'" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $tree "src/Release-$Version.ps1") -Value '# release file' -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $tree 'LICENSE') -Value 'MIT' -Encoding ASCII
        if ($IncludeBackups) {
            New-Item -ItemType Directory -Path (Join-Path $tree 'backups') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $tree 'backups/archive.json') -Value '{}' -Encoding UTF8
        }
        $archivePath = Join-Path $Folder "BraveDebloater-v$Version.zip"
        [System.IO.Compression.ZipFile]::CreateFromDirectory($treeRoot, $archivePath)
        $hash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()
        Set-Content -LiteralPath (Join-Path $Folder 'SHA256SUMS.txt') -Value "$hash  BraveDebloater-v$Version.zip" -Encoding ASCII
        return $archivePath
    }
    $firstArchiveFolder = Join-Path $installRoot 'first'
    New-Item -ItemType Directory -Path $firstArchiveFolder -Force | Out-Null
    $firstArchive = New-FakeReleaseArchive -Version '9.9.9' -Folder $firstArchiveFolder
    $installDestination = Join-Path $installRoot 'Destination'
    $installOutput = (& $installScriptPath -ArchivePath $firstArchive -Destination $installDestination *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $installOutput -Expected 'Checksum OK: BraveDebloater-v9.9.9.zip' -Context 'install.ps1 first install output'
    Assert-TextContains -Text $installOutput -Expected "Installed BraveDebloater 9.9.9 to $installDestination" -Context 'install.ps1 first install output'
    Assert-TextContains -Text $installOutput -Expected 'Nothing is written until you add -Apply.' -Context 'install.ps1 first install output'
    if (-not (Test-Path -LiteralPath (Join-Path $installDestination 'src/Release-9.9.9.ps1'))) {
        throw 'install.ps1 did not extract the release tree into the destination.'
    }

    # ~ in -Destination and -ArchivePath means the home folder, as in other PowerShell paths, not a folder named ~.
    $fileSystemProvider = Get-PSProvider -PSProvider FileSystem
    $originalFileSystemHome = $fileSystemProvider.Home
    Push-Location -LiteralPath $tempRoot
    try {
        $fileSystemProvider.Home = $installRoot
        $tildeInstallOutput = (& $installScriptPath -ArchivePath '~/first/BraveDebloater-v9.9.9.zip' -ChecksumPath '~/first/SHA256SUMS.txt' -Destination '~/TildeDestination' *>&1 | Out-String -Width 4096)
    }
    finally {
        $fileSystemProvider.Home = $originalFileSystemHome
        Pop-Location
    }
    Assert-TextContains -Text $tildeInstallOutput -Expected "Installed BraveDebloater 9.9.9 to $(Join-Path $installRoot 'TildeDestination')" -Context 'install.ps1 with ~ paths'
    if (Test-Path -LiteralPath (Join-Path $tempRoot '~')) {
        throw 'install.ps1 created a folder named ~ instead of using the home folder.'
    }

    $installDrive = 'BDInstall' + [guid]::NewGuid().ToString('N')
    New-PSDrive -Name $installDrive -PSProvider FileSystem -Root $installRoot | Out-Null
    try {
        $driveInstallOutput = (& $installScriptPath -ArchivePath "${installDrive}:/first/BraveDebloater-v9.9.9.zip" -ChecksumPath "${installDrive}:/first/SHA256SUMS.txt" -Destination "${installDrive}:/DriveDestination" *>&1 | Out-String -Width 4096)
        Assert-TextContains -Text $driveInstallOutput -Expected "Installed BraveDebloater 9.9.9 to $(Join-Path $installRoot 'DriveDestination')" -Context 'install.ps1 with filesystem drive paths'
        if (-not (Test-Path -LiteralPath (Join-Path $installRoot 'DriveDestination/src/Release-9.9.9.ps1'))) {
            throw 'install.ps1 did not resolve a filesystem PSDrive.'
        }
    }
    finally {
        Remove-PSDrive -Name $installDrive
    }

    Push-Location -LiteralPath $tempRoot
    try {
        foreach ($providerName in @('Env', 'Variable')) {
            foreach ($parameterName in @('Destination', 'ArchivePath', 'ChecksumPath')) {
                $providerArguments = @{ ArchivePath = $firstArchive; Destination = (Join-Path $installRoot 'InvalidProviderDestination') }
                $providerArguments[$parameterName] = "${providerName}:ProviderDestination"
                $providerMessage = ''
                try { & $installScriptPath @providerArguments *> $null }
                catch { $providerMessage = $_.Exception.Message }
                if ($providerMessage -notlike '*must be a filesystem path*') {
                    throw "install.ps1 accepted or misreported $providerName in ${parameterName}: $providerMessage"
                }
                if ((Test-Path -LiteralPath (Join-Path $tempRoot 'ProviderDestination')) -or (Test-Path -LiteralPath (Join-Path $installRoot 'InvalidProviderDestination'))) {
                    throw 'install.ps1 wrote a destination for a non-filesystem provider path.'
                }
            }
        }
    }
    finally {
        Pop-Location
    }

    # The printed Set-Location line must work when pasted, even for folders with an apostrophe or brackets.
    $quotedInstallDestination = Join-Path $installRoot "it's [quoted] dir"
    $quotedInstallOutput = (& $installScriptPath -ArchivePath $firstArchive -Destination $quotedInstallDestination *>&1 | Out-String -Width 4096)
    $printedSetLocation = [regex]::Match($quotedInstallOutput, '(?m)^\s*(Set-Location .+?)\s*$').Groups[1].Value
    Push-Location -LiteralPath $tempRoot
    try {
        Invoke-Expression $printedSetLocation
        if ((Get-Location).ProviderPath -ne $quotedInstallDestination) {
            throw "install.ps1 printed '$printedSetLocation', which went to '$((Get-Location).ProviderPath)' instead of $quotedInstallDestination."
        }
    }
    finally {
        Pop-Location
    }

    New-Item -ItemType Directory -Path (Join-Path $installDestination 'backups') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $installDestination 'backups/keep.json') -Value '{}' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $installDestination 'notes.txt') -Value 'mine' -Encoding UTF8
    $secondArchiveFolder = Join-Path $installRoot 'second'
    New-Item -ItemType Directory -Path $secondArchiveFolder -Force | Out-Null
    $secondArchive = New-FakeReleaseArchive -Version '9.9.10' -Folder $secondArchiveFolder
    Set-Content -LiteralPath (Join-Path $installDestination 'backups/custom.ps1') -Value '# private script' -Encoding UTF8
    $unblockedScripts = New-Object System.Collections.Generic.List[string]
    $upgradeOutput = & {
        # Record the files without requiring NTFS alternate data streams on the test volume.
        function Unblock-File { process { [void]$unblockedScripts.Add($_.Name) } }
        & $installScriptPath -ArchivePath $secondArchive -Destination $installDestination *>&1 | Out-String -Width 4096
    }
    if ($env:OS -eq 'Windows_NT' -and ($unblockedScripts -contains 'custom.ps1' -or $unblockedScripts -notcontains 'Release-9.9.10.ps1')) {
        throw 'install.ps1 must unblock only the scripts in the verified release.'
    }
    Assert-TextContains -Text $upgradeOutput -Expected 'Updated BraveDebloater 9.9.9 -> 9.9.10' -Context 'install.ps1 upgrade output'
    Assert-TextContains -Text $upgradeOutput -Expected 'Existing backups were kept.' -Context 'install.ps1 upgrade output'
    foreach ($keptPath in @('backups/keep.json', 'notes.txt', 'src/Release-9.9.10.ps1')) {
        if (-not (Test-Path -LiteralPath (Join-Path $installDestination $keptPath))) {
            throw "install.ps1 upgrade lost $keptPath."
        }
    }
    if (Test-Path -LiteralPath (Join-Path $installDestination 'src/Release-9.9.9.ps1')) {
        throw 'install.ps1 upgrade left a stale file inside a replaced folder.'
    }

    $withBackupsArchive = New-FakeReleaseArchive -Version '9.9.11' -Folder (Join-Path $installRoot 'with-backups') -IncludeBackups
    $backupConflict = ''
    try { & $installScriptPath -ArchivePath $withBackupsArchive -Destination $installDestination *> $null }
    catch { $backupConflict = $_.Exception.Message }
    if ($backupConflict -notlike '*backups*' -or -not (Test-Path -LiteralPath (Join-Path $installDestination 'backups/keep.json')) -or
        -not (Test-Path -LiteralPath (Join-Path $installDestination 'src/Release-9.9.10.ps1'))) {
        throw 'install.ps1 must reject an archive containing backups/ before changing the existing install.'
    }

    # A folder that only holds backups/ (tool files deleted, backups kept) is reinstalled into, keeping the backups.
    $backupsOnlyDestination = Join-Path $installRoot 'BackupsOnly'
    New-Item -ItemType Directory -Path (Join-Path $backupsOnlyDestination 'backups') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $backupsOnlyDestination 'backups/keep.json') -Value '{}' -Encoding UTF8
    $backupsOnlyOutput = (& $installScriptPath -ArchivePath $firstArchive -Destination $backupsOnlyDestination *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $backupsOnlyOutput -Expected "Installed BraveDebloater 9.9.9 to $backupsOnlyDestination" -Context 'install.ps1 into a backups-only folder'
    if (-not (Test-Path -LiteralPath (Join-Path $backupsOnlyDestination 'backups/keep.json'))) {
        throw 'install.ps1 lost backups when reinstalling into a backups-only folder.'
    }
    # A file named backups is not the preserved backups folder, so the destination still counts as not empty.
    $backupsFileDestination = Join-Path $installRoot 'BackupsFile'
    New-Item -ItemType Directory -Path $backupsFileDestination -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $backupsFileDestination 'backups') -Value 'not a folder' -Encoding UTF8
    $backupsFileRejected = $false
    try {
        & $installScriptPath -ArchivePath $firstArchive -Destination $backupsFileDestination *>&1 | Out-Null
    }
    catch {
        $backupsFileRejected = $_.Exception.Message -like '*is not empty*'
    }
    if (-not $backupsFileRejected) {
        throw 'install.ps1 installed into a folder whose only entry is a file named backups.'
    }
    # Backups/ is the tool's backups/ folder only on a case-insensitive filesystem; elsewhere it is unrelated content.
    $backupsCaseDestination = Join-Path $installRoot 'BackupsCase'
    New-Item -ItemType Directory -Path (Join-Path $backupsCaseDestination 'Backups') -Force | Out-Null
    $caseInsensitiveFileSystem = [System.IO.Directory]::Exists((Join-Path $backupsCaseDestination 'backups'))
    $backupsCaseRejected = $false
    try {
        & $installScriptPath -ArchivePath $firstArchive -Destination $backupsCaseDestination *>&1 | Out-Null
    }
    catch {
        $backupsCaseRejected = $_.Exception.Message -like '*is not empty*'
    }
    if ($caseInsensitiveFileSystem -and $backupsCaseRejected) {
        throw 'install.ps1 refused a folder whose only entry is Backups/, which is the backups folder on this case-insensitive filesystem.'
    }
    if (-not $caseInsensitiveFileSystem -and -not $backupsCaseRejected) {
        throw 'install.ps1 installed into a folder whose only entry is Backups/, which is unrelated content on this case-sensitive filesystem.'
    }

    # A failed upgrade must leave the previous install intact. Windows blocks moving a file that is open
    # without FileShare.Delete, which fails the swap after staging (LICENSE is only moved, never read, so
    # the lock cannot trip the version detection first); elsewhere a read-only destination fails the
    # staging copy before anything is touched. Root ignores permissions, so that case is skipped.
    $rollbackDestination = Join-Path $installRoot 'Rollback'
    & $installScriptPath -ArchivePath $firstArchive -Destination $rollbackDestination *> $null
    New-Item -ItemType Directory -Path (Join-Path $rollbackDestination 'backups') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $rollbackDestination 'backups/keep.json') -Value '{}' -Encoding UTF8
    $rollbackLock = $null
    $rollbackReadOnly = $false
    if ($env:OS -eq 'Windows_NT') {
        $rollbackLock = [System.IO.File]::Open((Join-Path $rollbackDestination 'LICENSE'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
    }
    elseif ((& id -u) -ne '0') {
        & chmod 555 $rollbackDestination
        $rollbackReadOnly = $true
    }
    if ($null -ne $rollbackLock -or $rollbackReadOnly) {
        $rollbackMessage = ''
        try {
            & $installScriptPath -ArchivePath $secondArchive -Destination $rollbackDestination *> $null
        }
        catch {
            $rollbackMessage = $_.Exception.Message
        }
        finally {
            if ($null -ne $rollbackLock) {
                $rollbackLock.Dispose()
            }
            if ($rollbackReadOnly) {
                & chmod 755 $rollbackDestination
            }
        }
        if ($null -ne $rollbackLock) {
            Assert-TextContains -Text $rollbackMessage -Expected 'The previous files were restored and nothing changed.' -Context "install.ps1 failed swap (got: $rollbackMessage)"
        }
        else {
            Assert-TextContains -Text $rollbackMessage -Expected 'The existing files were not touched.' -Context "install.ps1 failed staging copy (got: $rollbackMessage)"
        }
        if ((Get-Content -LiteralPath (Join-Path $rollbackDestination 'Invoke-BraveDebloat.ps1') -Raw) -notmatch '9\.9\.9') {
            throw 'install.ps1 left a failed upgrade half applied (entrypoint changed).'
        }
        if (-not (Test-Path -LiteralPath (Join-Path $rollbackDestination 'src/Release-9.9.9.ps1')) -or (Test-Path -LiteralPath (Join-Path $rollbackDestination 'src/Release-9.9.10.ps1'))) {
            throw 'install.ps1 left a failed upgrade half applied (src changed).'
        }
        if (-not (Test-Path -LiteralPath (Join-Path $rollbackDestination 'backups/keep.json'))) {
            throw 'install.ps1 lost backups during a failed upgrade.'
        }
        if (@(Get-ChildItem -LiteralPath $rollbackDestination -Force -Filter '.install-*').Count -ne 0) {
            throw 'install.ps1 left staging folders behind after a failed upgrade.'
        }
    }

    $tamperedChecksumPath = Join-Path $installRoot 'tampered-SHA256SUMS.txt'
    Set-Content -LiteralPath $tamperedChecksumPath -Value ('{0}  BraveDebloater-v9.9.9.zip' -f ('0' * 64)) -Encoding ASCII
    $installErrorCases = @(
        @{ Arguments = @{ ArchivePath = $firstArchive; ChecksumPath = $tamperedChecksumPath }; Expected = 'Checksum mismatch for BraveDebloater-v9.9.9.zip' },
        @{ Arguments = @{ ArchivePath = $firstArchive; ChecksumPath = (Join-Path $secondArchiveFolder 'SHA256SUMS.txt') }; Expected = 'has no SHA256 entry for BraveDebloater-v9.9.9.zip' },
        @{ Arguments = @{ ArchivePath = $firstArchive; Version = '9.9.9' }; Expected = '-Version has no effect with -ArchivePath' },
        @{ Arguments = @{ ArchivePath = (Join-Path $installRoot 'missing.zip') }; Expected = 'Archive not found' }
    )
    foreach ($installErrorCase in $installErrorCases) {
        $installErrorMessage = ''
        $installErrorArguments = $installErrorCase.Arguments
        try {
            & $installScriptPath -Destination (Join-Path $installRoot 'ErrorDestination') @installErrorArguments *> $null
        }
        catch {
            $installErrorMessage = $_.Exception.Message
        }
        Assert-TextContains -Text $installErrorMessage -Expected $installErrorCase.Expected -Context "install.ps1 error for $(($installErrorArguments.Keys | Sort-Object) -join ', ')"
    }
    if (Test-Path -LiteralPath (Join-Path $installRoot 'ErrorDestination/Invoke-BraveDebloat.ps1')) {
        throw 'install.ps1 installed files although a check failed.'
    }
    if ((Get-Content -LiteralPath (Join-Path $installDestination 'Invoke-BraveDebloat.ps1') -Raw) -notmatch "9\.9\.10") {
        throw 'install.ps1 changed an existing install while a check failed.'
    }
    $foreignDestination = Join-Path $installRoot 'Foreign'
    New-Item -ItemType Directory -Path $foreignDestination -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $foreignDestination 'other.txt') -Value 'not ours' -Encoding UTF8
    $foreignMessage = ''
    try {
        & $installScriptPath -ArchivePath $firstArchive -Destination $foreignDestination *> $null
    }
    catch {
        $foreignMessage = $_.Exception.Message
    }
    Assert-TextContains -Text $foreignMessage -Expected 'does not contain Invoke-BraveDebloat.ps1' -Context 'install.ps1 non-empty foreign destination'
    if (Test-Path -LiteralPath (Join-Path $foreignDestination 'Invoke-BraveDebloat.ps1')) {
        throw 'install.ps1 wrote into a folder that is not a BraveDebloater install.'
    }

    # New-PackageManifests.ps1 writes the winget manifests and the Scoop manifest from SHA256SUMS.txt.
    $packageRoot = Join-Path $tempRoot 'Packages'
    New-Item -ItemType Directory -Path $packageRoot -Force | Out-Null
    $packageChecksumPath = Join-Path $packageRoot 'SHA256SUMS.txt'
    Set-Content -LiteralPath $packageChecksumPath -Value @(
        ('{0}  BraveDebloater-v1.2.3.zip' -f ('a' * 64)),
        ('{0}  BraveDebloater-v1.2.3-windows.zip' -f ('b' * 64))
    ) -Encoding ASCII
    $packageScoopPath = Join-Path $packageRoot 'scoop/bravedebloater.json'
    $packageWingetPath = Join-Path $packageRoot 'winget'
    & (Join-Path $root 'scripts/New-PackageManifests.ps1') -Version v1.2.3 -ChecksumPath $packageChecksumPath -ReleaseDate 2026-01-02 -WingetOutputPath $packageWingetPath -ScoopManifestPath $packageScoopPath *> $null
    $wingetDirectory = Join-Path $packageWingetPath 'o/osfv/BraveDebloater/1.2.3'
    $installerManifest = Get-Content -LiteralPath (Join-Path $wingetDirectory 'osfv.BraveDebloater.installer.yaml') -Raw
    foreach ($expectedLine in @(
            'PackageIdentifier: osfv.BraveDebloater',
            'PackageVersion: 1.2.3',
            'InstallerType: zip',
            'NestedInstallerType: portable',
            'RelativeFilePath: BraveDebloat.exe',
            'ArchiveBinariesDependOnPath: true',
            'ReleaseDate: 2026-01-02',
            'InstallerUrl: https://github.com/osfv/BraveDebloater/releases/download/v1.2.3/BraveDebloater-v1.2.3-windows.zip',
            ('InstallerSha256: {0}' -f ('B' * 64)),
            'ManifestVersion: 1.28.0')) {
        Assert-TextContains -Text $installerManifest -Expected $expectedLine -Context 'winget installer manifest'
    }
    $versionManifest = Get-Content -LiteralPath (Join-Path $wingetDirectory 'osfv.BraveDebloater.yaml') -Raw
    Assert-TextContains -Text $versionManifest -Expected 'ManifestType: version' -Context 'winget version manifest'
    Assert-TextContains -Text $versionManifest -Expected 'DefaultLocale: en-US' -Context 'winget version manifest'
    $localeManifest = Get-Content -LiteralPath (Join-Path $wingetDirectory 'osfv.BraveDebloater.locale.en-US.yaml') -Raw
    Assert-TextContains -Text $localeManifest -Expected 'ManifestType: defaultLocale' -Context 'winget locale manifest'
    Assert-TextContains -Text $localeManifest -Expected 'License: MIT' -Context 'winget locale manifest'
    Assert-TextContains -Text $localeManifest -Expected 'ReleaseNotesUrl: https://github.com/osfv/BraveDebloater/releases/tag/v1.2.3' -Context 'winget locale manifest'
    $generatedScoop = Get-Content -LiteralPath $packageScoopPath -Raw | ConvertFrom-Json
    if ([string]$generatedScoop.version -ne '1.2.3' -or [string]$generatedScoop.hash -ne ('a' * 64) -or [string]$generatedScoop.extract_dir -ne 'BraveDebloater-v1.2.3') {
        throw 'New-PackageManifests.ps1 wrote a Scoop manifest with the wrong version, hash, or extract_dir.'
    }
    $scoopBytes = [System.IO.File]::ReadAllBytes($packageScoopPath)
    if ($scoopBytes.Length -ge 3 -and $scoopBytes[0] -eq 0xef -and $scoopBytes[1] -eq 0xbb -and $scoopBytes[2] -eq 0xbf) {
        throw 'New-PackageManifests.ps1 wrote a UTF-8 BOM.'
    }
    # Releases without a Windows zip only get the Scoop manifest.
    Set-Content -LiteralPath $packageChecksumPath -Value ('{0}  BraveDebloater-v1.2.4.zip' -f ('c' * 64)) -Encoding ASCII
    $scoopOnlyOutput = (& (Join-Path $root 'scripts/New-PackageManifests.ps1') -Version 1.2.4 -ChecksumPath $packageChecksumPath -WingetOutputPath $packageWingetPath -ScoopManifestPath $packageScoopPath *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $scoopOnlyOutput -Expected 'no winget manifests were written' -Context 'New-PackageManifests.ps1 without a Windows zip'
    if (Test-Path -LiteralPath (Join-Path $packageWingetPath 'o/osfv/BraveDebloater/1.2.4')) {
        throw 'New-PackageManifests.ps1 wrote winget manifests without a Windows zip hash.'
    }

    # The committed Scoop manifest must point at a real release layout.
    $committedScoop = Get-Content -LiteralPath (Join-Path $root 'packaging/scoop/bravedebloater.json') -Raw | ConvertFrom-Json
    $committedScoopVersion = [string]$committedScoop.version
    if ($committedScoopVersion -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') {
        throw "packaging/scoop/bravedebloater.json has an invalid version '$committedScoopVersion'."
    }
    if ([string]$committedScoop.url -ne "https://github.com/osfv/BraveDebloater/releases/download/v$committedScoopVersion/BraveDebloater-v$committedScoopVersion.zip") {
        throw 'packaging/scoop/bravedebloater.json url does not match its version.'
    }
    if ([string]$committedScoop.extract_dir -ne "BraveDebloater-v$committedScoopVersion") {
        throw 'packaging/scoop/bravedebloater.json extract_dir does not match its version.'
    }
    if ([string]$committedScoop.hash -notmatch '^[0-9a-f]{64}$') {
        throw 'packaging/scoop/bravedebloater.json hash is not a lowercase SHA256.'
    }
    if ([string]$committedScoop.bin[0][0] -ne 'Invoke-BraveDebloat.ps1' -or [string]$committedScoop.persist -ne 'backups') {
        throw 'packaging/scoop/bravedebloater.json must shim Invoke-BraveDebloat.ps1 and persist backups.'
    }

    # An existing value that restore would reject must stop the apply before anything is written,
    # otherwise the printed undo command cannot bring the original value back.
    $unrestorablePolicyPath = Join-Path $tempRoot 'unrestorable-policy.json'
    $unrestorableBackupDirectory = Join-Path $tempRoot 'UnrestorableBackups'
    $unrestorableOriginal = '{"BraveRewardsDisabled":"true"}'
    [System.IO.File]::WriteAllText($unrestorablePolicyPath, $unrestorableOriginal, $utf8NoBom)
    $unrestorableOutput = ''
    try {
        $unrestorableOutput = (& $scriptPath -Platform Linux -PolicyPath $unrestorablePolicyPath -OnlyFeature Rewards -BackupDirectory $unrestorableBackupDirectory -Apply *>&1 | Out-String -Width 4096)
    }
    catch {
        $unrestorableOutput = $_.Exception.Message
    }
    Assert-TextContains -Text $unrestorableOutput -Expected 'could not be backed up in a restorable form' -Context 'unrestorable current value apply'
    if ([System.IO.File]::ReadAllText($unrestorablePolicyPath, $utf8NoBom) -ne $unrestorableOriginal) {
        throw 'Apply changed a policy value whose backup could not be restored.'
    }
    if ((Test-Path -LiteralPath $unrestorableBackupDirectory) -and @(Get-ChildItem -LiteralPath $unrestorableBackupDirectory -Filter 'BraveDebloater-*.json').Count -gt 0) {
        throw 'Apply wrote a backup that restore validation would reject.'
    }

    # A profile patch whose parent is null or a scalar must be skipped instead of crashing or
    # replacing that parent value.
    $blockedProfileRoot = Join-Path $tempRoot 'BlockedProfileRoot'
    $blockedProfileDirectory = Join-Path $blockedProfileRoot 'Default'
    New-Item -ItemType Directory -Path $blockedProfileDirectory -Force | Out-Null
    $blockedPreferences = Join-Path $blockedProfileDirectory 'Preferences'
    $blockedOriginal = '{"brave":{"today":null,"new_tab_page":"x","rewards":null,"brave_ads":7,"wallet":{"Show_Wallet_Icon_On_Toolbar":true}}}'
    [System.IO.File]::WriteAllText($blockedPreferences, $blockedOriginal, $utf8NoBom)
    $blockedOutput = (& $scriptPath -Platform Linux -PolicyPath (Join-Path $tempRoot 'blocked-policy.json') -OnlyFeature News,NewTabBackgrounds,Rewards,Wallet -IncludeProfilePreferences -ProfileRoot $blockedProfileRoot -BackupDirectory (Join-Path $tempRoot 'BlockedBackups') -Apply *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $blockedOutput -Expected 'a key differs in capitalization' -Context 'case-sensitive profile patch warning'
    Assert-TextContains -Text $blockedOutput -Expected 'because a parent value is not a JSON object' -Context 'blocked profile patch warning'
    Assert-TextContains -Text $blockedOutput -Expected 'Skipping brave.rewards.enabled' -Context 'blocked profile patch warning without createMissing'
    if ([System.IO.File]::ReadAllText($blockedPreferences, $utf8NoBom) -ne $blockedOriginal) {
        throw 'Profile cleanup replaced a non-object parent value.'
    }

    # Profile folders that normalize to the same backup name must not overwrite each other's copy.
    $sameNameProfileRoot = Join-Path $tempRoot 'SameNameProfileRoot'
    $sameNameBackupDirectory = Join-Path $tempRoot 'SameNameBackups'
    $sameNamePolicyPath = Join-Path $tempRoot 'same-name-policy.json'
    foreach ($sameNameProfile in @('Profile 1', 'Profile_1')) {
        $sameNameDirectory = Join-Path $sameNameProfileRoot $sameNameProfile
        New-Item -ItemType Directory -Path $sameNameDirectory -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $sameNameDirectory 'Preferences'), "{`"brave`":{`"rewards`":{`"enabled`":true}},`"marker`":`"$sameNameProfile`"}", $utf8NoBom)
    }
    & $scriptPath -Platform Linux -PolicyPath $sameNamePolicyPath -OnlyFeature Rewards -IncludeProfilePreferences -ProfileRoot $sameNameProfileRoot -BackupDirectory $sameNameBackupDirectory -Apply *>&1 | Out-Null
    $sameNameBackup = @(Get-ChildItem -LiteralPath $sameNameBackupDirectory -Filter 'BraveDebloater-*.json')[0].FullName
    $sameNameProfileFiles = @((Get-Content -LiteralPath $sameNameBackup -Raw | ConvertFrom-Json).profileFiles)
    if ($sameNameProfileFiles.Count -ne 2 -or @($sameNameProfileFiles.backupPath | Select-Object -Unique).Count -ne 2) {
        throw 'Profiles with colliding safe names shared one Preferences backup file.'
    }
    & $scriptPath -UndoFromBackup $sameNameBackup -PolicyPath $sameNamePolicyPath -ProfileRoot $sameNameProfileRoot -Apply *>&1 | Out-Null
    foreach ($sameNameProfile in @('Profile 1', 'Profile_1')) {
        $sameNameRestored = [System.IO.File]::ReadAllText((Join-Path (Join-Path $sameNameProfileRoot $sameNameProfile) 'Preferences'), $utf8NoBom) | ConvertFrom-Json
        if ($sameNameRestored.marker -ne $sameNameProfile -or $sameNameRestored.brave.rewards.enabled -ne $true) {
            throw "Restore did not bring back the original Preferences for '$sameNameProfile'."
        }
    }

    # Profile writes honor ShouldProcess, so a declined -Confirm or -WhatIf leaves the file alone.
    function Test-ProfileCleanupWhatIf {
        param([string]$ProfileRootPath)

        $ProjectRoot = $root
        . (Join-Path $root 'src/Common.ps1')
        . (Join-Path $root 'src/Manifest.ps1')
        . (Join-Path $root 'src/ProfilePreferences.ps1')
        Invoke-ProfilePreferenceCleanup -Root $ProfileRootPath -Manifest (Get-Manifest) -BackupPath (Join-Path $tempRoot 'whatif-backup.json') -SelectedFeatureIds @('Rewards') -UseFeatureFilter -DoApply -WhatIf *>&1 | Out-Null
    }
    $whatIfProfileRoot = Join-Path $tempRoot 'WhatIfProfileRoot'
    New-Item -ItemType Directory -Path (Join-Path $whatIfProfileRoot 'Default') -Force | Out-Null
    $whatIfPreferences = Join-Path (Join-Path $whatIfProfileRoot 'Default') 'Preferences'
    $whatIfOriginal = '{"brave":{"rewards":{"enabled":true}}}'
    [System.IO.File]::WriteAllText($whatIfPreferences, $whatIfOriginal, $utf8NoBom)
    Test-ProfileCleanupWhatIf -ProfileRootPath $whatIfProfileRoot
    if ([System.IO.File]::ReadAllText($whatIfPreferences, $utf8NoBom) -ne $whatIfOriginal) {
        throw 'Profile cleanup wrote Preferences even though ShouldProcess declined the change.'
    }
    if (@(Get-ChildItem -LiteralPath $tempRoot -Filter 'whatif-backup*').Count -gt 0) {
        throw 'Profile cleanup created a profile backup even though ShouldProcess declined the change.'
    }

    $reportRoot = Join-Path $tempRoot 'Report & Run'
    New-Item -ItemType Directory -Path $reportRoot -Force | Out-Null
    $reportPolicyPath = Join-Path $reportRoot 'policy.json'
    [System.IO.File]::WriteAllText($reportPolicyPath, '{"BraveRewardsDisabled": true}', $utf8NoBom)
    $reportBackupDirectory = Join-Path $reportRoot 'backups'
    $dryRunReportPath = Join-Path $reportRoot 'dry-run.html'
    $dryRunReportOutput = (& $scriptPath -Platform Linux -OnlyFeature Rewards,Wallet -PolicyPath $reportPolicyPath -BackupDirectory $reportBackupDirectory -ReportPath $dryRunReportPath -NoOpenReport *>&1 | Out-String -Width 4096)
    Assert-TextContains -Text $dryRunReportOutput -Expected 'Report written to' -Context '-ReportPath dry-run output'
    $dryRunReport = [System.IO.File]::ReadAllText($dryRunReportPath)
    Assert-TextContains -Text $dryRunReport -Expected 'Dry run' -Context 'dry-run report'
    Assert-TextContains -Text $dryRunReport -Expected 'data:image/png;base64,' -Context 'dry-run report logo'
    Assert-TextContains -Text $dryRunReport -Expected '<code>BraveWalletDisabled</code>' -Context 'dry-run report'
    Assert-TextContains -Text $dryRunReport -Expected '1 already set' -Context 'dry-run report'
    Assert-TextDoesNotContain -Text $dryRunReport -Unexpected 'starring it on GitHub' -Context 'dry-run report'
    Assert-TextContains -Text $dryRunReport -Expected 'Report &amp; Run' -Context 'dry-run report path escaping'
    Assert-TextDoesNotContain -Text $dryRunReport -Unexpected 'Report & Run' -Context 'dry-run report path escaping'
    if ([System.IO.File]::ReadAllText($reportPolicyPath) -ne '{"BraveRewardsDisabled": true}') {
        throw '-ReportPath dry run changed the policy file.'
    }
    if (Test-Path -LiteralPath $reportBackupDirectory) {
        throw '-ReportPath dry run created a backup directory.'
    }

    $whatIfReportPath = Join-Path $reportRoot 'whatif.html'
    & $scriptPath -Platform Linux -OnlyFeature Rewards -PolicyPath $reportPolicyPath -BackupDirectory $reportBackupDirectory -ReportPath $whatIfReportPath -NoOpenReport -Apply -WhatIf *>&1 | Out-Null
    if (Test-Path -LiteralPath $whatIfReportPath) {
        throw '-ReportPath wrote a report under -WhatIf.'
    }
    & $scriptPath -Platform Linux -OnlyFeature Rewards -PolicyPath $reportPolicyPath -BackupDirectory $reportBackupDirectory -ReportPath $whatIfReportPath -NoOpenReport -WhatIf *>&1 | Out-Null
    if (Test-Path -LiteralPath $whatIfReportPath) {
        throw '-ReportPath wrote a report under -WhatIf without -Apply.'
    }

    $reportProfileRoot = Join-Path $reportRoot 'ProfileRoot'
    New-Item -ItemType Directory -Path (Join-Path $reportProfileRoot 'Default') -Force | Out-Null
    $reportPreferences = Join-Path (Join-Path $reportProfileRoot 'Default') 'Preferences'
    [System.IO.File]::WriteAllText($reportPreferences, '{"brave":{"rewards":{"enabled":true}}}', $utf8NoBom)
    $profileReportPath = Join-Path $reportRoot 'profile.html'
    & $scriptPath -Platform Linux -OnlyFeature Rewards -PolicyPath $reportPolicyPath -BackupDirectory $reportBackupDirectory -IncludeProfilePreferences -ProfileRoot $reportProfileRoot -ReportPath $profileReportPath -NoOpenReport *>&1 | Out-Null
    $profileReport = [System.IO.File]::ReadAllText($profileReportPath)
    Assert-TextContains -Text $profileReport -Expected 'Profile Default' -Context 'profile preferences report'
    Assert-TextContains -Text $profileReport -Expected '<code>brave.rewards.enabled</code>' -Context 'profile preferences report'
    Assert-TextContains -Text $profileReport -Expected '1 change would be made' -Context 'profile preferences report count'
    Assert-TextContains -Text $profileReport -Expected 'true &rarr; false' -Context 'profile preferences report value'

    # JSON null and object values must show as JSON, not as an empty string or a PowerShell type name.
    foreach ($priorCase in @(
            @{ Json = '{"brave":{"rewards":{"enabled":null}}}'; Expected = 'null &rarr; false' },
            @{ Json = '{"brave":{"rewards":{"enabled":{"a":1}}}}'; Expected = '{&quot;a&quot;:1} &rarr; false' }
        )) {
        [System.IO.File]::WriteAllText($reportPreferences, $priorCase.Json, $utf8NoBom)
        & $scriptPath -Platform Linux -OnlyFeature Rewards -PolicyPath $reportPolicyPath -BackupDirectory $reportBackupDirectory -IncludeProfilePreferences -ProfileRoot $reportProfileRoot -ReportPath $profileReportPath -NoOpenReport *>&1 | Out-Null
        Assert-TextContains -Text ([System.IO.File]::ReadAllText($profileReportPath)) -Expected $priorCase.Expected -Context 'profile preferences report prior JSON value'
    }

    # Skipped profile cleanup must be visible in the standalone report, not only in console warnings.
    [System.IO.File]::WriteAllText($reportPreferences, '{not json', $utf8NoBom)
    & $scriptPath -Platform Linux -OnlyFeature Rewards -PolicyPath $reportPolicyPath -BackupDirectory $reportBackupDirectory -IncludeProfilePreferences -ProfileRoot $reportProfileRoot -ReportPath $profileReportPath -NoOpenReport *>&1 | Out-Null
    $skippedProfileReport = [System.IO.File]::ReadAllText($profileReportPath)
    Assert-TextContains -Text $skippedProfileReport -Expected 'Invalid Preferences file.' -Context 'invalid profile file report row'
    Assert-TextContains -Text $skippedProfileReport -Expected '1 skipped.' -Context 'invalid profile file report lead'
    Assert-TextContains -Text $skippedProfileReport -Expected 'some cleanup skipped' -Context 'invalid profile file report footer'
    $emptyProfileRoot = Join-Path $reportRoot 'EmptyProfileRoot'
    New-Item -ItemType Directory -Path $emptyProfileRoot -Force | Out-Null
    & $scriptPath -Platform Linux -OnlyFeature Rewards -PolicyPath $reportPolicyPath -BackupDirectory $reportBackupDirectory -IncludeProfilePreferences -ProfileRoot $emptyProfileRoot -ReportPath $profileReportPath -NoOpenReport *>&1 | Out-Null
    Assert-TextContains -Text ([System.IO.File]::ReadAllText($profileReportPath)) -Expected 'No Preferences files found.' -Context 'missing profile files report row'
    [System.IO.File]::WriteAllText($reportPreferences, '{"brave":{"rewards":{"enabled":true}}}', $utf8NoBom)

    $applyReportPath = Join-Path $reportRoot 'applied.html'
    & $scriptPath -Platform Linux -OnlyFeature Rewards,Wallet -PolicyPath $reportPolicyPath -BackupDirectory $reportBackupDirectory -ReportPath $applyReportPath -NoOpenReport -Apply -Confirm:$false *>&1 | Out-Null
    $applyReport = [System.IO.File]::ReadAllText($applyReportPath)
    Assert-TextContains -Text $applyReport -Expected 'Applied' -Context 'apply report'
    Assert-TextContains -Text $applyReport -Expected '-UndoFromBackup' -Context 'apply report undo command'
    Assert-TextContains -Text $applyReport -Expected 'Invoke-BraveDebloat.ps1' -Context 'apply report undo command'
    Assert-TextContains -Text $applyReport -Expected '2 changes were made' -Context 'apply report status'
    Assert-TextContains -Text $applyReport -Expected '<a href="https://github.com/osfv/BraveDebloater" target="_blank" rel="noopener">starring it on GitHub</a>' -Context 'apply report star link'

    foreach ($badReportCommand in @(
            { & $scriptPath -Platform Linux -OnlyFeature Rewards -PolicyPath $reportPolicyPath -ReportPath (Join-Path $reportRoot 'report.txt') | Out-Null },
            { & $scriptPath -Platform Linux -OnlyFeature Rewards -List -ReportPath (Join-Path $reportRoot 'list.html') | Out-Null }
        )) {
        $rejected = $false
        try { & $badReportCommand *>&1 | Out-Null } catch { $rejected = $true }
        if (-not $rejected) {
            throw '-ReportPath accepted a non-HTML path or a non-run mode.'
        }
    }

    function Test-RunReportEscaping {
        . (Join-Path $root 'src/Reports.ps1')
        $html = ConvertTo-RunReportHtml -Report ([pscustomobject]@{
                Mode = 'Apply'; ToolVersion = '0.0.0'; GeneratedAt = 'now'; LogoDataUri = $null; Details = [ordered]@{ 'Target' = '<b>x</b>' }
                Rows = @([pscustomobject]@{ Kind = 'Policy'; Name = '<script>alert(1)</script>'; Feature = ''; Reason = '"quoted"'; Before = '<i>old</i>'; NewValue = '1'; Status = 'Set' })
                UndoCommand = ".\Invoke-BraveDebloat.ps1 -UndoFromBackup 'C:\a&b\x.json' -Apply"; UndoText = ''
            })
        Assert-TextDoesNotContain -Text $html -Unexpected '<script>alert(1)</script>' -Context 'report escaping'
        Assert-TextDoesNotContain -Text $html -Unexpected '<b>x</b>' -Context 'report escaping'
        Assert-TextContains -Text $html -Expected '&lt;script&gt;alert(1)&lt;/script&gt;' -Context 'report escaping'
        Assert-TextContains -Text $html -Expected 'C:\a&amp;b\x.json' -Context 'report undo escaping'
        Assert-TextDoesNotContain -Text $html -Unexpected '<i>old</i>' -Context 'report value escaping'
    }
    Test-RunReportEscaping

    # A -NoBackup preview must not promise a backup or an undo command for the matching apply run.
    $noBackupReportPath = Join-Path $reportRoot 'no-backup.html'
    & $scriptPath -Platform Linux -OnlyFeature Rewards -PolicyPath $reportPolicyPath -NoBackup -ReportPath $noBackupReportPath -NoOpenReport *>&1 | Out-Null
    $noBackupReport = [System.IO.File]::ReadAllText($noBackupReportPath)
    Assert-TextContains -Text $noBackupReport -Expected 'Backup: None (-NoBackup)' -Context '-NoBackup preview report'
    Assert-TextContains -Text $noBackupReport -Expected 'Scope: LocalMachine' -Context 'Linux preview report'
    Assert-TextContains -Text $noBackupReport -Expected 'writes no backup' -Context '-NoBackup preview report'
    Assert-TextDoesNotContain -Text $noBackupReport -Unexpected 'Written on -Apply' -Context '-NoBackup preview report'
    Assert-TextDoesNotContain -Text $noBackupReport -Unexpected 'the report will include the undo command' -Context '-NoBackup preview report'

    function Test-LinuxDefaults {
        . (Join-Path $root 'src/Common.ps1')
        . (Join-Path $root 'src/PlatformPolicy.ps1')
        . (Join-Path $root 'src/Reports.ps1')

        # An absolute XDG_CONFIG_HOME moves the Brave profile folder; a relative one is ignored.
        $savedConfigHome = $env:XDG_CONFIG_HOME
        $savedSudoUid = $env:SUDO_UID
        try {
            # These cases expect HOME, also when the checks themselves run under sudo.
            $env:SUDO_UID = $null
            $env:XDG_CONFIG_HOME = '/custom/config'
            $xdgRoot = Get-DefaultProfileRoot -PlatformName Linux -Channel Beta
            if ($xdgRoot -cne (Join-Path '/custom/config' 'BraveSoftware/Brave-Browser-Beta')) {
                throw "Linux profile root ignored XDG_CONFIG_HOME: $xdgRoot"
            }
            $env:XDG_CONFIG_HOME = 'relative/config'
            $relativeRoot = Get-DefaultProfileRoot -PlatformName Linux
            if (-not [string]::IsNullOrWhiteSpace($HOME) -and $relativeRoot -cne (Join-Path $HOME '.config/BraveSoftware/Brave-Browser')) {
                throw "Linux profile root used a relative XDG_CONFIG_HOME: $relativeRoot"
            }
        }
        finally {
            $env:XDG_CONFIG_HOME = $savedConfigHome
            $env:SUDO_UID = $savedSudoUid
        }

        # Under sudo, HOME is root's folder, but the profile to clean belongs to the user who ran sudo.
        function Test-SudoProfileRoot {
            param([string]$SudoUid, [bool]$IsRoot, [string]$Entry, [string]$ExpectedHome)
            function Test-IsAdministrator { return $IsRoot }
            function Get-PasswdEntry { param([string]$UserId) return $Entry }
            $savedSudoUid = $env:SUDO_UID
            $savedConfigHome = $env:XDG_CONFIG_HOME
            try {
                $env:SUDO_UID = $SudoUid
                $env:XDG_CONFIG_HOME = $null
                $sudoHome = Get-SudoUserHome
                $sudoRoot = Get-DefaultProfileRoot -PlatformName Linux
                $sudoNote = Get-SudoProfileRootNote -PlatformName Linux -ProfileRoot $sudoRoot
                $env:XDG_CONFIG_HOME = '/custom/config'
                $xdgRoot = Get-DefaultProfileRoot -PlatformName Linux
                $xdgNote = Get-SudoProfileRootNote -PlatformName Linux -ProfileRoot $xdgRoot
            }
            finally {
                $env:SUDO_UID = $savedSudoUid
                $env:XDG_CONFIG_HOME = $savedConfigHome
            }
            if ($sudoHome -cne $ExpectedHome) {
                throw "SUDO_UID '$SudoUid' (root: $IsRoot, passwd: '$Entry') resolved to home '$sudoHome' instead of '$ExpectedHome'."
            }
            if ([bool]$ExpectedHome -ne $sudoNote.Contains('who ran sudo') -or $xdgNote -ne '') {
                throw "SUDO_UID '$SudoUid' (root: $IsRoot) got the wrong profile root note: '$sudoNote' / '$xdgNote'"
            }
            $expectedBase = if ($ExpectedHome) { $ExpectedHome } else { $HOME }
            if (-not [string]::IsNullOrWhiteSpace($expectedBase) -and $sudoRoot -cne (Join-Path $expectedBase '.config/BraveSoftware/Brave-Browser')) {
                throw "SUDO_UID '$SudoUid' (root: $IsRoot) got the Linux profile root '$sudoRoot'."
            }
            if ($xdgRoot -cne (Join-Path '/custom/config' 'BraveSoftware/Brave-Browser')) {
                throw "An absolute XDG_CONFIG_HOME did not win over the sudo user's home: $xdgRoot"
            }
        }
        $aliceEntry = 'alice:x:1000:1000:Alice:/home/alice:/bin/bash'
        Test-SudoProfileRoot -SudoUid '1000' -IsRoot $true -Entry $aliceEntry -ExpectedHome '/home/alice'
        Test-SudoProfileRoot -SudoUid '1000' -IsRoot $true -Entry 'CORP\alice:*:1000:1000::/home/alice:/bin/bash' -ExpectedHome '/home/alice'
        Test-SudoProfileRoot -SudoUid '1000' -IsRoot $false -Entry $aliceEntry -ExpectedHome ''
        Test-SudoProfileRoot -SudoUid '' -IsRoot $true -Entry $aliceEntry -ExpectedHome ''
        Test-SudoProfileRoot -SudoUid '0' -IsRoot $true -Entry 'root:x:0:0:root:/root:/bin/bash' -ExpectedHome ''
        Test-SudoProfileRoot -SudoUid '1000' -IsRoot $true -Entry '' -ExpectedHome ''
        Test-SudoProfileRoot -SudoUid '1000' -IsRoot $true -Entry 'bob:x:1001:1001::/home/bob:/bin/bash' -ExpectedHome ''
        Test-SudoProfileRoot -SudoUid '1000' -IsRoot $true -Entry 'alice:x:1000:1000::relative/home:/bin/bash' -ExpectedHome ''
        Test-SudoProfileRoot -SudoUid '1000;id' -IsRoot $true -Entry $aliceEntry -ExpectedHome ''

        # Where sudo needs no password (CI runners), check the real thing with a read-only run.
        $sudoWorks = $false
        if ((Get-Variable -Name IsLinux -Scope Global -ErrorAction SilentlyContinue) -and $IsLinux -and [Environment]::UserName -ne 'root' -and (Get-Command -Name sudo -CommandType Application -ErrorAction SilentlyContinue)) {
            & sudo -n true 2>$null
            $sudoWorks = $LASTEXITCODE -eq 0
            $global:LASTEXITCODE = 0
        }
        if ($sudoWorks) {
            $sudoEnvironment = @('XDG_CONFIG_HOME=')
            if ($env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT) {
                $sudoEnvironment += "DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=$($env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT)"
            }
            $sudoDoctorOutput = (& sudo -n env @sudoEnvironment (Get-Process -Id $PID).Path -NoProfile -File $scriptPath -Doctor -BackupDirectory $doctorBackupDirectory 2>&1 | Out-String -Width 4096)
            $global:LASTEXITCODE = 0
            Assert-TextContains -Text $sudoDoctorOutput -Expected (Join-Path (Get-PasswdEntry -UserId ([string](& /usr/bin/id -u))).Split(':')[5] '.config/BraveSoftware/Brave-Browser') -Context 'sudo -Doctor profile root'
        }

        # xdg-open must receive a report path with spaces as one argument.
        if ([System.IO.Path]::DirectorySeparatorChar -eq '\' -or (Test-Path -LiteralPath '/usr/bin/open')) {
            return
        }
        $openRoot = Join-Path $tempRoot 'Open Report'
        $openBin = Join-Path $openRoot 'bin'
        New-Item -ItemType Directory -Path $openBin -Force | Out-Null
        $openLog = Join-Path $openRoot 'opened.log'
        $openTarget = Join-Path $openRoot 'my report.html'
        [System.IO.File]::WriteAllText($openTarget, '<html></html>')
        $fakeOpener = Join-Path $openBin 'xdg-open'
        # The fake opener renames a finished file into place, so the log is never read half written.
        [System.IO.File]::WriteAllText($fakeOpener, "#!/bin/sh`nprintf '%s\n' `"`$#`" `"`$1`" > '$openLog.tmp' && mv '$openLog.tmp' '$openLog'`n")
        & chmod 755 $fakeOpener
        $savedPath = $env:PATH
        $savedCi = $env:CI
        $savedDisplay = $env:DISPLAY
        try {
            $env:PATH = "$openBin$([System.IO.Path]::PathSeparator)$savedPath"
            $env:CI = $null
            $env:DISPLAY = ':0'
            if (-not (Open-RunReport -Path $openTarget)) {
                throw 'Open-RunReport did not start xdg-open.'
            }
            for ($attempt = 0; $attempt -lt 50 -and -not (Test-Path -LiteralPath $openLog); $attempt++) {
                Start-Sleep -Milliseconds 100
            }
            $opened = @(Get-Content -LiteralPath $openLog)
            if ($opened.Count -ne 2 -or $opened[0] -ne '1' -or $opened[1] -cne $openTarget) {
                throw "xdg-open did not receive the report path as one argument: $($opened -join ' | ')"
            }
        }
        finally {
            $env:PATH = $savedPath
            $env:CI = $savedCi
            $env:DISPLAY = $savedDisplay
        }
    }
    Test-LinuxDefaults

    # The weekly template check's publish step, with git and gh replaced by a recorder.
    $publishScript = Join-Path $root 'scripts/Publish-PolicyTemplateUpdate.ps1'
    $publishRoot = Join-Path $tempRoot 'TemplatePublish'
    New-Item -ItemType Directory -Path $publishRoot -Force | Out-Null
    $publishSummary = Join-Path $publishRoot 'summary.md'
    [System.IO.File]::WriteAllText($publishSummary, "Brave policy templates: 156.1.99.33 -> 156.1.100.5`n")
    $publishCalls = New-Object System.Collections.Generic.List[string]
    $publishScenario = @{}
    $publishRunner = {
        param([string]$Name, [string[]]$Arguments)
        $line = "$Name $($Arguments -join ' ')"
        [void]$publishCalls.Add($line)
        $exitCode = 0
        $text = ''
        if ($line -like 'gh pr list *') { $text = $publishScenario.PullRequests }
        elseif ($line -like 'gh api *issues*') { $text = $publishScenario.Issues }
        elseif ($line -like 'git fetch *') { $exitCode = $publishScenario.FetchExitCode }
        elseif ($line -like 'git log *') { $text = $publishScenario.BranchAuthors }
        elseif ($line -like 'gh pr create *') { $exitCode = $publishScenario.CreateExitCode; $text = $publishScenario.CreateText }
        [pscustomobject]@{ ExitCode = $exitCode; Text = [string]$text }
    }.GetNewClosure()
    function Invoke-TemplatePublish {
        param([hashtable]$Scenario = @{}, [switch]$Unchanged)
        $publishCalls.Clear()
        $publishScenario.Clear()
        $defaults = @{ PullRequests = ''; Issues = ''; FetchExitCode = 1; BranchAuthors = ''; CreateExitCode = 0; CreateText = 'https://github.com/osfv/BraveDebloater/pull/9' }
        foreach ($key in @($defaults.Keys) + @($Scenario.Keys)) {
            $publishScenario[$key] = if ($Scenario.ContainsKey($key)) { $Scenario[$key] } else { $defaults[$key] }
        }
        $workDirectory = Join-Path $publishRoot ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
        $output = & $publishScript -Version '156.1.100.5' -Repository 'osfv/BraveDebloater' -TemplatesChanged:(-not $Unchanged) -SummaryPath $publishSummary -WorkDirectory $workDirectory -ToolRunner $publishRunner *>&1 | Out-String -Width 4096
        [pscustomobject]@{ Calls = ($publishCalls -join "`n"); Output = $output; WorkDirectory = $workDirectory }
    }
    $openPullRequest = '{"number":7,"url":"https://github.com/osfv/BraveDebloater/pull/7"}'
    $trackingIssue = '{"number":5,"body":"<!-- brave-policy-template-check -->\nold"}'
    $markedPullRequest = '{"number":3,"body":"<!-- brave-policy-template-check -->","pull_request":{"url":"x"}}'
    $blockedText = 'pull request create failed: GraphQL: GitHub Actions is not permitted to create or approve pull requests (createPullRequest)'

    $publish = Invoke-TemplatePublish
    Assert-TextContains -Text $publish.Calls -Expected 'git push --force origin automation/policy-templates' -Context 'template publish'
    Assert-TextContains -Text $publish.Calls -Expected 'gh pr create --repo osfv/BraveDebloater --base main --head automation/policy-templates --title Update Brave policy templates to 156.1.100.5' -Context 'template publish'
    Assert-TextDoesNotContain -Text $publish.Calls -Unexpected 'gh issue' -Context 'template publish'

    # A pull request whose body carries the marker is not the tracking issue.
    $publish = Invoke-TemplatePublish -Scenario @{ CreateExitCode = 1; CreateText = $blockedText; Issues = $markedPullRequest }
    Assert-TextContains -Text $publish.Calls -Expected 'gh issue create --repo osfv/BraveDebloater --title Brave policy templates 156.1.100.5 are available' -Context 'blocked template publish'
    Assert-TextDoesNotContain -Text $publish.Calls -Unexpected 'gh issue close' -Context 'blocked template publish'
    Assert-TextContains -Text $publish.Output -Expected '::warning::GitHub Actions may not open pull requests' -Context 'blocked template publish output'
    $publishIssueBody = [System.IO.File]::ReadAllText((Join-Path $publish.WorkDirectory 'policy-template-issue.md'))
    Assert-TextContains -Text $publishIssueBody -Expected '<!-- brave-policy-template-check -->' -Context 'tracking issue body'
    Assert-TextContains -Text $publishIssueBody -Expected 'https://github.com/osfv/BraveDebloater/compare/main...automation/policy-templates?expand=1' -Context 'tracking issue body'
    Assert-TextContains -Text $publishIssueBody -Expected 'Brave policy templates: 156.1.99.33 -> 156.1.100.5' -Context 'tracking issue body'

    $publish = Invoke-TemplatePublish -Scenario @{ CreateExitCode = 1; CreateText = $blockedText; Issues = "$markedPullRequest`n$trackingIssue" }
    Assert-TextContains -Text $publish.Calls -Expected 'gh issue edit 5 --repo osfv/BraveDebloater' -Context 'blocked template publish with an open issue'
    Assert-TextDoesNotContain -Text $publish.Calls -Unexpected 'gh issue create' -Context 'blocked template publish with an open issue'

    $publish = Invoke-TemplatePublish -Scenario @{ PullRequests = $openPullRequest; Issues = $trackingIssue }
    Assert-TextContains -Text $publish.Calls -Expected 'gh pr edit 7 --repo osfv/BraveDebloater' -Context 'template publish with an open pull request'
    Assert-TextContains -Text $publish.Calls -Expected 'gh issue close 5 --repo osfv/BraveDebloater' -Context 'template publish with an open pull request'
    Assert-TextDoesNotContain -Text $publish.Calls -Unexpected 'gh pr create' -Context 'template publish with an open pull request'

    $publish = Invoke-TemplatePublish -Scenario @{ FetchExitCode = 0; BranchAuthors = "41898282+github-actions[bot]@users.noreply.github.com`nmaintainer@example.com"; PullRequests = $openPullRequest; Issues = $trackingIssue }
    Assert-TextDoesNotContain -Text $publish.Calls -Unexpected 'git push' -Context 'template publish over maintainer commits'
    Assert-TextContains -Text $publish.Calls -Expected 'gh pr comment 7 --repo osfv/BraveDebloater' -Context 'template publish over maintainer commits'
    Assert-TextContains -Text $publish.Calls -Expected 'gh issue close 5 --repo osfv/BraveDebloater' -Context 'template publish over maintainer commits'

    $publish = Invoke-TemplatePublish -Unchanged -Scenario @{ Issues = $trackingIssue }
    Assert-TextContains -Text $publish.Calls -Expected 'gh issue close 5 --repo osfv/BraveDebloater' -Context 'unchanged templates with an open issue'
    Assert-TextDoesNotContain -Text $publish.Calls -Unexpected 'git ' -Context 'unchanged templates with an open issue'

    $publishRejected = $false
    try {
        Invoke-TemplatePublish -Scenario @{ CreateExitCode = 1; CreateText = 'HTTP 502: Bad Gateway' } | Out-Null
    }
    catch {
        $publishRejected = $true
        Assert-TextContains -Text $_.Exception.Message -Expected 'HTTP 502' -Context 'template publish with another pull request failure'
    }
    if (-not $publishRejected) {
        throw 'The template publish step reported through an issue after a pull request failure other than the Actions setting.'
    }

    & (Join-Path $root 'tests/WriteSafety.ps1') -TempRoot (Join-Path $tempRoot 'WriteSafety')
    Write-Host 'Behavior checks passed.'
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}
