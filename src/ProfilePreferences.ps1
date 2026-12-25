#requires -Version 5.1

function Get-JsonPathResult {
    param(
        [Parameter(Mandatory = $true)]$Object,
        [Parameter(Mandatory = $true)][string]$Path
    )

    # A blocked path cannot be created without replacing an unrelated property.
    $current = $Object
    foreach ($part in ($Path -split '\.')) {
        if ($current -isnot [System.Management.Automation.PSCustomObject]) {
            return [pscustomobject]@{ exists = $false; value = $null; blocked = $true; reason = 'a parent value is not a JSON object'; label = 'Not an object' }
        }
        $property = $current.PSObject.Properties[$part]
        if ($null -eq $property) {
            return [pscustomobject]@{ exists = $false; value = $null; blocked = $false }
        }
        if (-not [string]::Equals($property.Name, $part, [StringComparison]::Ordinal)) {
            return [pscustomobject]@{ exists = $false; value = $null; blocked = $true; reason = 'a key differs in capitalization'; label = 'Key case mismatch' }
        }
        $current = $property.Value
    }

    return [pscustomobject]@{ exists = $true; value = $current; blocked = $false }
}

function Set-JsonPathValue {
    param(
        [Parameter(Mandatory = $true)]$Object,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()]$Value,
        [bool]$CreateMissing = $false
    )

    $parts = $Path -split '\.'
    $current = $Object

    for ($i = 0; $i -lt ($parts.Count - 1); $i++) {
        $part = $parts[$i]
        if ($null -eq $current.PSObject.Properties[$part]) {
            if (-not $CreateMissing) {
                return $false
            }
            $child = [pscustomobject]@{}
            $current | Add-Member -NotePropertyName $part -NotePropertyValue $child
        }
        $current = $current.PSObject.Properties[$part].Value
        if ($current -isnot [System.Management.Automation.PSCustomObject]) {
            return $false
        }
    }

    $leaf = $parts[-1]
    if ($null -eq $current.PSObject.Properties[$leaf]) {
        if (-not $CreateMissing) {
            return $false
        }
        $current | Add-Member -NotePropertyName $leaf -NotePropertyValue $Value
    }
    else {
        $current.PSObject.Properties[$leaf].Value = $Value
    }

    return $true
}

function Test-LegacyProfileUndoInteractive {
    if ($env:CI -or $Host.Name -ne 'ConsoleHost' -or -not [Environment]::UserInteractive) { return $false }
    # -NonInteractive (also -NonI) can be used in a real terminal.
    if ([Environment]::GetCommandLineArgs() -match '^[-/]noni') { return $false }
    return -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected
}

function Confirm-LegacyProfileReplacement {
    param([Parameter(Mandatory = $true)][string]$Path)

    $prompt = @"
Undo for '$Path' from an older backup.
Keep current settings, or replace this entire Preferences file with its saved copy?
Replacing overwrites later edits. Undo will save a recovery copy first.
[K] Keep (default)  [R] Replace
"@
    while ($true) {
        try {
            $answer = Read-Host -Prompt $prompt -ErrorAction Stop
        }
        catch [System.Management.Automation.PipelineStoppedException] { throw }
        catch {
            Write-Warning "Could not read the Undo choice for '$Path'. Keeping current settings. $($_.Exception.Message)"
            return $false
        }
        if ([string]::IsNullOrWhiteSpace($answer)) { return $false }
        switch ($answer.Trim()) {
            { $_ -in @('k', 'keep') } { return $false }
            { $_ -in @('r', 'replace') } { return $true }
            default { Write-Host 'Enter K to keep current settings or R to replace them.' }
        }
    }
}

