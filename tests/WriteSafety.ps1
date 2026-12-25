#requires -Version 5.1
param([Parameter(Mandatory = $true)][string]$TempRoot)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'Invoke-BraveDebloat.ps1'
foreach ($module in @('Common', 'Manifest', 'PlatformPolicy', 'Backup', 'ProfilePreferences')) {
    . (Join-Path $root "src/$module.ps1")
}

# Every export format must preserve existing files and avoid creating parent directories in WhatIf.
foreach ($case in @(@{ Platform = 'Windows'; Extension = 'reg' }, @{ Platform = 'Linux'; Extension = 'json' }, @{ Platform = 'macOS'; Extension = 'plist' }, @{ Platform = 'macOS'; Extension = 'mobileconfig' })) {
    $exportDirectory = Join-Path $TempRoot $case.Extension
    $exportPath = Join-Path $exportDirectory ("policies." + $case.Extension)
    & $scriptPath -Platform $case.Platform -OnlyFeature Rewards -ExportPolicyPath $exportPath -WhatIf *> $null
    if (Test-Path -LiteralPath $exportDirectory) { throw 'WhatIf created an export directory.' }
    New-DirectoryLiteral -Path $exportDirectory
    Set-TextFileContent -Path $exportPath -Content 'keep this file'
    & $scriptPath -Platform $case.Platform -OnlyFeature Rewards -ExportPolicyPath $exportPath -Apply -WhatIf *> $null
    if ((Get-Utf8FileContent -Path $exportPath) -cne 'keep this file') { throw 'WhatIf overwrote an export.' }
}

# An export or report is written without -Apply and without a backup, so it must be refused when it
# names the policy file of the run. Uses synthetic policy files only, never a real Brave location.
function Get-OutputGuardMessage {
    param([Parameter(Mandatory = $true)][hashtable]$Parameters)

    try { & $scriptPath @Parameters *> $null }
    catch { return $_.Exception.Message }
    return ''
}
$guardDirectory = Join-Path $TempRoot 'output-guard'
New-DirectoryLiteral -Path $guardDirectory
$guardOriginal = '{"HomepageLocation":"https://example.com"}'
$message = Get-OutputGuardMessage @{ ExportPolicyPath = 'Env:policies.json'; Platform = 'Linux'; WhatIf = $true }
if ($message -notlike '*must be a filesystem path*') { throw "Accepted an environment variable as a file. $message" }
$guardProfile = Join-Path $guardDirectory 'Default/Preferences'
Set-TextFileContent -Path $guardProfile -Content $guardOriginal
foreach ($option in @('ExportPolicyPath', 'PolicyPath')) {
    $message = Get-OutputGuardMessage @{ Platform = 'Linux'; OnlyFeature = 'Rewards'; ProfileRoot = $guardDirectory; $option = $guardProfile; WhatIf = $true }
    if ($message -notlike "-$option *Preferences*No changes were made.") { throw "Accepted a profile as -$option. $message" }
}
foreach ($case in @(@{ Platform = 'Linux'; Scope = 'CurrentUser'; Name = 'live.json' }, @{ Platform = 'macOS'; Scope = 'LocalMachine'; Name = 'live.plist' })) {
    $livePolicy = Join-Path $guardDirectory $case.Name
    Set-TextFileContent -Path $livePolicy -Content $guardOriginal
    $base = @{ Platform = $case.Platform; Scope = $case.Scope; OnlyFeature = 'Rewards'; PolicyPath = $livePolicy }
    $respelledPolicy = Join-Path (Join-Path (Join-Path $guardDirectory 'missing') '..') $case.Name
    foreach ($extra in @(@{ ExportPolicyPath = $livePolicy }, @{ ExportPolicyPath = $respelledPolicy }, @{ ExportPolicyPath = $livePolicy; Apply = $true }, @{ ExportPolicyPath = $livePolicy; WhatIf = $true })) {
        $message = Get-OutputGuardMessage -Parameters ($base + $extra)
        if ($message -notlike "-ExportPolicyPath '*' is the Brave policy file this command targets*No changes were made.") { throw "$($case.Platform) export onto the policy file was not refused: $message" }
        if ((Get-Utf8FileContent -Path $livePolicy) -cne $guardOriginal) { throw "$($case.Platform) export overwrote the policy file." }
    }

    # A different file in the same folder still exports and leaves the policy file alone.
    $separateExport = Join-Path $guardDirectory ('export-' + $case.Name)
    $message = Get-OutputGuardMessage -Parameters ($base + @{ ExportPolicyPath = $separateExport })
    if ($message -ne '' -or -not (Test-Path -LiteralPath $separateExport)) { throw "$($case.Platform) export next to the policy file failed: $message" }
    if ((Get-Utf8FileContent -Path $livePolicy) -cne $guardOriginal) { throw "$($case.Platform) export next to the policy file changed it." }
}

# The same file reached through a symlinked folder is refused too, and so is a policy folder whose
# entries are symlinks, in both directions. Skipped where symlinks need extra rights.
$livePolicy = Join-Path $guardDirectory 'live.json'
$linkedDirectory = Join-Path $TempRoot 'output-guard-link'
$policyFolder = Join-Path $TempRoot 'output-guard-policies'
$outsideFolder = Join-Path $TempRoot 'output-guard-outside'
$outsideFile = Join-Path $outsideFolder 'real.json'
foreach ($directory in @($outsideFolder, (Join-Path $outsideFolder 'managed'), (Join-Path $policyFolder 'recommended'))) { New-DirectoryLiteral -Path $directory }
Set-TextFileContent -Path $outsideFile -Content $guardOriginal
$linksCreated = $false
try {
    New-Item -ItemType SymbolicLink -Path $linkedDirectory -Target $guardDirectory -ErrorAction Stop | Out-Null
    New-Item -ItemType SymbolicLink -Path (Join-Path $policyFolder 'managed') -Target (Join-Path $outsideFolder 'managed') -ErrorAction Stop | Out-Null
    New-Item -ItemType SymbolicLink -Path (Join-Path $policyFolder 'recommended/linked.json') -Target $outsideFile -ErrorAction Stop | Out-Null
    $linksCreated = $true
}
catch { Write-Host 'Skipped the symlink export checks: this session cannot create symlinks.' }
try {
    if ($linksCreated) {
        $message = Get-OutputGuardMessage -Parameters @{ Platform = 'Linux'; OnlyFeature = 'Rewards'; PolicyPath = $livePolicy; ExportPolicyPath = (Join-Path $linkedDirectory 'live.json') }
        if ($message -notlike '*is the Brave policy file this command targets*') { throw "Export through a symlinked folder was not refused: $message" }
        if ((Get-Utf8FileContent -Path $livePolicy) -cne $guardOriginal) { throw 'Export through a symlinked folder overwrote the policy file.' }

        $unrelatedTarget = [pscustomobject]@{ Platform = 'Windows'; Kind = 'Registry'; Path = 'HKCU:\Software\Policies\BraveSoftware\Brave' }
        $locations = @(foreach ($directory in @($policyFolder, (Join-Path $policyFolder 'managed'), (Join-Path $policyFolder 'recommended'))) { @{ Directory = $directory; Leaf = '*' } })
        foreach ($refused in @((Join-Path $policyFolder 'managed/new.json'), (Join-Path $outsideFolder 'managed/new.json'), (Join-Path $policyFolder 'recommended/new.json'), (Join-Path $policyFolder 'recommended/linked.json'), $outsideFile)) {
            if ((Get-PolicyOutputPathConflict -Path $refused -Target $unrelatedTarget -PolicyLocations $locations) -eq '') { throw "An output path linked to a policy folder was allowed: $refused" }
        }
        foreach ($allowed in @((Join-Path $outsideFolder 'other.json'), (Join-Path $guardDirectory 'new.json'))) {
            $conflict = Get-PolicyOutputPathConflict -Path $allowed -Target $unrelatedTarget -PolicyLocations $locations
            if ($conflict -ne '') { throw "An output path outside the policy folder was refused: $allowed $conflict" }
        }
    }
}
finally {
    # Remove the links themselves so the temp folder cleanup never follows them.
    foreach ($link in @($linkedDirectory, (Join-Path $policyFolder 'managed'))) {
        if ([System.IO.Directory]::Exists($link)) { [System.IO.Directory]::Delete($link) }
    }
    $fileLink = Join-Path $policyFolder 'recommended/linked.json'
    if ([System.IO.File]::Exists($fileLink)) { [System.IO.File]::Delete($fileLink) }
}

# A preview report is refused the same way, before the run prints or writes anything.
$htmlPolicy = Join-Path $guardDirectory 'live.html'
Set-TextFileContent -Path $htmlPolicy -Content $guardOriginal
foreach ($extra in @(@{}, @{ Apply = $true; NoBackup = $true })) {
    $message = Get-OutputGuardMessage -Parameters (@{ Platform = 'Linux'; OnlyFeature = 'Rewards'; PolicyPath = $htmlPolicy; ReportPath = $htmlPolicy; NoOpenReport = $true } + $extra)
    if ($message -notlike "-ReportPath '*' is the Brave policy file this command targets*No changes were made.") { throw "Report onto the policy file was not refused: $message" }
    if ((Get-Utf8FileContent -Path $htmlPolicy) -cne $guardOriginal) { throw 'Report overwrote the policy file.' }
}

# Brave's own policy locations on this host are refused whatever -Platform or -PolicyPath says: the
# Linux policy folders on Linux, the plist names on macOS. Path checks only, plus -WhatIf runs that
# cannot write even if the guard regressed.
if ([System.IO.Path]::DirectorySeparatorChar -eq [char]'/') {
    $registryTarget = [pscustomobject]@{ Platform = 'Windows'; Kind = 'Registry'; Path = 'HKCU:\Software\Policies\BraveSoftware\Brave' }
    $defaultsTarget = [pscustomobject]@{ Platform = 'macOS'; Kind = 'MacOSDefaults'; Path = 'com.brave.Browser' }
    $userPlist = Join-Path $HOME 'Library/Preferences/com.brave.Browser.plist'
    $linuxPaths = @('/etc/brave/policies/managed/BraveDebloater.json', '/etc/brave/policies/managed/other.json', '/etc/brave/policies/recommended/other.json')
    $macPaths = @('/Library/Managed Preferences/com.brave.Browser.plist', '/Library/Managed Preferences/someone/com.brave.Browser.plist', $userPlist)
    $neutralPaths = @('/Library/Managed Preferences/com.example.plist', (Join-Path $HOME 'Library/Preferences/com.example.plist'), (Join-Path $guardDirectory 'com.brave.Browser.plist'), '/etc/brave/export.json')
    $onMac = [bool]((Get-Variable -Name IsMacOS -Scope Global -ErrorAction SilentlyContinue) -and $IsMacOS)
    $refusedPaths = if ($onMac) { $macPaths } else { $linuxPaths }
    $otherHostPaths = if ($onMac) { $linuxPaths } else { $macPaths }
    foreach ($refused in $refusedPaths) {
        if ((Get-PolicyOutputPathConflict -Path $refused -Target $registryTarget) -eq '') { throw "An output path in a Brave policy location was allowed: $refused" }
    }
    foreach ($allowed in @($otherHostPaths) + $neutralPaths) {
        $conflict = Get-PolicyOutputPathConflict -Path $allowed -Target $registryTarget
        if ($conflict -ne '') { throw "An output path outside this host's Brave policy locations was refused: $allowed $conflict" }
    }
    if ((Get-PolicyOutputPathConflict -Path $userPlist -Target $defaultsTarget) -notlike 'is the Brave policy file this command targets*') { throw 'The macOS user defaults file was not treated as the policy target.' }

    # The default Linux policy file is the target of a Linux run on any host; other runs are refused on Linux.
    $runs = @(@{ Platform = 'Linux' })
    if (-not $onMac) { $runs += @(@{ Platform = 'Windows' }, @{ Platform = 'Linux'; PolicyPath = $livePolicy }) }
    foreach ($parameters in $runs) {
        $message = Get-OutputGuardMessage -Parameters ($parameters + @{ OnlyFeature = 'Rewards'; ExportPolicyPath = '/etc/brave/policies/managed/BraveDebloater.json'; WhatIf = $true })
        if ($message -notlike "-ExportPolicyPath '*No changes were made.") { throw "Export into Brave's Linux policy folder was not refused: $message" }
    }
}

