# Architecture

Swift 6, SwiftUI for the UI, AppKit for the shell, macOS 26+.

The panel is an AppKit `NSPanel` hosting SwiftUI views
(`NSHostingView`). That seam is deliberate: SwiftUI has no good way
to make a borderless, non-activating, always-on-top pill that joins
all Spaces, and AppKit has no business drawing the panels.

## Pieces

- **Shell** (`NotchDesk/Sources/Shell/`) — the notch panel itself,
  the menu bar item, and global hotkeys (Carbon `RegisterEventHotKey`,
  with conflict detection so a failed registration is never silent).
- **Services** (`NotchDesk/Sources/Services/`) — one per feature:
  clipboard, notes, tasks, timer, snippets, workspaces, automation,
  calendar, search, windows, music, system metrics, file shelf,
  notifications, permissions, settings, updates. `AppState` owns them
  all and wires them together; views observe the service they read.
- **Views** (`NotchDesk/Sources/Views/`) — SwiftUI panels, one per
  sidebar item, plus Settings.
- **Core** (`NotchDeskCore/`) — pure logic with no AppKit or SwiftUI:
  search ranking, clipboard dedup and concealed-item detection, the
  focus-timer state machine, automation rules, snippet expansion,
  dev tools, calendar helpers, hotkey conflicts, update decisions.
  It's a SwiftPM package, so it tests on Linux too
  (`cd NotchDeskCore && swift test`). If a Core file seems to need
  AppKit, the layering is wrong.

## Storage

SQLite through the system `SQLite3` library, wrapped in
`Services/Storage.swift`. The database lives in
`~/Library/Application Support/NotchDesk/`. Schema changes are
versioned migrations with a backup taken first. There's no search
index — search reads the in-memory services directly, so a note is
findable the moment it exists.

## Privacy

No account, no analytics, no server. The only network traffic is
the Sparkle update check (and whatever request you type into the
API builder). Permissions are requested at the point of use, with a
plain-language explanation, and everything degrades gracefully if
you say no.

## Updates

Sparkle 2. The decision logic (which appcast item, if any, to
offer) is in Core and unit-tested; Sparkle itself handles the
download, signature check, install and relaunch. Builds without a
configured feed URL and EdDSA key simply report that updates aren't
configured.
