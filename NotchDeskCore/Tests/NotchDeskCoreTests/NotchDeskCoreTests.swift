import XCTest
@testable import NotchDeskCore

final class SearchRankingTests: XCTestCase {
    func testExactBeatsPrefix() {
        XCTAssertGreaterThan(SearchRanking.score(query: "notes", title: "Notes"),
                            SearchRanking.score(query: "notes", title: "Notes App"))
    }
    func testPrefixBeatsSubstring() {
        XCTAssertGreaterThan(SearchRanking.score(query: "clip", title: "Clipboard"),
                            SearchRanking.score(query: "clip", title: "My Clipboard Tool"))
    }
    func testFuzzySubsequence() {
        XCTAssertNotNil(SearchRanking.fuzzyScore(query: "ntd", target: "notchdesk"))
        XCTAssertNil(SearchRanking.fuzzyScore(query: "zxq", target: "notchdesk"))
    }
    func testNoMatchScoresZero() {
        XCTAssertEqual(SearchRanking.score(query: "banana", title: "Clipboard"), 0)
    }
    func testEmptyQueryScoresZero() {
        XCTAssertEqual(SearchRanking.score(query: "  ", title: "Notes"), 0)
    }
    func testRankOrdersAndCaps() {
        let items = ["Notes", "NotchDesk", "Calendar", "Notes Pro", "Music"]
        let ranked = SearchRanking.rank(query: "not", items: items, title: { $0 }, limit: 2)
        XCTAssertEqual(ranked.count, 2)
        // "Notes" outranks "NotchDesk": both are prefix matches, and the
        // shorter title gets the larger short-title bonus.
        XCTAssertEqual(ranked, ["Notes", "NotchDesk"])
    }
}

final class ClipboardDedupTests: XCTestCase {
    func testFingerprintIgnoresWhitespaceAndCase() {
        XCTAssertEqual(ClipboardDedup.fingerprint("  Hello   World "), "hello world")
    }
    func testDuplicateDetection() {
        XCTAssertTrue(ClipboardDedup.isDuplicate("Hello", of: ["hello  "]))
        XCTAssertFalse(ClipboardDedup.isDuplicate("Hello", of: ["Goodbye"]))
    }
    func testEmptyCopyIsDuplicate() {
        XCTAssertTrue(ClipboardDedup.isDuplicate("   ", of: []))
    }
    func testOTPDetectedAsConcealed() {
        XCTAssertTrue(ClipboardDedup.looksConcealed(text: "482913", sourceAppBundleID: nil))
        XCTAssertTrue(ClipboardDedup.looksConcealed(text: "Your verification code is 482913", sourceAppBundleID: nil))
    }
    func testPasswordManagerAppConcealed() {
        XCTAssertTrue(ClipboardDedup.looksConcealed(text: "hunter2", sourceAppBundleID: "com.agilebits.onepassword7"))
    }
    func testNormalTextNotConcealed() {
        XCTAssertFalse(ClipboardDedup.looksConcealed(text: "Buy milk tomorrow", sourceAppBundleID: "com.apple.Notes"))
    }
    // A long alphanumeric-only token (letters + digits, no
    // symbol) is still a secret — the old check required a symbol.
    func testLongAlphanumericTokenConcealed() {
        XCTAssertTrue(ClipboardDedup.looksConcealed(text: "aB3dE5fG7hJ9kL2mN4pQ6rS8tU0vWxYz1234", sourceAppBundleID: nil))
    }
    func testLongLettersOnlyWordNotConcealed() {
        XCTAssertFalse(ClipboardDedup.looksConcealed(text: "supercalifragilisticexpialidociousword", sourceAppBundleID: nil))
    }
    func testDetectKind() {
        XCTAssertEqual(ClipboardDedup.detectKind("{\"a\":1}"), .json)
        XCTAssertEqual(ClipboardDedup.detectKind("https://notchdesk.app"), .url)
        XCTAssertEqual(ClipboardDedup.detectKind("550e8400-e29b-41d4-a716-446655440000"), .uuid)
        XCTAssertEqual(ClipboardDedup.detectKind("hello world"), .unknown)
    }

    // A bare 4-digit year is a year, not an OTP.
    func testBareYearNotConcealed() {
        XCTAssertFalse(ClipboardDedup.looksConcealed(text: "2026", sourceAppBundleID: nil))
        XCTAssertFalse(ClipboardDedup.looksConcealed(text: "1999", sourceAppBundleID: nil))
        XCTAssertFalse(ClipboardDedup.looksConcealed(text: "2100", sourceAppBundleID: nil))
        // Still an OTP when it is not a year in 1900–2100.
        XCTAssertTrue(ClipboardDedup.looksConcealed(text: "482913", sourceAppBundleID: nil))
        XCTAssertTrue(ClipboardDedup.looksConcealed(text: "1234", sourceAppBundleID: nil))
    }

