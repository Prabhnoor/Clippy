# ClipboardToolbar (macOS Menu Bar Clipboard Manager)

Menu bar clipboard manager for macOS that:

- Lives in the toolbar/menu bar
- Tracks the last 10 clipboard items
- Supports text and images
- Opens a quick history panel with `Option+V` (Alt+V on Mac keyboards)

## Run

```bash
swift run
```

You should see a clipboard icon in the menu bar.

## Use

- Copy text or images as normal (`Cmd+C`)
- Press `Option+V` to open the history panel
- Click any item to copy it back to the clipboard
- You can also open the same list from the menu bar icon

## Notes

- The app keeps history in memory only (not persisted to disk)
- History size is currently set to 10 items in `Sources/ClipboardToolbar/main.swift`
