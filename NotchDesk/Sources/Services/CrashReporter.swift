import Combine
import Darwin
import Foundation

/// Crash reporting (+ "crash reporting
/// without sensitive content").
/// Design, deliberately narrow:
/// - OFF by default, opt-in only (`SettingsStore.
/// CrashReportsEnabled`, Diagnostics toggle). Nothing is
/// installed — no exception handler, no signal handlers —
/// until the user turns it on.
/// - LOCAL ONLY. There is no upload endpoint, and this file
/// invents none: a report is a text file in Application
/// support that the user can read, save a copy of, share
/// with support themselves, or delete. Copy in Settings
/// says exactly that; nothing here may ever claim a report
/// was "sent". Wiring an upload later would need a backend
/// and a privacy policy — not a code default.
/// - CONTENT-FREE BY CONSTRUCTION. A report holds the time,
/// the app version, the macOS version, the exception name
/// or signal number, and call-stack symbols (code
/// locations). It never holds clipboard, note, task, file
/// or search content: the exception's `reason` and
/// `userInfo` are NOT recorded, because either can embed
/// user text interpolated into an error message. Symbol
/// lines have the home-directory path folded to "~" so a
/// shared report does not carry the account name.
/// - Two capture paths. Uncaught Objective-C exceptions get
/// A full report via NSSetUncaughtExceptionHandler (the
/// previous handler, if any, is still called afterwards).
/// Fatal signals (SIGSEGV and friends) cannot safely run
/// Foundation code, so the signal handler does the minimum
/// that is async-signal-safe: one write of a preallocated
/// "signal=NN" line to a pre-opened file descriptor, then
/// it restores the default disposition and re-raises, so
/// macOS still produces its own crash report exactly as it
/// would without us. The marker file's modification time
/// is the crash time.
/// - Turning the toggle off stops future capture (the
/// handlers check the flag and pass through); reports
/// already saved stay until the user deletes them, and the
/// Settings copy says so. Delete-all-data deletes them.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class CrashReporter: ObservableObject, @unchecked Sendable {
    struct Report: Identifiable, Equatable {
        var id: String { url.path }
        let url: URL
        let date: Date
        /// Plain-words kind, e.g. "Crash (exception)" or
        /// "Crash (SIGSEGV)".
        let kind: String
    }

    @Published private(set) var reports: [Report] = []
    @Published private(set) var isEnabled = false

    /// The marker appends one line per crash forever —
    /// cap it to the newest lines on refresh, so a crashy Mac
    /// never grows it without bound. (The marker's only reader,
    /// lastSignalName, reads the last line; older lines carry
    /// no information the exception reports do not.) Truncation
    /// uses a separate FileHandle so the pre-opened O_APPEND fd
    /// keeps appending at the new end afterwards.
    static let maxMarkerLines = 50
    /// The signal marker file's name inside the report directory.
    static let markerFileName = "signal-marker.txt"
    /// Exception reports kept on disk; older ones are pruned on
    /// refresh so the directory never grows without bound.
    static let maxExceptionReports = 20

    private func truncateMarkerIfNeeded() {
        let url = directory.appendingPathComponent(Self.markerFileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > Self.maxMarkerLines else { return }
        let kept = lines.suffix(Self.maxMarkerLines).joined(separator: "\n") + "\n"
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        try? handle.truncate(atOffset: 0)
        try? handle.write(contentsOf: Data(kept.utf8))
    }

    private let directory: URL
    private var handlersInstalled = false

    /// The instance that currently owns capture. The app creates
    /// exactly one CrashReporter; tests create throwaway ones
    /// with temp directories. The C handlers can only read
    /// file-scope globals, so the globals are scoped to the
    /// owning instance: a second instance enabling capture must
    /// not hijack the first's directory or flag.
    nonisolated(unsafe) private static var captureOwner: ObjectIdentifier?

    /// `directory` is injectable so tests use a temp folder.
    /// The default sits beside the database (and follows
    /// storage.testDirectory, so app tests that construct an
    /// AppState never touch the real Application Support).
    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else if let testDirectory = Storage.testDirectory {
            self.directory = testDirectory.appendingPathComponent("CrashReports", isDirectory: true)
        } else {
            // No force-unwrap — Apple guarantees a
            // non-empty result in practice, but a guard is
            // trivial and init must never crash.
            let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support", isDirectory: true)
            self.directory = base.appendingPathComponent("NotchDesk/CrashReports", isDirectory: true)
        }
    }

    /// Applies the Diagnostics toggle. Enabling installs the
    /// handlers once and opens the signal marker; disabling
    /// flips the flag the handlers check and closes the
    /// marker. Existing reports are never deleted here.
    func setEnabled(_ enabled: Bool) {
        // Idempotent: applySettingsToServices re-applies this
        // on every settings change, and re-opening the marker
        // fd each time would be pure churn.
        if enabled == isEnabled {
            if enabled { refreshReports() }
            return
        }
        isEnabled = enabled
        // The globals belong to the owning instance. A
        // second instance (e.g. a test with a temp directory)
        // Enabling capture while the app's reporter owns it
        // must not hijack the capture directory or flag — it
        // only flips its own isEnabled and refreshes its list.
        let ownsCapture = Self.captureOwner == nil || Self.captureOwner == ObjectIdentifier(self)
        if enabled {
            guard ownsCapture else { refreshReports(); return }
            Self.captureOwner = ObjectIdentifier(self)
            crashCaptureEnabled = true
            crashReportDirectory = directory
        } else {
            guard ownsCapture else { return }
            Self.captureOwner = nil
            crashCaptureEnabled = false
            crashReportDirectory = nil
        }
        if enabled {
            try? FileManager.default.createDirectory(at: directory,
                                                     withIntermediateDirectories: true)
            if !handlersInstalled {
                handlersInstalled = true
                previousExceptionHandler = NSGetUncaughtExceptionHandler()
                NSSetUncaughtExceptionHandler(notchDeskExceptionHandler)
                for signalNumber in Self.capturedSignals {
                    signal(signalNumber, notchDeskSignalHandler)
                }
            }
            openSignalMarker()
            refreshReports()
        } else {
            closeSignalMarker()
        }
    }

    /// Signals worth a marker: the fatal, in-process ones.
    /// SIGKILL/SIGTERM are not crashes and are not captured.
    static let capturedSignals: [Int32] = [SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGFPE, SIGTRAP]

    private func openSignalMarker() {
        closeSignalMarker()
        let path = directory.appendingPathComponent(Self.markerFileName).path
        signalMarkerFD = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        if signalMarkerBuffer == nil {
            // Preallocated "signal=00\n" template; the handler
            // only rewrites the two digit bytes and writes.
            let template: [UInt8] = Array("signal=00\n".utf8)
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: template.count)
            buffer.initialize(from: template, count: template.count)
            signalMarkerBuffer = buffer
        }
    }

    private func closeSignalMarker() {
        if signalMarkerFD >= 0 {
            close(signalMarkerFD)
            signalMarkerFD = -1
        }
    }

    /// Re-reads the report folder (newest first) and prunes
    /// exception reports past the cap. Never creates the
    /// folder: a user who never opted in has nothing here.
    func refreshReports() {
        // Cap the signal marker before reading it, so a
        // crashy Mac never grows it without bound.
        truncateMarkerIfNeeded()
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var found: [Report] = []
        for url in urls where url.pathExtension == "txt" {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if url.lastPathComponent == Self.markerFileName {
                // An empty marker is just the pre-opened file,
                // not a crash.
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
                    .intValue ?? 0
                guard size > 0 else { continue }
                found.append(Report(url: url, date: date,
                                    kind: "Crash (\(Self.lastSignalName(inMarkerAt: url) ?? "signal"))"))
            } else {
                found.append(Report(url: url, date: date, kind: "Crash (exception)"))
            }
        }
        found.sort { $0.date > $1.date }
        let exceptionReports = found.filter { $0.url.lastPathComponent != Self.markerFileName }
        if exceptionReports.count > Self.maxExceptionReports {
            for stale in exceptionReports.dropFirst(Self.maxExceptionReports) {
                try? FileManager.default.removeItem(at: stale.url)
                found.removeAll { $0.id == stale.id }
            }
        }
        reports = found
    }

    /// Deletes one report. Returns a plain-words error, or
    /// nil on success — a failed delete is never silent.
    @discardableResult
    func deleteReport(_ report: Report) -> String? {
        // The marker's fd must not keep writing into an
        // unlinked file after deletion.
        let isMarker = report.url.lastPathComponent == Self.markerFileName
        if isMarker { closeSignalMarker() }
        do {
            try FileManager.default.removeItem(at: report.url)
        } catch {
            if isMarker, isEnabled { openSignalMarker() }
            return "Couldn’t delete that report: \(error.localizedDescription)"
        }
        if isMarker, isEnabled { openSignalMarker() }
        refreshReports()
        return nil
    }

    /// Deletes every saved report (Settings button and
    /// delete-all-data). Capture stays as the toggle left it.
    @discardableResult
    func deleteAllReports() -> String? {
        // Refresh first: delete-all-data must not trust a
        // list read at launch.
        refreshReports()
        closeSignalMarker()
        var failure: String?
        for report in reports {
            do { try FileManager.default.removeItem(at: report.url) }
            catch { failure = "Couldn’t delete every report: \(error.localizedDescription)" }
        }
        // The marker may exist (empty) without being listed.
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(Self.markerFileName))
        if isEnabled { openSignalMarker() }
        refreshReports()
        return failure
    }

    // MARK: - Report text (pure, so it is testable)

    /// The whole report. Note what is NOT a parameter: there
    /// is no reason/userInfo/content input to leak.
    static func makeReport(date: Date, appVersion: String, osVersion: String,
                           exceptionName: String, symbols: [String],
                           homeDirectory: String = NSHomeDirectory()) -> String {
        let folded = symbols.map { line -> String in
            homeDirectory.isEmpty ? line : line.replacingOccurrences(of: homeDirectory, with: "~")
        }
        return """
        NotchDesk crash report
        Saved on this Mac only — never uploaded. Share it with support only if you choose to.
        Contains no clipboard, note, task, file or search content.

        Date: \(ISO8601DateFormatter().string(from: date))
        App: NotchDesk \(appVersion)
        macOS: \(osVersion)
        Exception: \(exceptionName)

        Call stack (code locations only):
        \(folded.joined(separator: "\n"))
        """
    }

    static func signalName(_ signalNumber: Int32) -> String {
        switch signalNumber {
        case SIGSEGV: return "SIGSEGV"
        case SIGABRT: return "SIGABRT"
        case SIGBUS: return "SIGBUS"
        case SIGILL: return "SIGILL"
        case SIGFPE: return "SIGFPE"
        case SIGTRAP: return "SIGTRAP"
        default: return "signal \(signalNumber)"
        }
    }

    /// The most recent "signal=NN" line in the marker file,
    /// as a name. The marker appends one line per crash.
    static func lastSignalName(inMarkerAt url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n").reversed() {
            if line.hasPrefix("signal="), let number = Int32(line.dropFirst("signal=".count)) {
                return signalName(number)
            }
        }
        return nil
    }

    static var appVersionDisplay: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        return "\(version) (\(build))"
    }
}

