## What this changes

<!-- One or two sentences: what does this pull request do, and why? -->

## How it was verified

<!-- Tests added/updated, manual checks on macOS, screenshots for UI changes. -->

- [ ] Core tests pass (`cd NotchDeskCore && swift test`)
- [ ] App builds and app tests pass in Xcode (NotchDeskTests scheme)
- [ ] If source files were added or removed, `project.pbxproj` was
      regenerated with `python3 scripts/generate_project.py`
- [ ] No new network calls, and no more user data leaves the Mac
      than the existing requests already send: Starvii chat and
      attachments to Google Gemini with the user's own key (on
      send, plus the key-validation check when a key is saved),
      weather (Open-Meteo/BigDataCloud), lyrics (LRCLIB) and
      Spotify artwork
- [ ] The Gemini API key stays in the macOS Keychain only (never
      committed, logged, or stored in UserDefaults/files beyond
      the existing last-four-characters hint), and Starvii chats
      stay on the Mac except when the user presses send

## Related issues

<!-- e.g. Fixes #123 -->
