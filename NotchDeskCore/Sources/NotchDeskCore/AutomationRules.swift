import Foundation

/// Automation rules — pure Foundation-only logic, testable on
/// linux. The app service (AutomationService) owns persistence, the run
/// history and the wiring to Notes/Tasks/Timer/Clipboard/Workspaces;
/// this file only decides WHAT a trigger means, WHETHER it matches an
/// event, and WHETHER a recipe is valid. Nothing here touches AppKit,
/// SQLite or the network.
/// Triggers are deliberately small and honest about what macOS allows:
/// - "Mute notifications" is NOT an action. Spec: there is no
/// sanctioned API for global Focus state or notification interception,
/// so no recipe can promise it. The closest honest action is
/// `.notify`, which writes to the in-app centre (table).
/// - There is no live keystroke trigger. Watching typing in other apps
/// needs Input Monitoring + a CGEvent tap (: not in v1), the
/// same reason expansion is panel-based, not live.
/// - Time triggers fire from a 60-second poll (AutomationService),
/// with a 5-minute grace window so a timer that fires late still
/// runs the recipe once that day, never twice.
public enum AutomationRules {

    // MARK: - Triggers

    public enum Trigger: Equatable, Sendable {
        /// Manual only — never fires on its own.
        case manual
        /// Daily at hour:minute; weekdays nil = every day, otherwise
        /// 1 = Sunday … 7 = Saturday (Calendar weekday numbers).
        case timeOfDay(hour: Int, minute: Int, weekdays: [Int]?)
        case focusStarted
        case focusEnded
        /// WorkspaceID nil = any workspace becomes active.
        case workspaceSwitched(workspaceID: UUID?)
        case appLaunched(bundleID: String)
        /// The copied text contains this text (case-insensitive).
        case clipboardContains(text: String)

        public var displayName: String {
            switch self {
            case .manual:
                return "Run manually"
            case .timeOfDay(let hour, let minute, let weekdays):
                let time = String(format: "%02d:%02d", hour, minute)
                guard let weekdays, !weekdays.isEmpty else { return "Daily at \(time)" }
                let names = weekdays.sorted().map { AutomationRules.weekdayName($0) }
                return "\(names.joined(separator: ", ")) at \(time)"
            case .focusStarted:
                return "When focus starts"
            case .focusEnded:
                return "When focus ends"
            case .workspaceSwitched(let id):
                return id == nil ? "When any workspace becomes active" : "When a workspace becomes active"
            case .appLaunched(let bundleID):
                return "When \(bundleID) launches"
            case .clipboardContains(let text):
                return "When copied text contains “\(text)”"
            }
        }
    }

    // MARK: - Actions

    public enum Action: Equatable, Sendable {
        case openWorkspace(workspaceID: UUID)
        case startFocus
        case createNote(text: String)
        case createTask(title: String)
        case openApp(bundleID: String)
        case pauseClipboard
        case resumeClipboard
        case notify(title: String, body: String)
        /// Destructive: trashes every unpinned clipboard item (pinned
        /// items are kept — ClipboardService.clearAll). Needs
        /// confirmation before any run.
        case clearClipboard
        /// Destructive: terminates a running app. Needs confirmation
        /// before any run.
        case quitApp(bundleID: String)

        /// True for actions that delete data or kill an app. A recipe
        /// containing one never runs on a trigger without confirmation:
        /// The service records a cancelled run and says so, instead of
        /// running it or silently skipping it.
        public var isDestructive: Bool {
            switch self {
            case .clearClipboard, .quitApp: return true
            default: return false
            }
        }