// MARK: - Handler state and C handlers
// file-scope, because @convention(c) handlers cannot capture.
// `crashCaptureEnabled` is written on the main thread (the
// toggle) and read in handlers; a plain Bool read/write is
// the only thing a signal handler may safely consult.

// Nonisolated(unsafe): C signal/exception handlers cannot
// capture or hop actors; these globals are the design (see
// above), written on the main thread before capture starts.
nonisolated(unsafe) private var crashCaptureEnabled = false
nonisolated(unsafe) private var crashReportDirectory: URL?
nonisolated(unsafe) private var previousExceptionHandler: NSUncaughtExceptionHandler?
nonisolated(unsafe) private var signalMarkerFD: Int32 = -1
nonisolated(unsafe) private var signalMarkerBuffer: UnsafeMutablePointer<UInt8>?

/// The exception handler allocates (ISO8601DateFormatter,
/// strings, UUID) on the crashing thread — deliberately, not
/// an oversight: it only ever runs on the thread that raised,
/// A thread that is already crashing. Caveat worth knowing
/// : if the exception was raised
/// while a Foundation lock was held, those allocations can
/// deadlock instead of writing the report. That failure mode
/// loses one crash report; it cannot lose user data, and the
/// signal handler (the path for a real crash) is
/// async-signal-safe by design. Not redesigned.
private func notchDeskExceptionHandler(_ exception: NSException) {
    if crashCaptureEnabled, let directory = crashReportDirectory {
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let name = "crash-\(stamp)-\(UUID().uuidString.prefix(8)).txt"
        let text = CrashReporter.makeReport(
            date: Date(),
            appVersion: CrashReporter.appVersionDisplay,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            exceptionName: exception.name.rawValue,
            symbols: exception.callStackSymbols)
        // Direct write, not atomic: the process is dying and
        // A rename dance helps no one. Failure is ignored —
        // there is no one left to tell.
        try? text.write(to: directory.appendingPathComponent(name),
                        atomically: false, encoding: .utf8)
    }
    previousExceptionHandler?(exception)
}

private func notchDeskSignalHandler(_ signalNumber: Int32) {
    if crashCaptureEnabled, signalMarkerFD >= 0, let buffer = signalMarkerBuffer {
        // "signal=00\n": digits at offsets 7 and 8. One
        // write of the preallocated buffer — nothing here
        // allocates, locks, or touches Foundation.
        buffer[7] = UInt8(48 + (signalNumber / 10) % 10)
        buffer[8] = UInt8(48 + signalNumber % 10)
        _ = write(signalMarkerFD, buffer, 10)
    }
    // Restore the default disposition and re-raise so macOS
    // records the crash exactly as it would without us.
    signal(signalNumber, SIG_DFL)
    raise(signalNumber)
}
