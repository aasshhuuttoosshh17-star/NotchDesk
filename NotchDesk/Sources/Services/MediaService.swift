import AppKit
import ApplicationServices
import Combine
import Foundation
import ImageIO

/// Spotify controls via AppleScript.
///
/// Facts this is built on (see research): `duration of current track` is
/// milliseconds while `player position` is seconds; a bare
/// `tell application "Spotify"` launches Spotify, so every script guards
/// `is running`; NSAppleScript must run on the main thread;
/// `com.spotify.client.PlaybackStateChanged` is a re-query hint, never
/// the source of truth. Polling runs only while music is on screen
/// (hover peek or Home tab) — collapsed or on other tabs there is no
/// timer and no query, so no Automation prompt can appear at launch;
/// the first query happens on first hover/expand. Command
/// confirmations are the one exception: they re-query once even if
/// the panel has since collapsed.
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
    /// True while `track` is the remembered last song and
    /// Spotify itself is not running (or has nothing loaded):
    /// shown paused, seek disabled, transport relaunches
    /// Spotify. False for a live track.
    @Published private(set) var isShowingLastTrack = false
    /// True between a transport press on the last song and
    /// Spotify answering (or the launch giving up).
    @Published private(set) var isLaunchingSpotify = false

    private var pollTimer: Timer?
    private var pollSeconds = 1
    private var panelExpanded = false
    /// True only while music is actually on screen (hover peek
    /// or Home tab). Polling exists only in that state: collapsed
    /// or on other tabs there is no timer at all, so the
    /// synchronous main-thread AppleScript can never hitch
    /// Stats/Settings scrolling or run while invisible. Showing
    /// music again always re-queries (refresh-on-show), and the
    /// distributed notification re-queries while visible.
    private var musicVisible = false
    private var querying = false
    /// Mirrors Settings → Show album artwork. Seeded from the
    /// persisted setting and kept in sync by the now-playing
    /// view; artwork is never fetched while it is off.
    private var showArtwork = true
    /// Mirrors Settings → Keep last song visible. Same seeding
    /// pattern as `showArtwork`.
    private var keepLastSong = true
    /// The remembered last track (paused copy), loaded from
    /// disk at launch and updated whenever a live track is
    /// seen. `track` shows this while Spotify is quit.
    private var lastTrack: Track?
    /// Last snapshot actually written to disk, so persisting
    /// is throttled instead of writing on every poll.
    private var lastPersisted: PersistedTrack?
    private var launchWork: DispatchWorkItem?
    private var artworkKey: String?
    private var artworkFetchingKey: String?
    /// Key whose artwork fetch already failed: never retried on
    /// every poll. Cleared when the track/key changes or the
    /// artwork setting is toggled back on.
    private var artworkFailedKey: String?
    private var debounceWork: DispatchWorkItem?
    private var emptyRetryDoneFor: String?
    /// Compiled once and reused: NSAppleScript(source:) recompiles the
    /// script on every call, which was a main-thread hitch every poll.
    private var compiledQuery: NSAppleScript?
    private var compiledQueryByID: NSAppleScript?
    /// Fixed command bodies only (playpause/next/previous), capped:
    /// parameterised commands (seek) are compiled fresh and never
    /// stored, so this can never grow per seek position.
    private var compiledCommands: [String: NSAppleScript] = [:]
    private static let compiledCommandCap = 8

    /// On-disk form of the last track. Artwork lives beside it
    /// as a PNG file so the remembered song keeps its cover
    /// with no network and no Spotify.
    private struct PersistedTrack: Codable, Equatable {
        var id: String
        var title: String
        var artist: String
        var album: String
        var positionSeconds: Double
        var durationSeconds: Double
        var artworkURLString: String?

        init(_ track: Track) {
            id = track.id
            title = track.title
            artist = track.artist
            album = track.album
            positionSeconds = track.positionSeconds
            durationSeconds = track.durationSeconds
            artworkURLString = track.artworkURL?.absoluteString
        }

        var track: Track {
            Track(id: id, title: title, artist: artist,
                  album: album, isPlaying: false,
                  positionSeconds: positionSeconds,
                  durationSeconds: durationSeconds,
                  sampledAt: Date(),
                  artworkURL: artworkURLString.flatMap {
                      MediaService.validArtworkURL($0)
                  })
        }
    }

    private static var lastTrackDirectory: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(
            "NotchDesk/LastTrack", isDirectory: true)
    }
    private static var lastTrackFile: URL {
        lastTrackDirectory.appendingPathComponent("last-track.json")
    }
    private static var lastArtworkFile: URL {
        lastTrackDirectory.appendingPathComponent("artwork.png")
    }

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
        // Same key SettingsStore persists; the view re-syncs this
        // on appear, so a change made in Settings is picked up
        // before the next artwork fetch either way.
        showArtwork = UserDefaults.standard
            .object(forKey: "nd.showArtwork") as? Bool ?? true
        keepLastSong = UserDefaults.standard
            .object(forKey: "nd.keepLastSong") as? Bool ?? true
        loadPersistedLastTrack()
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil, queue: .main) { [weak self] _ in
            // Hint only while music is on screen. Hidden, this
            // must not query: refresh-on-show covers the return.
            guard let self, self.panelExpanded, self.musicVisible
            else { return }
            self.scheduleRefresh(delay: 0.15)
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                       object: nil, queue: .main) { [weak self] note in
            guard let self,
                  Self.isSpotify(note.userInfo?[NSWorkspace.applicationUserInfoKey]
                                 as? NSRunningApplication)
            else { return }
            if !self.spotifyRunning { self.spotifyRunning = true }
            if !self.spotifyInstalled { self.spotifyInstalled = true }
            if self.panelExpanded, self.musicVisible {
                self.scheduleRefresh(delay: 0.5)
            }
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                       object: nil, queue: .main) { [weak self] note in
            guard let self,
                  Self.isSpotify(note.userInfo?[NSWorkspace.applicationUserInfoKey]
                                 as? NSRunningApplication)
            else { return }
            self.spotifyRunning = false
            // Quitting Spotify keeps the last song on screen
            // (paused) instead of blanking to "isn't running".
            self.showLastTrackOrClear()
        }
    }

    /// Keeps the artwork gate in sync with the setting. Turning
    /// it off drops any fetched image; turning it back on clears
    /// the failed-key record and loads for the current track.
    func setShowArtwork(_ enabled: Bool) {
        guard showArtwork != enabled else { return }
        showArtwork = enabled
        if enabled {
            artworkFailedKey = nil
            if panelExpanded, musicVisible, let track {
                loadArtwork(for: track)
            }
        } else {
            clearArtwork()
        }
    }

    /// Keeps the last-song gate in sync with the setting.
    /// Turning it off forgets the remembered song (disk too)
    /// and, if it was on screen, returns to the honest
    /// not-running state; a live track is untouched. Turning
    /// it on remembers the current live track immediately.
    func setKeepLastSong(_ enabled: Bool) {
        guard keepLastSong != enabled else { return }
        keepLastSong = enabled
        if enabled {
            if let track, !isShowingLastTrack {
                remember(track, force: true)
            } else if track == nil, !spotifyRunning {
                // Nothing was loaded at launch while the
                // feature was off; pick the remembered song
                // up from disk now.
                loadPersistedLastTrack()
            }
        } else {
            lastTrack = nil
            lastPersisted = nil
            deletePersistedFiles()
            if isShowingLastTrack {
                isShowingLastTrack = false
                clearTrackAndArtwork()
                status = spotifyInstalled ? .notRunning : .notInstalled
            }
        }
    }

    /// Delete-all-data: forget the remembered song and its
    /// artwork cache, on disk and on screen.
    func clearLastTrack() {
        launchWork?.cancel()
        launchWork = nil
        if isLaunchingSpotify { isLaunchingSpotify = false }
        lastTrack = nil
        lastPersisted = nil
        deletePersistedFiles()
        if isShowingLastTrack {
            isShowingLastTrack = false
            clearTrackAndArtwork()
            status = spotifyInstalled ? .notRunning : .notInstalled
        }
    }

    // MARK: - Last-track persistence

    private func loadPersistedLastTrack() {
        guard keepLastSong,
              let data = try? Data(contentsOf: Self.lastTrackFile),
              data.count <= 100_000,
              let persisted = try? JSONDecoder().decode(
                  PersistedTrack.self, from: data),
              !persisted.title.isEmpty else { return }
        lastPersisted = persisted
        lastTrack = persisted.track
        // Only display it when Spotify is actually installed:
        // "isn't installed" stays honest and wins. A running
        // Spotify replaces this on the first refresh-on-show.
        guard spotifyInstalled else {
            status = .notInstalled
            return
        }
        track = lastTrack
        isShowingLastTrack = true
        status = .hasTrack
        loadCachedArtworkFile()
    }

    /// Shows the remembered song paused, or clears to the
    /// honest empty state when there is none (never played,
    /// feature off, or Spotify not installed).
    private func showLastTrackOrClear() {
        if keepLastSong, spotifyInstalled, let lastTrack {
            var paused = lastTrack
            paused.isPlaying = false
            // Compare ignoring sampledAt: this runs on every
            // poll while Spotify is quit, and republishing an
            // identical paused track each second would churn
            // the panel and the lyrics service for nothing.
            let alreadyShowing = track.map {
                $0.id == paused.id && $0.title == paused.title
                    && $0.artist == paused.artist
                    && $0.album == paused.album
                    && !$0.isPlaying
                    && $0.positionSeconds == paused.positionSeconds
                    && $0.durationSeconds == paused.durationSeconds
                    && $0.artworkURL == paused.artworkURL
            } ?? false
            if !alreadyShowing {
                paused.sampledAt = Date()
                track = paused
            }
            if !isShowingLastTrack { isShowingLastTrack = true }
            if status != .hasTrack { status = .hasTrack }
            if artwork == nil {
                // Cached cover first; network only if the
                // cache file is genuinely absent.
                if FileManager.default.fileExists(
                    atPath: Self.lastArtworkFile.path) {
                    loadCachedArtworkFile()
                } else {
                    loadArtwork(for: paused)
                }
            }
        } else {
            if isShowingLastTrack { isShowingLastTrack = false }
            clearTrackAndArtwork()
            let newStatus: Status = spotifyInstalled
                ? .notRunning : .notInstalled
            if status != newStatus { status = newStatus }
        }
    }

    /// Remembers a live track. Writes are throttled: identity
    /// or metadata changes write immediately, position-only
    /// updates at most every ~10 seconds of playback, and
    /// pausing always writes the exact resting position.
    private func remember(_ live: Track, force: Bool = false) {
        guard keepLastSong else { return }
        var paused = live
        paused.isPlaying = false
        paused.positionSeconds = Self.interpolatedPosition(
            of: live, now: Date())
        paused.sampledAt = Date()
        lastTrack = paused
        let snapshot = PersistedTrack(paused)
        let identityChanged = lastPersisted.map {
            $0.id != snapshot.id || $0.title != snapshot.title
                || $0.artist != snapshot.artist
                || $0.album != snapshot.album
                || $0.artworkURLString != snapshot.artworkURLString
        } ?? true
        let positionMoved = lastPersisted.map {
            abs($0.positionSeconds - snapshot.positionSeconds) >= 10
        } ?? true
        guard force || identityChanged || positionMoved
                || !live.isPlaying else { return }
        guard snapshot != lastPersisted else { return }
        lastPersisted = snapshot
        if identityChanged {
            if let artwork,
               artworkKey == Self.artworkKey(for: live) {
                // Same cover already in memory (same album):
                // keep the cache file in sync with it.
                persistArtwork(artwork)
            } else {
                // The old cover must not pair with the new
                // song if Spotify quits before the new
                // artwork loads; the fetch completion
                // re-saves it.
                try? FileManager.default.removeItem(
                    at: Self.lastArtworkFile)
            }
        }
        DispatchQueue.global(qos: .utility).async {
            let dir = Self.lastTrackDirectory
            try? FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: Self.lastTrackFile,
                                options: .atomic)
            }
        }
    }

    private func deletePersistedFiles() {
        try? FileManager.default.removeItem(at: Self.lastTrackFile)
        try? FileManager.default.removeItem(at: Self.lastArtworkFile)
    }

    /// Loads the cached cover for the remembered song, if the
    /// artwork setting allows. Small file, decoded off-main.
    private func loadCachedArtworkFile() {
        guard showArtwork, artwork == nil,
              let lastTrack else { return }
        let key = Self.artworkKey(for: lastTrack)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let data = try? Data(
                      contentsOf: Self.lastArtworkFile),
                  data.count <= 5_000_000,
                  let image = NSImage(data: data) else { return }
            DispatchQueue.main.async {
                guard let self, self.artwork == nil,
                      self.track.map(Self.artworkKey(for:)) == key
                else { return }
                self.artworkKey = key
                self.artwork = image
            }
        }
    }

    /// Saves the displayed cover beside the remembered track.
    /// Called when artwork loads for the current track; the
    /// image is already downscaled, so the PNG stays small.
    private func persistArtwork(_ image: NSImage) {
        guard keepLastSong else { return }
        DispatchQueue.global(qos: .utility).async {
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(
                      using: .png, properties: [:]) else { return }
            try? FileManager.default.createDirectory(
                at: Self.lastTrackDirectory,
                withIntermediateDirectories: true)
            try? png.write(to: Self.lastArtworkFile,
                           options: .atomic)
        }
    }

    // MARK: - Polling lifecycle

    /// Records the interval only. Deliberately no timer and no
    /// query here: the first Spotify query (and any Automation
    /// prompt it may trigger) waits for the first hover/expand
    /// that actually shows music.
    func start(pollSeconds: Int) {
        self.pollSeconds = max(1, pollSeconds)
        restartTimer()
    }

    func setPanelExpanded(_ expanded: Bool, musicVisible: Bool = true) {
        panelExpanded = expanded
        self.musicVisible = expanded && musicVisible
        restartTimer()
        // Refresh-on-show is unconditional: whenever music becomes
        // visible we re-query, whatever detection believes.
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
        pollTimer = nil
        // The poll exists only while music is on screen. Collapsed
        // or on another tab: no timer, no query, full stop.
        // Refresh-on-show and (while visible) the distributed
        // notification cover every return to the music UI.
        guard panelExpanded, musicVisible else { return }
        let interval = TimeInterval(pollSeconds)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer.tolerance = min(0.25, interval * 0.1)
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    /// `allowWhenHidden` is only for command confirmations (and
    /// retries belonging to one): a play/pause/seek issued from
    /// the hotkey or menu while collapsed still confirms once.
    /// Every other scheduled refresh is dropped if music is no
    /// longer on screen when it fires.
    private func scheduleRefresh(delay: TimeInterval,
                                 allowWhenHidden: Bool = false) {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.refresh(allowWhenHidden: allowWhenHidden)
        }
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
            return pstate & delim & my strOf(id of trk) & delim & my strOf(name of trk) & delim & my strOf(artist of trk) & delim & my strOf(album of trk) & delim & my strOf(duration of trk) & delim & my strOf(player position) & delim & my strOf(artwork url of trk)
        end tell
        """

    private static let queryScriptByID = queryScript
        .replacingOccurrences(of: "application \"Spotify\"",
                              with: "application id \"com.spotify.client\"")

    /// Field order in the query reply (indices are load-bearing):
    /// 0 state, 1 id, 2 title, 3 artist, 4 album, 5 duration ms,
    /// 6 position s, 7 artwork URL. Nothing after index 7.
    func refresh(allowWhenHidden: Bool = false) {
        // No query while music is off screen, except a command
        // confirmation. This guard is about visibility only —
        // detection still never gates the query itself.
        guard allowWhenHidden || (panelExpanded && musicVisible)
        else { return }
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
            handleScriptError(error, allowWhenHidden: allowWhenHidden)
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
            showLastTrackOrClear()
            return
        }
        // Spotify answered with playback state: it is installed.
        if !spotifyInstalled { spotifyInstalled = true }
        if !spotifyRunning { spotifyRunning = true }
        if permission != .granted { permission = .granted }
        if value == "stopped" {
            // Running but nothing loaded: the last song stays
            // on screen paused, same as after a quit.
            showLastTrackOrClear()
            restartTimer()
            return
        }
        let parts = value.components(separatedBy: Self.separator)
        guard parts.count >= 8 else { return }
        func num(_ s: String) -> Double {
            // Finite or zero: a malformed reply must never put
            // NaN/inf into position maths downstream.
            let parsed = Double(s.replacingOccurrences(of: ",", with: "."))
                ?? 0
            return parsed.isFinite ? parsed : 0
        }
        let title = parts[2]
        // Spotify sometimes returns empty metadata for a moment after a
        // track change. Retry once before blanking the UI.
        if title.isEmpty, parts[0] == "playing", emptyRetryDoneFor != parts[1] {
            emptyRetryDoneFor = parts[1]
            scheduleRefresh(delay: 0.4, allowWhenHidden: allowWhenHidden)
            if track != nil { return }
        }
        // Clamp in Double space: duration 0...7 days, position
        // inside the duration. No Int conversion anywhere here.
        let duration = min(max(num(parts[5]) / 1000.0, 0), 604_800)
        let position = min(max(num(parts[6]), 0), duration)
        let newTrack = Track(
            id: parts[1],
            title: title.isEmpty ? "Unknown track" : title,
            artist: parts[3],
            album: parts[4],
            isPlaying: parts[0] == "playing",
            positionSeconds: position,
            durationSeconds: duration,
            sampledAt: Date(),
            artworkURL: Self.validArtworkURL(parts[7]))
        let wasPlaying = track?.isPlaying
        // Track changed: the previous artwork must not linger
        // under the new title while the new image loads (same
        // artwork URL = same image, so that case keeps it).
        if let old = track, old.id != newTrack.id,
           Self.artworkKey(for: newTrack) != artworkKey {
            clearArtwork()
        }
        // Publish only on a real change. Re-publishing an identical
        // track every poll re-rendered the whole panel each second;
        // progress between polls is interpolated in the view.
        if let old = track,
           old.id == newTrack.id, old.title == newTrack.title,
           old.artist == newTrack.artist, old.album == newTrack.album,
           old.isPlaying == newTrack.isPlaying,
           old.artworkURL == newTrack.artworkURL,
           abs(MediaService.interpolatedPosition(of: old, now: Date())
               - newTrack.positionSeconds) < 1.5 {
            // Keep the old sampledAt anchor; interpolation stays true.
        } else {
            track = newTrack
        }
        if status != .hasTrack { status = .hasTrack }
        if lastError != nil { lastError = nil }
        if isShowingLastTrack { isShowingLastTrack = false }
        remember(newTrack)
        loadArtwork(for: newTrack)
        if wasPlaying != newTrack.isPlaying { restartTimer() }
    }

    /// Only https artwork is ever fetched. Anything else Spotify
    /// might hand back (http, file, empty, malformed) is treated
    /// as no artwork.
    private static func validArtworkURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              url.host != nil else { return nil }
        return url
    }

    private static func artworkKey(for track: Track) -> String {
        track.artworkURL?.absoluteString ?? track.id
    }

    /// Every artwork clear goes through here so the fetching and
    /// failed keys can never be left stale by one path forgetting
    /// them. An in-flight fetch for the old key is ignored on
    /// completion because its key no longer matches.
    private func clearArtwork() {
        if artwork != nil { artwork = nil }
        artworkKey = nil
        artworkFetchingKey = nil
        artworkFailedKey = nil
    }

    private func clearTrackAndArtwork() {
        if track != nil { track = nil }
        clearArtwork()
    }

    private func handleScriptError(_ error: NSDictionary,
                                   allowWhenHidden: Bool = false) {
        let number = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
        let message = error[NSAppleScript.errorMessage] as? String ?? ""
        // Re-check ground truth at error time; never trust a stale flag.
        let runningNow = spotifyIsRunning
        if spotifyRunning != runningNow { spotifyRunning = runningNow }
        let installedNow = Self.detectInstalled() || spotifyRunning
        if spotifyInstalled != installedNow { spotifyInstalled = installedNow }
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
                scheduleRefresh(delay: 0.6, allowWhenHidden: allowWhenHidden)
            } else {
                showLastTrackOrClear()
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
                // Explicit user action in Settings: confirm once
                // even though music is not on screen.
                if status == noErr { self.refresh(allowWhenHidden: true) }
            }
        }
    }

    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Transport

    /// Runs one transport command. `cacheable` is only for the
    /// fixed bodies (playpause/next/previous); parameterised
    /// bodies (seek) compile fresh and are never stored. On any
    /// failure the caller's optimistic update is rolled back via
    /// `onFailure` and, unless permission is denied, an immediate
    /// confirmation re-query replaces the optimistic state with
    /// Spotify's truth. Success always confirms with one re-query,
    /// even if the panel collapsed in the meantime.
    private func command(_ body: String, failure: String,
                         cacheable: Bool = true,
                         onFailure: (() -> Void)? = nil) {
        let installedNow = Self.detectInstalled()
        if spotifyInstalled != installedNow { spotifyInstalled = installedNow }
        guard spotifyInstalled || spotifyIsRunning else {
            onFailure?()
            lastError = "Spotify isn't installed on this Mac."
            return
        }
        let source = """
            if application id "com.spotify.client" is running then
                tell application id "com.spotify.client" to \(body)
            end if
            """
        let script: NSAppleScript
        if cacheable, let cached = compiledCommands[body] {
            script = cached
        } else if let fresh = NSAppleScript(source: source) {
            if cacheable {
                if compiledCommands.count >= Self.compiledCommandCap {
                    compiledCommands.removeAll()
                }
                compiledCommands[body] = fresh
            }
            script = fresh
        } else {
            onFailure?()
            lastError = failure
            return
        }
        var error: NSDictionary?
        _ = script.executeAndReturnError(&error)
        if let error {
            handleScriptError(error, allowWhenHidden: true)
            onFailure?()
            if permission != .denied {
                lastError = failure
                scheduleRefresh(delay: 0.1, allowWhenHidden: true)
            }
            return
        }
        if lastError != nil { lastError = nil }
        scheduleRefresh(delay: 0.25, allowWhenHidden: true)
    }

    /// Rolls an optimistic track update back, but only if the
    /// optimistic value is still what's showing (a newer track
    /// from a confirmation query must never be clobbered).
    private func rollback(to previous: Track, optimistic: Track) {
        guard track == optimistic else { return }
        track = previous
    }

    func togglePlayPause() {
        guard !isLaunchingSpotify else { return }
        if !spotifyIsRunning {
            // Spotify is quit: pressing play relaunches it and
            // resumes. With a remembered song it shows as
            // playing optimistically and rolls back if the
            // launch fails; with none, plain launch + play.
            var optimistic: Track?
            if let previous = track {
                var playing = previous
                playing.isPlaying = true
                playing.sampledAt = Date()
                optimistic = playing
            }
            launchAndRun(["play"], optimistic: optimistic,
                         rollbackTo: track)
            return
        }
        guard let previous = track else {
            // Running but nothing loaded: play starts whatever
            // Spotify has queued.
            command("play", failure: "Couldn't play Spotify.")
            return
        }
        // Optimistic flip; rolled back immediately if the command
        // fails, otherwise the confirmation refresh corrects it.
        var optimistic = previous
        optimistic.positionSeconds = Self.interpolatedPosition(
            of: previous, now: Date())
        optimistic.sampledAt = Date()
        optimistic.isPlaying.toggle()
        track = optimistic
        command("playpause", failure: "Couldn't play or pause Spotify.",
                onFailure: { [weak self] in
                    self?.rollback(to: previous, optimistic: optimistic)
                })
    }

    func next() {
        guard !isLaunchingSpotify else { return }
        if !spotifyIsRunning {
            // Wake Spotify, skip, and play — the remembered
            // song stays on screen until the refresh lands
            // with the new track.
            launchAndRun(["next track", "play"], rollbackTo: track)
            return
        }
        command("next track", failure: "Couldn't skip to the next track.")
    }

    func previous() {
        guard !isLaunchingSpotify else { return }
        if !spotifyIsRunning {
            launchAndRun(["previous track", "play"],
                         rollbackTo: track)
            return
        }
        command("previous track",
                failure: "Couldn't go to the previous track.")
    }

    /// Launches Spotify without bringing its window forward,
    /// waits (bounded, ~8s) for the process, then sends the
    /// transport bodies. Any failure rolls the optimistic
    /// state back to the paused last song and says so in
    /// `lastError` — never a hang, never a silent no-op.
    private func launchAndRun(_ bodies: [String],
                              optimistic: Track? = nil,
                              rollbackTo: Track? = nil) {
        let installedNow = Self.detectInstalled()
        if spotifyInstalled != installedNow {
            spotifyInstalled = installedNow
        }
        let foundURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: Self.bundleID)
            ?? ["/Applications/Spotify.app",
                NSHomeDirectory() + "/Applications/Spotify.app"]
                .first(where: {
                    FileManager.default.fileExists(atPath: $0)
                })
                .map { URL(fileURLWithPath: $0) }
        guard spotifyInstalled, let appURL = foundURL else {
            lastError = "Spotify isn't installed on this Mac."
            status = .notInstalled
            return
        }
        isLaunchingSpotify = true
        if lastError != nil { lastError = nil }
        if let optimistic { track = optimistic }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        NSWorkspace.shared.openApplication(
            at: appURL, configuration: configuration
        ) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self, self.isLaunchingSpotify else { return }
                if error != nil, !self.spotifyIsRunning {
                    self.finishLaunchFailure(rollbackTo: rollbackTo)
                    return
                }
                self.waitForSpotifyThenRun(
                    bodies, attemptsLeft: 32, rollbackTo: rollbackTo)
            }
        }
    }

    private func waitForSpotifyThenRun(_ bodies: [String],
                                       attemptsLeft: Int,
                                       rollbackTo: Track?) {
        guard isLaunchingSpotify else { return }
        if spotifyIsRunning {
            // Process up is not Apple-Events-ready; a short
            // settle avoids a spurious "didn't answer" error.
            let work = DispatchWorkItem { [weak self] in
                self?.runAfterLaunch(bodies, rollbackTo: rollbackTo)
            }
            launchWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.8, execute: work)
            return
        }
        guard attemptsLeft > 0 else {
            finishLaunchFailure(rollbackTo: rollbackTo)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.waitForSpotifyThenRun(
                bodies, attemptsLeft: attemptsLeft - 1,
                rollbackTo: rollbackTo)
        }
        launchWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.25, execute: work)
    }

    private func runAfterLaunch(_ bodies: [String],
                                rollbackTo: Track?) {
        guard isLaunchingSpotify else { return }
        launchWork = nil
        if !spotifyRunning { spotifyRunning = true }
        let lines = bodies.map { "            \($0)" }
            .joined(separator: "\n")
        let source = """
            if application id "com.spotify.client" is running then
                tell application id "com.spotify.client"
            \(lines)
                end tell
            end if
            """
        var error: NSDictionary?
        _ = NSAppleScript(source: source)?
            .executeAndReturnError(&error)
        isLaunchingSpotify = false
        if let error {
            handleScriptError(error, allowWhenHidden: true)
            if permission != .denied {
                finishLaunchFailure(rollbackTo: rollbackTo,
                                    keepError: lastError)
            } else if let rollbackTo {
                track = rollbackTo
            }
            scheduleRefresh(delay: 0.6, allowWhenHidden: true)
            return
        }
        if lastError != nil { lastError = nil }
        // The remembered song stays until this refresh lands
        // with live state — no flicker to an empty state.
        scheduleRefresh(delay: 0.6, allowWhenHidden: true)
    }

    private func finishLaunchFailure(rollbackTo: Track?,
                                     keepError: String? = nil) {
        launchWork?.cancel()
        launchWork = nil
        if isLaunchingSpotify { isLaunchingSpotify = false }
        if let rollbackTo {
            var paused = rollbackTo
            paused.isPlaying = false
            paused.sampledAt = Date()
            track = paused
            if keepLastSong { isShowingLastTrack = true }
            status = .hasTrack
        }
        lastError = keepError
            ?? "Spotify didn't start. Try opening it once from Finder."
    }

    func seek(to seconds: Double) {
        // Seek is disabled on the remembered song: Spotify is
        // quit, so there is nothing to seek in. Pressing play
        // resumes from the remembered position instead.
        guard !isShowingLastTrack, spotifyIsRunning,
              let previous = track else { return }
        let target = seconds.isFinite ? seconds : 0
        let duration = previous.durationSeconds.isFinite
            ? previous.durationSeconds : 0
        let clamped = min(max(0, target), max(0, duration - 0.5))
        var optimistic = previous
        optimistic.positionSeconds = clamped
        optimistic.sampledAt = Date()
        track = optimistic
        // Fixed-point, POSIX decimal point: interpolating the
        // Double directly could emit scientific notation or a
        // locale decimal comma, neither of which AppleScript
        // parses reliably.
        let formatted = String(format: "%.3f",
                               locale: Locale(identifier: "en_US_POSIX"),
                               clamped)
        command("set player position to \(formatted)",
                failure: "Couldn't seek in Spotify.",
                cacheable: false,
                onFailure: { [weak self] in
                    self?.rollback(to: previous, optimistic: optimistic)
                })
    }

    // MARK: - Progress + artwork

    static func interpolatedPosition(of track: Track, now: Date) -> Double {
        var value = track.positionSeconds.isFinite
            ? track.positionSeconds : 0
        if track.isPlaying {
            value += max(0, now.timeIntervalSince(track.sampledAt))
        }
        let duration = track.durationSeconds.isFinite
            ? max(track.durationSeconds, 0) : 0
        return min(max(0, value), duration)
    }

    private func loadArtwork(for track: Track) {
        guard showArtwork else {
            clearArtwork()
            return
        }
        let key = Self.artworkKey(for: track)
        // Already showing, already fetching, or already failed
        // for this key: a failed fetch is never retried per poll.
        guard key != artworkKey, key != artworkFetchingKey,
              key != artworkFailedKey else { return }
        // New key: drop the stale image and the old keys first,
        // so the previous track's artwork never shows under this
        // track and no fetching/failed key is left behind.
        if artwork != nil { artwork = nil }
        artworkKey = nil
        artworkFetchingKey = nil
        artworkFailedKey = nil
        guard let url = track.artworkURL,
              url.scheme?.lowercased() == "https",
              url.host != nil else {
            // No usable artwork: remember the key so polls do
            // not re-check, without recording a fetch failure.
            artworkKey = key
            return
        }
        artworkFetchingKey = key
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            // Decode + downscale off the main thread via
            // CGImageSource thumbnailing (display size is at most
            // 104pt, so 192px is retina-sharp and cheap to draw).
            // No lockFocus drawing off-main.
            var image: NSImage?
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(status),
               let data, data.count <= 25_000_000,
               let source = CGImageSourceCreateWithData(data as CFData, nil) {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 192,
                ]
                if let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                    source, 0, options as CFDictionary) {
                    image = NSImage(
                        cgImage: thumbnail,
                        size: NSSize(width: thumbnail.width,
                                     height: thumbnail.height))
                }
            }
            DispatchQueue.main.async {
                guard let self, self.artworkFetchingKey == key else { return }
                self.artworkFetchingKey = nil
                if let image {
                    self.artworkKey = key
                    self.artwork = image
                    self.persistArtwork(image)
                } else {
                    // Record the failure: no retry until the
                    // track/key changes or artwork is toggled.
                    self.artworkFailedKey = key
                    if self.artwork != nil { self.artwork = nil }
                    self.artworkKey = nil
                }
            }
        }.resume()
    }
}
