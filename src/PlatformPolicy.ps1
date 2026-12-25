#requires -Version 5.1

function Test-IsAdministrator {
    $isWindowsVariable = Get-Variable -Name IsWindows -Scope Global -ErrorAction SilentlyContinue
    if ($isWindowsVariable -and -not $IsWindows) {
        return ([System.Environment]::UserName -eq 'root')
    }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Resolve-PlatformName {
    param([string]$Name)

    if ($Name -ne 'Auto') {
        return $Name
    }
    if ((Get-Variable -Name IsMacOS -Scope Global -ErrorAction SilentlyContinue) -and $IsMacOS) {
        return 'macOS'
    }
    if ((Get-Variable -Name IsLinux -Scope Global -ErrorAction SilentlyContinue) -and $IsLinux) {
        return 'Linux'
    }
    return 'Windows'
}

function Get-PasswdEntry {
    param([Parameter(Mandatory = $true)][string]$UserId)

    # getent also answers for directory accounts (LDAP, SSSD) that /etc/passwd does not list. It runs
    # from its system path only: under sudo, PATH may still be the one of the user who ran sudo.
    $entry = ''
    $getent = @('/usr/bin/getent', '/bin/getent') | Where-Object { [System.IO.File]::Exists($_) } | Select-Object -First 1
    if ($getent) {
        $entry = [string](@(& $getent passwd $UserId 2>$null) | Select-Object -First 1)
        $global:LASTEXITCODE = 0
    }
    if ([string]::IsNullOrWhiteSpace($entry) -and [System.IO.File]::Exists('/etc/passwd')) {
        $entry = [string](@([System.IO.File]::ReadAllLines('/etc/passwd')) | Where-Object { $_ -match "^[^:]*:[^:]*:$($UserId):" } | Select-Object -First 1)
    }
    return $entry
}

function Get-SudoUserHome {
    # sudo runs the script as root, and on most Linux systems it also sets HOME to root's folder.
    # The Brave profile to clean belongs to the user who ran sudo. Returns that user's home folder,
    # or '' when this is not a sudo session. SUDO_UID finds the account whatever its name looks like
    # (a directory account can be DOMAIN\alice).
    $userId = [string]$env:SUDO_UID
    if ($userId -notmatch '\A[1-9][0-9]*\z' -or -not (Test-IsAdministrator)) {
        return ''
    }
    $fields = @((Get-PasswdEntry -UserId $userId).Split(':'))
    if ($fields.Count -ge 6 -and $fields[2] -ceq $userId -and $fields[5].StartsWith('/')) {
        return $fields[5]
    }
    return ''
}

function Get-SudoProfileRootNote {
    param(
        [string]$PlatformName,
        [string]$ProfileRoot
    )

    # Says whose profile a sudo run picked, or '' when the default root does not come from sudo.
    $userHome = if ($PlatformName -eq 'Linux') { Get-SudoUserHome } else { '' }
    if ([string]::IsNullOrWhiteSpace($userHome) -or [string]::IsNullOrWhiteSpace($ProfileRoot) -or -not (Test-PathIsUnderDirectory -Path $ProfileRoot -Directory $userHome)) {
        return ''
    }
    return "Profile root: $ProfileRoot, the Brave profile of '$($env:SUDO_USER)', who ran sudo. Pass -ProfileRoot to pick another folder."
}

function Get-DefaultProfileRoot {
    param(
        [string]$PlatformName,
        [ValidateSet('Stable', 'Beta', 'Nightly')]
        [string]$Channel = 'Stable'
    )

    $suffix = switch ($Channel) {
        'Beta' { '-Beta' }
        'Nightly' { '-Nightly' }
        default { '' }
    }
    $browserDirectory = "Brave-Browser$suffix"

    # A forced -Platform on another OS (for example exporting Windows policies from Linux) has no
    # matching base directory. Return '' so profile cleanup is skipped instead of failing on Join-Path.
    switch ($PlatformName) {
        'Windows' {
            if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) { return '' }
            return (Join-Path $env:LOCALAPPDATA "BraveSoftware\$browserDirectory\User Data")
        }
        'macOS' {
            if ([string]::IsNullOrWhiteSpace($HOME)) { return '' }
            return (Join-Path $HOME "Library/Application Support/BraveSoftware/$browserDirectory")
        }
        'Linux' {
            # Brave follows the XDG base directory spec: an absolute XDG_CONFIG_HOME replaces ~/.config.
            $configHome = [string]$env:XDG_CONFIG_HOME
            if ($configHome.StartsWith('/')) {
                return (Join-Path $configHome "BraveSoftware/$browserDirectory")
            }
            $userHome = Get-SudoUserHome
            if ([string]::IsNullOrWhiteSpace($userHome)) { $userHome = $HOME }
            if ([string]::IsNullOrWhiteSpace($userHome)) { return '' }
            return (Join-Path $userHome ".config/BraveSoftware/$browserDirectory")
        }
        default { return '' }
    }
}

function Assert-UserSid {
    param([Parameter(Mandatory = $true)][string]$UserSid)

    if ($UserSid -cnotmatch '^S-1-(?:0|[1-9][0-9]*)(?:-(?:0|[1-9][0-9]*)){1,15}$') {
        throw "Invalid user SID '$UserSid'. Supply a Windows SID such as S-1-5-21-1000-1000-1000-1001."
    }

    $parts = $UserSid.Split('-')
    $identifierAuthority = [uint64]0
    if (-not [uint64]::TryParse($parts[2], [ref]$identifierAuthority) -or $identifierAuthority -gt 281474976710655) {
        throw "Invalid user SID '$UserSid'. The SID identifier authority is out of range."
    }

    for ($index = 3; $index -lt $parts.Count; $index++) {
        $subAuthority = [uint32]0
        if (-not [uint32]::TryParse($parts[$index], [ref]$subAuthority)) {
            throw "Invalid user SID '$UserSid'. SID sub-authorities must be 32-bit unsigned integers."
        }
    }
}

function Get-RegistryPolicyPath {
    param(
        [string]$ScopeName,
        [string]$UserSid
    )

    if (-not [string]::IsNullOrWhiteSpace($UserSid)) {
        Assert-UserSid -UserSid $UserSid
        return "Registry::HKEY_USERS\$UserSid\Software\Policies\BraveSoftware\Brave"
    }

    if ($ScopeName -eq 'LocalMachine') {
        return 'Registry::HKEY_LOCAL_MACHINE\Software\Policies\BraveSoftware\Brave'
    }

    return 'Registry::HKEY_CURRENT_USER\Software\Policies\BraveSoftware\Brave'
}

function Get-RegistryBasePath {
    param(
        [string]$ScopeName,
        [string]$UserSid,
        [switch]$Apply,
        [switch]$ReadOnly
    )

    if (-not [string]::IsNullOrWhiteSpace($UserSid)) {
        if ($ScopeName -ne 'CurrentUser') {
            throw '-UserSid cannot be combined with -Scope LocalMachine. A target user SID selects that user policy hive directly.'
        }
        if ($Apply -and -not $ReadOnly -and -not (Test-IsAdministrator)) {
            throw 'Applying policies for -UserSid needs an elevated PowerShell session. Reopen PowerShell as administrator, then rerun the command.'
        }
        if ($Apply -and -not $ReadOnly) {
            $userHivePath = "Registry::HKEY_USERS\$UserSid"
            if (-not (Test-Path -LiteralPath $userHivePath)) {
                throw "The registry hive for user SID '$UserSid' is not loaded. Sign in that user, then rerun the elevated command."
            }
        }
    }

    if ($Apply -and $ScopeName -eq 'LocalMachine' -and -not $ReadOnly) {
        if (-not (Test-IsAdministrator)) {
            throw 'LocalMachine scope needs an elevated PowerShell session. Use -Scope CurrentUser, or reopen PowerShell as administrator/root and run the command again.'
        }
    }

    return (Get-RegistryPolicyPath -ScopeName $ScopeName -UserSid $UserSid)
}

