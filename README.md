<p align="center">
  <img src="docs/site/mark.svg" width="64" alt="">
</p>
<h1 align="center">OmniDisplay</h1>
<p align="center">
  <strong>Turn your iPad into a second Mac display over USB or Wi-Fi.</strong><br>
  用 iPad 扩展 Mac 桌面，支持 USB、Wi-Fi 和触控操作。
</p>
<p align="center">
  <a href="https://ichewm.github.io/OmniDisplay-OSS/?lang=en#demo"><b>Try the demo</b></a> ·
  <a href="https://ichewm.github.io/OmniDisplay-OSS/?lang=zh#demo"><b>中文体验</b></a> ·
  <a href="https://github.com/ichewm/OmniDisplay-OSS/releases">Releases</a> ·
  <a href="docs/06-quickstart.md">Build and pair</a> ·
  <a href="docs/quickstart-zh.md">中文安装指南</a>
</p>

[![A Mac and iPad arranged side by side with an extended mountain landscape. Try moving a window between them.](docs/site/display.svg)](https://ichewm.github.io/OmniDisplay-OSS/#demo)

<p align="center">
  <a href="https://github.com/ichewm/OmniDisplay-OSS/actions/workflows/check.yml"><img src="https://github.com/ichewm/OmniDisplay-OSS/actions/workflows/check.yml/badge.svg?branch=main" alt="Source checks"></a>
</p>

Drag a reference window onto your iPad while you work on your Mac. Keep speaker notes next to a presentation, or put a live preview beside your editor. Tap, drag and scroll directly on the extra screen.

## Choose how to install

| Path | What you need |
| --- | --- |
| [Release assets](docs/packages.md) · [免编译安装](docs/packages-zh.md) | Matching Mac ZIP and iPad IPA, a local Mac signing identity and a way to sign the IPA for your iPad. |
| [Source](docs/06-quickstart.md) · [源码安装](docs/quickstart-zh.md) | Xcode and XcodeGen. Use this path for source-only releases including v0.10.0. |

Check [Releases](https://github.com/ichewm/OmniDisplay-OSS/releases) for available files. Both packages are **unsigned**. The Mac app is unnotarized. Verify the checksums before signing. 两端预编译附件需要自行签名，请先核对校验值。

Use the same version for both apps and a trusted local network for first pairing.

| | Deployment target | Tested on |
| --- | --- | --- |
| Mac | macOS 13 | Apple silicon, macOS 27.2.1 |
| Receiver | iPadOS or iOS 17 | iPad 9, iPadOS 17.6.1 |

The minimum OS versions and physical iPhones still need testing. Virtual displays rely on private macOS APIs that may change across OS updates.

## Build from source

Clone the source and generate both Xcode projects. If you [downloaded the ZIP](https://github.com/ichewm/OmniDisplay-OSS/archive/refs/heads/main.zip), run only the last command from the extracted folder.

```bash
git clone https://github.com/ichewm/OmniDisplay-OSS.git
cd OmniDisplay-OSS
bash tools/setup.sh
```

1. Run the Mac menu app from Xcode. Grant Screen Recording and Accessibility, then select **启动服务** (Start Service).
2. Sign the receiver with your own team and a unique bundle ID. Run it on your iPad and allow local network access. See the [signing instructions](docs/06-quickstart.md#run-on-your-devices) for the exact projects.
3. Select your Mac on the iPad. Approve only the connection you initiated. **允许并记住** (Allow & Remember) enables automatic USB switching with a trusted data cable.
4. Arrange the new screen in **System Settings → Displays**. Move a window across the boundary you chose.

An approved receiver can see the virtual display and control the Mac pointer. Read the [trust and privacy notes](SECURITY.md) before pairing.

<details>
<summary>See the Mac menu switch between USB and Wi-Fi</summary>

![Mac controls during startup, pairing, cable removal and reconnection](docs/media/handoff.gif)

This walkthrough uses real SwiftUI components with sample values. The interface is in Chinese. [View the full menu](docs/media/menu.png).

</details>

## Use the display

| On the iPad | On the Mac |
| --- | --- |
| Tap with one finger | Left-click |
| Drag with one finger | Drag |
| Scroll with two fingers | Scroll |
| Tap with two fingers | Right-click |

If the picture stalls, touch pauses until a fresh image is displayed. Resume any interrupted drag after the picture returns. The Mac rejects remote keyboard events. Apple Pencil pressure still needs device testing.

**停止服务** (Stop Service) removes the virtual display and leaves the menu available. **退出** (Quit) also closes the app after checking that the display is gone. After a force-quit, reopen the app to recover a surviving helper.

## Development

- [Changelog](CHANGELOG.md) and current hardware limitations.

- [Architecture and source map](docs/architecture.md) covers the display helper, transport switch and input path.
- [Contributing and tests](CONTRIBUTING.md) explains local checks, hardware tests and reporting a bug. Start with `bash tests/run-tests.sh` on a Mac with Python 3.
- [Report a security concern privately](SECURITY.md#reporting). Keep sensitive details out of public issues.
- [Research references](docs/references.md) credits projects that informed the design.

## License

OmniDisplay is available under the [MIT License](LICENSE). Copyright © 2026 [ichewm](https://github.com/ichewm).
