> [!NOTE]
> **Wisp** is a friendly fork of [Drift](https://github.com/vsamarth/drift) by
> Samarth Verma. Heavy ❤️ to the upstream project — Wisp diverges in UX
> direction (Android-first polish, QR code pairing, self-diagnose tooling) and runs its own
> rendezvous infrastructure so we don't lean on Drift's resources.
>
> Found a bug, or something feels confusing? We'd love to hear it — please
> [open an issue](https://github.com/vigov5/wisp/issues/new).

<p align="center">
  <img src="flutter/assets/wisp_rounded_logo.png" width="96" alt="Wisp Logo">
</p>

<h1 align="center">Wisp</h1>

<p align="center">
  <strong>AirDrop-like file sharing for any device, anywhere.</strong>
</p>

<p align="center">
  <a href="https://play.google.com/store/apps/details?id=dev.vigov5.wisp"><img src="https://upload.wikimedia.org/wikipedia/commons/7/78/Google_Play_Store_badge_EN.svg" alt="Get it on Google Play" height="48"></a>
</p>

<p align="center">
  <a href="https://web.wisp.mooo.com"><strong>🌐 Send &amp; receive right in your browser →</strong></a><br>
  <sub>No install — works on any device with a modern browser.</sub>
</p>

<p align="center">
  <img src="flutter/assets/demo.gif" width="500" alt="Wisp Demo">
</p>

Wisp is a free and open-source app for sending files directly between devices, built using [iroh](https://www.iroh.computer/).

It is designed to feel as simple as AirDrop, but without being limited to Apple devices or nearby-only transfers. Pick files, connect to another device, and send. Now on [**Google Play**](https://play.google.com/store/apps/details?id=dev.vigov5.wisp) for Android, and with a **no-install [web app](https://web.wisp.mooo.com)** for everyone else.

## Features

- **Send files between devices, near or far**
  Discover nearby devices on your local network, or connect using a 6-character pairing code.

- **Offline pairing via QR**
  No internet? Scan a QR code shown on the receiver to pair over the same Wi-Fi without going through the rendezvous server.

- **Direct transfer over a USB cable**
  Move files over a USB cable with no shared Wi-Fi — either between two Android phones (a direct phone-to-phone link) or between an Android phone and a computer (over USB tethering). A guided setup walks each end through the steps. Great when there's no shared network or you want a fast, fully offline path.

- **Send text and links, not just files**
  Share a snippet of text or a link straight across. The receiver can copy it to the clipboard or open the link in one tap.

- **No-install web app** — [web.wisp.mooo.com](https://web.wisp.mooo.com)
  Open the page in any modern browser to **send and receive** — text, links, files, or a whole folder (folders arrive as a single `.zip`) — no install, no account. It talks the same protocol as the native apps, so browser ↔ phone ↔ desktop all interoperate. File bytes ride an encrypted peer-to-peer relay and never touch the page or any server. Includes a light/dark theme toggle. (Browser transfers are relay-only and held in tab memory, so LAN/QR/USB and very large files stay in the native apps.)

- **Saved devices**
  After a successful transfer, the other device shows up in a "Recent" list so you can pick it again without re-scanning or re-typing a code. Give saved devices your own nicknames (pinned to their key). Mark one as trusted and its files are accepted without asking.

- **Receive in the background (Android)**
  Turn on "Receive in the background" in Settings to receive files even when Wisp is closed, including after a restart. You accept or decline from a notification. Files from trusted devices are saved without asking. This is off by default because it uses more battery and Android requires a notification to stay visible.

- **Back up your identity**
  Export and restore your device's secret key, so you can move your Wisp identity to a new device or keep your saved-device relationships after a reinstall.

- **Resumable transfers**
  Connection died mid-transfer? Send the same files again and Wisp will resume from where the transfer stopped instead of starting over.

- **Open received files in one tap**
  When a transfer finishes, open any received file straight from the result screen, or jump to the exact folder it landed in — including a custom save folder you picked.

- **Change your mind while connecting**
  Still waiting to connect? Step back from the connecting screen to your draft to pick a different device or connection method, without re-selecting your files.

- **Transfer straight on a retro handheld**
  An app for the [TrimUI Brick Pro](crates/trimui/README.md) puts the pairing
  code and QR on the handheld's own screen, so ROMs and saves go from your
  phone to the SD card — and screenshots back off it — without a computer in
  between. It draws to the
  framebuffer directly, so it is one static binary with no runtime dependencies.

- **Cross-platform**
  Native builds for macOS, Windows, Linux, and Android (on [Google Play](https://play.google.com/store/apps/details?id=dev.vigov5.wisp)), plus a [no-install web app](https://web.wisp.mooo.com). iOS support is planned.

- **End-to-end encrypted connections**
  Files are sent over an end-to-end encrypted peer-to-peer connection. Files are never stored in the cloud, and only the sender and receiver can read them.

- **Self-diagnose**
  A built-in Connection Test surfaces network, rendezvous, LAN, and permission issues with actionable hints when things go wrong.

- **Free and open source**
  Wisp is MIT-licensed and open to contributions. No ads, accounts, or limits on what you send.

## Installation

| Platform | Download |
| --- | --- |
| **Web** | **[Open the web app →](https://web.wisp.mooo.com)** — no install, runs in any modern browser |
| **Android** | <a href="https://play.google.com/store/apps/details?id=dev.vigov5.wisp"><img src="https://upload.wikimedia.org/wikipedia/commons/7/78/Google_Play_Store_badge_EN.svg" alt="Get it on Google Play" height="48"></a><br>**Now on Google Play** · or [sideload the APK →](https://github.com/vigov5/wisp/releases/latest) |
| macOS | [Latest release →](https://github.com/vigov5/wisp/releases/latest) |
| Windows | [Latest release →](https://github.com/vigov5/wisp/releases/latest) |
| Linux | [Latest release →](https://github.com/vigov5/wisp/releases/latest) |
| TrimUI Brick Pro | [Latest release →](https://github.com/vigov5/wisp/releases/latest) — unzip `wisp-trimui-*.zip` into `Apps/` on the card ([details](crates/trimui/README.md)) |
| iOS | Coming soon |

> [!TIP]
> **macOS:** Wisp is currently unsigned. If Gatekeeper blocks the app, you can remove the quarantine flag:
>
> ```sh
> xattr -rd com.apple.quarantine /Applications/Wisp.app
> ```

### Build from source

The Flutter app lives in [`flutter/`](flutter/).

See [`flutter/README.md`](flutter/README.md) for build instructions, and
[`fdroid/README.md`](fdroid/README.md) for the F-Droid build recipe — F-Droid
compiles every app from source, so that build drops the in-app updater and
decodes QR codes with zxing-cpp instead of Google ML Kit.

## Getting started

> In a hurry, or on a device you can't install on? Just open
> **[web.wisp.mooo.com](https://web.wisp.mooo.com)** and send or receive right
> in the browser — it works with the native apps too.

1. Choose or drop the files you want to send.
2. Pick a recipient — one of:
   - a nearby device discovered on your LAN,
   - the 6-character pairing code shown on the receiving device,
   - the QR code shown on the receiving device (scan it from the sender to pair offline, no internet needed), or
   - a device connected with a USB cable — another Android phone, or a computer via USB tethering.
3. The receiver reviews the files and accepts the transfer.
4. Wisp sends the files directly to the other device.

## Contributing

Contributions, testing, bug reports, and UX feedback are welcome.

Some of the things planned next:

- [x] Resumable transfers for interrupted sessions
- [x] Remember recent devices for quick re-send
- [x] Self-diagnose connection test
- [x] Offline QR pairing
- [x] No-install web app (send & receive in the browser)
- [x] Publish the Android app on Google Play
- [x] Trusted devices with auto-approve (skip the accept prompt on known peers)
- [ ] Dark / light theme in the native apps _(already in the web app)_
- [x] Keep Wisp listening in the background
- [ ] Set up desktop distribution through package managers
- [ ] Add iOS support

## License

Wisp is licensed under the MIT License. See [`LICENSE`](LICENSE). The original
copyright (Drift, Samarth Verma) is preserved alongside the Wisp fork's
copyright per MIT's notice requirement.