# Read-only modes cannot fall through to destructive retention, restore, or export operations.
$retentionDirectory = Join-Path $TempRoot 'ModeBackups'
New-DirectoryLiteral -Path $retentionDirectory
$retainedFile = Join-Path $retentionDirectory 'BraveDebloater-retain.json'
Set-TextFileContent -Path $retainedFile -Content '{}'
foreach ($name in @('UndoFromBackup', 'ExportPolicyPath', 'UserSid', 'PolicyPath', 'BackupDirectory')) {
    foreach ($blank in @($null, '', '  ')) {
        $message = Get-OutputGuardMessage @{ $name = $blank; Apply = $true; WhatIf = $true }
        if ($message -notlike "-$name cannot be blank*") { throw "Blank -$name could select the default write target. $message" }
    }
}
foreach ($name in @('PruneBackupsOlderThanDays', 'KeepLatestBackups')) {
    $maximum = if ($name -eq 'KeepLatestBackups') { 100000 } else { 36500 }
    foreach ($invalid in @($null, '', ' ', -1, 0.1, [double]0.9999999999999999, '1.5', ($maximum + 1))) {
        $message = Get-OutputGuardMessage @{ $name = $invalid; BackupDirectory = $retentionDirectory; Apply = $true; WhatIf = $true }
        if ($message -notlike "-$name requires a whole number*") { throw "Accepted invalid -$name '$invalid'. $message" }
    }
    foreach ($valid in @(0, '10', $maximum)) {
        $message = Get-OutputGuardMessage @{ $name = $valid; BackupDirectory = $retentionDirectory }
        if ($message) { throw "Rejected -$name '$valid'. $message" }
    }
}
foreach ($options in @(@{ IncludeProfilePreferences = $true }, @{ UndoFromBackup = 'Latest' })) {
    $message = Get-OutputGuardMessage ($options + @{ ProfileRoot = ' '; Apply = $true; WhatIf = $true })
    if ($message -notlike '-ProfileRoot cannot be blank*') { throw "Accepted a blank profile target. $message" }
}
if ((Get-NormalizedFeatureName @('Rewards Wallet', "News, Wallet`tVPN")) -join ',' -cne 'Rewards,Wallet,News,VPN') {
    throw 'Quoted feature lists must support spaces and commas without duplicating features.'
}
foreach ($parameters in @(
    @{ Doctor = $true; KeepLatestBackups = 0 },
    @{ List = $true; PruneBackupsOlderThanDays = 0 },
    @{ ListFeatures = $true; UndoFromBackup = 'missing.json' },
    @{ Doctor = $true; UndoFromBackup = 'missing.json' },
    @{ UndoFromBackup = 'missing.json'; KeepLatestBackups = 0 },
    @{ ExportPolicyPath = (Join-Path $TempRoot 'conflict.json'); KeepLatestBackups = 0 }
)) {
    $message = ''
    try { & $scriptPath @parameters -Apply -BackupDirectory $retentionDirectory *> $null }
    catch { $message = $_.Exception.Message }
    if ($message -notlike 'Conflicting command modes:*') { throw "Mode conflict was not rejected: $message" }
    if (-not (Test-Path -LiteralPath $retainedFile)) { throw 'Conflicting modes deleted a backup.' }
}
# Listing and retention intentionally remain a single compatible mode.
& $scriptPath -ListBackups -KeepLatestBackups 1 -BackupDirectory $retentionDirectory *> $null
if ((Get-OutputGuardMessage @{ Version = $true; RestoreLegacyProfileFiles = $true }) -notlike '-RestoreLegacyProfileFiles requires -UndoFromBackup*') {
    throw 'Whole-file recovery was accepted outside undo mode.'
}

# Use only synthetic profile files; the tests never write to an installed Brave profile.
function Test-BraveRunning { return $false }
$manifest = Get-JsonFileContent -Path (Join-Path $root 'config/policies.json')
$profileRoot = Join-Path $TempRoot 'Profiles'
$firstProfile = Join-Path $profileRoot 'Default/Preferences'
$secondProfile = Join-Path $profileRoot 'Profile 1/Preferences'
$original = '{"brave":{"rewards":{"enabled":true}}}'
Set-TextFileContent -Path $firstProfile -Content $original
Set-TextFileContent -Path $secondProfile -Content $original
$policyPath = Join-Path $TempRoot 'policies.json'
$target = [pscustomobject]@{ Platform = 'Linux'; Kind = 'JsonFile'; Path = $policyPath }
$backupPath = New-Backup -Directory (Join-Path $TempRoot 'Backups') -ScopeName CurrentUser -Target $target -PolicyNames @('BraveRewardsDisabled') -ProfileRoot $profileRoot -Manifest $manifest

# Inject a failure on the second Preferences write, after the first profile was changed.
function Invoke-InterruptedCleanup {
    $writer = (Get-Command Set-JsonFileContent).ScriptBlock
    function Set-JsonFileContent {
        param($Path, $Object, [int]$Depth = 20, $ProfileRoot)
        if ($Path -eq $secondProfile) { throw 'Injected second profile write failure' }
        & $writer -Path $Path -Object $Object -Depth $Depth -ProfileRoot $ProfileRoot
    }
    Invoke-ProfilePreferenceCleanup -Root $profileRoot -Manifest $manifest -BackupPath $backupPath -SelectedFeatureIds Rewards -UseFeatureFilter -DoApply
}
$failure = ''
try { Invoke-InterruptedCleanup *> $null }
catch { $failure = $_.Exception.Message }
if ($failure -ne 'Injected second profile write failure') { throw "Unexpected profile failure: $failure" }
if ((Get-JsonFileContent -Path $firstProfile).brave.rewards.enabled -ne $false) { throw 'First profile was not changed before injected failure.' }
$backup = Get-JsonFileContent -Path $backupPath
if (@($backup.profileFiles).Count -ne 2) { throw 'Interrupted cleanup lost profile recovery records.' }
foreach ($file in $backup.profileFiles) {
    if ((Get-Utf8FileContent -Path (Resolve-ProfileBackupCopy $file $backupPath)) -cne $original) { throw 'Interrupted cleanup lost the original profile content.' }
}
Restore-RegistryBackup -BackupPath $backupPath -Manifest $manifest -ProfileRoot $profileRoot -AllowedPolicyPath $policyPath -DoApply *> $null
if ((Get-Utf8FileContent -Path $firstProfile) -cne $original) { throw 'Interrupted cleanup could not be restored.' }

# A deleted profile stays deleted while undo restores the policy and the surviving profile.
$deletedRoot = Join-Path $TempRoot 'DeletedProfileTest'
$survivingFile = Join-Path $deletedRoot 'Default/Preferences'
$deletedFile = Join-Path $deletedRoot 'Profile 1/Preferences'
$deletedPolicy = Join-Path $TempRoot 'deleted-profile-policy.json'
$deletedBackups = Join-Path $TempRoot 'DeletedProfileBackups'
foreach ($file in @($survivingFile, $deletedFile)) { Set-TextFileContent $file $original }
$applyProfiles = @{ Platform = 'Linux'; OnlyFeature = 'Rewards'; IncludeProfilePreferences = $true; ProfileRoot = $deletedRoot; PolicyPath = $deletedPolicy; BackupDirectory = $deletedBackups }
# A root the privileged writer rejects must stop the command before any policy or backup write.
function Test-RejectedProfileRoot {
    param([hashtable]$Parameters)
    function Deny-TestProfileRoot { param($Root) throw "Rejected test root '$Root'." }
    Set-Alias -Name Assert-UnixProfileWriteRoot -Value Deny-TestProfileRoot
    $failure = ''
    try { & $scriptPath @Parameters -Apply *> $null }
    catch { $failure = $_.Exception.Message }
    if ($failure -cne "Rejected test root '$deletedRoot'.") { throw "Missing profile root preflight: $failure" }
}
Test-RejectedProfileRoot $applyProfiles
if ((Test-Path -LiteralPath $deletedPolicy) -or (Test-Path -LiteralPath $deletedBackups)) { throw 'A rejected profile root left partial apply changes.' }
& $scriptPath @applyProfiles -Apply *> $null
[IO.File]::Delete($deletedFile)
[IO.Directory]::Delete((Split-Path -Parent $deletedFile))
$undoDeleted = @{ UndoFromBackup = 'Latest'; BackupDirectory = $deletedBackups; ProfileRoot = $deletedRoot; PolicyPath = $deletedPolicy }
Test-RejectedProfileRoot $undoDeleted
if (-not (Get-JsonFileContent $deletedPolicy).BraveRewardsDisabled -or (Get-JsonFileContent $survivingFile).brave.rewards.enabled) {
    throw 'A rejected profile root left partial undo changes.'
}
foreach ($apply in @($false, $true)) {
    $output = & $scriptPath @undoDeleted -Apply:$apply *>&1 | Out-String -Width 4096
    if (-not $output.Contains("Skipping missing profile file '$deletedFile'.") -or (Test-Path -LiteralPath (Split-Path -Parent $deletedFile))) {
        throw 'Undo must report the missing profile and keep its folder deleted.'
    }
    if ([bool](Get-JsonFileContent $deletedPolicy).PSObject.Properties['BraveRewardsDisabled'] -eq $apply -or
        (Get-JsonFileContent $survivingFile).brave.rewards.enabled -ne $apply) {
        throw "Unexpected surviving policy or profile after undo with -Apply:$apply."
    }
}

# Undo a moved backup without losing a later edit to another key, or to one of the recorded keys.
$portableRoot = Join-Path $TempRoot 'PortableProfiles'
$portableFile = Join-Path $portableRoot 'Default/Preferences'
$portableBefore = '{"brave":{"rewards":{"enabled":true},"wallet":{"show_wallet_icon_on_toolbar":true}},"profile":{"name":"original"}}'
Set-TextFileContent $portableFile $portableBefore
$portableDir = Join-Path $TempRoot 'PortableBackups'
$portableBackup = New-Backup -Directory $portableDir -ScopeName LocalMachine -Target $target -PolicyNames @() -ProfileRoot $portableRoot -Manifest $manifest
Invoke-ProfilePreferenceCleanup -Root $portableRoot -Manifest $manifest -BackupPath $portableBackup -SelectedFeatureIds Rewards,News,NewTabBackgrounds -UseFeatureFilter -DoApply *> $null
$appliedText = Get-Utf8FileContent $portableFile
$portableJson = Get-JsonFileContent $portableBackup
if ([IO.Path]::IsPathRooted($portableJson.profileFiles[0].backupPath)) { throw 'New profile copies must use portable references.' }
$copiedDir = Join-Path $TempRoot 'CopiedBackups'
Copy-Item -LiteralPath $portableDir -Destination $copiedDir -Recurse
$copiedBackup = Join-Path $copiedDir (Split-Path -Leaf $portableBackup)
$live = Get-JsonFileContent $portableFile
$live.profile.name = 'new name'
$live.brave.today.should_show_toolbar_button = $true
Set-JsonFileContent $portableFile $live
Restore-RegistryBackup -BackupPath $copiedBackup -Manifest $manifest -ProfileRoot $portableRoot -AllowedPolicyPath $policyPath -RestoreLegacyProfileFiles -DoApply *> $null
$undone = Get-JsonFileContent $portableFile
if ($undone.profile.name -cne 'new name' -or $undone.brave.rewards.enabled -ne $true -or
    $undone.brave.today.should_show_toolbar_button -ne $true -or $undone.brave.PSObject.Properties['brave_ads']) {
    throw 'Undo lost a later edit or left a preference created by cleanup.'
}

