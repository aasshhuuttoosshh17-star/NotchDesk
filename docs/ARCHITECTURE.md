# Architecture

Swift 6, SwiftUI for the UI, AppKit for the shell, macOS 26+,
Xcode 26+ (Swift 6.2+) to build.

Collapsed, the app is invisible inside/under the camera notch — there
is no visible pill. Hovering the notch (or the top centre of the
screen on a Mac without one) shows a peek with the time, date and
weather on the left and Spotify on the right; clicking the
down-arrow expands the full panel with six tabs: Home, Clipboard,
Battery, Shelf, Stats and Settings. Files dropped on the notch or
onto the open panel from any tab go to the Shelf.

The panel is a borderless, non-activating `NSPanel` hosting SwiftUI
views, hanging directly underneath the camera notch (geometry derived
from `NSScreen.safeAreaInsets` and the auxiliary top areas, never
hardcoded). The hosting view accepts the first mouse and the panel
takes key status only while expanded, so clicks and text fields work
without stealing focus from the frontmost app.

## Pieces

- **App** (`NotchDesk/Sources/App/`) — entry point, shared app
  state, design tokens.
- **Shell** (`NotchDesk/Sources/Shell/`) — the notch panel, menu bar
  item, and global hotkeys (Carbon `RegisterEventHotKey`, failures
  surfaced in Settings).
- **Services** (`NotchDesk/Sources/Services/`) — Spotify control
  (AppleScript, with the distributed playback notification as a
  re-query hint) and synced lyrics (LRCLIB), weather (Open-Meteo,
  with BigDataCloud reverse geocoding for the city name), battery
  (the MacBook plus the devices macOS reports), saved clipboard text
  (manual-feed only: typed or pasted into the Clipboard tab), the
  file shelf (copies of dropped files), system metrics (Mach host
  statistics, IOPowerSources, URLResourceValues, interface
  counters), settings (UserDefaults), and updates (Sparkle; not
  configured yet — the placeholder feed is never fetched).
- **Views** (`NotchDesk/Sources/Views/`) — hover peek, Home (big
  clock, weather, favourite-app launcher, Spotify, lyrics),
  Clipboard, Battery, Shelf, Stats, Settings. Dark throughout.
- **Core** (`NotchDeskCore/`) — pure logic with no AppKit: hotkey
  conflict checks and update-feed decisions. SwiftPM package; its
  tests need Swift 6.2+ (`cd NotchDeskCore && swift test`) and also
  run on Linux in CI.

## Storage

All local, all unencrypted, and the app is not sandboxed. Settings in
UserDefaults (`nd.*` keys), including the cached weather city and
last reading. Saved clipboard text as JSON in
`~/Library/Application Support/NotchDesk/saved-clips.json`. Shelf
files are copies in `~/Library/Application Support/NotchDesk/Shelf/`
(with a `shelf.json` index), so they survive the originals moving.
No database, no account, no server of ours.

Network traffic is only: weather (approximate coordinates, rounded
to about 1 km, to Open-Meteo and BigDataCloud; declining Location
means no weather), lyrics (track title/artist/album/duration to
LRCLIB), and album artwork from Spotify's image CDN. Updates are not
configured yet, so there is no update traffic.

## Building

See [CONTRIBUTING.md](../CONTRIBUTING.md). In short: macOS 26+,
Xcode 26+, run `python3 scripts/generate_project.py`, set your
Personal Team under Signing & Capabilities (a free Apple ID works),
and press ⌘R. The first build downloads Sparkle via Swift Package
Manager.
