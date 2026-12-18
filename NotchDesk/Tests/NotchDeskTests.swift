import XCTest
@testable import NotchDesk
import NotchDeskCore

final class NotchDeskTests: XCTestCase {

    // MARK: Saved clips (manual-feed only)

    private func tempClips() -> SavedClipsService {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nd-tests-\(UUID().uuidString)", isDirectory: true)
        return SavedClipsService(directory: dir)
    }

    func testClipAddDedupeAndPersist() {
        let clips = tempClips()
        XCTAssertEqual(clips.add(text: "hello"), .saved)
        XCTAssertEqual(clips.add(text: "world"), .saved)
        XCTAssertEqual(clips.add(text: "hello"), .alreadySaved)
        XCTAssertEqual(clips.clips.count, 2)
        XCTAssertEqual(clips.clips.first?.text, "hello")
    }

    func testClipPinRenameDelete() {
        let clips = tempClips()
        clips.add(text: "GST number 123")
        clips.add(text: "home address")
        let gst = clips.clips.first { $0.text.contains("GST") }!
        clips.togglePin(gst)
        XCTAssertEqual(clips.sorted.first?.text, "GST number 123")
        clips.rename(gst, title: "Tax")
        XCTAssertEqual(clips.sorted.first?.title, "Tax")
        clips.clearUnpinned()
        XCTAssertEqual(clips.clips.count, 1)
        clips.delete(clips.clips[0])
        XCTAssertTrue(clips.clips.isEmpty)
    }

    func testClipTrimKeepsPinned() {
        let clips = tempClips()
        clips.maxItems = 2
        clips.add(text: "pinned")
        clips.togglePin(clips.clips[0])
        clips.add(text: "a")
        clips.add(text: "b")
        clips.add(text: "c")
        XCTAssertTrue(clips.clips.contains { $0.text == "pinned" })
        XCTAssertEqual(clips.clips.filter { !$0.pinned }.count, 2)
    }

    // MARK: Settings

