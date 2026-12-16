# Deskhand

A small macOS menu bar app for working with windows the Windows way.

- **⌥Tab**: switch between individual windows, including windows on other desktops and monitors. The windows you can see right now are grouped inside one ring. Use Tab, ⇧Tab or the arrow keys to move, and release ⌥ to jump.
- **⌥ + arrows**: snap the focused window. ← and → for halves, ↑ for full screen or a quarter, ↓ to restore, and ← or → again to move it to the next screen. Inside a text box, ⌥ + arrows still jump by word; use **⌥⇧ + arrows** to snap there.
- **Drag the line between two side-by-side windows** to resize both at once, like Windows 11. Hold **⌥** while dragging to resize just the window you grabbed.

## Build and install

```bash
./build.sh
```

It compiles `main.swift`, runs the self-test (`Deskhand --selftest`), signs the app, installs it to `/Applications` and opens it. You need the Xcode command line tools. Apple silicon, macOS 14 or later.

On first launch, allow **Accessibility** (needed for shortcuts and moving windows) and **Screen Recording** (needed for window previews) in System Settings → Privacy & Security.

macOS ties those permissions to the app's signature. If a code-signing certificate named `Deskhand Local Signing` is in your login keychain, `build.sh` signs with it and the permissions survive rebuilds. Without it the app is signed ad hoc, and you have to allow it again after every build.

`icon.swift` draws the app icon (`Deskhand.icns`).

## Notes

Deskhand uses private macOS APIs, the same ones AltTab uses, to focus a specific window on another desktop. A future macOS update could break them.

## Updating

Click **Update from GitHub** in Deskhand's menu. It pulls the latest code into `~/Library/Application Support/Deskhand/src`, builds it and relaunches Deskhand. The menu's **Version** line shows the commit the app was built from, so you can match it against the latest commit on GitHub.
