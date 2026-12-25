#requires -Version 5.1

function Assert-BackupRegistryPath {
    param(
        [Parameter(Mandatory = $true)][string]$RegistryPath,
        [string]$AllowedPolicyPath,
        [string]$AllowedUserPolicyPath,
        [switch]$DoApply
    )

    $allowedPaths = @(
        'Registry::HKEY_CURRENT_USER\Software\Policies\BraveSoftware\Brave',
        'Registry::HKEY_LOCAL_MACHINE\Software\Policies\BraveSoftware\Brave'
    ) + @(Get-MacOSPolicyDomain)

    $isTargetUserPolicyPath = $false
    $targetUserSid = ''
    if ($RegistryPath -like 'Registry::HKEY_USERS\*') {
        $targetUserPathMatch = [regex]::Match($RegistryPath, '^Registry::HKEY_USERS\\(S-[^\\]+)\\Software\\Policies\\BraveSoftware\\Brave$', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
        if (-not $targetUserPathMatch.Success) {
            throw "Backup contains untrusted registry path '$RegistryPath'. Restore stopped before writing anything."
        }
        $targetUserSid = $targetUserPathMatch.Groups[1].Value
        Assert-UserSid -UserSid $targetUserSid
        $isTargetUserPolicyPath = $true
    }
    if (($isTargetUserPolicyPath -or $AllowedUserPolicyPath) -and $RegistryPath -ne $AllowedUserPolicyPath) {
        throw "Backup contains untrusted registry path '$RegistryPath'. Select a backup matching -UserSid. Restore stopped before writing anything."
    }

    $isDefaultFilePath = (Test-AllowedPolicyPathMatches -RegistryPath $RegistryPath -AllowedPolicyPath '/etc/brave/policies/managed/BraveDebloater.json') -or (Test-DefaultMacOSPolicyPath -Path $RegistryPath)
    if (-not $isTargetUserPolicyPath -and $allowedPaths -notcontains $RegistryPath -and -not $isDefaultFilePath -and -not (Test-AllowedPolicyPathMatches -RegistryPath $RegistryPath -AllowedPolicyPath $AllowedPolicyPath)) {
        throw "Backup contains untrusted registry path '$RegistryPath'. Restore stopped before writing anything."
    }

    if ($DoApply -and $RegistryPath -ieq 'Registry::HKEY_LOCAL_MACHINE\Software\Policies\BraveSoftware\Brave' -and -not (Test-IsAdministrator)) {
        throw 'Restoring a LocalMachine backup needs an elevated PowerShell session. Reopen PowerShell as administrator/root, then rerun the restore command.'
    }

    if ($DoApply -and (Test-AllowedPolicyPathMatches -RegistryPath $RegistryPath -AllowedPolicyPath '/etc/brave/policies/managed/BraveDebloater.json') -and -not (Test-IsAdministrator)) {
        throw "Restoring the Linux managed policy file '$RegistryPath' needs root. Rerun the restore command with sudo."
    }

    if ($DoApply -and $isTargetUserPolicyPath) {
        if (-not (Test-IsAdministrator)) {
            throw 'Restoring a target-user backup needs an elevated PowerShell session. Reopen PowerShell as administrator, then rerun the restore command.'
        }
        if (-not (Test-Path -LiteralPath "Registry::HKEY_USERS\$targetUserSid")) {
            throw "The registry hive for user SID '$targetUserSid' is not loaded. Sign in that user, then rerun the elevated restore command."
        }
    }
}

function Test-AllowedPolicyPathMatches {
    param(
        [Parameter(Mandatory = $true)][string]$RegistryPath,
        [string]$AllowedPolicyPath
    )

    if ([string]::IsNullOrWhiteSpace($AllowedPolicyPath)) {
        return $false
    }
    # Older backups may record the -PolicyPath exactly as typed (for example a relative path).
    # Compare the resolved filesystem paths too, but never for registry keys or defaults domains.
    if (-not (Test-ManagedPolicyPath -Path $RegistryPath) -or -not (Test-ManagedPolicyPath -Path $AllowedPolicyPath)) {
        return $false
    }

    try {
        return [string]::Equals((Get-FullFileSystemPath -Path $RegistryPath), (Get-FullFileSystemPath -Path $AllowedPolicyPath), (Get-FileSystemPathComparison))
    }
    catch {
        return $false
    }
}

function Test-DefaultMacOSPolicyPath {
    param([string]$Path)

    foreach ($domain in Get-MacOSPolicyDomain) {
        if (Test-AllowedPolicyPathMatches -RegistryPath $Path -AllowedPolicyPath "/Library/Managed Preferences/$domain.plist") { return $true }
    }
    return $false
}

function Assert-BackupPolicyKind {
    param(
        [Parameter(Mandatory = $true)]$Backup,
        [Parameter(Mandatory = $true)][string]$RegistryPath,
        [string]$AllowedPolicyPath
    )

    $kind = 'Registry'
    if ($null -ne $Backup.PSObject.Properties['policyKind']) {
        $kind = [string]$Backup.policyKind
    }

    # The kind decides which writer runs, so it must agree with the recorded path. Otherwise a
    # tampered backup could turn a registry key name into a file written under the working directory,
    # or write JSON into the macOS managed plist. File kinds only accept their own platform's default
    # path or the -PolicyPath the user passed for this restore.
    $overrideMatches = Test-AllowedPolicyPathMatches -RegistryPath $RegistryPath -AllowedPolicyPath $AllowedPolicyPath
    $consistent = switch ($kind) {
        'Registry' { $RegistryPath -like 'Registry::HKEY_*' }
        'JsonFile' { (Test-ManagedPolicyPath -Path $RegistryPath) -and ((Test-AllowedPolicyPathMatches -RegistryPath $RegistryPath -AllowedPolicyPath '/etc/brave/policies/managed/BraveDebloater.json') -or $overrideMatches) }
        'MacOSPlist' { (Test-ManagedPolicyPath -Path $RegistryPath) -and ((Test-DefaultMacOSPolicyPath -Path $RegistryPath) -or $overrideMatches) }
        'MacOSDefaults' { $RegistryPath -cin (Get-MacOSPolicyDomain) }
        default { throw "Backup has unsupported policy kind '$kind'. Restore stopped before writing anything." }
    }

    if (-not $consistent) {
        throw "Backup policy kind '$kind' does not match its policy path '$RegistryPath'. Restore stopped before writing anything."
    }
}

function Assert-BackupPolicyList {
    param(
        [Parameter(Mandatory = $true)]$Backup,
        [Parameter(Mandatory = $true)][hashtable]$PolicyDefinitions,
        [string[]]$DeprecatedPolicyNames = @()
    )

    if ($null -eq $Backup.PSObject.Properties['policies']) {
        throw "Backup is missing required property 'policies'."
    }
    if ($Backup.policies -isnot [System.Collections.IList]) {
        throw "Backup property 'policies' must be an array."
    }

    $policyKind = if ($Backup.PSObject.Properties['policyKind']) { [string]$Backup.policyKind } else { 'Registry' }
    foreach ($policy in @($Backup.policies)) {
        $name = [string](Get-RequiredPropertyValue -Object $policy -Name 'name' -Context 'Backup policy')
        $existed = Get-RequiredPropertyValue -Object $policy -Name 'existed' -Context "Backup policy '$name'"

        if (-not ($existed -is [bool])) {
            throw "Backup policy '$name' has a non-boolean 'existed' value."
        }
        $isDeprecated = $DeprecatedPolicyNames -contains $name
        if (-not $PolicyDefinitions.ContainsKey($name) -and -not $isDeprecated) {
            throw "Backup policy '$name' is not managed by this manifest."
        }
        if ($policyKind -ne 'Registry' -and $PolicyDefinitions.Keys -cnotcontains $name -and $DeprecatedPolicyNames -cnotcontains $name) {
            throw "Backup policy '$name' has incorrect capitalization."
        }

        if ($existed) {
            $kind = [string](Get-RequiredPropertyValue -Object $policy -Name 'kind' -Context "Backup policy '$name'")
            $expectedKind = if ($isDeprecated) { $kind } else { [string]$PolicyDefinitions[$name].type }
            if ($expectedKind -eq 'Json' -and $policyKind -eq 'Registry') { $expectedKind = 'String' }
            $structuredAllowed = -not $isDeprecated -and $expectedKind -eq 'Json' -and $policyKind -in @('JsonFile', 'MacOSDefaults', 'MacOSPlist')
            if (@('DWord', 'String') -notcontains $kind -and -not ($kind -eq 'Json' -and $structuredAllowed)) {
                throw "Backup policy '$name' has unsupported registry kind '$kind'."
            }
            if (-not $isDeprecated -and $kind -ne $expectedKind) {
                throw "Backup policy '$name' registry kind '$kind' does not match the manifest type '$($PolicyDefinitions[$name].type)'."
            }

            $value = Get-RequiredPropertyValue -Object $policy -Name 'value' -Context "Backup policy '$name'"
            if ($kind -eq 'DWord' -and $value -isnot [int] -and $value -isnot [long] -and $value -isnot [bool]) {
                throw "Backup policy '$name' is DWord but has non-integer value '$value'."
            }
            if ($policyKind -eq 'Registry' -and $kind -eq 'DWord' -and ([long]$value -lt [int]::MinValue -or [long]$value -gt [int]::MaxValue)) {
                throw "Backup policy '$name' is outside the registry DWord range."
            }
            if ($kind -eq 'String' -and $value -isnot [string]) {
                throw "Backup policy '$name' is String but has non-string value '$value'."
            }
            if ($kind -eq 'Json') {
                if ($value -isnot [System.Collections.IList] -and $value -isnot [System.Management.Automation.PSCustomObject]) {
                    throw "Backup policy '$name' is Json but does not contain an array or object."
                }
                Assert-JsonSerializationDepth -Value $value -Depth 100
                if ($policyKind -in @('MacOSDefaults', 'MacOSPlist')) { ConvertTo-PlistScalar -Value $value | Out-Null }
            }
        }
    }
}

function Resolve-ProfileBackupCopy {
    param($ProfileFile, [string]$BackupPath)

    $recorded = [string](Get-RequiredPropertyValue -Object $ProfileFile -Name 'backupPath' -Context 'Backup profile file')
    $directory = Get-ProfileBackupDirectory -BackupPath $BackupPath
    $comparison = Get-FileSystemPathComparison
    $leaf = [System.IO.Path]::GetFileName($recorded)
    if ($leaf -notlike '*.bak' -or $leaf.IndexOfAny([System.IO.Path]::GetInvalidFileNameChars()) -ge 0) { throw "Invalid profile backup filename: '$recorded'." }
    if ([System.IO.Path]::IsPathRooted($recorded)) {
        # Older runs recorded absolute paths, either in the shared profile-files folder or this run's own folder.
        $parent = Split-Path -Parent $recorded
        $shared = Split-Path -Parent $directory
        if ([string]::Equals((Split-Path -Leaf $parent), 'profile-files', $comparison)) { $directory = $shared }
        elseif (-not ([string]::Equals((Split-Path -Leaf $parent), (Split-Path -Leaf $directory), $comparison) -and
                      [string]::Equals((Split-Path -Leaf (Split-Path -Parent $parent)), 'profile-files', $comparison))) {
            throw "Backup profile source is outside the expected backup folder: $recorded"
        }
    }
    elseif ($leaf -cne $recorded -or -not $ProfileFile.PSObject.Properties['changedPreferences']) {
        throw "Invalid relative profile backup reference: '$recorded'."
    }

    $source = Join-Path $directory $leaf
    $backupRoot = Split-Path -Parent (Get-FullFileSystemPath $BackupPath)
    if (-not (Test-PathIsUnderDirectory $source $backupRoot -RejectLinks)) { throw "Backup profile source is outside the expected backup folder or follows a link: $source" }
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Profile backup file is missing: $source. Restore stopped before writing anything." }
    return $source
}

function Assert-BackupProfileFile {
    param(
        [Parameter(Mandatory = $true)]$ProfileFile,
        [string]$ProfileRoot
    )

    if ([string]::IsNullOrWhiteSpace($ProfileRoot)) {
        throw 'This backup includes profile Preferences files, but no Brave profile root is known for this platform. Pass -ProfileRoot with the Brave "User Data" folder those files came from, then rerun the restore command.'
    }

    $target = [string](Get-RequiredPropertyValue -Object $ProfileFile -Name 'originalPath' -Context 'Backup profile file')

    # Profile restores should only write Brave Preferences files under the selected profile root.
    if (-not (Test-PathIsUnderDirectory -Path $target -Directory $ProfileRoot -RejectLinks)) {
        throw "Backup profile target is outside the selected profile root: $target. The selected root is '$ProfileRoot'. Pass -ProfileRoot with the Brave folder this backup was made from, then rerun the restore command. Nothing was restored."
    }
    if (-not [string]::Equals((Split-Path -Leaf $target), 'Preferences', (Get-FileSystemPathComparison))) {
        throw "Backup profile target is not a Brave Preferences file: $target"
    }
}

function Set-BackupProfilePathsFromAlias {
    param($Backup, [string]$ProfileRoot)

    if (-not $Backup.PSObject.Properties['profileRoot'] -or -not $Backup.PSObject.Properties['profileFiles'] -or
        -not $Backup.profileFiles -or -not [IO.Path]::IsPathRooted([string]$Backup.profileRoot)) { return }

    $recorded = Get-FullFileSystemPath $Backup.profileRoot
    $selected = Get-FullFileSystemPath $ProfileRoot
    $separator = [IO.Path]::DirectorySeparatorChar
    $comparison = Get-FileSystemPathComparison
    if ([string]::Equals($recorded.TrimEnd($separator), $selected.TrimEnd($separator), $comparison)) { return }
    if (-not [IO.Directory]::Exists($recorded) -or -not [IO.Directory]::Exists($selected)) { return }
    $resolved = Resolve-FileSystemLinkPath $recorded
    if (-not [string]::Equals($resolved.TrimEnd($separator), $selected.TrimEnd($separator), $comparison)) { return }

    # Pin only the suffix below the recorded root. The usual backup checks then reject links beneath the real root.
    $prefix = $recorded.TrimEnd($separator) + $separator
    foreach ($file in $Backup.profileFiles) {
        $target = [string](Get-RequiredPropertyValue $file 'originalPath' 'Backup profile file')
        $absolute = Get-FullFileSystemPath $target
        if (-not [IO.Path]::IsPathRooted($target) -or ($target.Split([char[]]@($separator, [IO.Path]::AltDirectorySeparatorChar)) -contains '..') -or
            -not $absolute.StartsWith($prefix, $comparison)) {
            throw "Backup profile target is outside the recorded profile root: $target"
        }
        $file.originalPath = [IO.Path]::Combine($selected, $absolute.Substring($prefix.Length))
    }
}

function Assert-BackupObject {
    param(
        [Parameter(Mandatory = $true)]$Backup,
        [Parameter(Mandatory = $true)]$Manifest,
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [string]$ProfileRoot,
        [string]$AllowedPolicyPath,
        [string]$AllowedUserPolicyPath,
        [switch]$DoApply
    )

    Assert-BackupSchemaVersion -Backup $Backup

    $registryPath = [string](Get-RequiredPropertyValue -Object $Backup -Name 'registryPath' -Context 'Backup')
    Assert-BackupRegistryPath -RegistryPath $registryPath -AllowedPolicyPath $AllowedPolicyPath -AllowedUserPolicyPath $AllowedUserPolicyPath -DoApply:$DoApply
    if ($AllowedPolicyPath -and -not (Test-AllowedPolicyPathMatches $registryPath $AllowedPolicyPath)) {
        throw "Backup contains untrusted registry path '$registryPath'. It does not match the selected policy path '$AllowedPolicyPath'."
    }
    Assert-BackupPolicyKind -Backup $Backup -RegistryPath $registryPath -AllowedPolicyPath $AllowedPolicyPath

    $policyDefinitions = Get-ManifestMap -Object $Manifest.policies
    Assert-BackupPolicyList -Backup $Backup -PolicyDefinitions $policyDefinitions -DeprecatedPolicyNames @(Get-DeprecatedPolicyNames -Manifest $Manifest)

    $profileFiles = @()
    if ($null -ne $Backup.PSObject.Properties['profileFiles']) {
        $profileFiles = @($Backup.profileFiles)
    }

    foreach ($profileFile in $profileFiles) {
        Assert-BackupProfileFile -ProfileFile $profileFile -ProfileRoot $ProfileRoot
        [void](Resolve-ProfileBackupCopy $profileFile $BackupPath)
    }
}

function Assert-BackupSchemaVersion {
    param([Parameter(Mandatory = $true)]$Backup)

    $schemaVersion = Get-RequiredPropertyValue -Object $Backup -Name 'schemaVersion' -Context 'Backup'
    if (($schemaVersion -isnot [int] -and $schemaVersion -isnot [long]) -or $schemaVersion -ne 1) {
        throw "Unsupported backup schema version '$schemaVersion'."
    }
}

function Get-BackupSummary {
    param([string]$Directory)

    $fullDirectory = Get-FullFileSystemPath -Path $Directory
    $files = @()
    if (Test-Path -LiteralPath $fullDirectory) {
        $files = @(Get-ChildItem -LiteralPath $fullDirectory -Filter 'BraveDebloater-*.json' | Where-Object { -not $_.PSIsContainer } | Sort-Object LastWriteTime -Descending)
    }

    $latest = ''
    if ($files.Count -gt 0) {
        $latest = $files[0].FullName
    }

    return [pscustomobject]@{
        Directory = $fullDirectory
        Count = $files.Count
        Latest = $latest
    }
}

function Get-BackupFiles {
    param([string]$Directory)

    $fullDirectory = Get-FullFileSystemPath -Path $Directory
    if (-not (Test-Path -LiteralPath $fullDirectory)) {
        return @()
    }

    return @(Get-ChildItem -LiteralPath $fullDirectory -Filter 'BraveDebloater-*.json' | Where-Object { -not $_.PSIsContainer } | Sort-Object LastWriteTime -Descending)
}

function Resolve-BackupPath {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$Directory
    )

    if ($Path -ne 'Latest') {
        return $Path
    }

    $summary = Get-BackupSummary -Directory $Directory
    $latest = $summary.Latest
    if ([string]::IsNullOrWhiteSpace($latest)) {
        throw "No backups found in $(Get-FullFileSystemPath -Path $Directory). Pass a backup file to -UndoFromBackup, or point -BackupDirectory at the folder that holds your backups."
    }
    Write-Step "Latest backup: $latest"
    if ($summary.Count -gt 1) {
        Write-Step 'Latest undoes only the most recent run that saved a backup. To return to the earliest saved values, use -UndoFromBackup Original.'
    }
    return $latest
}

