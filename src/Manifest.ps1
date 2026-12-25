#requires -Version 5.1

function Get-Manifest {
    $manifestPath = Join-Path (Join-Path $ProjectRoot 'config') 'policies.json'
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        throw "Cannot find policy manifest at $manifestPath."
    }

    return (Get-JsonFileContent -Path $manifestPath)
}

function Get-MacOSSkippedPolicies {
    param($Support, [string[]]$Names, [switch]$RecommendedOnly)

    $skipped = [ordered]@{}
    foreach ($name in $Names) {
        if ($Support.unsupported -contains $name) {
            $skipped[$name] = 'Brave does not support this policy on macOS.'
        }
        elseif ($RecommendedOnly -and $Support.recommended -notcontains $name) {
            $skipped[$name] = 'Requires a configuration profile on macOS.'
        }
    }
    return $skipped
}

function Get-DeprecatedPolicyNames {
    param([Parameter(Mandatory = $true)]$Manifest)

    $names = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Manifest.PSObject.Properties['deprecatedPolicies']) {
        return $names.ToArray()
    }

    foreach ($name in @($Manifest.deprecatedPolicies)) {
        $text = [string]$name
        if (-not [string]::IsNullOrWhiteSpace($text)) {
            Add-StringIfMissing -List $names -Value $text
        }
    }

    return $names.ToArray()
}

function Resolve-PresetPolicies {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][hashtable]$Presets,
        [hashtable]$Seen = @{}
    )

    if (-not $Presets.ContainsKey($Name)) {
        throw "Unknown preset '$Name'."
    }
    if ($Seen.ContainsKey($Name)) {
        throw "Preset cycle detected at '$Name'."
    }

    $Seen[$Name] = $true
    $resolved = New-Object System.Collections.Generic.List[string]

    foreach ($entry in @($Presets[$Name])) {
        if ($entry -isnot [string]) {
            throw "Preset '$Name' contains a non-string entry."
        }

        if ($entry.StartsWith('@')) {
            $childName = $entry.Substring(1)
            foreach ($childPolicy in Resolve-PresetPolicies -Name $childName -Presets $Presets -Seen ($Seen.Clone())) {
                if (-not $resolved.Contains($childPolicy)) {
                    [void]$resolved.Add($childPolicy)
                }
            }
        }
        elseif (-not $resolved.Contains($entry)) {
            [void]$resolved.Add($entry)
        }
    }

    return $resolved.ToArray()
}

function Get-FeatureMap {
    param([object[]]$Features)

    $map = @{}
    foreach ($feature in @($Features)) {
        $id = [string]$feature.id
        if ([string]::IsNullOrWhiteSpace($id)) {
            throw 'Feature entry is missing an id.'
        }
        if ($map.ContainsKey($id)) {
            throw "Duplicate feature id '$id'."
        }
        $map[$id] = $feature
    }
    return $map
}

function Get-FeaturePolicies {
    param([Parameter(Mandatory = $true)]$Feature)

    return @($Feature.policies) | ForEach-Object { [string]$_ }
}

function Test-FeatureSelectedByPolicy {
    param(
        [Parameter(Mandatory = $true)]$Feature,
        [Parameter(Mandatory = $true)]$PolicyNames,
        [Parameter(Mandatory = $true)][string]$PresetName
    )

    $policies = @(Get-FeaturePolicies -Feature $Feature)
    if ($policies.Count -eq 0) {
        return (@($Feature.defaultPresets) -contains $PresetName)
    }

    foreach ($policyName in $policies) {
        if (-not $PolicyNames.Contains($policyName)) {
            return $false
        }
    }
    return $true
}

function Assert-FeatureNames {
    param(
        [string[]]$Names,
        [Parameter(Mandatory = $true)][hashtable]$FeatureMap
    )

    foreach ($name in @($Names)) {
        if ([string]::IsNullOrWhiteSpace([string]$name)) {
            continue
        }
        if (-not $FeatureMap.ContainsKey($name)) {
            $available = ($FeatureMap.Keys | Sort-Object) -join ', '
            throw "Unknown feature '$name'. Run -ListFeatures to see descriptions. Available feature names: $available"
        }
    }
}

function Get-NormalizedFeatureName {
    param([string[]]$Names)

    # `powershell -File script.ps1 -ExcludeFeature News,LeoAI` (and the BraveDebloat.exe launcher)
    # hand over the literal string "News,LeoAI", so comma-separated entries are split here too.
    $normalized = New-Object System.Collections.Generic.List[string]
    foreach ($name in @($Names)) {
        foreach ($part in (([string]$name) -split '[,\s]+')) {
            if (-not $part) {
                continue
            }
            Add-StringIfMissing -List $normalized -Value $part
        }
    }
    return $normalized.ToArray()
}