    // A lowercase-hex git SHA / SHA-256 is a hash, not a
    // secret — the 32+ alphanumeric tier needs mixed case or
    // A non-hex character. A genuine token still conceals.
    func testGitSHANotConcealedButTokenIs() {
        XCTAssertFalse(ClipboardDedup.looksConcealed(
            text: "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0", sourceAppBundleID: nil))
        XCTAssertFalse(ClipboardDedup.looksConcealed(
            text: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", sourceAppBundleID: nil))
        XCTAssertTrue(ClipboardDedup.looksConcealed(
            text: "Ab3dEf5gH7jK9lM2nP4qR6sT8uV0wXyZ1234", sourceAppBundleID: nil))
        XCTAssertTrue(ClipboardDedup.looksConcealed(
            text: "k9f2m4p6q8r0t2v4x6z8a0b2c4d6e8f0a2b4c6", sourceAppBundleID: nil))
    }

    // Base64 needs a 16-char floor, a multiple-of-4
    // length, the base64 alphabet, and a re-encode round-trip.
    func testDetectKindBase64RoundTrip() {
        XCTAssertEqual(ClipboardDedup.detectKind("SGVsbG8gV29ybGQh"), .base64) // "Hello World!"
        XCTAssertEqual(ClipboardDedup.detectKind("hello"), .unknown) // Not decodable as canonical base64
        XCTAssertEqual(ClipboardDedup.detectKind("aGVsbG8="), .unknown) // Real base64, but under the 16-char floor
        XCTAssertEqual(ClipboardDedup.detectKind("HelloWorld1234567"), .unknown) // 17 chars, not a multiple of 4
        XCTAssertEqual(ClipboardDedup.detectKind("notbase64!!notbase"), .unknown) // Not the base64 alphabet
    }
}

final class FocusTimerTests: XCTestCase {
    func testWorkThenShortBreak() {
        var timer = FocusTimer(config: .init(workSeconds: 60, shortBreakSeconds: 30, longBreakSeconds: 90, sessionsBeforeLongBreak: 4))
        let start = Date()
        timer.startWork(now: start)
        XCTAssertEqual(timer.remaining(now: start), 60, accuracy: 0.01)
        XCTAssertEqual(timer.advance(now: start.addingTimeInterval(60)), .shortBreak)
        XCTAssertEqual(timer.completedWorkSessions, 1)
    }
    func testLongBreakAfterFourSessions() {
        var timer = FocusTimer(config: .init(workSeconds: 10, shortBreakSeconds: 5, longBreakSeconds: 20, sessionsBeforeLongBreak: 2))
        let t0 = Date()
        timer.startWork(now: t0); _ = timer.advance(now: t0.addingTimeInterval(10))
        _ = timer.advance(now: t0.addingTimeInterval(15)) // Break done -> idle
        timer.startWork(now: t0.addingTimeInterval(15)); let next = timer.advance(now: t0.addingTimeInterval(25))
        XCTAssertEqual(next, .longBreak)
    }
    func testPauseResume() {
        var timer = FocusTimer(config: .init(workSeconds: 100, shortBreakSeconds: 10, longBreakSeconds: 10, sessionsBeforeLongBreak: 4))
        let t0 = Date()
        timer.startWork(now: t0)
        timer.pause(now: t0.addingTimeInterval(40))
        XCTAssertEqual(timer.remaining(), 60, accuracy: 0.01)
        // Resume(into:) is gone — no-arg resume is the only
        // way back, and it restores the paused phase (work here) with
        // the remaining time it had when paused.
        timer.resume(now: t0.addingTimeInterval(100))
        XCTAssertEqual(timer.phase, .work)
        XCTAssertEqual(timer.remaining(now: t0.addingTimeInterval(100)), 60, accuracy: 0.01)
    }
    // Pausing a break and resuming with no argument must resume
    // the BREAK, not work — the old default resume(into:.work) lost it.
    func testPauseBreakResumeKeepsBreak() {
        var timer = FocusTimer(config: .init(workSeconds: 60, shortBreakSeconds: 30, longBreakSeconds: 90, sessionsBeforeLongBreak: 4))
        let t0 = Date()
        timer.startWork(now: t0)
        XCTAssertEqual(timer.advance(now: t0.addingTimeInterval(60)), .shortBreak)
        timer.pause(now: t0.addingTimeInterval(70)) // 20 s left in the break
        XCTAssertEqual(timer.phase, .paused)
        timer.resume(now: t0.addingTimeInterval(80))
        XCTAssertEqual(timer.phase, .shortBreak)
        XCTAssertEqual(timer.remaining(now: t0.addingTimeInterval(80)), 20, accuracy: 0.01)
    }
    // The pre-pause phase survives a snapshot round-trip
    // (restart while paused in a break).
    func testPauseBreakSurvivesSnapshotRoundTrip() {
        var timer = FocusTimer(config: .init(workSeconds: 60, shortBreakSeconds: 30, longBreakSeconds: 90, sessionsBeforeLongBreak: 4))
        let t0 = Date()
        timer.startWork(now: t0)
        _ = timer.advance(now: t0.addingTimeInterval(60))
        timer.pause(now: t0.addingTimeInterval(70))
        var restored = FocusTimer(config: .init(workSeconds: 60, shortBreakSeconds: 30, longBreakSeconds: 90, sessionsBeforeLongBreak: 4))
        XCTAssertFalse(restored.restore(timer.snapshot(), now: t0.addingTimeInterval(70)).changed)
        restored.resume(now: t0.addingTimeInterval(80))
        XCTAssertEqual(restored.phase, .shortBreak)
        XCTAssertEqual(restored.remaining(now: t0.addingTimeInterval(80)), 20, accuracy: 0.01)
    }

    // Resume from a paused snapshot whose remaining time
    // is missing (a pre-fix snapshot, or a corrupt one) must
    // restart the pre-pause phase at its full configured
    // duration — never stick in.paused, and never resume into
    // the wrong phase.
    func testResumeFromPausedWithoutRemainingRestartsPrePausePhase() {
        var timer = FocusTimer(config: .init(workSeconds: 60, shortBreakSeconds: 30, longBreakSeconds: 90, sessionsBeforeLongBreak: 4))
        let t0 = Date()
        let snap = FocusTimer.Snapshot(phase: .paused, phaseEndsAt: nil,
                                        remainingWhenPaused: nil, prePausePhase: .work,
                                        completedWorkSessions: 0, startedAt: nil)
        XCTAssertFalse(timer.restore(snap, now: t0).changed)
        timer.resume(now: t0)
        XCTAssertEqual(timer.phase, .work, "a paused work phase with no remaining time restarts as work")
        XCTAssertEqual(timer.remaining(now: t0), 60, accuracy: 0.01, "at the full configured duration")
        // The same snapshot with a paused break restarts the break.
        var breakTimer = FocusTimer(config: .init(workSeconds: 60, shortBreakSeconds: 30, longBreakSeconds: 90, sessionsBeforeLongBreak: 4))
        let breakSnap = FocusTimer.Snapshot(phase: .paused, phaseEndsAt: nil,
                                            remainingWhenPaused: nil, prePausePhase: .shortBreak,
                                            completedWorkSessions: 1, startedAt: nil)
        XCTAssertFalse(breakTimer.restore(breakSnap, now: t0).changed)
        breakTimer.resume(now: t0)
        XCTAssertEqual(breakTimer.phase, .shortBreak)
        XCTAssertEqual(breakTimer.remaining(now: t0), 30, accuracy: 0.01)
    }
    // Closed for 2 hours — work AND the break both ended while
    // closed, so restore must loop to idle, not stop at a stale break.
    func testRestoreLoopsPastMultipleExpiredPhases() {
        var timer = FocusTimer(config: .init(workSeconds: 60, shortBreakSeconds: 30, longBreakSeconds: 30, sessionsBeforeLongBreak: 4))
        let t0 = Date()
        timer.startWork(now: t0)
        var restored = FocusTimer(config: .init(workSeconds: 60, shortBreakSeconds: 30, longBreakSeconds: 30, sessionsBeforeLongBreak: 4))
        let result = restored.restore(timer.snapshot(), now: t0.addingTimeInterval(7200))
        XCTAssertTrue(result.changed)
        XCTAssertEqual(restored.phase, .idle)
        // The work phase that ended while closed is
        // reported with its true start and end, so the service
        // can record the count AND the history row for it.
        XCTAssertEqual(result.completedWorkSessions.count, 1)
        XCTAssertEqual(result.completedWorkSessions.first?.startedAt, t0)
        XCTAssertEqual(result.completedWorkSessions.first?.endedAt, t0.addingTimeInterval(60))
    }
    func testRestoreAfterRestartWithExpiredPhase() {
        var timer = FocusTimer(config: .init(workSeconds: 60, shortBreakSeconds: 30, longBreakSeconds: 30, sessionsBeforeLongBreak: 4))
        let t0 = Date()
        timer.startWork(now: t0)
        let snap = timer.snapshot()
        var restored = FocusTimer()
        let result = restored.restore(snap, now: t0.addingTimeInterval(120))
        XCTAssertTrue(result.changed)
        XCTAssertEqual(restored.phase, .shortBreak)
        // The expired work phase is reported (t0 → t0+60),
        // not just counted.
        XCTAssertEqual(result.completedWorkSessions.count, 1)
        XCTAssertEqual(result.completedWorkSessions.first?.startedAt, t0)
        XCTAssertEqual(result.completedWorkSessions.first?.endedAt, t0.addingTimeInterval(60))
    }
    func testRestoreUnexpiredPhase() {
        var timer = FocusTimer(config: .init(workSeconds: 600, shortBreakSeconds: 60, longBreakSeconds: 60, sessionsBeforeLongBreak: 4))
        let t0 = Date()
        timer.startWork(now: t0)
        var restored = FocusTimer()
        XCTAssertFalse(restored.restore(timer.snapshot(), now: t0.addingTimeInterval(60)).changed)
        XCTAssertEqual(restored.remaining(now: t0.addingTimeInterval(60)), 540, accuracy: 0.01)
    }

    // The stopwatch counts up with no end — advance
    // never moves it, skip ends it, and it is never a
    // pomodoro session.
    func testStopwatchCountsUpAndNeverAdvances() {
        var timer = FocusTimer()
        let t0 = Date()
        timer.startStopwatch(now: t0)
        XCTAssertEqual(timer.phase, .stopwatch)
        XCTAssertEqual(timer.elapsed(now: t0.addingTimeInterval(90)), 90, accuracy: 0.01)
        XCTAssertEqual(timer.advance(now: t0.addingTimeInterval(3600)), .stopwatch)
        XCTAssertEqual(timer.completedWorkSessions, 0)
        timer.skip(now: t0.addingTimeInterval(3600))
        XCTAssertEqual(timer.phase, .idle)
        XCTAssertEqual(timer.completedWorkSessions, 0)
    }

    // Pausing a stopwatch parks its elapsed time and
    // resume continues counting from it — not from zero,
    // and not as a countdown.
    func testStopwatchPauseResumeKeepsElapsed() {
        var timer = FocusTimer()
        let t0 = Date()
        timer.startStopwatch(now: t0)
        timer.pause(now: t0.addingTimeInterval(45))
        XCTAssertEqual(timer.phase, .paused)
        XCTAssertEqual(timer.prePausePhase, .stopwatch)
        XCTAssertEqual(timer.remaining(), 45, accuracy: 0.01)
        timer.resume(now: t0.addingTimeInterval(100))
        XCTAssertEqual(timer.phase, .stopwatch)
        XCTAssertEqual(timer.elapsed(now: t0.addingTimeInterval(110)), 55, accuracy: 0.01)
    }

    // The stopwatch's start time survives a snapshot
    // round-trip, so the elapsed time is right after a restart.
    func testStopwatchSurvivesSnapshotRoundTrip() {
        var timer = FocusTimer()
        let t0 = Date()
        timer.startStopwatch(now: t0)
        var restored = FocusTimer()
        XCTAssertFalse(restored.restore(timer.snapshot(), now: t0.addingTimeInterval(30)).changed)
        XCTAssertEqual(restored.phase, .stopwatch)
        XCTAssertEqual(restored.elapsed(now: t0.addingTimeInterval(30)), 30, accuracy: 0.01)
    }

    // Work sessions record their start time, which is
    // what the service writes into focus_sessions.
    func testWorkPhaseRecordsStartTime() {
        var timer = FocusTimer(config: .init(workSeconds: 60, shortBreakSeconds: 30, longBreakSeconds: 90, sessionsBeforeLongBreak: 4))
        let t0 = Date()
        timer.startWork(now: t0)
        XCTAssertEqual(timer.phaseStartedAt, t0)
    }
}

final class HotkeyConflictTests: XCTestCase {
    func testSpotlightConflictRejected() {
        let verdict = HotkeyConflict.check(.init(command: true, key: "space"), existing: [:])
        if case .conflictsWithSystem(let owner) = verdict { XCTAssertEqual(owner, "Spotlight") }
        else { XCTFail("expected system conflict") }
    }
    func testDefaultNotchShortcutIsFree() {
        XCTAssertEqual(HotkeyConflict.check(HotkeyConflict.defaultNotchShortcut, existing: [:]), .ok)
    }
    func testExistingActionConflict() {
        let verdict = HotkeyConflict.check(.init(option: true, key: "d"),
                                           existing: ["Open dashboard": .init(option: true, key: "d")])
        if case .conflictsWithExisting = verdict { } else { XCTFail("expected existing conflict") }
    }
    // A bare key with no modifier must not pass the
    // conflict check — it matches nothing reserved, so without
    // this it returned.ok and the recorder accepted it.
    func testBareKeyNeedsModifier() {
        XCTAssertEqual(HotkeyConflict.check(.init(key: "space"), existing: [:]), .needsModifier)
        XCTAssertEqual(HotkeyConflict.check(.init(key: "k"), existing: [:]), .needsModifier)
        XCTAssertEqual(HotkeyConflict.check(.init(option: true, key: "k"), existing: [:]), .ok)
    }

    // Display names capitalise single characters and
    // named keys; unknown modifier tokens fail to parse.
    func testDisplayNameCapitalisation() {
        XCTAssertEqual(HotkeyConflict.Shortcut.displayName(for: "k"), "K")
        XCTAssertEqual(HotkeyConflict.Shortcut.displayName(for: "space"), "Space")
        XCTAssertEqual(HotkeyConflict.Shortcut.displayName(for: "return"), "Return")
    }

    func testEncodedShortcutRejectsUnknownModifier() {
        XCTAssertNil(HotkeyConflict.Shortcut(encoded: "hyper+k"))
        XCTAssertNotNil(HotkeyConflict.Shortcut(encoded: "command+k"))
        XCTAssertNotNil(HotkeyConflict.Shortcut(encoded: "option+shift+space"))
    }

    // One-click alternatives for a shortcut another app
    // owns — same key, one more modifier, never reserved, never
    // colliding with an existing shortcut, never the original.
    func testSuggestedAlternatives() {
        let existing: [String: HotkeyConflict.Shortcut] = [
            "Quick search": .init(option: true, key: "s"),
            "the Programming workspace": .init(option: true, shift: true, key: "1"),
        ]
        let alternatives = HotkeyConflict.suggestedAlternatives(
            for: HotkeyConflict.defaultNotchShortcut, existing: existing)
        XCTAssertFalse(alternatives.isEmpty, "a failed ⌥Space must offer a one-click fix")
        XCTAssertEqual(alternatives.first, .init(option: true, shift: true, key: "space"),
                       "first alternative adds Shift (⌥⇧Space)")
        for alternative in alternatives {
            XCTAssertNotEqual(alternative, HotkeyConflict.defaultNotchShortcut)
            XCTAssertEqual(HotkeyConflict.check(alternative, existing: existing), .ok,
                           "\(alternative) must pass the conflict check")
        }
        // ⌘⌥Space is reserved (Finder search window) — it must
        // never be suggested, even though adding Command is one
        // of the variant rules.
        XCTAssertFalse(alternatives.contains(.init(command: true, option: true, key: "space")))
        // A shortcut already using every modifier has no
        // same-key alternative — empty, never a wrong suggestion.
        let maxed = HotkeyConflict.Shortcut(command: true, option: true,
                                            control: true, shift: true, key: "k")
        XCTAssertTrue(HotkeyConflict.suggestedAlternatives(for: maxed, existing: [:]).isEmpty)
    }
}

final class NoteParsingTests: XCTestCase {
    func testTitleStripsHeading() {
        XCTAssertEqual(NoteParsing.title(of: "# Shopping\n- milk"), "Shopping")
    }
    func testTagsExtracted() {
        XCTAssertEqual(NoteParsing.tags(of: "Buy milk #groceries and #work stuff #groceries"), ["groceries", "work"])
    }
    func testTaskTitleFromCheckbox() {
        XCTAssertEqual(NoteParsing.taskTitle(from: "- [ ] Call the bank", selectedLine: "- [ ] Call the bank"), "Call the bank")
    }
    func testDueDateTomorrow() {
        let now = Date()
        let due = NoteParsing.parseDueDate("remind me tomorrow", from: now)
        XCTAssertNotNil(due)
        XCTAssertEqual(Calendar.current.component(.hour, from: due!), 9)
    }
    // Two weekday names in one note must resolve the same way
    // every time (fixed Sunday-first order, not dictionary iteration).
    func testWeekdayOrderDeterministic() {
        let now = Date()
        var results = Set<TimeInterval>()
        for _ in 0..<100 {
            if let due = NoteParsing.parseDueDate("see you monday or friday", from: now) {
                results.insert(due.timeIntervalSince1970)
            }
        }
        XCTAssertEqual(results.count, 1)
        // Monday comes before Friday in the fixed order, so Monday wins.
        let due = NoteParsing.parseDueDate("see you monday or friday", from: now)!
        XCTAssertEqual(Calendar.current.component(.weekday, from: due), 2)
    }
    // "Make task" uses the cursor's line, not always line
    // one. Offsets clamp; a blank line yields nil (title fallback).
    func testLineAtCharacterOffset() {
        let body = "First line\n- [ ] Call the bank\nThird"
        XCTAssertEqual(NoteParsing.line(in: body, atCharacterOffset: 0), "First line")
        XCTAssertEqual(NoteParsing.line(in: body, atCharacterOffset: 15), "- [ ] Call the bank")
        XCTAssertEqual(NoteParsing.line(in: body, atCharacterOffset: body.count), "Third")
        XCTAssertEqual(NoteParsing.line(in: body, atCharacterOffset: 10_000), "Third",
                       "an out-of-range offset clamps to the last line, never crashes")
        XCTAssertEqual(NoteParsing.line(in: body, atCharacterOffset: -5), "First line")
        XCTAssertNil(NoteParsing.line(in: "", atCharacterOffset: 0))
        XCTAssertNil(NoteParsing.line(in: "Title\n\nBody", atCharacterOffset: 6),
                     "a blank line yields nil so the task falls back to the title")
        // The checkbox unwrap still applies to the cursor line.
        XCTAssertEqual(NoteParsing.taskTitle(from: body,
                                             selectedLine: NoteParsing.line(in: body, atCharacterOffset: 15)),
                       "Call the bank")
    }
}

final class DevToolsTests: XCTestCase {
    func testPrettyJSON() {
        let result = DevTools.prettyJSON("{\"b\":1,\"a\":2}")
        if case .success(let pretty) = result {
            XCTAssertTrue(pretty.contains("\"a\""))
            XCTAssertTrue(pretty.contains("\n"))
        } else { XCTFail("expected success") }
    }
    func testInvalidJSONFails() {
        if case .success = DevTools.prettyJSON("{not json") { XCTFail("expected failure") }
    }
    func testBase64RoundTrip() {
        XCTAssertEqual(DevTools.base64Decode(DevTools.base64Encode("hello notch")), "hello notch")
    }
    /// Regression: line-wrapped Base64 (PEM-style, CRLF,
    /// spaces/tabs from a paste) must decode; only whitespace is
    /// forgiven, other invalid characters still fail.
    func testBase64DecodeAcceptsLineWrappedInput() {
        // "hello world" wrapped mid-blob, as a terminal paste arrives.
        XCTAssertEqual(DevTools.base64Decode("aGVsbG8g\nd29ybGQ="), "hello world")
        XCTAssertEqual(DevTools.base64Decode("aGVsbG8g\r\nd29ybGQ="), "hello world")
        XCTAssertEqual(DevTools.base64Decode("  aGVs bG8g\td29y bGQ=  \n"), "hello world")
        let original = "The quick brown fox jumps over the lazy dog"
        let encoded = DevTools.base64Encode(original)
        let wrapped = stride(from: 0, to: encoded.count, by: 16)
            .map { start -> String in
                let lo = encoded.index(encoded.startIndex, offsetBy: start)
                let hi = encoded.index(lo, offsetBy: min(16, encoded.count - start))
                return String(encoded[lo..<hi])
            }
            .joined(separator: "\n")
        XCTAssertEqual(DevTools.base64Decode(wrapped), original)
        XCTAssertNil(DevTools.base64Decode("aGVsbG8g\nd29ybGQ=!"))
    }
    func testURLRoundTrip() {
        XCTAssertEqual(DevTools.urlDecode(DevTools.urlEncode("a b&c=d")), "a b&c=d")
    }
    /// Regression: encoding a single value must encode the
    /// query delimiters `&`, `=`, `+`, `?` (the old.urlQueryAllowed
    /// set left all four untouched). Unreserved characters pass
    /// through; spaces and `%` itself are encoded, never left to be
    /// misread on decode.
    func testURLEncodeEncodesQueryDelimitersInAValue() {
        XCTAssertEqual(DevTools.urlEncode("name=John&age=30"),
                       "name%3DJohn%26age%3D30")
        XCTAssertEqual(DevTools.urlEncode("a+b?c"), "a%2Bb%3Fc")
        XCTAssertEqual(DevTools.urlEncode("a b%c"), "a%20b%25c")
        XCTAssertEqual(DevTools.urlEncode("abc-._~09"), "abc-._~09")
        XCTAssertEqual(DevTools.urlDecode(DevTools.urlEncode("x=1&y=2+3?z")),
                       "x=1&y=2+3?z")
    }
    func testJWTDecode() {
        // Header {"alg":"none"} payload {"sub":"123"} — signature segment is ignored.
        let token = "eyJhbGciOiJub25lIn0.eyJzdWIiOiIxMjMifQ.sig"
        let decoded = DevTools.decodeJWT(token)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.payload?["sub"] as? String, "123")
    }
}

// MARK: - DevToolsExtended
// A wrong hash implementation fails loudly. Run `swift test` in
// notchDeskCore on Linux/CI, and on the Mac.
final class DevToolsExtendedTests: XCTestCase {
    // MARK: Hashes — known-answer vectors
    func testSHA256KnownVectors() {
        XCTAssertEqual(DevToolsExtended.hash("", algorithm: .sha256),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(DevToolsExtended.hash("abc", algorithm: .sha256),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(DevToolsExtended.hash("hello", algorithm: .sha256),
                       "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
    }
    func testSHA1KnownVectors() {
        XCTAssertEqual(DevToolsExtended.hash("", algorithm: .sha1),
                       "da39a3ee5e6b4b0d3255bfef95601890afd80709")
        XCTAssertEqual(DevToolsExtended.hash("abc", algorithm: .sha1),
                       "a9993e364706816aba3e25717850c26c9cd0d89d")
    }
    func testMD5KnownVectors() {
        XCTAssertEqual(DevToolsExtended.hash("", algorithm: .md5),
                       "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertEqual(DevToolsExtended.hash("abc", algorithm: .md5),
                       "900150983cd24fb0d6963f7d28e17f72")
    }
    func testHashIsLowercaseHexOfRightLength() {
        XCTAssertEqual(DevToolsExtended.hash("The quick brown fox jumps over the lazy dog",
                                             algorithm: .sha256).count, 64)
        XCTAssertEqual(DevToolsExtended.hash("The quick brown fox jumps over the lazy dog",
                                             algorithm: .sha1).count, 40)
        XCTAssertEqual(DevToolsExtended.hash("The quick brown fox jumps over the lazy dog",
                                             algorithm: .md5).count, 32)
    }

    // MARK: Regex
    func testRegexFindsMatchesWithGroups() {
        let result = DevToolsExtended.testRegex(pattern: #"(\w+)@(\w+)\.(\w+)"#, in: "mail bob@example.com now")
        guard case .success(let outcome) = result else { return XCTFail("expected success") }
        XCTAssertEqual(outcome.matches.count, 1)
        XCTAssertEqual(outcome.matches[0].matchedText, "bob@example.com")
        XCTAssertEqual(outcome.matches[0].groups, ["bob", "example", "com"])
    }
    func testRegexInvalidPatternIsFailureNotCrash() {
        let result = DevToolsExtended.testRegex(pattern: "([", in: "text")
        guard case .failure(let error) = result else { return XCTFail("expected failure") }
        XCTAssertFalse(error.localizedDescription.isEmpty)
    }
    func testRegexEmptyPatternIsFailure() {
        XCTAssertThrowsError(try DevToolsExtended.testRegex(pattern: "  ", in: "x").get())
    }
    func testRegexNoMatchIsEmptySuccess() {
        guard case .success(let outcome) = DevToolsExtended.testRegex(pattern: "zzz", in: "abc") else {
            return XCTFail("expected success")
        }
        XCTAssertTrue(outcome.matches.isEmpty)
    }
    // An over-long text is refused before
    // matching — a catastrophic pattern on a huge text must
    // never hang the matcher.
    func testRegexTextTooLongIsFailure() {
        let long = String(repeating: "a", count: DevToolsExtended.maxRegexTextLength + 1)
        guard case .failure(let error) = DevToolsExtended.testRegex(pattern: "a", in: long) else {
            return XCTFail("expected failure for over-long text")
        }
        XCTAssertEqual(error, .textTooLong(long.count))
        XCTAssertFalse(error.localizedDescription.isEmpty)
    }

    // The cap is enforced while enumerating,
    // not after building every match — a pattern with far more
    // than 500 matches must still return exactly the first 500,
    // in order, and report truncation. (The old code built all
    // ~200k matches first; the observable result is the same,
    // but the enumeration must stop at the cap + 1.)
    func testRegexCapsMatchesWhileEnumerating() {
        let digits = String(repeating: "7", count: 2000)
        guard case .success(let outcome) = DevToolsExtended.testRegex(pattern: #"\d"#, in: digits) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(outcome.matches.count, DevToolsExtended.maxRegexMatches,
                       "more than 500 matches must be capped at 500")
        XCTAssertTrue(outcome.truncated, "the cap must be reported as truncation")
        XCTAssertEqual(outcome.matches.first?.matchedText, "7")
        XCTAssertEqual(outcome.matches.last?.matchedText, "7")
        // Exactly 500 matches must not report truncation.
        let exact = String(repeating: "7", count: DevToolsExtended.maxRegexMatches)
        guard case .success(let exactOutcome) = DevToolsExtended.testRegex(pattern: #"\d"#, in: exact) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(exactOutcome.matches.count, DevToolsExtended.maxRegexMatches)
        XCTAssertFalse(exactOutcome.truncated, "exactly 500 matches is not truncated")
    }

    // MARK: Diff
    func testDiffIdenticalIsAllUnchanged() {
        XCTAssertEqual(DevToolsExtended.diff(old: "a\nb", new: "a\nb"),
                       [.unchanged("a"), .unchanged("b")])
    }
    func testDiffAddedRemovedUnchanged() {
        XCTAssertEqual(DevToolsExtended.diff(old: "a\nb\nc", new: "a\nx\nc\nd"),
                       [.unchanged("a"), .removed("b"), .added("x"), .unchanged("c"), .added("d")])
    }
    func testDiffEmptySides() {
        XCTAssertEqual(DevToolsExtended.diff(old: "", new: "a"), [.added("a")])
        XCTAssertEqual(DevToolsExtended.diff(old: "a", new: ""), [.removed("a")])
        XCTAssertEqual(DevToolsExtended.diff(old: "", new: ""), [])
    }
    /// Regression: CRLF input must not produce phantom empty
    /// lines, a CRLF file must diff as identical to its LF twin, and
    /// lone-CR endings are line breaks too.
    func testDiffCRLFHasNoPhantomEmptyLines() {
        XCTAssertEqual(DevToolsExtended.diff(old: "a\r\nb\r\nc", new: "a\r\nb\r\nc"),
                       [.unchanged("a"), .unchanged("b"), .unchanged("c")])
        XCTAssertEqual(DevToolsExtended.diff(old: "a\r\nb", new: "a\nb"),
                       [.unchanged("a"), .unchanged("b")])
        XCTAssertEqual(DevToolsExtended.diff(old: "a\r\nb\r\nc", new: "a\r\nx\r\nc"),
                       [.unchanged("a"), .removed("b"), .added("x"), .unchanged("c")])
        XCTAssertEqual(DevToolsExtended.diff(old: "a\rb", new: "a\nb"),
                       [.unchanged("a"), .unchanged("b")])
        // A real blank line in a CRLF file is still a blank line.
        XCTAssertEqual(DevToolsExtended.diff(old: "a\r\n\r\nb", new: "a\r\nb"),
                       [.unchanged("a"), .removed(""), .unchanged("b")])
    }

    // MARK: API builder — validation only, never executes
    func testApiBuilderAcceptsValidHTTPS() {
        let result = DevToolsExtended.buildApiRequest(method: .post,
            urlString: "https://api.example.com/items",
            headers: [("Content-Type", "application/json")], body: "{}")
        guard case .success(let spec) = result else { return XCTFail("expected success") }
        XCTAssertEqual(spec.url.host, "api.example.com")
        XCTAssertEqual(spec.body, Data("{}".utf8))
        let request = spec.urlRequest()
        XCTAssertEqual(request.timeoutInterval, 30)
        XCTAssertEqual(request.httpMethod, "POST")
    }
    func testApiBuilderRejectsNonHTTPS() {
        guard case .failure(let error) = DevToolsExtended.buildApiRequest(
            method: .get, urlString: "ftp://example.com/x", headers: [], body: nil) else {
            return XCTFail("expected failure")
        }
        XCTAssertTrue(error.localizedDescription.contains("http"))
    }
    func testApiBuilderRejectsMissingHostAndEmptyURL() {
        XCTAssertThrowsError(try DevToolsExtended.buildApiRequest(
            method: .get, urlString: "https://", headers: [], body: nil).get())
        XCTAssertThrowsError(try DevToolsExtended.buildApiRequest(
            method: .get, urlString: "   ", headers: [], body: nil).get())
    }
    func testApiBuilderDropsGETBody() {
        guard case .success(let spec) = DevToolsExtended.buildApiRequest(
            method: .get, urlString: "https://example.com", headers: [], body: "secret") else {
            return XCTFail("expected success")
        }
        XCTAssertNil(spec.body)
    }
    // Header names are case-insensitive,
    // so a second "content-type" must be refused at
    // validation time — urlRequest setValue would silently
    // let it replace the first.
    func testApiBuilderRejectsDuplicateHeaderCaseInsensitively() {
        guard case .failure(let error) = DevToolsExtended.buildApiRequest(
            method: .get, urlString: "https://example.com",
            headers: [("Content-Type", "application/json"), ("content-type", "text/plain")],
            body: nil) else {
            return XCTFail("expected failure for duplicate header")
        }
        XCTAssertEqual(error, .duplicateHeader("content-type"))
        // Distinct headers still pass.
        guard case .success = DevToolsExtended.buildApiRequest(
            method: .get, urlString: "https://example.com",
            headers: [("Content-Type", "application/json"), ("Accept", "text/plain")],
            body: nil) else {
            return XCTFail("distinct headers must pass")
        }
        XCTAssertFalse(DevToolsExtended.HTTPMethod.get.isMutating)
        XCTAssertTrue(DevToolsExtended.HTTPMethod.delete.isMutating)
    }

    // MARK: JWT + Smart Detection
    // jwt.io example token: header {"alg":"HS256","typ":"JWT"},
    // payload {"sub":"1234567890","name":"John Doe","iat":1516239022}.
    let jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIiwiaWF0IjoxNTE2MjM5MDIyfQ.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"

    func testDecodeJWTValidToken() {
        guard let decoded = DevTools.decodeJWT(jwt) else { return XCTFail("expected decode") }
        XCTAssertEqual(decoded.header?["alg"] as? String, "HS256")
        XCTAssertEqual(decoded.payload?["name"] as? String, "John Doe")
    }
    func testDecodeJWTRejectsTwoParts() {
        XCTAssertNil(DevTools.decodeJWT("aaa.bbb"))
    }
    func testSmartDetectionSuggestsRightTool() {
        XCTAssertEqual(DevToolsExtended.suggestTool(for: jwt)?.kind, .jwt)
        XCTAssertEqual(DevToolsExtended.suggestTool(for: "{\"a\":1}")?.kind, .json)
        XCTAssertEqual(DevToolsExtended.suggestTool(for: "https://example.com/x")?.kind, .url)
        XCTAssertEqual(DevToolsExtended.suggestTool(for: "aGVsbG8gd29ybGQ=")?.kind, .base64)
        XCTAssertEqual(DevToolsExtended.suggestTool(
            for: "550E8400-E29B-41D4-A716-446655440000")?.kind, .uuid)
    }
    func testSmartDetectionNeverSuggestsForEmptyOrPlainText() {
        XCTAssertNil(DevToolsExtended.suggestTool(for: "   "))
        XCTAssertNil(DevToolsExtended.suggestTool(for: ""))
        XCTAssertNil(DevToolsExtended.suggestTool(for: "just some words"))
        // "testtest" is valid Base64 alphabet but decodes to non-UTF-8:
        // It must NOT be flagged as Base64.
        XCTAssertNil(DevToolsExtended.suggestTool(for: "testtest"))
    }
    func testBase64DecodeRejectsGarbage() {
        XCTAssertNil(DevTools.base64Decode("!!!not-base64!!!"))
    }
    /// Regression (detection half): a line-wrapped Base64
    /// blob must be recognised by isBase64 / Smart Detection, while
    /// wrapping must not weaken the strict round-trip check.
    func testSmartDetectionRecognisesLineWrappedBase64() {
        XCTAssertTrue(DevToolsExtended.isBase64("aGVsbG8g\nd29ybGQ="))
        XCTAssertTrue(DevToolsExtended.isBase64("aGVsbG8g\r\n d29ybGQ="))
        XCTAssertEqual(DevToolsExtended.suggestTool(for: "aGVsbG8g\nd29ybGQ=")?.kind, .base64)
        XCTAssertFalse(DevToolsExtended.isBase64("test\ntest"))
    }
}

// MARK: - Dev Mode dashboard
// Uses temp directories so it runs on Linux CI as well as on the Mac.
final class DevModeTests: XCTestCase {
    private var tmp: URL!

    override func setUp() {
        super.setUp()
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tmp)
        super.tearDown()
    }

    private func makeRepo(at relative: String, gitIsFile: Bool = false) {
        let dir = tmp.appendingPathComponent(relative)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let git = dir.appendingPathComponent(".git")
        if gitIsFile {
            try! "gitdir: elsewhere".write(to: git, atomically: true, encoding: .utf8)
        } else {
            try! FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        }
    }

    func testScannerFindsReposAtMultipleDepths() {
        makeRepo(at: "alpha")
        makeRepo(at: "group/beta")
        makeRepo(at: "group/team/gamma")
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp]).map(\.name), ["alpha", "beta", "gamma"])
    }

    func testScannerSkipsHiddenDirectories() {
        makeRepo(at: ".config/hidden-repo")
        makeRepo(at: "visible")
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp]).map(\.name), ["visible"])
    }

    func testScannerDoesNotDescendIntoRepo() {
        makeRepo(at: "outer")
        makeRepo(at: "outer/nested") // A submodule, not a second project
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp]).map(\.name), ["outer"])
    }

    func testScannerRespectsMaxDepth() {
        makeRepo(at: "a/b/c/deep") // Depth 4: too deep at maxDepth 3
        makeRepo(at: "a/b/shallow") // Depth 3: found
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp], maxDepth: 3).map(\.name), ["shallow"])
    }

    func testScannerTreatsGitFileAsRepo() {
        makeRepo(at: "worktree", gitIsFile: true)
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp]).map(\.name), ["worktree"])
    }

    func testScannerSortsByNameCaseInsensitively() {
        makeRepo(at: "zebra")
        makeRepo(at: "Apple")
        makeRepo(at: "mango")
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp]).map(\.name), ["Apple", "mango", "zebra"])
    }

    func testScannerRespectsMaxRepos() {
        for name in ["one", "two", "three"] { makeRepo(at: name) }
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp], maxRepos: 2).count, 2)
    }

    // The sort must be a strict weak ordering — two repos
    // with the same name in different parents must come back in
    // A deterministic order (the path tie-break), not in whatever
    // order the filesystem listed them. Without the tie-break the
    // sort is unstable across runs for equal names.
    func testScannerSortsSameNameReposByPath() {
        makeRepo(at: "group-b/app")
        makeRepo(at: "group-a/app")
        let first = GitRepoScanner.scan(roots: [tmp])
        XCTAssertEqual(first.map(\.name), ["app", "app"])
        XCTAssertEqual(first.map(\.path),
                       [tmp.appendingPathComponent("group-a/app").path,
                        tmp.appendingPathComponent("group-b/app").path])
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp]).map(\.path), first.map(\.path),
                       "the order must be stable across scans")
    }

    // A symlinked directory is never followed — a symlinked
    // project is reached through its real path, and following the
    // link could cycle.
    func testScannerDoesNotFollowSymlinkedDirectories() throws {
        makeRepo(at: "real")
        try FileManager.default.createSymbolicLink(
            at: tmp.appendingPathComponent("linked"),
            withDestinationURL: tmp.appendingPathComponent("real"))
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp]).map(\.name), ["real"])
    }

    // The visited-directories budget stops the walk. With
    // A budget of 2 the root (1) plus one child (2) are visited
    // and the walk stops, so exactly one of the three repos is
    // found — whichever child the stack pops first, the count is
    // deterministic even though the child order is not.
    func testScannerRespectsVisitedDirectoryCap() {
        for name in ["one", "two", "three"] { makeRepo(at: name) }
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp], maxVisitedDirectories: 2).count, 1)
    }

    // (b): scanWithResult reports partial=true when the
    // walk stopped on a budget (visited cap) with directories
    // still unvisited, and partial=false when the walk ran to
    // completion — the panel shows "results may be incomplete"
    // Only when partial is true.
    func testScanWithResultReportsPartialWhenBudgetExhausted() {
        for name in ["one", "two", "three"] { makeRepo(at: name) }
        let partial = GitRepoScanner.scanWithResult(roots: [tmp], maxVisitedDirectories: 2)
        XCTAssertTrue(partial.partial, "the walk stopped with unvisited directories left")
        XCTAssertEqual(partial.repos.count, 1)
        let complete = GitRepoScanner.scanWithResult(roots: [tmp])
        XCTAssertFalse(complete.partial, "an unconstrained walk visits everything")
        XCTAssertEqual(complete.repos.count, 3)
        // Scan still delegates: same repos, no partial flag.
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp]).map(\.name), ["one", "three", "two"])
    }

    // The root itself can be a repo — it is tested for
    // `.git` like any other visited directory.
    func testScannerFindsRepoAtRoot() {
        try! FileManager.default.createDirectory(
            at: tmp.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let found = GitRepoScanner.scan(roots: [tmp])
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.path, tmp.path)
    }

    // MARK: - GitStatusReader

    /// A repo dir with the given HEAD content (a real `.git`
    /// Directory, not a real repo — HEAD parsing never runs git).
    private func writeHEAD(_ content: String, at relative: String = "") {
        let dir = relative.isEmpty ? tmp : tmp.appendingPathComponent(relative)
        try! FileManager.default.createDirectory(at: dir.appendingPathComponent(".git"),
                                                 withIntermediateDirectories: true)
        try! content.write(to: dir.appendingPathComponent(".git/HEAD"),
                           atomically: true, encoding: .utf8)
    }

    func testReadHEADParsesBranchRef() {
        writeHEAD("ref: refs/heads/main\n")
        let head = GitStatusReader.readHEAD(at: tmp)
        XCTAssertEqual(head?.branch, "main")
        XCTAssertEqual(head?.detached, false)
    }

    func testReadHEADDetachedSHA() {
        writeHEAD("0123456789abcdef0123456789abcdef01234567\n")
        let head = GitStatusReader.readHEAD(at: tmp)
        XCTAssertNil(head?.branch)
        XCTAssertEqual(head?.detached, true)
    }

    func testReadHEADNonBranchRefIsNotABranch() {
        writeHEAD("ref: refs/tags/v1.0\n")
        let head = GitStatusReader.readHEAD(at: tmp)
        XCTAssertNil(head?.branch)
        XCTAssertEqual(head?.detached, false)
        // A tag HEAD carries the tag name — the summary
        // must be able to say "On tag v1.0" instead of going blank.
        XCTAssertEqual(head?.tag, "v1.0")
    }

    func testReadHEADMissingOrGarbageIsNil() {
        XCTAssertNil(GitStatusReader.readHEAD(at: tmp), "no .git at all")
        writeHEAD("this is not a HEAD file\n")
        XCTAssertNil(GitStatusReader.readHEAD(at: tmp), "garbage is not a branch and not a SHA")
        writeHEAD("\n")
        XCTAssertNil(GitStatusReader.readHEAD(at: tmp), "an empty HEAD is not a branch")
    }

    func testResolveGitDirHandlesWorktreeFile() {
        // Absolute gitdir.
        let target = tmp.appendingPathComponent("real/.git")
        try! FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let wt = tmp.appendingPathComponent("wt")
        try! FileManager.default.createDirectory(at: wt, withIntermediateDirectories: true)
        try! "gitdir: \(target.path)\n".write(to: wt.appendingPathComponent(".git"),
                                              atomically: true, encoding: .utf8)
        XCTAssertEqual(GitStatusReader.resolveGitDir(at: wt)?.path, target.path)
        // Relative gitdir, resolved against the repo path.
        try! "gitdir: ../real/.git\n".write(to: wt.appendingPathComponent(".git"),
                                            atomically: true, encoding: .utf8)
        XCTAssertEqual(GitStatusReader.resolveGitDir(at: wt)?.path, target.path)
    }

    func testResolveGitDirRejectsGarbageFile() {
        let wt = tmp.appendingPathComponent("wt")
        try! FileManager.default.createDirectory(at: wt, withIntermediateDirectories: true)
        try! "not a gitdir line\n".write(to: wt.appendingPathComponent(".git"),
                                         atomically: true, encoding: .utf8)
        XCTAssertNil(GitStatusReader.resolveGitDir(at: wt))
        try! "gitdir: \n".write(to: wt.appendingPathComponent(".git"),
                                atomically: true, encoding: .utf8)
        XCTAssertNil(GitStatusReader.resolveGitDir(at: wt), "an empty gitdir target is not a directory")
    }

    func testGitStatusSummaryStrings() {
        XCTAssertEqual(GitStatus(branch: "main", statusKnown: true).summary, "On main · Clean")
        XCTAssertEqual(GitStatus(branch: "feature/x", modifiedCount: 2, untrackedCount: 1).summary,
                       "On feature/x · 2 modified, 1 untracked")
        XCTAssertEqual(GitStatus(branch: "main", untrackedCount: 3).summary,
                       "On main · 3 untracked")
        // Never "Clean" when the status was not actually read.
        XCTAssertEqual(GitStatus(branch: "main", statusKnown: false).summary,
                       "On main · status unknown")
        XCTAssertFalse(GitStatus(branch: "main", statusKnown: false).isClean)
        XCTAssertEqual(GitStatus(isDetached: true, statusKnown: true).summary,
                       "Detached HEAD · Clean")
        XCTAssertEqual(GitStatus(statusKnown: false).summary, "status unknown")
    }

    func testReadReturnsUnknownStatusWhenGitCannotRun() {
        writeHEAD("ref: refs/heads/main\n")
        // A git binary that does not exist: the branch still reads
        // from HEAD, but the status is unknown — never clean.
        let status = GitStatusReader.read(
            at: tmp, gitExecutable: URL(fileURLWithPath: "/nonexistent/git"))
        XCTAssertEqual(status?.branch, "main")
        XCTAssertEqual(status?.statusKnown, false)
        XCTAssertEqual(status?.isClean, false)
    }

    func testReadReturnsNilForNonRepo() {
        XCTAssertNil(GitStatusReader.read(at: tmp), "no .git/HEAD, no status")
    }

    func testScannerSkipsSkippedDirectoryNames() {
        makeRepo(at: "node_modules/some-pkg")
        makeRepo(at: "real")
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp]).map(\.name), ["real"])
    }

    /// Regression: a project literally named Library /
    /// node_modules / DerivedData must be FOUND (the.git test runs
    /// before the name skip), at the top level and nested — while a
    /// non-repo folder with one of those names is still never
    /// descended into (testScannerSkipsSkippedDirectoryNames above).
    func testScannerFindsReposNamedLikeSkippedDirectories() {
        makeRepo(at: "Library")
        makeRepo(at: "node_modules")
        makeRepo(at: "group/DerivedData")
        makeRepo(at: "real")
        XCTAssertEqual(GitRepoScanner.scan(roots: [tmp]).map(\.name),
                       ["DerivedData", "Library", "node_modules", "real"])
    }

    /// , root case: an explicitly handed-in root is walked
    /// whatever it is called, so repos inside a root named Library
    /// are found even though a nested Library is not descended into.
    func testScannerWalksRootNamedLikeSkippedDirectory() {
        makeRepo(at: "Library/inner")
        let root = tmp.appendingPathComponent("Library")
        XCTAssertEqual(GitRepoScanner.scan(roots: [root]).map(\.name), ["inner"])
    }

    func testScannerIgnoresMissingRoot() {
        makeRepo(at: "real")
        let missing = tmp.appendingPathComponent("does-not-exist")
        XCTAssertEqual(GitRepoScanner.scan(roots: [missing, tmp]).map(\.name), ["real"])
    }

    /// Regression: roots must be visited in listed (priority)
    /// Order. The old stack seeding popped the LAST root first, so a
    /// big low-priority root could exhaust the shared visited budget
    /// before the first root (~/Developer in the app) was ever seen.
    /// Budget of 3 visits: first root + its repo + second root. If
    /// the second root went first, its ten subdirectories would eat
    /// the whole budget and "alpha" would never be found.
    func testScannerVisitsRootsInListedOrderBeforeBudgetRunsOut() {
        makeRepo(at: "first/alpha")
        for i in 0..<10 {
            try! FileManager.default.createDirectory(
                at: tmp.appendingPathComponent("second/d\(i)"),
                withIntermediateDirectories: true)
        }
        let found = GitRepoScanner.scan(
            roots: [tmp.appendingPathComponent("first"),
                    tmp.appendingPathComponent("second")],
            maxVisitedDirectories: 3)
        XCTAssertEqual(found.map(\.name), ["alpha"])
    }

}

