<div align="center">
  <h1>
    <img src="assets/logo.png" width="112" alt="Mac Mirroring logo"><br>
    Mac Mirroring
  </h1>
  <p>Your Mac. Your Rules!</p>
</div>

[Download](../../releases/latest) · [Screenshots](#screenshots) · [How it works](#how-it-works) · [Build](#build) · [For developers](#for-developers) · [Network behaviour](#network-behaviour)

Mac Mirroring lets an iPad, iPhone or Android phone use a Mac's screen. A small menu-bar app on the Mac shares the display, and the client sends touch, Apple Pencil and keyboard input back.

- Host: a menu-bar app, written in Swift with ScreenCaptureKit
- Clients: iPad and iPhone (Swift), Android (Kotlin), and a Mac viewer
- Runs on: macOS 15, iOS and iPadOS 17, Android 11
- Pairing: scan a QR code shown on the Mac

<p align="center">
  <img src="assets/hero.gif" width="100%" alt="Mac Mirroring, the closest thing to a real Mac on your devices: tapping the window buttons makes them pop up larger">
</p>

## Screenshots

<h3 align="center">iPad</h3>

<p align="center">
  <img src="assets/screenshots/ipad-1.webp" width="48%" alt="The whole Mac desktop on iPad">
  <img src="assets/screenshots/ipad-2.webp" width="48%" alt="DaVinci Resolve running on the Mac">
</p>
<p align="center">
  <img src="assets/screenshots/ipad-3.webp" width="48%" alt="Xcode running on the Mac">
  <img src="assets/screenshots/ipad-5.webp" width="48%" alt="A real Mac keyboard">
</p>
<p align="center">
  <img src="assets/screenshots/ipad-8.webp" width="48%" alt="MX mouse side buttons for Mission Control and more">
  <img src="assets/screenshots/ipad-7.webp" width="48%" alt="Choose trackpad or touch">
</p>
<p align="center">
  <img src="assets/screenshots/ipad-4.webp" width="48%" alt="English dictation">
  <img src="assets/screenshots/ipad-6.webp" width="48%" alt="File sharing between Mac and iPad">
</p>

<h3 align="center">iPhone Duo</h3>

<p align="center">
  <img src="assets/screenshots/duo-1.webp" width="30%" alt="Half folded: desktop up top, keyboard below">
  <img src="assets/screenshots/duo-2.webp" width="30%" alt="Video editing above the Mac keyboard">
  <img src="assets/screenshots/duo-3.webp" width="30%" alt="Shortcuts above the keys">
</p>
<p align="center">
  <img src="assets/screenshots/duo-4.webp" width="30%" alt="Unfolded for a bigger view">
  <img src="assets/screenshots/duo-5.webp" width="30%" alt="On the front screen">
  <img src="assets/screenshots/duo-8.webp" width="30%" alt="The lower half as a trackpad">
</p>
<p align="center">
  <img src="assets/screenshots/duo-6.webp" width="30%" alt="Three fingers up for Mission Control">
  <img src="assets/screenshots/duo-7.webp" width="30%" alt="Swipe sideways between Spaces">
  <img src="assets/screenshots/duo-9.webp" width="30%" alt="Two fingers to scroll or zoom">
</p>

<h3 align="center">iPhone</h3>

<p align="center">
  <img src="assets/screenshots/iphone-1.webp" width="30%" alt="Your Mac, to go: the whole desktop on iPhone">
  <img src="assets/screenshots/iphone-2.webp" width="30%" alt="A real Mac keyboard with shortcuts">
  <img src="assets/screenshots/iphone-5.webp" width="30%" alt="File sharing between Mac and iPhone">
</p>

<p align="center"><sub>Staged with a demo desktop. Gestures and some Mac views are illustrated.</sub></p>

## How it works

<p><a href="../../releases/download/v0.1.2/Mac-Mirroring-0.1.2.dmg"><picture><source media="(prefers-color-scheme: dark)" srcset="assets/step-1-mac-dark.svg"><img src="assets/step-1-mac-light.svg" width="20%" alt="Mac: install the app. Download the dmg."></picture></a><picture><source media="(prefers-color-scheme: dark)" srcset="assets/step-2-device-dark.svg"><img src="assets/step-2-device-light.svg" width="20%" alt="Phone or tablet: install it too. Foldable phones are supported."></picture><a href="https://tailscale.com/download"><picture><source media="(prefers-color-scheme: dark)" srcset="assets/step-3-tailscale-dark.svg"><img src="assets/step-3-tailscale-light.svg" width="20%" alt="Tailscale: sign in on both. Your own VPN is coming soon."></picture></a><picture><source media="(prefers-color-scheme: dark)" srcset="assets/step-4-pair-dark.svg"><img src="assets/step-4-pair-light.svg" width="20%" alt="Pair: scan the code once."></picture><picture><source media="(prefers-color-scheme: dark)" srcset="assets/step-5-connect-dark.svg"><img src="assets/step-5-connect-light.svg" width="20%" alt="Connect: tap your Mac."></picture></p>

The Mac app, the Android app and the [Mac viewer](../../releases/download/v0.1.2/Mac-Mirroring-Viewer-0.1.2.dmg) are on the [releases page](../../releases/latest). On iPhone and iPad, [build the app yourself](Agent-Assisted-Setup.md) for now, with an AI agent or by hand. Google Play and the App Store are coming soon.

## What you can do

- Mirror your Mac's screen, or give it a virtual display just for the session.
- Use one finger as a laptop trackpad: move, scroll, and drag windows by their title bar.
- Use the Apple Pencil for clicks, hover and scrolling.
- Keep the picture running in Picture in Picture while you switch apps on the iPad.
- Type with a floating keyboard or write with Scribble.
- Send files from the iPad to the Mac with Drop Box.
- Use the shortcut row and full Mac keyboard layout.
- Fold the iPhone Duo and get a layout built for the half-fold posture.
- Blank the Mac's own monitor while you are connected.
- Look at one Mac from another with the Mac viewer: drag files both ways and switch Spaces with three fingers.

## Build

Open `MacMirroring.xcodeproj` in Xcode. The `MacMirroringHost` scheme builds the Mac host and `MacMirroring` builds the iPad and iPhone client. The Mac viewer has its own project, `MacMirroringViewer.xcodeproj`.

Set your own team under Signing & Capabilities first. The project ships with `YOUR_TEAM_ID` as a placeholder and uses the `com.macmirroring` bundle prefix.

The Android client is in `Android/` and builds with `./gradlew assembleDebug`.

## For developers

- `Mac` is the Mac host: capture, encoding and input injection.
- `iOS/App` is the iPad and iPhone client.
- `Viewer` is the Mac viewer.
- `iOS/ShareExtension` sends content to the Mac from the share sheet.
- `Shared` holds the wire protocol and code every target uses.
- `Checks` has self-checks for input, pairing and video.
- `scripts/` has install and packaging helpers.

## After a restart

If FileVault is on, a restarted Mac stays locked until someone enters the password, and Mac Mirroring can't start before you log in.

To handle this from another computer on the same network, turn on **Remote Login** and **Screen Sharing** beforehand, in **System Settings › General › Sharing**. This needs Apple silicon and macOS 26 or later. After a restart, run `ssh yourname@your-mac-address` and enter your password to unlock the Mac. Tailscale may not be running yet, so use the local address. If Mac Mirroring still isn't reachable, sign in with Apple's Screen Sharing.

## Privacy

Mac Mirroring collects nothing: no accounts, no tracking, no servers of ours. Your screen, keystrokes, sound and files go only to the devices you pair, over an encrypted connection. The only other thing the Mac app does online is check for updates, which you can turn off.

## Network behaviour

Devices talk to each other over your Tailscale network. At home, you can also turn on "Also connect on my local network" in the Mac's settings, and your devices will use your Wi-Fi when they can and Tailscale when they can't. The host starts listening when it opens, but it only creates a display after a paired device has authenticated. Open at login is on by default and can be turned off in Settings. The Mac app checks macmirroring.com for a newer version once a day, which you can also turn off in Settings.

## More from BareApps

<table>
  <tr>
    <td width="64" align="center" valign="middle">
      <a href="https://github.com/BareBrowser/bare-browser"><img src="assets/bare-browser-logo.gif" width="48" alt="Bare Browser logo"></a>
    </td>
    <td valign="middle">
      <b><a href="https://github.com/BareBrowser/bare-browser">Bare Browser</a></b><br>
      A Chromium-based browser for Android with no Google sign-in, telemetry or built-in AI features.
    </td>
  </tr>
  <tr>
    <td width="64" align="center" valign="middle">
      <a href="https://play.google.com/store/apps/details?id=org.barebrowser.mail"><img src="assets/bare-mail-logo.png" width="48" alt="Bare Mail logo"></a>
    </td>
    <td valign="middle">
      <b><a href="https://play.google.com/store/apps/details?id=org.barebrowser.mail">Bare Mail</a></b><br>
      An email client for Android that talks straight to your mail provider, with no middleman server, ads or telemetry.
    </td>
  </tr>
</table>

## Credits

Mac Mirroring is licensed under [GPL-3.0](LICENSE). The Android client uses ZXing, Bouncy Castle and AndroidX; The Mac app uses [Sparkle](https://sparkle-project.org) for updates. See [NOTICE](NOTICE) for their licences.

Apple, iPad, iPhone, Mac and macOS are trademarks of Apple Inc. Tailscale is a trademark of Tailscale Inc. Logitech is a trademark of Logitech. Mac Mirroring is independent of all three.

<p align="center">
  <img src="assets/bridge-animated.gif" width="220" alt="Animated Golden Gate Bridge"><br>
  <small>Made with ❤ in San Francisco</small>
</p>