# A legacy backup cannot distinguish a later Wallet edit from the changes made by a run that excluded Wallet.
$legacyFile = $portableJson.profileFiles[0]
$legacyFile.backupPath = Join-Path (Get-ProfileBackupDirectory $portableBackup) $legacyFile.backupPath
$legacyFile.PSObject.Properties.Remove('changedPreferences')
$portableJson.policies = @([pscustomobject]@{ name = 'BraveRewardsDisabled'; existed = $false })
Set-JsonFileContent $copiedBackup $portableJson
$after = ConvertFrom-JsonText $appliedText
$after.brave.wallet.show_wallet_icon_on_toolbar = $false
Set-JsonFileContent $portableFile $after
$legacyLive = Get-Utf8FileContent $portableFile
$undo = @{ UndoFromBackup = $copiedBackup; ProfileRoot = $portableRoot; PolicyPath = $policyPath }
$policyBefore = '{"BraveRewardsDisabled":true}'
& {
    $probe = Join-Path $TempRoot 'unattended-undo.ps1'
    Set-Content -LiteralPath $probe -Value @'
param($Entry, $Backup, $Profiles, $Policy, $Terminal)
$ErrorActionPreference = 'Stop'
$env:CI = $null
if ($Terminal -eq 'redirected' -and -not [Console]::IsInputRedirected) { throw 'Expected redirected input.' }
if ($Terminal -eq 'tty' -and ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected)) { throw 'Expected a terminal.' }
$global:UndoReadAttempts = 0
function Read-Host { $global:UndoReadAttempts++; throw 'Unexpected unattended prompt.' }
& $Entry -UndoFromBackup $Backup -ProfileRoot $Profiles -PolicyPath $Policy -Apply *> $null
if ($global:UndoReadAttempts) { throw 'Unattended Undo tried to read a choice.' }
'@
    $shellPath = (Get-Process -Id $PID).Path
    $arguments = @('-File', $probe, $scriptPath, $copiedBackup, $portableRoot, $policyPath)
    foreach ($mode in @('redirected', '-NonInteractive', '-NonI')) {
        Set-TextFileContent $policyPath $policyBefore
        if ($mode -eq 'redirected') {
            # A piped "Replace" must never authorize a legacy restore.
            'Replace' | & $shellPath -NoProfile -ExecutionPolicy Bypass @arguments $mode
        }
        elseif ((Resolve-PlatformName -Name Auto) -eq 'Linux' -and (Test-Path -LiteralPath '/usr/bin/script')) {
            # Supply a real terminal in Linux CI so redirection cannot mask a broken flag check.
            $words = @($shellPath, '-NoProfile', $mode) + $arguments + 'tty'
            $quoted = foreach ($word in $words) { "'" + $word.Replace("'", "'\''") + "'" }
            & /usr/bin/script -qec ($quoted -join ' ') /dev/null
        }
        else {
            & $shellPath -NoProfile -ExecutionPolicy Bypass $mode @arguments 'inherited'
        }
        if ($LASTEXITCODE -ne 0 -or (Get-Utf8FileContent $portableFile) -cne $legacyLive -or
            (Get-JsonFileContent $policyPath).PSObject.Properties['BraveRewardsDisabled']) {
            throw "Unattended Undo failed to restore only the policy in mode $mode."
        }
    }
}
Set-TextFileContent $policyPath $policyBefore
& {
    $terminal = @{ Interactive = $true; Answers = (New-Object 'System.Collections.Generic.Queue[string]'); Prompts = (New-Object 'System.Collections.Generic.List[string]') }
    function Test-FixtureTerminal { return $terminal.Interactive }
    Set-Alias -Name Test-LegacyProfileUndoInteractive -Value Test-FixtureTerminal
    function Read-Host {
        param($Prompt)
        $terminal.Prompts.Add($Prompt)
        if ((Get-Utf8FileContent $policyPath) -cne $policyBefore -or (Get-Utf8FileContent $portableFile) -cne $legacyLive) {
            throw 'Undo wrote changes before all profile choices were made.'
        }
        return $terminal.Answers.Dequeue()
    }
    function Get-RecoveryCopies { Get-ChildItem -LiteralPath $copiedDir -Recurse -File -Filter 'Preferences-before-undo-*.bak' }

    $preview = & $scriptPath @undo *>&1 | Out-String -Width 4096
    if (-not $preview.Contains("Would keep legacy profile file '$portableFile' by default") -or -not $preview.Contains('-RestoreLegacyProfileFiles') -or
        (Get-Utf8FileContent $policyPath) -cne $policyBefore -or (Get-Utf8FileContent $portableFile) -cne $legacyLive) {
        throw 'Legacy undo preview did not preserve or list the affected file.'
    }
    $preview = & $scriptPath @undo -RestoreLegacyProfileFiles -Apply -WhatIf *>&1 | Out-String -Width 4096
    if (-not $preview.Contains('Would replace the entire profile file') -or (Get-Utf8FileContent $portableFile) -cne $legacyLive) { throw 'Whole-file recovery preview failed.' }
    if ($terminal.Prompts.Count -ne 0 -or @(Get-RecoveryCopies).Count) { throw 'A preview prompted for input or created a recovery copy.' }

    $terminal.Interactive = $false
    $output = & $scriptPath @undo -Apply *>&1 | Out-String -Width 4096
    if (-not $output.Contains("Skipped legacy profile file '$portableFile'") -or -not $output.Contains('-RestoreLegacyProfileFiles') -or
        -not $output.Contains('Undo finished with skips. Processed 1 of 1 policy entries. Skipped 1 of 1 profile files.') -or
        (Get-JsonFileContent $policyPath).PSObject.Properties['BraveRewardsDisabled'] -or (Get-Utf8FileContent $portableFile) -cne $legacyLive -or
        $terminal.Prompts.Count -ne 0 -or @(Get-RecoveryCopies).Count) {
        throw 'Unattended legacy undo must restore the policy, keep the profile, and report a partial restore.'
    }

    $terminal.Interactive = $true
    Set-TextFileContent $policyPath $policyBefore
    $failure = & {
        function Deny-RecoveryCopy { throw 'Injected recovery copy failure' }
        Set-Alias -Name New-LegacyProfileRecoveryCopy -Value Deny-RecoveryCopy
        Get-OutputGuardMessage ($undo + @{ Apply = $true; RestoreLegacyProfileFiles = $true })
    }
    if ($failure -notlike '*Injected recovery copy failure*' -or (Get-Utf8FileContent $portableFile) -cne $legacyLive -or (Get-Utf8FileContent $policyPath) -cne $policyBefore) {
        throw 'A failed recovery copy must stop Undo before changing policies or profiles.'
    }

    # Match the saved file against the original bytes, including an optional UTF-8 BOM.
    [IO.File]::WriteAllText($portableFile, $legacyLive, (New-Object System.Text.UTF8Encoding($true)))
    $liveHash = (Get-FileHash -LiteralPath $portableFile).Hash
    $output = & $scriptPath @undo -RestoreLegacyProfileFiles -Apply *>&1 | Out-String -Width 4096
    $copies = @(Get-RecoveryCopies)
    if ($copies.Count -ne 1 -or (Get-FileHash -LiteralPath $copies[0].FullName).Hash -ne $liveHash -or -not $output.Contains($copies[0].FullName) -or
        -not $output.Contains('Replaced the entire profile file') -or (Get-Utf8FileContent $portableFile) -cne $portableBefore -or $terminal.Prompts.Count -ne 0) {
        throw 'Explicit whole-file recovery must bypass the prompt, restore the backup, and print the verified recovery copy path.'
    }
    if ($copies[0].Name -notlike 'Preferences-before-undo-Default-*.bak') { throw 'The recovery filename must identify the selected profile.' }
    if ([IO.Path]::DirectorySeparatorChar -eq '/' -and ($copies[0].UnixStat.Mode -band 4095) -ne 384) { throw 'The recovery copy must have owner-only read/write permissions (0600).' }
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        # A short legacy backup filename can fit where the descriptive recovery filename cannot.
        $longDirectory = Join-Path $TempRoot ('b' * [Math]::Max(1, 230 - $TempRoot.Length))
        New-DirectoryLiteral -Path $longDirectory
        $longBackup = Join-Path $longDirectory 'backup.json'
        Copy-Item -LiteralPath $copiedBackup -Destination $longBackup
        $previousCopy = New-LegacyProfileRecoveryCopy -Path $portableFile -Content $portableBefore -BackupPath $longBackup -ProfileRoot $portableRoot
        $nextCopy = New-LegacyProfileRecoveryCopy -Path $portableFile -Content $portableBefore -BackupPath $longBackup -ProfileRoot $portableRoot
        if ($nextCopy.Length -ge 260 -or [IO.Path]::GetFileName($nextCopy) -notlike '*Default*' -or $nextCopy -eq $previousCopy -or
            (Get-Utf8FileContent $previousCopy) -cne $portableBefore -or (Get-Utf8FileContent $nextCopy) -cne $portableBefore) {
            throw 'Long backup directories must permit distinct, identifiable recovery copies within MAX_PATH.'
        }
    }
    & $scriptPath @undo -Apply *> $null
    if ($terminal.Prompts.Count -ne 0 -or @(Get-RecoveryCopies).Count -ne 1) { throw 'An already-restored legacy profile prompted or created another copy.' }
    Set-TextFileContent $portableFile $appliedText
    & $scriptPath -UndoFromBackup $portableBackup -ProfileRoot $portableRoot -PolicyPath $policyPath -Apply *> $null
    if ($terminal.Prompts.Count -ne 0 -or (Get-Utf8FileContent $portableFile) -cne $portableBefore) { throw 'A journaled profile must restore without prompting.' }

    # Two differing profiles in the same backup: replace the first and press Enter to keep the second.
    $otherFile = Join-Path $portableRoot 'Profile 1/Preferences'
    $otherLive = '{"profile":{"name":"keep this edit"}}'
    Set-TextFileContent $otherFile $otherLive
    Set-TextFileContent $portableFile $legacyLive
    Set-TextFileContent $policyPath $policyBefore
    $twoProfiles = Get-JsonFileContent $copiedBackup
    $otherCopy = Join-Path (Get-ProfileBackupDirectory $copiedBackup) 'Profile_1_Preferences.bak'
    Set-TextFileContent $otherCopy $portableBefore
    $twoProfiles.profileFiles += [pscustomobject]@{ originalPath = $otherFile; backupPath = $otherCopy }
    Set-JsonFileContent $copiedBackup $twoProfiles
    $terminal.Answers.Enqueue('replace')
    $terminal.Answers.Enqueue('')
    $output = & $scriptPath @undo -Apply *>&1 | Out-String -Width 4096
    if ($terminal.Prompts.Count -ne 2 -or -not $terminal.Prompts[0].Contains($portableFile) -or -not $terminal.Prompts[1].Contains($otherFile) -or
        (Get-Utf8FileContent $portableFile) -cne $portableBefore -or (Get-Utf8FileContent $otherFile) -cne $otherLive -or
        (Get-JsonFileContent $policyPath).PSObject.Properties['BraveRewardsDisabled'] -or @(Get-RecoveryCopies).Count -ne 2 -or
        -not $output.Contains("Kept current settings in '$otherFile'") -or -not $output.Contains('Skipped 1 of 2 profile files.')) {
        throw 'Interactive Undo did not honor and report the two independent choices.'
    }
    Set-JsonFileContent $copiedBackup $portableJson
}

# Missing or malformed files still fail validation before any policy is restored, even with the override.
Set-TextFileContent $policyPath $policyBefore
foreach ($condition in @('missing', 'invalid')) {
    if ($condition -eq 'missing') { [IO.File]::Delete($portableFile) }
    if ($condition -eq 'invalid') { Set-TextFileContent $portableFile '[' }
    $failure = ''
    try { & $scriptPath @undo -RestoreLegacyProfileFiles -Apply *> $null }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike '*saved copy is*' -or (Get-Utf8FileContent $policyPath) -cne $policyBefore) { throw "Unsafe legacy restore for $condition profile: $failure" }
}
Set-TextFileContent $portableFile $portableBefore

# The selected root may be an alias, but a link below it must not authorize file operations.
$profileAlias = Join-Path $portableRoot 'Linked'
$linkType = if ([IO.Path]::DirectorySeparatorChar -eq [char]'\') { 'Junction' } else { 'SymbolicLink' }
New-Item -ItemType $linkType -Path $profileAlias -Target (Split-Path -Parent $portableFile) -ErrorAction Stop | Out-Null
try {
    $aliasFile = Join-Path $profileAlias 'Preferences'
    if ((Test-PathIsUnderDirectory $aliasFile $portableRoot -RejectLinks) -or -not (Test-PathIsUnderDirectory $aliasFile $profileAlias -RejectLinks)) {
        throw 'Profile containment mishandled a linked folder.'
    }
    $failure = ''
    try { Assert-BackupProfileFile -ProfileFile ([pscustomobject]@{ originalPath = $aliasFile }) -ProfileRoot $portableRoot }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike 'Backup profile target is outside*') { throw 'Restore accepted a linked profile target.' }
}
finally { [IO.Directory]::Delete($profileAlias) }

