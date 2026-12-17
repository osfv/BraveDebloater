#requires -Version 5.1

function Get-RetentionCount {
    param([System.Collections.IDictionary]$Parameters, [string]$Name, [int]$Maximum)

    # Binding directly to [int] turns blank input into zero, which can prune every backup.
    if ($Parameters.Keys -notcontains $Name) { return -1 }
    $value = $Parameters[$Name]
    $count = 0
    $text = ([string]$value).Trim()
    if ($value -is [array] -or $text -notmatch '^[0-9]+$' -or
        -not [int]::TryParse($text, [ref]$count) -or $count -gt $Maximum -or
        ($value -isnot [string] -and $value -ne $count)) {
        throw "-$Name requires a whole number from 0 to $Maximum. No changes were made."
    }
    return $count
}

function Assert-CommandModes {
    param([Parameter(Mandatory = $true)][System.Collections.IDictionary]$Parameters)

    foreach ($name in @('UndoFromBackup', 'ExportPolicyPath', 'UserSid', 'PolicyPath', 'BackupDirectory')) {
        if ($Parameters.Keys -contains $name -and [string]::IsNullOrWhiteSpace($Parameters[$name])) {
            throw "-$name cannot be blank. Supply a value or omit the parameter. No changes were made."
        }
    }

    $modes = New-Object System.Collections.Generic.List[string]
    foreach ($name in @('Version', 'Doctor', 'List', 'ListFeatures', 'UndoFromBackup', 'ExportPolicyPath')) {
        if ($Parameters.Keys -contains $name -and $Parameters[$name]) {
            [void]$modes.Add("-$name")
        }
    }
    $backupMode = $Parameters.Keys -contains 'ListBackups' -and $Parameters['ListBackups']
    foreach ($name in @('PruneBackupsOlderThanDays', 'KeepLatestBackups')) {
        if ($Parameters.Keys -contains $name) {
            $backupMode = $true
        }
    }
    if ($backupMode) {
        [void]$modes.Add('backup listing/retention')
    }
    if ($modes.Count -gt 1) {
        throw "Conflicting command modes: $($modes -join ', '). Run one mode at a time. No changes were made."
    }
}

function Write-Step {
    param([string]$Message)
    Write-Host "[BraveDebloater] $Message"
}

function Write-DryRun {
    param([string]$Message)
    Write-Host "[dry-run] $Message"
}

function Write-IssueHint {
    param([switch]$Failed)
    $url = 'https://github.com/osfv/BraveDebloater/issues/new/choose'
    if ($Failed) {
        Write-Step "This run stopped with an error. If the error message does not say how to fix it, report it at $url with the command you ran and the full error."
    }
    else {
        Write-Step "Found a bug, or a Brave feature this misses? Report it at $url"
    }
}

function Get-ManifestMap {
    param([Parameter(Mandatory = $true)]$Object)

    $map = @{}
    foreach ($property in $Object.PSObject.Properties) {
        $map[$property.Name] = $property.Value
    }
    return $map
}

function Add-StringIfMissing {
    param(
        [Parameter(Mandatory = $true)]$List,
        [Parameter(Mandatory = $true)][string]$Value
    )

    if (-not $List.Contains($Value)) {
        [void]$List.Add($Value)
    }
}

function Remove-StringFromList {
    param(
        [Parameter(Mandatory = $true)]$List,
        [Parameter(Mandatory = $true)][string]$Value
    )

    while ($List.Remove($Value)) {
    }
}

function Get-FullFileSystemPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'Expected a non-empty filesystem path.'
    }

    $provider = $null
    $drive = $null
    try {
        $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path, [ref]$provider, [ref]$drive)
    }
    catch {
        return [System.IO.Path]::GetFullPath($Path)
    }
    if ($null -ne $provider -and $provider.Name -ne 'FileSystem') {
        throw "Path '$Path' must be a filesystem path. Choose a file or folder on disk."
    }
    return [System.IO.Path]::GetFullPath($resolved)
}

function Get-FileSystemPathComparison {
    if ([System.IO.Path]::DirectorySeparatorChar -eq [char]'\') {
        return [StringComparison]::OrdinalIgnoreCase
    }
    return [StringComparison]::Ordinal
}

