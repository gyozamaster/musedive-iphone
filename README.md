# MuseDive for iPhone

**Tell Muse what you want to do. Watch it open apps, tap, swipe and type on your iPhone.**

[![Download on the App Store](https://img.shields.io/badge/App_Store-Download_Free-0D96F6?style=for-the-badge&logo=apple&logoColor=white)](https://apps.apple.com/app/musedive/id6848588987)

> **Now live on the App Store (Free)!** Install directly on your iPhone — no Xcode build required: **[Download MuseDive on the App Store](https://apps.apple.com/app/musedive/id6848588987)**

[Get started](#get-started) · [Troubleshooting](#troubleshooting) · [Flash an ESP32](https://notef-neighbor.github.io/musedive-iphone/) · [日本語ガイド](README.ja.md) · [Agent tools](docs/API-REFERENCE.md) · [Performance benchmarks](docs/PERFORMANCE.md)

**[Windows test kit ZIP](https://github.com/notef-neighbor/musedive-iphone/releases/download/ios-v0.1-build7/MuseDive-Windows-test.zip)** · [Unsigned IPA](https://github.com/notef-neighbor/musedive-iphone/releases/download/ios-v0.1-build7/MuseDive-unsigned.ipa) · [SHA-256](https://github.com/notef-neighbor/musedive-iphone/releases/download/ios-v0.1-build7/MuseDive-unsigned.ipa.sha256) · [Windows installation (experimental)](docs/WINDOWS.md)

![Concept demo showing the AssistiveTouch button, Muse listening and the cursor moving across the Home Screen to open a ride app](docs/musedive.gif)

*Concept demo · Rendered animation. Follow the cursor as Muse opens the ride app.*

MuseDive connects your iPhone to your own Muse agent. A nearby ESP32 acts as a Bluetooth mouse and keyboard. You need a Mac for setup, then the iPhone and board can work together without it. No jailbreak required.

## Try a first task

1. Power on the paired board. In MuseDive, tap **Prepare and wait** → **Share Entire Screen**. Keep your iPhone unlocked and in portrait orientation.
2. When you see **Waiting for instructions**, open the main Settings screen. From a connected Muse client, ask **“Show me the Battery screen. Leave all settings unchanged.”**
3. Watch the pointer select **Battery**. Check that the Battery page opens, then return to MuseDive and tap **Stop**.

The project has tested Settings, Notes, the App Store, Japanese text and emoji input on an iPhone 14 running iOS 27.2.1. App layouts, permissions and the language of your phone can affect results.

> **Voice availability**
> The floating AssistiveTouch button can run the “Talk to Muse” shortcut. This requires Muse calling for your account. The project recorded a [community gadget calling issue](https://github.com/facebookincubator/muse-gadget-sdk/issues/310) on December 16, 2026. If the in-app voice check fails, use a connected Muse client to send the task.

## Get started

| What you need | Why |
| --- | --- |
| iPhone on iOS 27 or later | Runs MuseDive and shares the screen with your agent |
| ESP32, S3, C3 or C6 with Bluetooth LE | Sends mouse and keyboard input. The team tested an M5Stack CoreS3 |
| Mac with Xcode | Builds the app and handles initial pairing |
| Muse account and [SDK token](https://gadgets.muse.ai/settings/sdk-tokens) | Links your agent. Check the [SDK terms](https://gadgets.muse.ai/sdk-terms) before use |

1. **Prepare your board.** Open the [firmware installer](https://notef-neighbor.github.io/musedive-iphone/) in Chrome or Edge on a computer. Flashing replaces the firmware on the board. Pair it with your iPhone over Bluetooth.
2. **Build the iPhone app.** Run these commands on your Mac. Set your Apple team ID and device UDID in the local configuration before building.

   ```sh
   git clone https://github.com/notef-neighbor/musedive-iphone.git
   cd musedive-iphone
   cp -n Config/local.env.example Config/local.env
   # Edit Config/local.env before continuing.
   bash Scripts/device.sh build
   bash Scripts/device.sh install
   ```

3. **Pair Muse once.** Save your SDK token in a private file outside the repository. Start the pairing helper on the Mac.

   ```sh
   bash Scripts/muse-pair.sh --token-file /path/to/sdk-token --out Config/muse-pairing.json
   ```

   In the Muse app, enable community devices under Settings → Devices → Developer mode. Add `MG-mac`. When pairing finishes, transfer the key to the iPhone.

   ```sh
   bash Scripts/device.sh muse-stage Config/muse-pairing.json
   ```

4. **Finish setup on iPhone.** Follow the in-app checklist. Enable AssistiveTouch, prepare the board and approve full-screen sharing when prompted. For voice control, assign the Muse shortcut to Settings → Accessibility → Touch → AssistiveTouch → Single-Tap.

## Troubleshooting

| Where it stops | What to check |
| --- | --- |
| The Muse app cannot find `MG-mac` | Keep the pairing helper running on the Mac. Enable **Allow community devices** in the Muse app. If the connection drops immediately, try adding the Mac from Muse on another phone. |
| MuseDive is waiting for the board | Check the board’s power and Bluetooth connection to the iPhone. Pairing the board and linking your Muse account are separate steps. |
| Muse reports “iPhone not ready” | Return to MuseDive, tap **Prepare and wait**, and choose **Share Entire Screen**. Wait for the ready message before retrying. |
| The pointer works but voice does not | Finish any ongoing Muse call before running the in-app call check. The check can disconnect a call on another device. If it returns HTTP 404, see [SDK issue #310](https://github.com/facebookincubator/muse-gadget-sdk/issues/310). |

## What your agent can see and do

Muse can request a screenshot and text recognized on the phone. MuseDive sends these to your Muse VM. The latest screenshot can remain there until replaced. Voice requests also go to Muse. The ESP32 receives input commands.

**Stay with the device.** While waiting for instructions, MuseDive can accept actions even when you are silent. It does not block sending messages, payments or deletion. On-screen content can also mislead an agent. Use a test device without sensitive data for your first run.

**To stop control, open MuseDive and tap Stop.** Ending the voice conversation alone can leave the agent active. Read the [security notes](SECURITY.md) before connecting accounts.

## Explore the project

[Architecture](docs/architecture.svg) · [Agent guide](docs/AGENT-GUIDE.md) · [Board protocol](docs/BOARD-PROTOCOL.md) · [Firmware](Firmware/musedive-hid/README.md) · [Japanese setup and troubleshooting](README.ja.md)

Independent community project. No affiliation with or endorsement by Meta, Apple or M5Stack. [Apache 2.0](LICENSE) · [Credits](NOTICE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