        public var displayName: String {
            switch self {
            case .openWorkspace: return "Open a workspace"
            case .startFocus: return "Start a focus session"
            case .createNote(let text): return "Create a note “\(String(text.prefix(40)))”"
            case .createTask(let title): return "Create a task “\(String(title.prefix(40)))”"
            case .openApp(let bundleID): return "Open \(bundleID)"
            case .pauseClipboard: return "Pause clipboard capture"
            case .resumeClipboard: return "Resume clipboard capture"
            case .notify(let title, _): return "Show a notification “\(String(title.prefix(40)))”"
            case .clearClipboard: return "Clear unpinned clipboard items"
            case .quitApp(let bundleID): return "Quit \(bundleID)"
            }
        }
    }

    /// What one action did. The service records the message in the run
    /// history, so a run never claims success it did not have.
    public enum ActionOutcome: Equatable, Sendable {
        case succeeded(String)
        case failed(String)
        public var message: String {
            switch self { case .succeeded(let m), .failed(let m): return m }
        }
        public var isSuccess: Bool {
            if case .succeeded = self { return true }
            return false
        }
    }

    // MARK: - Events (what the app can actually observe)

    /// An event the app observed. Time is not an event: time triggers
    /// are polled (see matchesTime), because there is no "it is 09:30"
    /// Notification to subscribe to.
    public enum Event: Equatable, Sendable {
        case focusStarted
        case focusEnded
        case workspaceSwitched(workspaceID: UUID)
        case appLaunched(bundleID: String)
        case clipboardCopied(text: String)
    }

    // MARK: - Matching

