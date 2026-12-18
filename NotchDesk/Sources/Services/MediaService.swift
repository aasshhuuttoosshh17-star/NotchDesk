import AppKit
import ApplicationServices
import Combine
import Foundation

/// Spotify controls via AppleScript.
///
/// Facts this is built on (see research): `duration of current track` is
/// milliseconds while `player position` is seconds; a bare
/// `tell application "Spotify"` launches Spotify, so every script guards
/// `is running`; NSAppleScript must run on the main thread;
/// `com.spotify.client.PlaybackStateChanged` is a re-query hint, never
/// the source of truth; repeat is boolean-only (no repeat-one).
final class MediaService: ObservableObject, @unchecked Sendable {
    struct Track: Equatable, Sendable {
        var id: String
        var title: String
        var artist: String
        var album: String
        var isPlaying: Bool
        var positionSeconds: Double
        var durationSeconds: Double
        var sampledAt: Date
        var artworkURL: URL?
        var volume: Int          // Spotify's own volume, 0...100
        var shuffling: Bool
        var repeating: Bool
        var shuffleEnabled: Bool
        var repeatEnabled: Bool
    }

    enum Permission: Equatable { case unknown, granted, denied, notDetermined }

    /// Honest, specific state for the UI. "Not installed" is only ever
    /// shown when every check agrees Spotify is absent; a running
    /// Spotify process can never produce it.
    enum Status: Equatable {
        case hasTrack
        case notRunning
        case notInstalled
        case permissionDenied
        case unavailable(String)
    }

    @Published private(set) var track: Track?
    @Published private(set) var spotifyRunning = false
    @Published private(set) var spotifyInstalled = false
    @Published private(set) var permission: Permission = .unknown
    @Published private(set) var lastError: String?
    @Published private(set) var status: Status = .notRunning
    @Published private(set) var artwork: NSImage?

    private var pollTimer: Timer?
    private var pollSeconds = 1
    private var panelExpanded = false
    /// True only while music is actually on screen (hover peek
    /// or Home tab). On other tabs the AppleScript poll — which
    /// runs synchronously on the main thread — slows right down
    /// so it cannot hitch Stats/Settings scrolling every second;
    /// the distributed notification still catches track changes.
    private var musicVisible = false
    private var querying = false
    private var artworkKey: String?
    private var artworkFetchingKey: String?
    private var debounceWork: DispatchWorkItem?
    private var emptyRetryDoneFor: String?
    /// Compiled once and reused: NSAppleScript(source:) recompiles the
    /// script on every call, which was a main-thread hitch every poll.
    private var compiledQuery: NSAppleScript?
    private var compiledQueryByID: NSAppleScript?
    private var compiledCommands: [String: NSAppleScript] = [:]
    private var volumeWork: DispatchWorkItem?

    private static let bundleID = "com.spotify.client"
    private static let separator = "\u{1F}"

