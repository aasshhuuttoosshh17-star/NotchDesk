# NotchDesk

A small floating panel that lives at the top of your screen — in the
notch if your Mac has one, centred at the top if it doesn't. Click it
(or press ⌥Space) and it expands into the tools I kept reaching for
during the day. Drag the pill wherever you like; it remembers.

Free and open source, MIT licensed. No account, no sign-in, nothing
uploaded anywhere — everything is stored locally on your Mac.

## What's in it

- **Clipboard history** with search and pinning. Passwords and other
  concealed items from password managers are never stored. Click an
  item to paste it into the app you were just using.
- **Notes and tasks** — Markdown notes, tasks with due dates,
  recurrence and reminders.
- **Focus timer** — Pomodoro-style work/break timer that keeps its
  state across relaunches.
- **Search** across your notes, tasks, clipboard, snippets,
  workspaces, settings and files.
- **Snippets** with folders, tags and trigger expansion.
- **Workspaces** that remember a set of apps, folders, notes and
  window layout, and restore them in one click.
- **Automation** — simple trigger/action recipes (time of day, focus
  start/end, workspace switch, app launch, clipboard contains).
  Destructive actions always ask first and never run on their own.
- **Dev tools** — JSON formatter, Base64, URL encode/decode, UUIDs,
  regex tester, JWT decoder, hashes, text diff, and a small API
  request builder.
- **Calendar** (opt-in): today's agenda with one-click join for
  Zoom/Meet/Teams links. Access is only requested when you open the
  calendar panel.
- **Music controls** for Apple Music and Spotify, a **file shelf**
  for drag-and-drop staging, **window switching/snapping**, and
  **system stats** (CPU, memory, battery, disk, network).

Built for macOS 26 Tahoe, with Liquid Glass throughout.

## Requirements

- macOS 26 or later
- Xcode 26 or later, to build from source

## Building

```bash
git clone https://github.com/aasshhuuttoosshh17-star/NotchDesk.git
cd NotchDesk
python3 scripts/generate_project.py
open NotchDesk.xcodeproj
```

Pick the **NotchDesk** scheme and press ⌘R.

The Xcode project is generated from the source tree, so re-run
`python3 scripts/generate_project.py` after adding or removing files
instead of editing `project.pbxproj` by hand. The only third-party
dependency is [Sparkle](https://sparkle-project.org) for updates.

The logic core (`NotchDeskCore/`) is a plain SwiftPM package with no
AppKit in it, so it builds and tests anywhere Swift runs:

```bash
cd NotchDeskCore && swift test
```

## Privacy

Everything lives in a SQLite database in
`~/Library/Application Support/NotchDesk/`. No analytics, no
tracking, no server. The only network traffic is the update check
(and whatever request you type into the API builder yourself).

Permissions — Accessibility, Calendar, Notifications, Automation —
are asked for when you first use the feature that needs them, with an
explanation of what they're for. Saying no just turns that feature
off. Settings → Privacy can export all your data or delete it.

## Contributing

Issues and pull requests are welcome. See
[CONTRIBUTING.md](CONTRIBUTING.md) for the basics, and
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for how the code is
organised.

## License

[MIT](LICENSE)
