# ClipMan

A lightweight clipboard history manager for macOS, living in your menu bar.
Copy as usual, then press **⌃⌘V** to bring back anything you copied before: text, images or files.

## Features

- Remembers text, images (including screenshots) and files copied in Finder
- Frosted-glass panel with search, filters (All / Text / Images / Files / Pinned) and a live preview pane
- Pin items you want to keep, delete the ones you don't
- Quick paste with **⌘1 – ⌘9**
- Skips items that password managers mark as secret
- Launch at login, lives in the menu bar with a Dock icon as well

## Build

Requires macOS 12+ and the Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/HXSalman/clipman.git
cd clipman
chmod +x build.sh
./build.sh
open ClipMan.app
```

On first launch, allow ClipMan under **System Settings → Privacy & Security → Accessibility**.
This is what lets it press ⌘V for you after you pick an item.

## Shortcuts

| Keys | Action |
| --- | --- |
| ⌃⌘V | Open / close ClipMan |
| ↑ ↓ | Move selection |
| Click | Select an item |
| ↩ or double-click | Paste the selected item |
| ⌘1 – ⌘9 | Paste item 1 to 9 instantly |
| ⇥ / ⇧⇥ | Next / previous filter |
| ⌘P | Pin / unpin |
| ⌘⌫ | Delete |
| ⌘/ | Show all shortcuts |
| esc | Close |

## Privacy

History is stored locally and unencrypted in
`~/Library/Application Support/ClipMan`. Nothing is sent anywhere.

---

© 2026 Salman. All rights reserved.
