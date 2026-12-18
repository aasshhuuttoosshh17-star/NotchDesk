# Architecture

Swift 6, SwiftUI for the UI, AppKit for the shell, macOS 26+.

The panel is a borderless, non-activating `NSPanel` hosting SwiftUI
views, hanging directly underneath the camera notch (geometry derived
from `NSScreen.safeAreaInsets` and the auxiliary top areas, never
hardcoded). The hosting view accepts the first mouse and the panel
takes key status only while expanded, so clicks and text fields work
without stealing focus from the frontmost app.

## Pieces

- **Shell** (`NotchDesk/Sources/Shell/`) — the notch panel, menu bar
  item, and global hotkeys (Carbon `RegisterEventHotKey`, failures
  surfaced in Settings).
- **Services** (`NotchDesk/Sources/Services/`) — Spotify control
  (AppleScript, with the distributed playback notification as a
  re-query hint), saved clipboard text (manual-feed only: typed or pasted
  into the Clipboard tab, JSON in Application Support), system metrics (Mach host statistics, IOPowerSources,
  URLResourceValues, interface counters), settings (UserDefaults),
  updates (Sparkle).
- **Views** (`NotchDesk/Sources/Views/`) — pill, Home (big clock,
  Spotify, lyrics), Clipboard, Battery, Shelf, Stats, Settings.
  Dark throughout:
  solid black pill, dark Liquid Glass or solid black panel.
- **Core** (`NotchDeskCore/`) — pure logic with no AppKit: hotkey
  conflict checks and update-feed decisions. SwiftPM package, tests on
  Linux too (`cd NotchDeskCore && swift test`).

## Storage

Settings in UserDefaults (`nd.*` keys). Saved clipboard text as JSON in
`~/Library/Application Support/NotchDesk/saved-clips.json`. No
database, no account, no server.