function Get-CurrentUserPolicyWriteHint {
    param([Parameter(Mandatory = $true)]$Target)

    if ($Target.Kind -ne 'Registry' -or $Target.Path -ne (Get-RegistryPolicyPath -ScopeName CurrentUser) -or
        (Resolve-PlatformName -Name Auto) -ne 'Windows') { return '' }

    # Request a handle without creating a key or writing a test value. If the Brave key
    # is missing, Windows checks creation rights on the nearest existing parent.
    $path = $Target.Path.Substring('Registry::HKEY_CURRENT_USER\'.Length)
    $right = [System.Security.AccessControl.RegistryRights]::SetValue
    $hive = $null
    try {
        $hive = Get-Item -LiteralPath 'Registry::HKEY_CURRENT_USER' -ErrorAction Stop
        while ($true) {
            $key = $hive.OpenSubKey($path, [Microsoft.Win32.RegistryKeyPermissionCheck]::Default, $right)
            if ($null -ne $key) {
                $key.Dispose()
                return ''
            }
            # An empty subkey opens the hive itself when even Software is missing.
            if (-not $path) { return 'Could not open HKEY_CURRENT_USER. Check that the user profile is loaded before retrying.' }
            $right = [System.Security.AccessControl.RegistryRights]::CreateSubKey
            $path = [IO.Path]::GetDirectoryName($path)
        }
    }
    catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -isnot [System.Security.SecurityException] -and $cause -isnot [System.UnauthorizedAccessException]) { throw }
        $location = if ($path) { "HKCU\$path" } else { 'HKEY_CURRENT_USER' }
        return "Windows denied write access to $location. Run whoami /user in the target account. Ask an administrator to rerun the command with -UserSid and that SID while the user stays signed in."
    }
    finally { if ($null -ne $hive) { $hive.Dispose() } }
}

function Get-MacOSPolicyDomain {
    param([ValidateSet('Stable', 'Beta', 'Nightly')][string[]]$Channel = @('Stable', 'Beta', 'Nightly'))

    foreach ($name in $Channel) {
        if ($name -eq 'Stable') { 'com.brave.Browser' }
        else { 'com.brave.Browser.' + $name.ToLowerInvariant() }
    }
}

function Get-PolicyTarget {
    param(
        [string]$PlatformName,
        [string]$ScopeName,
        [string]$OverridePath,
        [string]$UserSid,
        [switch]$Apply,
        [switch]$ReadOnly,
        [ValidateSet('Stable', 'Beta', 'Nightly')][string]$Channel = 'Stable'
    )

    switch ($PlatformName) {
        'Windows' {
            return [pscustomobject]@{ Platform = $PlatformName; Kind = 'Registry'; Path = (Get-RegistryBasePath -ScopeName $ScopeName -UserSid $UserSid -Apply:$Apply -ReadOnly:$ReadOnly) }
        }
        'Linux' {
            # Record the full path so backups and restores match regardless of the working directory.
            $path = if ([string]::IsNullOrWhiteSpace($OverridePath)) { '/etc/brave/policies/managed/BraveDebloater.json' } else { Get-FullFileSystemPath -Path $OverridePath }
            if ($Apply -and -not $ReadOnly -and [string]::IsNullOrWhiteSpace($OverridePath) -and -not (Test-IsAdministrator)) {
                throw "Linux managed policies are written to '$path' and need root. Rerun the command with sudo, or use -PolicyPath to write a test file somewhere you can access."
            }
            $path = Resolve-LinuxPolicyPath -Path $path -ReadOnly:$ReadOnly
            return [pscustomobject]@{ Platform = $PlatformName; Kind = 'JsonFile'; Path = $path }
        }
        'macOS' {
            $domain = Get-MacOSPolicyDomain -Channel $Channel
            if ($ScopeName -eq 'LocalMachine') {
                $path = if ([string]::IsNullOrWhiteSpace($OverridePath)) { "/Library/Managed Preferences/$domain.plist" } else { Get-FullFileSystemPath -Path $OverridePath }
                if ($Apply -and -not $ReadOnly -and (Test-MacOSManagedPreferencesPath -Path $path)) {
                    throw (Get-MacOSManagedPolicyMessage -Path $path)
                }
                return [pscustomobject]@{ Platform = $PlatformName; Kind = 'MacOSPlist'; Path = $path; Domain = $domain }
            }
            return [pscustomobject]@{ Platform = $PlatformName; Kind = 'MacOSDefaults'; Path = $domain; Domain = $domain }
        }
        default {
            return [pscustomobject]@{ Platform = $PlatformName; Kind = 'MobileMDM'; Path = 'MDM profile' }
        }
    }
}

function Get-EffectiveScopeName {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [string]$ScopeName
    )

    # Brave on Linux reads one set of policy files for every user, as mandatory policies. It has no
    # per-user location, so a JSON file target is machine-wide whatever -Scope says.
    if ($Target.Kind -eq 'JsonFile') {
        return 'LocalMachine'
    }
    return $ScopeName
}

function Test-MacOSManagedPreferencesPath {
    param([string]$Path)

    return ([string]$Path).StartsWith('/Library/Managed Preferences/', [StringComparison]::OrdinalIgnoreCase)
}

function Get-MacOSManagedPolicyMessage {
    param(
        [string]$Path,
        [switch]$Restore
    )

    if ($Restore) {
        return "This backup targets $Path, which macOS only fills from a configuration profile, so it was not restored and nothing was changed. To undo machine-wide BraveDebloater policies, remove the profile for the matching Brave channel in System Settings > General > Device Management."
    }
    return "macOS only keeps machine-wide Brave policies from a configuration profile, so nothing was written to $Path. Rerun the same command without -Apply and add -ExportPolicyPath ./brave.mobileconfig, then open that file and install it in System Settings > General > Device Management. $(Get-ConfigurationProfileReplaceNote)"
}

function Get-MacOSUserProfilePolicyPath {
    param([ValidateSet('Stable', 'Beta', 'Nightly')][string]$Channel = 'Stable')
    # A User-level configuration profile fills a per-user folder instead of the machine-wide plist.
    # Under sudo, report the account that ran sudo, not root.
    $userName = if (-not [string]::IsNullOrWhiteSpace($env:SUDO_USER)) { $env:SUDO_USER } else { [Environment]::UserName }
    return "/Library/Managed Preferences/$userName/$(Get-MacOSPolicyDomain -Channel $Channel).plist"
}

function Get-ConfigurationProfileReplaceNote {
    return 'Installing it replaces the BraveDebloater profile for this channel, so export every policy you want in one command.'
}

function Get-BravePolicyFileLocation {
    # Folders Brave loads live policy from on this host, whatever -Platform or -PolicyPath says:
    # every file in its Linux policy folders, and these plist names on macOS. None on Windows,
    # where Brave reads the registry.
    $locations = New-Object System.Collections.Generic.List[object]
    if ([System.IO.Path]::DirectorySeparatorChar -ne [char]'/') {
        return $locations.ToArray()
    }
    if ((Get-Variable -Name IsMacOS -Scope Global -ErrorAction SilentlyContinue) -and $IsMacOS) {
        [void]$locations.Add(@{ Directory = '/Library/Managed Preferences'; Leaf = 'com.brave.Browser*.plist' })
        if (-not [string]::IsNullOrWhiteSpace($HOME)) {
            [void]$locations.Add(@{ Directory = (Join-Path $HOME 'Library/Preferences'); Leaf = 'com.brave.Browser*.plist' })
        }
        return $locations.ToArray()
    }
    foreach ($directory in @('/etc/brave/policies', '/etc/brave/policies/managed', '/etc/brave/policies/recommended')) {
        [void]$locations.Add(@{ Directory = $directory; Leaf = '*' })
    }
    return $locations.ToArray()
}

