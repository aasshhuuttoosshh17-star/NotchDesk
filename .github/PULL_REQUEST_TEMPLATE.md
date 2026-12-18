## What this changes

<!-- One or two sentences: what does this pull request do, and why? -->

## How it was verified

<!-- Tests added/updated, manual checks on macOS, screenshots for UI changes. -->

- [ ] Core tests pass (`cd NotchDeskCore && swift test`)
- [ ] App builds and app tests pass in Xcode (NotchDeskTests scheme)
- [ ] If source files were added or removed, `project.pbxproj` was
      regenerated with `python3 scripts/generate_project.py`
- [ ] No new network calls, and no more user data leaves the Mac
      than the existing weather (Open-Meteo/BigDataCloud), lyrics
      (LRCLIB) and Spotify artwork requests already send

## Related issues

<!-- e.g. Fixes #123 -->
