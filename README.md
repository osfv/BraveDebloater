<div align="center">

<img src="assets/icons/debloater.png" alt="" width="150" />

<h1>BraveDebloater</h1>

**Turn off the parts of Brave you don't use. Undo it whenever you want.**

[![Latest release](https://img.shields.io/github/v/release/osfv/BraveDebloater?style=flat-square&color=FB542B&label=release)](https://github.com/osfv/BraveDebloater/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/osfv/BraveDebloater/ci.yml?branch=main&style=flat-square&label=tests)](https://github.com/osfv/BraveDebloater/actions/workflows/ci.yml)
[![License](https://img.shields.io/github/license/osfv/BraveDebloater?style=flat-square&label=license&color=555)](LICENSE)

[Quick start](#quick-start) · [Presets](#presets) · [Turn off one feature](#turn-off-one-feature) · [Usage guide](docs/usage.md) · [Website](https://bravedebloater.tersa.tech)

<img src="assets/screenshots/before-after.webp" alt="Brave's new tab page before and after the Standard preset. Before: Rewards, Wallet and Leo buttons in the toolbar and a Rewards card on the page. After: those are gone and Shields stays." width="720" />

</div>

BraveDebloater is a free PowerShell script for Windows, macOS, and Linux. It switches off Rewards, Wallet, VPN, Leo AI, News, telemetry, and other extras with Brave's own enterprise policies.

- **Preview first.** You see each change before it happens. Brave stays as it is until you add `-Apply`.
- **Easy to undo.** The script saves a backup before it changes anything, and one command restores it.
- **Shields and updates stay on.** The script refuses to turn off Brave Shields, Safe Browsing, or browser updates.

## Quick start

**1. Install.** Open PowerShell and paste this. It downloads the latest release and checks its hash.

```powershell
irm https://raw.githubusercontent.com/osfv/BraveDebloater/main/install.ps1 | iex
```

Then open PowerShell in the folder it prints.

**2. Preview the changes.**

```powershell
.\Invoke-BraveDebloat.ps1
```

**3. Apply them,** then restart Brave.

```powershell
.\Invoke-BraveDebloat.ps1 -Apply
```

> [!IMPORTANT]
> The default preset is `Extreme`. It also turns off address and card autofill, translation, and search suggestions. For a lighter cleanup, add `-Preset Standard` to both commands.

**Changed your mind?** This restores the backup from your last run:

```powershell
.\Invoke-BraveDebloat.ps1 -UndoFromBackup Latest -Apply
```

If you applied more than once, use `Original` in place of `Latest` to go back to the earliest values in your backups.

<details>
<summary><b>Linux: apply and undo need <code>sudo</code></b></summary>

<br>

You need [PowerShell 7](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-linux). Previews work without root. Changes apply to every user on the computer.

```powershell
sudo pwsh ./Invoke-BraveDebloat.ps1 -Apply
sudo pwsh ./Invoke-BraveDebloat.ps1 -UndoFromBackup Latest -Apply
```

</details>

<details>
<summary><b>macOS: use a configuration profile for the full cleanup</b></summary>

<br>

You need [PowerShell 7](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-macos). On a Mac, `-Apply` can only set a few options, such as search suggestions and translation. Rewards, Wallet, and everything else in `Standard` need a profile, so export one:

```powershell
./Invoke-BraveDebloat.ps1 -Preset Standard -ExportPolicyPath ./brave.mobileconfig
```

Open the file, install it in **System Settings > General > Device Management**, and restart Brave. It applies to every user on the Mac. To undo, remove the profile there.

For Brave Beta or Nightly, add `-Channel Beta` or `-Channel Nightly`.

</details>

<details>
<summary><b>Other ways to install</b></summary>

<br>

With [Scoop](https://scoop.sh) on Windows:

```powershell
scoop install https://raw.githubusercontent.com/osfv/BraveDebloater/main/packaging/scoop/bravedebloater.json
```

Scoop adds a `bravedebloat` command that works from any folder. Use it in place of `.\Invoke-BraveDebloat.ps1`, for example `bravedebloat -Apply`.

Or download the zip from the [latest release](https://github.com/osfv/BraveDebloater/releases/latest). The [install guide](docs/install.md) covers updates, custom folders, and how to verify a download.

</details>

## See it run

[![A 34-second Linux demo: preview the Standard preset, apply it, check brave://policy, and undo it](assets/videos/bravedebloater-linux-demo.gif)](assets/videos/bravedebloater-linux-demo.mp4)

<div align="center"><a href="assets/videos/bravedebloater-linux-demo.mp4">Watch the full 87-second demo</a></div>

## Presets

Pick one with `-Preset`, for example `.\Invoke-BraveDebloat.ps1 -Preset Standard`.

| Turns off | Standard | High | Extreme |
| --- | :---: | :---: | :---: |
| Rewards, Wallet, VPN, Leo AI, News, Talk, Playlist | ✅ | ✅ | ✅ |
| Email Aliases, Speedreader, Wayback prompts | ✅ | ✅ | ✅ |
| Brave telemetry | ✅ | ✅ | ✅ |
| Chromium metrics and URL data collection | | ✅ | ✅ |
| Search suggestions, page preloading, online spellcheck | | ✅ | ✅ |
| Promotions, new tab cards, media recommendations, Browser Labs | | | ✅ |
| Shopping list, QR codes, Google side panel, background mode | | | ✅ |
| Address and card autofill, payment checks, translation | | | ✅ |

`High` and `Extreme` also keep Brave's privacy features on, such as Global Privacy Control and tracking link cleanup.

**Add-ons** work with any preset:

- `-LockShields` keeps ad blocking and the other main Shields defaults on by policy.
- `-IncludeProfilePreferences` also hides sponsored new tab images and some toolbar buttons. Close Brave first.
- `-DnsOverHttps` sets [secure DNS](docs/usage.md#dns-control) with a resolver you choose.

## Turn off one feature

Use `-OnlyFeature` with one or more names. This previews the change. Add `-Apply` to make it.

```powershell
.\Invoke-BraveDebloat.ps1 -OnlyFeature Rewards,Wallet
```

| Name | Turns off |
| --- | --- |
| `Rewards` | Brave Rewards and BAT prompts |
| `Wallet` | Brave Wallet, its toolbar icon, and its prompts |
| `VPN` | Brave VPN buttons and offers |
| `LeoAI` | Leo AI chat |
| `News` | Brave News on the new tab page |
| `Talk` | Brave Talk |
| `Playlist` | Brave Playlist |
| `BraveTelemetry` | Brave's analytics, stats ping, and Web Discovery |
| `ChromiumTelemetry` | Chromium metrics and URL data collection |

To see all the names, run `.\Invoke-BraveDebloat.ps1 -ListFeatures`. To use a preset but keep something, add `-ExcludeFeature News,LeoAI`.

Prefer clicking? Choose features on the [website](https://bravedebloater.tersa.tech) and copy the command.

## Handy commands

| To do this | Add this to `.\Invoke-BraveDebloat.ps1` |
| --- | --- |
| Check what is set now | `-Doctor` |
| Answer yes or no for each feature | `-Customize` |
| Save an HTML report | `-ReportPath .\brave-report.html` |
| List your backups | `-ListBackups` |
| Apply for all Windows users, as administrator | `-Scope LocalMachine -Apply` |

The [usage guide](docs/usage.md) explains every option.

## Questions

<details>
<summary><b>Why use policies instead of Brave's settings?</b></summary>

<br>

Brave can reset or promote features again after an update. It reads policies on each start, so your choices stick. You can check them at `brave://policy`.

</details>

<details>
<summary><b>Why does Brave say it is managed by my organization?</b></summary>

<br>

Brave shows that message when it finds policies, including the ones you set with this script. It goes away when you undo the changes, unless something else on your computer also sets Brave policies.

</details>

<details>
<summary><b>What does it change on my computer?</b></summary>

<br>

- **Windows:** Brave's policy keys in the registry
- **macOS:** Brave's policy settings for your account, or a configuration profile you install
- **Linux:** one JSON file in `/etc/brave/policies/managed/`
- **Android and iOS:** nothing directly. It exports a file for your device manager.

With `-IncludeProfilePreferences`, it also edits the `Preferences` file in each Brave profile. It does not patch Brave, remove extensions, or edit your hosts file.

</details>

<details>
<summary><b>Where do the policies come from?</b></summary>

<br>

Brave's [Group Policy documentation](https://support.brave.app/hc/en-us/articles/360039248271-Group-Policy) and [policy templates](https://brave-browser-downloads.s3.brave.com/latest/policy_templates.zip). The [validation notes](docs/debloatable-validation.md) list the template version and the reasons behind each choice.

</details>

## Project

[Changelog](CHANGELOG.md) · [Roadmap](ROADMAP.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT license](LICENSE)

Found a bug? [Open an issue](https://github.com/osfv/BraveDebloater/issues/new/choose).

<div align="center">

<br>

<a href="https://www.producthunt.com/products/bravedebloater?embed=true&amp;utm_source=badge-featured&amp;utm_medium=badge&amp;utm_campaign=badge-bravedebloater"><img alt="BraveDebloater on Product Hunt" height="44" src="https://api.producthunt.com/widgets/embed-image/v1/featured.svg?post_id=1254570&amp;theme=dark&amp;t=1789727875338"></a>
&nbsp;
<a href="https://trendshift.io/repositories/42996?utm_source=trendshift-badge&amp;utm_medium=badge&amp;utm_campaign=badge-trendshift-42996"><img alt="BraveDebloater on Trendshift" height="44" src="https://trendshift.io/api/badge/trendshift/repositories/42996/daily?language=PowerShell"></a>
&nbsp;
<a href="https://peerpush.com/p/bravedebloater"><img alt="BraveDebloater on PeerPush" height="44" src="https://peerpush.com/p/bravedebloater/badge.png"></a>

<sub>BraveDebloater is not affiliated with or endorsed by Brave Software.</sub>

</div>