# Undo a backup recorded through a profile-root alias using its explicitly selected real directory.
$realRoot = Resolve-FileSystemLinkPath $portableRoot
$oldRoot = Join-Path $TempRoot 'PreviousProfileRoot'
New-Item -ItemType $linkType -Path $oldRoot -Target $realRoot -ErrorAction Stop | Out-Null
try {
    Push-Location -LiteralPath $TempRoot
    try { $rootBackup = New-Backup -Directory $copiedDir -ScopeName LocalMachine -Target $target -PolicyNames @() -ProfileRoot './PreviousProfileRoot' -Manifest $manifest }
    finally { Pop-Location }
    $record = (Get-JsonFileContent $portableBackup).profileFiles[0]
    $savedPath = Resolve-ProfileBackupCopy $record $portableBackup
    $record.originalPath = Join-Path $oldRoot 'Default/Preferences'
    Copy-FileLiteral $savedPath (Join-Path (Get-ProfileBackupDirectory $rootBackup) $record.backupPath)
    Update-BackupProfileFiles -BackupPath $rootBackup -ProfileFiles @($record)
    $aliasData = Get-JsonFileContent $rootBackup
    if ($aliasData.profileRoot -cne $oldRoot) { throw 'The backup did not record its absolute profile root.' }
    $aliasData.policies = @([pscustomobject]@{ name = 'BraveRewardsDisabled'; existed = $false })
    Set-JsonFileContent $rootBackup $aliasData
    Set-TextFileContent $portableFile $appliedText
    Set-TextFileContent $policyPath $policyBefore
    $restore = @{ UndoFromBackup = $rootBackup; ProfileRoot = $realRoot; PolicyPath = $policyPath }

    $invalidLink = Join-Path $realRoot 'LinkBelowRoot'
    New-Item -ItemType $linkType -Path $invalidLink -Target (Split-Path -Parent $portableFile) -ErrorAction Stop | Out-Null
    try {
        foreach ($invalid in @((Join-Path $oldRoot 'LinkBelowRoot/Preferences'), (Join-Path $TempRoot 'Sibling/Preferences'), (Join-Path $oldRoot '../Sibling/Preferences'))) {
            $aliasData.profileFiles[0].originalPath = $invalid
            Set-JsonFileContent $rootBackup $aliasData
            $failure = Get-OutputGuardMessage ($restore + @{ Apply = $true })
            if ($failure -notlike 'Backup profile target is outside*' -or (Get-Utf8FileContent $policyPath) -cne $policyBefore) {
                throw "A rebased restore accepted an invalid profile path: $invalid $failure"
            }
        }
    }
    finally { [IO.Directory]::Delete($invalidLink) }
    $aliasData.profileFiles[0].originalPath = $record.originalPath
    Set-JsonFileContent $rootBackup $aliasData
    $preview = & $scriptPath @restore *>&1 | Out-String -Width 4096
    if (-not $preview.Contains("Would restore changed preferences in $(Join-Path $realRoot 'Default/Preferences')")) { throw 'Alias restore preview did not use the real destination.' }
    & $scriptPath @restore -Apply *> $null
    if ((Get-Utf8FileContent $portableFile) -cne $portableBefore -or (Get-JsonFileContent $policyPath).PSObject.Properties['BraveRewardsDisabled']) {
        throw 'Restore through the explicitly confirmed real profile root failed.'
    }
    [IO.Directory]::Delete($oldRoot)
    New-Item -ItemType $linkType -Path $oldRoot -Target $copiedDir -ErrorAction Stop | Out-Null
    Set-TextFileContent $policyPath $policyBefore
    $failure = Get-OutputGuardMessage ($restore + @{ Apply = $true })
    if ($failure -notlike 'Backup profile target is outside*' -or (Get-Utf8FileContent $policyPath) -cne $policyBefore) {
        throw 'A profile root alias that changed destination was accepted.'
    }
}
finally { [IO.Directory]::Delete($oldRoot) }

$aliasBackup = Join-Path $copiedDir 'BraveDebloater-linked.json'
$aliasDirectory = Get-ProfileBackupDirectory $aliasBackup
$relativeRecord = (Get-JsonFileContent $portableBackup).profileFiles[0]
Set-JsonFileContent $aliasBackup ([pscustomobject]@{ profileFiles = @($relativeRecord) })
New-Item -ItemType $linkType -Path $aliasDirectory -Target (Get-ProfileBackupDirectory $copiedBackup) -ErrorAction Stop | Out-Null
try {
    $failure = ''
    try { Resolve-ProfileBackupCopy $relativeRecord $aliasBackup | Out-Null }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike '*follows a link*' -or @(Get-BackupProfileFilePaths $aliasBackup $aliasDirectory).Count -gt 0) { throw 'Restore or pruning accepted a linked copy folder.' }
}
finally { [IO.Directory]::Delete($aliasDirectory) }

# Restore passes the validated absolute file path to both policy writers, but leaves defaults domains unchanged.
function Test-RestorePolicyTarget {
    param([string]$Kind, [string]$RecordedPath, [string]$AllowedPath, [string]$ExpectedPath, [switch]$SimulateManagedPlist, [switch]$ExpectRefusal)

    $resolver = (Get-Command Get-FullFileSystemPath).ScriptBlock
    function Get-FullFileSystemPath {
        param([string]$Path)
        if ($SimulateManagedPlist -and $Path -in @('com.brave.Browser.plist', '/Library/Managed Preferences/com.brave.Browser.plist')) {
            return '/Library/Managed Preferences/com.brave.Browser.plist'
        }
        & $resolver -Path $Path
    }
    function Resolve-PlatformName { param([string]$Name) return 'macOS' }
    function Test-IsAdministrator { return $true }
    $writes = New-Object System.Collections.Generic.List[object]
    function Set-PolicyValue { param($Target, $Name, $Definition) [void]$writes.Add(@{ Operation = 'set'; Path = $Target.Path }) }
    function Remove-PolicyValue { param($Target, $Name) [void]$writes.Add(@{ Operation = 'remove'; Path = $Target.Path }) }

    $restorePath = Join-Path $TempRoot 'relative-target-backup.json'
    $restoreBackup = [ordered]@{
        schemaVersion = 1
        platform = 'macOS'
        policyKind = $Kind
        registryPath = $RecordedPath
        policies = @(
            @{ name = 'BraveRewardsDisabled'; existed = $true; kind = 'DWord'; value = 1 },
            @{ name = 'BraveWalletDisabled'; existed = $false }
        )
        profileFiles = @()
    }
    Set-JsonFileContent -Path $restorePath -Object $restoreBackup
    if ($ExpectRefusal) {
        # The preview is refused too, and an unelevated run is not sent to sudo: root cannot restore this either.
        function Test-IsAdministrator { return $false }
        foreach ($apply in @($false, $true)) {
            $refusal = ''
            try { Restore-RegistryBackup -BackupPath $restorePath -Manifest $manifest -AllowedPolicyPath $AllowedPath -DoApply:$apply *> $null }
            catch { $refusal = $_.Exception.Message }
            if ($refusal -notlike "This backup targets $ExpectedPath, which macOS only fills from a configuration profile*") { throw "Restore to $ExpectedPath was not refused (apply: $apply): $refusal" }
            if ($writes.Count -ne 0) { throw 'A refused restore called a policy writer.' }
        }
        return
    }
    Restore-RegistryBackup -BackupPath $restorePath -Manifest $manifest -AllowedPolicyPath $AllowedPath *> $null
    if ($writes.Count -ne 0) { throw 'Restore preview called a policy writer.' }
    Restore-RegistryBackup -BackupPath $restorePath -Manifest $manifest -AllowedPolicyPath $AllowedPath -DoApply *> $null
    if ($writes.Count -ne 2 -or $writes[0].Operation -ne 'set' -or $writes[1].Operation -ne 'remove') {
        throw 'Restore did not call both policy writers.'
    }
    foreach ($write in $writes) {
        if ($write.Path -cne $ExpectedPath) { throw "Restore $($write.Operation) used '$($write.Path)' instead of '$ExpectedPath'." }
    }
}

$relativeTargetDirectory = Join-Path $TempRoot 'relative-target'
New-DirectoryLiteral -Path $relativeTargetDirectory
Push-Location -LiteralPath $relativeTargetDirectory
try {
    $plistPath = Join-Path $relativeTargetDirectory 'custom.plist'
    Test-RestorePolicyTarget -Kind MacOSPlist -RecordedPath 'custom.plist' -AllowedPath $plistPath -ExpectedPath $plistPath
    Test-RestorePolicyTarget -Kind MacOSPlist -RecordedPath 'com.brave.Browser.plist' -ExpectedPath '/Library/Managed Preferences/com.brave.Browser.plist' -SimulateManagedPlist -ExpectRefusal
    $jsonPath = Join-Path $relativeTargetDirectory 'custom.json'
    Test-RestorePolicyTarget -Kind JsonFile -RecordedPath 'custom.json' -AllowedPath $jsonPath -ExpectedPath $jsonPath
    foreach ($channel in @('Stable', 'Beta', 'Nightly')) {
        $suffix = if ($channel -eq 'Stable') { '' } else { '.' + $channel.ToLowerInvariant() }
        $domain = "com.brave.Browser$suffix"
        $userTarget = Get-PolicyTarget -PlatformName macOS -ScopeName CurrentUser -Channel $channel -ReadOnly
        $machineTarget = Get-PolicyTarget -PlatformName macOS -ScopeName LocalMachine -Channel $channel -ReadOnly
        if ($userTarget.Path -cne $domain -or $machineTarget.Path -cne "/Library/Managed Preferences/$domain.plist" -or -not (Get-MacOSUserProfilePolicyPath -Channel $channel).EndsWith("/$domain.plist")) {
            throw "$channel did not select its own defaults domain and managed plists."
        }
        Test-RestorePolicyTarget -Kind MacOSDefaults -RecordedPath $domain -ExpectedPath $domain
        Assert-BackupRegistryPath -RegistryPath $machineTarget.Path
        Assert-BackupPolicyKind -Backup ([pscustomobject]@{policyKind='MacOSPlist'}) -RegistryPath $machineTarget.Path
        $export = Join-Path $TempRoot "$channel.mobileconfig"
        & $scriptPath -Platform macOS -Channel $channel -OnlyFeature Rewards -ExportPolicyPath $export *> $null
        [xml]$profile = Get-Utf8FileContent -Path $export
        $identifier = $profile.SelectSingleNode('/plist/dict/key[text()="PayloadIdentifier"]/following-sibling::*[1]').InnerText
        if ($identifier -cne "org.bravedebloater.brave$suffix" -or -not $profile.SelectSingleNode("//dict/key[text()='$domain']/following-sibling::dict/key[text()='Forced']")) {
            throw "$channel exported the wrong profile identifier or managed domain."
        }
    }
    $failure = ''
    try { Assert-BackupRegistryPath -RegistryPath 'com.brave.Browser.unknown' }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike '*untrusted registry path*') { throw 'Restore accepted an unknown macOS defaults domain.' }

    & {
        function Get-PolicyValue { return [pscustomobject]@{ ReadError = $true; ErrorMessage = 'access denied' } }
        $failure = ''
        try { New-Backup -Directory $relativeTargetDirectory -ScopeName CurrentUser -Target $userTarget -PolicyNames Probe -Manifest $manifest | Out-Null }
        catch { $failure = $_.Exception.Message }
        if ($failure -notlike "Could not back up policy 'Probe'*access denied*") { throw 'An unreadable preference was accepted as an empty backup.' }
    }
}
finally { Pop-Location }