    /// true when this trigger fires on this event. `.manual` never
    /// matches an event — it is the manual-only trigger. A recipe
    /// fires once per event even if several of its triggers match
    /// (the service checks `contains`, not per-trigger).
    public static func matches(_ trigger: Trigger, event: Event) -> Bool {
        switch (trigger, event) {
        case (.manual, _):
            return false
        case (.focusStarted, .focusStarted), (.focusEnded, .focusEnded):
            return true
        case (.workspaceSwitched(let wanted), .workspaceSwitched(let id)):
            return wanted == nil || wanted == id
        case (.appLaunched(let wanted), .appLaunched(let id)):
            // A saved bundle ID with a stray space ("…Safari ")
            // Never equalled the launched app's id. Trim at match
            // time too, so rows saved before the save-time
            // normaliser still fire.
            return wanted.trimmingCharacters(in: .whitespacesAndNewlines) == id
        case (.clipboardContains(let needle), .clipboardCopied(let text)):
            let clean = needle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return false }
            return text.localizedCaseInsensitiveContains(clean)
        default:
            return false
        }
    }

    /// True when a time trigger fires at this moment. The service polls
    /// about once a minute, so the trigger has a 5-minute grace window:
    /// A poll that lands 1–4 minutes late still fires the recipe once
    /// that day (the service's per-day fired guard stops a second
    /// firing); a poll 5+ minutes late does not fire, so a recipe is
    /// never run long after its time without the user knowing.
    public static func matchesTime(_ trigger: Trigger, at date: Date = Date(),
                                   calendar: Calendar = .current) -> Bool {
        guard case .timeOfDay(let hour, let minute, let weekdays) = trigger else { return false }
        // Compare against the absolute trigger time today, not against
        // the hour/minute fields separately: a minute-only comparison
        // loses the grace window across an hour boundary (a 09:59
        // trigger polled at 10:01 would never fire). A trigger time
        // that cannot be constructed today (DST gap) never fires.
        guard let triggerDate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: date) else {
            return false
        }
        let delta = date.timeIntervalSince(triggerDate)
        guard delta >= 0, delta < 5 * 60 else { return false }
        guard let weekdays, !weekdays.isEmpty else { return true }
        guard let weekday = calendar.dateComponents([.weekday], from: date).weekday else { return false }
        return weekdays.contains(weekday)
    }

    /// The date a time trigger fires on a given day (nil for non-time
    /// triggers, or a time that cannot be constructed that day, e.g.
    /// A DST gap). The service uses it for the sleep/midnight
    /// catch-up: a trigger's date yesterday is not the same
    /// calculation as its date today.
    public static func triggerDate(_ trigger: Trigger, on day: Date,
                                   calendar: Calendar = .current) -> Date? {
        guard case .timeOfDay(let hour, let minute, _) = trigger else { return nil }
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)
    }

    /// True when the trigger's weekday list allows the given day
    /// (nil / empty = every day). Checked against the trigger's own
    /// day, not the poll day — a 23:59 Monday trigger caught up at
    /// 00:01 Tuesday is still a Monday trigger.
    public static func allowsWeekday(_ trigger: Trigger, on day: Date,
                                     calendar: Calendar = .current) -> Bool {
        guard case .timeOfDay(_, _, let weekdays) = trigger else { return false }
        guard let weekdays, !weekdays.isEmpty else { return true }
        guard let weekday = calendar.dateComponents([.weekday], from: day).weekday else { return false }
        return weekdays.contains(weekday)
    }

    // MARK: - Validation

    /// the first problem with a recipe, in plain user-facing language,
    /// or nil when the recipe is valid. The panel shows this message
    /// and disables Save while it is non-nil; the service rejects with
    /// the same message, so a recipe can never be saved invalid
    /// through any path.
    public static func validate(name: String, triggers: [Trigger], actions: [Action]) -> String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "A recipe needs a name."
        }
        if triggers.isEmpty { return "Add at least one trigger." }
        if actions.isEmpty { return "Add at least one action." }
        for trigger in triggers {
            switch trigger {
            case .timeOfDay(let hour, let minute, let weekdays):
                guard (0...23).contains(hour), (0...59).contains(minute) else {
                    return "A time trigger needs an hour from 0 to 23 and minutes from 0 to 59."
                }
                if let weekdays, weekdays.contains(where: { !(1...7).contains($0) }) {
                    return "Weekdays must be 1 (Sunday) to 7 (Saturday)."
                }
            case .clipboardContains(let text):
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "A clipboard trigger needs text to look for."
                }
            case .appLaunched(let bundleID):
                if bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "An app trigger needs an app (bundle ID)."
                }
            default:
                break
            }
        }
        for action in actions {
            switch action {
            case .createNote(let text):
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "A note action needs some text."
                }
            case .createTask(let title):
                if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "A task action needs a title."
                }
            case .openApp(let bundleID), .quitApp(let bundleID):
                if bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "An app action needs an app (bundle ID)."
                }
            case .notify(let title, _):
                if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "A notification action needs a title."
                }
            default:
                break
            }
        }
        return nil
    }

    // MARK: - Recipe templates

    /// A starter recipe from the library. A template is only a
    /// prefilled editor: the user can change anything before
    /// saving, and the template itself must always pass
    /// `validate` — a template that cannot be saved as-is is a
    /// broken template, so `testAllTemplatesAreValid` pins it.
    /// Templates use only static triggers and actions: nothing
    /// here needs a workspace, an app or a clipboard value the
    /// template cannot know.
    public struct RecipeTemplate: Equatable, Sendable {
        /// Stable identifier (never shown; survives renames).
        public let id: String
        public let name: String
        public let description: String
        public let triggers: [Trigger]
        public let actions: [Action]
        public init(id: String, name: String, description: String,
                    triggers: [Trigger], actions: [Action]) {
            self.id = id
            self.name = name
            self.description = description
            self.triggers = triggers
            self.actions = actions
        }
    }

    /// The recipe library (recipes come "from a recipe
    /// library", not only from a blank editor). Weekdays are
    /// Calendar numbers, 1 = Sunday … 7 = Saturday, so [2,3,4,5,6]
    /// is Monday–Friday.
    public static let templates: [RecipeTemplate] = [
        RecipeTemplate(
            id: "morning-focus",
            name: "Morning focus",
            description: "Start a focus session at 9:00 on weekdays.",
            triggers: [.timeOfDay(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6])],
            actions: [.startFocus]),
        RecipeTemplate(
            id: "wrap-up",
            name: "Wrap up the day",
            description: "A reminder at 5:30 pm on weekdays to close the day.",
            triggers: [.timeOfDay(hour: 17, minute: 30, weekdays: [2, 3, 4, 5, 6])],
            actions: [.notify(title: "Time to wrap up",
                              body: "Write tomorrow's top three in Notes, then stop.")]),
        RecipeTemplate(
            id: "break-reminder",
            name: "Break reminder",
            description: "When a focus session ends, remind yourself to rest.",
            triggers: [.focusEnded],
            actions: [.notify(title: "Focus session done",
                              body: "Stretch, drink some water — your next session starts when you're ready.")]),
        RecipeTemplate(
            id: "pause-clipboard-night",
            name: "Pause clipboard at night",
            description: "Stop capturing the clipboard at 10:00 pm every day.",
            triggers: [.timeOfDay(hour: 22, minute: 0, weekdays: nil)],
            actions: [.pauseClipboard]),
        RecipeTemplate(
            id: "resume-clipboard-morning",
            name: "Resume clipboard in the morning",
            description: "Start capturing the clipboard again at 7:00 am every day.",
            triggers: [.timeOfDay(hour: 7, minute: 0, weekdays: nil)],
            actions: [.resumeClipboard]),
    ]

    /// Trims the free-text parts of triggers (clipboard needle,
    /// app bundle ID) — a trailing space typed in the editor used
    /// to save a trigger that could never fire. Called by
    /// the service on create/update, so every save path stores
    /// clean values; matches trims too, so rows saved before
    /// this fix still fire.
    public static func normalisedTriggers(_ triggers: [Trigger]) -> [Trigger] {
        triggers.map { trigger in
            switch trigger {
            case .clipboardContains(let text):
                return .clipboardContains(text: text.trimmingCharacters(in: .whitespacesAndNewlines))
            case .appLaunched(let bundleID):
                return .appLaunched(bundleID: bundleID.trimmingCharacters(in: .whitespacesAndNewlines))
            default:
                return trigger
            }
        }
    }

    public static func weekdayName(_ weekday: Int) -> String {
        // Calendar.shortWeekdaySymbols is Sunday-first: index 0 is
        // Sunday (weekday 1). A stored weekday outside 1...7 is
        // invalid data (validate rejects it); show the number rather
        // than crashing on the index.
        // Pinned to en_US_POSIX, not Calendar.current — the
        // display name must be the same on every Mac (and the
        // test pins English names). A locale-dependent name would
        // show "lun." on a French system while the test — and any
        // saved display string — says "Mon".
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        let symbols = calendar.shortWeekdaySymbols
        guard (1...7).contains(weekday), weekday - 1 < symbols.count else { return "\(weekday)" }
        return symbols[weekday - 1]
    }
}

