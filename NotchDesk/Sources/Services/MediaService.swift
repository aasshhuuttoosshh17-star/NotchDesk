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
    private var launchWatchdogWork: DispatchWorkItem?
    /// True after a launch-and-play until a refresh proves
    /// Spotify is actually playing/paused with a live track.
    /// A stopped/not-running answer in that window is a
    /// launch failure the user must see, not a silent revert
    /// to the remembered song.
    private var awaitingLaunchVerification = false
    /// When the last launch failure was shown, so a routine
    /// refresh right after it does not clear the message
    /// before it has been read (stale-error clearing respects
    /// this window).
    private var launchFailureAt: Date?
    /// Serial queue for every last-track/artwork file write
    /// and deletion: writes land in the order they were
    /// issued, and a delete enqueued after them always wins.
    /// The generation (bumped on delete-all / opt-out) drops
    /// writes that were initiated before the delete but only
    /// reach the queue afterwards (e.g. an artwork fetch
    /// completing after delete-all).
    private let persistenceQueue = DispatchQueue(
        label: "com.notchdesk.last-track-persistence",
        qos: .utility)
    private var persistenceGeneration = 0
    private let persistenceGenerationLock = NSLock()
    private var artworkKey: String?
    private var artworkFetchingKey: String?
    /// Key whose artwork fetch already failed: never retried on
    /// every poll. Cleared when the track/key changes or the
    /// artwork setting is toggled back on.
    private var artworkFailedKey: String?
    private var debounceWork: DispatchWorkItem?
    private var debounceAllowWhenHidden = false
    private var debounceToken = 0
    /// In-flight artwork download, cancelled when the track,
    /// setting or remembered song goes away instead of
    /// completing into a state that no longer wants it.
    private var artworkTask: URLSessionDataTask?
    /// Bumped whenever artwork is cleared; a completion from
    /// before the clear can never republish, even if the same
    /// key is fetched again afterwards.
    private var artworkGeneration = 0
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
            id = String(track.id.prefix(500))
            title = String(track.title.prefix(500))
            artist = String(track.artist.prefix(500))
            album = String(track.album.prefix(500))
            // Clamped before it ever reaches disk, and again
            // on the way back in: a hand-edited or corrupt
            // file must not produce NaN/inf/absurd progress.
            let duration = Self.clampedDuration(track.durationSeconds)
            durationSeconds = duration
            positionSeconds = Self.clampedPosition(
                track.positionSeconds, duration: duration)
            artworkURLString = track.artworkURL?.absoluteString
        }

        static func clampedDuration(_ value: Double) -> Double {
            value.isFinite ? min(max(value, 0), 604_800) : 0
        }

        static func clampedPosition(_ value: Double,
                                    duration: Double) -> Double {
            value.isFinite ? min(max(value, 0), duration) : 0
        }

        var track: Track {
            let duration = Self.clampedDuration(durationSeconds)
            return Track(id: String(id.prefix(500)),
                  title: String(title.prefix(500)),
                  artist: String(artist.prefix(500)),
                  album: String(album.prefix(500)),
                  isPlaying: false,
                  positionSeconds: Self.clampedPosition(
                      positionSeconds, duration: duration),
                  durationSeconds: duration,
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
            // Known limit (deliberate): if the track changes
            // while collapsed and Spotify then quits before the
            // next hover, the remembered song can be the
            // previous track until Spotify runs again. The
            // notification payload is undocumented (no
            // guaranteed duration/artwork/position), so it is
            // never trusted as track data, and querying while
            // collapsed would break the no-query-while-hidden
            // rule (and could surface an Automation prompt
            // with no UI). Refresh-on-show corrects the live
            // case within a beat of hovering.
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
            // Spotify is up: an old "didn't start / didn't
            // answer" message is stale now.
            if !self.awaitingLaunchVerification {
                self.clearStaleError()
            }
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
            // Opting out mid-launch cancels the launch: the
            // pending wait/run work is dropped and the
            // open-application completion finds
            // isLaunchingSpotify false and does nothing, so
            // no transport command is sent for a song the
            // user just told us to forget.
            cancelLaunch()
            awaitingLaunchVerification = false
            lastTrack = nil
            lastPersisted = nil
            deletePersistedFiles()
            if isShowingLastTrack {
                isShowingLastTrack = false
                clearTrackAndArtwork()
                status = spotifyInstalled ? .notRunning : .notInstalled
                if lastError != nil { lastError = nil }
                launchFailureAt = nil
            }
        }
    }

    /// Cancels any in-flight launch-and-play. The optimistic
    /// track is the caller's to roll back / clear.
    private func cancelLaunch() {
        launchWork?.cancel()
        launchWork = nil
        launchWatchdogWork?.cancel()
        launchWatchdogWork = nil
        if isLaunchingSpotify { isLaunchingSpotify = false }
    }

    /// Clears lastError unless it is a launch failure shown
    /// moments ago that the user has not had a chance to read.
    private func clearStaleError() {
        guard lastError != nil else { return }
        if let launchFailureAt,
           Date().timeIntervalSince(launchFailureAt) < 10 {
            return
        }
        lastError = nil
        launchFailureAt = nil
    }

    /// Delete-all-data: forget the remembered song and its
    /// artwork cache, on disk and on screen.
    func clearLastTrack() {
        cancelLaunch()
        awaitingLaunchVerification = false
        lastTrack = nil
        lastPersisted = nil
        // Bumps the persistence generation and enqueues the
        // deletion on the serial queue, so a write initiated
        // before delete-all (queued, or an artwork fetch
        // completing after it) can never resurrect the files.
        deletePersistedFiles()
        if lastError != nil { lastError = nil }
        launchFailureAt = nil
        if isShowingLastTrack {
            isShowingLastTrack = false
            clearTrackAndArtwork()
            status = spotifyInstalled ? .notRunning : .notInstalled
        } else {
            // Live track stays, but its in-flight artwork
            // fetch must not persist a cover for a remembered
            // song that no longer exists.
            artworkGeneration += 1
            artworkTask?.cancel()
            artworkTask = nil
            artworkFetchingKey = nil
        }
    }

    // MARK: - Persistence ordering (serial queue + generation)

    private func currentPersistenceGeneration() -> Int {
        persistenceGenerationLock.lock()
        defer { persistenceGenerationLock.unlock() }
        return persistenceGeneration
    }

    private func bumpPersistenceGeneration() {
        persistenceGenerationLock.lock()
        persistenceGeneration += 1
        persistenceGenerationLock.unlock()
    }

    /// Runs `work` on the serial persistence queue, but only
    /// if `generation` is still current when it executes —
    /// a delete-all/opt-out in between drops the write.
    private func enqueuePersistence(
        generation: Int, _ work: @escaping @Sendable () -> Void) {
        persistenceQueue.async { [weak self] in
            guard let self,
                  self.currentPersistenceGeneration() == generation
            else { return }
            work()
        }
    }

    // MARK: - Last-track persistence

    private func loadPersistedLastTrack() {
        guard keepLastSong else { return }
        // Drain queued writes/deletes first: toggling the
        // feature back on right after opting out (or after
        // delete-all) must not read the file a queued
        // deletion is about to remove.
        persistenceQueue.sync {}
        guard let data = try? Data(contentsOf: Self.lastTrackFile),
              data.count <= 100_000,
              let persisted = try? JSONDecoder().decode(
                  PersistedTrack.self, from: data),
              !persisted.title.isEmpty,
              // A placeholder remembered by an older build is
              // not a song; never resurrect it.
              persisted.title != "Unknown track" else { return }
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
            if artwork == nil,
               artworkFailedKey != Self.artworkKey(for: paused) {
                // Cached cover first; network only if the
                // cache file is genuinely absent. A key whose
                // fetch already failed is not retried per poll.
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
        // The empty-metadata placeholder is never remembered:
        // it would replace a real last song with
        // "Unknown track" if Spotify quit in that moment.
        guard keepLastSong, !live.title.isEmpty,
              live.title != "Unknown track" else { return }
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
        // One generation for the whole snapshot: artwork and
        // JSON land in order on the serial queue, and a
        // delete-all/opt-out before they execute drops both.
        let generation = currentPersistenceGeneration()
        if identityChanged {
            if let artwork,
               artworkKey == Self.artworkKey(for: live) {
                // Same cover already in memory (same album):
                // keep the cache file in sync with it.
                persistArtwork(artwork, generation: generation)
            } else {
                // The old cover must not pair with the new
                // song if Spotify quits before the new
                // artwork loads; the fetch completion
                // re-saves it.
                enqueuePersistence(generation: generation) {
                    try? FileManager.default.removeItem(
                        at: Self.lastArtworkFile)
                }
            }
        }
        enqueuePersistence(generation: generation) {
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
        // Bump first: writes already queued execute before
        // this deletion (serial order) and are removed by
        // it; writes initiated earlier but enqueued later
        // carry the old generation and are dropped.
        bumpPersistenceGeneration()
        persistenceQueue.async {
            try? FileManager.default.removeItem(at: Self.lastTrackFile)
            try? FileManager.default.removeItem(at: Self.lastArtworkFile)
        }
    }

    /// Loads the cached cover for the remembered song, if the
    /// artwork setting allows. Small file, decoded off-main.
    private func loadCachedArtworkFile() {
        guard showArtwork, artwork == nil,
              let lastTrack else { return }
        let key = Self.artworkKey(for: lastTrack)
        guard artworkFailedKey != key else { return }
        let generation = artworkGeneration
        let persistGeneration = currentPersistenceGeneration()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let data = try? Data(contentsOf: Self.lastArtworkFile)
            let image = data.flatMap { bytes -> NSImage? in
                guard bytes.count <= 5_000_000 else { return nil }
                return NSImage(data: bytes)
            }
            DispatchQueue.main.async {
                guard let self,
                      self.artworkGeneration == generation,
                      self.artwork == nil,
                      self.track.map(Self.artworkKey(for:)) == key
                else { return }
                if let image {
                    self.artworkKey = key
                    self.artwork = image
                    return
                }
                // Corrupt/oversized cache file: delete it
                // (ordered, generation-checked) instead of
                // re-reading it on every poll, then fall back
                // to the network fetch, whose own failure is
                // negative-cached by artworkFailedKey.
                if data != nil {
                    self.enqueuePersistence(
                        generation: persistGeneration) {
                        try? FileManager.default.removeItem(
                            at: Self.lastArtworkFile)
                    }
                }
                if let track = self.track {
                    self.loadArtwork(for: track)
                }
            }
        }
    }

    /// Saves the displayed cover beside the remembered track.
    /// Called when artwork loads for the current track; the
    /// image is already downscaled, so the PNG stays small.
    private func persistArtwork(_ image: NSImage,
                                generation: Int? = nil) {
        // Rechecked here, not just by callers: a completion
        // landing after opt-out/delete-all (lastTrack gone)
        // must not recreate the artwork file.
        guard keepLastSong, lastTrack != nil else { return }
        let gen = generation ?? currentPersistenceGeneration()
        enqueuePersistence(generation: gen) {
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
        // A pending command confirmation keeps its
        // allowWhenHidden through a later visible-only
        // schedule (hover/show): replacing it with a plain
        // refresh would drop the confirmation entirely if
        // the panel then collapsed, leaving optimistic state
        // unverified. The flag only ever upgrades.
        let allow = allowWhenHidden
            || (debounceWork != nil && debounceAllowWhenHidden)
        debounceWork?.cancel()
        debounceToken += 1
        let token = debounceToken
        debounceAllowWhenHidden = allow
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.debounceToken == token {
                self.debounceWork = nil
                self.debounceAllowWhenHidden = false
            }
            self.refresh(allowWhenHidden: allow)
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
        // No AppleScript timeout is applied: NSAppleScript
        // has no timeout API, and wrapping the proven scripts
        // in an AppleScript `with timeout` clause would
        // change their error semantics for an unproven gain.
        // Spotify is a local process; a hang there is the
        // one case this cannot bound from here.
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
            verifyLaunchOutcome(live: false)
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
            verifyLaunchOutcome(live: false)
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
        launchFailureAt = nil
        awaitingLaunchVerification = false
        if isShowingLastTrack { isShowingLastTrack = false }
        remember(newTrack)
        loadArtwork(for: newTrack)
        if wasPlaying != newTrack.isPlaying { restartTimer() }
    }

    /// Post-launch verification: the refresh after a
    /// launch-and-play must find a live track. Stopped /
    /// not-running there means the play never happened —
    /// say so instead of silently reverting to the paused
    /// remembered song. Outside that window, a definitive
    /// stopped/not-running answer clears stale errors
    /// (respecting a just-shown launch failure).
    private func verifyLaunchOutcome(live: Bool) {
        if awaitingLaunchVerification {
            awaitingLaunchVerification = false
            if !live {
                lastError = "Spotify didn't start playing. Try opening it once from Finder."
                launchFailureAt = Date()
            }
            return
        }
        clearStaleError()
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
        // Cancel + invalidate any in-flight fetch: its
        // completion can neither republish nor persist.
        artworkGeneration += 1
        artworkTask?.cancel()
        artworkTask = nil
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
            // Permission is the story now, not launch
            // verification: don't let a later stopped/
            // not-running refresh overwrite this message.
            awaitingLaunchVerification = false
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
        case noErr:
            permission = .granted
            clearStaleError()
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
                if status == noErr { self.clearStaleError() }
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
        // Tell-block (not `tell ... to <body>`) so a
        // multi-line body such as "next track" + play runs
        // both verbs against Spotify in one script.
        let source = """
            if application id "com.spotify.client" is running then
                tell application id "com.spotify.client"
            \(body)
                end tell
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
        launchFailureAt = nil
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
        if isShowingLastTrack {
            // Remembered song, whether Spotify is quit or
            // merely stopped with nothing loaded: play means
            // play (never playpause, which toggles a stopped
            // player to nothing). Optimistic, rolled back on
            // failure either way.
            guard let previous = track else { return }
            var optimistic = previous
            optimistic.isPlaying = true
            optimistic.sampledAt = Date()
            if spotifyIsRunning {
                track = optimistic
                command("play", failure: "Couldn't play Spotify.",
                        onFailure: { [weak self] in
                            self?.rollback(to: previous,
                                           optimistic: optimistic)
                        })
            } else {
                launchAndRun(["play"], optimistic: optimistic,
                             rollbackTo: previous)
            }
            return
        }
        if !spotifyIsRunning {
            // Quit with no remembered song: plain launch + play.
            launchAndRun(["play"], rollbackTo: track)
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
        if isShowingLastTrack || track == nil {
            // Stopped (remembered song or nothing loaded):
            // skip alone would stay stopped, so skip + play,
            // exactly as the quit case above.
            command("next track\nplay",
                    failure: "Couldn't skip to the next track.")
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
        if isShowingLastTrack || track == nil {
            command("previous track\nplay",
                    failure: "Couldn't go to the previous track.")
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
        launchFailureAt = nil
        if let optimistic { track = optimistic }
        // Watchdog: if the open-application completion never
        // fires (or the wait chain stalls), the launch must
        // still resolve — isLaunchingSpotify stuck true would
        // disable every transport button forever.
        launchWatchdogWork?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.isLaunchingSpotify else { return }
            self.finishLaunchFailure(rollbackTo: rollbackTo)
        }
        launchWatchdogWork = watchdog
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 12, execute: watchdog)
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
        if let error {
            handleScriptError(error, allowWhenHidden: true)
            if permission != .denied {
                // finishLaunchFailure owns clearing
                // isLaunchingSpotify (its guard requires it).
                finishLaunchFailure(rollbackTo: rollbackTo,
                                    keepError: lastError)
            } else {
                cancelLaunch()
                if let rollbackTo { track = rollbackTo }
            }
            scheduleRefresh(delay: 0.6, allowWhenHidden: true)
            return
        }
        cancelLaunch()
        if lastError != nil { lastError = nil }
        launchFailureAt = nil
        // Verify: the confirmation refresh must find a live
        // track, or the failure is surfaced then.
        awaitingLaunchVerification = true
        // The remembered song stays until this refresh lands
        // with live state — no flicker to an empty state.
        scheduleRefresh(delay: 0.6, allowWhenHidden: true)
    }

    private func finishLaunchFailure(rollbackTo: Track?,
                                     keepError: String? = nil) {
        // Guard: a stale failure (after opt-out, delete-all
        // or a successful launch already resolved this) must
        // not resurrect the remembered song or an error.
        guard isLaunchingSpotify else { return }
        cancelLaunch()
        awaitingLaunchVerification = false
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
        launchFailureAt = Date()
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
        // Any fetch for the old key is cancelled, not left to
        // complete into the new track's state.
        if artwork != nil { artwork = nil }
        artworkKey = nil
        artworkFetchingKey = nil
        artworkFailedKey = nil
        artworkGeneration += 1
        artworkTask?.cancel()
        artworkTask = nil
        guard let url = track.artworkURL,
              url.scheme?.lowercased() == "https",
              url.host != nil else {
            // No usable artwork: remember the key so polls do
            // not re-check, without recording a fetch failure.
            artworkKey = key
            return
        }
        artworkFetchingKey = key
        let generation = artworkGeneration
        let persistGeneration = currentPersistenceGeneration()
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let task = URLSession.shared.dataTask(
            with: request) { [weak self] data, response, error in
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
                guard let self, self.artworkFetchingKey == key,
                      self.artworkGeneration == generation
                else { return }
                self.artworkFetchingKey = nil
                self.artworkTask = nil
                if (error as? URLError)?.code == .cancelled {
                    // Cancelled by us (track/setting changed):
                    // not a failure, never negative-cached.
                    return
                }
                if let image {
                    self.artworkKey = key
                    self.artwork = image
                    // Generation captured at fetch start: a
                    // delete-all/opt-out since then drops
                    // this write on the persistence queue.
                    self.persistArtwork(
                        image, generation: persistGeneration)
                } else {
                    // Record the failure: no retry until the
                    // track/key changes or artwork is toggled.
                    self.artworkFailedKey = key
                    if self.artwork != nil { self.artwork = nil }
                    self.artworkKey = nil
                }
            }
        }
        artworkTask = task
        task.resume()
    }
}
