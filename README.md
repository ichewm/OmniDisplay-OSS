# OmniDisplay

**Use an iPad as a second Mac display over Wi-Fi or USB.** Drag a window off the edge of your Mac, then interact with it directly on the iPad.

[中文安装与排障](docs/quickstart-zh.md) · [Build and pair](docs/06-quickstart.md) · [How it works](docs/architecture.md) · [Changes](CHANGELOG.md)

![The Mac menu starts the display, connects an iPad over USB, switches to Wi-Fi when unplugged and returns to USB](docs/media/handoff.gif)

*Mac interface walkthrough using the app’s SwiftUI components and sample data. The interface is in Chinese. [View a still of the full menu](docs/media/menu.png).*

## Before you build

This is a self-hosted source preview. You need a Mac with full Xcode, the macOS and iOS SDKs, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and a trusted local network for first pairing. Use the same revision for both apps. There is no pre-signed installer.

| | Deployment target | Tested on |
| --- | --- | --- |
| Mac | macOS 13 | Apple silicon, macOS 26.6.2 |
| Receiver | iPadOS or iOS 17 | iPad 9, iPadOS 17.6.1 |

The minimum OS versions and physical iPhones still need testing. Virtual displays rely on private macOS APIs that may change across OS updates.

## Get a picture

From the repository root, generate both Xcode projects.

```bash
bash tools/setup.sh
```

1. Run the Mac menu app from Xcode. Grant Screen Recording and Accessibility, then select **启动服务** (Start Service).
2. Sign the receiver with your own team and a unique bundle ID. Run it on your iPad and allow local network access. See the [signing instructions](docs/06-quickstart.md#run-on-your-devices) for the exact projects.
3. Select your Mac on the iPad. Approve only the connection you initiated. **允许并记住** (Allow & Remember) enables automatic USB switching with a trusted data cable.
4. Arrange the new screen in **System Settings → Displays**. Move a window across the boundary you chose.

An approved receiver can see the virtual display and control the Mac pointer. Read the [trust and privacy notes](SECURITY.md) before pairing.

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

- [Architecture and source map](docs/architecture.md) covers the display helper, transport switch and input path.
- [Contributing and tests](CONTRIBUTING.md) explains local checks, hardware tests and reporting a bug. Start with `bash tests/run-tests.sh` on a Mac with Python 3.
- [Report a security concern privately](SECURITY.md#reporting). Keep sensitive details out of public issues.
- [Research references](docs/references.md) credits projects that informed the design.

## License

OmniDisplay is available under the [MIT License](LICENSE). Copyright © 2026 [ichewm](https://github.com/ichewm).
