# WiFile

Share files and chat with every PC on the same Wi-Fi. There's no internet, no accounts, no passwords, and no host/guest setup.

Install it on each PC and open it. PCs on the same network find each other automatically within a couple of seconds.

![WiFile: the shared folder on the left, chat on the right](assets/screenshot.png)

<a href="https://apps.microsoft.com/detail/XP99DGK872ZSBX"><img src="https://get.microsoft.com/images/en-us%20dark.svg" alt="Get it from Microsoft" width="200"></a>

**[Get WiFile from the Microsoft Store](https://apps.microsoft.com/detail/XP99DGK872ZSBX)** (one-click install, no setup wizard), or **[download the latest installer](https://github.com/shahind/WiFile/releases/latest)**.

## What you get

**Left: the shared folder.** It's the real Windows Explorer view embedded in the app, so everything works the way it does in Explorer:

- Drag and drop files or folders in and out
- Copy, cut and paste (Ctrl+C / Ctrl+X / Ctrl+V), rename (F2) and delete. Pasting an image or text from the clipboard saves it as a new file.
- Right-click → New folder
- Thumbnails, plus a **View** menu (icon sizes, List, Details, Tiles, Content)
- A clickable path bar (Shared › Photos › 2024)
- Light or dark theme, following your Windows setting
- Double-click opens a file with its default app

Whatever you put here appears on every other PC running WiFile. Changes, renames, moves and deletes spread the same way.

**Right: the chat.** Send text, links, images, music or any file, including whole folders (zipped automatically):

- Send to everyone or pick one device.
- Right-click a message to copy it, open its file, or delete it. **Delete for everyone** (your own messages) also removes it from every device that's online.
- Drag files onto the chat, use the paperclip, or paste a screenshot with Ctrl+V.
- Images show a preview. Any file opens in its default app.
- Received files are saved in `Downloads\WiFile`.

## How it works

- **Replicated folder.** Every PC keeps its own full copy in `C:\Users\<you>\WiFile`. There's no server: if a PC leaves, everyone else still has the files, and a PC that was offline catches up when it returns. You can also use that folder directly from Explorer, Office and so on.
- **Discovery.** A small UDP broadcast beacon (port 45877) every 2 seconds, sent on every network adapter.
- **Transfers.** Direct TCP between PCs (port 45878, or any free port). One stream per file runs at full Wi-Fi speed. A 60 MB file reached 2 peers in about 2 seconds in local tests.
- **Conflicts.** Every change gets a hybrid-clock version, and the most recent change wins. Deletions are recorded so they spread too.
- **Safety net.** A file removed or overwritten by *another* PC goes to this PC's Recycle Bin. Files still open for writing wait until they're closed. If the whole shared folder is deleted, WiFile doesn't delete it everywhere: it recreates the folder and downloads everything again.
- **Moves don't re-download.** A moved or renamed file reuses the local bytes. Each file is checked with a fast content fingerprint.
- **Firewall-proof.** If one PC's firewall blocks incoming connections, the other PC asks it (over UDP) to connect back, and the transfer runs over that connection. WiFile also shows an **Allow** button that fixes the firewall rule after an admin prompt.
- **Live view.** Changes from other PCs, or from other apps on this PC, show up in the file view instantly.
- **Background running.** Closing the window keeps WiFile syncing in the tray. It starts with Windows by default; you can turn that off in the `⋯` menu.

## Requirements

- Windows 10 (1809+) or Windows 11. It uses the built-in .NET Framework 4.8, so there's nothing else to install.
- All PCs on the same network or subnet. Guest Wi-Fi with "client isolation" blocks PC-to-PC traffic, which no LAN app can get around.
- The installer adds one Windows Firewall rule for `WiFile.exe`. That's why it asks for admin once.

### Silent install

The installer can run without any wizard, for the Microsoft Store, scripted or IT deployments:

```powershell
WiFile-Setup-<version>.exe /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-
```

Windows still shows its admin (UAC) prompt once, because of the firewall rule. A silent update restarts WiFile if it was running.

### "Windows protected your PC" when installing

Installing from the [Microsoft Store](https://apps.microsoft.com/detail/XP99DGK872ZSBX) avoids this warning. The installer from GitHub isn't code-signed yet, so Microsoft Defender SmartScreen warns about it after a download. It's safe to continue: click **More info**, then **Run anyway**. You can also right-click the downloaded file, choose **Properties**, tick **Unblock** and click OK.

Once WiFile runs on one PC, send the installer to the others through WiFile's chat. Files received over WiFile don't carry the "downloaded from the internet" mark, so they open without the warning.

## macOS

WiFile also runs on Macs (macOS 13 Ventura or later, Apple silicon and Intel). Macs and Windows PCs on the same network share the same folder and chat; there's no difference between them on the network.

- Open `WiFile-<version>-mac.dmg` and drag WiFile to Applications.
- The shared folder is `~/WiFile`, and received chat files go to `~/Downloads/WiFile`.
- The left pane is a file browser for the shared folder: drag files in and out (to and from Finder), double-click to open, right-click to rename, copy, move to the Trash or show in Finder. ⌘V pastes files, or an image or text from the clipboard as a new file. **Open in Finder** shows the real folder.
- Closing the window keeps WiFile syncing from the menu bar (the Wi-Fi icon). It starts at login by default; turn that off from the WiFile menu or the menu bar icon.
- Files removed or overwritten by another device go to the Mac's Trash.
- The first time, macOS asks to let WiFile find devices on your local network. Click **Allow**, or nothing will sync. If the macOS firewall is on, also allow incoming connections for WiFile (it still works if you don't, just through a detour).
- Names must work on Windows too, so files whose names contain `\ / : * ? " < > |` or end in a dot or space stay on the Mac and aren't shared.

**"WiFile can't be opened because Apple cannot check it"**: the DMG isn't signed with an Apple Developer ID yet. Right-click WiFile in Applications, choose **Open**, then **Open** again (or on macOS 15+, go to System Settings › Privacy & Security and click **Open Anyway**). As on Windows, a copy received through WiFile's chat doesn't carry the quarantine mark.

## Linux

WiFile runs on Linux as an AppImage (x86_64 and arm64), with the same engine as the Windows app, so Linux, Windows and Mac computers share one folder and one chat.

- Download `WiFile-<version>-x86_64.AppImage` (or `-aarch64` for ARM, such as a Raspberry Pi 4/5) from the [latest release](https://github.com/shahind/WiFile/releases/latest), make it executable and run it:

  ```bash
  chmod +x WiFile-*.AppImage && ./WiFile-*.AppImage
  ```

  If it says FUSE is missing, install `fuse3` (`sudo apt install fuse3`), or run it with `--appimage-extract-and-run`.
- The first run adds WiFile to your applications menu and starts it at login; both can be turned off in the `⋯` menu.
- The shared folder is `~/WiFile`, and received chat files go to `~/Downloads/WiFile`. Files removed or overwritten by another computer go to the desktop Trash.
- Closing the window keeps WiFile syncing. Reopen it from the tray icon (on GNOME this needs the AppIndicator extension) or by launching it again.
- If a firewall (firewalld or ufw) blocks WiFile, the app shows an **Allow WiFile** button. It opens the ports after asking for your password. It's also in the **⋯** menu. To do it by hand:
  - ufw (Ubuntu, Mint): `sudo ufw allow 45877/udp && sudo ufw allow 45878/udp && sudo ufw allow 45878/tcp`
  - firewalld (Fedora, openSUSE): `sudo firewall-cmd --permanent --add-port=45877/udp --add-port=45878/udp --add-port=45878/tcp && sudo firewall-cmd --reload`
- **Headless:** on a server, NAS or Raspberry Pi without a desktop, run `./WiFile-*.AppImage --headless` to sync `~/WiFile` and log received chat to the terminal. Options: `--shared DIR`, `--downloads DIR`, `--name NAME`.

Linux file systems are case-sensitive but Windows and macOS aren't, so don't keep two files whose names differ only in case (`a.txt` and `A.txt`) in the shared folder.

## Security note

Anyone on the same network who runs WiFile can read and change the shared folder and chat with you. That's the point of "no passwords", so use it on networks you trust (home, office, lab).

WiFile collects no data and never connects to the internet. See the [Privacy Policy](PRIVACY.md).

## Building from source

Requires the .NET SDK 8+ and Inno Setup 6.

```powershell
./build.ps1          # builds, runs the end-to-end tests, writes dist\WiFile-Setup-<version>.exe
```

**Code signing.** If a certificate is configured, the build signs `WiFile.exe`, the installer and the uninstaller (SHA-256, timestamped), using `sign.ps1`:

```powershell
$env:WIFILE_CERT_THUMBPRINT = '<thumbprint>'   # certificate in Cert:\CurrentUser\My (e.g. Certum SimplySign or a USB token)
# or: $env:WIFILE_CERT_PFX = 'C:\path\cert.pfx'; $env:WIFILE_CERT_PASSWORD = '...'
./build.ps1
```

Without a certificate, the build still works and just warns that the output is unsigned.

Run a second isolated instance on one PC for testing with `WiFile.exe --profile B`.

**macOS** (needs the Xcode Command Line Tools, Swift 5.9+):

```bash
./mac/build.sh       # runs the end-to-end tests, builds a universal WiFile.app, writes dist/WiFile-<version>-mac.dmg
```

**Linux** (needs the .NET SDK 10+ and `squashfs-tools`; works on Linux or macOS):

```bash
./linux/build.sh     # runs the engine tests on .NET, writes dist/WiFile-<version>-x86_64.AppImage and -aarch64.AppImage
```

Set `WIFILE_MAC_IDENTITY` to a "Developer ID Application" identity to sign with the hardened runtime, and `WIFILE_NOTARY_PROFILE` to a `notarytool` keychain profile to notarize; otherwise the app is ad-hoc signed. Test a second instance with `open -n out/mac/WiFile.app --args --profile B`.

Layout:

- `src/WiFile/Core`: platform-neutral engine (discovery, wire protocol, sync, chat). It has no UI dependencies, so it can be reused by other front ends.
- `src/WiFile/UI`: Windows UI (embedded Explorer via `IExplorerBrowser`, chat panel, tray).
- `tests/WiFile.Tests`: end-to-end test with 3 real nodes over loopback.
- `installer/WiFile.iss`: Inno Setup script.
- `src/WiFile.Linux`: the Linux app (Avalonia UI). It compiles the same `Core/` files on .NET 10, with `Compat/` standing in for the .NET Framework-only JSON serializer.
- `tests/WiFile.Tests.Net`: the same end-to-end test, run on modern .NET (macOS/Linux).
- `linux/build.sh`: builds and packages the AppImages.
- `mac/`: the macOS app. `Sources/WiFileCore` is a Swift port of the engine that speaks the same wire protocol (beacons, JSON frames, index format, fingerprints); `Sources/WiFile` is the SwiftUI/AppKit UI; `Tests/WiFileTests` is the same end-to-end test plus wire-format checks and, with `WIFILE_INTEROP` set, a live test against the C# engine.

## License

WiFile is free software: you can redistribute it and/or modify it under the terms of the [GNU General Public License v3](LICENSE) as published by the Free Software Foundation. It comes with no warranty; see the license for details.