function Test-SamePolicyTarget {
    param([string]$Left, [string]$Right)

    if (-not (Test-ManagedPolicyPath -Path $Left) -or -not (Test-ManagedPolicyPath -Path $Right)) { return $Left -eq $Right }
    if (Test-AllowedPolicyPathMatches -RegistryPath $Left -AllowedPolicyPath $Right) { return $true }
    # Older backups can record a link to the policy file, and -PolicyPath can name one. This only groups
    # backups. Read-RestorableBackup still decides whether a linked path may be restored.
    return (Test-AllowedPolicyPathMatches -RegistryPath (Resolve-FileSystemLinkPath -Path $Left) -AllowedPolicyPath (Resolve-FileSystemLinkPath -Path $Right))
}

function Resolve-OriginalBackupPaths {
    param(
        [string]$Directory,
        [string]$SelectedPolicyPath
    )

    # Every backup for one policy target, newest first. A backup that cannot be read might hold the
    # original values, so stop instead of restoring later ones and calling them original.
    $files = @(Get-BackupFiles -Directory $Directory)
    if ($files.Count -eq 0) {
        throw "No backups found in $(Get-FullFileSystemPath -Path $Directory). Pass a backup file to -UndoFromBackup, or point -BackupDirectory at the folder that holds your backups."
    }
    $entries = @(foreach ($file in $files) {
        try {
            $backup = Get-JsonFileContent -Path $file.FullName
            $target = [string](Get-RequiredPropertyValue -Object $backup -Name 'registryPath' -Context 'Backup')
            # Copying a backup folder changes file times, so prefer the time recorded in the backup.
            $created = [DateTimeOffset]$file.LastWriteTime
            if ($null -ne $backup.PSObject.Properties['createdAt']) { $created = [DateTimeOffset]$backup.createdAt }
        }
        catch {
            throw "Cannot find the original values because backup '$($file.FullName)' could not be read: $($_.Exception.Message) Move that file out of the folder, or pass one backup file to -UndoFromBackup. Nothing was restored."
        }
        [pscustomobject]@{ Path = $file.FullName; Target = $target; Created = $created }
    })
    $entries = @($entries | Sort-Object Created -Descending)

    $target = $entries[0].Target
    if ($SelectedPolicyPath -and @($entries | Where-Object { Test-SamePolicyTarget $_.Target $SelectedPolicyPath }).Count -gt 0) {
        $target = $SelectedPolicyPath
    }
    $selected = @($entries | Where-Object { Test-SamePolicyTarget $_.Target $target })
    Write-Step "Original values: using $($selected.Count) backup(s) of $($target -replace '^Registry::', ''). The oldest is $($selected[-1].Path)."
    if ($selected.Count -lt $entries.Count) {
        Write-Step "Left out $($entries.Count - $selected.Count) backup(s) of other policy targets. Run -ListBackups to see them, then pass a file to -UndoFromBackup to restore it."
    }
    return $selected.Path
}