function Get-ProfileRestorePlan {
    # -CurrentText carries the result of an earlier plan for the same file instead of reading it again.
    param($ProfileFile, [string]$Source, $Manifest, $CurrentText = $null)

    $target = [string]$ProfileFile.originalPath
    try {
        $originalText = Get-Utf8FileContent -Path $Source
        if (-not $originalText.TrimStart().StartsWith('{')) { throw 'Expected a JSON object in the saved copy.' }
        $original = ConvertFrom-JsonText -Json $originalText
        $legacy = $null -eq $ProfileFile.PSObject.Properties['changedPreferences']
        try { if ($null -eq $CurrentText) { $currentText = Get-Utf8FileContent -Path $target } }
        catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
            if ($legacy) { throw }
            $currentText = $null
        }
        if ($null -ne $currentText) {
            if (-not $currentText.TrimStart().StartsWith('{')) { throw 'Expected a JSON object in the live file.' }
            $current = ConvertFrom-JsonText -Json $currentText
        }
        if ($legacy) {
            # A later edit to an unselected feature can also match its debloat value.
            $content = if (-not [string]::Equals($originalText, $currentText, [StringComparison]::Ordinal)) { $originalText }
            return [pscustomobject]@{ Path = $target; Before = $currentText; Content = $content; Legacy = $true; Replace = $false }
        }
        if ($null -ne $currentText -and (Test-JsonDatesMayChange) -and ((Test-JsonValueContainsDate $original) -or (Test-JsonValueContainsDate $current))) {
            throw 'Use PowerShell 7.5 or newer to preserve date strings.'
        }
    }
    catch {
        throw "Cannot safely restore Preferences at '$target': $($_.Exception.Message) The saved copy is '$Source'."
    }

    $patches = $ProfileFile.changedPreferences
    if ($patches -isnot [System.Collections.IList] -or $patches.Count -eq 0) { throw 'Invalid changedPreferences in the profile backup.' }
    $changed = $false
    foreach ($patch in $patches) {
        $path = Get-RequiredPropertyValue -Object $patch -Name path -Context 'Profile backup patch'
        if ($Manifest.profilePreferencePatches.path -cnotcontains $path -or $path -match 'shield') { throw "Unrecognized profile backup preference '$path'." }
        $applied = Get-RequiredPropertyValue -Object $patch -Name value -Context 'Profile backup patch'
        if ($null -eq $currentText) { continue }
        $before = Get-JsonPathResult -Object $original -Path $path
        $now = Get-JsonPathResult -Object $current -Path $path
        if ($before.blocked -or -not $now.exists -or -not (Test-JsonValuesEqual $now.value $applied)) { continue }
        if ($before.exists) {
            if (Test-JsonValuesEqual $before.value $now.value) { continue }
            [void](Set-JsonPathValue -Object $current -Path $path -Value $before.value)
        }
        else {
            # Remove only empty ancestors created by the original patch; keep later siblings and existing empty objects.
            $childPath = $path
            do {
                $dot = $childPath.LastIndexOf('.')
                $parent = if ($dot -ge 0) { (Get-JsonPathResult $current $childPath.Substring(0, $dot)).value } else { $current }
                $parent.PSObject.Properties.Remove($childPath.Substring($dot + 1))
                if ($dot -lt 0 -or @($parent.PSObject.Properties).Count -gt 0) { break }
                $childPath = $childPath.Substring(0, $dot)
            } until ((Get-JsonPathResult $original $childPath).exists)
        }
        $changed = $true
    }
    $content = $null
    if ($changed) {
        if (Test-JsonValuesEqual $current $original) { $content = $originalText }
        else {
            Assert-JsonSerializationDepth -Value $current -Depth 100
            $content = (ConvertTo-Json -InputObject $current -Depth 100) + [Environment]::NewLine
        }
    }
    return [pscustomobject]@{ Path = $target; Before = $currentText; Content = $content; Legacy = $false }
}

