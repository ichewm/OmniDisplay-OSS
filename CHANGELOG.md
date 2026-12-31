# Changelog

## 0.10.1 · Build 24

- Added the project icon to both public Xcode projects and pinned the reviewed images in source checks.
- Added unsigned receiver IPA and universal Mac ZIP packaging, archive validation and local signing instructions in [English](docs/packages.md) and [Chinese](docs/packages-zh.md).
- Added a release workflow with artifact-only runs by default and an explicit draft option. No change to the streaming protocol or input behavior.

## 0.10.0 · Build 23

Build the Mac menu app and iPad receiver from the same source. Both report version 0.10 (23). See the [English guide](docs/06-quickstart.md) or [中文安装指南](docs/quickstart-zh.md) for signing and pairing.

### Pairing and reconnecting

- The Mac checks saved credentials without opening a system Keychain prompt. A remembered iPad can reconnect after the previous session expires.
- If verification fails, OmniDisplay asks for explicit approval on a local Mac display. The pairing dialog skips the OmniDisplay virtual screen even when it is the primary display.
- A failed save preserves the previous pairing. The receiver now directs you to the Mac pairing dialog when approval is pending.

### 0.10 · Build 22

- Fix a stall when the Mac uses software H.264 encoding. A static desktop can now deliver the first picture and requested keyframes without waiting for more screen changes. Confirmed hardware encoding stays asynchronous.

### 0.10 · Build 21

- Extend the desktop over Wi-Fi with automatic switching to a trusted USB connection for remembered devices.
- Click, drag, scroll and right-click from the iPad. Input pauses while the receiver recovers a stalled picture.
- Recover from incomplete video frames and stalled handshakes. Incomplete frames have a bounded memory budget.
- Discard stale approval responses and release held input when a session ends. Stop capture and encoding after loss of the last authorized route is detected.
- Stop Service and Quit both remove the virtual display. A subsequent launch can recover from an interrupted exit.

### Known limitations

Initial pairing requires a trusted LAN. Connection loss can take several seconds to detect. The menu app uses private macOS display APIs. The receiver UI is in Chinese. Remote keyboard input is disabled. Physical iPhone support, Apple Pencil pressure and the minimum OS versions still need verification.

See [setup](docs/06-quickstart.md) and [security](SECURITY.md) before installing.
