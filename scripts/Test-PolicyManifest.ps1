#requires -Version 5.1
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$manifestPath = Join-Path (Join-Path $root 'config') 'policies.json'
$scriptPath = Join-Path $root 'Invoke-BraveDebloat.ps1'

function Get-ObjectMap {
    param([Parameter(Mandatory = $true)]$Object)

    $map = @{}
    foreach ($property in $Object.PSObject.Properties) {
        $map[$property.Name] = $property.Value
    }
    return $map
}

function Resolve-Preset {
    param(
        [string]$Name,
        [hashtable]$Presets,
        [hashtable]$Seen = @{}
    )

    if (-not $Presets.ContainsKey($Name)) {
        throw "Unknown preset '$Name'."
    }
    if ($Seen.ContainsKey($Name)) {
        throw "Preset cycle detected at '$Name'."
    }

    $Seen[$Name] = $true
    $items = New-Object System.Collections.Generic.List[string]

    foreach ($entry in @($Presets[$Name])) {
        if ($entry -isnot [string]) {
            throw "Preset '$Name' contains a non-string entry."
        }
        if ($entry.StartsWith('@')) {
            foreach ($child in Resolve-Preset -Name $entry.Substring(1) -Presets $Presets -Seen ($Seen.Clone())) {
                if (-not $items.Contains($child)) {
                    [void]$items.Add($child)
                }
            }
        }
        elseif (-not $items.Contains($entry)) {
            [void]$items.Add($entry)
        }
    }

    return $items.ToArray()
}

function Test-PolicyTemplateVersionUpdater {
    $tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('BraveDebloaterTemplateVersion-{0}' -f [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path (Join-Path $tempRoot 'scripts') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $tempRoot 'config') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $tempRoot 'docs') -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $root 'scripts/Update-PolicyTemplateVersion.ps1') -Destination (Join-Path $tempRoot 'scripts/Update-PolicyTemplateVersion.ps1')
        Copy-Item -LiteralPath (Join-Path $root 'scripts/PolicyTemplateVersion.ps1') -Destination (Join-Path $tempRoot 'scripts/PolicyTemplateVersion.ps1')
        # Second matches, one differing in case, must survive: the updater replaces only the first match.
        $laterManifestVersion = '"example": {"policyTemplateVersion": "9.9.9.9"}, "cased": {"PolicyTemplateVersion": "8.8.8.8"}'
        Set-Content -LiteralPath (Join-Path $tempRoot 'config/policies.json') -Value ('{"policyTemplateVersion": "0.0.0.0", ' + $laterManifestVersion + '}') -Encoding UTF8
        $history = 'The manifest version in `config/policies.json` changed from `155.1.99.2` to `0.0.0.0`.'
        $laterDocLines = @('- Template version: `9.9.9.9`', '- archive `version` entry timestamp: March 3, 2003', '- Archive `VERSION` entry timestamp: March 3, 2003')
        Set-Content -LiteralPath (Join-Path $tempRoot 'docs/debloatable-validation.md') -Value (@('- Template version: `0.0.0.0`', '- Archive `VERSION` entry timestamp: January 1, 2000', '', $history, '') + $laterDocLines) -Encoding UTF8

        $zipRoot = Join-Path $tempRoot 'zip'
        New-Item -ItemType Directory -Path $zipRoot -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $zipRoot 'VERSION') -Value "PATCH=4`nBUILD=3`nMAJOR=1`nMINOR=2" -Encoding UTF8
        (Get-Item -LiteralPath (Join-Path $zipRoot 'VERSION')).LastWriteTime = [datetime]'2026-10-19T12:00:00'
        $zipPath = Join-Path $tempRoot 'template.zip'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::CreateFromDirectory($zipRoot, $zipPath)

        & (Join-Path $tempRoot 'scripts/Update-PolicyTemplateVersion.ps1') -TemplateZipPath $zipPath *> $null
        $manifestText = Get-Content -LiteralPath (Join-Path $tempRoot 'config/policies.json') -Raw
        $updated = $manifestText | ConvertFrom-Json
        if ([string]$updated.policyTemplateVersion -ne '1.2.3.4') {
            throw 'Update-PolicyTemplateVersion.ps1 did not assemble shuffled VERSION keys by name.'
        }
        if (-not $manifestText.Contains($laterManifestVersion)) {
            throw 'Update-PolicyTemplateVersion.ps1 rewrote a later policyTemplateVersion in config/policies.json.'
        }
        $doc = Get-Content -LiteralPath (Join-Path $tempRoot 'docs/debloatable-validation.md') -Raw
        if (-not $doc.Contains('- Template version: `1.2.3.4`')) {
            throw 'Update-PolicyTemplateVersion.ps1 did not record the template version in docs/debloatable-validation.md.'
        }
        if (-not $doc.Contains('- Archive `VERSION` entry timestamp: October 19, 2026')) {
            throw 'Update-PolicyTemplateVersion.ps1 did not record the VERSION entry date in docs/debloatable-validation.md.'
        }
        if (-not $doc.Contains($history)) {
            throw 'Update-PolicyTemplateVersion.ps1 rewrote the "What Changed" history in docs/debloatable-validation.md.'
        }
        foreach ($line in $laterDocLines) {
            if (-not $doc.Contains($line)) {
                throw "Update-PolicyTemplateVersion.ps1 rewrote a later evidence line in docs/debloatable-validation.md: $line"
            }
        }
        foreach ($updatedPath in @((Join-Path $tempRoot 'config/policies.json'), (Join-Path $tempRoot 'docs/debloatable-validation.md'))) {
            $bytes = [System.IO.File]::ReadAllBytes($updatedPath)
            if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xef -and $bytes[1] -eq 0xbb -and $bytes[2] -eq 0xbf) {
                throw "Update-PolicyTemplateVersion.ps1 wrote a UTF-8 BOM to $updatedPath."
            }
        }
    }
    finally {
        if (Test-Path -LiteralPath $tempRoot) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force
        }
    }
}

