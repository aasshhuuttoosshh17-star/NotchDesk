# Contributing

Issues and pull requests are welcome.

## Building

You need macOS 26 or later and Xcode 26 or later (Swift 6.2+).

```bash
git clone https://github.com/aasshhuuttoosshh17-star/NotchDesk.git
cd NotchDesk
python3 scripts/generate_project.py
open NotchDesk.xcodeproj
```

In Xcode, select the **NotchDesk** target, open **Signing &
Capabilities**, and set **Team** to your Personal Team (a free Apple
ID works — no paid developer account needed). Then run the
**NotchDesk** scheme with ⌘R. The first build downloads the one
third-party dependency, Sparkle, via Swift Package Manager, so it
needs an internet connection.

The project file is generated, so if you add or remove source files,
re-run `python3 scripts/generate_project.py` and commit the
regenerated `project.pbxproj` rather than editing it by hand. CI
fails if the committed project file doesn't match what the generator
produces.

Core logic lives in `NotchDeskCore/` (Foundation only, no AppKit)
and tests with plain SwiftPM (Swift 6.2+):

```bash
cd NotchDeskCore && swift test
```

App tests run in Xcode under the **NotchDeskTests** scheme. CI builds
the app and runs both suites on macOS, plus the core tests on Linux.

## Layout

- `NotchDesk/Sources/App/` — app entry point, shared state, design
  tokens
- `NotchDesk/Sources/Shell/` — the notch panel, menu bar item,
  global hotkeys
- `NotchDesk/Sources/Services/` — Spotify control and lyrics,
  Starvii AI chat (the Gemini client and chat history) and the
  Keychain store for the user's Gemini API key, weather, battery,
  saved clipboard text, file shelf, system metrics, settings,
  updates
- `NotchDesk/Sources/Views/` — SwiftUI panels: Home, Starvii,
  Clipboard, Battery, Shelf, Stats, Settings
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
no tracking, and no network calls beyond the ones the app already
makes: Starvii AI chat (the conversation and any attachments to
Google Gemini, with the user's own API key, only when the user
presses send — plus one small key-validation request to Google when
a key is saved in Settings), weather (Open-Meteo for the forecast,
BigDataCloud for the city name), lyrics (LRCLIB), album artwork
(Spotify's image CDN), and — once configured — update checks.
Anything that sends more user data off the Mac, or sends it anywhere
new, won't be merged without a very good reason discussed in an
issue first. Storage follows the same rule: chats, attachments,
saved clipboard text, shelf files and the last Spotify track stay
unencrypted on the Mac, and the Gemini API key itself stays in the
macOS Keychain — never in UserDefaults, a file, a log line, or a
commit (only its last four characters are kept in UserDefaults as
a Settings hint).

## Bugs

Open an issue with your macOS version, your NotchDesk version (shown
at the bottom of Settings), what you did, what you expected, and what
happened instead. A screenshot helps if it's visual. Please don't
paste private clipboard contents or Starvii chats into issues, and
never include your Gemini API key — check screenshots of Settings
or Starvii before posting. If you have posted a key anywhere,
delete it in Google AI Studio and create a new one.
