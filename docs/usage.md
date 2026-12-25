# Usage guide

Detailed reference for `Invoke-BraveDebloat.ps1`, with examples. New here? Start with the [README](../README.md).

Every command below leaves Brave's policies and profile files alone unless it includes `-Apply`. Commands with `-ReportPath` or `-ExportPolicyPath` write that file in a preview too; add `-WhatIf` to skip it. An export overwrites the file you name, so do not name Brave's own policy file.

## Contents

- [Common tasks](#common-tasks)
- [Presets](#presets)
- [Feature toggles](#feature-toggles)
- [DNS control](#dns-control)
- [Profile preferences](#profile-preferences)
- [Doctor mode](#doctor-mode)
- [Restore](#restore)
- [Machine-wide mode](#machine-wide-mode)
- [Platform support](#platform-support)
- [Brave channels](#brave-channels)

## Common tasks

Read a preview: each `[dry-run]` line ends with the current state of that policy when the target can be read: `Currently not set.`, `Currently 0.`, or `Already set, no change.` The closing summary counts how many values are already set, so a second preview after an apply run shows what still differs.

See what would be changed, including profile preference patches:

```powershell
.\Invoke-BraveDebloat.ps1 -Preset Extreme -List -IncludeProfilePreferences
```

`-List` includes policy totals and any DNS policies to remove if present. For example, `-List -DnsOverHttps Unmanaged` lists both DNS policy removals alongside the selected preset.

See the feature names you can include or exclude:

```powershell
.\Invoke-BraveDebloat.ps1 -ListFeatures
```

Run a read-only health check:

```powershell
.\Invoke-BraveDebloat.ps1 -Doctor
```

Print the tool version, the Brave policy template version it was validated against, and your PowerShell version for bug reports:

```powershell
.\Invoke-BraveDebloat.ps1 -Version
```

List backups or preview retention cleanup:

```powershell
.\Invoke-BraveDebloat.ps1 -ListBackups
.\Invoke-BraveDebloat.ps1 -PruneBackupsOlderThanDays 30
.\Invoke-BraveDebloat.ps1 -KeepLatestBackups 10
```

Use whole numbers from 0 to 36500 for days and 0 to 100000 for the number of backups to keep. **Zero can delete every backup** when you add `-Apply`.

Each listed backup shows how many policy values and profile files it holds and which policy target it restores, or why a restore would reject it (for example a missing profile copy or a policy this version does not manage). Add `-Apply` only after the preview lists the backups you expect to delete. Pruning a backup also removes the profile `Preferences` copies that belong only to it.

Apply the default cleanup and lock a safe Shields baseline:

```powershell
.\Invoke-BraveDebloat.ps1 -Preset Extreme -LockShields -Apply
```

Choose features one by one:

```powershell
.\Invoke-BraveDebloat.ps1 -Preset Extreme -Customize
```

Use exact feature choices in scripts:

```powershell
.\Invoke-BraveDebloat.ps1 -Preset Extreme -ExcludeFeature News,LeoAI
.\Invoke-BraveDebloat.ps1 -Preset Standard -IncludeFeature Translate
.\Invoke-BraveDebloat.ps1 -OnlyFeature Rewards,Wallet,VPN
```

Use PowerShell `-WhatIf` when you want a no-write preview even with `-Apply` present:

```powershell
.\Invoke-BraveDebloat.ps1 -Preset Extreme -Apply -WhatIf
```

Save an HTML report of a dry run or an applied run. It lists every policy with its current and new value, and after `-Apply` it includes the exact undo command:

```powershell
.\Invoke-BraveDebloat.ps1 -Preset Extreme -ReportPath .\brave-report.html
.\Invoke-BraveDebloat.ps1 -Preset Extreme -Apply -ReportPath .\brave-report.html
```

The report is one self-contained file, so you can open it offline or send it to someone. It opens in your browser when the run finishes (add `-NoOpenReport` to skip that) and is not written under `-WhatIf`.

Exports also honor `-WhatIf`: add it to an `-ExportPolicyPath` command to preview without creating or overwriting the export file. Use one command mode at a time; combining diagnostics, policy listings, exports, restores, or backup maintenance now stops with a clear error. `-ListBackups` can still be combined with backup retention options.

## Presets

`Standard` removes Brave-specific bloat and Brave telemetry.

`High` includes `Standard` and adds privacy-preserving policy defaults.

`Extreme` includes `High` and removes more UI and convenience surfaces.

`Core`, `Privacy`, and `Aggressive` are aliases for `Standard`, `High`, and `Extreme`.

`-LockShields` is an optional add-on. It enforces default ad blocking, standard fingerprinting protection, HTTPS upgrades, and stricter referrer behavior.

By default, the tool uses `Extreme` and does not lock Shields. It refuses to apply policies that disable Shields, add Shield-disabled URLs, weaken Safe Browsing, or disable updates.

## Feature toggles

Use `-Customize` for an interactive yes/no prompt for each cleanup.

Use `-IncludeFeature` and `-ExcludeFeature` for repeatable commands. Separate names with commas or quote the whole list when using spaces, as in `-ExcludeFeature "News LeoAI"`. The comma form `-ExcludeFeature News,LeoAI` also works through `powershell -File`, scheduled tasks, and the `BraveDebloat.exe` launcher.

Use `-OnlyFeature` when you want exactly the named cleanups without starting from a preset. Copy-ready examples are in [Turn off one feature](../README.md#turn-off-one-feature).

Feature names are shown by `-ListFeatures`. Examples include `Rewards`, `Wallet`, `VPN`, `LeoAI`, `News`, `Talk`, `EmailAliases`, `Autofill`, `Translate`, and `GoogleSearchSidePanel`.

`Autofill` uses `AutofillSettings` to block filling and saving contact information and payment methods on all sites. Brave's current template deprecates `AutofillAddressEnabled` and `AutofillCreditCardEnabled`; apply backs up and removes those old values, and undo can restore them. If an older Brave build reports `AutofillSettings` as unknown, update Brave before applying this feature.

When `-IncludeProfilePreferences` is combined with custom feature choices, profile preference patches are filtered to the selected features.

## DNS control

`-DnsOverHttps` is an optional add-on that manages Brave's DNS-over-HTTPS policies (`DnsOverHttpsMode` and `DnsOverHttpsTemplates`). Nothing DNS-related is written unless you pass it.

```powershell
# Force secure DNS through a resolver you choose (Secure needs at least one https:// template)
.\Invoke-BraveDebloat.ps1 -DnsOverHttps Secure -DnsOverHttpsTemplates https://dns.quad9.net/dns-query

# Upgrade to DNS-over-HTTPS when the system resolver supports it, optionally with a preferred resolver
.\Invoke-BraveDebloat.ps1 -DnsOverHttps Automatic
.\Invoke-BraveDebloat.ps1 -DnsOverHttps Automatic -DnsOverHttpsTemplates https://dns.quad9.net/dns-query

# Turn DNS-over-HTTPS off, or hand DNS back to Brave settings
.\Invoke-BraveDebloat.ps1 -DnsOverHttps Off
.\Invoke-BraveDebloat.ps1 -DnsOverHttps Unmanaged
```

Preview lines show the current mode, and switching to a mode without templates also removes a leftover custom resolver so `brave://policy` stays tidy. `Unmanaged` removes both policies. Combine with `-OnlyFeature` when you do not want the preset applied in the same run. DNS control is not available for iOS/iPadOS exports because Brave's mobile MDM does not document those policies.

`.reg` exports carry those removals as `"Name"=-` deletion entries. JSON and plist exports cannot remove policies, so the export prints a warning naming the policies to remove on the device.

## Profile preferences

Policies are the main path because Brave shows them in `brave://policy`.

Some cosmetic cleanup lives in each Brave profile instead. Close Brave first, then run:

```powershell
.\Invoke-BraveDebloat.ps1 -Preset Extreme -IncludeProfilePreferences -Apply
```

Brave has no policy for sponsored new tab images, so `NewTabBackgrounds` is a profile patch. Brave 1.96 and newer keep the choice for sponsored images and sponsored sites in one preference, `brave.brave_ads.sponsored.enabled`, and delete the older `brave.new_tab_page.show_branded_background_image` on launch. The cleanup sets the new preference to `false`. It changes the two older preferences (`show_branded_background_image` and `show_sponsored_sites`) only in profiles that still store them, so an updated Brave does not copy an old "on" value over the new preference on its first launch. Brave older than 1.96 does not read the new preference: a profile there that never stored the old one keeps sponsored images until Brave updates. It is a preference, not a policy, so you can turn it back on in Brave's new tab settings.

If Brave is running with the selected profile folder, profile preference cleanup is skipped. This avoids writing files that Brave may overwrite. A folder counts as in use when it is a default Brave profile folder for any channel, or when it holds Brave's lock file (`SingletonLock` on macOS and Linux, `lockfile` on Windows). Restores that include profile files stop for the same reason until Brave is closed, also when `-ProfileRoot` names a folder above the one Brave is using. A preview tells you up front when Brave is running, and when a selected feature has profile patches that `-IncludeProfilePreferences` would add.

On Linux, applying needs `sudo`, and `sudo` sets `HOME` to root's folder on most systems. A `sudo` run without `-ProfileRoot` therefore uses the Brave profile of the user who ran `sudo` (found through `SUDO_UID`), and prints the folder it picked. Apply, undo, and `-Doctor` resolve the same folder, so `sudo pwsh ./Invoke-BraveDebloat.ps1 -UndoFromBackup Latest -Apply` restores the profile files of a `sudo` apply run. `-ProfileRoot` and an absolute `XDG_CONFIG_HOME` still take priority. From a root shell that was not started through `sudo`, pass `-ProfileRoot`.

Preferences files are read and written as UTF-8 without a byte order mark on every PowerShell version, so profile names and site entries with non-ASCII characters are preserved. Date strings elsewhere in the file are kept exactly as written. PowerShell 7.0 to 7.4 cannot read them without converting them, so those versions skip a Preferences file that contains dates and say so; use PowerShell 7.5 or newer, or Windows PowerShell 5.1, to clean it.

Already-correct preferences are marked `Already set` in previews. Apply skips those settings and leaves unchanged profile files untouched. Each changed profile's backup is recorded before its Preferences file is written, so earlier changes remain restorable if a later profile fails.

## Doctor mode

Use `-Doctor` when you want to inspect Brave without changing anything.

It checks policy locations, detected feature status, DNS-over-HTTPS mode and resolver, unknown Brave policies, protected policy names, policy values that turn off Safe Browsing or a Shields default, Brave process state, profile preference files, and backups. DNS is printed as one line: `DNS over HTTPS: <mode> (<resolver>)`, or `DNS over HTTPS: not managed` when those policies are absent.

On macOS, Doctor reads managed, obsolete, and explicitly blocked policy names individually. It does not enumerate other names, including policies covered only by a safety pattern. The report identifies this limit and marks policy read failures as an incomplete safety check. Open `brave://policy` to review the full list.

On Linux, Doctor scans the policy files in `/etc/brave/policies/managed/` and reports them under `LocalMachine`. Pass `-PolicyPath` to inspect just the named file. Applying policies still targets only `BraveDebloater.json` or your explicit `-PolicyPath`.

## Restore

Every applied run that changes something creates a JSON backup in `backups/` unless `-NoBackup` is used for policy-only changes. When every selected setting is already in place, the run says so and changes no policy, backup, or profile files.

Preview a restore:

```powershell
.\Invoke-BraveDebloat.ps1 -UndoFromBackup .\backups\BraveDebloater-YYYYMMDD-HHMMSS-fff.json
```

Apply a restore:

```powershell
.\Invoke-BraveDebloat.ps1 -UndoFromBackup .\backups\BraveDebloater-YYYYMMDD-HHMMSS-fff.json -Apply
```

Every apply run that saves a backup ends with the exact restore arguments for it, ready to paste into PowerShell, or into `cmd.exe` when you ran `BraveDebloat.exe`. Because `BraveDebloat.exe` can run from either shell, a launcher run whose paths contain `%`, `!`, `$`, or a backtick lists the values instead, for you to quote. They include `-PolicyPath` and `-UserSid` when the run used them, and `-ProfileRoot` with the resolved profile folder whenever the backup holds profile files. Use `-UndoFromBackup Latest` to pick the newest backup in `-BackupDirectory`; the run prints which file it chose, so preview it before adding `-Apply`.

`Latest` undoes the most recent run that saved a backup. After several runs, go back to where you started with `Original`:

```powershell
.\Invoke-BraveDebloat.ps1 -UndoFromBackup Original
.\Invoke-BraveDebloat.ps1 -UndoFromBackup Original -Apply
```

`Original` reads every backup of one policy target in `-BackupDirectory` and restores the earliest saved value of each policy and profile preference. Profile preferences you changed after the last run stay as they are. It picks the target of `-PolicyPath` or `-UserSid` when you pass one, and otherwise the target of the newest backup. It prints how many backups it used and how many it left out. It cannot recover values from pruned backups or `-NoBackup` runs, and it stops if a backup in the folder cannot be read. Whole-file profile copies from v0.9.4 and earlier are left out with a warning; restore those by file name.

Restore validates the backup before it writes. Registry restores are limited to Brave policy keys, the recorded policy kind must match the recorded path (a Linux JSON backup only restores to the Linux managed file or your `-PolicyPath`, a macOS plist backup only to the managed plist or your `-PolicyPath`), and Linux JSON or macOS values are written back with the exact type the backup recorded. Profile file restores are limited to `Preferences` files under the selected `-ProfileRoot`; each backup keeps its own copies under `backups/profile-files/<backup-name>/`, and pruning only deletes copies inside the pruned backup's own folder.

Keep the backup JSON and its `profile-files/` tree together. You can move the whole backup folder. Undo restores individual preferences whose values still match what that run set. Later changes, including edits to those preferences, stay in the profile. If you delete a profile afterward, undo skips it and continues with the remaining profiles and policies. Undo rejects linked files or directories below the selected profile or backup root.

When running profile cleanup or undo with `sudo`, pass the real profile directory if your usual path contains a symlink. If an earlier backup recorded that link, pass its real directory with `-ProfileRoot` while the link still points there. Undo checks the recorded root and its files before changing policies.

Backups from v0.9.4 and earlier store whole `Preferences` files. Close Brave and run Undo with `-Apply` in a terminal. For each profile whose current settings differ from its saved copy, Undo shows the path and asks you to **Keep** or **Replace**. Press Enter to keep the current file, or enter `R` to replace it with the file from the backup. Either choice restores the eligible policies.

Before replacing a file, Undo saves its current contents in the backup folder and prints the recovery path. On Linux and macOS, each copy has its own private subfolder. If Undo cannot save a copy, it stops before changing policies or profiles. If your backup folder is read-only, copy the backup JSON and its `profile-files/` tree together to a writable folder and retry. To recover the settings from before Undo, close Brave and copy the recovery file back to the corresponding profile as `Preferences`.

Previews show the plan without prompting. Unattended runs keep current profile files by default. To replace all differing legacy files in a script, preview with `-RestoreLegacyProfileFiles`, then add `-Apply` when you are ready. Scripts that already use this flag now need a writable backup folder whenever they replace a file.

## Machine-wide mode

Windows and macOS default to current-user policy. On Windows, the account needs permission to write to `HKCU\Software\Policies\BraveSoftware\Brave` or create the missing keys. Some accounts can read `HKCU\Software\Policies` but cannot create keys there. A preview checks access without writing. If Windows denies access, Apply stops before creating a backup.

If you see this warning, run `whoami /user` in the affected account and stay signed in. Give the SID to an administrator and use the [target-user commands](#platform-support) below. Running PowerShell under a different administrator account without `-UserSid` targets that administrator's settings. `-Scope LocalMachine` affects everyone on the machine.

Previewing machine-wide policy works from a normal session and prints a note when the matching `-Apply` run will need elevation. To apply machine-wide policy on Windows, run PowerShell as administrator:

```powershell
.\Invoke-BraveDebloat.ps1 -Preset Extreme -Scope LocalMachine -Apply
```

Linux has no current-user policy location. Brave reads `/etc/brave/policies/managed/` for every user on the computer and treats those policies as mandatory. Every Linux run is therefore machine-wide: `-Scope` changes nothing there, and the output, reports, and backups show `Scope: LocalMachine`. Previews and `-Doctor` work from a normal session. Apply and undo write to `/etc/brave/policies/managed/BraveDebloater.json`, which needs root:

```powershell
sudo pwsh ./Invoke-BraveDebloat.ps1 -Preset Extreme -Apply
sudo pwsh ./Invoke-BraveDebloat.ps1 -UndoFromBackup Latest -Apply
```

## Platform support

Windows writes Brave policy values under the current-user or local-machine registry policy key.

To target another loaded Windows user's policy hive from an elevated PowerShell session, read that user's SID with `whoami /user` and pass it explicitly:

```powershell
.\Invoke-BraveDebloat.ps1 -Platform Windows -UserSid S-1-5-21-1000-2000-3000-1001 -Preset Extreme
.\Invoke-BraveDebloat.ps1 -Platform Windows -UserSid S-1-5-21-1000-2000-3000-1001 -Preset Extreme -Apply
```

The target is exactly `HKEY_USERS\<SID>\Software\Policies\BraveSoftware\Brave`. The hive must already be loaded, and restores require the same explicit `-UserSid`; `-PolicyPath` cannot authorize an `HKEY_USERS` restore. Pass that user's `-ProfileRoot` explicitly when also using `-IncludeProfilePreferences`.

macOS current-user runs write Recommended policies to the selected channel's defaults domain. The preview lists mandatory-only and unsupported policies that it skips. All 13 policies in `Standard` need a configuration profile. If an earlier run wrote a mandatory-only policy, the preview shows any stale local value that `-Apply` would back up and remove. Preferences supplied by an installed configuration profile belong to that profile.

To apply mandatory policies such as Wallet, export a configuration profile and install it. Installation requires an administrator account on the Mac. This command exports the supported Extreme policies.

```powershell
./Invoke-BraveDebloat.ps1 -Platform macOS -Scope LocalMachine -Preset Extreme -ExportPolicyPath ./brave.mobileconfig
```

Open `brave.mobileconfig` and install it in System Settings > General > Device Management. Restart that channel of Brave and open `brave://policy`. For Wallet, check that `BraveWalletDisabled` is true at the Mandatory level and open `brave://wallet` to verify its effect.

Install one profile per channel containing all the settings you want. Installing another BraveDebloater profile for that channel replaces the previous one. To undo, remove the corresponding BraveDebloater profile. Doctor also reports user-level profiles from older releases. If an organization manages the profile, ask its administrator to update it.

Linux writes JSON policy values to `/etc/brave/policies/managed/BraveDebloater.json`, a machine-wide, mandatory location (see [Machine-wide mode](#machine-wide-mode)). Other values in that file, including date strings, are kept as written. On PowerShell 7.0 to 7.4, which cannot keep date strings as text, apply and restore stop before changing a policy file that contains them.

For Android, export the policy JSON to your MDM. For iOS or iPadOS, import the exported plist dictionary as managed app configuration for Brave in your MDM. You can also export JSON for MDMs that accept that format. Brave documents mobile policies for Playlist, VPN, News, Talk, Rewards, and AI Chat on iOS.

Examples:

```powershell
.\Invoke-BraveDebloat.ps1 -Platform macOS -Preset Extreme -Apply
.\Invoke-BraveDebloat.ps1 -Platform Linux -Preset Extreme -Apply
.\Invoke-BraveDebloat.ps1 -Platform Windows -Preset Extreme -ExportPolicyPath .\brave-policy.reg
.\Invoke-BraveDebloat.ps1 -Platform Linux -Preset Extreme -ExportPolicyPath .\brave-policy.json
.\Invoke-BraveDebloat.ps1 -Platform iOS -OnlyFeature Rewards -ExportPolicyPath .\brave-ios.plist
.\Invoke-BraveDebloat.ps1 -Platform Android -OnlyFeature Rewards -ExportPolicyPath .\brave-android-mdm.json
```

Use `.reg` for the Windows registry, `.json` for Linux or Android, `.plist` for a policy dictionary, and `.mobileconfig` for a macOS configuration profile. Export only writes the named output file and needs no elevation. Adding `-Apply` to an export has no effect on the policy target.

Use `-PolicyPath` when testing, or when your managed Linux or macOS machine-wide policy file lives somewhere custom. It has no effect on Windows registry or macOS `defaults` targets, and the script says so. The path is recorded in full in backups, so a later restore matches even when you pass it as a relative path from another folder.

On Linux, a custom policy path can be a symbolic link. Apply records its real destination. Undo accepts the same link while it still points there. For a linked system policy path, inspect the destination and name the real file with `-PolicyPath`. Use the real path when restoring older backups that recorded a link.

## Brave channels

Profile preference cleanup targets Brave Stable by default. Use `-Channel` when you want the default profile path for Beta or Nightly:

```powershell
.\Invoke-BraveDebloat.ps1 -Channel Beta -IncludeProfilePreferences
.\Invoke-BraveDebloat.ps1 -Channel Nightly -IncludeProfilePreferences
```

On macOS, `-Channel` also selects the policy domain for apply, Doctor, and profile exports. Beta uses `com.brave.Browser.beta`, Nightly uses `com.brave.Browser.nightly`, and Stable uses `com.brave.Browser`. Undo uses the domain recorded in its backup. `-ProfileRoot` overrides the default profile folder.
