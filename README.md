# NotchDesk

Invisible until you need it: move your mouse to your MacBook's camera
notch and a small dark panel appears underneath it showing the
time, date and weather on the left and Spotify on the right, with a
down-arrow below; click the arrow (or press ⌥Space) for the full
panel (Home, Clips, Battery, Shelf, Stats, Settings). On a Mac without a notch, hover
the top centre of the screen.

Free and open source, MIT licensed. No account, no sign-in, nothing
uploaded anywhere — everything is stored locally on your Mac.

## What's in it

- **Spotify controls** — now playing with artwork, play/pause, next and
  previous and a seek bar.
  Controlled locally with Apple Events; no Spotify account or Premium
  needed. macOS will ask once for permission to control Spotify.
- **A big clock** — large, glanceable time and date, 12/24-hour,
  with current weather underneath it in the hover peek and
  one-click Terminal and Calculator icons on Home.
- **Live synced lyrics** — on Home, below the seek bar, the current
  line highlights and scrolls in time with the song (LRCLIB).
- **Battery** — your MacBook (percentage, time remaining, health,
  cycles, temperature, adapter) plus every connected device that
  reports a battery (AirPods, headphones, mouse, keyboard), with
  percentages and charging state.
- **File shelf** — drop screenshots, screen recordings and files
  in (or drag them straight onto the notch); drag them back out
  into any app later. Files are copied into NotchDesk's own
  folder so they survive the originals moving.
- **Saved clips** — a clipboard you feed yourself. Nothing is captured
  automatically: copy something, press "Save current clipboard" (or
  ⌥⇧V), and it's there to reuse later. Pin and rename clips;
  click one to copy it back (or paste it into the previous app).
  Password-manager items are never saved.
- **Detailed system stats** — CPU usage with per-core bars, memory
  used/free/app/wired/compressed/cached in GB with pressure and swap,
  battery percentage, state, time remaining, health, cycles and
  temperature, disk used/available, and network download/upload rates
  with the active interface and IP address.
- **Settings** — panel size and style (dark Liquid Glass or solid
  black), hover behaviour, clock format, Spotify and stats refresh
  rates, clip behaviour, rebindable hotkeys, launch at login, updates.

Built for macOS 26 Tahoe, dark theme throughout.

## Requirements

- macOS 26 or later
- Xcode 26 or later, to build from source
- Spotify (desktop app) for the music controls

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

Everything lives on your Mac: settings in UserDefaults, saved clips
and shelf files in `~/Library/Application Support/NotchDesk/`. No
analytics, no tracking, no server. NotchDesk does not watch your
clipboard — a clip is saved only when you press Save. Network traffic
is only: the update check, album artwork from Spotify's image CDN,
weather from Open-Meteo (approximate location, cached 30 minutes),
and lyrics from LRCLIB (song title/artist/duration).

Permissions are asked for only when a feature needs them: Automation
(to control Spotify), Location (for weather; declining falls back to
approximate IP-based location), and, if you choose paste-on-click for
clips, Accessibility. Settings can delete all local data.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Bug reports and feature
requests are welcome via GitHub issues.

## License

MIT — see [LICENSE](LICENSE).
