# Debloatable Source Validation

BraveDebloater only adds policy names that can be checked against Brave's own policy sources.

## Source Files

Official sources used for this pass:

- Brave Help Center, Group Policy, updated February 12, 2026: https://support.brave.app/hc/en-us/articles/360039248271-Group-Policy
- Latest Brave policy templates zip: https://brave-browser-downloads.s3.brave.com/latest/policy_templates.zip

Downloaded template evidence:

- Template version: `160.1.104.26`
- Archive `VERSION` entry timestamp: December 25, 2026
- Checked files: `VERSION`, `windows/admx/brave.admx`, and `windows/admx/en-US/brave.adml`

Targeted Reddit, Brave Community, and GitHub searches did not produce a newer or more authoritative debloatable-policy source than Brave's Help Center and template zip.

## What Changed

The manifest version in `config/policies.json` changed from `155.1.99.2` to `156.1.99.33`. The new template deprecates `AutofillCreditCardEnabled` and `AutofillAddressEnabled`. The `Autofill` feature and Extreme/Aggressive presets now use `AutofillSettings` with this rule:

```json
[{"url_pattern":"*","blocked_types":["contact_info","payments"]}]
```

`AutofillSettings` requires mandatory policy. On macOS, install the exported configuration profile to apply it.

The ADML documents `*` as matching all URLs and `contact_info`/`payments` as blocking both filling and saving those data types. This preserves the address/card cleanup without also blocking identity documents, travel, or shopping data. The ADMX stores the rule as JSON text in a registry `REG_SZ`; Linux and Android exports use a native JSON array, and macOS uses a plist array of dictionaries. The manifest type `Json` selects these platform-specific representations.

The snapshot also records the newly added `AutofillGenAiSettings` and `LaunchOnStartupEnabled` policies. Neither is added to a preset in this update.

These official-template policies were added in the `153.1.96.44` pass because they match BraveDebloater's scope:

- `EmailAliasesEnabled = 0`

These official-template policies back the opt-in `-DnsOverHttps` add-on and are never part of a preset. Their values come from the command line, not from the manifest:

- `DnsOverHttpsMode`: a string enum in the ADMX (`off`, `automatic`, `secure`). The manifest `dnsControl.modes` map is checked against that enum.
- `DnsOverHttpsTemplates`: a `text` policy holding one or more `https://` DoH URI templates separated by spaces. `Secure` requires it; `Off`, `Automatic` without templates, and `Unmanaged` remove a leftover copy so an old custom resolver does not keep applying.

The manifest's `deprecatedPolicies` list records names that must stay out of active presets. The current template places `PrivacySandboxPromptEnabled`, `PromotionalTabsEnabled`, `IPFSEnabled`, `AutofillCreditCardEnabled`, and `AutofillAddressEnabled` under `DeprecatedPolicies`. `PromotionsEnabled = 0` remains the supported policy for promotional content. Dry-run lists leftover values for removal; apply backs them up and removes them from the selected policy target. Restore still accepts the old Autofill policy names, so both earlier backups and backups from the migration can restore their original values.

Structured backup values are accepted only for manifest policies of type `Json` and only for JSON/plist targets. Windows backups keep the exact original registry string. Empty, single-entry, and multi-entry JSON arrays must retain their shape through apply and undo.

These official-template policies were checked and left out:

- `TorDisabled`: disables a privacy feature instead of removing bloat.
- `DefaultBraveRemember1PStorageSetting`: changes storage behavior instead of removing an extra surface.
- `BraveShieldsDisabledForUrls` and `BraveShieldsEnabledForUrls`: Shield URL lists stay blocked by the safety rules.

`safety.allowedValues` in the manifest lists the values that keep a protection on. They were checked against the `160.1.104.26` ADMX on December 25, 2026:

- `SafeBrowsingProtectionLevel`: `0` turns Safe Browsing off, `1` is standard, `2` is enhanced. The older `SafeBrowsingEnabled` is deprecated; `0` turns it off. The tool never writes either one. Doctor judges them by value.
- `DefaultBraveAdblockSetting`: `1` allows ads, `2` blocks them.
- `DefaultBraveFingerprintingV2Setting`: `1` turns protection off, `3` is standard.
- `DefaultBraveHttpsUpgradeSetting`: `1` allows HTTP, `2` requires HTTPS, `3` prefers HTTPS.
- `DefaultBraveReferrersSetting`: `1` allows permissive referrers, `2` caps them.

## Profile Preferences

Brave's policy template has no policy for sponsored new tab images, so the `NewTabBackgrounds` feature stays a profile preference patch. Its paths were checked against the Brave source (`brave/brave-core`, branches `1.95.x` to `1.101.x` and `master`, November 27, 2026):

- `brave.brave_ads.sponsored.enabled` (`kSponsoredEnabled` in `components/brave_ads/core/public/prefs/pref_names.h`, default `true`) decides whether the new tab page shows sponsored images and sponsored sites. It exists from `1.96.x` on. The patch sets it to `false` and creates it when missing.
- `brave.new_tab_page.show_branded_background_image` is the preference older builds read. From `1.96.x` on, `MigrateObsoleteProfilePrefs` in `components/ntp_background_images/common/view_counter_pref_registry.cc` copies it into `brave.brave_ads.sponsored.enabled` on launch and deletes it. A tester saw Brave 1.100.59 delete it. The patch now sets it only in profiles that still have it, so current Brave no longer gets a preference it deletes, and previews stop planning the same change on every run. `brave.new_tab_page.show_sponsored_sites` is handled the same way: the migration sets the new preference to the old images value AND the old sites value, with a missing one counted as on, so a stored old value left on would switch sponsored content back on at the first launch after an update.
- Known gap: Brave older than 1.96 does not read `brave.brave_ads.sponsored.enabled`. A profile there that never stored the old image preference keeps sponsored images until Brave updates, then the new preference applies. Creating the old preference for those profiles would bring back the delete-on-launch behavior in every current Brave.
- `brave.new_tab_page.show_background_image` (`kNewTabPageShowBackgroundImage`) is still registered and unchanged.