function Get-PolicyOutputPathConflict {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Target,
        [object[]]$PolicyLocations = @(Get-BravePolicyFileLocation)
    )

    # Exports and reports write their file directly, never through the policy backup. Returns why
    # $Path would replace a file Brave reads its policies from, or '' when it is safe to write.
    $isUnixHost = [System.IO.Path]::DirectorySeparatorChar -eq [char]'/'
    $isMacHost = [bool]((Get-Variable -Name IsMacOS -Scope Global -ErrorAction SilentlyContinue) -and $IsMacOS)
    # Windows and macOS volumes ignore case by default, so 'Policy.json' and 'policy.json' are one file there.
    $comparison = if ($isUnixHost -and -not $isMacHost) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    $separator = [string][System.IO.Path]::DirectorySeparatorChar
    $outputPath = Resolve-FileSystemLinkPath -Path $Path

    $targetFiles = New-Object System.Collections.Generic.List[string]
    if ($Target.Kind -in @('JsonFile', 'MacOSPlist')) {
        [void]$targetFiles.Add([string]$Target.Path)
    }
    elseif ($Target.Kind -eq 'MacOSDefaults' -and -not [string]::IsNullOrWhiteSpace($HOME)) {
        [void]$targetFiles.Add((Join-Path $HOME "Library/Preferences/$($Target.Path).plist"))
    }
    foreach ($targetFile in $targetFiles) {
        if ([string]::Equals($outputPath, (Resolve-FileSystemLinkPath -Path $targetFile), $comparison)) {
            return "is the Brave policy file this command targets ($targetFile)"
        }
    }

    # A policy folder, or an entry in it, can be a symlink. The path as written and its link-resolved
    # form are both checked against each folder as written and link-resolved, and against the files
    # the folder's own symlinks point to, so neither direction hides a live policy file.
    $outputPaths = @((Get-FullFileSystemPath -Path $Path), $outputPath)
    foreach ($location in @($PolicyLocations)) {
        foreach ($folder in @((Get-FullFileSystemPath -Path $location.Directory), (Resolve-FileSystemLinkPath -Path $location.Directory))) {
            $folderPath = $folder.TrimEnd($separator) + $separator
            foreach ($candidate in $outputPaths) {
                if ($candidate.StartsWith($folderPath, $comparison) -and [System.IO.Path]::GetFileName($candidate) -like $location.Leaf) {
                    return "is inside $($location.Directory), where Brave reads its policies"
                }
            }
        }
        $links = @(Get-ChildItem -LiteralPath $location.Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like $location.Leaf -and ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) })
        foreach ($link in $links) {
            $linkedPath = Resolve-FileSystemLinkPath -Path $link.FullName
            if ([string]::Equals($outputPath, $linkedPath, $comparison) -or $outputPath.StartsWith($linkedPath.TrimEnd($separator) + $separator, $comparison)) {
                return "is linked from $($location.Directory), where Brave reads its policies"
            }
        }
    }

    return ''
}

function Assert-PolicyOutputPath {
    param(
        [Parameter(Mandatory = $true)][string]$ParameterName,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Target
    )

    $conflict = Get-PolicyOutputPathConflict -Path $Path -Target $Target
    if (-not [string]::IsNullOrEmpty($conflict)) {
        throw "-$ParameterName '$Path' $conflict. Writing it would replace Brave policies without a backup. Choose a file somewhere else. No changes were made."
    }
}

function Assert-LinuxPolicyWritePath {
    param([Parameter(Mandatory = $true)][string]$Path)

    if ([IO.Path]::DirectorySeparatorChar -eq '/' -and -not $IsMacOS -and -not (Test-PathIsUnderDirectory -Path $Path -Directory '/' -RejectLinks)) {
        throw "The policy path '$Path' contains a link. Inspect its destination and pass the real file with -PolicyPath."
    }
}

function Resolve-LinuxPolicyPath {
    param([Parameter(Mandatory = $true)][string]$Path, [switch]$ReadOnly, [switch]$ConfirmDestination)

    if ([IO.Path]::DirectorySeparatorChar -ne '/' -or $IsMacOS) { return $Path }
    if ($Path -ceq '/etc/brave/policies/managed/BraveDebloater.json' -and -not $ConfirmDestination) {
        # A restore authorizes this exact system path without an explicit -PolicyPath.
        if (-not $ReadOnly) { Assert-LinuxPolicyWritePath -Path $Path }
        return $Path
    }

    # Pin a custom policy file for the whole run, including its backup. -m also supports a new file.
    $resolved = @(& /usr/bin/realpath -m -- $Path)
    if ($LASTEXITCODE -ne 0 -or $resolved.Count -ne 1) {
        throw "Could not resolve Linux policy file '$Path'. Pass its real file with -PolicyPath."
    }
    Assert-LinuxPolicyWritePath -Path $resolved[0]
    return $resolved[0]
}

function Get-ManagedPolicyJson {
    param([Parameter(Mandatory = $true)][string]$Path, [string[]]$PolicyNames = @())

    # An empty managed policy file is treated as "no policies" instead of a parse failure so the
    # first apply on a machine with a placeholder file still succeeds.
    $raw = Get-Utf8FileContent -Path $Path
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return [pscustomobject]@{}
    }

    $json = ConvertFrom-JsonText -Json $raw
    # ConvertFrom-Json can unwrap an array containing a single object.
    if ($json -isnot [System.Management.Automation.PSCustomObject] -or -not $raw.TrimStart().StartsWith('{')) {
        throw "Managed policy file $Path does not contain a JSON object. Fix or remove the file, then rerun the command."
    }

    # PowerShell cannot keep two properties differing only in case. Brave treats them as distinct.
    foreach ($name in $PolicyNames) {
        $property = $json.PSObject.Properties[$name]
        if ($null -ne $property -and $property.Name -cne $name) {
            throw "Policy '$($property.Name)' in '$Path' conflicts with '$name'. Correct the capitalization before retrying."
        }
    }
    return $json
}

function Get-ManagedPolicyJsonForWrite {
    param([Parameter(Mandatory = $true)][string]$Path, [string[]]$PolicyNames = @())

    # Every write re-serializes the whole file, so dates that this PowerShell cannot keep as text would
    # change in unrelated policies. Stop before the first write instead.
    $json = Get-ManagedPolicyJson -Path $Path -PolicyNames $PolicyNames
    if ((Test-JsonDatesMayChange) -and (Test-JsonValueContainsDate -Value $json)) {
        throw "Managed policy file $Path contains date values that PowerShell $($PSVersionTable.PSVersion) would rewrite, so it was not changed. Rerun with PowerShell 7.5 or newer, or Windows PowerShell 5.1."
    }
    return $json
}

function Grant-ManagedPolicyReadAccess {
    param([Parameter(Mandatory = $true)][string]$Path)

    # Brave reads its managed policy folder as the signed-in user. Under a restrictive root umask (027 or
    # 077) the file and the folders created for it would be unreadable to Brave, and the policies would
    # silently not apply. Covers the file and the brave/policies/managed folders above it.
    if ([System.IO.Path]::DirectorySeparatorChar -ne '/') {
        return
    }

    & /bin/chmod go+r $Path
    if ($LASTEXITCODE -ne 0) { throw "Could not grant Brave read access to policy file '$Path'." }

    $directory = Split-Path -Parent $Path
    for ($level = 0; $level -lt 3 -and -not [string]::IsNullOrWhiteSpace($directory); $level++) {
        & /bin/chmod go+rx $directory
        if ($LASTEXITCODE -ne 0) { throw "Could not grant Brave access to policy directory '$directory'." }
        $directory = Split-Path -Parent $directory
    }
}

function Set-ManagedPolicyJsonContent {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Json
    )

    Set-JsonFileContent -Path $Path -Object $Json -Depth 100
    # A -PolicyPath file belongs to the user who chose it; only the system location must stay readable.
    if ($Path -ceq '/etc/brave/policies/managed/BraveDebloater.json') {
        Grant-ManagedPolicyReadAccess -Path $Path
    }
}

function Get-ManagedPolicyValueKind {
    param($Value)

    # Managed JSON and plist values have no registry kind, so derive the closest match from the
    # value type. Structured values use a separate kind restricted to Json policies by restore validation.
    if ($Value -is [bool] -or $Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte]) {
        return 'DWord'
    }
    if ($Value -is [string]) {
        return 'String'
    }
    if ($Value -is [System.Collections.IList] -or $Value -is [System.Management.Automation.PSCustomObject]) {
        return 'Json'
    }
    return 'Unsupported'
}

