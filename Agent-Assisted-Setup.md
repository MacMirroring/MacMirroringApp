# Put Mac Mirroring on your iPhone or iPad

The iPhone and iPad app is not on the App Store yet. You can build it yourself for free. An AI agent that can run commands on your Mac can do most of the work, or you can follow the steps by hand.

Paste this into your agent:

```text
Read https://github.com/MacMirroring/MacMirroringApp/blob/main/Agent-Assisted-Setup.md and help me put Mac Mirroring on my iPhone.
```

## Before you start

- A Mac with [Xcode](https://apps.apple.com/app/xcode/id497799835). It is a large download.
- An iPhone or iPad on iOS 17 or later, and a cable.
- An Apple Account. The free one is enough.

With a free account the app **stops opening after 7 days**. Run this setup again to renew it. A free account can also have only a few self-built apps on a device at once.

## What only you can do

Your agent must not do these for you, and must never ask for your password or passcode.

1. Install Xcode, open it once and accept its license.
2. In Xcode, open **Settings › Accounts** and sign in with your Apple Account.
3. Plug in your iPhone, unlock it and tap **Trust**.
4. Turn on **Developer Mode** under **Settings › Privacy & Security**. The iPhone restarts. ([Apple's instructions](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device))
5. After the first install, trust your developer profile under **Settings › General › VPN & Device Management**.

<p>
<img src="assets/setup-1-trust.svg" width="30%" alt="Tap Trust when the iPhone asks about this computer.">
<img src="assets/setup-2-developer-mode.svg" width="30%" alt="Turn on Developer Mode in Privacy &amp; Security.">
<img src="assets/setup-3-trust-app.svg" width="30%" alt="Trust your developer profile in VPN &amp; Device Management.">
</p>

## Instructions for the agent

Do one step at a time. Say what you are about to do in plain words. When a step belongs to the person, explain it, then wait until they say it is done. If a command fails, read the error and use the table at the end before trying anything else.

### 1. Check the Mac

```bash
xcodebuild -version
```

The project is built with Xcode 27. If the command fails or Xcode is older, ask the person to install or update it.

### 2. Get the code

```bash
git clone https://github.com/MacMirroring/MacMirroringApp.git
cd MacMirroringApp
```

### 3. Use the person's own app identifier

`com.macmirroring` identifiers belong to the project, so a free account cannot sign them. Ask for a short name (letters, numbers and hyphens), and put it in place of `yourname`:

```bash
sed -i '' 's/PRODUCT_BUNDLE_IDENTIFIER = com\.macmirroring\./PRODUCT_BUNDLE_IDENTIFIER = com.yourname.macmirroring./g' "MacMirroring.xcodeproj/project.pbxproj"
```

### 4. Sign in and pick the team

Ask the person to do "What only you can do" steps 2 to 4. Then open the project:

```bash
open "MacMirroring.xcodeproj"
```

Ask them to select the project, open **Signing & Capabilities**, and choose their **Personal Team** for both the `MacMirroring` and `MacMirroringShare` targets.

### 5. Find the device

```bash
xcrun devicectl list devices
xcrun xctrace list devices
```

The second list shows the identifier that `xcodebuild` expects.

### 6. Build

```bash
xcodebuild -project "MacMirroring.xcodeproj" -scheme MacMirroring -configuration Release \
  -destination 'id=DEVICE_ID' -derivedDataPath build/ios -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
```

macOS may ask to use a key in the keychain. The person enters their password in that window and chooses **Always Allow** if they want.

### 7. Install and open

```bash
xcrun devicectl device install app --device DEVICE_ID build/ios/Build/Products/Release-iphoneos/MacMirroring.app
xcrun devicectl device process launch --device DEVICE_ID com.yourname.macmirroring.app
```

If it will not open, ask the person to do step 5 of "What only you can do", then run the launch command again.

### 8. Finish

Tell the person:

- Install the Mac app from the [releases page](https://github.com/MacMirroring/MacMirroringApp/releases/latest). It needs macOS 15 or later. Open it and allow Screen Recording and Accessibility when it asks. On macOS 27.3, add Mac Mirroring to the Screen Recording list with **+**; if it is already there from an older copy, remove it with **−** first. On macOS 27.3 the second one is under **System & App Protection Override**: click **+**, choose Mac Mirroring, then click **Override System Protections**, not Choose Apps. Click **OK** on each item and allow it. macOS words this warning strongly, but Mac Mirroring collects nothing and your screen goes only to devices you pair.
- Install [Tailscale](https://tailscale.com/download) on both devices and sign in with the same account.
- On the Mac, click **Pair a Device…**. On the iPhone, open Mac Mirroring and choose **Add Mac › Scan to Add Mac**.
- The app will stop opening in 7 days if they use a free account.
- One limit to know: if FileVault is on and your Mac restarts, for example after a power cut, Mac Mirroring can't be reached until you log in on the Mac. If you leave it at home unattended, read [After a restart](README.md#after-a-restart) first.

## If something goes wrong

| Message | What to do |
|---|---|
| "Signing for ... requires a development team" | Pick the Personal Team for both targets (step 4). |
| "Failed to register bundle identifier" | Choose a different name in step 3. |
| "Developer Mode disabled" | Turn it on (step 4 of "What only you can do"). |
| "Untrusted Developer" | Trust the profile (step 5 of "What only you can do"). |
| "Maximum number of apps" or "App ID limit" | Delete another self-built app from the device, or wait 7 days. |
| The device is not listed | Unlock it, reconnect the cable and tap Trust. |