function Assert-FeatureReferences {
    param(
        [object[]]$Features,
        [Parameter(Mandatory = $true)][hashtable]$PolicyDefinitions
    )

    foreach ($feature in @($Features)) {
        foreach ($policyName in Get-FeaturePolicies -Feature $feature) {
            if (-not $PolicyDefinitions.ContainsKey($policyName)) {
                throw "Feature '$($feature.id)' references undefined policy '$policyName'."
            }
        }
    }
}

function Set-FeatureSelection {
    param(
        [Parameter(Mandatory = $true)]$Feature,
        [Parameter(Mandatory = $true)]$PolicyNames,
        [Parameter(Mandatory = $true)]$SelectedFeatureIds,
        [Parameter(Mandatory = $true)][bool]$Selected
    )

    $featureId = [string]$Feature.id
    if ($Selected) {
        Add-StringIfMissing -List $SelectedFeatureIds -Value $featureId
        foreach ($policyName in Get-FeaturePolicies -Feature $Feature) {
            Add-StringIfMissing -List $PolicyNames -Value $policyName
        }
        return
    }

    Remove-StringFromList -List $SelectedFeatureIds -Value $featureId
    foreach ($policyName in Get-FeaturePolicies -Feature $Feature) {
        Remove-StringFromList -List $PolicyNames -Value $policyName
    }
}

function Read-FeatureChoice {
    param(
        [Parameter(Mandatory = $true)]$Feature,
        [Parameter(Mandatory = $true)][bool]$Default
    )

    $defaultLabel = if ($Default) { 'Y/n' } else { 'y/N' }
    $prompt = "Apply $($Feature.label) cleanup? [$defaultLabel]"
    while ($true) {
        $answer = Read-Host $prompt
        if ($null -eq $answer) {
            # Read-Host returns $null once redirected input runs out (scheduled tasks, CI, piped runs).
            throw '-Customize needs an answer for each feature, but no input was available. Run it in an interactive PowerShell window, or use -OnlyFeature, -IncludeFeature, or -ExcludeFeature in scripts. No changes were made.'
        }
        $answer = $answer.Trim()
        if ([string]::IsNullOrWhiteSpace($answer)) {
            return $Default
        }
        switch ($answer.ToLowerInvariant()) {
            { $_ -in @('y', 'yes') } { return $true }
            { $_ -in @('n', 'no') } { return $false }
            default { Write-Host 'Please answer y or n.' }
        }
    }
}

function Resolve-FeatureSelection {
    param(
        [object[]]$Features,
        [Parameter(Mandatory = $true)][hashtable]$FeatureMap,
        [Parameter(Mandatory = $true)]$PolicyNames,
        [Parameter(Mandatory = $true)][string]$PresetName,
        [string[]]$IncludeNames,
        [string[]]$ExcludeNames,
        [switch]$UsePrompt
    )

    $selectedFeatureIds = New-Object System.Collections.Generic.List[string]
    foreach ($feature in @($Features)) {
        if (Test-FeatureSelectedByPolicy -Feature $feature -PolicyNames $PolicyNames -PresetName $PresetName) {
            Add-StringIfMissing -List $selectedFeatureIds -Value ([string]$feature.id)
        }
    }

    if ($UsePrompt) {
        foreach ($feature in @($Features)) {
            $default = $selectedFeatureIds.Contains([string]$feature.id)
            $selected = Read-FeatureChoice -Feature $feature -Default $default
            Set-FeatureSelection -Feature $feature -PolicyNames $PolicyNames -SelectedFeatureIds $selectedFeatureIds -Selected:$selected
        }
    }

    foreach ($featureName in @($IncludeNames)) {
        if ([string]::IsNullOrWhiteSpace([string]$featureName)) {
            continue
        }
        Set-FeatureSelection -Feature $FeatureMap[$featureName] -PolicyNames $PolicyNames -SelectedFeatureIds $selectedFeatureIds -Selected:$true
    }

    foreach ($featureName in @($ExcludeNames)) {
        if ([string]::IsNullOrWhiteSpace([string]$featureName)) {
            continue
        }
        Set-FeatureSelection -Feature $FeatureMap[$featureName] -PolicyNames $PolicyNames -SelectedFeatureIds $selectedFeatureIds -Selected:$false
    }

    return $selectedFeatureIds.ToArray()
}

function Get-ProfilePatchFeatureIds {
    param(
        [Parameter(Mandatory = $true)]$Manifest,
        [string[]]$SelectedFeatureIds
    )

    # Feature ids, in manifest order, whose cleanup also includes profile Preferences patches.
    $ids = New-Object System.Collections.Generic.List[string]
    foreach ($patch in @($Manifest.profilePreferencePatches)) {
        $featureId = [string]$patch.feature
        if ([string]::IsNullOrWhiteSpace($featureId)) {
            continue
        }
        if (@($SelectedFeatureIds) -contains $featureId) {
            Add-StringIfMissing -List $ids -Value $featureId
        }
    }
    return $ids.ToArray()
}