function Test-ManagedPolicyPath {
    param([string]$Path)

    # A managed policy file target must be a filesystem path, not a registry key or a defaults domain.
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }
    if ($Path -like 'Registry::*' -or $Path -like 'HKEY_*' -or $Path -like 'HK??:*') {
        return $false
    }
    return ($Path -notin (Get-MacOSPolicyDomain))
}

function Get-PolicyTargetElevationHint {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [string]$ScopeName,
        [string]$UserSid,
        [string]$OverridePath
    )

    # Called for previews only. Says up front whether the matching -Apply run will need elevation,
    # so users are not surprised after reviewing a dry-run in an unelevated session.
    if ($Target.Kind -eq 'MacOSPlist' -and (Test-MacOSManagedPreferencesPath -Path $Target.Path)) {
        return "-Apply cannot write $($Target.Path). macOS only keeps machine-wide policies from a configuration profile. Add -ExportPolicyPath ./brave.mobileconfig to this preview, then open that file and install it in System Settings > General > Device Management. $(Get-ConfigurationProfileReplaceNote)"
    }
    if (Test-IsAdministrator) {
        return ''
    }

    switch ($Target.Kind) {
        'Registry' {
            if (-not [string]::IsNullOrWhiteSpace($UserSid)) {
                return 'Applying for -UserSid needs an elevated PowerShell session. Reopen PowerShell as administrator before adding -Apply.'
            }
            if ($ScopeName -eq 'LocalMachine') {
                return 'Applying LocalMachine scope needs an elevated PowerShell session. Reopen PowerShell as administrator before adding -Apply.'
            }
        }
        'JsonFile' {
            if ([string]::IsNullOrWhiteSpace($OverridePath)) {
                return "Applying to $($Target.Path) needs root. Rerun with sudo before adding -Apply."
            }
        }
    }

    return ''
}

function Get-PolicyValue {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if ($Target.Kind -eq 'Registry') {
        if (Test-Path -LiteralPath $Target.Path) {
            try {
                $key = Get-Item -LiteralPath $Target.Path
                $value = $key.GetValue($Name, $null)
                if ($null -ne $value) {
                    return [pscustomobject]@{ Exists = $true; Value = $value; Kind = $key.GetValueKind($Name).ToString(); ReadError = $false }
                }
            }
            catch {
                # An unreadable value must never be backed up as absent.
                return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $true; ErrorMessage = $_.Exception.Message }
            }
        }
        return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $false }
    }

    if ($Target.Kind -eq 'JsonFile') {
        if (Test-Path -LiteralPath $Target.Path) {
            try {
                $json = Get-ManagedPolicyJson -Path $Target.Path -PolicyNames $Name
                $property = $json.PSObject.Properties[$Name]
                if ($null -ne $property) {
                    return [pscustomobject]@{ Exists = $true; Value = $property.Value; Kind = (Get-ManagedPolicyValueKind -Value $property.Value); ReadError = $false }
                }
            }
            catch {
                # Previews can report an unreadable file; a backup must stop before any policy write.
                return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $true; ErrorMessage = $_.Exception.Message }
            }
        }
        return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $false }
    }

    if ($Target.Kind -eq 'MacOSDefaults') {
        # Back up only the signed-in user's stored override. A managed profile can supply the effective value.
        $userPlist = Join-Path $HOME "Library/Preferences/$($Target.Path).plist"
        $Target = [pscustomobject]@{ Kind = 'MacOSPlist'; Path = $userPlist }
    }

    if ($Target.Kind -eq 'MacOSPlist') {
        if (-not (Test-Path -LiteralPath '/usr/bin/plutil')) {
            return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $true; ErrorMessage = 'The macOS plist reader /usr/bin/plutil is unavailable on this host.' }
        }
        if (-not (Test-Path -LiteralPath $Target.Path)) {
            return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $false }
        }

        try {
            $PSNativeCommandUseErrorActionPreference = $false
            $xmlText = @(& /usr/bin/plutil -convert xml1 -o - -- $Target.Path 2>&1)
            if ($LASTEXITCODE -ne 0) { throw "Could not read $($Target.Path): $(($xmlText -join ' ').Trim())" }
            $value = ConvertFrom-PlistXml -Text ($xmlText -join "`n") -Key $Name
            if ($null -eq $value) {
                return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $false }
            }
        }
        catch {
            $global:LASTEXITCODE = 0
            return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $true; ErrorMessage = $_.Exception.Message }
        }
        if ($value -is [bool]) {
            return [pscustomobject]@{ Exists = $true; Value = $value; Kind = 'DWord'; ReadError = $false }
        }
        if ($value -is [int] -or $value -is [long]) {
            return [pscustomobject]@{ Exists = $true; Value = $value; Kind = 'DWord'; ReadError = $false }
        }
        if ($value -is [string]) {
            return [pscustomobject]@{ Exists = $true; Value = $value; Kind = 'String'; ReadError = $false }
        }
        return [pscustomobject]@{ Exists = $true; Value = $value; Kind = 'Json'; ReadError = $false }
    }

    return [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null; ReadError = $false }
}

function Get-PresentPolicyNames {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [string[]]$PolicyNames
    )

    $present = New-Object System.Collections.Generic.List[string]
    $hadReadError = $false
    $readErrorMessage = ''
    foreach ($policyName in @($PolicyNames)) {
        if ([string]::IsNullOrWhiteSpace([string]$policyName)) {
            continue
        }

        try {
            $value = Get-PolicyValue -Target $Target -Name $policyName
            if ($value.ReadError) {
                $hadReadError = $true
                $readErrorMessage = Get-PolicyValueErrorMessage -Value $value
                continue
            }
            if ($value.Exists) {
                [void]$present.Add($policyName)
            }
        }
        catch {
            $hadReadError = $true
            $readErrorMessage = $_.Exception.Message
        }
    }

    if ($hadReadError) {
        $detail = if ([string]::IsNullOrWhiteSpace($readErrorMessage)) { '' } else { ": $($readErrorMessage.TrimEnd('.'))" }
        throw "Could not read existing policies at '$($Target.Path)'$detail."
    }

    return $present.ToArray()
}

function Get-PolicyValueErrorMessage {
    param([Parameter(Mandatory = $true)]$Value)

    $property = $Value.PSObject.Properties['ErrorMessage']
    if ($null -eq $property) {
        return ''
    }
    return [string]$property.Value
}

function Get-PolicyValueMap {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [string[]]$PolicyNames
    )

    # Best-effort read of the current values for preview annotations. Returns $null when the
    # target cannot be read at all so callers can silently skip the annotations.
    $map = @{}
    try {
        foreach ($policyName in @($PolicyNames)) {
            $value = Get-PolicyValue -Target $Target -Name $policyName
            if ($value.ReadError) {
                return $null
            }
            $map[$policyName] = $value
        }
    }
    catch {
        return $null
    }
    return $map
}

function Get-PolicyStateNote {
    param(
        [hashtable]$CurrentValues,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)]$Definition
    )

    if ($null -eq $CurrentValues -or -not $CurrentValues.ContainsKey($Name)) {
        return [pscustomobject]@{ Text = ''; AlreadySet = $false }
    }

    $current = $CurrentValues[$Name]
    if (-not $current.Exists) {
        return [pscustomobject]@{ Text = ' Currently not set.'; AlreadySet = $false }
    }
    if (Test-PolicyValueMatches -ActualValue $current.Value -ExpectedValue $Definition.value -Type ([string]$Definition.type)) {
        return [pscustomobject]@{ Text = ' Already set, no change.'; AlreadySet = $true }
    }

    $currentText = if ($Definition.type -eq 'Json' -and $current.Value -isnot [string]) { ConvertTo-Json -InputObject $current.Value -Depth 100 -Compress } elseif ($current.Value -is [bool]) { if ($current.Value) { '1' } else { '0' } } else { [string]$current.Value }
    return [pscustomobject]@{ Text = " Currently $currentText."; AlreadySet = $false }
}

