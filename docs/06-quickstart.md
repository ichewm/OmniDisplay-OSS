# Build and pair OmniDisplay

[Interactive demo](https://ichewm.github.io/OmniDisplay-OSS/?lang=en#demo) · [中文安装与排障](quickstart-zh.md)

**Already have a ZIP and IPA?** [Verify and sign the packages](packages.md), then skip to [first connection](#first-connection). For releases without those files, continue below.

## Build from source

Run commands from the repository root. Install full Xcode with the macOS and iOS SDKs, open it once to finish component setup, then install [XcodeGen](https://github.com/yonaskolb/XcodeGen). With Homebrew, use `brew install xcodegen`. Python 3 is needed for the tests.

```bash
bash tools/setup.sh
```

The script checks the SDKs and generates both projects. It leaves signing and account settings alone. If your Xcode is in a different location, set `DEVELOPER_DIR` to its `Contents/Developer` directory in this shell before running the script.

The generated projects are local files. Regenerate after adding files or editing a project specification. XcodeGen replaces edits to generated projects. To keep signing choices, copy [the example](../Config/Receiver.local.xcconfig.example) to `Config/Receiver.local.xcconfig` and replace both placeholders with your Team ID and a unique bundle identifier. For the Mac, use `Config/Mac.local.xcconfig` if you need a local team or identity override. Both local files are ignored by Git. Keep the same identifiers for future installs and leave the shared version settings unchanged.

## Compile without installing

```bash
swift build -c release --package-path mac/OmniDisplayAgent
(cd mac/OmniDisplayApp && xcodebuild -project OmniDisplayApp.xcodeproj -scheme OmniDisplayApp -configuration Release -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO build)
(cd ios/OmniDisplayReceiver && xcodebuild -project OmniDisplayReceiver.xcodeproj -scheme OmniDisplayReceiver -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build)
```

## Run on your devices

1. Open `mac/OmniDisplayApp/OmniDisplayApp.xcodeproj`. Select My Mac and a local development signing identity in Xcode. Run the menu app. Grant Screen Recording and Accessibility in System Settings when prompted. Keep the signing identity stable across builds to preserve permissions.
2. Open `ios/OmniDisplayReceiver/OmniDisplayReceiver.xcodeproj`. Under Signing & Capabilities select your own Personal Team and a unique receiver bundle identifier. Connect and unlock the device, enable Developer Mode if requested, select it as the destination and run. When personal signing expires, build and run again with the same account.
3. Start the Mac service. Put both devices on the same trusted local network and grant Local Network permission on the receiver. Select the Mac in Nearby Macs. On the Mac approve only the device you recognize.
4. Return, Escape and the timeout reject the request once. **This Time** grants the current connection only. **Allow & Remember** saves the credential and enables switching to a trusted USB data connection. First pairing requires Wi-Fi. To switch back, unplug the cable with Wi-Fi available.

Approval lets the receiver view the virtual screen and use touch or a stylus for pointer input, including right-click and scrolling. The Mac rejects remote keyboard events. If the saved credential cannot be verified silently, look for the OmniDisplay pairing dialog on a local Mac display. Confirm only your own request. Choose **Allow & Remember** to save a new credential.

## First connection

In **System Settings → Displays**, arrange the virtual display beside your Mac. Move a window across the shared edge. Tap to click, drag with one finger, scroll with two fingers and tap with two fingers for a right-click.

[Mac menu preview](media/menu.png) · **启动服务** starts the service. **排列显示器** opens display arrangement. **设置** opens quality and frame-rate settings. **停止服务** removes the screen. **退出** quits the app.

The receiver pauses touch during picture recovery. A low FPS reading on an unchanged desktop is expected. Move a window while checking the counter.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Service fails to start | Check the menu for the failed step. For an incomplete identity, restore the matching certificate and key together. For listener failures, check network access, Bonjour and UDP settings before retrying |
| Mac busy or approval timed out | Disconnect the other receiver. Retry from Nearby Macs and respond to the Mac prompt within 30 seconds |
| Cannot verify or remember a device | Unlock the Mac and retry. Choose **This Time** for temporary access if the Mac cannot save a new pairing |
| Recovering the picture | Input pauses until the receiver displays a fresh image. It requests keyframes and reconnects if needed. Restart any interrupted drag once the picture returns |
| No Mac appears | Check Local Network permission, network isolation, firewall and the menu app. Discovery retries up to three times. Tap 重新搜索 to retry manually |
| Permission warning | Screen Recording and Accessibility for the running build. Reopen after a permission change |
| No approval dialog | Remove the device from Permanently Denied in the Mac panel |
| Mac identity changed | Compare the full SHA-256 fingerprint on the receiver with OmniDisplay Settings on the Mac. Only after confirming the change and matching both values, long-press the Mac and choose Forget to pair again |
| Wrong display position | Move the monitor in System Settings → Displays |
| No picture after an update | Verify both apps were built from the same revision and reconnect |
| Exiting | Stop Service removes the display. Quit does the same and then exits the menu app. Wait for completion before relaunching |

### Diagnostic logs

In Xcode, edit the relevant scheme under **Run → Arguments**. For the Mac add the environment variable `OMNIDISPLAY_LOG_LEVEL` with value `info`. For the receiver add the two launch arguments `-omnidisplay.logLevel` and `info`. Relaunch to reproduce once. Disable the overrides and relaunch to restore default file logging (Debug uses debug, Release uses error). See [local files and privacy](../SECURITY.md#local-files).

For reports, include the OS versions, build revision, selected transport, steps and observed result. Remove device names, addresses, fingerprints, identifiers and private content before sharing any log excerpts.
