import AppKit
import Combine
import Foundation
import NotchDeskCore

/// Universal search + launcher. Local only:
/// - Apps via NSWorkspace, files via NSMetadataQuery (Spotlight),
/// - Notes/tasks/clipboard/snippets/workspaces/recipes/settings
/// from the in-memory services (already loaded, always fresh),
/// - Calculations via a tiny local evaluator (no network).
/// Ranking is the pure Core function; this service owns the sources.
/// There is deliberately NO FTS index. The old
/// `search_index` table was built once and never queried, and
/// nothing kept it fresh as notes/clipboard changed — querying
/// it would have returned stale results, and the Privacy Centre
/// rebuild/delete buttons were dead controls. Search reads the
/// services' in-memory arrays, which are the same data, always
/// current. The empty table remains in the schema for
/// compatibility; nothing writes or reads it.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class SearchService: ObservableObject, @unchecked Sendable {
    struct Result: Identifiable, Sendable {
        var id: String
        var title: String
        var subtitle: String?
        var kind: Kind
        var action: Action
        enum Kind: Sendable, Hashable {
            case app, file, note, clipboard, snippet, command, calculation
            case task, workspace, recipe, setting, calendarEvent
        }
        enum Action: Sendable {
            case launchApp(bundleID: String), openFile(path: String)
            case openNote(id: UUID), pasteClipboard(id: UUID)
            case runCommand(String), copyText(String)
            case openPanel(Panel), restoreWorkspace(id: UUID)
        }
    }

    private var metadataQuery: NSMetadataQuery?
    private var metadataObservers: [NSObjectProtocol] = []
    /// File cache: (display name, path) pairs from Spotlight.
    /// Search filters this cache synchronously; the query stays
    /// live after gathering so new files appear without a
    /// relaunch (the old code stopped the query after
    /// gathering, so files created later never showed).
    private var fileCache: [(name: String, path: String)] = []
    private var fileIndexStarted = false
    private var fileIndexGathered = false
    /// True while Spotlight is still gathering — the panel says
    /// so instead of looking complete.
    @Published private(set) var fileIndexGathering = false
    /// True when more files matched than the cache holds — the
    /// Panel states the limit instead of silently truncating.
    @Published private(set) var fileIndexTruncated = false
    static let fileCacheCap = 5_000
    /// Installed (not just running) apps, cached with a timestamp
    /// so a newly installed app appears without a relaunch
    /// (the cache was built once and never refreshed).
    private var installedAppsCache: [(name: String, bundleID: String)]?
    private var installedAppsCacheDate: Date?
    /// Whether file results are included (from Settings, /13).
    var includeFiles = true
    /// Whether clipboard results are included (from Settings).
    var includeClipboard = true

    /// Kept for call-site compatibility; search reads in-memory
    /// services and Spotlight, never the database.
    init(storage: Storage) { _ = storage }

    /// Starts the Spotlight file index in the background. Safe to
    /// call repeatedly; only the first call starts a query. The
    /// query is NOT stopped after gathering: live updates keep
    /// the cache fresh (new/renamed/deleted files), capped at
    /// 5,000 files with hidden/Library files skipped.
    func startFileIndexing() {
        guard !fileIndexStarted else { return }
        fileIndexStarted = true
        fileIndexGathering = true
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUserHomeScope]
        query.predicate = NSPredicate(format: "%K == %@", NSMetadataItemContentTypeTreeKey, "public.content")
        let finish = NotificationCenter.default.addObserver(
            forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main) { [weak self] _ in
                self?.fileIndexGathered = true
                self?.fileIndexGathering = false
                self?.collectFileResults(from: query)
                // Deliberately not query.stop: live updates
                // keep the cache current.
            }
        let update = NotificationCenter.default.addObserver(
            forName: .NSMetadataQueryDidUpdate, object: query, queue: .main) { [weak self] _ in
                self?.collectFileResults(from: query)
            }
        metadataObservers = [finish, update]
        metadataQuery = query
        _ = query.start()
    }

    private func collectFileResults(from query: NSMetadataQuery) {
        // Reading results while Spotlight mutates them can raise;
        // the documented pattern is disable/enable around reads.
        query.disableUpdates()
        defer { query.enableUpdates() }
        fileIndexTruncated = query.resultCount > Self.fileCacheCap
        var out: [(name: String, path: String)] = []
        out.reserveCapacity(min(query.resultCount, Self.fileCacheCap))
        for i in 0..<min(query.resultCount, Self.fileCacheCap) {
            guard let item = query.result(at: i) as? NSMetadataItem,
                  let path = item.value(forAttribute: NSMetadataItemPathKey) as? String,
                  let name = item.value(forAttribute: NSMetadataItemFSNameKey) as? String,
                  !name.hasPrefix("."),
                  !path.contains("/Library/") else { continue }
            out.append((name: name, path: path))
        }
        if fileIndexGathered {
            // Live update after gathering: replace, so deletions
            // and renames propagate.
            fileCache = out
        } else {
            // Still gathering: partial results must not shrink
            // the cache — merge by path, keep everything
            // seen so far.
            var seen = Set(fileCache.map(\.path))
            for entry in out where seen.insert(entry.path).inserted {
                fileCache.append(entry)
            }
            if fileCache.count > Self.fileCacheCap {
                fileCache = Array(fileCache.prefix(Self.fileCacheCap))
                fileIndexTruncated = true
            }
        }
    }

    /// Installed apps from /Applications, ~/Applications and
    /// /System/Applications (the old code only searched running
    /// apps, so most installed apps were unfindable). Cached; the
    /// cache is refreshed when stale by search itself (the old
    /// code only refreshed it when the panel re-appeared,
    /// so an app installed while the panel stayed open never
    /// appeared in results), and by the panel on appear.
    func installedApps() -> [(name: String, bundleID: String)] {
        if let cached = installedAppsCache { return cached }
        return refreshInstalledApps()
    }

    /// Re-enumerates installed apps only when the cache is older
    /// than `maxAge` (panel-open path: enumeration reads every
    /// app bundle's Info.plist, so it must not run per keystroke
    /// or per open).
    /// The age search treats as stale. Tests set it to 0
    /// so a search always re-enumerates; production keeps the
    /// 300 s default.
    var installedAppsCacheMaxAge: TimeInterval = 300
    func refreshInstalledAppsIfStale(maxAge: TimeInterval = 300) {
        if let date = installedAppsCacheDate, Date().timeIntervalSince(date) < maxAge { return }
        _ = refreshInstalledApps()
    }

    @discardableResult
    func refreshInstalledApps() -> [(name: String, bundleID: String)] {
        var out: [(name: String, bundleID: String)] = []
        var seen = Set<String>()
        let dirs = ["/Applications",
                    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path,
                    "/System/Applications"]
        for dir in dirs {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                let url = URL(fileURLWithPath: dir).appendingPathComponent(entry)
                guard let bundle = Bundle(url: url),
                      let bundleID = bundle.bundleIdentifier,
                      seen.insert(bundleID).inserted else { continue }
                let name = (entry as NSString).deletingPathExtension
                out.append((name: name, bundleID: bundleID))
            }
        }
        installedAppsCache = out
        installedAppsCacheDate = Date()
        return out
    }

    /// Built-in commands: the old `.runCommand` case was dead
    /// code (`break`). These commands are real actions, run from search.
    struct BuiltinCommand: Sendable {
        var id: String
        var title: String
        var subtitle: String
    }
    static let builtinCommands: [BuiltinCommand] = [
        BuiltinCommand(id: "new-note", title: "New note", subtitle: "Command — create a note"),
        BuiltinCommand(id: "start-focus", title: "Start focus session", subtitle: "Command — start the timer"),
        BuiltinCommand(id: "toggle-clipboard-pause", title: "Pause / resume clipboard capture", subtitle: "Command"),
        BuiltinCommand(id: "open-settings", title: "Open Settings", subtitle: "Command"),
        BuiltinCommand(id: "quit", title: "Quit NotchDesk", subtitle: "Command"),
    ]

    /// Settings sections, searchable by name (settings were
    /// absent from universal search). Tapping one opens Settings;
    /// the sections are one scroll apart there.
    static let settingsSections: [String] = [
        "Appearance", "Shortcuts", "Clipboard", "Focus", "Search",
        "File Shelf", "Calendar", "Notifications", "Privacy Centre",
        "Updates", "About",
    ]

    /// Budget: first results in under 150 ms over 10k local
    /// items. The in-memory sources are O(n) with early exits.
    /// Results are ranked GLOBALLY by score (the old code
    /// grouped by kind, so a perfect note match could rank below a weak
    /// app prefix match). Calculation stays first. Per-kind caps
    /// apply AFTER the global sort (capping during
    /// collection kept the first matches in source order and
    /// dropped better matches that came later).
    func search(_ query: String, notes: [Note], clipboard: [ClipboardItem], snippets: [Snippet],
                tasks: [TaskItem] = [], workspaces: [Workspace] = [],
                recipes: [AutomationRecipe] = [],
                events: [CalendarEvent] = []) -> [Result] {
        guard !query.isEmpty else { return [] }
        // The installed-apps cache must refresh when stale
        // here, not only when the panel re-appears — a search
        // performed while the panel stays open (or from any other
        // caller) used a cache that never expired, so a newly
        // installed app never appeared. The guard makes this
        // free per keystroke: it re-enumerates only when the
        // cache is older than `installedAppsCacheMaxAge`.
        refreshInstalledAppsIfStale(maxAge: installedAppsCacheMaxAge)
        startFileIndexing()
        var scored: [(score: Double, order: Int, result: Result)] = []
        var order = 0
        func add(_ score: Double, _ result: Result) {
            guard score > 0 else { return }
            scored.append((score: score, order: order, result: result))
            order += 1
        }

        // Apps: installed + running, de-duplicated by bundle ID.
        var seenAppIDs = Set<String>()
        for app in installedApps() {
            guard seenAppIDs.insert(app.bundleID).inserted else { continue }
            add(SearchRanking.score(query: query, title: app.name),
                Result(id: "app-\(app.bundleID)", title: app.name, subtitle: "Application",
                       kind: .app, action: .launchApp(bundleID: app.bundleID)))
        }
        for app in NSWorkspace.shared.runningApplications.filter({ $0.activationPolicy == .regular }) {
            let bundleID = app.bundleIdentifier ?? ""
            guard !bundleID.isEmpty, seenAppIDs.insert(bundleID).inserted else { continue }
            let name = app.localizedName ?? ""
            add(SearchRanking.score(query: query, title: name),
                Result(id: "app-\(bundleID)", title: name, subtitle: "Application",
                       kind: .app, action: .launchApp(bundleID: bundleID)))
        }

        // Files (Spotlight cache), only when the setting allows it.
        // The cache merges during gathering, so a file
        // deleted mid-gathering can linger until the next full
        // replace — check existence when a match is surfaced
        // (only matches are stat'ed, never the whole cache per
        // keystroke) and drop the stale entry from the cache.
        if includeFiles {
            var stalePaths: [String] = []
            for file in fileCache {
                let score = SearchRanking.score(query: query, title: file.name)
                guard score > 0 else { continue }
                guard FileManager.default.fileExists(atPath: file.path) else {
                    stalePaths.append(file.path)
                    continue
                }
                add(score,
                    Result(id: "file-\(file.path)", title: file.name, subtitle: file.path,
                           kind: .file, action: .openFile(path: file.path)))
            }
            if !stalePaths.isEmpty {
                fileCache.removeAll { stalePaths.contains($0.path) }
            }
        }

        // Notes: title + full body.
        for note in notes {
            add(SearchRanking.score(query: query, title: note.title, subtitle: note.body),
                Result(id: "note-\(note.id)", title: note.title, subtitle: "Note",
                       kind: .note, action: .openNote(id: note.id)))
        }
        // Clipboard: preview + full text (preview-only
        // matching missed anything past 120 characters). The
        // scan is capped at 1,000 characters so a huge copied
        // document cannot blow the per-keystroke budget.
        if includeClipboard {
            for item in clipboard {
                let fullText = item.text.map { String($0.prefix(1_000)) }
                add(SearchRanking.score(query: query, title: item.preview, subtitle: fullText),
                    Result(id: "clip-\(item.id)", title: item.preview, subtitle: "Clipboard",
                           kind: .clipboard, action: .pasteClipboard(id: item.id)))
            }
        }
        // Snippets: title + body + tags (title-only
        // matching missed the snippet you remember by content).
        for snippet in snippets {
            let searchable = String(snippet.body.prefix(1_000))
                + " " + snippet.tags.joined(separator: " ")
            add(SearchRanking.score(query: query, title: snippet.title, subtitle: searchable),
                Result(id: "snip-\(snippet.id)", title: snippet.title, subtitle: "Snippet",
                       kind: .snippet, action: .copyText(snippet.body)))
        }
        // Tasks: open tasks only — completed history is
        // not a launcher target. task notes are searched
        // too — a task remembered by its notes was unfindable.
        for task in tasks where !task.isCompleted {
            let subtitle = task.isOverdue ? "Task · overdue" : "Task"
            add(SearchRanking.score(query: query, title: task.title, subtitle: task.notes),
                Result(id: "task-\(task.id)", title: task.title, subtitle: subtitle,
                       kind: .task, action: .openPanel(.tasks)))
        }
        // Workspaces: Enter restores, same as the
        // workspace hotkey.
        for workspace in workspaces {
            add(SearchRanking.score(query: query, title: workspace.name),
                Result(id: "ws-\(workspace.id)", title: workspace.name, subtitle: "Workspace — restore",
                       kind: .workspace, action: .restoreWorkspace(id: workspace.id)))
        }
        // Automation recipes: opens the Automation panel —
        // running a recipe (possibly destructive) stays a
        // deliberate tap there, never a search Enter.
        for recipe in recipes {
            add(SearchRanking.score(query: query, title: recipe.name),
                Result(id: "recipe-\(recipe.id)", title: recipe.name, subtitle: "Automation recipe",
                       kind: .recipe, action: .openPanel(.automation)))
        }
        // Calendar events: title + location + calendar
        // name. Enter opens the Calendar panel — joining a
        // meeting stays a deliberate tap there, never a
        // Search Enter (same rule as recipes).
        for event in events {
            let searchable = [event.location, event.calendarTitle]
                .compactMap { $0 }.joined(separator: " ")
            let when = event.isAllDay
                ? event.startDate.formatted(date: .abbreviated, time: .omitted)
                : event.startDate.formatted(date: .abbreviated, time: .shortened)
            add(SearchRanking.score(query: query, title: event.title, subtitle: searchable),
                Result(id: "event-\(event.id)", title: event.title,
                       subtitle: "Calendar · \(when)",
                       kind: .calendarEvent, action: .openPanel(.calendar)))
        }
        // Settings sections.
        for section in Self.settingsSections {
            add(SearchRanking.score(query: query, title: section),
                Result(id: "setting-\(section)", title: "Settings — \(section)", subtitle: "Settings",
                       kind: .setting, action: .openPanel(.settings)))
        }

        // Commands: match on title ("new note", "start focus", …). A query
        // starting with ">" searches commands only. commands
        // used to need score >= 60 while every other kind needed
        // only > 0 — a fuzzy command match scoring 40–55 never
        // surfaced, so "strt foc" found nothing. Same bar as
        // every other kind now.
        let commandQuery = query.hasPrefix(">") ? String(query.dropFirst()).trimmingCharacters(in: .whitespaces) : query
        for command in Self.builtinCommands {
            let score = SearchRanking.score(query: commandQuery, title: command.title)
            if score > 0 {
                add(score, Result(id: "cmd-\(command.id)", title: command.title, subtitle: command.subtitle,
                                  kind: .command, action: .runCommand(command.id)))
            }
        }

        // Global sort first, per-kind caps after: apps and
        // files 8, everything else 5, so one kind cannot flood
        // the list but the best matches always survive.
        var kindCounts: [Result.Kind: Int] = [:]
        var results: [Result] = []
        for entry in scored.sorted(by: { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.order < b.order
        }) {
            let cap = (entry.result.kind == .app || entry.result.kind == .file) ? 8 : 5
            let count = kindCounts[entry.result.kind, default: 0]
            guard count < cap else { continue }
            kindCounts[entry.result.kind] = count + 1
            results.append(entry.result)
        }
        // Calculation: "12*34", "100/4", "2+2" — local only.
        // The title shows "= 408" but the copy action copies
        // just "408": pasting "= 408" into a document
        // or a spreadsheet cell is never what the user wants.
        if let calc = evaluateCalculation(query) {
            results.insert(Result(id: "calc", title: "= \(calc)", subtitle: "Calculation", kind: .calculation,
                                  action: .copyText(calc)), at: 0)
        }
        return results
    }

    /// Tiny arithmetic evaluator (+ - * / and parentheses). Hand-rolled
    /// recursive descent — deliberately NOT NSExpression, whose format
    /// parser raises an Objective-C exception on malformed input that Swift
    /// cannot catch. Only digits, spaces and + - * /. are accepted;
    /// anything else returns nil, so there is no injection surface.
    func evaluateCalculation(_ query: String) -> String? {
        let allowed = CharacterSet(charactersIn: "0123456789+-*/(). ")
        guard !query.isEmpty, query.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              query.contains(where: { "+-*/".contains($0) }) else { return nil }
        var parser = CalcParser(query)
        guard let value = parser.parse(), parser.atEnd else { return nil }
        let formatter = NumberFormatter()
        formatter.maximumFractionDigits = 6
        formatter.numberStyle = .decimal
        // Pin the locale — the old code used the user's
        // locale, so on a German system 1/3 copied as
        // "0,333333" and pasted into a spreadsheet as text (or
        // as 333333). A calculator result is a plain number.
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // The plain number, no "= " prefix — the caller
        // displays "= 408" and copies "408".
        return formatter.string(from: NSNumber(value: value))
    }

    /// Recursive-descent parser for the calculator. `nil` = syntax error.
    private struct CalcParser {
        var chars: [Character]
        var index = 0
        init(_ text: String) { chars = Array(text) }
        var atEnd: Bool {
            mutating get {
                skipSpaces()
                return index >= chars.count
            }
        }
        mutating func parse() -> Double? {
            guard let value = parseExpression() else { return nil }
            skipSpaces()
            return index == chars.count ? value : nil
        }
        mutating func parseExpression() -> Double? {
            guard var value = parseTerm() else { return nil }
            while true {
                skipSpaces()
                guard index < chars.count, chars[index] == "+" || chars[index] == "-" else { break }
                let op = chars[index]; index += 1
                guard let rhs = parseTerm() else { return nil }
                value = op == "+" ? value + rhs : value - rhs
            }
            return value
        }
        mutating func parseTerm() -> Double? {
            guard var value = parseFactor() else { return nil }
            while true {
                skipSpaces()
                guard index < chars.count, chars[index] == "*" || chars[index] == "/" else { break }
                let op = chars[index]; index += 1
                guard let rhs = parseFactor(), rhs != 0 || op == "*" else { return nil }
                value = op == "*" ? value * rhs : value / rhs
            }
            return value
        }
        mutating func parseFactor() -> Double? {
            skipSpaces()
            guard index < chars.count else { return nil }
            if chars[index] == "(" {
                index += 1
                guard let value = parseExpression() else { return nil }
                skipSpaces()
                guard index < chars.count, chars[index] == ")" else { return nil }
                index += 1
                return value
            }
            if chars[index] == "-" {
                index += 1
                guard let value = parseFactor() else { return nil }
                return -value
            }
            var text = ""
            while index < chars.count, chars[index].isNumber || chars[index] == "." {
                text.append(chars[index]); index += 1
            }
            return Double(text)
        }
        mutating func skipSpaces() {
            while index < chars.count, chars[index] == " " { index += 1 }
        }
    }

    /// Performs a search result. Takes the AppState (not just the clipboard
    /// service) because commands act on notes, timer, settings and the app
    /// itself. Returns false when the action could not be done —
    /// auto-paste denied, app/file not found, whitespace-only
    /// copy — and callers must show that state plainly (
    /// the old code returned true for failed opens).
    @discardableResult
    func perform(_ result: Result, appState: AppState) -> Bool {
        switch result.action {
        case .launchApp(let bundleID):
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                return false
            }
            // The old code used the no-completion
            // openApplication and returned true unconditionally —
            // A launch that failed still reported success. The
            // synchronous open reports whether the launch was
            // accepted, the same standard.openFile already uses.
            return NSWorkspace.shared.open(url)
        case .openFile(let path):
            return NSWorkspace.shared.open(URL(fileURLWithPath: path))
        case .openNote(let id):
            // The old code returned true with "handled by the
            // view", but the view only switched panels — the picked note
            // was never selected. The ID now travels via
            // AppState.pendingNoteID, which NotesPanelView consumes on
            // appear / change; the view still switches the panel.
            appState.pendingNoteID = id
            return true
        case .pasteClipboard(let id):
            if let item = appState.clipboard.items.first(where: { $0.id == id }) {
                appState.clipboard.copy(item)
                return PasteService.pasteIntoFrontmostApp()
            }
            return false
        case .runCommand(let id):
            // An unknown command id used to run the default
            // branch (nothing) and still return true. The return
            // now says whether a command actually ran.
            return runBuiltinCommand(id, appState: appState)
        case .copyText(let text):
            // Guard, same as snippet Expand/Copy: a
            // whitespace-only body must never clear the user's
            // pasteboard (search bypassed the guard).
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            return true
        case .openPanel(let panel):
            appState.activePanel = panel
            return true
        case .restoreWorkspace(let id):
            // The old code returned true even when the
            // workspace no longer existed (the hotkey path silently
            // ignores a missing workspace). Check first, so the
            // caller can say the workspace is gone instead of
            // claiming it was restored.
            guard appState.workspaces.workspace(withID: id) != nil else { return false }
            appState.restoreWorkspaceFromHotkey(id)
            return true
        }
    }

    /// Runs a built-in command. Returns false for an unknown id —
    /// the caller must not report success for a command that
    /// never ran.
    private func runBuiltinCommand(_ id: String, appState: AppState) -> Bool {
        switch id {
        case "new-note":
            // Select the created note (pendingNoteID, the
            // path) — the old code discarded it and the
            // user landed on whatever note was selected before.
            let note = appState.notes.create()
            appState.pendingNoteID = note.id
            appState.activePanel = .notes
            return true
        case "start-focus":
            appState.timer.startWork()
            appState.activePanel = .timer
            return true
        case "toggle-clipboard-pause":
            appState.settings.clipboardCapturePaused.toggle()
            appState.settings.save()
            appState.clipboard.setPaused(appState.settings.clipboardCapturePaused)
            return true
        case "open-settings":
            appState.activePanel = .settings
            return true
        case "quit":
            // Ask first — a search command is one Enter
            // from an accidental quit. The panel dialog (bound
            // to showQuitConfirm in NotchPanelView) does the
            // terminating; menu-bar ⌘Q stays immediate.
            appState.showQuitConfirm = true
            return true
        default:
            return false
        }
    }
}