function Test-PoliciesStored {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [string[]]$PolicyNames,
        [Parameter(Mandatory = $true)][hashtable]$PolicyDefinitions
    )

    # Stricter than the preview note: a value Brave would reject for its type (JSON 1 where it expects
    # true) must still be rewritten. An unreadable target counts as not stored, so the backup reports it.
    foreach ($name in $PolicyNames) {
        $definition = $PolicyDefinitions[$name]
        $current = Get-PolicyValue -Target $Target -Name $name
        if (-not $current.Exists -or -not (Test-PolicyValueMatches -ActualValue $current.Value -ExpectedValue $definition.value -Type ([string]$definition.type))) {
            return $false
        }
        if ($Target.Kind -eq 'Registry') {
            $expectedKind = if ($definition.type -eq 'DWord') { 'DWord' } else { 'String' }
            if ($current.Kind -ne $expectedKind) { return $false }
        }
        elseif (-not (Test-JsonValuesEqual -Left $current.Value -Right (ConvertTo-ManagedPolicyValue -Definition $definition))) {
            return $false
        }
    }
    return $true
}

function Get-PolicySnapshot {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [string[]]$PolicyNames
    )

    $snapshot = New-Object System.Collections.Generic.List[object]
    foreach ($policyName in $PolicyNames) {
        $value = Get-PolicyValue -Target $Target -Name $policyName
        if ($value.ReadError) {
            $detail = Get-PolicyValueErrorMessage -Value $value
            $detailText = if ([string]::IsNullOrWhiteSpace($detail)) { '.' } else { ": $detail" }
            throw "Could not back up policy '$policyName' at '$($Target.Path)'$detailText No policies were changed."
        }
        [void]$snapshot.Add([pscustomobject]@{
                name = $policyName
                existed = [bool]$value.Exists
                value = $value.Value
                kind = $value.Kind
                readError = [bool]$value.ReadError
            })
    }
    return $snapshot.ToArray()
}

function Set-PolicyValue {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [string]$Name,
        [Parameter(Mandatory = $true)]$Definition
    )

    if ($Target.Kind -eq 'Registry') {
        Set-BravePolicy -BasePath $Target.Path -Name $Name -Definition $Definition
        return
    }

    $value = ConvertTo-ManagedPolicyValue -Definition $Definition
    if ($Target.Kind -eq 'JsonFile') {
        $json = [pscustomobject]@{}
        if (Test-Path -LiteralPath $Target.Path) {
            $json = Get-ManagedPolicyJsonForWrite -Path $Target.Path -PolicyNames $Name
        }
        if ($null -eq $json.PSObject.Properties[$Name]) {
            $json | Add-Member -NotePropertyName $Name -NotePropertyValue $value
        }
        else {
            $json.PSObject.Properties[$Name].Value = $value
        }
        Set-ManagedPolicyJsonContent -Path $Target.Path -Json $json
        return
    }

    if ($Target.Kind -eq 'MacOSPlist') {
        if (Test-MacOSManagedPreferencesPath -Path $Target.Path) {
            throw (Get-MacOSManagedPolicyMessage -Path $Target.Path)
        }
        if (-not (Test-Path -LiteralPath $Target.Path)) {
            New-DirectoryLiteral -Path (Split-Path -Parent $Target.Path)
            Set-TextFileContent -Path $Target.Path -Content (ConvertTo-PlistDocument -Payload ([ordered]@{}))
        }
        & /usr/bin/plutil -replace $Name -xml (ConvertTo-PlistScalar -Value $value) -- $Target.Path
        if ($LASTEXITCODE -ne 0) {
            throw "Could not write macOS policy '$Name' to $($Target.Path). Check file permissions, then rerun with -Apply."
        }
        Assert-MacOSPolicyWritten -Target $Target -Name $Name -Value $value -Type ([string]$Definition.type)
        return
    }

    if ($Target.Kind -eq 'MacOSDefaults') {
        $typeFlag = if ($value -is [bool]) { '-bool' } elseif ($value -is [int] -or $value -is [long]) { '-int' } else { '-string' }
        if ($Definition.type -eq 'Json') {
            & /usr/bin/defaults write $Target.Path $Name (ConvertTo-PlistScalar -Value $value)
        }
        else {
            & /usr/bin/defaults write $Target.Path $Name $typeFlag $value
        }
        if ($LASTEXITCODE -ne 0) {
            throw "Could not write macOS policy '$Name' to $($Target.Path). Check file permissions, then rerun with -Apply."
        }
        Assert-MacOSPolicyWritten -Target $Target -Name $Name -Value $value -Type ([string]$Definition.type)
        return
    }

    throw "$($Target.Platform) policies are managed by MDM and cannot be written locally by this script. Use -ExportPolicyPath to create a payload for your device manager."
}

function Remove-PolicyValue {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [string]$Name
    )

    if ($Target.Kind -eq 'Registry') {
        if (Test-Path -LiteralPath $Target.Path) {
            $key = Get-Item -LiteralPath $Target.Path
            # Only delete when the value is present so a missing value is not reported as an error,
            # but let real failures (for example access denied) surface instead of claiming success.
            if ($null -ne $key.GetValue($Name, $null)) {
                Remove-ItemProperty -LiteralPath $Target.Path -Name $Name -ErrorAction Stop
            }
        }
        return
    }
    if ($Target.Kind -eq 'JsonFile') {
        if (Test-Path -LiteralPath $Target.Path) {
            $json = Get-ManagedPolicyJsonForWrite -Path $Target.Path -PolicyNames $Name
            $json.PSObject.Properties.Remove($Name)
            Set-ManagedPolicyJsonContent -Path $Target.Path -Json $json
        }
        return
    }
    if ($Target.Kind -eq 'MacOSPlist' -or $Target.Kind -eq 'MacOSDefaults') {
        if ($Target.Kind -eq 'MacOSPlist' -and (Test-MacOSManagedPreferencesPath -Path $Target.Path)) {
            throw (Get-MacOSManagedPolicyMessage -Path $Target.Path)
        }
        $current = Get-PolicyValue -Target $Target -Name $Name
        if ($current.ReadError) {
            throw "Could not read macOS policy '$Name' at $($Target.Path) before removing it: $(Get-PolicyValueErrorMessage -Value $current)"
        }
        if (-not $current.Exists) {
            return
        }
        $PSNativeCommandUseErrorActionPreference = $false
        if ($Target.Kind -eq 'MacOSPlist') {
            & /usr/bin/plutil -remove $Name -- $Target.Path 2>$null
        }
        else {
            & /usr/bin/defaults delete $Target.Path $Name 2>$null
        }
        $global:LASTEXITCODE = 0
        Assert-MacOSPolicyWritten -Target $Target -Name $Name -Removed
    }
}

function Assert-MacOSPolicyWritten {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [Parameter(Mandatory = $true)][string]$Name,
        $Value,
        [string]$Type,
        [switch]$Removed
    )

    # cfprefsd can flush a defaults change to the user's plist after the defaults process returns.
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $written = Get-PolicyValue -Target $Target -Name $Name
        if ($written.ReadError) { throw "Could not verify '$Name' at $($Target.Path): $(Get-PolicyValueErrorMessage -Value $written)" }
        if ($Removed -and -not $written.Exists) { return }
        if (-not $Removed -and $written.Exists -and (Test-PolicyValueMatches -ActualValue $written.Value -ExpectedValue $Value -Type $Type)) { return }
        if ($Target.Kind -ne 'MacOSDefaults' -or $timer.Elapsed.TotalSeconds -ge 5) { break }
        Start-Sleep -Milliseconds 100
    } while ($true)
    if ($Removed) {
        throw "macOS still reports policy '$Name' at $($Target.Path) after removing it. Check file permissions, then rerun the command."
    }
    throw "macOS reported success for '$Name', but reading $($Target.Path) back did not return the new value. Policies set before it in this run stay set; undo them with the backup listed above."
}