function Merge-BackupHistory {
    param([Parameter(Mandatory = $true)][object[]]$Backups)

    # Backups arrive newest first. Each policy and profile preference takes the value from the oldest
    # backup that recorded it, because later backups can already contain values this tool wrote.
    $policies = [ordered]@{}
    # Linux can hold profile folders that differ only in case, so these keys must not ignore it.
    $profileFiles = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    $patches = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $wholeFiles = New-Object System.Collections.Generic.List[string]
    $ignoreCase = (Get-FileSystemPathComparison) -eq [StringComparison]::OrdinalIgnoreCase
    for ($index = $Backups.Count - 1; $index -ge 0; $index--) {
        $backup = $Backups[$index]
        foreach ($policy in @($backup.policies)) {
            if (-not $policies.Contains([string]$policy.name)) { $policies[[string]$policy.name] = $policy }
        }
        if ($null -eq $backup.PSObject.Properties['profileFiles']) { continue }
        foreach ($file in @($backup.profileFiles)) {
            $path = [string]$file.originalPath
            if ($null -eq $file.PSObject.Properties['changedPreferences']) {
                Add-StringIfMissing -List $wholeFiles -Value $path
                continue
            }
            if ($file.changedPreferences -isnot [System.Collections.IList]) { throw 'Invalid changedPreferences in the profile backup.' }
            $fileKey = Get-FullFileSystemPath -Path $path
            if ($ignoreCase) { $fileKey = $fileKey.ToUpperInvariant() }
            foreach ($patch in $file.changedPreferences) {
                $preference = [string](Get-RequiredPropertyValue -Object $patch -Name path -Context 'Profile backup patch')
                $value = Get-RequiredPropertyValue -Object $patch -Name value -Context 'Profile backup patch'
                $key = "$fileKey|$preference"
                if ($patches.ContainsKey($key)) {
                    # Undo compares the live value with what the most recent run wrote.
                    $patches[$key].value = $value
                    continue
                }
                $patches[$key] = [pscustomobject]@{ path = $preference; value = $value }
                $sourceKey = "$index|$fileKey"
                if (-not $profileFiles.Contains($sourceKey)) {
                    $profileFiles[$sourceKey] = [pscustomobject]@{ originalPath = $path; sourcePath = $file.sourcePath; changedPreferences = (New-Object System.Collections.Generic.List[object]) }
                }
                [void]$profileFiles[$sourceKey].changedPreferences.Add($patches[$key])
            }
        }
    }
    foreach ($path in $wholeFiles) {
        Write-Warning "Left out the whole-file copy of '$path' saved by v0.9.4 or earlier. To restore that profile, pass its backup file to -UndoFromBackup."
    }

    $merged = $Backups[0].PSObject.Copy()
    $merged.policies = @($policies.Values)
    $merged | Add-Member -NotePropertyName profileFiles -NotePropertyValue @($profileFiles.Values) -Force
    return $merged
}