    func testSettingsPersistAndReset() {
        let suite = "nd.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.panelWidth = 600
        settings.clockFormat = "24"
        settings.showLauncher = false
        settings.keepLastSong = false
        settings.showOverFullScreen = false
        // Defaults are Terminal + Calculator until customised.
        XCTAssertEqual(settings.launcherApps, LauncherApp.defaults)
        settings.launcherApps = [LauncherApp(bundleID: "com.example.App",
                                             path: "/Applications/App.app",
                                             name: "App")]
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.panelWidth, 600)
        XCTAssertEqual(reloaded.clockFormat, "24")
        XCTAssertFalse(reloaded.showLauncher)
        XCTAssertFalse(reloaded.keepLastSong)
        XCTAssertFalse(reloaded.showOverFullScreen)
        XCTAssertEqual(reloaded.launcherApps.map(\.name), ["App"])
        reloaded.resetToDefaults()
        XCTAssertEqual(reloaded.panelWidth, 560)
        XCTAssertTrue(reloaded.showLauncher)
        XCTAssertTrue(reloaded.keepLastSong)
        XCTAssertTrue(reloaded.showOverFullScreen)
        XCTAssertEqual(reloaded.launcherApps, LauncherApp.defaults)
    }

    func testSettingsClampValidateAndResetClearsLastCheck() {
        let suite = "nd.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(10_000, forKey: "nd.panelWidth")
        defaults.set(0, forKey: "nd.spotifyPollSeconds")
        defaults.set(-5, forKey: "nd.statsRefreshSeconds")
        defaults.set(999_999, forKey: "nd.clipMaxItems")
        // Reserved (⌘Space), the old ⌥Space default on the
        // wrong action, and shift-only bindings.
        defaults.set("command:space", forKey: "nd.toggleShortcut")
        defaults.set("option:space", forKey: "nd.saveClipShortcut")
        defaults.set("shift:p", forKey: "nd.playPauseShortcut")
        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.panelWidth, 600)
        XCTAssertEqual(settings.spotifyPollSeconds, 1)
        XCTAssertEqual(settings.statsRefreshSeconds, 1)
        XCTAssertEqual(settings.clipMaxItems, 500)
        // Each fell back to a valid, distinct binding.
        let bindings = [settings.toggleShortcut, settings.saveClipShortcut,
                        settings.playPauseShortcut]
        XCTAssertEqual(Set(bindings).count, 3)
        for binding in bindings {
            XCTAssertTrue(binding.hasRequiredModifier)
            XCTAssertTrue(binding.isKnownKey)
        }
        settings.updateLastCheckAt = Date()
        settings.resetToDefaults()
        XCTAssertNil(settings.updateLastCheckAt)
        XCTAssertNil(defaults.object(forKey: "nd.updateLastCheckAt"))
    }

    func testLegacyOptionSpaceToggleMigratesOnce() {
        let suite = "nd.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // An existing install on the old ⌥Space default, which
        // clashed with AI-assistant/launcher apps.
        defaults.set(HotkeyConflict.legacyNotchShortcuts[0].encoded,
                     forKey: "nd.toggleShortcut")
        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.toggleShortcut,
                       HotkeyConflict.defaultNotchShortcut)
        // Deliberately recording ⌥Space again afterwards is
        // respected — the migration runs exactly once.
        settings.toggleShortcut = HotkeyConflict.legacyNotchShortcuts[0]
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.toggleShortcut,
                       HotkeyConflict.legacyNotchShortcuts[0])
    }

    // MARK: Stats formatting

    func testStatsFormat() {
        XCTAssertEqual(StatsFormat.percent(42.4), "42%")
        XCTAssertEqual(StatsFormat.percent(nil), "—")
        XCTAssertEqual(StatsFormat.gb(9.44), "9.4 GB")
        XCTAssertEqual(StatsFormat.rate(kbps: 500), "500 KB/s")
        XCTAssertEqual(StatsFormat.rate(kbps: 12_400), "12.4 MB/s")
        XCTAssertEqual(StatsFormat.minutes(125), "2:05")
        XCTAssertEqual(StatsFormat.trackTime(65), "1:05")
    }

    func testNetworkRatesWrap() {
        let previous: [String: (received: UInt32, sent: UInt32)] =
            ["en0": (received: UInt32.max - 999, sent: 0)]
        let current: [String: (received: UInt32, sent: UInt32)] =
            ["en0": (received: 1000, sent: 2000)]
        let rates = SystemMetricsService.networkRates(
            previous: previous, current: current, elapsed: 2)
        XCTAssertEqual(rates?.down ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(rates?.up ?? 0, 1.0, accuracy: 0.001)
    }

    // MARK: Spotify progress interpolation

    func testInterpolatedPosition() {
        let start = Date()
        let track = MediaService.Track(
            id: "spotify:track:x", title: "T", artist: "A", album: "",
            isPlaying: true, positionSeconds: 10, durationSeconds: 100,
            sampledAt: start, artworkURL: nil)
        XCTAssertEqual(
            MediaService.interpolatedPosition(of: track, now: start.addingTimeInterval(5)),
            15, accuracy: 0.001)
        XCTAssertEqual(
            MediaService.interpolatedPosition(of: track, now: start.addingTimeInterval(500)),
            100, accuracy: 0.001)
    }

    // MARK: Clock

    func testClockFormat24Hour() {
        let suite = "nd.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.clockFormat = "24"
        XCTAssertTrue(ClockFormat.uses24Hour(settings: settings))
        settings.clockFormat = "12"
        XCTAssertFalse(ClockFormat.uses24Hour(settings: settings))
        // No AM/PM suffix in either format.
        for format in ["12", "24"] {
            settings.clockFormat = format
            let rendered = ClockFormat.time(Date(), settings: settings)
            XCTAssertFalse(rendered.contains("AM"))
            XCTAssertFalse(rendered.contains("PM"))
        }
    }
}