function Resolve-FileSystemLinkPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    # Follows symlinks and junctions in every existing part of the path, so two spellings of one file
    # compare equal. Parts that do not exist yet are kept as written.
    $fullPath = Get-FullFileSystemPath -Path $Path
    [char[]]$separators = @([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    for ($hop = 0; $hop -lt 64; $hop++) {
        $current = [System.IO.Path]::GetPathRoot($fullPath)
        $parts = @($fullPath.Substring($current.Length).Split($separators, [StringSplitOptions]::RemoveEmptyEntries))
        $followedLink = $false
        for ($index = 0; $index -lt $parts.Count; $index++) {
            $parent = $current
            $current = [System.IO.Path]::Combine($parent, $parts[$index])
            $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
            if ($null -eq $item) {
                break
            }
            if (-not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                continue
            }
            $linkTarget = [string](@($item.Target) | Select-Object -First 1)
            if ([string]::IsNullOrWhiteSpace($linkTarget)) {
                continue
            }
            $remaining = @($parts | Select-Object -Skip ($index + 1))
            $fullPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($parent, $linkTarget))
            foreach ($part in $remaining) {
                $fullPath = [System.IO.Path]::Combine($fullPath, $part)
            }
            $followedLink = $true
            break
        }
        if (-not $followedLink) {
            break
        }
    }

    return $fullPath
}

function Test-PathIsUnderDirectory {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Directory,
        [switch]$RejectLinks
    )

    $fullPath = Get-FullFileSystemPath -Path $Path
    $fullDirectory = Get-FullFileSystemPath -Path $Directory
    $separator = [System.IO.Path]::DirectorySeparatorChar

    if (-not $fullDirectory.EndsWith([string]$separator, [StringComparison]::OrdinalIgnoreCase)) {
        $fullDirectory = "$fullDirectory$separator"
    }

    $comparison = Get-FileSystemPathComparison
    if (-not $fullPath.StartsWith($fullDirectory, $comparison)) { return $false }
    if ($RejectLinks) {
        # A link below the selected root can redirect a later copy or deletion outside it.
        while ($fullPath -and $fullPath.StartsWith($fullDirectory, $comparison)) {
            try {
                if ([System.IO.File]::GetAttributes($fullPath) -band [System.IO.FileAttributes]::ReparsePoint) { return $false }
            }
            catch [System.IO.FileNotFoundException] { }
            catch [System.IO.DirectoryNotFoundException] { }
            $fullPath = [System.IO.Path]::GetDirectoryName($fullPath)
        }
    }
    return $true
}

function Get-RequiredPropertyValue {
    param(
        [Parameter(Mandatory = $true)]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Context
    )

    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) {
        throw "$Context is missing required property '$Name'."
    }

    return ,$property.Value
}

function Get-Utf8FileContent {
    param([Parameter(Mandatory = $true)][string]$Path)

    # Windows PowerShell 5.1 reads files as ANSI by default, which mangles the UTF-8 that Brave
    # and this tool write. Always read policy, backup, and Preferences JSON as UTF-8.
    # Refuse malformed bytes instead of writing replacement characters into unrelated settings.
    return [System.IO.File]::ReadAllText((Get-FullFileSystemPath -Path $Path), [Text.UTF8Encoding]::new($true, $true))
}

function Get-ProfileBackupDirectory {
    param([Parameter(Mandatory = $true)][string]$BackupPath)

    # Profile Preferences copies live in a folder named after their backup JSON so runs never share files.
    $backupDirectory = Split-Path -Parent (Get-FullFileSystemPath -Path $BackupPath)
    $backupName = [System.IO.Path]::GetFileNameWithoutExtension($BackupPath)
    return (Join-Path (Join-Path $backupDirectory 'profile-files') $backupName)
}

