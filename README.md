<p align="center"><img src="website/public/assets/hasp-icon.png" alt="" width="80"></p>
<h1 align="center">Hasp</h1>
<p align="center">A native Mac menu bar app for managing icons, audio, Bluetooth devices and Dark Mode.</p>
<p align="center">
  <strong><a href="https://github.com/gofenix/Hasp/releases/download/v0.2.2/Hasp-0.2.2-universal.zip">Download v0.2.2 (Universal ZIP)</a></strong> ·
  <a href="https://github.com/gofenix/Hasp/releases/tag/v0.2.2">Release notes</a> ·
  <a href="docs/README.zh-CN.md">简体中文</a>
</p>
<p align="center">macOS 26 or later · Apple silicon and Intel · Chinese interface</p>

Hasp 0.2.2 is signed with Developer ID and notarized by Apple.

<p align="center">
  <img src="docs/images/hasp-light.png" width="42%" alt="Hasp menu bar panel in light mode">
  <img src="docs/images/hasp-dark.png" width="42%" alt="Hasp menu bar panel in dark mode">
  <br><sub>Light and dark modes in a development build with sample devices. The released version may look different.</sub>
</p>

## What you can do

- **Declutter your menu bar.** Pin icons you use often, hide the rest and type to find a hidden item when you need its menu.
- **Switch headphones.** Select a paired Bluetooth headset to connect it and route audio to it. Choose a microphone separately or check battery levels when the device reports them.
- **Schedule Dark Mode.** Switch manually, set a daily schedule or follow local sunrise and sunset.
- **Keep your Mac awake.** Pick 30 minutes, one hour or two hours, or keep it awake until you turn the option off.

## Install Hasp

1. Download the ZIP above. Run `shasum -a 256 ~/Downloads/Hasp-0.2.2-universal.zip` and compare the result with [SHA256SUMS.txt](https://github.com/gofenix/Hasp/releases/download/v0.2.2/SHA256SUMS.txt).
2. Unzip it, move the entire `Hasp.app` to Applications and launch it from there.
3. Click Hasp in the menu bar. Open **设置 → 权限** (Settings → Permissions) to enable the features you want.

Menu bar management uses Accessibility. On macOS 27, folding icons also requires Full Disk Access to read and update the menu bar configuration. Other controls work without that access. See [compatibility and testing limits](docs/compatibility.md).

Bluetooth access lets Hasp manage previously paired devices. Pair new devices in macOS first. Changing appearance uses Automation for System Events. Location is optional for local sunrise and sunset.

## Check for updates

Open **设置 → 通用 → 软件更新** (Settings → General → Software Update) and click **检查更新** (Check for Updates). Hasp checks GitHub for the latest stable release only when you ask. If an update is available, click **查看新版** (View Release) to open the release page, then download and install it manually.

## Feedback and development

[Report an issue](https://github.com/gofenix/Hasp/issues) with your macOS version, Hasp version and steps to reproduce. Remove personal details such as device names and addresses from screenshots and logs.

[Build, test and diagnose Hasp](docs/development.md) · [Website source](website)

The source is public. No project-wide license has been selected. See [third-party notices for the website](website/THIRD_PARTY_NOTICES.md).