function Assert-NonProfileOutputPath {
    param([string]$ParameterName, [string]$Path, [string]$ProfileRoot)

    # Cross-platform exports can still overwrite a local profile. Check the host's channels too.
    $full = Get-FullFileSystemPath $Path
    $resolved = Resolve-FileSystemLinkPath $full
    $hostPlatform = Resolve-PlatformName Auto
    $comparison = if ($hostPlatform -eq 'Linux') { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    foreach ($candidate in @($full, $resolved)) {
        if (-not [string]::Equals([IO.Path]::GetFileName($candidate), 'Preferences', $comparison)) { continue }
        $roots = @($ProfileRoot) + @(foreach ($channel in @('Stable', 'Beta', 'Nightly')) { Get-DefaultProfileRoot $hostPlatform $channel })
        foreach ($root in $roots) {
            if (-not $root) { continue }
            foreach ($folder in @((Get-FullFileSystemPath $root), (Resolve-FileSystemLinkPath $root))) {
                $separator = [IO.Path]::DirectorySeparatorChar
                if ($candidate.StartsWith($folder.TrimEnd($separator) + $separator, $comparison)) {
                    throw "-$ParameterName '$Path' targets a Brave Preferences file. Choose a separate file. No changes were made."
                }
            }
        }
    }
}

function Get-BraveProfilePreferenceFiles {
    param([string]$Root)

    $files = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($Root)) {
        return $files.ToArray()
    }
    if (-not (Test-Path -LiteralPath $Root)) {
        return $files.ToArray()
    }

    Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue |
        ForEach-Object {
            $preferencesPath = Join-Path $_.FullName 'Preferences'
            if (Test-Path -LiteralPath $preferencesPath -PathType Leaf) {
                [void]$files.Add($preferencesPath)
            }
        }

    return $files.ToArray()
}

function Get-SelectedProfilePreferencePatches {
    param($Manifest, [string[]]$SelectedFeatureIds, [switch]$UseFeatureFilter)

    foreach ($patch in $Manifest.profilePreferencePatches) {
        if (-not $UseFeatureFilter -or [string]::IsNullOrWhiteSpace([string]$patch.feature) -or $SelectedFeatureIds -contains $patch.feature) {
            $patch
        }
    }
}