function Test-JsonDateKindSupported {
    return (Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('DateKind')
}

function Test-JsonDatesMayChange {
    return (-not (Test-JsonDateKindSupported) -and $PSVersionTable.PSVersion.Major -ge 6)
}

function ConvertFrom-JsonText {
    param([Parameter(Mandatory = $true)][string]$Json)

    # PowerShell 7 parses ISO 8601 strings into DateTime values, and ConvertTo-Json then writes them
    # back in local time, so a rewrite would change unrelated values. -DateKind String (PowerShell 7.5+)
    # keeps them as the original text. Windows PowerShell 5.1 never converts them.
    $options = @{}
    if (Test-JsonDateKindSupported) {
        $options['DateKind'] = 'String'
    }
    return ($Json | ConvertFrom-Json @options)
}

function Test-JsonValueContainsDate {
    param($Value)

    $pending = New-Object System.Collections.Generic.Stack[object]
    $pending.Push($Value)
    while ($pending.Count -gt 0) {
        $current = $pending.Pop()
        if ($current -is [datetime] -or $current -is [datetimeoffset]) {
            return $true
        }
        if ($current -is [System.Management.Automation.PSCustomObject]) {
            foreach ($property in $current.PSObject.Properties) {
                $pending.Push($property.Value)
            }
        }
        elseif ($current -is [System.Collections.IList]) {
            foreach ($item in $current) {
                $pending.Push($item)
            }
        }
    }
    return $false
}

function Get-JsonFileContent {
    param([Parameter(Mandatory = $true)][string]$Path)

    $raw = Get-Utf8FileContent -Path $Path
    if ([string]::IsNullOrWhiteSpace($raw)) {
        throw "The file is empty: $Path"
    }

    # Manifests and backups are objects. A singleton array would otherwise unwrap to its first item.
    if (-not $raw.TrimStart().StartsWith('{')) { throw "Expected a JSON object in '$Path'." }
    return (ConvertFrom-JsonText -Json $raw)
}

function Initialize-UnixFileWriter {
    if (-not ('BraveDebloater.UnixFileWriter' -as [type])) {
        Add-Type -LiteralPath (Join-Path $PSScriptRoot 'UnixFileWriter.cs') -ErrorAction Stop
    }
}

function Assert-UnixProfileWriteRoot {
    param([string]$Root)

    if ([IO.Path]::DirectorySeparatorChar -ne '/' -or -not $Root -or -not (Test-IsAdministrator)) { return }
    $path = Get-FullFileSystemPath $Root
    if (-not [IO.Directory]::Exists($path)) { return }
    Initialize-UnixFileWriter
    try { [BraveDebloater.UnixFileWriter]::CheckProfileRoot($path) }
    catch { throw "Cannot use the profile root '$path' for an elevated write. Pass its real directory with -ProfileRoot. No policies or profiles were changed. $($_.Exception.GetBaseException().Message)" }
}

function Set-TextFileContent {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content,
        [System.Text.Encoding]$Encoding = $null,
        [string]$ProfileRoot
    )

    # Brave and most policy readers expect UTF-8 without a byte order mark. Windows PowerShell 5.1
    # `Set-Content -Encoding UTF8` writes a BOM, so write the bytes directly instead.
    if ($null -eq $Encoding) {
        $Encoding = New-Object System.Text.UTF8Encoding($false)
    }

    $fullPath = Get-FullFileSystemPath -Path $Path
    $directory = Split-Path -Parent $fullPath
    if ([System.IO.Path]::DirectorySeparatorChar -eq '/') {
        Initialize-UnixFileWriter
        if ($ProfileRoot) { $ProfileRoot = Get-FullFileSystemPath $ProfileRoot }
        [BraveDebloater.UnixFileWriter]::Write($fullPath, $ProfileRoot, $Content, $Encoding)
        return
    }

    if (-not $ProfileRoot) { New-DirectoryLiteral -Path $directory }
    $tempPath = Join-Path $directory ('.{0}.tmp' -f [guid]::NewGuid().ToString('N'))
    try {
        [System.IO.File]::WriteAllText($tempPath, $Content, $Encoding)
        Move-FileLiteral -SourcePath $tempPath -DestinationPath $fullPath
    }
    finally {
        if ([System.IO.File]::Exists($tempPath)) {
            [System.IO.File]::Delete($tempPath)
        }
    }
}

function Move-FileLiteral {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestinationPath
    )

    # Move-Item/Copy-Item treat -Destination as a wildcard pattern on Windows PowerShell 5.1, so a
    # profile path containing '[' or ']' could land somewhere else. .NET file APIs are always literal.
    # File.Replace keeps the swap atomic on the same volume; fall back to an overwrite copy elsewhere.
    if ([System.IO.File]::Exists($DestinationPath)) {
        try {
            [System.IO.File]::Replace($SourcePath, $DestinationPath, [NullString]::Value)
            return
        }
        catch {
            [System.IO.File]::Copy($SourcePath, $DestinationPath, $true)
            [System.IO.File]::Delete($SourcePath)
            return
        }
    }

    [System.IO.File]::Move($SourcePath, $DestinationPath)
}

