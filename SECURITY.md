# Security

NotchDesk is a small, local-first macOS app: no account, no
analytics, and no server of its own. Your settings, saved clipboard
text, shelf files, Starvii chats and their attachments, and the
last Spotify track (with its artwork) are stored unencrypted on
your Mac, and the app is not sandboxed. The one exception is your
Gemini API key for Starvii: the key itself lives in your Mac's
Keychain, never in a file or in UserDefaults — only its last four
characters are kept in UserDefaults so Settings can show which key
is saved. See the Privacy section of the [README](README.md) for
exactly what is stored and what network traffic there is: Starvii
chat (your conversation and attachments to Google Gemini, with your
own key, when you press send, plus one small key-validation request
to Google when you save a key), weather, lyrics and album artwork.
Updates are not configured yet, so the app never downloads code.

## Reporting a vulnerability

Please report security issues privately through GitHub's private
vulnerability reporting on this repository (Security tab → "Report a
vulnerability") rather than opening a public issue. Include what you
found, how to reproduce it, and the NotchDesk version (shown at the
bottom of the Settings tab). Never include a real Gemini API key or
private Starvii chats in a report or screenshot — use a throwaway
key if you need one to reproduce something, and if a real key has
been exposed anywhere, delete it in Google AI Studio and create a
new one.

This is a small open-source project maintained in spare time, so
responses may take a little while — thank you for reporting
responsibly.
