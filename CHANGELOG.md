# Changelog

## Unreleased

### 0.10 · Build 22

- Fix a stall when the Mac uses software H.264 encoding. A static desktop can now deliver the first picture and requested keyframes without waiting for more screen changes. Confirmed hardware encoding stays asynchronous.

### 0.10 · Build 21

This source preview pairs a Mac menu app with an iPad receiver. Build both from the same revision.

- Extend the desktop over Wi-Fi with automatic switching to a trusted USB connection for remembered devices.
- Click, drag, scroll and right-click from the iPad. Input pauses while the receiver recovers a stalled picture.
- Recover from incomplete video frames and stalled handshakes. Incomplete frames have a bounded memory budget.
- Discard stale approval responses and release held input when a session ends. Stop capture and encoding after loss of the last authorized route is detected.
- Stop Service and Quit both remove the virtual display. A subsequent launch can recover from an interrupted exit.

### Known limitations

Initial pairing requires a trusted LAN. Connection loss can take several seconds to detect. The menu app uses private macOS display APIs. The receiver UI is in Chinese. Remote keyboard input is disabled. Physical iPhone support, Apple Pencil pressure and the minimum OS versions still need verification.

See [setup](docs/06-quickstart.md) and [security](SECURITY.md) before installing.
