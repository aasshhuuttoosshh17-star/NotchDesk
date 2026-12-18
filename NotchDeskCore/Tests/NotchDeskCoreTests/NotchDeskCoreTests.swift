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
}