function ConvertTo-CommandLineArgument {
    param([Parameter(Mandatory = $true)][string]$Text)

    if ($Text -match '^[A-Za-z0-9_.:\\/~-]+$') {
        return $Text
    }
    if ($env:BRAVEDEBLOATER_LAUNCHER -ne '1') {
        # The script itself runs from PowerShell, where single quotes keep every character literal.
        return "'" + $Text.Replace("'", "''") + "'"
    }
    # BraveDebloat.exe may run from cmd.exe or PowerShell. Double quotes work in both, except that cmd.exe
    # expands %NAME% (and !NAME! with delayed expansion) and PowerShell expands $ and backticks inside
    # them; no quoting is safe in both then.
    if ($Text.IndexOfAny([char[]]'%!$`"') -ge 0) {
        return $null
    }
    # A trailing backslash would escape the closing quote ("C:\User Data\" reaches the launcher as
    # 'C:\User Data" ...'), so drop it; the folder is the same without it.
    $trimmed = $Text.TrimEnd('\')
    if ($trimmed.Length -gt 0 -and -not $trimmed.EndsWith(':')) {
        $Text = $trimmed
    }
    return '"' + $Text + '"'
}

function Get-UndoHint {
    param(
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [Parameter(Mandatory = $true)]$Target,
        [string]$UserSid,
        [switch]$PolicyPathUsed,
        [string]$ProfileRoot
    )

    $values = [ordered]@{ UndoFromBackup = $BackupPath }
    if (-not [string]::IsNullOrWhiteSpace($UserSid)) {
        $values['UserSid'] = $UserSid
    }
    if ($PolicyPathUsed -and $Target.Kind -in @('JsonFile', 'MacOSPlist')) {
        $values['PolicyPath'] = $Target.Path
    }

    # The restore only accepts profile files under -ProfileRoot, so pin the root this run used instead of
    # relying on the default being resolved the same way later (another user, channel, or LOCALAPPDATA).
    $backup = Get-JsonFileContent -Path $BackupPath
    if (-not [string]::IsNullOrWhiteSpace($ProfileRoot) -and @($backup.profileFiles).Count -gt 0) {
        $values['ProfileRoot'] = Get-FullFileSystemPath -Path $ProfileRoot
    }

    $arguments = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $values.GetEnumerator()) {
        $quoted = ConvertTo-CommandLineArgument -Text $entry.Value
        if ($null -eq $quoted) {
            $plainValues = @($values.GetEnumerator() | ForEach-Object { "-$($_.Key) = $($_.Value)" }) -join '; '
            return "To undo this run, rerun BraveDebloater with -Apply and these values. Quote each path for your shell yourself, because a path contains %, !, `$, or a backtick: $plainValues"
        }
        [void]$arguments.Add("-$($entry.Key) $quoted")
    }
    [void]$arguments.Add('-Apply')
    return "To undo this run, rerun BraveDebloater with: $($arguments.ToArray() -join ' ')"
}