if ((Get-Variable -Name IsLinux -Scope Global -ErrorAction SilentlyContinue) -and $IsLinux) {
    $realPolicy = Join-Path $TempRoot 'linked-policy-source.json'
    $policyLink = Join-Path $TempRoot 'linked-policy.json'
    $linkBackups = Join-Path $TempRoot 'linked-policy-backups'
    Set-TextFileContent $realPolicy '{"Other":"keep"}'
    New-Item -ItemType SymbolicLink -Path $policyLink -Target $realPolicy | Out-Null
    & $scriptPath -Platform Linux -OnlyFeature Rewards -PolicyPath $policyLink -BackupDirectory $linkBackups -Apply *> $null
    $linkBackup = (Get-ChildItem -LiteralPath $linkBackups -Filter 'BraveDebloater-*.json' -File).FullName
    if ((Get-Item -LiteralPath $policyLink).LinkType -ne 'SymbolicLink' -or
        (Get-JsonFileContent $linkBackup).registryPath -cne $realPolicy -or (Get-JsonFileContent $realPolicy).BraveRewardsDisabled -ne $true) {
        throw 'Applying through a policy link did not update and back up the real file.'
    }

    & {
        function Resolve-LinuxPolicyPath {
            param([string]$Path)
            if ($Path -cne $policyLink) { throw 'Undo resolved a path again after authorizing it.' }
            return $realPolicy
        }
        # Model a failed no-follow check after selection. No actual paths are changed.
        function Test-PathIsUnderDirectory { return $false }
        foreach ($apply in @($false, $true)) {
            $failure = ''
            try { Restore-RegistryBackup -BackupPath $linkBackup -AllowedPolicyPath $policyLink -Manifest $manifest -DoApply:$apply *> $null }
            catch { $failure = $_.Exception.Message }
            if ($failure -notlike '*inspect its destination*' -or (Get-JsonFileContent $realPolicy).BraveRewardsDisabled -ne $true) {
                throw "Undo did not reject a change to the authorized destination before writing: $failure"
            }
        }
    }

    $otherPolicy = Join-Path $TempRoot 'linked-policy-other.json'
    Set-TextFileContent $otherPolicy '{"Other":"untouched"}'
    [IO.File]::Delete($policyLink)
    New-Item -ItemType SymbolicLink -Path $policyLink -Target $otherPolicy | Out-Null
    $failure = ''
    try { & $scriptPath -UndoFromBackup $linkBackup -PolicyPath $policyLink -Apply *> $null }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike '*selected policy link points to*' -or (Get-Utf8FileContent $otherPolicy) -cne '{"Other":"untouched"}') {
        throw 'Undo accepted a policy link that had been redirected since apply.'
    }
    [IO.File]::Delete($policyLink)
    New-Item -ItemType SymbolicLink -Path $policyLink -Target $realPolicy | Out-Null
    & $scriptPath -UndoFromBackup $linkBackup -PolicyPath $policyLink -Apply *> $null
    $restoredPolicy = Get-JsonFileContent $realPolicy
    if ((Get-Item -LiteralPath $policyLink).LinkType -ne 'SymbolicLink' -or $restoredPolicy.Other -cne 'keep' -or $restoredPolicy.PSObject.Properties['BraveRewardsDisabled']) {
        throw 'Undo through the policy link failed to preserve the link and restore the original settings.'
    }

    # Older backups recorded the link. Restoring those requires the caller to confirm the real file.
    $legacyLinkBackup = Get-JsonFileContent $linkBackup
    $legacyLinkBackup.registryPath = $policyLink
    Set-JsonFileContent $linkBackup $legacyLinkBackup
    Set-TextFileContent $realPolicy '{"BraveRewardsDisabled":true}'
    $failure = ''
    try { & $scriptPath -UndoFromBackup $linkBackup -PolicyPath $policyLink -Apply *> $null }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike '*inspect its destination*' -or (Get-JsonFileContent $realPolicy).BraveRewardsDisabled -ne $true) {
        throw 'Undo accepted a legacy policy link without a confirmed destination.'
    }
    & $scriptPath -UndoFromBackup $linkBackup -PolicyPath $realPolicy -Apply *> $null
    if ((Get-JsonFileContent $realPolicy).PSObject.Properties['BraveRewardsDisabled']) { throw 'Undo with a confirmed legacy link destination failed.' }

    # Original must combine that older record of the link with a newer backup of the real file.
    Set-TextFileContent $realPolicy '{"Other":"keep","BraveRewardsDisabled":true}'
    & $scriptPath -Platform Linux -OnlyFeature Rewards,Wallet -PolicyPath $policyLink -BackupDirectory $linkBackups -Apply *> $null
    & $scriptPath -UndoFromBackup Original -PolicyPath $realPolicy -BackupDirectory $linkBackups -Apply *> $null
    $originalPolicy = Get-JsonFileContent $realPolicy
    if (@($originalPolicy.PSObject.Properties).Count -ne 1 -or $originalPolicy.Other -cne 'keep') { throw 'Original ignored an older backup that recorded a policy link.' }

    & {
        $systemPolicy = '/etc/brave/policies/managed/BraveDebloater.json'
        $systemBackup = Join-Path $TempRoot 'system-link-backup.json'
        $systemRecord = Get-JsonFileContent $linkBackup
        $systemRecord.registryPath = $systemPolicy
        Set-JsonFileContent $systemBackup $systemRecord
        function Test-PathIsUnderDirectory { return $false }
        function Test-IsAdministrator { return $true }
        function Set-PolicyValue { throw 'Unexpected policy write.' }
        function Remove-PolicyValue { throw 'Unexpected policy removal.' }
        foreach ($apply in @($false, $true)) {
            $failure = ''
            try { Get-PolicyTarget -PlatformName Linux -ScopeName LocalMachine -Apply:$apply | Out-Null }
            catch { $failure = $_.Exception.Message }
            if ($failure -notlike '*inspect its destination*') { throw 'The policy plan accepted a linked system path.' }
            $failure = ''
            try { Restore-RegistryBackup -BackupPath $systemBackup -Manifest $manifest -DoApply:$apply *> $null }
            catch { $failure = $_.Exception.Message }
            if ($failure -notlike '*inspect its destination*') { throw 'The restore plan accepted a linked system path.' }
        }
        if ((Get-PolicyTarget -PlatformName Linux -ScopeName LocalMachine -ReadOnly).Path -cne $systemPolicy) { throw 'A read-only inspection was blocked.' }
    }

    # Restore must not treat differently cased sibling paths as trusted on case-sensitive systems.
    $outsideProfile = Join-Path (Join-Path $TempRoot 'profiles') 'Default/Preferences'
    $outsidePolicy = Join-Path $TempRoot 'Policies.json'
    $outsideBackup = Join-Path (Join-Path (Split-Path -Parent $backupPath) 'PROFILE-FILES') 'copy.bak'
    Set-TextFileContent -Path $outsideProfile -Content 'outside profile'
    Set-TextFileContent -Path $outsidePolicy -Content '{"BraveRewardsDisabled":false}'
    Set-TextFileContent -Path $outsideBackup -Content $original
    Set-TextFileContent -Path $policyPath -Content '{"BraveRewardsDisabled":true}'

    foreach ($case in @(
        @{ Field = 'originalPath'; Path = $outsideProfile; Error = 'Backup profile target is outside the selected profile root:*' },
        @{ Field = 'backupPath'; Path = $outsideBackup; Error = 'Backup profile source is outside the expected backup folder:*' },
        @{ Field = 'originalPath'; Path = (Join-Path $profileRoot 'Default/preferences'); Error = 'Backup profile target is not a Brave Preferences file:*' },
        @{ Field = 'registryPath'; Path = $outsidePolicy; Error = 'Backup contains untrusted registry path*' }
    )) {
        $tamperedBackup = ConvertFrom-JsonText (ConvertTo-Json -InputObject $backup -Depth 20)
        if ($case.Field -eq 'registryPath') { $tamperedBackup.registryPath = $case.Path }
        else { $tamperedBackup.profileFiles[0].($case.Field) = $case.Path }
        $tamperedPath = $backupPath
        Set-JsonFileContent -Path $tamperedPath -Object $tamperedBackup
        foreach ($apply in @($false, $true)) {
            $failure = ''
            try { Restore-RegistryBackup -BackupPath $tamperedPath -Manifest $manifest -ProfileRoot $profileRoot -AllowedPolicyPath $policyPath -DoApply:$apply *> $null }
            catch { $failure = $_.Exception.Message }
            if ($failure -notlike $case.Error) { throw "Case-mismatched $($case.Field) was not rejected: $failure" }
            if ((Get-Utf8FileContent -Path $policyPath) -cne '{"BraveRewardsDisabled":true}' -or
                (Get-Utf8FileContent -Path $outsideProfile) -cne 'outside profile' -or
                (Get-Utf8FileContent -Path $outsidePolicy) -cne '{"BraveRewardsDisabled":false}') {
                throw 'Rejected restore changed a policy or profile file.'
            }
        }
    }
    Set-JsonFileContent -Path $backupPath -Object $backup
    $failure = ''
    try { Assert-BackupRegistryPath -RegistryPath '/etc/BRAVE/policies/managed/BraveDebloater.json' }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike 'Backup contains untrusted registry path*') { throw 'Case-mismatched default policy path was not rejected.' }
}
elseif ([System.IO.Path]::DirectorySeparatorChar -eq [char]'\') {
    if (-not (Test-PathIsUnderDirectory -Path ((Join-Path $profileRoot 'Default/Preferences').ToUpperInvariant()) -Directory $profileRoot)) {
        throw 'Windows path containment rejected a case-only difference.'
    }
    if (-not (Test-AllowedPolicyPathMatches -RegistryPath ($policyPath.ToUpperInvariant()) -AllowedPolicyPath $policyPath)) {
        throw 'Windows policy path comparison rejected a case-only difference.'
    }
}

# A failed journal write must leave the profile untouched.
function Invoke-UnrecordedCleanup {
    function Update-BackupProfileFiles { throw 'Injected backup record write failure' }
    Invoke-ProfilePreferenceCleanup -Root $profileRoot -Manifest $manifest -BackupPath $backupPath -SelectedFeatureIds Rewards -UseFeatureFilter -DoApply
}
$failure = ''
try { Invoke-UnrecordedCleanup *> $null }
catch { $failure = $_.Exception.Message }
if ($failure -ne 'Injected backup record write failure') { throw "Unexpected backup failure: $failure" }
if ((Get-Utf8FileContent -Path $firstProfile) -cne $original) { throw 'Cleanup modified a profile without recording its backup.' }

# Missing recovery files must stop restore before policies change, including in previews.
$missingBackup = Get-JsonFileContent -Path $backupPath
$missingBackup.profileFiles[1].backupPath = Join-Path (Get-ProfileBackupDirectory -BackupPath $backupPath) 'missing.bak'
Set-JsonFileContent -Path $backupPath -Object $missingBackup
Set-TextFileContent -Path $policyPath -Content '{"BraveRewardsDisabled":true}'
foreach ($apply in @($false, $true)) {
    $failure = ''
    try { Restore-RegistryBackup -BackupPath $backupPath -Manifest $manifest -ProfileRoot $profileRoot -AllowedPolicyPath $policyPath -DoApply:$apply *> $null }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike 'Profile backup file is missing:*') { throw "Missing profile copy was not rejected: $failure" }
    if ((Get-Utf8FileContent -Path $policyPath) -cne '{"BraveRewardsDisabled":true}') { throw 'Incomplete restore changed policies.' }
}

# Already-correct preferences keep their bytes and timestamp and create no profile backup copies.
Set-TextFileContent -Path $firstProfile -Content '{ "brave": { "rewards": { "enabled": false } } }'
Set-TextFileContent -Path $secondProfile -Content '{ "brave": { "rewards": { "enabled": false } } }'
$before = Get-Utf8FileContent -Path $firstProfile
$timestamp = [datetime]'2020-01-01T00:00:00Z'
[System.IO.File]::SetLastWriteTimeUtc($firstProfile, $timestamp)
$timestamp = [System.IO.File]::GetLastWriteTimeUtc($firstProfile)
$noOpBackup = New-Backup -Directory (Join-Path $TempRoot 'NoOpBackups') -ScopeName CurrentUser -Target $target -PolicyNames @('BraveRewardsDisabled') -ProfileRoot $profileRoot -Manifest $manifest
$preview = Invoke-ProfilePreferenceCleanup -Root $profileRoot -Manifest $manifest -SelectedFeatureIds Rewards -UseFeatureFilter *>&1 | Out-String
if ($preview -notlike '*Already set:*') { throw 'Preview did not explain unchanged preferences.' }
Invoke-ProfilePreferenceCleanup -Root $profileRoot -Manifest $manifest -BackupPath $noOpBackup -SelectedFeatureIds Rewards -UseFeatureFilter -DoApply *> $null
if ((Get-Utf8FileContent -Path $firstProfile) -cne $before -or [System.IO.File]::GetLastWriteTimeUtc($firstProfile) -ne $timestamp) { throw 'Already-correct Preferences was rewritten.' }
if (@((Get-JsonFileContent -Path $noOpBackup).profileFiles).Count -ne 0) { throw 'Unchanged preferences created backup copies.' }