function Test-EntrypointShebang {
    $entrypoint = Join-Path $root 'Invoke-BraveDebloat.ps1'
    $bytes = [System.IO.File]::ReadAllBytes($entrypoint)
    $newline = [array]::IndexOf($bytes, [byte]10)
    if ($newline -lt 1 -or $bytes[$newline - 1] -eq 13) {
        throw 'Invoke-BraveDebloat.ps1 must start with an LF-terminated shebang line. Check its eol entry in .gitattributes.'
    }

    # Launch through the kernel's shebang handling, not PowerShell, so a CR in the shebang fails here.
    $onWindows = [System.IO.Path]::DirectorySeparatorChar -eq '\'
    if (-not $onWindows) {
        $output = & /bin/sh -c 'exec "$1" -Version' sh $entrypoint 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0 -or $output -notmatch 'BraveDebloater \d') {
            throw "./Invoke-BraveDebloat.ps1 -Version failed from /bin/sh (exit $LASTEXITCODE): $($output.Trim())"
        }
    }
}

function Test-PolicyTemplateComparer {
    $tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('BraveDebloaterTemplateCompare-{0}' -f [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
        $admx = '<policyDefinitions><policies>' +
            '<policy name="Kept"><parentCategory ref="Brave"/></policy>' +
            '<policy name="Kept_recommended"><parentCategory ref="Brave"/></policy>' +
            '<policy name="BrandNew"><parentCategory ref="Brave"/></policy>' +
            '<policy name="Revived"><parentCategory ref="Brave"/></policy>' +
            '<policy name="BraveRewardsDisabled"><parentCategory ref="DeprecatedPolicies"/></policy>' +
            '</policies></policyDefinitions>'
        $zipPath = Join-Path $tempRoot 'template.zip'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        # Windows PowerShell 5.1 CreateFromDirectory writes backslash entry names, so add entries by name.
        $zip = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($entry in @(@{ Name = 'VERSION'; Text = "MAJOR=2`nMINOR=0`nBUILD=0`nPATCH=1" }, @{ Name = 'windows/admx/brave.admx'; Text = $admx })) {
                $writer = New-Object System.IO.StreamWriter($zip.CreateEntry($entry.Name).Open())
                try { $writer.Write($entry.Text) } finally { $writer.Dispose() }
            }
        }
        finally {
            $zip.Dispose()
        }

        $snapshotPath = Join-Path $tempRoot 'snapshot.json'
        Set-Content -LiteralPath $snapshotPath -Value '{"templateVersion":"1.0.0.0","policies":["Kept","Gone","BraveRewardsDisabled"],"deprecatedPolicies":["Revived"]}' -Encoding UTF8
        $summaryPath = Join-Path $tempRoot 'summary.md'
        & (Join-Path $root 'scripts/Compare-PolicyTemplates.ps1') -TemplateZipPath $zipPath -SnapshotPath $snapshotPath -SummaryPath $summaryPath -Update *> $null

        $summary = [System.IO.File]::ReadAllText($summaryPath)
        foreach ($expected in @('1.0.0.0 -> 2.0.0.1', '### New policies (1)', '- `BrandNew`', '### Removed policies (1)', '- `Gone`', '### Newly deprecated policies (1)', '- `BraveRewardsDisabled` (managed by BraveDebloater)', '### No longer deprecated policies (1)', '- `Revived`', '**Action needed:**')) {
            if (-not $summary.Contains($expected)) {
                throw "Compare-PolicyTemplates.ps1 summary is missing '$expected'."
            }
        }
        if ($summary.Contains('Kept_recommended')) {
            throw 'Compare-PolicyTemplates.ps1 listed a _recommended duplicate policy.'
        }
        $updated = Get-Content -LiteralPath $snapshotPath -Raw | ConvertFrom-Json
        if ([string]$updated.templateVersion -ne '2.0.0.1' -or (@($updated.policies) -join ',') -ne 'BrandNew,Kept,Revived' -or (@($updated.deprecatedPolicies) -join ',') -ne 'BraveRewardsDisabled') {
            throw 'Compare-PolicyTemplates.ps1 -Update did not record the new snapshot.'
        }
    }
    finally {
        if (Test-Path -LiteralPath $tempRoot) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force
        }
    }
}