    /// The running Spotify app, matched by bundle ID, display name or
    /// bundle file name — any one is proof it exists and is running.
    static func runningSpotify() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == bundleID
                || $0.localizedName == "Spotify"
                || $0.bundleURL?.lastPathComponent == "Spotify.app"
        }
    }

    /// Is Spotify installed? Checked every refresh, never cached:
    /// a running instance (by ID or name), LaunchServices lookup, and
    /// the app bundle on disk (by name, with or without ID match).
    static func detectInstalled() -> Bool {
        if runningSpotify() != nil { return true }
        if NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: bundleID) != nil {
            return true
        }
        let candidates = [
            "/Applications/Spotify.app",
            NSHomeDirectory() + "/Applications/Spotify.app",
        ]
        return candidates.contains {
            FileManager.default.fileExists(atPath: $0)
        }
    }

    private var spotifyIsRunning: Bool {
        Self.runningSpotify() != nil
    }

    static func isSpotify(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        return app.bundleIdentifier == bundleID
            || app.localizedName == "Spotify"
            || app.bundleURL?.lastPathComponent == "Spotify.app"
    }

    init() {
        spotifyInstalled = Self.detectInstalled()
        spotifyRunning = spotifyIsRunning
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil, queue: .main) { [weak self] _ in
            self?.scheduleRefresh(delay: 0.15)
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                       object: nil, queue: .main) { [weak self] note in
            if Self.isSpotify(note.userInfo?[NSWorkspace.applicationUserInfoKey]
                              as? NSRunningApplication) {
                self?.scheduleRefresh(delay: 0.5)
            }
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                       object: nil, queue: .main) { [weak self] note in
            if Self.isSpotify(note.userInfo?[NSWorkspace.applicationUserInfoKey]
                              as? NSRunningApplication) {
                self?.track = nil
                self?.artwork = nil
                self?.artworkKey = nil
                self?.spotifyRunning = false
                self?.status = .notRunning
            }
        }
    }

    // MARK: - Polling lifecycle

    func start(pollSeconds: Int) {
        self.pollSeconds = max(1, pollSeconds)
        restartTimer()
        refresh()
    }

    func setPanelExpanded(_ expanded: Bool, musicVisible: Bool = true) {
        panelExpanded = expanded
        self.musicVisible = expanded && musicVisible
        restartTimer()
        // Deferred: refresh() runs AppleScript synchronously on the
        // main thread; doing it at hover/expand start hitched the
        // reveal animation. Cached track shows instantly, this
        // corrects it a beat later.
        if expanded && self.musicVisible { scheduleRefresh(delay: 0.3) }
    }

    func setPollSeconds(_ seconds: Int) {
        pollSeconds = max(1, seconds)
        restartTimer()
    }

    private func restartTimer() {
        pollTimer?.invalidate()
        // Expanded: user's interval. Collapsed: slow safety net only
        // while playing; notifications cover track changes.
        let interval: TimeInterval
        if panelExpanded && musicVisible {
            interval = TimeInterval(pollSeconds)
        } else if panelExpanded {
            // Panel open but music not on screen (Stats, Settings…):
            // slow safety net only.
            interval = TimeInterval(max(5, pollSeconds))
        } else if track?.isPlaying == true {
            // Invisible: the distributed notification covers track
            // changes instantly; this is only a slow safety net so
            // AppleScript never hitches the main thread while hidden.
            interval = 5
        } else {
            interval = 10
        }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer.tolerance = min(0.25, interval * 0.1)
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func scheduleRefresh(delay: TimeInterval) {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        debounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Query

    private static let queryScript = """
        on strOf(theValue)
            try
                if theValue is missing value then return ""
                return theValue as string
            on error
                return ""
            end try
        end strOf
        if application "Spotify" is not running then return "notrunning"
        tell application "Spotify"
            set delim to (character id 31)
            set pstate to (player state as string)
            if pstate is "stopped" then return pstate
            set trk to current track
            return pstate & delim & my strOf(id of trk) & delim & my strOf(name of trk) & delim & my strOf(artist of trk) & delim & my strOf(album of trk) & delim & my strOf(duration of trk) & delim & my strOf(player position) & delim & my strOf(artwork url of trk) & delim & my strOf(sound volume) & delim & my strOf(shuffling) & delim & my strOf(repeating)
        end tell
        """

    private static let queryScriptByID = queryScript
        .replacingOccurrences(of: "application \"Spotify\"",
                              with: "application id \"com.spotify.client\"")

    func refresh() {
        guard !querying else { return }
        // Gated assignments: @Published fires on every assignment,
        // even an unchanged one, re-rendering every observer.
        // Install detection (LaunchServices + disk checks) is
        // skipped once Spotify is known installed.
        let runningNow = spotifyIsRunning
        if spotifyRunning != runningNow { spotifyRunning = runningNow }
        if !spotifyInstalled {
            let installedNow = Self.detectInstalled()
            if spotifyInstalled != installedNow { spotifyInstalled = installedNow }
        }
        // Detection never gates the query. The script itself reports
        // "notrunning", and any answer proves Spotify is installed.
        // (Gating on detection is what produced a permanent false
        // "Spotify isn't installed" while Spotify was playing.)
        querying = true
        defer { querying = false }
        if compiledQuery == nil {
            compiledQuery = NSAppleScript(source: Self.queryScript)
        }
        var error: NSDictionary?
        var result = compiledQuery?.executeAndReturnError(&error)
        if error != nil, spotifyRunning {
            // Name addressing failed while Spotify is plainly running:
            // retry addressed by bundle ID before believing the error.
            if compiledQueryByID == nil {
                compiledQueryByID = NSAppleScript(source: Self.queryScriptByID)
            }
            var retryError: NSDictionary?
            let retry = compiledQueryByID?.executeAndReturnError(&retryError)
            if retryError == nil {
                result = retry
                error = nil
            }
        }
        if let error {
            handleScriptError(error)
            return
        }
        guard let result else { return }
        guard let value = result.stringValue else { return }
        if value == "notrunning" {
            if spotifyRunning { spotifyRunning = false }
            if !spotifyInstalled {
                let installedNow = Self.detectInstalled()
                if spotifyInstalled != installedNow { spotifyInstalled = installedNow }
            }
            if track != nil { track = nil }
            if artwork != nil { artwork = nil }
            artworkKey = nil
            let newStatus: Status = spotifyInstalled ? .notRunning : .notInstalled
            if status != newStatus { status = newStatus }
            return
        }
        // Spotify answered with playback state: it is installed.
        if !spotifyInstalled { spotifyInstalled = true }
        if !spotifyRunning { spotifyRunning = true }
        if permission != .granted { permission = .granted }
        if value == "stopped" {
            if track != nil { track = nil }
            if artwork != nil { artwork = nil }
            artworkKey = nil
            if status != .notRunning { status = .notRunning }
            restartTimer()
            return
        }
        let parts = value.components(separatedBy: Self.separator)
        guard parts.count >= 11 else { return }
        func num(_ s: String) -> Double {
            Double(s.replacingOccurrences(of: ",", with: ".")) ?? 0
        }
        let title = parts[2]
        // Spotify sometimes returns empty metadata for a moment after a
        // track change. Retry once before blanking the UI.
        if title.isEmpty, parts[0] == "playing", emptyRetryDoneFor != parts[1] {
            emptyRetryDoneFor = parts[1]
            scheduleRefresh(delay: 0.4)
            if track != nil { return }
        }
        let newTrack = Track(
            id: parts[1],
            title: title.isEmpty ? "Unknown track" : title,
            artist: parts[3],
            album: parts[4],
            isPlaying: parts[0] == "playing",
            positionSeconds: num(parts[6]),
            durationSeconds: num(parts[5]) / 1000.0,
            sampledAt: Date(),
            artworkURL: URL(string: parts[7]),
            volume: Int(num(parts[8])),
            shuffling: parts[9] == "true",
            repeating: parts[10] == "true",
            shuffleEnabled: true,
            repeatEnabled: true)
        let wasPlaying = track?.isPlaying
        // Publish only on a real change. Re-publishing an identical
        // track every poll re-rendered the whole panel each second;
        // progress between polls is interpolated in the view.
        if let old = track,
           old.id == newTrack.id, old.title == newTrack.title,
           old.artist == newTrack.artist, old.album == newTrack.album,
           old.isPlaying == newTrack.isPlaying,
           old.volume == newTrack.volume,
           old.shuffling == newTrack.shuffling,
           old.repeating == newTrack.repeating,
           abs(MediaService.interpolatedPosition(of: old, now: Date())
               - newTrack.positionSeconds) < 1.5 {
            // Keep the old sampledAt anchor; interpolation stays true.
        } else {
            track = newTrack
        }
        if status != .hasTrack { status = .hasTrack }
        if lastError != nil { lastError = nil }
        loadArtwork(for: newTrack)
        if wasPlaying != newTrack.isPlaying { restartTimer() }
    }

    private func handleScriptError(_ error: NSDictionary) {
        let number = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
        let message = error[NSAppleScript.errorMessage] as? String ?? ""
        // Re-check ground truth at error time; never trust a stale flag.
        spotifyRunning = spotifyIsRunning
        spotifyInstalled = Self.detectInstalled() || spotifyRunning
        switch number {
        case -1743:
            permission = .denied
            status = .permissionDenied
            lastError = "macOS hasn't allowed NotchDesk to control Spotify. Turn it on in System Settings → Privacy & Security → Automation."
        case -600, -609, -1728, -10814:
            // "Application isn't running / can't be found" from Apple
            // Events. If the process is actually there this is
            // transient (Spotify busy/starting) — keep the track,
            // retry, and never report it as not installed.
            if spotifyRunning {
                status = track == nil ? .unavailable("Spotify is running but didn't answer yet.") : .hasTrack
                scheduleRefresh(delay: 0.6)
            } else {
                track = nil
                status = spotifyInstalled ? .notRunning : .notInstalled
            }
        default:
            let detail = message.isEmpty ? "" : " (\(message))"
            lastError = "Spotify didn't answer (error \(number))\(detail)."
            if track == nil {
                status = .unavailable(lastError ?? "Spotify didn't answer.")
            }
        }
    }

    // MARK: - Permission

    /// Checks (without prompting) whether Automation consent exists.
    /// Only meaningful while Spotify is running.
    func checkPermission() {
        guard spotifyRunning else { return }
        var target = NSAppleEventDescriptor(bundleIdentifier: Self.bundleID)
        let status = AEDeterminePermissionToAutomateTarget(
            target.aeDesc, typeWildCard, typeWildCard, false)
        switch status {
        case noErr: permission = .granted
        case -1743: permission = .denied
        case -1744: permission = .notDetermined
        default: break
        }
    }

    /// Shows the system Automation prompt. Blocks until answered, so it
    /// runs off the main thread; only call on explicit user action.
    func requestPermission() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var target = NSAppleEventDescriptor(bundleIdentifier: Self.bundleID)
            let status = AEDeterminePermissionToAutomateTarget(
                target.aeDesc, typeWildCard, typeWildCard, true)
            DispatchQueue.main.async {
                guard let self else { return }
                self.permission = status == noErr ? .granted : .denied
                if status == noErr { self.refresh() }
            }
        }
    }

    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Transport

    private func command(_ body: String, failure: String) {
        spotifyInstalled = Self.detectInstalled()
        guard spotifyInstalled || spotifyIsRunning else {
            lastError = "Spotify isn't installed on this Mac."
            return
        }
        let source = """
            if application id "com.spotify.client" is running then
                tell application id "com.spotify.client" to \(body)
            end if
            """
        let script: NSAppleScript
        if let cached = compiledCommands[body] {
            script = cached
        } else if let fresh = NSAppleScript(source: source) {
            compiledCommands[body] = fresh
            script = fresh
        } else { return }
        var error: NSDictionary?
        _ = script.executeAndReturnError(&error)
        if let error {
            handleScriptError(error)
            if permission != .denied { lastError = failure }
            return
        }
        lastError = nil
        scheduleRefresh(delay: 0.25)
    }

    func togglePlayPause() {
        if track == nil {
            // Nothing loaded: launching Spotify and pressing play is the
            // explicit user intent here, so this one may launch it.
            spotifyInstalled = Self.detectInstalled()
            guard spotifyInstalled || spotifyIsRunning else {
                lastError = "Spotify isn't installed on this Mac."
                return
            }
            let script = NSAppleScript(source: "tell application id \"com.spotify.client\" to play")
            var error: NSDictionary?
            _ = script?.executeAndReturnError(&error)
            if let error { handleScriptError(error) }
            scheduleRefresh(delay: 0.6)
            return
        }
        // Optimistic flip; the confirm refresh corrects it if wrong.
        if var t = track {
            t.positionSeconds = Self.interpolatedPosition(of: t, now: Date())
            t.sampledAt = Date()
            t.isPlaying.toggle()
            track = t
        }
        command("playpause", failure: "Couldn't play or pause Spotify.")
    }

    func next() { command("next track", failure: "Couldn't skip to the next track.") }
    func previous() { command("previous track", failure: "Couldn't go to the previous track.") }

    func seek(to seconds: Double) {
        guard let t = track else { return }
        let clamped = min(max(0, seconds), max(0, t.durationSeconds - 0.5))
        var updated = t
        updated.positionSeconds = clamped
        updated.sampledAt = Date()
        track = updated
        command("set player position to \(clamped)",
                failure: "Couldn't seek in Spotify.")
    }

    func setVolume(_ volume: Int) {
        let clamped = min(100, max(0, volume))
        if var t = track, t.volume != clamped { t.volume = clamped; track = t }
        // Slider drags fire continuously; sending AppleScript per tick
        // froze the panel. Coalesce to one command per pause.
        volumeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.command("set sound volume to \(clamped)",
                          failure: "Couldn't change Spotify's volume.")
        }
        volumeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func toggleShuffle() {
        guard let t = track, t.shuffleEnabled else { return }
        command("set shuffling to \(t.shuffling ? "false" : "true")",
                failure: "Couldn't change shuffle.")
    }

    func toggleRepeat() {
        guard let t = track, t.repeatEnabled else { return }
        command("set repeating to \(t.repeating ? "false" : "true")",
                failure: "Couldn't change repeat.")
    }

    func openSpotify() {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID)
            ?? ["/Applications/Spotify.app", NSHomeDirectory() + "/Applications/Spotify.app"]
                .first(where: { FileManager.default.fileExists(atPath: $0) })
                .map { URL(fileURLWithPath: $0) }
        if let url {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }

    // MARK: - Progress + artwork

    static func interpolatedPosition(of track: Track, now: Date) -> Double {
        var value = track.positionSeconds
        if track.isPlaying {
            value += max(0, now.timeIntervalSince(track.sampledAt))
        }
        return min(max(0, value), max(track.durationSeconds, 0))
    }

    private func loadArtwork(for track: Track) {
        let key = track.id.isEmpty ? (track.artworkURL?.absoluteString ?? "") : track.id
        guard key != artworkKey, key != artworkFetchingKey else { return }
        guard let url = track.artworkURL else {
            artwork = nil
            artworkKey = key
            return
        }
        artworkFetchingKey = key
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            // Decode + downscale off the main thread (display size is
            // at most 96pt, so 192px is retina-sharp and cheap to draw).
            var image: NSImage?
            if let data, let full = NSImage(data: data) {
                let side: CGFloat = 192
                let thumb = NSImage(size: NSSize(width: side, height: side))
                thumb.lockFocus()
                full.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
                thumb.unlockFocus()
                image = thumb
            }
            DispatchQueue.main.async {
                guard let self, self.artworkFetchingKey == key else { return }
                self.artworkFetchingKey = nil
                if let image {
                    self.artworkKey = key
                    self.artwork = image
                }
            }
        }.resume()
    }
}