# A string that spells a boolean still needs correction to the JSON boolean type.
Set-TextFileContent -Path $firstProfile -Content '{"brave":{"rewards":{"enabled":"false"}}}'
Invoke-ProfilePreferenceCleanup -Root $profileRoot -Manifest $manifest -BackupPath $noOpBackup -SelectedFeatureIds Rewards -UseFeatureFilter -DoApply *> $null
$correctedValue = (Get-JsonFileContent -Path $firstProfile).brave.rewards.enabled
if ($correctedValue -isnot [bool] -or $correctedValue) { throw 'Cleanup confused a string with a boolean preference.' }

# PowerShell 7 without -DateKind parses date strings as DateTime; those files must be skipped, not rewritten.
if ($PSVersionTable.PSVersion.Major -ge 6) {
    function Invoke-CleanupWithoutDateKind {
        function Test-JsonDateKindSupported { return $false }
        Invoke-ProfilePreferenceCleanup -Root $profileRoot -Manifest $manifest -BackupPath $noOpBackup -SelectedFeatureIds Rewards -UseFeatureFilter -DoApply
    }
    $dateContent = '{"sync":{"last_synced":"2023-01-01T12:00:00.1234567+13:00"},"brave":{"rewards":{"enabled":true}}}'
    Set-TextFileContent -Path $firstProfile -Content $dateContent
    $dateOutput = Invoke-CleanupWithoutDateKind *>&1 | Out-String
    if ($dateOutput -notlike '*it contains date values*') { throw 'Cleanup without -DateKind did not explain the skipped file.' }
    if ((Get-Utf8FileContent -Path $firstProfile) -cne $dateContent) { throw 'Cleanup without -DateKind rewrote a Preferences file with date values.' }

    # The same applies to the managed policy file, which every set or remove re-serializes.
    function Invoke-PolicyWriteWithoutDateKind {
        param([scriptblock]$Write)
        function Test-JsonDateKindSupported { return $false }
        & $Write
    }
    $datePolicyContent = '{"HomepageLocation":"2023-01-01T12:00:00.1234567+13:00","BraveRewardsDisabled":false}'
    foreach ($write in @(
        { Set-PolicyValue -Target $target -Name 'BraveRewardsDisabled' -Definition ([pscustomobject]@{ type = 'DWord'; value = 1 }) },
        { Remove-PolicyValue -Target $target -Name 'BraveRewardsDisabled' }
    )) {
        Set-TextFileContent -Path $policyPath -Content $datePolicyContent
        $failure = ''
        try { Invoke-PolicyWriteWithoutDateKind -Write $write *> $null }
        catch { $failure = $_.Exception.Message }
        if ($failure -notlike '*contains date values*') { throw "Policy write without -DateKind was not refused: $failure" }
        if ((Get-Utf8FileContent -Path $policyPath) -cne $datePolicyContent) { throw 'Policy write without -DateKind rewrote a policy file with date values.' }
    }
}

# A matching -PolicyPath must never authorize an unrelated registry key.
foreach ($untrustedPath in @('Registry::HKEY_CURRENT_USER\Software\NotBrave', 'Registry::HKEY_LOCAL_MACHINE\Software\NotBrave')) {
    $failure = ''
    try { Assert-BackupRegistryPath -RegistryPath $untrustedPath -AllowedPolicyPath $untrustedPath }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike '*untrusted registry path*') { throw 'PolicyPath bypassed the Brave registry restore allowlist.' }
}

$userPath = Get-RegistryPolicyPath -ScopeName CurrentUser -UserSid 'S-1-5-21-1001'
foreach ($scope in @('CurrentUser', 'LocalMachine')) {
    $failure = ''
    try { Assert-BackupRegistryPath -RegistryPath (Get-RegistryPolicyPath $scope) -AllowedUserPolicyPath $userPath }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike '*untrusted registry path*') { throw "-UserSid allowed a $scope restore." }
}
foreach ($version in @($true, '1', @(1), @())) {
    $failure = ''
    try { Assert-BackupSchemaVersion ([pscustomobject]@{ schemaVersion = $version }) }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike 'Unsupported backup schema version*') { throw 'Accepted a non-integer schema version.' }
}
$invalidBackup = Join-Path $TempRoot 'invalid-backup.json'
$registryBackup = '{"schemaVersion":1,"registryPath":"Registry::HKEY_CURRENT_USER\\Software\\Policies\\BraveSoftware\\Brave","policies":[]}'
Set-TextFileContent $invalidBackup "[$registryBackup]"
$message = Get-OutputGuardMessage @{ UndoFromBackup = $invalidBackup }
if ($message -notlike '*Expected a JSON object*') { throw "Accepted an array as a backup. $message" }
Set-TextFileContent $invalidBackup $registryBackup
$message = Get-OutputGuardMessage @{ UndoFromBackup = $invalidBackup; PolicyPath = $policyPath }
if ($message -notlike '*does not match the selected policy path*') { throw "A file restore accepted a registry backup. $message" }

# Refuse the whole plan before changing even the first key.
$invalidBytes = [byte[]]([Text.Encoding]::UTF8.GetBytes('{"other":"') + 255 + [Text.Encoding]::UTF8.GetBytes('"}'))
[IO.File]::WriteAllBytes($policyPath, $invalidBytes)
$message = Get-OutputGuardMessage @{ Platform = 'Linux'; PolicyPath = $policyPath; OnlyFeature = 'Rewards'; Apply = $true; NoBackup = $true }
if (-not $message -or [Convert]::ToBase64String([IO.File]::ReadAllBytes($policyPath)) -cne [Convert]::ToBase64String($invalidBytes)) {
    throw 'Apply replaced invalid UTF-8 bytes in an unrelated policy.'
}
foreach ($invalid in @('[{"BraveRewardsDisabled":false}]', '{"bravewalletdisabled":false}')) {
    Set-TextFileContent $policyPath $invalid
    foreach ($noBackup in @($true, $false)) {
        $message = Get-OutputGuardMessage @{ Platform = 'Linux'; PolicyPath = $policyPath; OnlyFeature = 'Rewards Wallet'; Apply = $true; NoBackup = $noBackup; BackupDirectory = $retentionDirectory }
        if ($message -notmatch 'JSON object|capitalization' -or (Get-Utf8FileContent $policyPath) -cne $invalid) {
            throw "Unsafe managed policy rewrite. $message"
        }
    }
}

# Setting and removing a managed policy must preserve deeply nested unrelated values.
$nested = [pscustomobject]@{ marker = 'keep me'; values = @(1, 'two', $false) }
for ($level = 0; $level -lt 30; $level++) {
    $nested = [pscustomobject]@{ child = $nested }
}
$deepPolicy = [pscustomobject]@{ UnrelatedPolicy = $nested; BraveRewardsDisabled = $false }
$expectedNested = ConvertTo-Json -InputObject $nested -Depth 100 -Compress
Set-JsonFileContent -Path $policyPath -Object $deepPolicy -Depth 100
foreach ($write in @(
    { Set-PolicyValue -Target $target -Name 'BraveRewardsDisabled' -Definition ([pscustomobject]@{ type = 'DWord'; value = 1 }) },
    { Remove-PolicyValue -Target $target -Name 'BraveRewardsDisabled' }
)) {
    & $write
    $actualNested = ConvertTo-Json -InputObject (Get-JsonFileContent -Path $policyPath).UnrelatedPolicy -Depth 100 -Compress
    if ($actualNested -cne $expectedNested) { throw 'Policy write truncated unrelated nested JSON.' }
}

# Refuse depth overflow before touching an existing file, including nested arrays.
foreach ($container in @('Object', 'Array')) {
    $tooDeep = [pscustomobject]@{ marker = 'keep me' }
    for ($level = 0; $level -lt 102; $level++) {
        if ($container -eq 'Object') { $tooDeep = [pscustomobject]@{ child = $tooDeep } }
        else { $tooDeep = ,$tooDeep }
    }
    $originalBytes = Get-Utf8FileContent -Path $policyPath
    $failure = ''
    try { Set-JsonFileContent -Path $policyPath -Object $tooDeep -Depth 100 }
    catch { $failure = $_.Exception.Message }
    if ($failure -notlike 'JSON nesting exceeds*') { throw "Depth overflow was not rejected for ${container}: $failure" }
    if ((Get-Utf8FileContent -Path $policyPath) -cne $originalBytes) { throw 'Depth overflow changed the original file.' }
}

foreach ($mode in @('Unmanaged', 'Automatic', 'Off')) {
    $listing = & $scriptPath -Platform Linux -OnlyFeature Rewards -DnsOverHttps $mode -List *>&1 | Out-String
    if ($listing -notlike '*Remove if present: DnsOverHttpsTemplates.*') { throw 'DNS listing omitted resolver removal.' }
    if ($mode -eq 'Unmanaged' -and $listing -notlike '*Remove if present: DnsOverHttpsMode.*') { throw 'DNS listing omitted mode removal.' }
    if ($listing -notlike '*Policy plan:*') { throw 'Policy listing omitted totals.' }
}

$definitions = Get-ManifestMap -Object $manifest.policies
if (-not $definitions.ContainsKey('AutofillSettings')) { throw 'Autofill must use the supported AutofillSettings policy.' }
$autofill = $definitions['AutofillSettings']
$expectedAutofill = '[{"url_pattern":"*","blocked_types":["contact_info","payments"]}]'
$autofillPayload = Get-PolicyPayload -PolicyNames AutofillSettings -PolicyDefinitions $definitions
$reordered = ConvertFrom-JsonText -Json '{"rules":[{"blocked_types":["contact_info","payments"],"url_pattern":"*"}]}'
foreach ($actual in @($expectedAutofill, $reordered.rules)) {
    if (-not (Test-PolicyValueMatches -ActualValue $actual -ExpectedValue $autofill.value -Type Json)) { throw 'Structured policy comparison depends on encoding or object property order.' }
}
if (-not (Test-JsonValuesEqual -Left ([pscustomobject]@{}) -Right ([pscustomobject]@{}))) { throw 'Structured policy comparison rejected empty objects.' }
if (Test-PolicyValueMatches -ActualValue '[{"url_pattern":"*","blocked_types":["payments"]}]' -ExpectedValue $autofill.value -Type Json) { throw 'Structured policy comparison ignored different values.' }
if ((ConvertTo-Json -InputObject $autofillPayload.AutofillSettings -Compress -Depth 20) -cne $expectedAutofill) { throw 'AutofillSettings lost its array or blocked the wrong data types.' }
$autofillReg = ConvertTo-RegFileDocument -RegistryPath (Get-RegistryPolicyPath -ScopeName CurrentUser) -Payload $autofillPayload
if (-not $autofillReg.Contains(('"AutofillSettings"="' + $expectedAutofill.Replace('"', '\"') + '"'))) { throw 'Registry export did not serialize AutofillSettings as a JSON string.' }
foreach ($mobileConfig in @($false, $true)) {
    [xml]$plist = ConvertTo-PlistDocument -Payload $autofillPayload -MobileConfig:$mobileConfig
    $rules = $plist.SelectSingleNode('//key[text()="AutofillSettings"]/following-sibling::*[1]')
    if ($rules.Name -ne 'array' -or $rules.SelectNodes('dict').Count -ne 1) { throw 'Plist export did not encode AutofillSettings as an array of dictionaries.' }
    if ($rules.SelectSingleNode('dict/key[text()="url_pattern"]/following-sibling::*[1]').InnerText -cne '*') { throw 'Plist export lost the Autofill URL pattern.' }
    if (($rules.SelectNodes('dict/key[text()="blocked_types"]/following-sibling::*[1]/string') | ForEach-Object { $_.InnerText }) -join ',' -cne 'contact_info,payments') { throw 'Plist export lost the blocked Autofill types.' }
}