function Get-DnsControlModeNames {
    param([Parameter(Mandatory = $true)]$Manifest)

    return @(@($Manifest.dnsControl.modes.PSObject.Properties | ForEach-Object { $_.Name }) + 'Unmanaged')
}

function Resolve-DnsControlPlan {
    param(
        [Parameter(Mandatory = $true)]$Manifest,
        [Parameter(Mandatory = $true)][string]$Mode,
        [string[]]$Templates = @(),
        [Parameter(Mandatory = $true)][hashtable]$PolicyDefinitions
    )

    # Turns -DnsOverHttps/-DnsOverHttpsTemplates into concrete policy writes or removals. The
    # manifest only names the policies and the mode strings; the values come from the user.
    $control = $Manifest.dnsControl
    $modePolicy = [string]$control.modePolicy
    $templatesPolicy = [string]$control.templatesPolicy
    foreach ($policyName in @($modePolicy, $templatesPolicy)) {
        if (-not $PolicyDefinitions.ContainsKey($policyName)) {
            throw "DNS control policy '$policyName' is missing from config/policies.json."
        }
    }

    # `powershell -File` and BraveDebloat.exe hand over "-DnsOverHttpsTemplates https://a,https://b" as one
    # string, so a comma that starts another https:// template separates entries like whitespace does. After a query
    # `?` (outside an RFC 8484 `{?dns}` variable) such a comma is ambiguous (?token=x,https://b vs
    # ?upstreams=https://a,https://b), so it is rejected instead of guessed.
    $cleanTemplates = New-Object System.Collections.Generic.List[string]
    foreach ($template in @($Templates)) {
        foreach ($part in ([string]$template -split '\s+|(?<!\?[^\s{}]*),(?=\s*https://)')) {
            if ([string]::IsNullOrWhiteSpace($part)) {
                continue
            }
            if ($part -match ',\s*https://') {
                throw "DNS-over-HTTPS template '$part' has a comma before https:// after its query string, so it is unclear whether that starts a second resolver. Separate resolvers with spaces, or write a comma that belongs to the URL as %2C."
            }
            if (-not (Test-DnsOverHttpsTemplate -Template $part)) {
                throw "DNS-over-HTTPS template '$part' is not an https:// URI with a host. Use the resolver's DoH URL, for example https://dns.quad9.net/dns-query."
            }
            Add-StringIfMissing -List $cleanTemplates -Value $part
        }
    }

    $definitions = [ordered]@{}
    $removeNames = @()
    if ($Mode -eq 'Unmanaged') {
        if ($cleanTemplates.Count -gt 0) {
            throw '-DnsOverHttpsTemplates cannot be combined with -DnsOverHttps Unmanaged, which removes the DNS policies instead of setting them.'
        }
        $removeNames = @($modePolicy, $templatesPolicy)
        $summary = 'Unmanaged. Both DNS-over-HTTPS policies are removed so Brave settings control DNS again.'
    }
    else {
        $modeProperty = $control.modes.PSObject.Properties[$Mode]
        if ($null -eq $modeProperty) {
            throw "Unknown DNS-over-HTTPS mode '$Mode'. Use one of: $((Get-DnsControlModeNames -Manifest $Manifest) -join ', ')."
        }
        $modeValue = [string]$modeProperty.Value
        if ($Mode -eq 'Off' -and $cleanTemplates.Count -gt 0) {
            throw '-DnsOverHttpsTemplates has no effect with -DnsOverHttps Off. Use Secure or Automatic to set a custom resolver.'
        }
        if ($Mode -eq 'Secure' -and $cleanTemplates.Count -eq 0) {
            throw '-DnsOverHttps Secure needs -DnsOverHttpsTemplates with at least one resolver URL, for example -DnsOverHttpsTemplates https://dns.quad9.net/dns-query.'
        }

        $definitions[$modePolicy] = New-DnsControlDefinition -Template $PolicyDefinitions[$modePolicy] -Value $modeValue
        if ($cleanTemplates.Count -gt 0) {
            $definitions[$templatesPolicy] = New-DnsControlDefinition -Template $PolicyDefinitions[$templatesPolicy] -Value ($cleanTemplates -join ' ')
            $summary = "$Mode with resolver $($cleanTemplates -join ', ')."
        }
        else {
            # Without templates, a leftover custom resolver from an earlier run would keep applying.
            $removeNames = @($templatesPolicy)
            $summary = if ($Mode -eq 'Off') { 'Off. Brave uses the system resolver without DNS-over-HTTPS.' } else { "$Mode. Brave upgrades to DNS-over-HTTPS when the system resolver supports it." }
        }
    }

    return [pscustomobject]@{
        Definitions = $definitions
        RemoveNames = $removeNames
        Summary = $summary
    }
}