// MARK: - Codable (manual: Swift does not synthesise Codable for enums
// with associated values, so a synthesised AutomationRecipe Codable
// would not compile without these. Unknown kinds fail decoding rather
// than silently becoming a different trigger/action — the service
// drops such a row from memory and counts it as corrupt, instead of
// running a recipe it cannot understand.)

extension AutomationRules.Trigger: Codable {
    private enum Kind: String, Codable {
        case manual, timeOfDay, focusStarted, focusEnded
        case workspaceSwitched, appLaunched, clipboardContains
    }

    private enum CodingKeys: String, CodingKey {
        case kind, hour, minute, weekdays, workspaceID, bundleID, text
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .manual:
            self = .manual
        case .timeOfDay:
            self = .timeOfDay(hour: try c.decode(Int.self, forKey: .hour),
                              minute: try c.decode(Int.self, forKey: .minute),
                              weekdays: try c.decodeIfPresent([Int].self, forKey: .weekdays))
        case .focusStarted:
            self = .focusStarted
        case .focusEnded:
            self = .focusEnded
        case .workspaceSwitched:
            self = .workspaceSwitched(workspaceID: try c.decodeIfPresent(UUID.self, forKey: .workspaceID))
        case .appLaunched:
            self = .appLaunched(bundleID: try c.decode(String.self, forKey: .bundleID))
        case .clipboardContains:
            self = .clipboardContains(text: try c.decode(String.self, forKey: .text))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .manual:
            try c.encode(Kind.manual, forKey: .kind)
        case .timeOfDay(let hour, let minute, let weekdays):
            try c.encode(Kind.timeOfDay, forKey: .kind)
            try c.encode(hour, forKey: .hour)
            try c.encode(minute, forKey: .minute)
            try c.encodeIfPresent(weekdays, forKey: .weekdays)
        case .focusStarted:
            try c.encode(Kind.focusStarted, forKey: .kind)
        case .focusEnded:
            try c.encode(Kind.focusEnded, forKey: .kind)
        case .workspaceSwitched(let id):
            try c.encode(Kind.workspaceSwitched, forKey: .kind)
            try c.encodeIfPresent(id, forKey: .workspaceID)
        case .appLaunched(let bundleID):
            try c.encode(Kind.appLaunched, forKey: .kind)
            try c.encode(bundleID, forKey: .bundleID)
        case .clipboardContains(let text):
            try c.encode(Kind.clipboardContains, forKey: .kind)
            try c.encode(text, forKey: .text)
        }
    }
}