// MARK: - Snippet expansion
final class SnippetExpansionTests: XCTestCase {
    func testValidTriggers() {
        XCTAssertTrue(SnippetExpansion.isValidTrigger(";sig"))
        XCTAssertTrue(SnippetExpansion.isValidTrigger("  ;sig  ")) // trimmed
        XCTAssertTrue(SnippetExpansion.isValidTrigger("//todo"))
        XCTAssertTrue(SnippetExpansion.isValidTrigger(String(repeating: "a", count: 32)))
    }

    func testInvalidTriggers() {
        XCTAssertFalse(SnippetExpansion.isValidTrigger("s")) // Too short
        XCTAssertFalse(SnippetExpansion.isValidTrigger("has space"))
        XCTAssertFalse(SnippetExpansion.isValidTrigger("has\ttab"))
        XCTAssertFalse(SnippetExpansion.isValidTrigger(""))
        XCTAssertFalse(SnippetExpansion.isValidTrigger("   "))
        XCTAssertFalse(SnippetExpansion.isValidTrigger(String(repeating: "a", count: 33)))
    }

    func testNormaliseTrimsAndLowercases() {
        XCTAssertEqual(SnippetExpansion.normaliseTrigger("  ;SIG "), ";sig")
    }

    func testMatchFindsTriggerAtEnd() {
        XCTAssertEqual(SnippetExpansion.match(typedText: ";sig", triggers: [";sig"]), ";sig")
        XCTAssertEqual(SnippetExpansion.match(typedText: "Thanks ;sig", triggers: [";sig"]), ";sig")
        // Case-insensitive match, stored trigger returned as stored.
        XCTAssertEqual(SnippetExpansion.match(typedText: "thanks ;SIG", triggers: [";sig"]), ";sig")
    }