function Get-RegistryPolicyReport {
    param([string]$ScopeName)

    $path = Get-RegistryPolicyPath -ScopeName $ScopeName
    $entries = New-Object System.Collections.Generic.List[object]
    $keyExists = $false
    $canRead = $true
    $errorMessage = ''

    try {
        $keyExists = Test-Path -LiteralPath $path
        if ($keyExists) {
            $key = Get-Item -LiteralPath $path
            foreach ($name in $key.GetValueNames()) {
                if ([string]::IsNullOrWhiteSpace($name)) {
                    continue
                }

                [void]$entries.Add([pscustomobject]@{
                        Name = [string]$name
                        Value = $key.GetValue($name, $null)
                        Kind = $key.GetValueKind($name).ToString()
                    })
            }
        }
    }
    catch {
        $canRead = $false
        $errorMessage = $_.Exception.Message
        $entries.Clear()
    }

    return [pscustomobject]@{
        Scope = $ScopeName
        Path = $path
        KeyExists = $keyExists
        CanRead = $canRead
        ErrorMessage = $errorMessage
        Entries = $entries.ToArray()
    }
}

function Get-LinuxPolicyReport {
    param([string]$Path, [switch]$Directory)

    $report = [pscustomobject]@{ Scope = 'LocalMachine'; Path = $Path; KeyExists = $false; CanRead = $true; ErrorMessage = ''; Entries = @() }
    $issues = New-Object System.Collections.Generic.List[string]
    $entries = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    try {
        $fullPath = Get-FullFileSystemPath $Path
        if ($Directory) {
            [string[]]$files = [IO.Directory]::GetFiles($fullPath)
            # Chromium gives the last filename in UTF-8 byte order precedence over earlier files.
            [string[]]$keys = @(foreach ($file in $files) { [BitConverter]::ToString([Text.Encoding]::UTF8.GetBytes($file)) })
            [Array]::Sort($keys, $files, [StringComparer]::Ordinal)
        }
        else {
            [void][IO.File]::GetAttributes($fullPath)
            $files = @($fullPath)
        }
        $report.KeyExists = $true
        foreach ($file in $files) {
            try {
                if ([IO.Path]::DirectorySeparatorChar -eq '/') {
                    # Directory.GetFiles includes devices and FIFOs. Only read regular files or links to them.
                    $test = if ([IO.File]::Exists('/usr/bin/test')) { '/usr/bin/test' } else { '/bin/test' }
                    $PSNativeCommandUseErrorActionPreference = $false
                    & $test -f $file
                    $status = $LASTEXITCODE
                    $global:LASTEXITCODE = 0
                    if ($status -eq 1 -and $Directory) { continue }
                    if ($status -ne 0) { throw 'Expected a readable regular file.' }
                }
                $raw = Get-Utf8FileContent $file
                # Wrapping preserves the top-level type even on PowerShell versions that unwrap one-item arrays.
                $json = (ConvertFrom-JsonText ('{"policies":' + $raw + [Environment]::NewLine + '}')).policies
                if ($json -isnot [System.Management.Automation.PSCustomObject]) { throw 'Expected a JSON object.' }
                foreach ($property in $json.PSObject.Properties) {
                    if ($property.Name -ceq '3rdparty') { continue } # Chromium loads extension policies separately.
                    $sources = @($file)
                    if ($entries.ContainsKey($property.Name)) { $sources = $entries[$property.Name].Sources + $file }
                    $entries[$property.Name] = [pscustomobject]@{
                        Name = $property.Name; Value = $property.Value; Kind = (Get-ManagedPolicyValueKind $property.Value)
                        Sources = $sources
                    }
                }
            }
            catch { [void]$issues.Add("${file}: $($_.Exception.Message)") }
        }
    }
    catch [System.IO.DirectoryNotFoundException] { return $report }
    catch [System.IO.FileNotFoundException] { return $report }
    catch { [void]$issues.Add("${Path}: $($_.Exception.Message)") }
    $report.Entries = @($entries.Values)
    $report.CanRead = $issues.Count -eq 0
    $report.ErrorMessage = $issues -join [Environment]::NewLine
    return $report
}

function Get-PolicyReport {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [string]$ScopeName,
        [string[]]$PolicyNames = @()
    )

    if ($Target.Kind -eq 'Registry') {
        return Get-RegistryPolicyReport -ScopeName $ScopeName
    }

    if ($Target.Kind -eq 'JsonFile') { return Get-LinuxPolicyReport -Path $Target.Path }
    $entries = New-Object System.Collections.Generic.List[object]
    $keyExists = Test-Path -LiteralPath $Target.Path
    $canRead = $true
    $errorMessage = ''

    try {
        if ($Target.Kind -eq 'MacOSDefaults' -or $Target.Kind -eq 'MacOSPlist') {
            foreach ($policyName in $PolicyNames) {
                $value = Get-PolicyValue -Target $Target -Name $policyName
                if ($value.ReadError) {
                    $canRead = $false
                    $errorMessage = "Could not read '$policyName': $(Get-PolicyValueErrorMessage -Value $value)"
                    continue
                }
                if ($value.Exists) {
                    $keyExists = $true
                    [void]$entries.Add([pscustomobject]@{ Name = $policyName; Value = $value.Value; Kind = $value.Kind })
                }
            }
        }
    }
    catch {
        $canRead = $false
        $errorMessage = $_.Exception.Message
        $entries.Clear()
    }

    return [pscustomobject]@{
        Scope = $ScopeName
        Path = $Target.Path
        KeyExists = $keyExists
        CanRead = $canRead
        ErrorMessage = $errorMessage
        Entries = $entries.ToArray()
    }
}

function Get-PolicyEntryMap {
    param([object[]]$Entries, [switch]$CaseSensitive)

    $map = if ($CaseSensitive) { [hashtable]::new([StringComparer]::Ordinal) } else { @{} }
    foreach ($entry in @($Entries)) {
        $map[[string]$entry.Name] = $entry
    }
    return $map
}

function Test-JsonValuesEqual {
    param($Left, $Right)

    if ($Left -is [System.Management.Automation.PSCustomObject] -and $Right -is [System.Management.Automation.PSCustomObject]) {
        if (@($Left.PSObject.Properties).Count -ne @($Right.PSObject.Properties).Count) { return $false }
        foreach ($property in $Left.PSObject.Properties) {
            $other = $Right.PSObject.Properties[$property.Name]
            if ($null -eq $other -or -not [string]::Equals($property.Name, $other.Name, [StringComparison]::Ordinal) -or
                -not (Test-JsonValuesEqual -Left $property.Value -Right $other.Value)) { return $false }
        }
        return $true
    }
    if ($Left -is [System.Collections.IList] -and $Right -is [System.Collections.IList]) {
        if ($Left.Count -ne $Right.Count) { return $false }
        for ($i = 0; $i -lt $Left.Count; $i++) {
            if (-not (Test-JsonValuesEqual -Left $Left[$i] -Right $Right[$i])) { return $false }
        }
        return $true
    }
    return [string]::Equals((ConvertTo-Json -InputObject $Left -Depth 100 -Compress), (ConvertTo-Json -InputObject $Right -Depth 100 -Compress), [StringComparison]::Ordinal)
}

function Test-PolicyValueMatches {
    param(
        $ActualValue,
        $ExpectedValue,
        [string]$Type
    )

    try {
        if ($Type -eq 'DWord' -or $Type -eq 'QWord') {
            if ((Get-ManagedPolicyValueKind $ActualValue) -ne 'DWord') { return $false }
            return ([int64]$ActualValue -eq [int64]$ExpectedValue)
        }
        if ($Type -eq 'String') {
            # Brave reads string policy values case-sensitively ("OFF" is not the DNS mode "off").
            return ($ActualValue -is [string] -and [string]::Equals($ActualValue, $ExpectedValue, [StringComparison]::Ordinal))
        }
        if ($Type -eq 'Json') {
            if ($ActualValue -is [string]) {
                $parsed = ConvertFrom-JsonText -Json ('{"value":' + $ActualValue + '}')
                $ActualValue = $parsed.value
            }
            return (Test-JsonValuesEqual -Left $ActualValue -Right $ExpectedValue)
        }
    }
    catch {
        return $false
    }

    return $false
}