extension AutomationRules.Action: Codable {
    private enum Kind: String, Codable {
        case openWorkspace, startFocus, createNote, createTask, openApp
        case pauseClipboard, resumeClipboard, notify, clearClipboard, quitApp
    }

    private enum CodingKeys: String, CodingKey {
        case kind, workspaceID, text, title, bundleID, body
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .openWorkspace:
            self = .openWorkspace(workspaceID: try c.decode(UUID.self, forKey: .workspaceID))
        case .startFocus:
            self = .startFocus
        case .createNote:
            self = .createNote(text: try c.decode(String.self, forKey: .text))
        case .createTask:
            self = .createTask(title: try c.decode(String.self, forKey: .title))
        case .openApp:
            self = .openApp(bundleID: try c.decode(String.self, forKey: .bundleID))
        case .pauseClipboard:
            self = .pauseClipboard
        case .resumeClipboard:
            self = .resumeClipboard
        case .notify:
            self = .notify(title: try c.decode(String.self, forKey: .title),
                           body: try c.decodeIfPresent(String.self, forKey: .body) ?? "")
        case .clearClipboard:
            self = .clearClipboard
        case .quitApp:
            self = .quitApp(bundleID: try c.decode(String.self, forKey: .bundleID))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .openWorkspace(let id):
            try c.encode(Kind.openWorkspace, forKey: .kind)
            try c.encode(id, forKey: .workspaceID)
        case .startFocus:
            try c.encode(Kind.startFocus, forKey: .kind)
        case .createNote(let text):
            try c.encode(Kind.createNote, forKey: .kind)
            try c.encode(text, forKey: .text)
        case .createTask(let title):
            try c.encode(Kind.createTask, forKey: .kind)
            try c.encode(title, forKey: .title)
        case .openApp(let bundleID):
            try c.encode(Kind.openApp, forKey: .kind)
            try c.encode(bundleID, forKey: .bundleID)
        case .pauseClipboard:
            try c.encode(Kind.pauseClipboard, forKey: .kind)
        case .resumeClipboard:
            try c.encode(Kind.resumeClipboard, forKey: .kind)
        case .notify(let title, let body):
            try c.encode(Kind.notify, forKey: .kind)
            try c.encode(title, forKey: .title)
            try c.encode(body, forKey: .body)
        case .clearClipboard:
            try c.encode(Kind.clearClipboard, forKey: .kind)
        case .quitApp(let bundleID):
            try c.encode(Kind.quitApp, forKey: .kind)
            try c.encode(bundleID, forKey: .bundleID)
        }
    }
}