    func testMatchRequiresWordBoundaryBeforeTrigger() {
        // `email;sig` must not expand `;sig`: the character before the
        // trigger is a letter, not whitespace or start-of-text.
        XCTAssertNil(SnippetExpansion.match(typedText: "email;sig", triggers: [";sig"]))
        XCTAssertNil(SnippetExpansion.match(typedText: "x;sig", triggers: [";sig"]))
    }

    func testMatchLongestTriggerWins() {
        XCTAssertEqual(SnippetExpansion.match(typedText: ";sig2", triggers: [";sig", ";sig2"]), ";sig2")
        XCTAssertEqual(SnippetExpansion.match(typedText: ";sig", triggers: [";sig", ";sig2"]), ";sig")
    }

    func testMatchReturnsNilWhenNothingMatches() {
        XCTAssertNil(SnippetExpansion.match(typedText: "hello world", triggers: [";sig"]))
        XCTAssertNil(SnippetExpansion.match(typedText: "", triggers: [";sig"]))
        XCTAssertNil(SnippetExpansion.match(typedText: ";sig", triggers: []))
        // The trigger must end where typing stopped.
        XCTAssertNil(SnippetExpansion.match(typedText: ";sig and more", triggers: [";sig"]))
    }

    // Trailing whitespace must not defeat the match —
    // the user may have typed a space after the trigger.
    func testMatchTrimsTrailingWhitespace() {
        XCTAssertEqual(SnippetExpansion.match(typedText: ";sig ", triggers: [";sig"]), ";sig")
        XCTAssertEqual(SnippetExpansion.match(typedText: "Thanks ;sig\n", triggers: [";sig"]), ";sig")
    }