if (-not (Test-Path -LiteralPath $manifestPath)) {
    throw "Missing manifest: $manifestPath"
}

$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
if ([int]$manifest.schemaVersion -ne 1) {
    throw "Unsupported manifest schema version '$($manifest.schemaVersion)'."
}
if ([string]::IsNullOrWhiteSpace([string]$manifest.policyTemplateVersion)) {
    throw 'Manifest is missing policyTemplateVersion.'
}

$policies = Get-ObjectMap -Object $manifest.policies
$presets = Get-ObjectMap -Object $manifest.presets
$features = @($manifest.features)
$featureIds = New-Object System.Collections.Generic.List[string]
$blockedNames = @($manifest.safety.blockedPolicyNames)
$blockedPatterns = @($manifest.safety.blockedNamePatterns)
$platformSupport = Get-ObjectMap -Object $manifest.platformSupport
$deprecatedPolicyNames = @()
if ($null -ne $manifest.PSObject.Properties['deprecatedPolicies']) {
    $deprecatedPolicyNames = @($manifest.deprecatedPolicies)
}

foreach ($deprecatedPolicyName in $deprecatedPolicyNames) {
    if ($deprecatedPolicyName -isnot [string] -or [string]::IsNullOrWhiteSpace($deprecatedPolicyName)) {
        throw 'Manifest deprecatedPolicies must contain only non-empty strings.'
    }
    if ($policies.ContainsKey($deprecatedPolicyName)) {
        throw "Manifest must not include deprecated policy '$deprecatedPolicyName'."
    }
}

foreach ($platformName in @('Windows', 'macOS', 'Linux', 'Android', 'iOS')) {
    if (-not $platformSupport.ContainsKey($platformName)) {
        throw "Manifest platformSupport is missing '$platformName'."
    }
}

foreach ($platformName in @('Windows', 'macOS', 'Linux')) {
    if ([string]$platformSupport[$platformName] -ne 'official-template') {
        throw "Manifest platformSupport '$platformName' must be 'official-template'."
    }
}
if ([string]$platformSupport['Android'] -ne 'mdm-no-template') {
    throw "Manifest platformSupport 'Android' must be 'mdm-no-template'."
}