function Test-DnsOverHttpsTemplate {
    param([Parameter(Mandatory = $true)][string]$Template)

    # A DoH template is an absolute https:// URI with a host; `{?dns}` variables are allowed.
    # The regex guards the authority part because older .NET parses "https:///x" as host "x".
    if ($Template -notmatch '^https://[^/\s"?#]+(/|$)') {
        return $false
    }
    $uri = $null
    if (-not [System.Uri]::TryCreate($Template, [System.UriKind]::Absolute, [ref]$uri)) {
        return $false
    }
    return ($uri.Scheme -eq 'https' -and -not [string]::IsNullOrWhiteSpace($uri.Host))
}

function New-DnsControlDefinition {
    param(
        [Parameter(Mandatory = $true)]$Template,
        [Parameter(Mandatory = $true)][string]$Value
    )

    return [pscustomobject]@{
        type = [string]$Template.type
        value = $Value
        category = [string]$Template.category
        reason = [string]$Template.reason
    }
}

function Get-UnsafePolicyValueMessage {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        $Value,
        [Parameter(Mandatory = $true)]$Manifest
    )

    # Some protection policies are safe or harmful depending on their value. Returns '' for safe values.
    $rule = $Manifest.safety.allowedValues.PSObject.Properties[$Name]
    if ($null -eq $rule) {
        return ''
    }
    foreach ($allowed in @($rule.Value)) {
        if (Test-PolicyValueMatches -ActualValue $Value -ExpectedValue $allowed -Type 'DWord') {
            return ''
        }
    }
    return "'$Name' is set to '$Value', which does not keep Brave's protection on. Safe values: $(@($rule.Value) -join ', ')."
}

function Assert-PolicySafety {
    param(
        [string[]]$PolicyNames,
        [Parameter(Mandatory = $true)]$Manifest,
        [hashtable]$PolicyDefinitions = @{}
    )

    $blockedNames = @($Manifest.safety.blockedPolicyNames)
    $blockedPatterns = @($Manifest.safety.blockedNamePatterns)

    foreach ($policyName in $PolicyNames) {
        if ($blockedNames -contains $policyName) {
            throw "Refusing to apply protected policy '$policyName'."
        }

        foreach ($pattern in $blockedPatterns) {
            if ($policyName -match $pattern) {
                throw "Refusing to apply '$policyName' because it matches protected pattern '$pattern'."
            }
        }

        if ($PolicyDefinitions.ContainsKey($policyName)) {
            $unsafeValue = Get-UnsafePolicyValueMessage -Name $policyName -Value $PolicyDefinitions[$policyName].value -Manifest $Manifest
            if ($unsafeValue) {
                throw "Refusing to apply an unsafe value. $unsafeValue"
            }
        }
    }
}

function Assert-MobilePolicySupport {
    param(
        [string]$PlatformName,
        [string[]]$PolicyNames,
        [Parameter(Mandatory = $true)]$Manifest
    )

    if ($PlatformName -ne 'iOS') {
        return
    }

    $supported = @($Manifest.platformSupport.iOS)

    $unsupported = @($PolicyNames | Where-Object { $supported -notcontains $_ })
    if ($unsupported.Count -gt 0) {
        throw "iOS/iPadOS can export only Brave's documented mobile MDM policies. unsupported selected policies: $($unsupported -join ', '). Use -OnlyFeature Rewards, News, Talk, VPN, Playlist, or LeoAI, or export this preset for another platform."
    }
}

function Get-PolicySafetyFinding {
    param(
        [object[]]$Entries,
        [Parameter(Mandatory = $true)]$Manifest
    )

    $findings = New-Object System.Collections.Generic.List[string]
    $blockedNames = @($Manifest.safety.blockedPolicyNames)
    $blockedPatterns = @($Manifest.safety.blockedNamePatterns)

    foreach ($entry in @($Entries)) {
        $policyName = [string]$entry.Name
        # An organization can turn Safe Browsing on by policy. Judge these policies by value, not by name.
        if ($null -ne $Manifest.safety.allowedValues.PSObject.Properties[$policyName]) {
            $unsafeValue = Get-UnsafePolicyValueMessage -Name $policyName -Value $entry.Value -Manifest $Manifest
            if ($unsafeValue) {
                [void]$findings.Add($unsafeValue)
            }
            continue
        }

        if ($blockedNames -contains $policyName) {
            [void]$findings.Add("Protected policy '$policyName' is present.")
            continue
        }

        foreach ($pattern in $blockedPatterns) {
            if ($policyName -match $pattern) {
                [void]$findings.Add("Policy '$policyName' matches protected pattern '$pattern'.")
                break
            }
        }
    }

    return $findings.ToArray()
}