    // The boundary must be computed with limitedBy, not
    // A trapping offsetBy — lowercasing can change the count
    // (Turkish İ → i̇ is two scalars), so a trigger at the end
    // of a multi-byte string must match, never trap. İ is a
    // letter for the boundary check: "İ;sig" does not expand
    // (same as "email;sig"), while "İ;sig" does.
    func testMatchWithMultiByteLowercasing() {
        XCTAssertEqual(SnippetExpansion.match(typedText: "İ ;sig", triggers: [";sig"]), ";sig")
        XCTAssertNil(SnippetExpansion.match(typedText: "İ;sig", triggers: [";sig"]))
    }
}

// MARK: - Automation rules
final class AutomationRulesTests: XCTestCase {
    /// 2026-01-05 is a Monday (weekday 2 in Calendar's 1=Sun…7=Sat).
    private func date(day: Int = 5, hour: Int, minute: Int, second: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = DateComponents(year: 2026, month: 1, day: day,
                                        hour: hour, minute: minute, second: second)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        return calendar.date(from: components)!
    }

    // MARK: Trigger matching

    func testManualTriggerNeverMatchesAnyEvent() {
        for event in [AutomationRules.Event.focusStarted, .focusEnded,
                      .workspaceSwitched(workspaceID: UUID()),
                      .appLaunched(bundleID: "com.apple.TextEdit"),
                      .clipboardCopied(text: "hello")] {
            XCTAssertFalse(AutomationRules.matches(.manual, event: event),
                           "manual must only run when the user presses Run")
        }
    }

    func testFocusTriggersMatchOnlyTheirOwnEvent() {
        XCTAssertTrue(AutomationRules.matches(.focusStarted, event: .focusStarted))
        XCTAssertFalse(AutomationRules.matches(.focusStarted, event: .focusEnded))
        XCTAssertTrue(AutomationRules.matches(.focusEnded, event: .focusEnded))
        XCTAssertFalse(AutomationRules.matches(.focusEnded, event: .focusStarted))
    }

    func testWorkspaceTriggerMatchesAnyOrSpecificWorkspace() {
        let id = UUID()
        XCTAssertTrue(AutomationRules.matches(.workspaceSwitched(workspaceID: nil),
                                             event: .workspaceSwitched(workspaceID: id)))
        XCTAssertTrue(AutomationRules.matches(.workspaceSwitched(workspaceID: id),
                                             event: .workspaceSwitched(workspaceID: id)))
        XCTAssertFalse(AutomationRules.matches(.workspaceSwitched(workspaceID: id),
                                              event: .workspaceSwitched(workspaceID: UUID())))
        XCTAssertFalse(AutomationRules.matches(.workspaceSwitched(workspaceID: id),
                                              event: .focusStarted))
    }

    func testAppLaunchMatchesExactBundleIDOnly() {
        XCTAssertTrue(AutomationRules.matches(.appLaunched(bundleID: "com.apple.TextEdit"),
                                             event: .appLaunched(bundleID: "com.apple.TextEdit")))
        XCTAssertFalse(AutomationRules.matches(.appLaunched(bundleID: "com.apple.TextEdit"),
                                              event: .appLaunched(bundleID: "com.apple.Safari")))
        // A bundle-ID prefix is not a match: "com.apple.Text" must not
        // fire for TextEdit.
        XCTAssertFalse(AutomationRules.matches(.appLaunched(bundleID: "com.apple.Text"),
                                              event: .appLaunched(bundleID: "com.apple.TextEdit")))
    }

    func testClipboardContainsIsCaseInsensitiveSubstring() {
        XCTAssertTrue(AutomationRules.matches(.clipboardContains(text: "todo"),
                                             event: .clipboardCopied(text: "My TODO list")))
        XCTAssertTrue(AutomationRules.matches(.clipboardContains(text: "TODO"),
                                             event: .clipboardCopied(text: "my todo list")))
        XCTAssertFalse(AutomationRules.matches(.clipboardContains(text: "meeting"),
                                              event: .clipboardCopied(text: "my todo list")))
    }

    func testClipboardContainsEmptyNeedleNeverMatches() {
        // An empty needle would otherwise match every copy (every
        // string contains "") and fire the recipe on every clipboard
        // change — validation rejects it, and matching refuses it too.
        XCTAssertFalse(AutomationRules.matches(.clipboardContains(text: ""),
                                              event: .clipboardCopied(text: "anything")))
        XCTAssertFalse(AutomationRules.matches(.clipboardContains(text: "   "),
                                              event: .clipboardCopied(text: "anything")))
    }

    // MARK: Time triggers (the hour-boundary regression is pinned here)

    func testTimeTriggerMatchesAtAndInsideGraceWindow() {
        let trigger = AutomationRules.Trigger.timeOfDay(hour: 9, minute: 0, weekdays: nil)
        XCTAssertTrue(AutomationRules.matchesTime(trigger, at: date(hour: 9, minute: 0)))
        XCTAssertTrue(AutomationRules.matchesTime(trigger, at: date(hour: 9, minute: 4, second: 59)))
        XCTAssertFalse(AutomationRules.matchesTime(trigger, at: date(hour: 9, minute: 5, second: 1)))
        XCTAssertFalse(AutomationRules.matchesTime(trigger, at: date(hour: 8, minute: 59)))
    }

    func testTimeTriggerGraceCrossesTheHourBoundary() {
        // Regression: comparing minutes
        // only made a 09:59 trigger polled at 10:01 never fire.
        let trigger = AutomationRules.Trigger.timeOfDay(hour: 9, minute: 59, weekdays: nil)
        XCTAssertTrue(AutomationRules.matchesTime(trigger, at: date(hour: 10, minute: 1)))
        XCTAssertTrue(AutomationRules.matchesTime(trigger, at: date(hour: 10, minute: 3, second: 59)))
        XCTAssertFalse(AutomationRules.matchesTime(trigger, at: date(hour: 10, minute: 4, second: 1)))
    }

    func testTimeTriggerRespectsWeekdays() {
        let trigger = AutomationRules.Trigger.timeOfDay(hour: 9, minute: 0, weekdays: [2]) // Monday
        XCTAssertTrue(AutomationRules.matchesTime(trigger, at: date(day: 5, hour: 9, minute: 0)))
        XCTAssertFalse(AutomationRules.matchesTime(trigger, at: date(day: 6, hour: 9, minute: 0))) // Tuesday
        // An empty weekdays list means every day, same as nil.
        let everyDay = AutomationRules.Trigger.timeOfDay(hour: 9, minute: 0, weekdays: [])
        XCTAssertTrue(AutomationRules.matchesTime(everyDay, at: date(day: 6, hour: 9, minute: 0)))
    }

    func testMatchesTimeIgnoresNonTimeTriggers() {
        XCTAssertFalse(AutomationRules.matchesTime(.manual, at: date(hour: 9, minute: 0)))
        XCTAssertFalse(AutomationRules.matchesTime(.focusStarted, at: date(hour: 9, minute: 0)))
    }

    // MARK: Destructive flags

    func testOnlyClearAndQuitAreDestructive() {
        XCTAssertTrue(AutomationRules.Action.clearClipboard.isDestructive)
        XCTAssertTrue(AutomationRules.Action.quitApp(bundleID: "com.apple.TextEdit").isDestructive)
        for action in [AutomationRules.Action.startFocus, .createNote(text: "x"),
                       .createTask(title: "x"), .openApp(bundleID: "com.apple.TextEdit"),
                       .pauseClipboard, .resumeClipboard, .notify(title: "t", body: ""),
                       .openWorkspace(workspaceID: UUID())] {
            XCTAssertFalse(action.isDestructive, "\(action) must not need confirmation")
        }
    }

    // MARK: Monthly cap



    // MARK: Validation

    func testValidateRejectsEmptyNameNoTriggersNoActions() {
        XCTAssertNotNil(AutomationRules.validate(name: "", triggers: [.manual], actions: [.startFocus]))
        XCTAssertNotNil(AutomationRules.validate(name: "   ", triggers: [.manual], actions: [.startFocus]))
        XCTAssertNotNil(AutomationRules.validate(name: "OK", triggers: [], actions: [.startFocus]))
        XCTAssertNotNil(AutomationRules.validate(name: "OK", triggers: [.manual], actions: []))
        XCTAssertNil(AutomationRules.validate(name: "OK", triggers: [.manual], actions: [.startFocus]))
    }

    // Every recipe template must save as-is — a template
    // that fails validation is a broken first run. Ids are
    // unique (the editor keys on them) and names are unique (the
    // Menu lists them by name).
    func testAllRecipeTemplatesAreValid() {
        XCTAssertFalse(AutomationRules.templates.isEmpty, "the recipe library must not be empty")
        let ids = AutomationRules.templates.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "template ids must be unique")
        let names = AutomationRules.templates.map(\.name)
        XCTAssertEqual(Set(names).count, names.count, "template names must be unique")
        for template in AutomationRules.templates {
            XCTAssertNil(AutomationRules.validate(name: template.name, triggers: template.triggers,
                                                 actions: template.actions),
                         "template '\(template.name)' must pass validation as-is")
            XCTAssertFalse(template.description.isEmpty)
        }
    }

    func testValidateRejectsBadTriggerAndActionValues() {
        XCTAssertNotNil(AutomationRules.validate(name: "OK", triggers: [.timeOfDay(hour: 24, minute: 0, weekdays: nil)], actions: [.startFocus]))
        XCTAssertNotNil(AutomationRules.validate(name: "OK", triggers: [.timeOfDay(hour: 9, minute: 60, weekdays: nil)], actions: [.startFocus]))
        XCTAssertNotNil(AutomationRules.validate(name: "OK", triggers: [.timeOfDay(hour: 9, minute: 0, weekdays: [8])], actions: [.startFocus]))
        XCTAssertNotNil(AutomationRules.validate(name: "OK", triggers: [.clipboardContains(text: "")], actions: [.startFocus]))
        XCTAssertNotNil(AutomationRules.validate(name: "OK", triggers: [.appLaunched(bundleID: "  ")], actions: [.startFocus]))
        XCTAssertNotNil(AutomationRules.validate(name: "OK", triggers: [.manual], actions: [.createNote(text: "  ")]))
        XCTAssertNotNil(AutomationRules.validate(name: "OK", triggers: [.manual], actions: [.createTask(title: "")]))
        XCTAssertNotNil(AutomationRules.validate(name: "OK", triggers: [.manual], actions: [.notify(title: "", body: "")]))
        XCTAssertNil(AutomationRules.validate(name: "OK", triggers: [.timeOfDay(hour: 23, minute: 59, weekdays: [1, 7])], actions: [.notify(title: "Hi", body: "")]))
    }

    // MARK: Codable

    func testTriggerCodableRoundTrip() throws {
        let triggers: [AutomationRules.Trigger] = [
            .manual, .timeOfDay(hour: 9, minute: 30, weekdays: [2, 3]), .focusStarted, .focusEnded,
            .workspaceSwitched(workspaceID: UUID()), .workspaceSwitched(workspaceID: nil),
            .appLaunched(bundleID: "com.apple.TextEdit"), .clipboardContains(text: "todo"),
        ]
        for trigger in triggers {
            let data = try JSONEncoder().encode(trigger)
            let decoded = try JSONDecoder().decode(AutomationRules.Trigger.self, from: data)
            XCTAssertEqual(decoded, trigger, "\(trigger) must survive a round-trip")
        }
    }

    func testActionCodableRoundTrip() throws {
        let id = UUID()
        let actions: [AutomationRules.Action] = [
            .openWorkspace(workspaceID: id), .startFocus, .createNote(text: "n"), .createTask(title: "t"),
            .openApp(bundleID: "com.apple.TextEdit"), .pauseClipboard, .resumeClipboard,
            .notify(title: "t", body: "b"), .clearClipboard, .quitApp(bundleID: "com.apple.TextEdit"),
        ]
        for action in actions {
            let data = try JSONEncoder().encode(action)
            let decoded = try JSONDecoder().decode(AutomationRules.Action.self, from: data)
            XCTAssertEqual(decoded, action, "\(action) must survive a round-trip")
        }
    }

    func testUnknownKindFailsDecodingInsteadOfBecomingAnotherTrigger() {
        // A recipe row from a future version must not silently become
        // A different trigger — the service drops it as corrupt.
        let triggerJSON = #"{"kind":"teleport","hour":9}"#.data(using: .utf8)!
        XCTAssertThrowsError(try JSONDecoder().decode(AutomationRules.Trigger.self, from: triggerJSON))
        let actionJSON = #"{"kind":"explode","bundleID":"x"}"#.data(using: .utf8)!
        XCTAssertThrowsError(try JSONDecoder().decode(AutomationRules.Action.self, from: actionJSON))
    }

    func testWeekdayName() {
        XCTAssertEqual(AutomationRules.weekdayName(1), "Sunday")
        XCTAssertEqual(AutomationRules.weekdayName(2), "Monday")
        XCTAssertEqual(AutomationRules.weekdayName(7), "Saturday")
        // The old test expected "" here, but the
        // implementation deliberately returns the number — an out-of-
        // range weekday is invalid data (validate rejects it), and
        // "" would render as " at 09:00" with no day at all, while
        // "0 at 09:00" at least shows something is wrong. The
        // behaviour is the code's, so the test now pins the code.
        XCTAssertEqual(AutomationRules.weekdayName(0), "0")
        XCTAssertEqual(AutomationRules.weekdayName(8), "8")
        // These names are pinned to en_US_POSIX, not the
        // device locale — run the suite under a non-English
        // locale (e.g. LANG=tr_TR) and this test must still pass.
        // A locale-dependent implementation would return e.g.
        // "Pazar" for 1 under tr_TR.
    }

    // Trigger matching trims — a saved trigger with a
    // stray space must still fire, and a whitespace-only
    // Clipboard needle must never match (it would fire on
    // every copy).
    func testTriggerMatchingTrimsWhitespace() {
        XCTAssertTrue(AutomationRules.matches(.appLaunched(bundleID: " com.apple.TextEdit "),
                                             event: .appLaunched(bundleID: "com.apple.TextEdit")))
        XCTAssertTrue(AutomationRules.matches(.clipboardContains(text: " todo "),
                                             event: .clipboardCopied(text: "my TODO list")))
        XCTAssertFalse(AutomationRules.matches(.clipboardContains(text: "   "),
                                              event: .clipboardCopied(text: "anything at all")))
    }

    // NormalisedTriggers trims at write time, so the
    // stored trigger is already clean.
    func testNormalisedTriggersTrims() {
        let normalised = AutomationRules.normalisedTriggers(
            [.appLaunched(bundleID: " com.apple.TextEdit "),
             .clipboardContains(text: " todo "),
             .focusStarted])
        XCTAssertEqual(normalised, [.appLaunched(bundleID: "com.apple.TextEdit"),
                                    .clipboardContains(text: "todo"),
                                    .focusStarted])
    }
}

