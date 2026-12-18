# Contributing

Issues and pull requests are welcome.

## Building

You need macOS 26+ and Xcode 26+.

```bash
git clone https://github.com/aasshhuuttoosshh17-star/NotchDesk.git
cd NotchDesk
python3 scripts/generate_project.py
open NotchDesk.xcodeproj
```

Run the **NotchDesk** scheme with ⌘R. The project file is generated,
so if you add or remove source files, re-run
`python3 scripts/generate_project.py` rather than editing
`project.pbxproj`.

Core logic lives in `NotchDeskCore/` (Foundation only, no AppKit)
and tests with plain SwiftPM:

```bash
cd NotchDeskCore && swift test
```

App tests run in Xcode under the **NotchDeskTests** scheme. CI builds
the app and runs both suites on macOS, plus the core tests on Linux.

## Layout

- `NotchDesk/Sources/Shell/` — the notch panel, menu bar item, hotkeys
- `NotchDesk/Sources/Services/` — Spotify control, saved clips,
  system metrics, settings, updates
- `NotchDesk/Sources/Views/` — SwiftUI panels: overview, clips,
  stats, settings
- `NotchDeskCore/` — pure logic: hotkey conflict checks and
  update-feed decisions

[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) has a bit more detail.

## Pull requests

- One change per PR, please.
- Match the existing style (Swift 6, SwiftUI for UI, AppKit for the
  shell).
- Add or update tests when behaviour changes.
- Say what you changed and how you checked it.

One ground rule: NotchDesk is local-first. No accounts, no analytics,
no tracking, and no network calls beyond update checks and fetching
Spotify album artwork. Anything that sends user data off the Mac
won't be merged.

## Bugs

Open an issue with your macOS version, what you did, what you
expected, and what happened instead. A screenshot helps if it's
visual. Please don't paste private clipboard contents into issues.