function Get-BackupDescription {
    param(
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [Parameter(Mandatory = $true)]$Manifest
    )

    try {
        $backup = Get-JsonFileContent -Path $BackupPath
    }
    catch {
        return 'unreadable'
    }
    if ($backup -isnot [System.Management.Automation.PSCustomObject]) {
        return 'not restorable: not a BraveDebloater backup'
    }

    # Path allowlists depend on the -PolicyPath, -UserSid, and -ProfileRoot given to a restore, so
    # only the restore checks that hold for every restore run here.
    try {
        Assert-BackupSchemaVersion -Backup $backup
        $registryPath = [string](Get-RequiredPropertyValue -Object $backup -Name 'registryPath' -Context 'Backup')
        Assert-BackupPolicyKind -Backup $backup -RegistryPath $registryPath -AllowedPolicyPath $registryPath
        Assert-BackupPolicyList -Backup $backup -PolicyDefinitions (Get-ManifestMap -Object $Manifest.policies) -DeprecatedPolicyNames @(Get-DeprecatedPolicyNames -Manifest $Manifest)
        if ($null -ne $backup.PSObject.Properties['profileFiles']) {
            foreach ($profileFile in @($backup.profileFiles)) {
                [void](Resolve-ProfileBackupCopy $profileFile $BackupPath)
            }
        }
    }
    catch {
        return "not restorable: $($_.Exception.Message)"
    }

    $profileFileCount = 0
    if ($null -ne $backup.PSObject.Properties['profileFiles']) {
        $profileFileCount = @($backup.profileFiles).Count
    }
    $target = ([string]$backup.registryPath) -replace '^Registry::', ''
    return ('{0} policy value(s), {1} profile file(s), target {2}' -f @($backup.policies).Count, $profileFileCount, $target)
}

function Invoke-BackupRetention {
    param(
        [string]$Directory,
        [Parameter(Mandatory = $true)]$Manifest,
        [int]$OlderThanDays = -1,
        [int]$KeepLatest = -1,
        [switch]$DoApply
    )

    $files = @(Get-BackupFiles -Directory $Directory)
    Write-Step "Backups: $($files.Count) found in $(Get-FullFileSystemPath -Path $Directory)"
    foreach ($file in $files) {
        Write-Step ("Backup: {0} ({1:yyyy-MM-dd HH:mm:ss}) - {2}" -f $file.Name, $file.LastWriteTime, (Get-BackupDescription -BackupPath $file.FullName -Manifest $Manifest))
    }

    $pruneRequested = $OlderThanDays -ge 0 -or $KeepLatest -ge 0
    $remove = @()
    if ($OlderThanDays -ge 0) {
        $cutoff = (Get-Date).AddDays(-$OlderThanDays)
        $remove += @($files | Where-Object { $_.LastWriteTime -lt $cutoff })
    }
    if ($KeepLatest -ge 0 -and $files.Count -gt $KeepLatest) {
        $remove += @($files | Select-Object -Skip $KeepLatest)
    }
    $remove = @($remove | Sort-Object FullName -Unique)

    if ($remove.Count -eq 0) {
        if ($pruneRequested) {
            Write-Step 'Backup cleanup: nothing to remove.'
        }
        return
    }

    $profileBackupDirectory = Join-Path (Get-FullFileSystemPath -Path $Directory) 'profile-files'
    foreach ($file in $remove) {
        $profileBackupFiles = @(Get-BackupProfileFilePaths -BackupPath $file.FullName -ProfileBackupDirectory (Get-ProfileBackupDirectory -BackupPath $file.FullName))
        if ($DoApply) {
            try {
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
                Write-Step "Removed backup $($file.Name)."
            }
            catch {
                Write-Warning ("Failed to remove backup {0}: {1}" -f $file.Name, $_.Exception.Message)
                continue
            }

            foreach ($profileBackupFile in $profileBackupFiles) {
                try {
                    Remove-Item -LiteralPath $profileBackupFile -Force -ErrorAction Stop
                    Write-Step "Removed profile backup $(Split-Path -Leaf $profileBackupFile)."
                }
                catch {
                    Write-Warning ("Failed to remove profile backup {0}: {1}" -f $profileBackupFile, $_.Exception.Message)
                }
            }
            if ($profileBackupFiles.Count -gt 0) {
                Remove-EmptyProfileBackupDirectory -Path (Split-Path -Parent $profileBackupFiles[0]) -ProfileBackupDirectory $profileBackupDirectory
            }
        }
        else {
            Write-DryRun "Would remove backup $($file.Name). Add -Apply to delete it."
            foreach ($profileBackupFile in $profileBackupFiles) {
                Write-DryRun "Would remove profile backup $(Split-Path -Leaf $profileBackupFile) that belongs to it."
            }
        }
    }
}

function Get-BackupProfileFilePaths {
    param(
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [Parameter(Mandatory = $true)][string]$ProfileBackupDirectory
    )

    # Only files inside this backup's own profile-files/<backup-name>/ folder are ever removed with
    # it. Copies referenced from anywhere else (another backup's folder, or the shared root used by
    # backups from before 0.4.0) may still belong to a retained backup and are left alone.
    $paths = New-Object System.Collections.Generic.List[string]
    try {
        $backup = Get-JsonFileContent -Path $BackupPath
    }
    catch {
        return $paths.ToArray()
    }

    if ($null -eq $backup -or $null -eq $backup.PSObject.Properties['profileFiles']) {
        return $paths.ToArray()
    }

    foreach ($profileFile in @($backup.profileFiles)) {
        try { $candidate = Resolve-ProfileBackupCopy $profileFile $BackupPath }
        catch { continue }
        if (Test-PathIsUnderDirectory -Path $candidate -Directory $ProfileBackupDirectory -RejectLinks) {
            Add-StringIfMissing -List $paths -Value $candidate
        }
    }

    return $paths.ToArray()
}

