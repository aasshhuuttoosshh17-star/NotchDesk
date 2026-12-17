import AppKit
import Combine
import Foundation

/// Music controls.
///
/// Universal Now Playing via MediaRemote has been blocked since
/// macOS 15.4 (the daemon only answers `com.apple.*`), so this
/// talks AppleScript to Music/Spotify and sends media keys.
/// AppleScript is fragile across point releases — every call is
/// best-effort, failures degrade to a graceful "not playing"
/// state, and the UI never shows a track it did not actually read.
/// All AppleScript runs on a serial background queue (a hung
/// Music/Spotify must never freeze the panel), results publish on
/// the main queue behind a generation guard so a slow stale query
/// cannot overwrite a newer one, and the panel shows artwork +
/// interpolated progress from the sampled position.
/// @unchecked Sendable: the queue discipline is the safety
/// argument — AppleScript only on the serial scriptQueue,
/// every @Published write only on the main queue, generation
/// counter only touched by refresh callers on the main
/// thread and read back on the main queue.
final class MediaService: ObservableObject, @unchecked Sendable {
    struct Track: Sendable, Equatable {
        var title: String
        var artist: String
        var album: String?
        var isPlaying: Bool
        var positionSeconds: Double?
        var durationSeconds: Double?
        /// When positionSeconds was sampled — the panel
        /// interpolates from here while playing.
        var sampledAt: Date = Date()
        /// Spotify exposes an artwork URL; Music artwork comes
        /// as image data (see fetchArtwork). nil = not exposed.
        var artworkURL: URL?
        var source: Source
        enum Source: String, Sendable { case music, spotify, none }

        /// Identity for artwork caching: same track, same art.
        var artworkKey: String { "\(source.rawValue)|\(title)|\(artist)|\(album ?? "")" }
    }

    @Published private(set) var current: Track?
    @Published private(set) var available: Bool = false
    /// The last transport failure, in plain words:
    /// Commands used to discard the AppleScript error, so a
    /// denied Automation grant or a player with nothing to
    /// play looked exactly like a working button. Nil when
    /// the last command worked. Shown in the Music panel.
    @Published private(set) var lastError: String?
    /// True while a play-from-nothing attempt is in flight,
    /// so the panel can disable Play and say "Starting…"
    /// Instead of accepting repeated taps.
    @Published private(set) var isStartingPlayback = false
    /// Bumped per start attempt so a delayed confirmation
    /// check from an older tap cannot speak for a newer one.
    private var startAttempt = 0
    /// Point-of-use Automation determination: macOS
    /// has no sanctioned API in this codebase to query the
    /// Apple Events grant without sending an event, so the
    /// first real command/query outcome reports it here —
    /// true = the event reached the player, false = macOS
    /// refused it (-1743). AppState wires this to
    /// PermissionsService so Privacy Centre stops saying
    /// "Not asked" forever. Called on the main queue.
    var onAutomationOutcome: ((Bool) -> Void)?
    /// Artwork for `current`, when the player exposes it.
    /// Nil shows the placeholder tile — never a wrong cover.
    @Published private(set) var artwork: NSImage?

    /// Serial: transport commands and the refresh after them
    /// must run in order, and AppleScript must never run on
    /// the main thread (refresh used to block panel
    /// appearance on a synchronous script round-trip).
    private let scriptQueue = DispatchQueue(label: "com.notchdesk.media-script",
                                            qos: .userInitiated)
    /// Bumped per refresh; only the newest result publishes.
    private var refreshGeneration = 0
    private var artworkKey: String?

