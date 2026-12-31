# Install from release assets

[中文说明](packages-zh.md) · [Build from source](06-quickstart.md) · [Releases](https://github.com/ichewm/OmniDisplay-OSS/releases)

Choose **one release** for both devices. If it has only source archives, as in v0.10.0, use the source guide. The optional packages save you compiling the apps. You still control signing on both devices.

## Verify before opening

Download the Mac ZIP, receiver IPA and `SHA256SUMS.txt` from the original release. Keep Safari from automatically expanding the ZIP. In that folder run the following commands and compare **both** values with the matching filenames in the release checksum list. Stop on any mismatch. When you also have the project’s `-source.zip` you can instead run `shasum -a 256 -c SHA256SUMS.txt`.

```bash
shasum -a 256 OmniDisplay-*-macOS-universal-unsigned.zip
shasum -a 256 OmniDisplayReceiver-*-unsigned.ipa
```

Checksums detect damaged or substituted files only when you trust the reference. Local signing cannot authenticate the publisher. Review [the script](../tools/sign-mac.sh) before running it.

## Mac · sign a copy locally

1. Use a dedicated **Code Signing** identity in your login keychain. To create one, follow [Apple’s certificate guide](https://support.apple.com/guide/keychain-access/create-self-signed-certificates-kyca8916/mac) in Keychain Access. Choose Certificate Assistant → Create a Certificate, name it `OmniDisplay Local Signer`, select Self Signed Root and Code Signing. Keep the private key local. If necessary, set trust **only for code signing** on the certificate you created. Check that `security find-identity -v -p codesigning` lists exactly one valid match.
2. Expand the Mac ZIP in a fresh folder. In Terminal, change to the folder containing `sign-mac.sh` and run the command below. Substitute the exact name if using an existing dedicated identity. Keep using the same certificate for updates.

```bash
bash sign-mac.sh "OmniDisplay Local Signer"
```

3. Quit any running copy from the menu bar. Copy **Signed/OmniDisplay.app** to your Applications folder, then open it. The helper leaves the original untouched. The app has no Apple notarization. If macOS blocks it, review [Apple’s guidance](https://support.apple.com/en-us/102445). Only consider Open Anyway for an independently verified copy. Leave Gatekeeper enabled. If unsure, use the source guide.
4. In System Settings → Privacy & Security, grant Screen Recording and Accessibility. Reopen the app if prompted. Select **启动服务** in the menu bar.

## iPad · sign and install

1. Import the original `-unsigned.ipa` into a trusted signing tool that accepts unsigned IPAs. Sign with **your own** provisioning profile for this device and a unique bundle ID. Keep the same account and ID when renewing. Never send anyone your password, private key or profile.
2. Follow your tool’s installation instructions. On the device, enable Developer Mode or trust your own developer identity if prompted. Allow Local Network when opening the receiver. [Personal Team provisioning](https://developer.apple.com/help/account/basics/about-your-developer-account/) expires after seven days. Refresh before expiry or sign and install again.
3. On a trusted LAN, choose your Mac and approve your request on its local display. Use **允许并记住** for subsequent connections. Connect a trusted USB data cable and [arrange the display](06-quickstart.md#first-connection). Close other receiver copies during testing.

The tested path used Fastlane to re-sign the IPA on a Mac with a development profile created by Xcode, then installed it on an iPad 9. This does not establish compatibility with SideStore, SideKite or LiveContainer. If you do not already have a signing tool, the [Xcode guide](06-quickstart.md#run-on-your-devices) is the tested fallback.