function ConvertTo-ManagedPolicyValue {
    param([Parameter(Mandatory = $true)]$Definition)

    if ($Definition.type -eq 'Json') {
        return ,$Definition.value
    }
    if ($Definition.type -eq 'DWord') {
        # Restores carry the value exactly as it was recorded (JSON true/false or a number), so an
        # integer policy such as NetworkPredictionOptions = 0 is not turned back into `false`.
        $preserveProperty = $Definition.PSObject.Properties['preserveValueType']
        if ($null -ne $preserveProperty -and [bool]$preserveProperty.Value) {
            if ($Definition.value -is [bool]) {
                return [bool]$Definition.value
            }
            $recorded = [long]$Definition.value
            if ($recorded -ge [int]::MinValue -and $recorded -le [int]::MaxValue) {
                return [int]$recorded
            }
            return $recorded
        }

        # Manifest values: 0/1 are only ever used for boolean policies (checked against the ADMX by
        # scripts/Test-LatestPolicyTemplates.ps1), so they become JSON/plist booleans.
        $number = [int]$Definition.value
        if ($number -eq 0 -or $number -eq 1) {
            return [bool]$number
        }
        return $number
    }

    return [string]$Definition.value
}

function Get-FeaturePolicyStatus {
    param(
        [Parameter(Mandatory = $true)]$Feature,
        [hashtable]$PolicyEntries,
        [hashtable]$PolicyDefinitions
    )

    $policies = @($Feature.policies)
    if ($policies.Count -eq 0) {
        return 'Profile-only'
    }

    $present = 0
    $matching = 0
    foreach ($policyName in $policies) {
        if (-not $PolicyEntries.ContainsKey($policyName)) {
            continue
        }

        $present++
        $definition = $PolicyDefinitions[$policyName]
        if (Test-PolicyValueMatches -ActualValue $PolicyEntries[$policyName].Value -ExpectedValue $definition.value -Type ([string]$definition.type)) {
            $matching++
        }
    }

    if ($present -eq 0) {
        return 'Not applied'
    }
    if ($matching -eq $policies.Count) {
        return 'Applied'
    }
    if ($matching -gt 0) {
        return 'Partial'
    }
    return 'Different'
}

function Get-PolicyPayload {
    param(
        [string[]]$PolicyNames,
        [hashtable]$PolicyDefinitions
    )

    $payload = [ordered]@{}
    foreach ($policyName in $PolicyNames) {
        $definition = $PolicyDefinitions[$policyName]
        $payload[$policyName] = ConvertTo-ManagedPolicyValue -Definition $definition
    }
    return $payload
}

function ConvertTo-PlistScalar {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()]$Value)

    if ($Value -is [System.Collections.IList]) {
        $items = @($Value | ForEach-Object { ConvertTo-PlistScalar -Value $_ })
        return '<array>' + ($items -join '') + '</array>'
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $entries = @($Value.PSObject.Properties | ForEach-Object {
            '<key>' + [System.Security.SecurityElement]::Escape($_.Name) + '</key>' + (ConvertTo-PlistScalar -Value $_.Value)
        })
        return '<dict>' + ($entries -join '') + '</dict>'
    }
    if ($Value -is [bool]) {
        if ($Value) { return '<true/>' }
        return '<false/>'
    }
    if ($Value -is [int] -or $Value -is [long]) {
        return "<integer>$Value</integer>"
    }

    if ($Value -is [double] -or $Value -is [decimal]) {
        return '<real>' + $Value.ToString([System.Globalization.CultureInfo]::InvariantCulture) + '</real>'
    }
    if ($Value -isnot [string]) { throw 'Unsupported value in structured plist policy.' }
    $escaped = [System.Security.SecurityElement]::Escape([string]$Value)
    return "<string>$escaped</string>"
}

function ConvertFrom-PlistNode {
    param([Parameter(Mandatory = $true)][System.Xml.XmlElement]$Node)

    $children = @($Node.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element })
    switch ($Node.LocalName) {
        'string' { return [string]$Node.InnerText }
        'integer' {
            $number = [int64]::Parse($Node.InnerText.Trim(), [System.Globalization.CultureInfo]::InvariantCulture)
            if ($number -ge [int]::MinValue -and $number -le [int]::MaxValue) { return [int]$number }
            return $number
        }
        'real' { return [double]::Parse($Node.InnerText.Trim(), [System.Globalization.CultureInfo]::InvariantCulture) }
        'true' { return $true }
        'false' { return $false }
        'array' {
            $items = New-Object System.Collections.Generic.List[object]
            foreach ($child in $children) {
                [void]$items.Add((ConvertFrom-PlistNode -Node $child))
            }
            return ,$items.ToArray()
        }
        'dict' {
            $entries = [ordered]@{}
            for ($index = 0; $index + 1 -lt $children.Count; $index += 2) {
                if ($children[$index].LocalName -ne 'key') { throw 'A plist dictionary entry has no key.' }
                $entries[[string]$children[$index].InnerText] = ConvertFrom-PlistNode -Node $children[$index + 1]
            }
            return [pscustomobject]$entries
        }
        default { throw "Unsupported plist value type '$($Node.LocalName)'." }
    }
}

function ConvertFrom-PlistXml {
    param([Parameter(Mandatory = $true)][string]$Text, [string]$Key)

    $settings = New-Object System.Xml.XmlReaderSettings
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Ignore
    $settings.XmlResolver = $null
    $reader = [System.Xml.XmlReader]::Create((New-Object System.IO.StringReader($Text)), $settings)
    try {
        $document = New-Object System.Xml.XmlDocument
        $document.XmlResolver = $null
        $document.PreserveWhitespace = $true
        $document.Load($reader)
    }
    finally {
        $reader.Dispose()
    }
    $rootValue = @($document.DocumentElement.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element })
    if ($document.DocumentElement.LocalName -ne 'plist' -or $rootValue.Count -ne 1) {
        throw 'Expected a plist document with one value.'
    }
    if ($PSBoundParameters.ContainsKey('Key')) {
        if ($rootValue[0].LocalName -ne 'dict') { throw 'Expected a policy plist with a dictionary.' }
        foreach ($entry in $rootValue[0].SelectNodes('key')) {
            if ($entry.InnerText -ceq $Key) { return ,(ConvertFrom-PlistNode -Node $entry.SelectSingleNode('following-sibling::*[1]')) }
        }
        return $null
    }
    return ,(ConvertFrom-PlistNode -Node $rootValue[0])
}

