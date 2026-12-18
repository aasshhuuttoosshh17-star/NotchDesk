# NotchDesk

**Your Mac, one glance away.**

Invisible until you need it: move your mouse to your MacBook's camera
notch and a small dark panel appears underneath it, showing the time,
date and weather on the left and Spotify on the right, with a
down-arrow below. Click the arrow (or press ⌥Space) for the full
panel: Home, Clipboard, Battery, Shelf, Stats and Settings. On a Mac
without a notch, hover the top centre of the screen.

Free and open source, MIT licensed. No NotchDesk account, no sign-in,
no analytics, no tracking, and no server of ours. A few features do
talk to outside services — weather, lyrics and album artwork — and
exactly what is sent is spelled out under [Privacy](#privacy) below.

## What's in it

- **Spotify controls** — now playing with artwork, play/pause, next,
  previous and a seek bar, in the hover peek and on Home. Controlled
  locally with Apple Events; macOS will ask once for permission to
  control Spotify. You need the Spotify desktop app signed in to your
  own Spotify account — NotchDesk itself needs no account and no
  Premium subscription of its own (whether a track can play is up to
  Spotify and your plan).
- **A big clock** — large, glanceable time and date (12/24-hour),
  with the current weather (icon, temperature and city) underneath it
  in the hover peek, and one-click favourite-app icons on Home:
  Terminal and Calculator by default, pick your own (up to six) in
  Settings.
- **Live synced lyrics** — on Home, below the seek bar, the current
  line highlights and scrolls in time with the song (via LRCLIB).
- **Battery** — your MacBook plus the connected devices macOS
  reports a battery for (for example AirPods, headphones, mouse or
  keyboard), with percentages and charging state. If macOS doesn't
  report a device, NotchDesk can't show it.
- **File shelf** — drop screenshots, screen recordings and files in,
  drag them straight onto the notch, or drop them onto the open panel
  from any tab (they save to the Shelf without switching tabs); drag
  them back out into any app later. Files are copied into
  NotchDesk's own folder so they survive the originals moving.
- **Clipboard** — saved text you feed yourself. Nothing is captured
  automatically: press "Save new text" (or ⌥⇧V), type or paste
  whatever you want to keep, and it's there to reuse later. Pin and
  rename saved text; click one to copy it back (or paste it into the
  previous app).
- **Detailed system stats** — CPU usage with per-core bars, memory
  used/free/app/wired/compressed/cached in GB with pressure and swap,
  battery percentage, state, time remaining, health, cycles and
  temperature, disk used/available, and network download/upload rates
  with the active interface and IP address.
- **Settings** — organised by feature: general, panel and hover,
  clock and weather, Spotify and lyrics, Home launcher, Clipboard,
  Shelf, Stats, rebindable hotkeys, updates, and privacy/data.

Built for macOS 26 Tahoe, dark theme throughout.

Updates are **not configured yet**: the app contains a placeholder
update feed address that is never fetched, so it never checks for,
downloads or installs updates. Update yourself by pulling/building a
newer version.

## Requirements

- macOS 26 or later
- Xcode 26 or later (Swift 6.2 or later), to build from source
- Spotify (desktop app) for the music controls

## Building

```bash
git clone https://github.com/aasshhuuttoosshh17-star/NotchDesk.git
cd NotchDesk
python3 scripts/generate_project.py
open NotchDesk.xcodeproj
```

In Xcode, select the **NotchDesk** target, open **Signing &
Capabilities**, and set **Team** to your Personal Team (a free Apple
ID works — no paid developer account needed). Then pick the
**NotchDesk** scheme and press ⌘R. The first build downloads the one
third-party dependency, [Sparkle](https://sparkle-project.org) (for
updates, once they are configured), so it needs an internet
connection and may take a little while.

The Xcode project is generated from the source tree, so re-run
`python3 scripts/generate_project.py` after adding or removing files
instead of editing `project.pbxproj` by hand.

The logic core (`NotchDeskCore/`) is a plain SwiftPM package with no
AppKit in it. Its tests need Swift 6.2 or later (Xcode 26 on
macOS 26 provides it):

```bash
cd NotchDeskCore && swift test
```

## Privacy

NotchDesk has no account, no analytics, no tracking and no server of
its own, and it does not watch your clipboard — text is saved only
when you type or paste it in and press Save.

Your data is stored **unencrypted on this Mac**: settings (including
the cached weather city and reading) in UserDefaults, and saved
clipboard text and shelf file copies in
`~/Library/Application Support/NotchDesk/`. Anyone with access to
your Mac account can read those files. The app is **not sandboxed**.

These features do use the network, and this is all of it:

- **Weather** (hover peek) — your approximate location, with
  coordinates rounded to about 1 km, is sent to
  [Open-Meteo](https://open-meteo.com) for the forecast and to
  [BigDataCloud](https://www.bigdatacloud.com) to turn the
  coordinates into a city name. The last city and reading are cached
  on this Mac so the peek can show instantly. If you decline the
  Location permission, there is simply no weather — no fallback
  location lookup of any kind.
- **Lyrics** — the current track's title, artist, album and duration
  are sent to [LRCLIB](https://lrclib.net) to find synced lyrics.
- **Album artwork** — fetched from Spotify's image CDN.
- **Updates** — not configured yet (see above); the placeholder feed
  is never fetched.

Permissions are asked for only when a feature needs them: Automation
(to control Spotify), Location (for the hover weather), and, if you
choose paste-on-click for saved text, Accessibility. Settings can
delete all local data.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Bug reports and feature
requests are welcome via GitHub issues.

## License

MIT — see [LICENSE](LICENSE).