function Remove-EmptyProfileBackupDirectory {
    param(
        [string]$Path,
        [Parameter(Mandatory = $true)][string]$ProfileBackupDirectory
    )

    # Per-backup folders under profile-files/ are removed once empty; profile-files/ itself stays.
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-PathIsUnderDirectory -Path $Path -Directory $ProfileBackupDirectory -RejectLinks)) {
        return
    }
    if ((Test-Path -LiteralPath $Path) -and @(Get-ChildItem -LiteralPath $Path -Force).Count -eq 0) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    }
}

function New-BackupPath {
    param([string]$Directory)

    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $path = Join-Path $Directory "BraveDebloater-$timestamp.json"
    if (-not (Test-Path -LiteralPath $path)) {
        return $path
    }

    $suffix = [guid]::NewGuid().ToString('N').Substring(0, 8)
    return (Join-Path $Directory "BraveDebloater-$timestamp-$suffix.json")
}

function New-LegacyProfileRecoveryCopy {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content,
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [Parameter(Mandatory = $true)][string]$ProfileRoot
    )

    $livePath = Get-FullFileSystemPath $Path
    $root = Get-FullFileSystemPath $ProfileRoot
    if (-not (Test-PathIsUnderDirectory $livePath $root -RejectLinks)) { throw "Refusing linked profile path '$livePath'." }
    $directory = Split-Path -Parent (Get-FullFileSystemPath $BackupPath)
    $profile = [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($livePath)) -replace '[^a-zA-Z0-9._-]', '_'
    $profile = $profile.Substring(0, [Math]::Min(32, $profile.Length))
    $fileName = 'Preferences-before-undo-{0}-{1}.bak' -f $profile, [guid]::NewGuid().ToString('N')
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        # MAX_PATH includes the terminating NUL. Keep a random stem even when the profile label must shrink.
        $maxNameLength = 259 - $directory.TrimEnd('\').Length - 1
        if ($maxNameLength -gt 4 -and $fileName.Length -gt $maxNameLength) {
            $stem = [IO.Path]::GetRandomFileName().Substring(0, 8) + '-' + $profile
            $stemLength = [Math]::Min($stem.Length, $maxNameLength - 4)
            $fileName = $stem.Substring(0, $stemLength).TrimEnd('-') + '.bak'
        }
    }
    $copy = Join-Path $directory $fileName
    $unix = [IO.Path]::DirectorySeparatorChar -eq [char]'/'
    if ($unix) {
        Initialize-UnixFileWriter
        $bytes = [BraveDebloater.UnixFileWriter]::ReadProfileBytes($livePath, $root)
    }
    else { $bytes = [IO.File]::ReadAllBytes($livePath) }

    # Compare the same snapshot we save; the original encoding and BOM must survive recovery.
    $reader = [IO.StreamReader]::new([IO.MemoryStream]::new($bytes), [Text.Encoding]::UTF8, $true)
    try {
        if (-not [string]::Equals($reader.ReadToEnd(), $Content, [StringComparison]::Ordinal)) {
            throw "Profile file '$livePath' changed while preparing Undo. Close Brave and retry."
        }
    }
    finally { $reader.Dispose() }

    if ($unix) {
        $copy = [BraveDebloater.UnixFileWriter]::CreatePrivateCopy($copy, $bytes)
    }
    else {
        # A custom backup directory can be shared. Set a private ACL when the file is created.
        $acl = [Security.AccessControl.FileSecurity]::new()
        $acl.SetAccessRuleProtection($true, $false)
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        try { $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($identity.User, 'FullControl', 'Allow')) }
        finally { $identity.Dispose() }
        $stream = if ($PSVersionTable.PSEdition -eq 'Desktop') {
            [IO.FileStream]::new($copy, 'CreateNew', [Security.AccessControl.FileSystemRights]::Write, 'None', 4096, 'None', $acl)
        }
        else {
            [IO.FileSystemAclExtensions]::Create([IO.FileInfo]::new($copy), 'CreateNew', [Security.AccessControl.FileSystemRights]::Write, 'None', 4096, 'None', $acl)
        }
        try {
            try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) }
            finally { $stream.Dispose() }
        }
        catch { [IO.File]::Delete($copy); throw }
    }
    return $copy
}

function New-Backup {
    param(
        [string]$Directory,
        [string]$ScopeName,
        [Parameter(Mandatory = $true)]$Target,
        [string[]]$PolicyNames,
        [string]$ProfileRoot,
        [Parameter(Mandatory = $true)]$Manifest
    )

    $Directory = Get-FullFileSystemPath -Path $Directory
    New-DirectoryLiteral -Path $Directory

    $path = New-BackupPath -Directory $Directory
    $backup = [ordered]@{
        schemaVersion = 1
        createdAt = (Get-Date).ToString('o')
        manifestSchemaVersion = $Manifest.schemaVersion
        policyTemplateVersion = $Manifest.policyTemplateVersion
        scope = $ScopeName
        platform = $Target.Platform
        policyKind = $Target.Kind
        registryPath = $Target.Path
        profileRoot = if ($ProfileRoot) { Get-FullFileSystemPath $ProfileRoot } else { $ProfileRoot }
        policies = @(Get-PolicySnapshot -Target $Target -PolicyNames $PolicyNames)
        profileFiles = @()
    }

    # Refuse to overwrite a current value that the restore validation would later reject, otherwise
    # the printed undo command fails and the original value is lost.
    try {
        Assert-BackupPolicyList -Backup ([pscustomobject]$backup) -PolicyDefinitions (Get-ManifestMap -Object $Manifest.policies) -DeprecatedPolicyNames @(Get-DeprecatedPolicyNames -Manifest $Manifest)
    }
    catch {
        throw "No changes were made. A current policy value at '$($Target.Path)' could not be backed up in a restorable form: $($_.Exception.Message) Fix or remove that value, then rerun with -Apply."
    }

    Set-JsonFileContent -Path $path -Object $backup -Depth 20
    return $path
}

function Update-BackupProfileFiles {
    param(
        [string]$BackupPath,
        [object[]]$ProfileFiles
    )

    if (-not $BackupPath -or -not (Test-Path -LiteralPath $BackupPath)) {
        throw 'The profile backup record is missing. Profile preferences were not changed. Rerun with backups enabled.'
    }

    $backup = Get-JsonFileContent -Path $BackupPath
    $backup.profileFiles = @($ProfileFiles)
    Set-JsonFileContent -Path $BackupPath -Object $backup -Depth 20
}