# Only an explicit PayloadScope reaches the profile, at the top level where macOS reads it.
[xml]$systemProfile = ConvertTo-PlistDocument -Payload $autofillPayload -MobileConfig -PayloadScope System
if ($systemProfile.SelectSingleNode('/plist/dict/key[text()="PayloadScope"]/following-sibling::*[1]').InnerText -cne 'System') { throw 'Configuration profile export did not write PayloadScope System at the top level.' }
if ($systemProfile.SelectNodes('//key[text()="PayloadScope"]').Count -ne 1) { throw 'Configuration profile export wrote PayloadScope more than once.' }
[xml]$unscopedProfile = ConvertTo-PlistDocument -Payload $autofillPayload -MobileConfig
if ($null -ne $unscopedProfile.SelectSingleNode('//key[text()="PayloadScope"]')) { throw 'Configuration profile export wrote PayloadScope without being asked.' }

$savedSudoUser = $env:SUDO_USER
try {
    $env:SUDO_USER = 'bd-sudo-user'
    if ((Get-MacOSUserProfilePolicyPath) -cne '/Library/Managed Preferences/bd-sudo-user/com.brave.Browser.plist') { throw 'The macOS user profile policy path did not use the sudo account.' }
    $env:SUDO_USER = $null
    if ((Get-MacOSUserProfilePolicyPath) -cne "/Library/Managed Preferences/$([Environment]::UserName)/com.brave.Browser.plist") { throw 'The macOS user profile policy path did not use the current account.' }
}
finally {
    $env:SUDO_USER = $savedSudoUser
}

function Test-AutofillRegistryWriter {
    function Test-Path { param($LiteralPath) return $true }
    function New-ItemProperty {
        param($LiteralPath, $Name, $Value, $PropertyType, [switch]$Force)
        if ($Name -ne 'AutofillSettings' -or $PropertyType -ne 'String' -or $Value -cne $expectedAutofill) { throw 'Registry writer did not store AutofillSettings as REG_SZ JSON.' }
    }
    Set-BravePolicy -BasePath (Get-RegistryPolicyPath -ScopeName CurrentUser) -Name AutofillSettings -Definition $autofill
}
Test-AutofillRegistryWriter

# A standard Windows account may read Software\Policies but cannot create Brave's missing keys.
if ((Resolve-PlatformName Auto) -eq 'Windows') {
    & {
        $probe = [pscustomobject]@{ Existing = 'Software\Policies'; Writable = $false; Calls = (New-Object System.Collections.Generic.List[string]) }
        $probe | Add-Member ScriptMethod Dispose {}
        $probe | Add-Member ScriptMethod OpenSubKey {
            param($Path, $Mode, $Right)
            $this.Calls.Add("$Right $Path")
            if ($Path -ne $this.Existing) { return $null }
            if (-not $this.Writable) { throw [System.Security.SecurityException]::new('Access denied') }
            return $this
        }
        function Get-Item {
            param($LiteralPath)
            if ($LiteralPath -eq 'Registry::HKEY_CURRENT_USER') { return $probe }
            throw "Unexpected registry read: $LiteralPath"
        }
        function Test-Path {
            param($LiteralPath, $PathType = 'Any')
            if ($LiteralPath -like 'Registry::*') { return $false }
            Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath -PathType $PathType
        }
        function New-Item { throw 'Unexpected key creation.' }
        function New-ItemProperty { throw 'Unexpected registry write.' }
        function Remove-ItemProperty { throw 'Unexpected registry removal.' }

        $backupDir = Join-Path $TempRoot 'DeniedRegistry'
        $options = @{ Platform = 'Windows'; OnlyFeature = 'Rewards'; BackupDirectory = $backupDir }
        $preview = & $scriptPath @options -Apply -WhatIf *>&1 | Out-String -Width 4096
        if (-not $preview.Contains('Windows denied write access to HKCU\Software\Policies.') -or
            -not $preview.Contains('Would set BraveRewardsDisabled') -or -not $preview.Contains('-UserSid')) {
            throw "A denied preview should explain access and still show the plan. $preview"
        }
        if (($probe.Calls -join ',') -cne 'SetValue Software\Policies\BraveSoftware\Brave,CreateSubKey Software\Policies\BraveSoftware,CreateSubKey Software\Policies') {
            throw "Wrong registry access checks: $($probe.Calls)"
        }
        foreach ($noBackup in @($false, $true)) {
            $message = Get-OutputGuardMessage ($options + @{ Apply = $true; NoBackup = $noBackup })
            if ($message -notlike 'Windows denied write access*whoami /user*-UserSid*' -or (Test-Path -LiteralPath $backupDir)) {
                throw "Apply did not stop before backup on access denial. $message"
            }
        }
        $probe.Existing = ''
        $message = Get-OutputGuardMessage ($options + @{ Apply = $true })
        if ($message -notlike 'Windows denied write access to HKEY_CURRENT_USER.*' -or
            $probe.Calls[-1] -cne 'CreateSubKey ' -or (Test-Path -LiteralPath $backupDir)) {
            throw "Apply missed a read-only hive with no Software key. $message"
        }
        $probe.Existing = 'Software\Policies\BraveSoftware\Brave'
        $message = Get-OutputGuardMessage ($options + @{ Apply = $true })
        if (-not $message.Contains("HKCU\$($probe.Existing).")) { throw "Missed a read-only Brave key. $message" }

        $probe.Writable = $true
        $probe.Calls.Clear()
        $preview = & $scriptPath @options *>&1 | Out-String -Width 4096
        if ($preview.Contains('Windows denied') -or ($probe.Calls -join ',') -cne "SetValue $($probe.Existing)") {
            throw 'A writable Brave key should not require access to create sibling keys.'
        }
        $probe.Calls.Clear()
        & $scriptPath -Platform Windows -OnlyFeature NewTabBackgrounds *> $null
        if ($probe.Calls.Count) { throw 'A profile-only plan checked registry write access.' }
    }
}

$autofillRoot = Join-Path $TempRoot 'Autofill'
New-DirectoryLiteral -Path $autofillRoot
$autofillPath = Join-Path $autofillRoot 'policy.json'
foreach ($priorRules in @('[]', '[{"url_pattern":"https://example.com","blocked_types":["payments"]}]', '[{"url_pattern":"*","blocked_types":["identity_docs"]},{"url_pattern":"https://example.com","blocked_types":["travel"]}]')) {
    $before = '{"AutofillSettings":' + $priorRules + ',"AutofillCreditCardEnabled":true,"AutofillAddressEnabled":false,"Unrelated":"keep"}'
    Set-TextFileContent -Path $autofillPath -Content $before
    $autofillBackups = Join-Path $autofillRoot ([guid]::NewGuid().ToString('N'))
    $preview = & $scriptPath -Platform Linux -OnlyFeature Autofill -PolicyPath $autofillPath -BackupDirectory $autofillBackups *>&1 | Out-String
    if ($preview -notlike '*Would set AutofillSettings*' -or $preview -notlike '*Would remove AutofillCreditCardEnabled*' -or $preview -notlike '*Would remove AutofillAddressEnabled*') { throw 'Autofill migration preview omitted a policy change.' }
    if ((Get-Utf8FileContent -Path $autofillPath) -cne $before -or (Test-Path -LiteralPath $autofillBackups)) { throw 'Autofill preview wrote files.' }
    & $scriptPath -Platform Linux -OnlyFeature Autofill -PolicyPath $autofillPath -BackupDirectory $autofillBackups -Apply -Confirm:$false *> $null
    $applied = Get-JsonFileContent -Path $autofillPath
    if ((ConvertTo-Json -InputObject $applied.AutofillSettings -Compress -Depth 20) -cne $expectedAutofill -or $applied.Unrelated -cne 'keep') { throw 'Autofill migration wrote the wrong structured policy or changed unrelated data.' }
    if ($applied.PSObject.Properties['AutofillCreditCardEnabled'] -or $applied.PSObject.Properties['AutofillAddressEnabled']) { throw 'Autofill migration kept deprecated policies.' }
    $backupFile = @(Get-ChildItem -LiteralPath $autofillBackups -Filter 'BraveDebloater-*.json')[0].FullName
    $backup = Get-JsonFileContent -Path $backupFile
    $savedAutofill = @($backup.policies | Where-Object { $_.name -eq 'AutofillSettings' })[0]
    if ($savedAutofill.kind -ne 'Json' -or (ConvertTo-Json -InputObject $savedAutofill.value -Compress -Depth 20) -cne $priorRules) { throw 'Backup did not preserve the original structured Autofill policy.' }
    Restore-RegistryBackup -BackupPath $backupFile -Manifest $manifest -AllowedPolicyPath $autofillPath -DoApply *> $null
    $restored = Get-JsonFileContent -Path $autofillPath
    if ((ConvertTo-Json -InputObject $restored.AutofillSettings -Compress -Depth 20) -cne $priorRules -or $restored.AutofillCreditCardEnabled -ne $true -or $restored.AutofillAddressEnabled -ne $false -or $restored.Unrelated -cne 'keep') { throw 'Autofill undo did not restore both structured and deprecated policies.' }
}

foreach ($case in @(
    @{ Target = 'Registry'; Name = 'AutofillSettings'; Kind = 'String'; Value = $expectedAutofill; Valid = $true },
    @{ Target = 'Registry'; Name = 'BraveRewardsDisabled'; Kind = 'DWord'; Value = 4294967296; Valid = $false },
    @{ Target = 'JsonFile'; Name = 'BraveRewardsDisabled'; Kind = 'DWord'; Value = 4294967296; Valid = $true },
    @{ Target = 'JsonFile'; Name = 'braverewardsdisabled'; Kind = 'DWord'; Value = 1; Valid = $false },
    @{ Target = 'Registry'; Name = 'AutofillSettings'; Kind = 'Json'; Value = $autofill.value; Valid = $false },
    @{ Target = 'JsonFile'; Name = 'AutofillSettings'; Kind = 'String'; Value = $expectedAutofill; Valid = $false },
    @{ Target = 'JsonFile'; Name = 'BraveRewardsDisabled'; Kind = 'Json'; Value = $autofill.value; Valid = $false },
    @{ Target = 'JsonFile'; Name = 'AutofillSettings'; Kind = 'Json'; Value = 1; Valid = $false },
    @{ Target = 'Registry'; Name = 'AutofillCreditCardEnabled'; Kind = 'DWord'; Value = 0; Valid = $true },
    @{ Target = 'Registry'; Name = 'AutofillAddressEnabled'; Kind = 'DWord'; Value = 0; Valid = $true }
)) {
    $candidate = [pscustomobject]@{ policyKind = $case.Target; policies = @([pscustomobject]@{ name = $case.Name; existed = $true; kind = $case.Kind; value = $case.Value }) }
    $accepted = $true
    try { Assert-BackupPolicyList -Backup $candidate -PolicyDefinitions $definitions -DeprecatedPolicyNames @(Get-DeprecatedPolicyNames -Manifest $manifest) }
    catch { $accepted = $false }
    if ($accepted -ne $case.Valid) { throw "Incorrect structured backup validation for $($case.Target)/$($case.Name)/$($case.Kind)." }
}