    func refresh(completion: (@Sendable () -> Void)? = nil) {
        refreshGeneration += 1
        let generation = refreshGeneration
        scriptQueue.async { [weak self] in
            guard let self else { return }
            // Try Music first, then Spotify. Whichever answers wins.
            let track = self.query(app: "Music", source: .music)
                ?? self.query(app: "Spotify", source: .spotify)
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.refreshGeneration else { return }
                self.current = track
                self.available = track != nil
                self.isStartingPlayback = false
                if let track {
                    self.loadArtworkIfNeeded(for: track)
                } else {
                    self.artwork = nil
                    self.artworkKey = nil
                    // A fetch for the old track is now stale
                    // clear its key so its completion cannot
                    // set artwork for a track that is gone.
                    self.artworkFetchingKey = nil
                }
                completion?()
            }
        }
    }

    private func query(app: String, source: Track.Source) -> Track? {
        // Spotify additionally exposes `artwork url`; Music does
        // not, so its artwork is fetched as image data instead.
        // The fields are joined with U+2420 (␞, SYMBOL FOR
        // UNIT SEPARATOR) — a control picture that cannot appear
        // in a track title, artist, or album name, so it can
        // never split a real field the way a comma or pipe could.
        // It is load-bearing: the parser below splits on this
        // exact character, and a future player that returns an
        // artwork URL containing it would break the split — the
        // URL is the last field, so a stray separator there would
        // only corrupt the URL, never the title/artist/album.
        let artworkField = source == .spotify ? " & \"␞\" & (artwork url of current track)" : ""
        // "NOTRUNNING" distinguishes a player that is not
        // running (no Apple Event reached it, so the query
        // proves nothing about the Automation grant)
        // From one that answered (grant proven) but is
        // stopped (empty string).
        let script = """
            tell application "\(app)"
                if it is running then
                    if player state is playing or player state is paused then
                        return (name of current track) & "␞" & (artist of current track) & "␞" & (album of current track) & "␞" & (player state as text) & "␞" & (player position as text) & "␞" & (duration of current track as text)\(artworkField)
                    end if
                    return ""
                end if
            end tell
            return "NOTRUNNING"
            """
        guard let appleScript = NSAppleScript(source: script) else { return nil }
        var error: NSDictionary?
        let result = appleScript.executeAndReturnError(&error)
        guard let value = result.stringValue else {
            reportAutomationError(error)
            return nil
        }
        if value == "NOTRUNNING" { return nil }
        // The player answered an Apple Event: Automation is
        // granted for it, playing or not.
        reportAutomationOutcome(granted: true)
        guard !value.isEmpty else { return nil }
        let parts = value.components(separatedBy: "␞")
        guard parts.count >= 6 else { return nil }
        return Track(title: parts[0], artist: parts[1], album: parts[2].isEmpty ? nil : parts[2],
                     isPlaying: parts[3] == "playing",
                     positionSeconds: Double(parts[4]), durationSeconds: Double(parts[5]),
                     sampledAt: Date(),
                     artworkURL: parts.count >= 7 ? URL(string: parts[6]) : nil,
                     source: source)
    }

    /// Artwork for a newly-seen track. Best-effort: any
    /// failure leaves the placeholder. Cached by track identity
    /// so refreshes of the same track never refetch.
    /// The key used to be recorded *before* fetching, so
    /// A transient failure left the placeholder for the whole
    /// track — later refreshes returned early on the key guard
    /// and never retried. The key is now recorded only on a
    /// successful decode; a failure clears the in-flight key so
    /// the next refresh retries. `artworkFetchingKey` stops a
    /// second fetch starting while one is already in flight.
    private var artworkFetchingKey: String?

    private func loadArtworkIfNeeded(for track: Track) {
        guard track.artworkKey != artworkKey,
              track.artworkKey != artworkFetchingKey else { return }
        artworkFetchingKey = track.artworkKey
        artwork = nil
        let key = track.artworkKey
        if let url = track.artworkURL {
            URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
                guard let data, let image = NSImage(data: data) else {
                    // Fetch or decode failed — clear the
                    // in-flight key so the next refresh retries
                    // instead of showing the placeholder forever.
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.artworkFetchingKey == key else { return }
                        self.artworkFetchingKey = nil
                    }
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.artworkFetchingKey == key else { return }
                    self.artworkFetchingKey = nil
                    self.artworkKey = key
                    self.artwork = image
                }
            }.resume()
        } else if track.source == .music {
            scriptQueue.async { [weak self] in
                let image = self?.musicArtwork()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.artworkFetchingKey == key else { return }
                    self.artworkFetchingKey = nil
                    if let image {
                        self.artworkKey = key
                        self.artwork = image
                    }
                    // Nil image: key stays unrecorded, so the
                    // next refresh retries (a track can gain
                    // artwork after the player finishes loading
                    // it, and a transient script failure is not
                    // A permanent answer).
                }
            }
        } else {
            // No artwork source for this track — nothing to
            // fetch; record the key so refreshes do not spin.
            artworkFetchingKey = nil
            artworkKey = key
        }
    }

    /// Music artwork as image data via AppleScript. Runs on
    /// scriptQueue. nil when the track has no artwork or the
    /// script fails — the placeholder tile is the honest state.
    private func musicArtwork() -> NSImage? {
        let script = """
            tell application "Music"
                if it is running then
                    if player state is playing or player state is paused then
                        if (count of artworks of current track) > 0 then
                            return data of artwork 1 of current track
                        end if
                    end if
                end if
            end tell
            return ""
            """
        guard let appleScript = NSAppleScript(source: script) else { return nil }
        var error: NSDictionary?
        let result = appleScript.executeAndReturnError(&error)
        // Image data arrives as a TIFF/JPEG/PNG descriptor; the
        // empty-string fallback is typeUnicodeText. Only image
        // descriptors become artwork. ('PNG ' has no named
        // constant in the Swift SDK, unlike typeTIFF/typeJPEG.)
        let imageTypes: [DescType] = [DescType(typeTIFF), DescType(typeJPEG), DescType(0x504E_4720)]
        guard imageTypes.contains(result.descriptorType) else { return nil }
        return NSImage(data: result.data)
    }

    /// Position to display now: the sampled position,
    /// advanced by elapsed time while playing, clamped to
    /// [0, duration]. Pure, so the interpolation is testable.
    static func interpolatedPosition(position: Double?, sampledAt: Date,
                                     isPlaying: Bool, duration: Double?,
                                     now: Date) -> Double? {
        guard let position else { return nil }
        var value = position
        if isPlaying {
            value += max(0, now.timeIntervalSince(sampledAt))
        }
        value = max(0, value)
        if let duration, duration > 0 {
            value = min(value, duration)
        }
        return value
    }

    /// AppleScript error -1743 (errAEEventNotPermitted):
    /// MacOS refused the Apple Event — the Automation grant
    /// is denied. The one error that determines.
    static let automationDeniedErrorNumber = -1743

    private func reportAutomationOutcome(granted: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.onAutomationOutcome?(granted)
        }
    }

    /// A failed script only determines the grant when macOS
    /// refused the event itself; other errors (no track,
    /// player busy) prove nothing either way from a query.
    private func reportAutomationError(_ error: NSDictionary?) {
        let number = (error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue
        if number == Self.automationDeniedErrorNumber {
            reportAutomationOutcome(granted: false)
        }
    }

    private func setLastError(_ message: String?) {
        DispatchQueue.main.async { [weak self] in self?.lastError = message }
    }

    /// Runs one transport command and surfaces its outcome
    /// : success clears `lastError`; failure sets it in
    /// plain words. A command error other than -1743 still
    /// proves the event reached the player, so it reports
    /// the grant as given — only the refusal is a no.
    private func sendCommand(_ command: String, app: String, failureMessage: String) {
        scriptQueue.async { [weak self] in
            guard let self else { return }
            let script = "tell application \"\(app)\" to \(command)"
            var error: NSDictionary?
            guard let appleScript = NSAppleScript(source: script) else {
                // The script itself would not compile (player
                // not installed): no event was sent, so this
                // proves nothing about the grant.
                self.setLastError(failureMessage)
                return
            }
            let result = appleScript.executeAndReturnError(&error)
            _ = result
            if error == nil {
                self.reportAutomationOutcome(granted: true)
                self.setLastError(nil)
            } else {
                let number = (error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue
                if number == Self.automationDeniedErrorNumber {
                    self.reportAutomationOutcome(granted: false)
                    self.setLastError("macOS hasn’t allowed NotchDesk to control \(app). Turn on Automation for NotchDesk in System Settings → Privacy & Security → Automation, then try again.")
                } else {
                    self.reportAutomationOutcome(granted: true)
                    self.setLastError(failureMessage)
                }
            }
        }
        // Queued behind the command on the serial queue, so the
        // refresh reads the post-command state.
        refresh()
    }

    /// Which player Play-from-nothing should start:
    /// A running player first (it is stopped, not absent —
    /// resume it rather than launching the other), then
    /// Apple Music (ships with macOS), then Spotify. Nil =
    /// neither is installed. Pure, so the choice is testable.
    static func preferredPlayer(musicInstalled: Bool, spotifyInstalled: Bool,
                                musicRunning: Bool, spotifyRunning: Bool) -> Track.Source? {
        if musicRunning { return .music }
        if spotifyRunning { return .spotify }
        if musicInstalled { return .music }
        if spotifyInstalled { return .spotify }
        return nil
    }

    private func isInstalled(bundleID: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    private func isRunning(bundleID: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleID }
    }

    /// Play when nothing is current: the old code
    /// returned silently, so the Music panel could never
    /// start playback — only control a player the user had
    /// already started elsewhere. `tell application … to
    /// play` launches the player and resumes its last track;
    /// when it has nothing queued the command errors and the
    /// Panel says so, with the way out, instead of pretending.
    func startPlayback() {
        guard !isStartingPlayback else { return }
        guard let source = Self.preferredPlayer(
            musicInstalled: isInstalled(bundleID: "com.apple.Music"),
            spotifyInstalled: isInstalled(bundleID: "com.spotify.client"),
            musicRunning: isRunning(bundleID: "com.apple.Music"),
            spotifyRunning: isRunning(bundleID: "com.spotify.client")) else {
            lastError = "Apple Music and Spotify aren’t installed on this Mac, so there is nothing for NotchDesk to play."
            return
        }
        isStartingPlayback = true
        lastError = nil
        startAttempt += 1
        let attempt = startAttempt
        let app = source == .spotify ? "Spotify" : "Music"
        sendCommand("play", app: app,
                    failureMessage: "Couldn’t start playback in \(app) — it may have nothing queued. Open \(app), pick something to play, then use these controls.")
        // A cold-launched player can take a moment to start
        // playing, and `play` with nothing queued can succeed
        // while doing nothing. Re-check once, shortly after:
        // If still nothing is current and no error was
        // already reported, say so instead of leaving a Play
        // button that appeared to do nothing.
        // The error used to fire on a fixed 2.5 s + 1 s
        // wall-clock, even when the player was still cold-
        // launching or the serial script queue was briefly
        // blocked — the panel said "nothing is playing yet"
        // While music was starting. The error is now gated on
        // A fresh refresh *completing*: only once a real
        // query has run and still found nothing does the
        // message appear.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, attempt == self.startAttempt, self.current == nil else { return }
            self.refresh { [weak self] in
                guard let self, attempt == self.startAttempt,
                      self.current == nil, self.lastError == nil else { return }
                self.lastError = "\(app) started but nothing is playing yet — pick something in \(app), then use these controls."
            }
        }
    }

    func togglePlayPause() {
        guard let source = current?.source else {
            // Nothing current is a start, not a no-op.
            startPlayback()
            return
        }
        sendCommand("playpause", app: source == .spotify ? "Spotify" : "Music",
                    failureMessage: "Couldn’t play or pause — the player didn’t accept the command. Try again, or control it in the player itself.")
    }

    func next() {
        guard let source = current?.source else {
            lastError = "Nothing is playing yet — press Play first, then skip."
            return
        }
        sendCommand("next track", app: source == .spotify ? "Spotify" : "Music",
                    failureMessage: "Couldn’t skip to the next track — the player didn’t accept the command.")
    }

    func previous() {
        guard let source = current?.source else {
            lastError = "Nothing is playing yet — press Play first, then skip."
            return
        }
        sendCommand("previous track", app: source == .spotify ? "Spotify" : "Music",
                    failureMessage: "Couldn’t go to the previous track — the player didn’t accept the command.")
    }
}