foreach ($presetName in $presets.Keys) {
    foreach ($policyName in Resolve-Preset -Name $presetName -Presets $presets) {
        if (-not $policies.ContainsKey($policyName)) {
            throw "Preset '$presetName' references undefined policy '$policyName'."
        }
        if ($blockedNames -contains $policyName) {
            throw "Preset '$presetName' references blocked policy '$policyName'."
        }
        foreach ($pattern in $blockedPatterns) {
            if ($policyName -match $pattern) {
                throw "Preset '$presetName' policy '$policyName' matches blocked pattern '$pattern'."
            }
        }
    }
}

foreach ($policyName in $policies.Keys) {
    $policy = $policies[$policyName]
    if (@('DWord', 'String', 'Json') -notcontains [string]$policy.type) {
        throw "Policy '$policyName' has unsupported type '$($policy.type)'."
    }
    if ([string]::IsNullOrWhiteSpace([string]$policy.reason)) {
        throw "Policy '$policyName' is missing a reason."
    }
    if ([string]::IsNullOrWhiteSpace([string]$policy.category)) {
        throw "Policy '$policyName' is missing a category."
    }
    if ($policy.type -eq 'DWord' -and $policy.value -isnot [int] -and $policy.value -isnot [long]) {
        throw "Policy '$policyName' is DWord but has non-integer value '$($policy.value)'."
    }
    if ($policy.type -eq 'DWord' -and ([long]$policy.value -lt 0 -or [long]$policy.value -gt [uint32]::MaxValue)) {
        throw "Policy '$policyName' has DWord value outside the registry range: $($policy.value)."
    }
    if ($policy.type -eq 'Json' -and $policy.value -isnot [System.Collections.IList] -and $policy.value -isnot [System.Management.Automation.PSCustomObject]) {
        throw "Policy '$policyName' is Json but does not contain an array or object."
    }
}

# Values that keep Brave's protections on, checked against the Brave template. Loosening one is a safety change.
$expectedAllowedValues = @{
    SafeBrowsingProtectionLevel = '1,2'
    SafeBrowsingEnabled = '1'
    DefaultBraveAdblockSetting = '2'
    DefaultBraveFingerprintingV2Setting = '3'
    DefaultBraveHttpsUpgradeSetting = '2,3'
    DefaultBraveReferrersSetting = '2'
}
$allowedValues = Get-ObjectMap -Object $manifest.safety.allowedValues
foreach ($name in @($expectedAllowedValues.Keys) + @($allowedValues.Keys)) {
    if (-not $allowedValues.ContainsKey($name) -or (@($allowedValues[$name]) -join ',') -cne $expectedAllowedValues[$name]) {
        throw "safety.allowedValues for '$name' must be '$($expectedAllowedValues[$name])'."
    }
    if ($policies.ContainsKey($name) -and $policies[$name].type -ne 'DWord') {
        throw "Policy '$name' must be a DWord. Brave ignores a protection level stored as text."
    }
    if ($policies.ContainsKey($name) -and @($allowedValues[$name]) -notcontains $policies[$name].value) {
        throw "Policy '$name' has unsafe value '$($policies[$name].value)'. Use one of: $(@($allowedValues[$name]) -join ', ')."
    }
}
foreach ($name in @('SafeBrowsingProtectionLevel', 'SafeBrowsingEnabled')) {
    if ($blockedNames -notcontains $name) { throw "safety.blockedPolicyNames must include '$name'." }
}

$autofill = $policies['AutofillSettings']
if ($null -eq $autofill -or $autofill.type -ne 'Json' -or $autofill.value -isnot [System.Collections.IList] -or $autofill.value.Count -ne 1 -or $autofill.value[0].url_pattern -cne '*' -or ($autofill.value[0].blocked_types -join ',') -cne 'contact_info,payments') {
    throw 'AutofillSettings must block only contact_info and payments on all sites using a structured rule.'
}
$macSupport = $manifest.macOSPolicySupport
$macNames = @($macSupport.recommended) + @($macSupport.unsupported)
if ($macSupport.unsupported -notcontains 'BackgroundModeEnabled' -or @($macNames | Select-Object -Unique).Count -ne $macNames.Count) {
    throw 'Check macOS policy support. BackgroundModeEnabled requires Windows or Linux, and each name must appear only once.'
}
foreach ($name in $macNames) {
    if (-not $policies.ContainsKey([string]$name)) { throw "Unknown policy '$name' in macOSPolicySupport." }
}
foreach ($legacyAutofill in @('AutofillCreditCardEnabled', 'AutofillAddressEnabled')) {
    if ($deprecatedPolicyNames -notcontains $legacyAutofill) { throw "Missing deprecated Autofill policy '$legacyAutofill' for backup compatibility." }
}

