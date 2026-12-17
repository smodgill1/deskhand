# Deskhand

A small macOS menu bar app for working with windows the Windows way.

- **⌥Tab**: switch between individual windows, including windows on other desktops and monitors. The windows you can see right now are grouped inside one ring. Use Tab, ⇧Tab or the arrow keys to move, and release ⌥ to jump.
- **⌥ + arrows**: snap the focused window. ← and → for halves. ↑ goes to the top half of the window's width, then full screen, then back. ↓ goes to the bottom half, then restores. Press ← or → again on a half to fit it beside the window on the other side, and again to go back to a half. Inside a text box, ⌥ + arrows still jump by word; use **⌥⇧ + arrows** to snap there.
- **Drag the line between two side-by-side windows** to resize both at once, like Windows 11. Hold **⌥** while dragging to resize just the window you grabbed.

Apple silicon Macs, macOS 14 or later.

## Install

1. Download `Deskhand-<version>.zip` from the [latest release](https://github.com/smodgill1/deskhand/releases/latest).
2. Unzip it and drag **Deskhand.app** into Applications, then open it.
3. Click **Continue** and turn on Deskhand under **Accessibility** in System Settings. It needs this to see its shortcuts and move windows.
4. Optional: for window previews in ⌥Tab, click Deskhand's menu bar icon and allow **Screen Recording**, then choose **Restart Deskhand**.

Deskhand updates itself: it checks for a new version once a day and asks before installing. You can also choose **Check for Updates…** from its menu.

**Privacy:** Deskhand collects nothing. The only network request it makes is the daily update check to GitHub. Screen Recording is used only to draw the ⌥Tab previews on your screen.

## Build from source

```bash
./install.sh
```

It runs `build.sh`, which downloads [Sparkle](https://sparkle-project.org) (the update library, pinned and checksum-checked), compiles `main.swift`, runs the self-test (`Deskhand --selftest`) and signs the app. `install.sh` then installs it to `/Applications` and opens it. You need the Xcode command line tools.

Builds go to `~/Library/Caches/Deskhand/build`, with a `build` shortcut in the project. Building outside the project keeps iCloud Drive from adding Finder data that breaks code signing, in case the project sits in Documents.

`build.sh` signs with a **Developer ID Application** certificate if one is in your keychain. If not, it uses a certificate named `Deskhand Local Signing`, or signs ad hoc. macOS ties permissions to the signature, so with ad hoc signing you have to allow Accessibility again after every build.

`Deskhand --testfocus [name]` jumps to every ⌥Tab window in turn and reports whether each one ended up in front. It moves your screens around while it runs.

## Releasing

```bash
./release.sh 1.2.0
```

It builds, signs with Developer ID, has Apple notarize the app, signs the update with the Sparkle key, tags `v1.2.0` and publishes the zip and `appcast.xml` on GitHub Releases. Every installed copy then offers the update.

One-time setup on the Mac that releases:

1. A **Developer ID Application** certificate: Xcode → Settings → Accounts → Manage Certificates → + .
2. Notarization credentials, using an [app-specific password](https://account.apple.com): `xcrun notarytool store-credentials deskhand-notary --apple-id <your Apple ID> --team-id <your team ID>`
3. The Sparkle update key in your login keychain. `vendor/Sparkle/bin/generate_keys` creates it; its public half is `SUPublicEDKey` in `build.sh`. Back it up with `generate_keys -x <file>` and keep that file private: without it you can't ship updates to existing installs.

## Notes

Deskhand uses private macOS APIs, the same ones AltTab uses, to focus a specific window on another desktop. A future macOS update could break them.

`icon.swift` draws the app icon (`Deskhand.icns`).

MIT licence. Includes Sparkle (MIT).
