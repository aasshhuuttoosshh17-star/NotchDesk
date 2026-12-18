import XCTest
@testable import NotchDeskCore

final class NotchDeskCoreTests: XCTestCase {

    func testShortcutEncodingRoundTrip() {
        let shortcut = HotkeyConflict.Shortcut(option: true, shift: true, key: "v")
        XCTAssertEqual(HotkeyConflict.Shortcut(encoded: shortcut.encoded), shortcut)
        XCTAssertNil(HotkeyConflict.Shortcut(encoded: "nonsense"))
        XCTAssertNil(HotkeyConflict.Shortcut(encoded: "foo:v"))
    }

    func testShortcutCheck() {
        let bare = HotkeyConflict.Shortcut(key: "v")
        XCTAssertEqual(HotkeyConflict.check(bare, existing: [:]), .needsModifier)
        // Shift alone is typing, not a shortcut modifier.
        let shiftOnly = HotkeyConflict.Shortcut(shift: true, key: "v")
        XCTAssertEqual(HotkeyConflict.check(shiftOnly, existing: [:]), .needsModifier)
        // Unknown keys cannot be registered.
        let unknown = HotkeyConflict.Shortcut(option: true, key: "banana")
        XCTAssertEqual(HotkeyConflict.check(unknown, existing: [:]), .unknownKey)
        // macOS-reserved combinations are refused with the owner.
        let spotlight = HotkeyConflict.Shortcut(command: true, key: "space")
        XCTAssertEqual(
            HotkeyConflict.check(spotlight, existing: [:]),
            .conflictsWithSystem("Spotlight"))
        let taken = HotkeyConflict.Shortcut(option: true, key: "space")
        XCTAssertEqual(
            HotkeyConflict.check(taken, existing: ["Open": taken]),
            .conflictsWithExisting("Open"))
        let free = HotkeyConflict.Shortcut(option: true, shift: true, key: "v")
        XCTAssertEqual(HotkeyConflict.check(free, existing: [:]), .ok)
    }

    func testVersionComparison() {
        XCTAssertTrue(Appcast.Version("1.2") > Appcast.Version("1.1.9"))
        XCTAssertTrue(Appcast.Version("2.0") > Appcast.Version("1.9"))
        XCTAssertEqual(Appcast.Version("1.0"), Appcast.Version("1.0.0"))
    }

    // MARK: Appcast decision

    private func item(version: String, build: String,
                      signature: String? = "c2ln",
                      minimum: String? = nil,
                      maximum: String? = nil) -> Appcast.Item {
        var item = Appcast.Item(
            title: "NotchDesk \(version)",
            version: Appcast.Version(version),
            build: build,
            downloadURL: URL(string: "https://example.com/NotchDesk.zip")!)
        item.edSignature = signature
        item.minimumSystemVersion = minimum.map(Appcast.Version.init)
        item.maximumSystemVersion = maximum.map(Appcast.Version.init)
        return item
    }

    private func decide(_ items: [Appcast.Item],
                        currentVersion: String = "1.0",
                        currentBuild: String? = "10",
                        system: String = "26.0")
        -> (item: Appcast.Item?, skipped: Int,
            systemTooOld: (version: Appcast.Version,
                           minimumSystemVersion: Appcast.Version)?) {
        Appcast.newestUpdate(
            in: items,
            currentVersion: Appcast.Version(currentVersion),
            currentBuild: currentBuild,
            runningSystemVersion: Appcast.Version(system))
    }

    func testNewestUpdateOffered() {
        let decision = decide([item(version: "1.1", build: "11")])
        XCTAssertEqual(decision.item?.version, Appcast.Version("1.1"))
    }

    func testEmptySignatureIsNotSigned() {
        XCTAssertNil(decide([item(version: "1.1", build: "11",
                                   signature: "")]).item)
        XCTAssertNil(decide([item(version: "1.1", build: "11",
                                   signature: "  ")]).item)
        XCTAssertNil(decide([item(version: "1.1", build: "11",
                                   signature: nil)]).item)
    }

    func testBuildNotNewerIsNotOffered() {
        // Sparkle compares build numbers: a newer display
        // version with an older-or-equal build is refused by
        // Sparkle, so it must not be offered here either.
        XCTAssertNil(decide([item(version: "1.1", build: "10")]).item)
        XCTAssertNil(decide([item(version: "1.1", build: "9")]).item)
        // Same display version, newer build: offered.
        XCTAssertNotNil(decide([item(version: "1.0", build: "11")]).item)
    }

    func testMaximumSystemVersionHonoured() {
        // Running macOS is newer than the item supports.
        XCTAssertNil(decide([item(version: "1.1", build: "11",
                                   maximum: "25.0")]).item)
        // At the ceiling: offered.
        XCTAssertNotNil(decide([item(version: "1.1", build: "11",
                                      maximum: "26.0")]).item)
    }

    func testMinimumSystemVersionReported() {
        let decision = decide([item(version: "1.1", build: "11",
                                     minimum: "27.0")])
        XCTAssertNil(decision.item)
        XCTAssertEqual(decision.systemTooOld?.version,
                       Appcast.Version("1.1"))
        XCTAssertEqual(decision.systemTooOld?.minimumSystemVersion,
                       Appcast.Version("27.0"))
    }

    func testAppcastParseMaximumAndEmptySignature() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <title>NotchDesk</title>
            <item>
              <title>Version 1.1</title>
              <sparkle:maximumSystemVersion>26.5</sparkle:maximumSystemVersion>
              <enclosure url="https://example.com/NotchDesk.zip"
                         sparkle:version="11"
                         sparkle:shortVersionString="1.1"
                         sparkle:edSignature=""
                         length="1234" type="application/octet-stream"/>
            </item>
          </channel>
        </rss>
        """
        let parsed = Appcast.parse(Data(xml.utf8))
        guard case .success(let feed) = parsed else {
            return XCTFail("feed should parse")
        }
        XCTAssertEqual(feed.items.count, 1)
        XCTAssertEqual(feed.items.first?.maximumSystemVersion,
                       Appcast.Version("26.5"))
        // Empty edSignature attribute parses as unsigned.
        XCTAssertNil(feed.items.first?.edSignature)
    }
}
