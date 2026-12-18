# NotchDesk app icon

## What exists

- `NotchDesk/Resources/Assets.xcassets/AppIcon.appiconset/` with
  all ten macOS sizes (16–512pt, @1x/@2x), rendered from one
  1024pt master.
- `scripts/generate_project.py` puts `Assets.xcassets` in the app
  target's Resources phase and sets
  `ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon`.
- `Info.plist` carries `CFBundleIconName = AppIcon`.

## Design

Flat shapes only — **no fake glass baked in**; macOS 26 applies
the Liquid Glass treatment itself.

- Deep indigo squircle on Apple's icon grid (1024 canvas,
  824 artwork, ~185 corner radius), vertical gradient
  `#2B3666 → #10142A`.
- Black notch bar at top centre with a camera dot — the Mac
  notch the product lives in.
- White capsule pill below it — the glanceable notch — with a
  mint status dot (`#2DD4BF`) and two indigo glance lines.
- Soft mint glow behind the pill; soft shadow under it. Nothing
  else: it must read at 16pt in Finder list view.

## Optional refinement

The PNG set is a real, shippable icon. On the Mac, optionally
rebuild it in **Icon Composer** (Xcode 26) as layered artwork —
background / notch / pill as separate layers — so the system
glass, dark/tinted variants and specular highlights are
first-class, then replace the PNGs (or adopt the `.icon` file).
Check at 16pt, in dark mode, and tinted before release. The
menu-bar glyph is separate: the `capsule` SF Symbol as a template
image in a square-length status item, with no explicit point size
set — macOS sizes and tints it (light/dark, system accent). See
MenuBarShell.