if ((Resolve-PlatformName -Name Auto) -eq 'macOS') {
    & {
        $PSNativeCommandUseErrorActionPreference = $true
        $testDomain = 'org.bravedebloater.tests.' + [guid]::NewGuid().ToString('N')
        $defaultsTarget = [pscustomobject]@{ Platform = 'macOS'; Kind = 'MacOSDefaults'; Path = $testDomain }
        try {
            Set-PolicyValue -Target $defaultsTarget -Name Probe -Definition ([pscustomobject]@{type='String';value='007'})
            $stored = Get-PolicyValue -Target $defaultsTarget -Name Probe
            if ($stored.Kind -ne 'String' -or $stored.Value -cne '007') { throw 'The macOS defaults probe lost its stored type.' }
            $absent = Get-PolicyValue -Target $defaultsTarget -Name Absent
            if ($absent.Exists -or $absent.ReadError) { throw 'A missing macOS preference caused a read failure.' }
            Remove-PolicyValue -Target $defaultsTarget -Name Probe
        }
        finally {
            $PSNativeCommandUseErrorActionPreference = $false
            & /usr/bin/defaults delete $testDomain 2>$null
            $global:LASTEXITCODE = 0
        }
        $badPath = Join-Path $TempRoot 'unreadable-policy.plist'
        Set-TextFileContent -Path $badPath -Content 'invalid plist!'
        $badTarget = [pscustomobject]@{ Kind='MacOSPlist'; Path=$badPath }
        $failure = ''
        try { Get-PolicySnapshot -Target $badTarget -PolicyNames Probe | Out-Null }
        catch { $failure = $_.Exception.Message }
        if ($failure -notlike "Could not back up policy 'Probe'*") { throw 'A malformed plist was accepted as an empty backup.' }
    }
    $macTarget = [pscustomobject]@{ Platform = 'macOS'; Kind = 'MacOSPlist'; Path = (Join-Path $autofillRoot 'native.plist') }
    Set-PolicyValue -Target $macTarget -Name DnsOverHttpsMode -Definition ([pscustomobject]@{ type = 'String'; value = 'automatic' })
    foreach ($priorRules in @('[]', '[{"url_pattern":"https://example.com","blocked_types":["payments"]}]')) {
        $prior = ConvertFrom-JsonText -Json ('{"rules":' + $priorRules + '}')
        Set-PolicyValue -Target $macTarget -Name AutofillSettings -Definition ([pscustomobject]@{ type = 'Json'; value = $prior.rules })
        $macBackup = New-Backup -Directory (Join-Path $autofillRoot 'mac-backups') -ScopeName LocalMachine -Target $macTarget -PolicyNames AutofillSettings -Manifest $manifest
        Set-PolicyValue -Target $macTarget -Name AutofillSettings -Definition $autofill
        $value = Get-PolicyValue -Target $macTarget -Name AutofillSettings
        if ($value.ReadError -or $value.Kind -ne 'Json' -or $value.Value -isnot [System.Collections.IList] -or $value.Value.Count -ne 1 -or $value.Value[0].url_pattern -cne '*' -or ($value.Value[0].blocked_types -join ',') -cne 'contact_info,payments') { throw 'Native macOS Autofill policy did not round-trip as a structured array.' }
        Restore-RegistryBackup -BackupPath $macBackup -Manifest $manifest -AllowedPolicyPath $macTarget.Path -DoApply *> $null
        $restored = Get-PolicyValue -Target $macTarget -Name AutofillSettings
        if ($restored.ReadError -or $restored.Value -isnot [System.Collections.IList] -or $restored.Value.Count -ne $prior.rules.Count) { throw 'Native macOS Autofill restore changed the array shape.' }
        if ($restored.Value.Count -gt 0 -and ($restored.Value[0].url_pattern -cne 'https://example.com' -or ($restored.Value[0].blocked_types -join ',') -cne 'payments')) { throw 'Native macOS Autofill restore changed the saved rule.' }
        if ((Get-PolicyValue -Target $macTarget -Name DnsOverHttpsMode).Value -cne 'automatic') { throw 'Native macOS Autofill write changed an unrelated policy.' }
    }

    function Get-UnstoredMacOSWriteMessage {
        function Get-PolicyValue { param($Target, [string]$Name) return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $false } }
        try { Set-PolicyValue -Target $macTarget -Name BraveRewardsDisabled -Definition ([pscustomobject]@{ type = 'DWord'; value = 1 }) }
        catch { return $_.Exception.Message }
        return ''
    }
    if ((Get-UnstoredMacOSWriteMessage) -notlike "macOS reported success for 'BraveRewardsDisabled', but reading*") { throw 'A macOS write that was not stored was reported as set.' }
    Remove-PolicyValue -Target $macTarget -Name DnsOverHttpsMode
    if ((Get-PolicyValue -Target $macTarget -Name DnsOverHttpsMode).Exists) { throw 'Removing a macOS plist policy left it in place.' }
    Remove-PolicyValue -Target $macTarget -Name DnsOverHttpsMode
}

$plistHeader = '<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0">'
$userSettings = $plistHeader + '<dict><key>UnrelatedData</key><data>AA==</data><key>Probe</key><false/><key>Rules</key><array/></dict></plist>'
if ($null -ne (ConvertFrom-PlistXml -Text $userSettings -Key Missing) -or $false -cne (ConvertFrom-PlistXml -Text $userSettings -Key Probe)) {
    throw 'The macOS policy reader confused an absent key with a stored false value.'
}
$emptyRules = ConvertFrom-PlistXml -Text $userSettings -Key Rules
if ($emptyRules -isnot [System.Collections.IList] -or $emptyRules.Count -ne 0) { throw 'The macOS policy reader lost an empty array.' }
foreach ($case in @(
        @{ Xml = '<string>automatic</string>'; Expected = 'automatic'; Type = 'String' },
        @{ Xml = '<string>  </string>'; Expected = '  '; Type = 'String' },
        @{ Xml = '<integer>2</integer>'; Expected = 2; Type = 'DWord' },
        @{ Xml = '<false/>'; Expected = 0; Type = 'DWord' },
        @{ Xml = (ConvertTo-PlistScalar -Value $autofill.value); Expected = $autofill.value; Type = 'Json' }
    )) {
    $parsedPlist = ConvertFrom-PlistXml -Text ($plistHeader + $case.Xml + '</plist>')
    if (-not (Test-PolicyValueMatches -ActualValue $parsedPlist -ExpectedValue $case.Expected -Type $case.Type)) { throw "plutil xml1 output $($case.Xml) did not parse to the written value." }
}
$parsedPlistArray = ConvertFrom-PlistXml -Text ($plistHeader + '<array><string>x</string></array></plist>')
if ($parsedPlistArray -isnot [System.Collections.IList] -or $parsedPlistArray.Count -ne 1) { throw 'A one-item plist array did not stay an array.' }

$managedPlistTarget = [pscustomobject]@{ Platform = 'macOS'; Kind = 'MacOSPlist'; Path = '/Library/Managed Preferences/com.brave.Browser.plist' }
foreach ($managedWrite in @(
        { Set-PolicyValue -Target $managedPlistTarget -Name BraveRewardsDisabled -Definition ([pscustomobject]@{ type = 'DWord'; value = 1 }) },
        { Remove-PolicyValue -Target $managedPlistTarget -Name BraveRewardsDisabled }
    )) {
    $managedMessage = ''
    try { & $managedWrite }
    catch { $managedMessage = $_.Exception.Message }
    if ($managedMessage -notlike 'macOS only keeps machine-wide Brave policies from a configuration profile*') { throw "A write to the macOS managed plist was not refused: $managedMessage" }
}

# A restored integer outside the 32-bit range keeps its value instead of failing the restore.
$wideInteger = ConvertTo-ManagedPolicyValue -Definition ([pscustomobject]@{ type = 'DWord'; value = 5000000000; preserveValueType = $true })
if ($wideInteger -isnot [long] -or $wideInteger -ne 5000000000) { throw 'A 64-bit recorded policy value was not preserved.' }
if ((ConvertTo-ManagedPolicyValue -Definition ([pscustomobject]@{ type = 'DWord'; value = [long]2; preserveValueType = $true })) -isnot [int]) { throw 'A small recorded policy value did not stay a 32-bit integer.' }

# Brave reads string policy values case-sensitively, so a differently cased value is not "already set".
foreach ($incorrect in @($null, '0', 0.1)) {
    if (Test-PolicyValueMatches $incorrect 0 DWord) { throw 'A non-integer policy matched DWord zero.' }
}
if (Test-PolicyValueMatches 1 '1' String) { throw 'An integer matched a string policy.' }
if (Test-JsonValuesEqual "e$([char]0x301)" "$([char]0xe9)") { throw 'Undo ignored a change in Unicode normalization.' }
if (Test-PolicyValueMatches -ActualValue 'OFF' -ExpectedValue 'off' -Type String) { throw 'String policy comparison ignored case.' }
if (-not (Test-PolicyValueMatches -ActualValue 'off' -ExpectedValue 'off' -Type String)) { throw 'String policy comparison rejected an equal value.' }

if ([System.IO.Path]::DirectorySeparatorChar -eq '/') {
    # Rewriting a file must keep its permissions instead of resetting them to the umask default.
    $modeDirectory = Join-Path $TempRoot 'unix-modes'
    New-DirectoryLiteral -Path $modeDirectory
    $privateFile = Join-Path $modeDirectory 'Preferences'
    Set-TextFileContent -Path $privateFile -Content '{}'
    & /bin/chmod 600 $privateFile
    if ($LASTEXITCODE -ne 0) { throw 'Could not set up a private test file.' }
    $originalStat = (Get-Item -LiteralPath $privateFile).UnixStat
    Set-TextFileContent -Path $privateFile -Content '{"changed":true}'
    $newStat = (Get-Item -LiteralPath $privateFile).UnixStat
    if (($newStat.Mode -band 4095) -ne 384 -or $newStat.UserId -ne $originalStat.UserId -or $newStat.GroupId -ne $originalStat.GroupId) { throw 'Rewriting a 0600 file changed its ownership or permissions.' }
    if ((Get-Utf8FileContent -Path $privateFile) -cne '{"changed":true}') { throw 'Rewriting a 0600 file did not replace its content.' }
    & /bin/chmod 444 $privateFile
    if ($LASTEXITCODE -ne 0) { throw 'Could not set up a read-only test file.' }
    Set-TextFileContent -Path $privateFile -Content '{"readonly":true}' -ProfileRoot $TempRoot
    if (((Get-Item -LiteralPath $privateFile).UnixStat.Mode -band 4095) -ne 292 -or (Get-Utf8FileContent $privateFile) -cne '{"readonly":true}') {
        throw 'Atomic replacement of a read-only file must preserve its 0444 mode.'
    }
    if (@(Get-ChildItem -LiteralPath $modeDirectory -Force -Filter '.bravedebloater-*').Count) { throw 'The atomic writer left a staging directory.' }

    $searchDirectory = Join-Path $modeDirectory 'search-only'
    $exportDirectory = Join-Path $searchDirectory 'exports'
    New-DirectoryLiteral -Path $exportDirectory
    & /bin/chmod 111 $searchDirectory
    if ($LASTEXITCODE -ne 0) { throw 'Could not set up a search-only directory.' }
    try {
        $export = Join-Path $exportDirectory 'mac.mobileconfig'
        & $scriptPath -Platform macOS -OnlyFeature Wallet -ExportPolicyPath $export *> $null
        if ((Get-Utf8FileContent $export) -notmatch 'BraveWalletDisabled') { throw 'Export through a search-only directory failed.' }
    }
    finally { & /bin/chmod 700 $searchDirectory }

    # The system policy file and the brave/policies/managed folders must be readable by the Brave user.
    $outerDirectory = Join-Path $modeDirectory 'etc'
    $managedDirectory = Join-Path (Join-Path (Join-Path $outerDirectory 'brave') 'policies') 'managed'
    New-DirectoryLiteral -Path $managedDirectory
    $managedFile = Join-Path $managedDirectory 'BraveDebloater.json'
    Set-TextFileContent -Path $managedFile -Content '{}'
    $restrictedDirectories = @($managedDirectory, (Split-Path -Parent $managedDirectory), (Split-Path -Parent (Split-Path -Parent $managedDirectory)), $outerDirectory)
    & /bin/chmod 600 $managedFile
    if ($LASTEXITCODE -ne 0) { throw 'Could not restrict the test policy file.' }
    & /bin/chmod 700 @restrictedDirectories
    if ($LASTEXITCODE -ne 0) { throw 'Could not restrict the test policy directories.' }
    Grant-ManagedPolicyReadAccess -Path $managedFile
    if (((Get-Item -LiteralPath $managedFile).UnixStat.Mode -band 4095) -ne 420) { throw 'The managed policy file was not made readable.' }
    foreach ($directory in $restrictedDirectories[0..2]) {
        if (((Get-Item -LiteralPath $directory).UnixStat.Mode -band 4095) -ne 493) { throw "The managed policy folder was not made readable: $directory" }
    }
    if (((Get-Item -LiteralPath $outerDirectory).UnixStat.Mode -band 4095) -ne 448) { throw 'Read access was granted above the Brave policy folders.' }
}

Write-Host 'Write safety checks passed.'