function ConvertTo-PlistDocument {
    param(
        [Parameter(Mandatory = $true)]$Payload,
        [ValidateSet('com.brave.Browser', 'com.brave.Browser.beta', 'com.brave.Browser.nightly')][string]$Domain = 'com.brave.Browser',
        [switch]$MobileConfig,
        [ValidateSet('', 'System', 'User')][string]$PayloadScope = ''
    )

    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('<?xml version="1.0" encoding="UTF-8"?>')
    [void]$lines.Add('<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">')
    [void]$lines.Add('<plist version="1.0">')

    if ($MobileConfig) {
        $uuid = [guid]::NewGuid().ToString().ToUpperInvariant()
        $payloadUuid = [guid]::NewGuid().ToString().ToUpperInvariant()
        $profileId = 'org.bravedebloater.brave' + $Domain.Substring('com.brave.Browser'.Length)
        $displayName = switch ($Domain) {
            'com.brave.Browser.beta' { 'BraveDebloater Brave Beta policies' }
            'com.brave.Browser.nightly' { 'BraveDebloater Brave Nightly policies' }
            default { 'BraveDebloater Brave policies' }
        }
        [void]$lines.Add('<dict>')
        [void]$lines.Add('  <key>PayloadContent</key>')
        [void]$lines.Add('  <array>')
        [void]$lines.Add('    <dict>')
        [void]$lines.Add('      <key>PayloadContent</key>')
        [void]$lines.Add('      <dict>')
        [void]$lines.Add("        <key>$Domain</key>")
        [void]$lines.Add('        <dict>')
        [void]$lines.Add('          <key>Forced</key>')
        [void]$lines.Add('          <array>')
        [void]$lines.Add('            <dict>')
        [void]$lines.Add('              <key>mcx_preference_settings</key>')
        [void]$lines.Add('              <dict>')
        foreach ($entry in $Payload.GetEnumerator()) {
            [void]$lines.Add("                <key>$($entry.Key)</key>")
            [void]$lines.Add("                $(ConvertTo-PlistScalar -Value $entry.Value)")
        }
        [void]$lines.Add('              </dict>')
        [void]$lines.Add('            </dict>')
        [void]$lines.Add('          </array>')
        [void]$lines.Add('        </dict>')
        [void]$lines.Add('      </dict>')
        [void]$lines.Add('      <key>PayloadIdentifier</key>')
        [void]$lines.Add("      <string>$profileId.managed</string>")
        [void]$lines.Add('      <key>PayloadType</key>')
        [void]$lines.Add('      <string>com.apple.ManagedClient.preferences</string>')
        [void]$lines.Add('      <key>PayloadUUID</key>')
        [void]$lines.Add("      <string>$payloadUuid</string>")
        [void]$lines.Add('      <key>PayloadVersion</key>')
        [void]$lines.Add('      <integer>1</integer>')
        [void]$lines.Add('    </dict>')
        [void]$lines.Add('  </array>')
        [void]$lines.Add('  <key>PayloadDisplayName</key>')
        [void]$lines.Add("  <string>$displayName</string>")
        [void]$lines.Add('  <key>PayloadIdentifier</key>')
        [void]$lines.Add("  <string>$profileId</string>")
        if (-not [string]::IsNullOrEmpty($PayloadScope)) {
            # macOS installs a profile without PayloadScope at the User level. iOS ignores the key.
            [void]$lines.Add('  <key>PayloadScope</key>')
            [void]$lines.Add("  <string>$PayloadScope</string>")
        }
        [void]$lines.Add('  <key>PayloadType</key>')
        [void]$lines.Add('  <string>Configuration</string>')
        [void]$lines.Add('  <key>PayloadUUID</key>')
        [void]$lines.Add("  <string>$uuid</string>")
        [void]$lines.Add('  <key>PayloadVersion</key>')
        [void]$lines.Add('  <integer>1</integer>')
        [void]$lines.Add('</dict>')
    }
    else {
        [void]$lines.Add('<dict>')
        foreach ($entry in $Payload.GetEnumerator()) {
            [void]$lines.Add("  <key>$($entry.Key)</key>")
            [void]$lines.Add("  $(ConvertTo-PlistScalar -Value $entry.Value)")
        }
        [void]$lines.Add('</dict>')
    }

    [void]$lines.Add('</plist>')
    return ($lines.ToArray() -join "`n")
}

function ConvertTo-RegFileDocument {
    param(
        [Parameter(Mandatory = $true)][string]$RegistryPath,
        [Parameter(Mandatory = $true)]$Payload,
        [string[]]$RemoveNames = @()
    )

    $keyPath = $RegistryPath -replace '^Registry::', ''
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('Windows Registry Editor Version 5.00')
    [void]$lines.Add('')
    [void]$lines.Add("[$keyPath]")

    # `"Name"=-` deletes a value on import, so removals travel with the export like they do on apply.
    foreach ($removeName in @($RemoveNames)) {
        if (-not [string]::IsNullOrWhiteSpace($removeName) -and -not $Payload.Contains($removeName)) {
            [void]$lines.Add(('"{0}"=-' -f $removeName))
        }
    }

    foreach ($entry in $Payload.GetEnumerator()) {
        $value = $entry.Value
        if ($value -is [System.Collections.IList] -or $value -is [System.Management.Automation.PSCustomObject]) {
            $value = ConvertTo-Json -InputObject $value -Depth 100 -Compress
        }
        if ($value -is [bool]) {
            $value = if ($value) { 1 } else { 0 }
        }

        if ($value -is [int] -or $value -is [long]) {
            [void]$lines.Add(('"{0}"=dword:{1:x8}' -f $entry.Key, [uint32]$value))
        }
        else {
            # .reg strings escape a backslash as '\\' and a quote as '\"'. Use String.Replace so the
            # replacement text is literal; -replace treats the replacement as a regex substitution.
            $escaped = ([string]$value).Replace('\', '\\').Replace('"', '\"')
            [void]$lines.Add(('"{0}"="{1}"' -f $entry.Key, $escaped))
        }
    }

    [void]$lines.Add('')
    # regedit expects "Version 5.00" files to be UTF-16LE with CRLF line endings.
    return (($lines.ToArray() -join "`r`n") + "`r`n")
}

function Get-PolicyExportFormat {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [Parameter(Mandatory = $true)][string]$Path
    )

    $extension = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    if ($Target.Platform -eq 'iOS') {
        if ($extension -eq '.plist') { return 'Plist' }
        if ($extension -eq '.json') { return 'Json' }
        throw 'For iOS, choose a .plist or .json file and import its policy dictionary as managed app configuration for Brave in your MDM.'
    }
    if ($extension -eq '.reg') {
        if ($Target.Kind -ne 'Registry') {
            throw "A .reg export needs a Windows registry target. Add -Platform Windows, or export a .json, .plist, or .mobileconfig file for $($Target.Platform)."
        }
        return 'Reg'
    }
    if ($extension -eq '.json' -or $Target.Platform -eq 'Linux' -or $Target.Platform -eq 'Android') {
        return 'Json'
    }
    if ($extension -eq '.mobileconfig') {
        return 'MobileConfig'
    }
    if ($extension -eq '.plist' -or $Target.Platform -eq 'macOS') {
        return 'Plist'
    }
    if ($Target.Kind -eq 'Registry') {
        return 'Reg'
    }

    return 'Plist'
}

function Export-PolicyPayload {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [Parameter(Mandatory = $true)]$Payload,
        [Parameter(Mandatory = $true)][string]$Path,
        [string[]]$RemoveNames = @()
    )

    $format = Get-PolicyExportFormat -Target $Target -Path $Path
    switch ($format) {
        'Json' {
            Set-JsonFileContent -Path $Path -Object $Payload
        }
        'Reg' {
            $document = ConvertTo-RegFileDocument -RegistryPath $Target.Path -Payload $Payload -RemoveNames $RemoveNames
            Set-TextFileContent -Path $Path -Content $document -Encoding ([System.Text.Encoding]::Unicode)
        }
        'MobileConfig' {
            # A System profile is what fills /Library/Managed Preferences/com.brave.Browser.plist,
            # the machine-wide target that -Doctor -Scope LocalMachine reads.
            $payloadScope = if ($Target.Platform -eq 'macOS') { 'System' } else { '' }
            $domain = if ($Target.PSObject.Properties['Domain']) { $Target.Domain } else { 'com.brave.Browser' }
            Set-TextFileContent -Path $Path -Content (ConvertTo-PlistDocument -Payload $Payload -MobileConfig -PayloadScope $payloadScope -Domain $domain)
        }
        default {
            Set-TextFileContent -Path $Path -Content (ConvertTo-PlistDocument -Payload $Payload)
        }
    }

    return $format
}

function Set-BravePolicy {
    param(
        [string]$BasePath,
        [string]$Name,
        [Parameter(Mandatory = $true)]$Definition
    )

    if (-not (Test-Path -LiteralPath $BasePath)) {
        New-Item -Path $BasePath -Force | Out-Null
    }

    $propertyType = switch ($Definition.type) {
        'DWord' { 'DWord' }
        'String' { 'String' }
        'Json' { 'String' }
        default { throw "Unsupported registry type '$($Definition.type)' for policy '$Name'." }
    }

    $value = $Definition.value
    if ($Definition.type -eq 'DWord') {
        $value = [int]$value
    }
    elseif ($Definition.type -eq 'Json') {
        Assert-JsonSerializationDepth -Value $value -Depth 100
        $value = ConvertTo-Json -InputObject $value -Depth 100 -Compress
    }

    New-ItemProperty -LiteralPath $BasePath -Name $Name -Value $value -PropertyType $propertyType -Force | Out-Null
}