foreach ($policyName in @($platformSupport['iOS'])) {
    if (-not $policies.ContainsKey([string]$policyName)) {
        throw "Manifest platformSupport iOS references undefined policy '$policyName'."
    }
}

foreach ($feature in $features) {
    $featureId = [string]$feature.id
    if ([string]::IsNullOrWhiteSpace($featureId)) {
        throw 'Feature entry is missing an id.'
    }
    if ($featureIds.Contains($featureId)) {
        throw "Duplicate feature id '$featureId'."
    }
    [void]$featureIds.Add($featureId)

    if ([string]::IsNullOrWhiteSpace([string]$feature.label)) {
        throw "Feature '$featureId' is missing a label."
    }
    if ([string]::IsNullOrWhiteSpace([string]$feature.reason)) {
        throw "Feature '$featureId' is missing a reason."
    }
    if ($null -eq $feature.PSObject.Properties['policies']) {
        throw "Feature '$featureId' is missing policies."
    }

    foreach ($policyName in @($feature.policies)) {
        if (-not $policies.ContainsKey([string]$policyName)) {
            throw "Feature '$featureId' references undefined policy '$policyName'."
        }
    }
}

if ($null -eq $manifest.PSObject.Properties['dnsControl']) {
    throw 'Manifest is missing dnsControl.'
}
foreach ($dnsPolicyName in @([string]$manifest.dnsControl.modePolicy, [string]$manifest.dnsControl.templatesPolicy)) {
    if (-not $policies.ContainsKey($dnsPolicyName)) {
        throw "Manifest dnsControl references undefined policy '$dnsPolicyName'."
    }
    if ([string]$policies[$dnsPolicyName].type -ne 'String') {
        throw "Manifest dnsControl policy '$dnsPolicyName' must be a String policy."
    }
    foreach ($presetName in $presets.Keys) {
        if ((Resolve-Preset -Name $presetName -Presets $presets) -contains $dnsPolicyName) {
            throw "Preset '$presetName' must not include DNS control policy '$dnsPolicyName'; DNS is opt-in through -DnsOverHttps."
        }
    }
}
$dnsModes = @($manifest.dnsControl.modes.PSObject.Properties)
foreach ($dnsMode in $dnsModes) {
    if ([string]::IsNullOrWhiteSpace([string]$dnsMode.Value)) {
        throw "Manifest dnsControl mode '$($dnsMode.Name)' has a blank value."
    }
}
# Resolve-DnsControlPlan gives Off, Secure, and Unmanaged specific rules, so the manifest modes and
# the -DnsOverHttps ValidateSet must stay exactly in step with each other.
$expectedDnsModes = @('Off', 'Automatic', 'Secure')
$manifestDnsModes = @($dnsModes | ForEach-Object { $_.Name } | Sort-Object)
if (($manifestDnsModes -join ',') -ne (($expectedDnsModes | Sort-Object) -join ',')) {
    throw "Manifest dnsControl.modes must be exactly $($expectedDnsModes -join ', '); found $($manifestDnsModes -join ', ')."
}
$entryTokens = $null
$entryErrors = $null
$entryAst = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$entryTokens, [ref]$entryErrors)
$dnsParameter = $entryAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'DnsOverHttps' } | Select-Object -First 1
if ($null -eq $dnsParameter) {
    throw 'Invoke-BraveDebloat.ps1 is missing the -DnsOverHttps parameter.'
}
$dnsValidateSet = $dnsParameter.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.AttributeAst] -and $_.TypeName.Name -eq 'ValidateSet' } | Select-Object -First 1
if ($null -eq $dnsValidateSet) {
    throw '-DnsOverHttps must declare a ValidateSet.'
}
$cliDnsModes = @($dnsValidateSet.PositionalArguments | ForEach-Object { [string]$_.Value } | Sort-Object)
$expectedCliDnsModes = @($expectedDnsModes + 'Unmanaged' | Sort-Object)
if (($cliDnsModes -join ',') -ne ($expectedCliDnsModes -join ',')) {
    throw "-DnsOverHttps ValidateSet must be exactly $($expectedCliDnsModes -join ', '); found $($cliDnsModes -join ', ')."
}