`scripts/Test-PolicyManifest.ps1` fails if the sponsored patch stops creating `brave.brave_ads.sponsored.enabled` or starts creating the deleted preference again.

## Platform Notes

The Brave ADMX supplies the desktop policy names and value types. For macOS, the release definitions also supply `supported_on` and `features.can_be_recommended`. The manifest records the resulting exceptions in `macOSPolicySupport`. Check these lists when updating the template version. [Brave 1.102.46 policy definitions](https://github.com/brave/brave-core/tree/v1.102.46/components/policy/resources/templates/policy_definitions/BraveSoftware) · [Chromium 159.0.8154.34 policy definitions](https://github.com/chromium/chromium/tree/159.0.8154.34/components/policy/resources/templates/policy_definitions)

For this release, six manifest policies support the Recommended level on macOS. Current-user runs can set these through `defaults`. All 13 Standard policies, both DNS controls, and the Shield baseline require a configuration profile. `BackgroundModeEnabled` supports Windows and Linux only, so it is skipped even in a macOS profile export. [Brave Wallet policy](https://github.com/brave/brave-core/blob/v1.102.46/components/policy/resources/templates/policy_definitions/BraveSoftware/BraveWalletDisabled.yaml) · [Background mode policy](https://github.com/chromium/chromium/blob/159.0.8154.34/components/policy/resources/templates/policy_definitions/Miscellaneous/BackgroundModeEnabled.yaml)

`Android` is marked `mdm-no-template`. Brave documents Android as MDM-controlled and says it does not currently provide MDM templates for Android.

`iOS` is limited to the Brave-documented mobile policy list:

- `BravePlaylistEnabled`
- `BraveVPNDisabled`
- `BraveNewsDisabled`
- `BraveTalkDisabled`
- `BraveRewardsDisabled`
- `BraveAIChatEnabled`

iOS/iPadOS export validation now reads that allow-list from the manifest instead of a hardcoded list.

## New Check

`scripts/Test-LatestPolicyTemplates.ps1` validates a downloaded official template zip.

It checks that:

- the zip `VERSION` is not older than the manifest version. A newer zip passes with a warning because the `latest` download moves with every Brave release; pass `-RequireVersionMatch` for release checks that must match exactly;
- every manifest policy exists in `windows/admx/brave.admx` and is not under `DeprecatedPolicies`;
- each macOS-supported policy's recommended status matches the corresponding ADMX recommended entry;
- every manifest `DWord` value fits the ADMX definition: `0`/`1` only for boolean policies (`enabledValue`/`disabledValue`), and other values only when listed as an `enum` item or inside the `minValue`/`maxValue` range of a `decimal` element. This matters because the Linux JSON and macOS plist writers emit `0`/`1` as booleans, which Brave rejects for integer policies;
- every manifest `String` policy is a `text` element in the ADMX, or a string `enum` that lists the manifest value;
- every manifest `Json` policy contains an array or object and has an ADMX text element for its serialized registry value; the local manifest check also verifies the exact Autofill rule;
- every `dnsControl` mode value is listed by the ADMX enum for `dnsControl.modePolicy`, and `dnsControl.templatesPolicy` exists in the template;
- every `deprecatedPolicies` name is absent from the ADMX template, or still present only under `DeprecatedPolicies` / `deprecated="true"`;
- every iOS allow-listed policy is defined in the manifest.

`scripts/Test-Behavior.ps1` also validates target-user registry safety. It checks that `-UserSid` builds only the exact Brave policy path under `HKEY_USERS`, rejects path-like SID input and non-Windows or machine-scope combinations, requires elevation for apply target construction, and requires the same explicit SID to preview a restore.

On Windows, preview another loaded user's policy target before applying it from an elevated session:

```powershell
.\Invoke-BraveDebloat.ps1 -Platform Windows -UserSid S-1-5-21-1000-2000-3000-1001 -Preset Extreme
.\Invoke-BraveDebloat.ps1 -Platform Windows -UserSid S-1-5-21-1000-2000-3000-1001 -Preset Extreme -Apply
```

The target is exactly `HKEY_USERS\<SID>\Software\Policies\BraveSoftware\Brave`. The user hive must already be loaded, and restore requires the same explicit `-UserSid`; `-PolicyPath` cannot authorize an `HKEY_USERS` restore. If profile preference cleanup is requested too, pass that user's `-ProfileRoot` explicitly.

## Validation Commands

Download the current Brave template zip:

```powershell
curl -L -o /tmp/brave-policy-templates.zip https://brave-browser-downloads.s3.brave.com/latest/policy_templates.zip
```

Run the source-backed template check:

```powershell
pwsh -NoProfile -File ./scripts/Test-LatestPolicyTemplates.ps1 -TemplateZipPath /tmp/brave-policy-templates.zip
```

Run the local checks:

```powershell
pwsh -NoProfile -File ./scripts/Test-PolicyManifest.ps1
pwsh -NoProfile -File ./scripts/Test-Behavior.ps1
```

The template validator uses a local zip file on purpose. CI can download the current zip before running it, but normal offline checks do not need network access.