function Invoke-ProfilePreferenceCleanup {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$Root,
        [Parameter(Mandatory = $true)]$Manifest,
        [string]$BackupPath,
        [string[]]$SelectedFeatureIds = @(),
        [switch]$UseFeatureFilter,
        [switch]$DoApply,
        [System.Collections.Generic.List[object]]$ReportRows,
        [System.Collections.Generic.List[string]]$UpdatedFiles,
        [object[]]$Patches = @(Get-SelectedProfilePreferencePatches $Manifest $SelectedFeatureIds -UseFeatureFilter:$UseFeatureFilter),
        [switch]$CheckForChanges
    )

    if ($Patches.Count -eq 0) { return }
    # Skips must reach the report too, or a standalone report would hide that cleanup did not run.
    $addSkippedRow = {
        param($Label, $Name, $Reason)
        if ($null -ne $ReportRows) {
            [void]$ReportRows.Add([pscustomobject]@{ Kind = 'ProfileSkipped'; Name = $Name; Feature = $Label; Reason = $Reason; Before = ''; NewValue = ''; Status = 'Skipped' })
        }
    }

    if ([string]::IsNullOrWhiteSpace($Root)) {
        Write-Warning 'No Brave profile root is known for this platform, so profile preference cleanup was skipped. Pass -ProfileRoot with the Brave "User Data" folder, or omit -IncludeProfilePreferences.'
        & $addSkippedRow 'Profile preferences' '(no profile root)' 'No Brave profile root is known; pass -ProfileRoot.'
        return
    }

    $files = @(Get-BraveProfilePreferenceFiles -Root $Root)
    if ($files.Count -eq 0) {
        $rootHint = if ([System.IO.Path]::DirectorySeparatorChar -eq [char]'/' -and (Test-IsAdministrator)) { ' This run is root: pass -ProfileRoot with the Brave folder of the user whose profile you want cleaned.' } else { '' }
        Write-Warning "No Brave profile Preferences files were found under $Root. Profile preference cleanup was skipped. Check -ProfileRoot or -Channel if Brave is installed.$rootHint"
        & $addSkippedRow 'Profile preferences' $Root 'No Preferences files found.'
        return
    }

    if (Test-BraveUsingProfileRoot -Root $Root) {
        if ($DoApply -or $CheckForChanges) {
            Write-Warning 'Brave is running, so profile preference cleanup was skipped. Close Brave, then rerun with -IncludeProfilePreferences -Apply.'
            & $addSkippedRow 'Profile preferences' $Root 'Brave was running; close it and rerun.'
            return
        }
        Write-Step 'Note: Brave is running. Close it before adding -Apply, or profile preference cleanup will be skipped.'
    }

    $profileBackups = New-Object System.Collections.Generic.List[object]
    $datesMayChange = Test-JsonDatesMayChange

    foreach ($file in $files) {
        if (-not (Test-PathIsUnderDirectory -Path $file -Directory $Root -RejectLinks)) {
            Write-Warning "Skipped linked profile file '$file'. Pass its real profile root to select it."
            & $addSkippedRow 'Profile preferences' $file 'Linked profile path.'
            continue
        }
        if (-not $DoApply -and -not $CheckForChanges) {
            Write-DryRun "Would inspect profile file $file."
        }

        $json = $null
        $profileLabel = "Profile $(Split-Path -Leaf (Split-Path -Parent $file))"
        try {
            $raw = Get-Utf8FileContent -Path $file
            if ([string]::IsNullOrWhiteSpace($raw)) {
                throw 'The file is empty.'
            }
            $json = ConvertFrom-JsonText -Json $raw
        }
        catch {
            Write-Warning "Skipping invalid profile Preferences file: $file ($($_.Exception.Message)) No changes were made to this file."
            & $addSkippedRow $profileLabel $file 'Invalid Preferences file.'
            continue
        }

        if ($json -isnot [System.Management.Automation.PSCustomObject] -or -not $raw.TrimStart().StartsWith('{')) {
            Write-Warning "Skipping invalid profile Preferences file: $file (top-level value is not a JSON object). No changes were made to this file."
            & $addSkippedRow $profileLabel $file 'Invalid Preferences file.'
            continue
        }

        if ($datesMayChange -and (Test-JsonValueContainsDate -Value $json)) {
            Write-Warning "Skipping profile Preferences file: $file (it contains date values that PowerShell $($PSVersionTable.PSVersion) would rewrite). No changes were made to this file. Rerun with PowerShell 7.5 or newer, or Windows PowerShell 5.1."
            & $addSkippedRow $profileLabel $file 'Contains dates this PowerShell would rewrite.'
            continue
        }

        $changedPreferences = New-Object System.Collections.Generic.List[object]
        $fileRows = New-Object System.Collections.Generic.List[object]

        foreach ($patch in $patches) {
            $path = [string]$patch.path
            if ($path -match '(?i)shield') {
                throw "Refusing profile preference patch that mentions Shields: $path. Profile cleanup will not change Brave Shields settings."
            }

            $current = Get-JsonPathResult -Object $json -Path $path
            $createMissing = [bool]$patch.createMissing

            $beforeText = ''
            $newText = ''
            if ($null -ne $ReportRows) {
                # Show non-string values as JSON so null, objects, and arrays stay visible in the report.
                $formatValue = { param($Value) if ($null -eq $Value) { 'null' } elseif ($Value -is [string]) { $Value } else { ConvertTo-Json -InputObject $Value -Compress -Depth 100 } }
                $beforeText = if ($current.exists) { & $formatValue $current.value } else { 'Not set' }
                $newText = & $formatValue $patch.value
            }
            $newRow = { param($Before, $Status) [pscustomobject]@{ Kind = 'Profile'; Name = $path; Feature = $profileLabel; Reason = $file; Before = $Before; NewValue = $newText; Status = $Status } }
            if ($current.blocked) {
                Write-Warning "Skipping $path in $file because $($current.reason). This setting was not changed."
                [void]$fileRows.Add((& $newRow $current.label 'Skipped'))
                continue
            }
            if (-not $current.exists -and -not $createMissing) {
                continue
            }

            # Compare JSON scalars without PowerShell's boolean/string coercion.
            if ($current.exists -and (ConvertTo-Json -InputObject $current.value -Compress -Depth 100) -ceq (ConvertTo-Json -InputObject $patch.value -Compress -Depth 100)) {
                if (-not $DoApply -and -not $CheckForChanges) {
                    Write-DryRun "Already set: $path in $file. No change needed."
                }
                [void]$fileRows.Add((& $newRow $beforeText 'Already set'))
                continue
            }

            if ($CheckForChanges) { return $true }
            if (-not $DoApply) {
                if ($current.exists) {
                    Write-DryRun "Would set $path in $file from '$($current.value)' to '$($patch.value)'."
                }
                else {
                    Write-DryRun "Would create $path in $file with '$($patch.value)'."
                }
                [void]$fileRows.Add((& $newRow $beforeText 'Would set'))
                continue
            }

            if (Set-JsonPathValue -Object $json -Path $path -Value $patch.value -CreateMissing:$createMissing) {
                [void]$changedPreferences.Add([pscustomobject]@{ path = $path; value = $patch.value })
                [void]$fileRows.Add((& $newRow $beforeText 'Pending'))
            }
        }
        $pendingStatus = 'Set'

        if ($changedPreferences.Count -gt 0 -and -not $PSCmdlet.ShouldProcess($file, 'Update Brave profile preferences')) {
            Write-Step "Skipped profile preferences in $file. No changes were made to this file."
            $pendingStatus = 'Skipped'
        }
        elseif ($changedPreferences.Count -gt 0) {
            # Each backup gets its own folder under profile-files/ so a later apply run cannot
            # overwrite the original Preferences copy that an earlier backup still points to.
            $profileBackupDirectory = Get-ProfileBackupDirectory -BackupPath $BackupPath

            # Name the copy after its path under the profile root, not the full path, so the backup path stays
            # within the 260-character limit of Windows PowerShell 5.1 file APIs.
            $relativeFile = (Get-FullFileSystemPath -Path $file).Substring((Get-FullFileSystemPath -Path $Root).TrimEnd('\', '/').Length).TrimStart('\', '/')
            $safeName = ($relativeFile -replace '[:\\\/ ]', '_')
            $copyName = "$safeName.bak"
            # Different profile folders can map to the same safe name (for example 'Profile 1' and
            # 'Profile_1'), so never let one profile's copy overwrite another's in the same backup.
            $copyNumber = 1
            while (@($profileBackups | Where-Object { $_.backupPath -ieq $copyName }).Count -gt 0) {
                $copyNumber++
                $copyName = "$safeName-$copyNumber.bak"
            }
            $profileBackupPath = Join-Path $profileBackupDirectory $copyName
            if (-not (Test-PathIsUnderDirectory $profileBackupPath (Split-Path -Parent $BackupPath) -RejectLinks)) { throw "Refusing linked profile backup path '$profileBackupPath'." }
            Copy-FileLiteral -SourcePath $file -DestinationPath $profileBackupPath
            [void]$profileBackups.Add([pscustomobject]@{
                originalPath = $file
                backupPath = $copyName
                changedPreferences = $changedPreferences.ToArray()
            })

            # Persist recovery information before each write. A later profile failure must not
            # leave already modified profiles absent from the restore record.
            Update-BackupProfileFiles -BackupPath $BackupPath -ProfileFiles $profileBackups.ToArray()
            if (-not (Test-PathIsUnderDirectory $file $Root -RejectLinks) -or -not [string]::Equals((Get-Utf8FileContent $file), $raw, [StringComparison]::Ordinal) -or (Test-BraveUsingProfileRoot $Root)) {
                throw "Profile '$file' changed or opened during cleanup. Close Brave and retry."
            }
            Set-JsonFileContent -Path $file -Object $json -Depth 100 -ProfileRoot $Root
            Write-Step "Updated profile preferences in $file."
            if ($null -ne $UpdatedFiles) {
                [void]$UpdatedFiles.Add($file)
            }
        }
        elseif ($DoApply -or $CheckForChanges) {
            Write-Step "No profile preference changes needed in $file."
        }
        if ($null -ne $ReportRows) {
            foreach ($row in $fileRows) {
                if ($row.Status -eq 'Pending') {
                    $row.Status = $pendingStatus
                }
                [void]$ReportRows.Add($row)
            }
        }
    }
}
