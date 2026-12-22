#requires -Version 5.1

Describe 'Release installer' {
    BeforeAll {
        $installer = Join-Path (Split-Path -Parent $PSScriptRoot) 'install.ps1'
        $releaseScript = "`$ToolVersion = '1.2.3'"
        Add-Type -AssemblyName System.IO.Compression.FileSystem

        function New-InstallerArchive {
            param([string]$Folder, [string]$ScriptText)

            $source = Join-Path $Folder 'source'
            New-Item -ItemType Directory -Path $source -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $source 'LICENSE') -Value 'MIT'
            if ($ScriptText) {
                Set-Content -LiteralPath (Join-Path $source 'Invoke-BraveDebloat.ps1') -Value $ScriptText
            }
            $archive = Join-Path $Folder 'BraveDebloater-v1.2.3.zip'
            [IO.Compression.ZipFile]::CreateFromDirectory($source, $archive)
            $hash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash
            Set-Content -LiteralPath (Join-Path $Folder 'SHA256SUMS.txt') -Value "$hash *BraveDebloater-v1.2.3.zip" -Encoding ASCII
            return $archive
        }
    }

    BeforeEach {
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $destination = Join-Path $folder 'installed'
        $entrypoint = Join-Path $destination 'Invoke-BraveDebloat.ps1'
        $backup = Join-Path $destination 'backups/keep.json'
        New-Item -ItemType Directory -Path (Split-Path -Parent $backup) -Force | Out-Null
        Set-Content -LiteralPath $entrypoint -Value "$releaseScript # previous"
        Set-Content -LiteralPath $backup -Value '{"keep":true}'

        Mock Invoke-WebRequest {
            $file = [IO.Path]::GetFileName([string]$Uri)
            Copy-Item -LiteralPath (Join-Path $folder $file) -Destination $OutFile
        }
    }

    It 'reinstalls a pinned release from its matching archive and checksum without touching backups' {
        New-InstallerArchive -Folder $folder -ScriptText $releaseScript | Out-Null
        $output = & $installer -Version 'v1.2.3' -Destination $destination *>&1 | Out-String

        Should -Invoke Invoke-WebRequest -Times 2 -Exactly -ParameterFilter {
            $Uri -like 'https://github.com/osfv/BraveDebloater/releases/download/v1.2.3/*'
        }
        $output | Should -BeLike '*Reinstalled BraveDebloater 1.2.3*'
        Get-Content -LiteralPath $entrypoint | Should -BeExactly $releaseScript
        Get-Content -LiteralPath $backup | Should -BeExactly '{"keep":true}'
    }

    It 'uses the platform data directory when the destination is omitted' {
        $archive = New-InstallerArchive -Folder $folder -ScriptText $releaseScript
        $windows = $env:OS -eq 'Windows_NT'
        $dataVariable = if ($windows) { 'LOCALAPPDATA' } else { 'XDG_DATA_HOME' }
        $previous = [Environment]::GetEnvironmentVariable($dataVariable)
        try {
            Set-Item -LiteralPath "Env:$dataVariable" -Value $folder
            & $installer -ArchivePath $archive *> $null
        }
        finally {
            Set-Item -LiteralPath "Env:$dataVariable" -Value $previous
        }
        $base = if ($windows) { Join-Path $folder 'Programs' } else { $folder }
        Get-Content -LiteralPath (Join-Path $base 'BraveDebloater/Invoke-BraveDebloat.ps1') | Should -BeExactly $releaseScript
    }

    if ($env:OS -eq 'Windows_NT') {
        It 'explains a restrictive execution policy without changing it' {
            $archive = New-InstallerArchive -Folder $folder -ScriptText $releaseScript
            Mock Get-ExecutionPolicy { 'AllSigned' }
            Mock Set-ExecutionPolicy { throw 'Unexpected execution policy change' }

            $output = & $installer -ArchivePath $archive -Destination $destination *>&1 | Out-String
            $output | Should -BeLike '*execution policy is AllSigned*'
            Should -Invoke Set-ExecutionPolicy -Times 0 -Exactly
        }
    }

    Context 'Failed installs' {
        AfterEach {
            Get-Content -LiteralPath $entrypoint | Should -BeExactly "$releaseScript # previous"
            Get-Content -LiteralPath $backup | Should -BeExactly '{"keep":true}'
            Get-ChildItem -LiteralPath $destination -Force | Should -HaveCount 2
        }

        It 'rejects malformed versions before downloading anything' {
            { & $installer -Version 'v1.2-beta' -Destination $destination } | Should -Throw '*-Version must look like*'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'stops when downloading the checksum fails after the archive arrives' {
            New-InstallerArchive -Folder $folder -ScriptText $releaseScript | Out-Null
            Mock Invoke-WebRequest { throw 'offline' } -ParameterFilter { $Uri -like '*/SHA256SUMS.txt' }
            { & $installer -Version '1.2.3' -Destination $destination } | Should -Throw '*Download failed for */v1.2.3/SHA256SUMS.txt (offline)*'
        }

        It 'rejects a valid checksum when the release contains a different tool version' {
            New-InstallerArchive -Folder $folder -ScriptText "`$ToolVersion = '1.2.2'" | Out-Null
            { & $installer -Version '1.2.3' -Destination $destination } | Should -Throw '*archive for v1.2.3 contains tool version 1.2.2*'
        }

        It 'rejects a missing local checksum' {
            $archive = New-InstallerArchive -Folder $folder -ScriptText $releaseScript
            Remove-Item -LiteralPath (Join-Path $folder 'SHA256SUMS.txt')
            { & $installer -ArchivePath $archive -Destination $destination } | Should -Throw '*Checksum file not found*'
        }

        It 'rejects a checksummed release with <Problem>' -TestCases @(
            @{ Problem = 'no entrypoint'; ScriptText = ''; ErrorText = '*archive does not contain Invoke-BraveDebloat.ps1*' }
            @{ Problem = 'no version'; ScriptText = '# no version'; ErrorText = '*Could not read $ToolVersion*' }
        ) {
            $archive = New-InstallerArchive -Folder $folder -ScriptText $ScriptText
            { & $installer -ArchivePath $archive -Destination $destination } | Should -Throw $ErrorText
        }

        It 'leaves a file at the destination path intact' {
            $archive = New-InstallerArchive -Folder $folder -ScriptText $releaseScript
            { & $installer -ArchivePath $archive -Destination $backup } | Should -Throw '*is a file. Pass a folder*'
        }

        if ($env:OS -eq 'Windows_NT') {
            It 'discards the staged release if unblocking a script fails' {
                $archive = New-InstallerArchive -Folder $folder -ScriptText $releaseScript
                Mock Unblock-File { throw 'blocked' }
                { & $installer -ArchivePath $archive -Destination $destination } | Should -Throw '*Copying the release*failed (blocked)*'
            }
        }
    }
}