function Copy-FileLiteral {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestinationPath
    )

    $fullDestination = Get-FullFileSystemPath -Path $DestinationPath
    New-DirectoryLiteral -Path (Split-Path -Parent $fullDestination)
    [System.IO.File]::Copy((Get-FullFileSystemPath -Path $SourcePath), $fullDestination, $true)
}

function New-DirectoryLiteral {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return
    }

    $fullPath = Get-FullFileSystemPath -Path $Path
    if (-not [System.IO.Directory]::Exists($fullPath)) {
        [System.IO.Directory]::CreateDirectory($fullPath) | Out-Null
    }
}

function Assert-JsonSerializationDepth {
    param($Value, [int]$Depth)

    # ConvertTo-Json silently stringifies deeper containers on Windows PowerShell 5.1.
    # Refuse that lossy conversion before any file is opened for writing.
    $pending = New-Object System.Collections.Generic.Stack[object]
    $pending.Push(@{ Value = $Value; Level = 0 })
    while ($pending.Count -gt 0) {
        $entry = $pending.Pop()
        $current = $entry.Value
        if ($current -isnot [System.Collections.IDictionary] -and $current -isnot [System.Collections.IList] -and $current -isnot [System.Management.Automation.PSCustomObject]) {
            continue
        }
        if ($entry.Level -gt $Depth) {
            throw "JSON nesting exceeds the supported depth of $Depth. The file was not changed."
        }
        if ($current -is [System.Collections.IDictionary]) {
            foreach ($child in $current.Values) {
                $pending.Push(@{ Value = $child; Level = ($entry.Level + 1) })
            }
        }
        elseif ($current -is [System.Collections.IList]) {
            foreach ($child in $current) {
                $pending.Push(@{ Value = $child; Level = ($entry.Level + 1) })
            }
        }
        else {
            foreach ($property in $current.PSObject.Properties) {
                $pending.Push(@{ Value = $property.Value; Level = ($entry.Level + 1) })
            }
        }
    }
}

function Set-JsonFileContent {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Object,
        [int]$Depth = 20,
        [string]$ProfileRoot
    )

    Assert-JsonSerializationDepth -Value $Object -Depth $Depth
    $json = ConvertTo-Json -InputObject $Object -Depth $Depth
    Set-TextFileContent -Path $Path -Content ($json + [Environment]::NewLine) -ProfileRoot $ProfileRoot
}

function Get-BraveProcess {
    # Windows and Linux run Brave as `brave`; macOS runs it as `Brave Browser`, `Brave Browser Beta`,
    # or `Brave Browser Nightly`. Check every name so profile writes are never attempted while Brave is open.
    return @(Get-Process -Name 'brave', 'Brave Browser*' -ErrorAction SilentlyContinue)
}

function Test-BraveRunning {
    return (@(Get-BraveProcess).Count -gt 0)
}

function Test-BraveUsingProfileRoot {
    param([string]$Root)

    if (-not (Test-BraveRunning)) {
        return $false
    }
    if ([string]::IsNullOrWhiteSpace($Root)) {
        return $true
    }
    try {
        # .NET resolves a relative path against the process directory, which Set-Location does not
        # change, so the lock would be looked up in another folder than the one cleanup writes to.
        $fullRoot = Get-FullFileSystemPath -Path $Root
        if (-not [System.IO.Directory]::Exists($fullRoot)) {
            return $false
        }
        $platformName = Resolve-PlatformName -Name 'Auto'
        $lockName = if ($platformName -eq 'Windows') { 'lockfile' } else { 'SingletonLock' }
        # Linux volumes are case-sensitive. Windows and macOS volumes ignore case by default.
        $comparison = if ($platformName -eq 'Linux') { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
        foreach ($entry in [System.IO.Directory]::GetFileSystemEntries($fullRoot)) {
            if ([string]::Equals([System.IO.Path]::GetFileName($entry), $lockName, $comparison)) {
                return $true
            }
        }
        $rootPath = (Resolve-FileSystemLinkPath -Path $fullRoot).TrimEnd('\', '/')
        foreach ($channel in @('Stable', 'Beta', 'Nightly')) {
            $defaultRoot = Get-DefaultProfileRoot -PlatformName $platformName -Channel $channel
            if (-not [string]::IsNullOrWhiteSpace($defaultRoot) -and [string]::Equals($rootPath, (Resolve-FileSystemLinkPath -Path $defaultRoot).TrimEnd('\', '/'), $comparison)) {
                return $true
            }
        }
    }
    catch {
        return $true
    }
    return $false
}
