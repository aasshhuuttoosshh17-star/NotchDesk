# Sparkle updates — setup

**Updates are not configured yet.** The app ships with a placeholder
feed address in `Info.plist` (`SUFeedURL`) and no signing key
(`SUPublicEDKey` is deliberately absent), so it reports updates as
"not set up yet" and never checks for, downloads or installs
anything — the placeholder address is never fetched. Until the steps
below are done, users update by building a newer version themselves.

[Sparkle 2](https://sparkle-project.org) is the one third-party
dependency; it is linked into the app target via Swift Package
Manager (the first build downloads it). This document is the
maintainer checklist for turning updates on at release time.

## Configuring updates (maintainer, once)

1. **Generate the EdDSA keypair** with Sparkle's `generate_keys`
   tool (ships with the Sparkle package).
   - Public key → add it to `NotchDesk/Resources/Info.plist` as
     `SUPublicEDKey`.
   - Private key → keep it somewhere safe and private (password
     manager, encrypted disk). **Never commit it or share it.** It
     signs every release; if it leaks, anyone can sign a fake
     update, and if it is lost, installed apps can no longer verify
     new releases.
2. **Host the appcast and releases** on any HTTPS host you control
   (Sparkle refuses plain-HTTP feeds), and replace the placeholder
   `SUFeedURL` in `Info.plist` with the real appcast URL. The feed
   URL lives in `Info.plist` only — never set it from code, or it
   gets persisted in UserDefaults and overrides the plist.
   Don't change the feed URL after users have installed the app
   without keeping the old URL answering: installed apps only know
   the URL baked into their `Info.plist`.

## Each release

1. Archive the app in Xcode (Release). Sparkle will not update an
   unsigned or ad-hoc-signed build, so a distributed build needs
   consistent signing (Developer ID for distribution outside the
   App Store) and notarisation for Gatekeeper.
2. Zip the exported `.app` (or make a `.dmg`) and put it on the host
   next to the appcast. Keep previous releases' files on the host
   too — Sparkle's `generate_appcast` uses them to create small
   delta updates.
3. Run `generate_appcast` in the folder with the release files. It
   signs each file with the private key and writes `appcast.xml`.
   [appcast-template.xml](appcast-template.xml) shows the shape it
   produces; never host the template itself.
4. Upload `appcast.xml` and the release files.

Automatic checks are controlled by the Settings toggle only:
`Info.plist` sets `SUEnableAutomaticChecks` to YES to suppress
Sparkle's own "check for updates automatically?" prompt, so the two
never disagree.

## Rollback

There is no downgrade path: Sparkle only offers items newer than the
running version. To roll back a bad release, ship the old code as a
new, higher version (bad 1.1 build 2 → rollback 1.1.1 build 3
containing 1.0's code), say so in the release notes, and never
delete old release files or appcast items from the host until the
next release is proven good. Updates replace only the `.app` bundle;
settings, saved clipboard text, shelf files, Starvii chats and
attachments, and the saved last Spotify track live outside it and
survive, and the Gemini API key stays in the Keychain.

## Before the first real release

Test the whole loop with a throwaway keypair and a local test feed
(never the real appcast URL): a signed newer build is offered and
installs, local data survives (settings, clipboard, shelf, Starvii
chats, last track, Keychain key), an unsigned item is never offered,
a broken feed URL fails with plain-language copy in Settings, and
no Sparkle prompt or feed-URL warning appears on second launch.