foreach ($patch in @($manifest.profilePreferencePatches)) {
    if ([string]::IsNullOrWhiteSpace([string]$patch.path)) {
        throw 'Profile patch is missing a path.'
    }
    if ([string]::IsNullOrWhiteSpace([string]$patch.feature)) {
        throw "Profile patch '$($patch.path)' is missing a feature id."
    }
    if (-not $featureIds.Contains([string]$patch.feature)) {
        throw "Profile patch '$($patch.path)' references unknown feature '$($patch.feature)'."
    }
    if ([string]$patch.path -match '(?i)shield') {
        throw "Profile patch '$($patch.path)' mentions Shields."
    }
    if ($patch.createMissing -isnot [bool]) {
        throw "Profile patch '$($patch.path)' has non-boolean createMissing value."
    }
    if ([string]::IsNullOrWhiteSpace([string]$patch.reason)) {
        throw "Profile patch '$($patch.path)' is missing a reason."
    }
}

# Brave 1.96 moved the sponsored new tab choice to brave.brave_ads.sponsored.enabled and deletes the
# old preference on launch, so creating the old one would be undone by Brave and planned again each run.
$sponsoredPatch = @($manifest.profilePreferencePatches | Where-Object { $_.path -ceq 'brave.brave_ads.sponsored.enabled' })
if ($sponsoredPatch.Count -ne 1 -or $sponsoredPatch[0].value -ne $false -or -not $sponsoredPatch[0].createMissing -or $sponsoredPatch[0].feature -ne 'NewTabBackgrounds') {
    throw 'NewTabBackgrounds must set brave.brave_ads.sponsored.enabled to false and create it when missing.'
}
# On its first launch after an update, Brave sets the new preference to (old images AND old sites), with
# a missing one counted as on. A stored old preference left on would switch sponsored content back on.
foreach ($legacyPath in @('brave.new_tab_page.show_branded_background_image', 'brave.new_tab_page.show_sponsored_sites')) {
    $legacyPatch = @($manifest.profilePreferencePatches | Where-Object { $_.path -ceq $legacyPath })
    if ($legacyPatch.Count -ne 1 -or $legacyPatch[0].value -ne $false -or $legacyPatch[0].feature -ne 'NewTabBackgrounds') {
        throw "NewTabBackgrounds must set $legacyPath to false in profiles that still have it."
    }
    if ($legacyPatch[0].createMissing) {
        throw "$legacyPath must not be created: Brave 1.96 and newer delete it on launch."
    }
}

$scriptFiles = New-Object System.Collections.Generic.List[string]
[void]$scriptFiles.Add($scriptPath)
[void]$scriptFiles.Add((Join-Path $root 'install.ps1'))
foreach ($folder in @('src', 'scripts', 'tests')) {
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $root $folder) -Filter '*.ps1' -File | Sort-Object Name)) {
        [void]$scriptFiles.Add($file.FullName)
    }
}
foreach ($scriptFile in $scriptFiles) {
    $tokens = $null
    $parseErrors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($scriptFile, [ref]$tokens, [ref]$parseErrors) | Out-Null
    if ($parseErrors.Count -gt 0) {
        $messages = $parseErrors | ForEach-Object { $_.Message }
        throw "PowerShell parse errors in $(Split-Path -Leaf $scriptFile): $($messages -join '; ')"
    }
}

Test-PolicyTemplateVersionUpdater
Test-EntrypointShebang
Test-PolicyTemplateComparer

Write-Host 'Policy manifest and PowerShell syntax checks passed.'
