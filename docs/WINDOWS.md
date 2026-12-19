# Installing the open-source build from Windows

**Experimental · iOS 27+ · requires a Windows PC and USB cable.** The archive is unsigned. Opening it in Safari does not install it. Windows signing and screen capture have not been verified on a device. Keep your working phone and its pairing intact by using a separate test device.

1. Put `MuseDive-unsigned.ipa` and its matching `.sha256` file in the same folder. Open PowerShell there and verify the file against a trusted checksum.
   ```powershell
   $expected = (Get-Content .\MuseDive-unsigned.ipa.sha256 -Raw).Split(' ')[0]
   if ((Get-FileHash .\MuseDive-unsigned.ipa -Algorithm SHA256).Hash -ne $expected) { throw "IPA checksum mismatch" }
   ```
2. Install [Sideloadly for Windows](https://sideloadly.io/) and the Apple drivers it recommends. This is third-party software. Proceed only if you trust it with your Apple account. Never put passwords, keys or pairing JSON in GitHub Actions or issues.
3. Connect the unlocked test iPhone over USB and trust your PC. Select the phone and IPA in Sideloadly. Choose Apple ID signing, leave extension removal disabled, and select Start. Free signing requires periodic renewal.
4. Follow the device prompts. If required, trust your own developer profile under Settings → General → VPN & Device Management and enable Developer Mode under Privacy & Security.
5. Verify that MuseDive launches, that its keyboard is listed and that the screen sharing prompt appears. Cancel the prompt before sharing private content. If signing fails or the system denies screen capture, check whether the profile supports `com.apple.developer.screen-recording`. Removing the entitlement can break control.

Installation does not link a Muse account. The app accepts existing pairing JSON. [First-time pairing](../README.md#get-started) still uses the Mac helper. The ESP32 installer runs separately in desktop Chrome or Edge.

## Build the archive

Run `bash Scripts/build-unsigned-ipa.sh` on a clean checkout with Xcode and iPhoneOS SDK 27+. Output goes to `build/`. No Apple credentials are required. In a private repository, run **Actions → Build unsigned iPhone IPA → Run workflow** and download the artifact within one day. Check [runner availability](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-Readme.md) first. If SDK 27 is missing the workflow stops before compilation. Public runs do not upload the avatar-containing IPA.