// MARK: - Calendar
final class CalendarEventsTests: XCTestCase {
    /// 2026-01-05 is a Monday. All dates are built in GMT so the
    /// tests do not depend on the machine's time zone.
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(day: Int = 5, hour: Int, minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 1, day: day,
                                           hour: hour, minute: minute))!
    }

    private func event(title: String = "Standup", day: Int = 5, hour: Int = 9,
                       durationMinutes: Int = 30, isAllDay: Bool = false,
                       timeZone: TimeZone? = nil) -> CalendarEvent {
        let start = date(day: day, hour: hour)
        return CalendarEvent(
            id: "\(title)-\(day)-\(hour)", eventIdentifier: "ev-\(title)",
            title: title, startDate: start,
            endDate: isAllDay ? calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: start))!
                              : start.addingTimeInterval(TimeInterval(durationMinutes * 60)),
            isAllDay: isAllDay, timeZone: timeZone ?? TimeZone(secondsFromGMT: 0)!,
            calendarTitle: "Work", calendarIdentifier: "cal-1")
    }

    // MARK: Meeting-link detection

    func testZoomLinkDetected() {
        let link = MeetingLinkDetector.link(in: "Join: https://zoom.us/j/1234567890")
        XCTAssertEqual(link?.provider, .zoom)
        XCTAssertEqual(link?.displayName, "Join Zoom meeting")
    }

    func testMeetAndTeamsLinksDetected() {
        XCTAssertEqual(MeetingLinkDetector.link(in: "https://meet.google.com/abc-defg-hij")?.provider, .googleMeet)
        XCTAssertEqual(MeetingLinkDetector.link(in: "https://teams.microsoft.com/l/meetup-join/19%3ameeting")?.provider, .teams)
        XCTAssertEqual(MeetingLinkDetector.link(in: "https://teams.live.com/meet/123")?.provider, .teams)
    }

    func testBareDomainWithoutSchemeIsDetected() {
        // A bare "zoom.us/j/123" pasted into notes is still joinable.
        XCTAssertEqual(MeetingLinkDetector.link(in: "zoom.us/j/1234567890")?.provider, .zoom)
    }

    func testDetectorFindsWebinarGluedAndShortTeamsLinks() {
        // / Zoom webinar links use /w/; a link glued to
        // A label ("Meeting:https://…") is still found; Teams short
        // links (msteams.link) and the /v2/ form are Teams links.
        XCTAssertEqual(MeetingLinkDetector.link(in: "https://zoom.us/w/1234567890")?.provider, .zoom)
        XCTAssertEqual(MeetingLinkDetector.link(in: "Meeting:https://zoom.us/j/1234567890")?.provider, .zoom)
        XCTAssertEqual(MeetingLinkDetector.link(in: "https://msteams.link/abc123")?.provider, .teams)
        XCTAssertEqual(MeetingLinkDetector.link(in: "https://teams.microsoft.com/v2/?meetingJoin=abc")?.provider, .teams)
        // A bare /w with no id is not a meeting, same as a bare /j.
        XCTAssertNil(MeetingLinkDetector.link(in: "https://zoom.us/w"))
        XCTAssertNil(MeetingLinkDetector.link(in: "https://msteams.link"))
    }

    func testTrailingPunctuationIsStripped() {
        // "See https://zoom.us/j/123." — the full stop is sentence
        // punctuation, not part of the URL.
        let link = MeetingLinkDetector.link(in: "See https://zoom.us/j/1234567890.")
        XCTAssertEqual(link?.url.absoluteString, "https://zoom.us/j/1234567890")
    }

    func testNonMeetingURLIsNotALink() {
        XCTAssertNil(MeetingLinkDetector.link(in: "https://webex.com/meet/abc"))
        XCTAssertNil(MeetingLinkDetector.link(in: "https://example.com/about"))
        XCTAssertNil(MeetingLinkDetector.link(in: "no link here at all"))
    }

    func testURLFieldBeatsLocationBeatsNotes() {
        // The organiser's URL field wins over a different link pasted
        // into the notes — joining must open the intended meeting.
        let link = MeetingLinkDetector.firstMeetingLink(
            url: URL(string: "https://meet.google.com/abc-defg-hij"),
            location: "https://zoom.us/j/111",
            notes: "https://teams.microsoft.com/l/meetup-join/x")
        XCTAssertEqual(link?.provider, .googleMeet)
        let fromLocation = MeetingLinkDetector.firstMeetingLink(
            url: nil, location: "Room 4, https://zoom.us/j/111", notes: "https://meet.google.com/abc-defg-hij")
        XCTAssertEqual(fromLocation?.provider, .zoom)
    }

    // MARK: Grouping

    func testGroupProducesTodayTomorrowAndDatedSections() {
        let now = date(day: 5, hour: 8)
        let sections = CalendarAgenda.group(
            [event(title: "Later", day: 7, hour: 10), event(title: "Today", day: 5, hour: 9),
             event(title: "Tomorrow", day: 6, hour: 9)],
            now: now, calendar: calendar)
        XCTAssertEqual(sections.count, 3)
        XCTAssertEqual(sections[0].title, "Today")
        XCTAssertEqual(sections[1].title, "Tomorrow")
        // The third title is a localised date ("Wednesday, 7 January"
        // In English) — the test pins that it is a third, dated
        // section with the right event, not the English wording.
        XCTAssertNotEqual(sections[2].title, "Today")
        XCTAssertNotEqual(sections[2].title, "Tomorrow")
        XCTAssertEqual(sections[2].events.map(\.title), ["Later"])
        XCTAssertEqual(sections[0].events.map(\.title), ["Today"])
    }

    func testGroupSortsByStartThenTitle() {
        let now = date(day: 5, hour: 8)
        let sections = CalendarAgenda.group(
            [event(title: "B", day: 5, hour: 9), event(title: "A", day: 5, hour: 9),
             event(title: "Early", day: 5, hour: 8, minute: 30)],
            now: now, calendar: calendar)
        XCTAssertEqual(sections[0].events.map(\.title), ["Early", "A", "B"])
    }

    // MARK: Time text and reminders

    func testAllDayReadsAllDay() {
        XCTAssertEqual(CalendarAgenda.timeRangeText(for: event(isAllDay: true), calendar: calendar), "All day")
    }

    func testSameDayRangeContainsSeparator() {
        // The exact clock format is locale-dependent ("9:00 AM" vs
        // "09:00"), so the test pins the shape, not the locale.
        let text = CalendarAgenda.timeRangeText(for: event(day: 5, hour: 9, durationMinutes: 30), calendar: calendar)
        XCTAssertTrue(text.contains("–"), "expected a time range, got \(text)")
        XCTAssertFalse(text.contains("Asia/Kolkata"), "same-zone events must not name a zone")
    }

    func testDifferentZoneIsNamed() {
        // The zone is named by its abbreviation ("IST"),
        // not the raw IANA identifier ("Asia/Kolkata") — user
        // text, not developer text. Asia/Kolkata has no DST, so
        // its abbreviation never varies.
        let kolkata = TimeZone(identifier: "Asia/Kolkata")!
        let text = CalendarAgenda.timeRangeText(
            for: event(day: 5, hour: 9, timeZone: kolkata), calendar: calendar)
        XCTAssertTrue(text.contains("IST"), "a foreign-zone event must name its zone, got \(text)")
        XCTAssertFalse(text.contains("Asia/Kolkata"), "the zone must be named by its abbreviation, not the raw IANA identifier")
    }

    func testMultiDayTimeTextShowsItsSpan() {
        // / a 3-day all-day event must say so — not
        // just "All day" — and a timed multi-day event must name
        // both dates, not just weekday abbreviations.
        let multiDay = CalendarEvent(
            id: "conf", eventIdentifier: "ev-conf", title: "Conference",
            startDate: calendar.startOfDay(for: date(day: 4, hour: 9)),
            endDate: calendar.startOfDay(for: date(day: 7, hour: 9)),
            isAllDay: true, timeZone: TimeZone(secondsFromGMT: 0)!,
            calendarTitle: "Work", calendarIdentifier: "cal-1")
        let allDayText = CalendarAgenda.timeRangeText(for: multiDay, calendar: calendar)
        XCTAssertTrue(allDayText.contains("All day"), "got \(allDayText)")
        XCTAssertTrue(allDayText.contains("–"), "a multi-day event must show its span, got \(allDayText)")
        XCTAssertTrue(allDayText.contains("4"), "the span must name the start date, got \(allDayText)")
        XCTAssertTrue(allDayText.contains("6"), "the span must name the end date (6 Jan, the last day), got \(allDayText)")
        let timed = CalendarEvent(
            id: "trip", eventIdentifier: "ev-trip", title: "Trip",
            startDate: date(day: 5, hour: 9),
            endDate: date(day: 6, hour: 10, minute: 30),
            isAllDay: false, timeZone: TimeZone(secondsFromGMT: 0)!,
            calendarTitle: "Work", calendarIdentifier: "cal-1")
        let timedText = CalendarAgenda.timeRangeText(for: timed, calendar: calendar)
        XCTAssertTrue(timedText.contains("–"), "got \(timedText)")
        XCTAssertTrue(timedText.contains("5"), "a timed multi-day event must name its start date, got \(timedText)")
        XCTAssertTrue(timedText.contains("6"), "a timed multi-day event must name its end date, got \(timedText)")
    }

    func testReminderText() {
        XCTAssertNil(CalendarAgenda.reminderText(for: event()))
        XCTAssertEqual(CalendarAgenda.reminderText(for: {
            var e = event(); e.alarmMinutesBefore = [15]; return e
        }()), "Reminder: 15 min before")
        XCTAssertEqual(CalendarAgenda.reminderText(for: {
            var e = event(); e.alarmMinutesBefore = [60]; return e
        }()), "Reminder: 1 hour before")
        XCTAssertEqual(CalendarAgenda.reminderText(for: {
            var e = event(); e.alarmMinutesBefore = [120]; return e
        }()), "Reminder: 2 hours before")
        XCTAssertEqual(CalendarAgenda.reminderText(for: {
            var e = event(); e.alarmMinutesBefore = [0]; return e
        }()), "Reminder: at the start time")
        // 90 minutes is hours + minutes, not "90 min before".
        XCTAssertEqual(CalendarAgenda.reminderText(for: {
            var e = event(); e.alarmMinutesBefore = [90]; return e
        }()), "Reminder: 1 hour 30 min before")
        XCTAssertEqual(CalendarAgenda.reminderText(for: {
            var e = event(); e.alarmMinutesBefore = [150]; return e
        }()), "Reminder: 2 hours 30 min before")
    }

    // MARK: Past / now

    func testIsPast() {
        let now = date(day: 5, hour: 12)
        XCTAssertTrue(event(day: 5, hour: 9, durationMinutes: 30).isPast(now: now, calendar: calendar))
        XCTAssertFalse(event(day: 5, hour: 13).isPast(now: now, calendar: calendar))
        // An all-day event today is not past, even at 23:00.
        XCTAssertFalse(event(day: 5, hour: 0, isAllDay: true).isPast(now: date(day: 5, hour: 23), calendar: calendar))
        XCTAssertTrue(event(day: 4, hour: 0, isAllDay: true).isPast(now: now, calendar: calendar))
    }

    func testIsHappeningNow() {
        let during = event(day: 5, hour: 9, durationMinutes: 60)
        XCTAssertTrue(during.isHappeningNow(now: date(day: 5, hour: 9, minute: 30)))
        XCTAssertFalse(during.isHappeningNow(now: date(day: 5, hour: 10)))
        XCTAssertFalse(during.isHappeningNow(now: date(day: 5, hour: 8, minute: 59)))
    }

    // MARK: Create validation

    func testCreateValidation() {
        XCTAssertNotNil(CalendarCreateValidation.validate(title: "   ", start: date(day: 5, hour: 9),
                                                         end: date(day: 5, hour: 10), isAllDay: false))
        XCTAssertNotNil(CalendarCreateValidation.validate(title: "OK", start: date(day: 5, hour: 10),
                                                         end: date(day: 5, hour: 9), isAllDay: false))
        XCTAssertNotNil(CalendarCreateValidation.validate(title: "OK", start: date(day: 5, hour: 10),
                                                         end: date(day: 5, hour: 10), isAllDay: false))
        // All-day events are normalised by the service, so an end at
        // or before the start is not a validation failure for them.
        XCTAssertNil(CalendarCreateValidation.validate(title: "OK", start: date(day: 5, hour: 9),
                                                      end: date(day: 5, hour: 9), isAllDay: true))
        XCTAssertNil(CalendarCreateValidation.validate(title: "OK", start: date(day: 5, hour: 9),
                                                      end: date(day: 5, hour: 10), isAllDay: false))
    }

    func testBareProviderHomepageIsNotALink() {
        // A bare homepage is not a meeting — joining it would open
        // the provider's front page under a "Join" button.
        XCTAssertNil(MeetingLinkDetector.link(in: "https://zoom.us"))
        XCTAssertNil(MeetingLinkDetector.link(in: "https://meet.google.com"))
        XCTAssertNil(MeetingLinkDetector.link(in: "https://teams.microsoft.com"))
    }

    func testMultiDayAllDayEventIsNotPastMidway() {
        // A 3-day all-day event (4–6 Jan) is not past on 5 Jan,
        // and is past on 7 Jan (its end is the start of 7 Jan).
        let multiDay = CalendarEvent(
            id: "conf", eventIdentifier: "ev-conf", title: "Conference",
            startDate: calendar.startOfDay(for: date(day: 4, hour: 9)),
            endDate: calendar.startOfDay(for: date(day: 7, hour: 9)),
            isAllDay: true, timeZone: TimeZone(secondsFromGMT: 0)!,
            calendarTitle: "Work", calendarIdentifier: "cal-1")
        XCTAssertFalse(multiDay.isPast(now: date(day: 5, hour: 12), calendar: calendar))
        XCTAssertTrue(multiDay.isPast(now: date(day: 7, hour: 12), calendar: calendar))
    }

    func testOngoingMultiDayEventGroupsUnderToday() {
        let multiDay = CalendarEvent(
            id: "conf", eventIdentifier: "ev-conf", title: "Conference",
            startDate: calendar.startOfDay(for: date(day: 4, hour: 9)),
            endDate: calendar.startOfDay(for: date(day: 7, hour: 9)),
            isAllDay: true, timeZone: TimeZone(secondsFromGMT: 0)!,
            calendarTitle: "Work", calendarIdentifier: "cal-1")
        let sections = CalendarAgenda.group([multiDay], now: date(day: 5, hour: 8), calendar: calendar)
        XCTAssertEqual(sections.map(\.title), ["Today"],
                       "an event still running today belongs to Today, not to the day it started")
    }

    // MARK: Dashboard widget

    func testCalendarWidgetExists() {
        XCTAssertTrue(WorkspaceWidget.allCases.contains(.calendar))
        XCTAssertEqual(WorkspaceWidget.calendar.displayName, "Upcoming events")
        XCTAssertEqual(WorkspaceWidget.calendar.rawValue, "calendar")
        XCTAssertEqual(WorkspaceWidget.all.count, 6)
        // A pre-stored list (five widgets, no calendar) still
        // decodes — the dashboard just hides the widget until the
        // user turns it on in the workspace editor.
        let data = try! JSONEncoder().encode(["clock", "focus", "overdueTasks", "recent", "quickActions"])
        let decoded = try! JSONDecoder().decode([WorkspaceWidget].self, from: data)
        XCTAssertFalse(decoded.contains(.calendar))
    }
}