function Read-RestorableBackup {
    param(
        [string]$BackupPath,
        [Parameter(Mandatory = $true)]$Manifest,
        [string]$ProfileRoot,
        [switch]$ExplicitProfileRoot,
        [string]$AllowedPolicyPath,
        [string]$AllowedUserPolicyPath,
        [switch]$DoApply
    )

    if (-not (Test-Path -LiteralPath $BackupPath)) {
        throw "Backup file not found: $BackupPath. Check the path, then rerun the restore command."
    }

    $backup = Get-JsonFileContent -Path $BackupPath
    if ($backup.PSObject.Properties['policyKind'] -and $backup.policyKind -eq 'JsonFile' -and
        $backup.PSObject.Properties['registryPath'] -and -not [string]::IsNullOrWhiteSpace($AllowedPolicyPath)) {
        $selectedPath = Get-FullFileSystemPath -Path $AllowedPolicyPath
        $AllowedPolicyPath = Resolve-LinuxPolicyPath -Path $selectedPath
        if ($selectedPath -cne $AllowedPolicyPath) {
            if (Test-AllowedPolicyPathMatches $backup.registryPath $selectedPath) {
                throw "This backup records '$selectedPath', which contains a link. Inspect its destination and pass the real file with -PolicyPath. No policies were changed."
            }
            if (-not (Test-AllowedPolicyPathMatches $backup.registryPath $AllowedPolicyPath)) {
                throw "The selected policy link points to '$AllowedPolicyPath'. This backup records '$($backup.registryPath)'. Pass the recorded file with -PolicyPath."
            }
        }
        elseif (Test-ManagedPolicyPath -Path $backup.registryPath) {
            # Older backups can name the link itself. Follow it only when the caller names its real destination.
            $recorded = Get-FullFileSystemPath -Path $backup.registryPath
            if ($recorded -cne $selectedPath -and (Resolve-LinuxPolicyPath -Path $recorded -ConfirmDestination) -ceq $selectedPath) {
                $backup.registryPath = $selectedPath
            }
        }
    }
    if ($ExplicitProfileRoot) { Set-BackupProfilePathsFromAlias -Backup $backup -ProfileRoot $ProfileRoot }
    Assert-BackupObject -Backup $backup -Manifest $Manifest -BackupPath $BackupPath -ProfileRoot $ProfileRoot -AllowedPolicyPath $AllowedPolicyPath -AllowedUserPolicyPath $AllowedUserPolicyPath -DoApply:$DoApply
    if ($null -ne $backup.PSObject.Properties['profileFiles']) {
        foreach ($profileFile in @($backup.profileFiles)) {
            $profileFile | Add-Member -NotePropertyName sourcePath -NotePropertyValue (Resolve-ProfileBackupCopy $profileFile $BackupPath) -Force
        }
    }
    return $backup
}

