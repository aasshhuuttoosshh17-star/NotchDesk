import XCTest
@testable import NotchDesk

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

    func testClipPinSearchRenameDelete() {
        let clips = tempClips()
        clips.add(text: "GST number 123")
        clips.add(text: "home address")
        let gst = clips.clips.first { $0.text.contains("GST") }!
        clips.togglePin(gst)
        XCTAssertEqual(clips.sorted.first?.text, "GST number 123")
        clips.rename(gst, title: "Tax")
        XCTAssertEqual(clips.search("tax").count, 1)
        XCTAssertEqual(clips.search("address").count, 1)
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
        // Defaults are Terminal + Calculator until customised.
        XCTAssertEqual(settings.launcherApps, LauncherApp.defaults)
        settings.launcherApps = [LauncherApp(bundleID: "com.example.App",
                                             path: "/Applications/App.app",
                                             name: "App")]
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.panelWidth, 600)
        XCTAssertEqual(reloaded.clockFormat, "24")
        XCTAssertFalse(reloaded.showLauncher)
        XCTAssertEqual(reloaded.launcherApps.map(\.name), ["App"])
        reloaded.resetToDefaults()
        XCTAssertEqual(reloaded.panelWidth, 560)
        XCTAssertTrue(reloaded.showLauncher)
        XCTAssertEqual(reloaded.launcherApps, LauncherApp.defaults)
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
            sampledAt: start, artworkURL: nil, volume: 50,
            shuffling: false, repeating: false,
            shuffleEnabled: true, repeatEnabled: true)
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