final class AppcastTests: XCTestCase {
    // A realistic Sparkle 2 appcast, as generate_appcast writes
    // it: two versions, en + hi release-notes links, a delta
    // enclosure, and one item that must be skipped (no signature).
    private var feed: String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <title>NotchDesk updates</title>
            <link>https:// notchdesk.app/</link>
            <item>
              <title>NotchDesk 1.1</title>
              <sparkle:releaseNotesLink xml:lang="en">https:// notchdesk.app/releases/1.1.en.html</sparkle:releaseNotesLink>
              <sparkle:releaseNotesLink xml:lang="hi">https:// notchdesk.app/releases/1.1.hi.html</sparkle:releaseNotesLink>
              <pubDate>Wed, 16 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://notchdesk.app/releases/NotchDesk-1.1.dmg" sparkle:version="2" sparkle:shortVersionString="1.1" sparkle:edSignature="abc123" length="12345678" type="application/octet-stream" sparkle:minimumSystemVersion="26.0" />
            </item>
            <item>
              <title>NotchDesk 1.0.1</title>
              <pubDate>Tue, 01 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://notchdesk.app/releases/NotchDesk-1.0.1.dmg" sparkle:version="2" sparkle:shortVersionString="1.0.1" sparkle:edSignature="def456" length="1234567" type="application/octet-stream" sparkle:deltaFrom="1" />
            </item>
            <item>
              <title>NotchDesk 1.2 unsigned</title>
              <pubDate>Thu, 17 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://notchdesk.app/releases/NotchDesk-1.2.dmg" sparkle:version="3" sparkle:shortVersionString="1.2" length="12345678" type="application/octet-stream" />
            </item>
            <item>
              <title>NotchDesk 0.9</title>
              <pubDate>Sun, 01 Nov 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://notchdesk.app/releases/NotchDesk-0.9.dmg" sparkle:version="1" sparkle:shortVersionString="0.9" sparkle:edSignature="ghi789" length="1234567" type="application/octet-stream" />
            </item>
          </channel>
        </rss>
        """
    }

    private func parsedFeed() throws -> (items: [Appcast.Item], skipped: Int) {
        let result = Appcast.parse(Data(feed.utf8))
        switch result {
        case .success(let parsed): return parsed
        case .failure(let error): throw error
        }
    }

    private func parsedFeed(from text: String) throws -> (items: [Appcast.Item], skipped: Int) {
        let result = Appcast.parse(Data(text.utf8))
        switch result {
        case .success(let parsed): return parsed
        case .failure(let error): throw error
        }
    }

    func testVersionComparison() {
        XCTAssertLessThan(Appcast.Version("1.9"), Appcast.Version("1.10"))
        XCTAssertEqual(Appcast.Version("1.0"), Appcast.Version("1.0.0"))
        XCTAssertLessThan(Appcast.Version("1.0-beta"), Appcast.Version("1.0"))
        XCTAssertLessThan(Appcast.Version("26.0"), Appcast.Version("26.1"))
        XCTAssertFalse(Appcast.Version("latest").isValid)
        XCTAssertFalse(Appcast.Version("").isValid)
        XCTAssertTrue(Appcast.Version("42").isValid)
        // The == / < agreement the build-only update depends on:
        // "1.0" and "1.0.0" must be equal, not merely neither-less.
        XCTAssertEqual(Appcast.Version("1.0"), Appcast.Version("1.0.0"))
        XCTAssertFalse(Appcast.Version("1.0") < Appcast.Version("1.0.0"))
        // Hashable must agree with ==: equal versions hash equal,
        // or a Set/Dictionary of versions silently misbehaves.
        XCTAssertEqual(Appcast.Version("1.0").hashValue, Appcast.Version("1.0.0").hashValue)
        XCTAssertEqual(Appcast.Version("1.0-beta").hashValue, Appcast.Version("1.0.0-beta").hashValue)
        XCTAssertNotEqual(Appcast.Version("1.0").hashValue, Appcast.Version("1.0.1").hashValue)
    }

    // Version is Hashable, so a Set of versions dedupes
    // "1.0" and "1.0.0" — without the conformance this does
    // not compile at all, and a Dictionary keyed by version
    // would treat equal versions as different keys.
    func testVersionHashableDedupesInSet() {
        let versions: Set<Appcast.Version> = ["1.0", "1.0.0", "1.0.1"]
        XCTAssertEqual(versions.count, 2)
        XCTAssertTrue(versions.contains(Appcast.Version("1.0")))
        XCTAssertTrue(versions.contains(Appcast.Version("1.0.1")))
    }

    // Nested markup inside <description> must not lose
    // the text — a release-notes description with <b> and <a>
    // children still reads as plain text.
    func testNestedMarkupDescriptionKeepsText() throws {
        let feed = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>NotchDesk 1.1</title>
              <description>Fixed <b>crashes</b> and <a href="https://example.com">improved search</a>.</description>
              <pubDate>Wed, 16 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://example.com/NotchDesk-1.1.dmg" sparkle:version="2" sparkle:shortVersionString="1.1" sparkle:edSignature="abc123" length="12345678" type="application/octet-stream" />
            </item>
          </channel>
        </rss>
        """
        let result = Appcast.parse(Data(feed.utf8))
        switch result {
        case .success(let parsed):
            XCTAssertEqual(parsed.items.count, 1)
            XCTAssertEqual(parsed.items[0].descriptionNotes, "Fixed crashes and improved search.")
        case .failure(let error):
            XCTFail("parse failed: \(error)")
        }
    }

    // An untagged release-notes link is the default —
    // it beats "any link" but loses to an explicit "en" link,
    // and the first untagged link wins when there are several.
    func testUntaggedReleaseNotesLinkIsDefault() throws {
        let feed = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>NotchDesk 1.1</title>
              <sparkle:releaseNotesLink>https:// example.com/releases/1.1.html</sparkle:releaseNotesLink>
              <sparkle:releaseNotesLink xml:lang="hi">https:// example.com/releases/1.1.hi.html</sparkle:releaseNotesLink>
              <pubDate>Wed, 16 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://example.com/NotchDesk-1.1.dmg" sparkle:version="2" sparkle:shortVersionString="1.1" sparkle:edSignature="abc123" length="12345678" type="application/octet-stream" />
            </item>
            <item>
              <title>NotchDesk 1.0.1</title>
              <sparkle:releaseNotesLink xml:lang="en">https:// example.com/releases/1.0.1.en.html</sparkle:releaseNotesLink>
              <sparkle:releaseNotesLink>https:// example.com/releases/1.0.1.html</sparkle:releaseNotesLink>
              <pubDate>Tue, 01 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://example.com/NotchDesk-1.0.1.dmg" sparkle:version="2" sparkle:shortVersionString="1.0.1" sparkle:edSignature="def456" length="1234567" type="application/octet-stream" />
            </item>
          </channel>
        </rss>
        """
        let parsed = try parsedFeed(from: feed)
        XCTAssertEqual(parsed.items.count, 2)
        // No "en" link on 1.1: the untagged default wins over "hi".
        XCTAssertEqual(parsed.items[0].releaseNotesLink(preferredLanguages: ["en", "hi"])?.absoluteString,
                       "https://example.com/releases/1.1.html")
        // 1.0.1 has an explicit "en" link: it beats the untagged one.
        XCTAssertEqual(parsed.items[1].releaseNotesLink(preferredLanguages: ["en", "hi"])?.absoluteString,
                       "https://example.com/releases/1.0.1.en.html")
    }

    func testVersionRejectsMalformedComponents() {
        // Empty or overflowing numeric components are
        // invalid now — the old parser silently dropped them, so
        // "1..2" read as [1, 2] and drove the update decision.
        XCTAssertFalse(Appcast.Version("1..2").isValid)
        XCTAssertFalse(Appcast.Version("1.").isValid)
        XCTAssertFalse(Appcast.Version("1.x").isValid)
        XCTAssertFalse(Appcast.Version("99999999999999999999999999").isValid)
        XCTAssertTrue(Appcast.Version("1.0").isValid)
        XCTAssertTrue(Appcast.Version("1.0.1").isValid)
    }

    func testPrereleaseSegmentsCompareNumerically() {
        // "beta.2" < "beta.10" — a plain lexicographic
        // compare gets this backwards.
        XCTAssertLessThan(Appcast.Version("1.0-beta.2"), Appcast.Version("1.0-beta.10"))
        XCTAssertLessThan(Appcast.Version("1.0-beta"), Appcast.Version("1.0-beta.1"))
        // Leading zeros do not make a different version: "beta.02"
        // == "beta.2", and equal versions must hash equal.
        XCTAssertEqual(Appcast.Version("1.0-beta.02"), Appcast.Version("1.0-beta.2"))
        XCTAssertEqual(Appcast.Version("1.0-beta.02").hashValue, Appcast.Version("1.0-beta.2").hashValue)
        // A letter-suffixed build ("2A") still parses as [2] with
        // prerelease "A" and sorts below the bare build — pinned,
        // not changed: builds in this project are plain integers,
        // and a letter suffix only arises from a hand-edited feed.
        XCTAssertEqual(Appcast.Version("2A").components, [2])
        XCTAssertEqual(Appcast.Version("2A").prerelease, "A")
        XCTAssertLessThan(Appcast.Version("2A"), Appcast.Version("2"))
    }

    func testMultipleEnclosuresKeepFullDownload() {
        // Generate_appcast writes the full enclosure first, then
        // delta enclosures. A delta must never replace the full
        // download URL — the old parser let the last enclosure
        // win, so the item pointed at a delta file.
        let feed = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>NotchDesk 1.1</title>
              <pubDate>Wed, 16 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://example.com/NotchDesk-1.1.dmg" sparkle:version="2" sparkle:shortVersionString="1.1" sparkle:edSignature="abc123" length="12345678" type="application/octet-stream" />
              <enclosure url="https://example.com/NotchDesk-1.1.delta" sparkle:version="2" sparkle:shortVersionString="1.1" sparkle:edSignature="xyz999" length="12345" type="application/octet-stream" sparkle:deltaFrom="1" />
            </item>
          </channel>
        </rss>
        """
        let result = Appcast.parse(Data(feed.utf8))
        switch result {
        case .success(let parsed):
            XCTAssertEqual(parsed.items.count, 1)
            XCTAssertEqual(parsed.items[0].downloadURL.absoluteString,
                           "https://example.com/NotchDesk-1.1.dmg")
            XCTAssertTrue(parsed.items[0].isDelta, "a delta enclosure exists for this version")
        case .failure(let error):
            XCTFail("a feed with a full + delta enclosure must parse: \(error)")
        }
    }

    func testParseFeedFindsUsableItemsNewestFirst() throws {
        let parsed = try parsedFeed()
        // Four items, all usable (the unsigned 1.2 parses — it is
        // only ineligible at decision time, not at parse time).
        XCTAssertEqual(parsed.items.count, 4)
        XCTAssertEqual(parsed.skipped, 0)
        XCTAssertEqual(parsed.items.map { $0.version.raw }, ["1.2", "1.1", "1.0.1", "0.9"])
        let newest = parsed.items[0]
        XCTAssertEqual(newest.title, "NotchDesk 1.2 unsigned")
        XCTAssertNil(newest.edSignature)
        // The delta enclosure is recorded, not rejected.
        XCTAssertTrue(parsed.items[2].isDelta)
        XCTAssertEqual(parsed.items[2].build, "2")
        // Minimum system version from the enclosure attribute.
        XCTAssertEqual(parsed.items[1].minimumSystemVersion, Appcast.Version("26.0"))
        XCTAssertEqual(parsed.items[1].length, 12_345_678)
        XCTAssertNotNil(parsed.items[1].publicationDate)
    }

    func testCdataDescriptionIsKept() {
        // A <description> wrapped in CDATA must reach
        // descriptionNotes — Foundation delivers CDATA via
        // foundCDATA, not foundCharacters.
        let feed = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>NotchDesk 1.1</title>
              <description><![CDATA[https:// example.com/releases/1.1.html]]></description>
              <pubDate>Wed, 16 Dec 2026 10:00:00 +0000</pubDate>
              <enclosure url="https://example.com/NotchDesk-1.1.dmg" sparkle:version="2" sparkle:shortVersionString="1.1" sparkle:edSignature="abc123" length="12345678" type="application/octet-stream" />
            </item>
          </channel>
        </rss>
        """
        let result = Appcast.parse(Data(feed.utf8))
        switch result {
        case .success(let parsed):
            XCTAssertEqual(parsed.items.count, 1)
            XCTAssertEqual(parsed.items[0].descriptionNotes, "https://example.com/releases/1.1.html")
        case .failure(let error):
            XCTFail("a feed with a CDATA description must parse: \(error)")
        }
    }

    func testParseFeedSkipsUnusableItems() {
        let broken = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item><title>No enclosure at all</title></item>
            <item><title>No version</title><enclosure url="https://example.com/a.dmg" sparkle:version="1" length="1" type="application/octet-stream" /></item>
            <item><title>Bad version</title><enclosure url="https://example.com/b.dmg" sparkle:version="1" sparkle:shortVersionString="latest" length="1" type="application/octet-stream" /></item>
          </channel>
        </rss>
        """
        let result = Appcast.parse(Data(broken.utf8))
        switch result {
        case .success(let parsed):
            XCTAssertEqual(parsed.items.count, 0)
            XCTAssertEqual(parsed.skipped, 3)
        case .failure(let error):
            XCTFail("a feed with only unusable items parses to empty, it does not fail: \(error)")
        }
    }

    func testParseNonFeedFails() {
        let result = Appcast.parse(Data("<html><body>not a feed</body></html>".utf8))
        if case .failure(let error) = result {
            XCTAssertEqual(error, .notAFeed)
        } else {
            XCTFail("HTML is not an appcast")
        }
        let garbage = Appcast.parse(Data("<rss><channel><item>".utf8))
        if case .failure = garbage { /* truncated XML must fail, not half-parse */ }
        else { XCTFail("truncated XML must fail") }
    }

    func testReleaseNotesLanguageSelection() throws {
        let parsed = try parsedFeed()
        let item = parsed.items[1] // 1.1: en + hi links
        XCTAssertEqual(item.releaseNotesLink(preferredLanguages: ["hi"])?.absoluteString,
                       "https://notchdesk.app/releases/1.1.hi.html")
        XCTAssertEqual(item.releaseNotesLink(preferredLanguages: ["en-GB"])?.absoluteString,
                       "https://notchdesk.app/releases/1.1.en.html")
        XCTAssertEqual(item.releaseNotesLink(preferredLanguages: ["fr"])?.absoluteString,
                       "https://notchdesk.app/releases/1.1.en.html")
        // An item with no links has no notes to show — never
        // another version's notes.
        XCTAssertNil(parsed.items[2].releaseNotesLink(preferredLanguages: ["en"]))
    }

    // A delta-first feed must still point the item at
    // the FULL enclosure — order must not decide the download.
    // A delta-only item still uses its delta (there is nothing
    // else to download).
    func testDeltaFirstEnclosureDoesNotWin() {
        let feed = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>NotchDesk 1.3</title>
              <enclosure url="https://example.com/NotchDesk-1.3.delta" sparkle:version="4" sparkle:shortVersionString="1.3" sparkle:edSignature="delta-sig" length="111" type="application/octet-stream" sparkle:deltaFrom="2" />
              <enclosure url="https://example.com/NotchDesk-1.3.dmg" sparkle:version="4" sparkle:shortVersionString="1.3" sparkle:edSignature="full-sig" length="222" type="application/octet-stream" />
            </item>
            <item>
              <title>NotchDesk 1.2-delta-only</title>
              <enclosure url="https://example.com/NotchDesk-1.2.delta" sparkle:version="3" sparkle:shortVersionString="1.2" sparkle:edSignature="only-delta-sig" length="99" type="application/octet-stream" sparkle:deltaFrom="1" />
            </item>
          </channel>
        </rss>
        """
        let result = Appcast.parse(Data(feed.utf8))
        switch result {
        case .success(let parsed):
            XCTAssertEqual(parsed.items.count, 2)
            let full = parsed.items[0]
            XCTAssertEqual(full.downloadURL.absoluteString, "https://example.com/NotchDesk-1.3.dmg",
                           "the full enclosure wins over a delta-first order")
            XCTAssertTrue(full.isDelta, "a delta is still available for this version")
            XCTAssertEqual(full.edSignature, "full-sig",
                           "the full enclosure's signature wins, not the delta's")
            XCTAssertEqual(full.length, 222)
            let deltaOnly = parsed.items[1]
            XCTAssertEqual(deltaOnly.downloadURL.absoluteString, "https://example.com/NotchDesk-1.2.delta",
                           "a delta-only item still downloads its delta")
            XCTAssertTrue(deltaOnly.isDelta)
        case .failure(let error):
            XCTFail("a delta-first feed must parse: \(error)")
        }
    }

    // An empty (or invalid) release-notes link must not
    // park its language onto the next link.
    func testEmptyReleaseNotesLinkDoesNotParkLanguage() {
        let feed = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>NotchDesk 1.1</title>
              <sparkle:releaseNotesLink xml:lang="fr"></sparkle:releaseNotesLink>
              <sparkle:releaseNotesLink xml:lang="en">https:// example.com/releases/1.1.en.html</sparkle:releaseNotesLink>
              <enclosure url="https://example.com/NotchDesk-1.1.dmg" sparkle:version="2" sparkle:shortVersionString="1.1" sparkle:edSignature="abc123" length="12345678" type="application/octet-stream" />
            </item>
          </channel>
        </rss>
        """
        let result = Appcast.parse(Data(feed.utf8))
        switch result {
        case .success(let parsed):
            XCTAssertEqual(parsed.items.count, 1)
            let item = parsed.items[0]
            XCTAssertEqual(item.releaseNotesLinks["en"]?.absoluteString,
                           "https://example.com/releases/1.1.en.html")
            // The empty fr link must not exist as a key — the
            // old code parked "fr" onto the en URL, so a French
            // user got English notes labelled French.
            XCTAssertNil(item.releaseNotesLinks["fr"],
                         "the empty fr link must not claim the en URL")
            XCTAssertEqual(item.releaseNotesLinks.count, 1)
        case .failure(let error):
            XCTFail("a feed with an empty notes link must parse: \(error)")
        }
    }

    func testNewestUpdatePicksSignedEligibleItem() throws {
        let parsed = try parsedFeed()
        // Running 1.0 on macOS 26.0: 1.2 is newer but unsigned, so
        // the decision is 1.1, with 1.2 counted as skipped.
        let decision = Appcast.newestUpdate(
            in: parsed.items,
            currentVersion: Appcast.Version("1.0"),
            currentBuild: "1",
            runningSystemVersion: Appcast.Version("26.0"))
        XCTAssertEqual(decision.item?.version.raw, "1.1")
        XCTAssertEqual(decision.skipped, 1)
    }

    func testNewestUpdateSkipsPrereleaseVersions() {
        // Stable channel only in v1 (D-F26-2). A signed
        // 1.2-beta above a signed 1.1 must not be offered — the
        // decision is 1.1, with the beta counted as skipped.
        var beta = Appcast.Item(
            title: "NotchDesk 1.2-beta",
            version: Appcast.Version("1.2-beta"), build: "4",
            downloadURL: URL(string: "https://example.com/NotchDesk-1.2-beta.dmg")!)
        beta.edSignature = "sig-beta"
        var stable = Appcast.Item(
            title: "NotchDesk 1.1",
            version: Appcast.Version("1.1"), build: "2",
            downloadURL: URL(string: "https://example.com/NotchDesk-1.1.dmg")!)
        stable.edSignature = "sig-stable"
        let decision = Appcast.newestUpdate(
            in: [beta, stable],
            currentVersion: Appcast.Version("1.0"),
            currentBuild: "1",
            runningSystemVersion: Appcast.Version("26.0"))
        XCTAssertEqual(decision.item?.version.raw, "1.1")
        XCTAssertEqual(decision.skipped, 1)
    }

    func testNewestUpdateReportsSystemTooOld() {
        // A newer signed version this Mac cannot run is not
        // "up to date" — the decision reports which version and
        // which macOS it needs, so Settings can say so.
        var tooNew = Appcast.Item(
            title: "NotchDesk 1.2",
            version: Appcast.Version("1.2"), build: "3",
            downloadURL: URL(string: "https://example.com/NotchDesk-1.2.dmg")!)
        tooNew.edSignature = "sig-new"
        tooNew.minimumSystemVersion = Appcast.Version("27.0")
        var current = Appcast.Item(
            title: "NotchDesk 1.1",
            version: Appcast.Version("1.1"), build: "2",
            downloadURL: URL(string: "https://example.com/NotchDesk-1.1.dmg")!)
        current.edSignature = "sig-stable"
        // With an eligible 1.1 below it, the decision is 1.1 —
        // but the blocked 1.2 is still reported.
        let withEligible = Appcast.newestUpdate(
            in: [tooNew, current],
            currentVersion: Appcast.Version("1.0"),
            currentBuild: "1",
            runningSystemVersion: Appcast.Version("26.0"))
        XCTAssertEqual(withEligible.item?.version.raw, "1.1")
        XCTAssertEqual(withEligible.systemTooOld?.version.raw, "1.2")
        XCTAssertEqual(withEligible.systemTooOld?.minimumSystemVersion.raw, "27.0")
        // With only the blocked item, there is no update — but
        // the reason is still reported, not swallowed.
        let blockedOnly = Appcast.newestUpdate(
            in: [tooNew],
            currentVersion: Appcast.Version("1.0"),
            currentBuild: "1",
            runningSystemVersion: Appcast.Version("26.0"))
        XCTAssertNil(blockedOnly.item)
        XCTAssertEqual(blockedOnly.systemTooOld?.version.raw, "1.2")
        // An unsigned item that also needs a newer macOS is NOT
        // reported as system-blocked: it can never be installed
        // anyway, so the feed still reads "up to date".
        var unsigned = tooNew
        unsigned.edSignature = nil
        let unsignedOnly = Appcast.newestUpdate(
            in: [unsigned],
            currentVersion: Appcast.Version("1.0"),
            currentBuild: "1",
            runningSystemVersion: Appcast.Version("26.0"))
        XCTAssertNil(unsignedOnly.item)
        XCTAssertNil(unsignedOnly.systemTooOld)
    }

    func testNewestUpdateRespectsMinimumSystemVersion() throws {
        let parsed = try parsedFeed()
        // Running macOS 25: 1.1 needs 26.0, 1.0.1 has no stated
        // requirement, so the decision is 1.0.1.
        let decision = Appcast.newestUpdate(
            in: parsed.items,
            currentVersion: Appcast.Version("1.0"),
            currentBuild: "1",
            runningSystemVersion: Appcast.Version("25.0"))
        XCTAssertEqual(decision.item?.version.raw, "1.0.1")
    }

    func testNewestUpdateDetectsBuildOnlyUpdate() throws {
        let parsed = try parsedFeed()
        // Same display version, newer build: the 1.0.1 item is a
        // build-2 update over a running build-1 of the same version.
        let items = parsed.items.filter { $0.version.raw == "1.0.1" }
        let decision = Appcast.newestUpdate(
            in: items,
            currentVersion: Appcast.Version("1.0.1"),
            currentBuild: "1",
            runningSystemVersion: Appcast.Version("26.0"))
        XCTAssertEqual(decision.item?.version.raw, "1.0.1")
        XCTAssertEqual(decision.item?.build, "2")
    }

    func testNewestUpdateReturnsNilWhenUpToDate() throws {
        let parsed = try parsedFeed()
        let decision = Appcast.newestUpdate(
            in: parsed.items,
            currentVersion: Appcast.Version("1.2"),
            currentBuild: "3",
            runningSystemVersion: Appcast.Version("26.0"))
        // 1.2 is unsigned, so it never counts as an update — but
        // nothing newer-and-signed exists either.
        XCTAssertNil(decision.item)
    }
}

/// The summary is the whole Git line (branch included
/// once), and an unread status is stated, never implied clean.
final class GitStatusSummaryTests: XCTestCase {
    func testSummaryStatesStatusUnknownWhenNotRead() {
        XCTAssertEqual(GitStatus(branch: "main", statusKnown: false).summary,
                       "On main · status unknown")
        XCTAssertEqual(GitStatus(isDetached: true, statusKnown: false).summary,
                       "Detached HEAD · status unknown")
    }

    func testSummaryKnownStates() {
        XCTAssertEqual(GitStatus(branch: "main").summary, "On main · Clean")
        XCTAssertEqual(GitStatus(branch: "feature/x", modifiedCount: 2, untrackedCount: 1).summary,
                       "On feature/x · 2 modified, 1 untracked")
    }

    // A tag HEAD must summarise as "On tag v1.0", not
    // an empty ref part — the old summary was blank on a tag
    // HEAD ("Clean" with no ref), and a detached HEAD must
    // still say so. The summary is never empty.
    func testSummaryOnTagHead() {
        XCTAssertEqual(GitStatus(tag: "v1.0").summary, "On tag v1.0 · Clean")
        XCTAssertEqual(GitStatus(tag: "v1.0", modifiedCount: 1).summary,
                       "On tag v1.0 · 1 modified")
        XCTAssertEqual(GitStatus(isDetached: true).summary, "Detached HEAD · Clean")
        XCTAssertFalse(GitStatus(branch: nil, statusKnown: true).summary.isEmpty)
    }
}