function Restore-RegistryBackup {
    param(
        [string]$BackupPath,
        # Restore the earliest value recorded in -BackupPath or -OlderBackupPaths (same target, newest first).
        [switch]$Original,
        [string[]]$OlderBackupPaths = @(),
        [Parameter(Mandatory = $true)]$Manifest,
        [string]$ProfileRoot,
        [switch]$ExplicitProfileRoot,
        [string]$AllowedPolicyPath,
        [string]$AllowedUserPolicyPath,
        [switch]$DoApply,
        [switch]$RestoreLegacyProfileFiles
    )

    $readOptions = @{
        Manifest = $Manifest; ProfileRoot = $ProfileRoot; ExplicitProfileRoot = $ExplicitProfileRoot
        AllowedPolicyPath = $AllowedPolicyPath; AllowedUserPolicyPath = $AllowedUserPolicyPath; DoApply = $DoApply
    }
    $backup = Read-RestorableBackup -BackupPath $BackupPath @readOptions
    if ($Original) {
        $history = @($backup) + @(foreach ($olderPath in $OlderBackupPaths) {
            try { Read-RestorableBackup -BackupPath $olderPath @readOptions }
            catch { throw "Backup '$olderPath' cannot be used to find the original values: $($_.Exception.Message)" }
        })
        $backup = Merge-BackupHistory -Backups $history
    }
    $policyTarget = [pscustomobject]@{
        Platform = if ($backup.PSObject.Properties['platform']) { [string]$backup.platform } else { 'Windows' }
        Kind = if ($backup.PSObject.Properties['policyKind']) { [string]$backup.policyKind } else { 'Registry' }
        Path = [string]$backup.registryPath
    }

    if ($policyTarget.Kind -in @('JsonFile', 'MacOSPlist')) {
        $policyTarget.Path = Get-FullFileSystemPath -Path $policyTarget.Path
    }
    if ($policyTarget.Kind -eq 'JsonFile') {
        # A link here means the authorized path changed. Never follow it to a new destination.
        Assert-LinuxPolicyWritePath -Path $policyTarget.Path
        if ($DoApply -and $backup.policies.Count -gt 0 -and (Test-Path -LiteralPath $policyTarget.Path)) {
            Get-ManagedPolicyJsonForWrite -Path $policyTarget.Path -PolicyNames $backup.policies.name | Out-Null
        }
    }
    # Refused for previews too, so a dry-run never promises a restore that -Apply would turn down.
    if ($policyTarget.Kind -eq 'MacOSPlist' -and (Test-MacOSManagedPreferencesPath -Path $policyTarget.Path)) {
        throw (Get-MacOSManagedPolicyMessage -Path $policyTarget.Path -Restore)
    }

    $profileFiles = @()
    if ($null -ne $backup.PSObject.Properties['profileFiles']) {
        $profileFiles = @($backup.profileFiles)
    }

    if ($DoApply) {
        $currentPlatform = Resolve-PlatformName -Name 'Auto'
        if ($policyTarget.Kind -eq 'Registry' -and $currentPlatform -ne 'Windows') {
            throw "This backup restores Windows registry policies and cannot be applied on $currentPlatform. Run the restore on the Windows machine it was created on."
        }
        if ($policyTarget.Kind -in @('MacOSDefaults', 'MacOSPlist') -and $currentPlatform -ne 'macOS') {
            throw "This backup restores macOS policies and cannot be applied on $currentPlatform. Run the restore on the Mac it was created on."
        }

        # Brave rewrites Preferences on exit, so restoring profile files while it runs would be lost
        # or could corrupt the profile. Stop before touching anything so the restore is all-or-nothing.
        # -ProfileRoot may be a folder above the one Brave uses, so each file's own folder is checked too.
        $profileFolders = @($ProfileRoot) + @($profileFiles | ForEach-Object { Split-Path -Parent (Split-Path -Parent ([string]$_.originalPath)) })
        if ($profileFiles.Count -gt 0 -and @($profileFolders | Select-Object -Unique | Where-Object { Test-BraveUsingProfileRoot -Root $_ }).Count -gt 0) {
            throw 'Brave is running, so this backup was not restored. It includes profile Preferences files. Close Brave, then rerun the restore command.'
        }
    }

    $profilePlans = New-Object System.Collections.Generic.List[object]
    foreach ($profileFile in $profileFiles) {
        # Merged backups can restore one Preferences file from several copies. Plan a single write for it.
        $planned = @($profilePlans | Where-Object { [string]::Equals($_.Path, [string]$profileFile.originalPath, (Get-FileSystemPathComparison)) }) | Select-Object -First 1
        $planOptions = @{}
        if ($null -ne $planned) {
            if ($null -eq $planned.Before) { continue }
            $planOptions.CurrentText = if ($null -ne $planned.Content) { $planned.Content } else { $planned.Before }
        }
        $plan = Get-ProfileRestorePlan -ProfileFile $profileFile -Source $profileFile.sourcePath -Manifest $Manifest @planOptions
        if ($null -eq $planned) { [void]$profilePlans.Add($plan) }
        elseif ($null -ne $plan.Content) { $planned.Content = $plan.Content }
    }
    $legacyPlans = @($profilePlans | Where-Object { $_.Legacy -and $null -ne $_.Content })
    $promptForLegacy = $DoApply -and -not $RestoreLegacyProfileFiles -and $legacyPlans.Count -gt 0 -and (Test-LegacyProfileUndoInteractive)
    foreach ($plan in $legacyPlans) {
        $plan.Replace = $RestoreLegacyProfileFiles -or ($promptForLegacy -and (Confirm-LegacyProfileReplacement -Path $plan.Path))
    }

    if ($profilePlans | Where-Object { $null -ne $_.Content -and (-not $_.Legacy -or $_.Replace) }) {
        Assert-UnixProfileWriteRoot -Root $ProfileRoot
    }

    # Finish all choices and save all recovery copies before the first policy or profile change.
    if ($DoApply) {
        foreach ($plan in $legacyPlans) {
            if ($plan.Replace) {
                if (Test-BraveUsingProfileRoot (Split-Path -Parent (Split-Path -Parent $plan.Path))) {
                    throw 'Brave opened during restore. Close Brave and retry. No policies or profile settings were changed.'
                }
                try {
                    $recovery = New-LegacyProfileRecoveryCopy -Path $plan.Path -Content $plan.Before -BackupPath $BackupPath -ProfileRoot $ProfileRoot
                }
                catch {
                    throw "Could not save a recovery copy for '$($plan.Path)' beside '$BackupPath'. No policies or profile settings were changed. $($_.Exception.Message)"
                }
                Write-Step "Saved current settings for '$($plan.Path)' to '$recovery'."
            }
        }
    }

    $policies = @($backup.policies)
    $skippedPolicies = 0
    $skippedProfiles = 0
    foreach ($policy in $policies) {
        $name = [string]$policy.name
        $existed = [bool]$policy.existed
        $readError = if ($policy.PSObject.Properties['readError']) { [bool]$policy.readError } else { $false }
        if ($readError) {
            $skippedPolicies++
            Write-Warning "Skipping '$name' because its original value could not be read when the backup was created; leaving the current value untouched."
            continue
        }
        if (-not $DoApply) {
            if ($existed) {
                $valueText = if ($policy.kind -eq 'Json') { ConvertTo-Json -InputObject $policy.value -Depth 100 -Compress } else { [string]$policy.value }
                Write-DryRun "Would restore $name to '$valueText' ($($policy.kind))."
            }
            else {
                Write-DryRun "Would remove $name because it did not exist before."
            }
            continue
        }

        if ($existed) {
            $kind = [string]$policy.kind
            $value = $policy.value
            $definition = [pscustomobject]@{ type = $kind; value = $value; preserveValueType = $true }
            Set-PolicyValue -Target $policyTarget -Name $name -Definition $definition
            Write-Step "Restored $name."
        }
        else {
            Remove-PolicyValue -Target $policyTarget -Name $name
            Write-Step "Removed $name."
        }
    }

    foreach ($plan in $profilePlans) {
        if ($null -eq $plan.Before) {
            $skippedProfiles++
            Write-Step "Skipping missing profile file '$($plan.Path)'."
            continue
        }
        if ($null -eq $plan.Content) {
            Write-Step "No matching profile changes to undo in $($plan.Path)."
            continue
        }
        if ($plan.Legacy -and -not $plan.Replace) {
            $skippedProfiles++
            if ($promptForLegacy) { Write-Step "Kept current settings in '$($plan.Path)'." }
            elseif ($DoApply) { Write-Warning "Skipped legacy profile file '$($plan.Path)'. Run Undo in a terminal to choose, or use -RestoreLegacyProfileFiles to replace the entire file." }
            else { Write-DryRun "Would keep legacy profile file '$($plan.Path)' by default. An interactive -Apply run asks whether to replace it. Preview replacement with -RestoreLegacyProfileFiles." }
            continue
        }
        if (-not $DoApply) {
            if ($plan.Legacy) { Write-DryRun "Would replace the entire profile file '$($plan.Path)' after saving a recovery copy of its current settings." }
            else { Write-DryRun "Would restore changed preferences in $($plan.Path)." }
        }
        else {
            if (-not (Test-PathIsUnderDirectory $plan.Path $ProfileRoot -RejectLinks) -or
                -not [string]::Equals((Get-Utf8FileContent $plan.Path), $plan.Before, [StringComparison]::Ordinal) -or
                (Test-BraveUsingProfileRoot (Split-Path -Parent (Split-Path -Parent $plan.Path)))) { throw "Profile file '$($plan.Path)' changed or opened during restore. Close Brave and retry." }
            Set-TextFileContent -Path $plan.Path -Content $plan.Content -ProfileRoot $ProfileRoot
            if ($plan.Legacy) { Write-Step "Replaced the entire profile file '$($plan.Path)' with its saved copy." }
            else { Write-Step "Restored profile file $($plan.Path) (changed preferences only)." }
        }
    }
    if ($DoApply) {
        if ($skippedPolicies -gt 0 -or $skippedProfiles -gt 0) {
            Write-Step "Undo finished with skips. Processed $($policies.Count - $skippedPolicies) of $($policies.Count) policy entries. Skipped $skippedProfiles of $($profilePlans.Count) profile files."
        }
        else {
            Write-Step 'Undo complete. Restart Brave, then open brave://policy to check the restored policies.'
        }
    }
}
