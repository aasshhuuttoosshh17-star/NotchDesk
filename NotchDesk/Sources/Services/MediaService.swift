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

    @Published private(set) var track: Track?
    @Published private(set) var spotifyRunning = false
    @Published private(set) var spotifyInstalled = false
    @Published private(set) var permission: Permission = .unknown
    @Published private(set) var lastError: String?
    @Published private(set) var artwork: NSImage?

    private var pollTimer: Timer?
    private var pollSeconds = 1
    private var panelExpanded = false
    private var querying = false
    private var artworkKey: String?
    private var artworkFetchingKey: String?
    private var debounceWork: DispatchWorkItem?
    private var emptyRetryDoneFor: String?

    private static let bundleID = "com.spotify.client"
    private static let separator = "\u{1F}"

    /// Is Spotify installed? Checked three ways so it cannot
    /// false-negative on a Mac where Spotify is plainly present:
    /// a running instance with the bundle ID, LaunchServices lookup,
    /// and the app bundle on disk. Any one of them means installed.
    static func detectInstalled() -> Bool {
        if NSWorkspace.shared.runningApplications.contains(
            where: { $0.bundleIdentifier == bundleID }) {
            return true
        }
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
                && Bundle(path: $0)?.bundleIdentifier == bundleID
        }
    }

    private var spotifyIsRunning: Bool {
        NSWorkspace.shared.runningApplications.contains(
            where: { $0.bundleIdentifier == Self.bundleID })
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
            if (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .bundleIdentifier == Self.bundleID {
                self?.scheduleRefresh(delay: 0.5)
            }
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                       object: nil, queue: .main) { [weak self] note in
            if (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .bundleIdentifier == Self.bundleID {
                self?.track = nil
                self?.artwork = nil
                self?.artworkKey = nil
                self?.spotifyRunning = false
            }
        }
    }

    // MARK: - Polling lifecycle

    func start(pollSeconds: Int) {
        self.pollSeconds = max(1, pollSeconds)
        restartTimer()
        refresh()
    }

    func setPanelExpanded(_ expanded: Bool) {
        panelExpanded = expanded
        restartTimer()
        if expanded { refresh() }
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
        if panelExpanded {
            interval = TimeInterval(pollSeconds)
        } else if track?.isPlaying == true {
            interval = 2
        } else {
            interval = 5
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    private func scheduleRefresh(delay: TimeInterval) {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        debounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Query

    private static let queryScript = """
        on s(x)
            try
                if x is missing value then return ""
                return x as string
            on error
                return ""
            end try
        end s
        if application "Spotify" is not running then return "notrunning"
        tell application "Spotify"
            set d to (character id 31)
            set st to (player state as string)
            if st is "stopped" then return st
            set t to current track
            return st & d & my s(id of t) & d & my s(name of t) & d & my s(artist of t) & d & my s(album of t) & d & my s(duration of t) & d & my s(player position) & d & my s(artwork url of t) & d & my s(sound volume) & d & my s(shuffling) & d & my s(repeating) & d & my s(shuffling enabled) & d & my s(repeating enabled)
        end tell
        """

    func refresh() {
        guard !querying else { return }
        spotifyInstalled = Self.detectInstalled()
        spotifyRunning = spotifyIsRunning
        // Only a Spotify that is neither installed nor running is
        // "not installed". A running instance always gets queried,
        // whatever LaunchServices thinks.
        guard spotifyInstalled || spotifyRunning else {
            track = nil
            return
        }
        querying = true
        defer { querying = false }
        guard let script = NSAppleScript(source: Self.queryScript) else { return }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error {
            handleScriptError(error)
            return
        }
        guard let value = result.stringValue else { return }
        // Spotify answered: it is installed, full stop.
        spotifyInstalled = true
        if value == "notrunning" {
            spotifyRunning = false
            track = nil
            artwork = nil
            artworkKey = nil
            return
        }
        spotifyRunning = true
        permission = .granted
        if value == "stopped" {
            track = nil
            artwork = nil
            artworkKey = nil
            restartTimer()
            return
        }
        let parts = value.components(separatedBy: Self.separator)
        guard parts.count >= 13 else { return }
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
            shuffleEnabled: parts[11] == "true",
            repeatEnabled: parts[12] == "true")
        let wasPlaying = track?.isPlaying
        track = newTrack
        lastError = nil
        loadArtwork(for: newTrack)
        if wasPlaying != newTrack.isPlaying { restartTimer() }
    }

    private func handleScriptError(_ error: NSDictionary) {
        let number = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
        switch number {
        case -1743:
            permission = .denied
            lastError = "macOS hasn't allowed NotchDesk to control Spotify. Turn it on in System Settings → Privacy & Security → Automation."
        case -600, -609:
            // "Application isn't running" from Apple Events. If the
            // process is actually there this is transient (Spotify
            // busy/starting) — keep the track and retry, and never
            // report it as not installed.
            if spotifyIsRunning {
                spotifyInstalled = true
                spotifyRunning = true
                scheduleRefresh(delay: 0.6)
            } else {
                spotifyRunning = false
                track = nil
            }
        default:
            lastError = "Spotify didn't answer. Try again in a moment."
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
            if application "Spotify" is running then
                tell application "Spotify" to \(body)
            end if
            """
        guard let script = NSAppleScript(source: source) else { return }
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
            let script = NSAppleScript(source: "tell application \"Spotify\" to play")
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
        if var t = track { t.volume = clamped; track = t }
        command("set sound volume to \(clamped)",
                failure: "Couldn't change Spotify's volume.")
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
            DispatchQueue.main.async {
                guard let self, self.artworkFetchingKey == key else { return }
                self.artworkFetchingKey = nil
                if let data, let image = NSImage(data: data) {
                    self.artworkKey = key
                    self.artwork = image
                }
            }
        }.resume()
    }
}
