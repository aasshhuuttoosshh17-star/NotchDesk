import Foundation
import NotchDeskCore

// MARK: - Models (P0). All Codable, all local-first, all
// identifiable for SwiftUI lists. IDs are UUIDs; nothing here leaves
// the device in v1 — there is no sync.

public struct ClipboardItem: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var text: String?
    public var kind: Kind
    public var createdAt: Date
    public var pinned: Bool
    public var sourceApp: String?
    public var imageData: Data?
    public var fileURLs: [String]

    public enum Kind: String, Codable, Sendable { case text, image, file, unknown }

    public init(id: UUID = UUID(), text: String? = nil, kind: Kind = .text,
                createdAt: Date = Date(), pinned: Bool = false,
                sourceApp: String? = nil, imageData: Data? = nil, fileURLs: [String] = []) {
        self.id = id; self.text = text; self.kind = kind; self.createdAt = createdAt
        self.pinned = pinned; self.sourceApp = sourceApp; self.imageData = imageData
        self.fileURLs = fileURLs
    }

    public var preview: String {
        guard let text else { return kind == .image ? "Image" : "File" }
        return String(text.prefix(120))
    }
}

public struct Note: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var body: String
    public var createdAt: Date
    public var updatedAt: Date
    public var pinned: Bool
    public var tags: [String]
    public var trashedAt: Date?

    public var title: String { NoteParsing.title(of: body) }

    public init(id: UUID = UUID(), body: String = "", createdAt: Date = Date(),
                updatedAt: Date = Date(), pinned: Bool = false, tags: [String] = [], trashedAt: Date? = nil) {
        self.id = id; self.body = body; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.pinned = pinned; self.tags = tags; self.trashedAt = trashedAt
    }
}

public struct TaskItem: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var notes: String?
    public var dueAt: Date?
    public var isCompleted: Bool
    public var completedAt: Date?
    public var createdAt: Date
    public var recurrence: Recurrence
    public var sourceNoteID: UUID?
    /// Set when the task is moved to trash (30-day
    /// restorable trash, like notes/clipboard). Nil = live.
    /// Defaulted so pre-v6 JSON shapes still decode.
    public var trashedAt: Date? = nil

    public enum Recurrence: String, Codable, Sendable { case none, daily, weekly, monthly }

    public var isOverdue: Bool {
        guard !isCompleted, let due = dueAt else { return false }
        return due < Date()
    }
}

public struct FocusSession: Identifiable, Codable, Sendable {
    public var id: UUID
    public var startedAt: Date
    public var endedAt: Date?
    public var kind: Kind
    public var completed: Bool
    public enum Kind: String, Codable, Sendable { case work, shortBreak, longBreak }
}

public struct Workspace: Identifiable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var appBundleIDs: [String]
    public var folders: [String]
    public var noteIDs: [UUID]
    public var gitRepoPath: String?
    public var gitBranch: String?
    public var createdAt: Date
    public var lastUsedAt: Date?

    /// Free-text project context: what this workspace is
    /// for, in the user's own words. Shown on the workspace row.
    public var contextNote: String?
    /// Git status summary captured when the workspace was saved, e.g.
    /// "On main · Clean" (GitStatus.summary). A snapshot, not live
    /// state — nil means never captured or no longer readable.
    public var gitStatus: String?
    /// Per-workspace restore shortcut ("separate
    /// shortcuts"), stored as the encoded string ("option+shift:1").
    /// The parsed form is the computed `shortcut` below.
    public var shortcutEncoded: String?
    /// Dashboard widgets this workspace shows, as WorkspaceWidget
    /// raw values. This is a SET (which widgets), not an order:
    /// `canonicalWidgetIDs` re-imposes `WorkspaceWidget.all`
    /// Order on every save, and the dashboard renders its
    /// sections in that fixed order. A user-chosen display order
    /// is not honoured — that is customisation scope, and
    /// the old comment claiming "in display order" was wrong
    ///. Empty on load means "all" (older rows were
    /// migrated with '[]').
    public var widgetIDs: [String]
    /// True for the three seeded workspaces (College / Programming /
    /// personal). Built-ins can be edited but never deleted, and do
    public var isBuiltIn: Bool
    public var updatedAt: Date
    /// Captured window frames per app bundle ID (advanced restore,
    /// pro): the frontmost window's frame per app at save time.
    /// Empty when Accessibility was denied at capture, or when the
    /// workspace has no apps — restore then degrades to basic.
    public var windowLayout: [String: WindowFrame]

    /// The per-workspace shortcut, parsed from `shortcutEncoded`.
    /// A stored string that fails to parse is "no shortcut", never a
    /// wrong shortcut.
    public var shortcut: HotkeyConflict.Shortcut? {
        get { shortcutEncoded.flatMap(HotkeyConflict.Shortcut.init(encoded:)) }
        set { shortcutEncoded = newValue?.encoded }
    }

    public init(id: UUID = UUID(), name: String, appBundleIDs: [String] = [],
                folders: [String] = [], noteIDs: [UUID] = [], gitRepoPath: String? = nil,
                gitBranch: String? = nil, createdAt: Date = Date(), lastUsedAt: Date? = nil,
                contextNote: String? = nil, gitStatus: String? = nil,
                shortcut: HotkeyConflict.Shortcut? = nil,
                widgetIDs: [String] = WorkspaceWidget.all.map(\.rawValue),
                isBuiltIn: Bool = false, updatedAt: Date? = nil,
                windowLayout: [String: WindowFrame] = [:]) {
        self.id = id; self.name = name; self.appBundleIDs = appBundleIDs; self.folders = folders
        self.noteIDs = noteIDs; self.gitRepoPath = gitRepoPath; self.gitBranch = gitBranch
        self.createdAt = createdAt; self.lastUsedAt = lastUsedAt
        self.contextNote = contextNote; self.gitStatus = gitStatus
        self.shortcutEncoded = shortcut?.encoded
        self.widgetIDs = widgetIDs; self.isBuiltIn = isBuiltIn
        self.updatedAt = updatedAt ?? createdAt
        self.windowLayout = windowLayout
    }
}

extension Workspace {
    /// Backward-compatible decoding: workspaces written before F15
    /// have no contextNote/gitStatus/shortcutEncoded/widgetIDs/
    /// isBuiltIn/updatedAt/windowLayout keys. The synthesised decoder
    /// would fail on those rows, so missing keys fall back to the
    /// pre-values instead of dropping the workspace (same pattern
    /// as Snippet above).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        appBundleIDs = try c.decodeIfPresent([String].self, forKey: .appBundleIDs) ?? []
        folders = try c.decodeIfPresent([String].self, forKey: .folders) ?? []
        noteIDs = try c.decodeIfPresent([UUID].self, forKey: .noteIDs) ?? []
        gitRepoPath = try c.decodeIfPresent(String.self, forKey: .gitRepoPath)
        gitBranch = try c.decodeIfPresent(String.self, forKey: .gitBranch)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        contextNote = try c.decodeIfPresent(String.self, forKey: .contextNote)
        gitStatus = try c.decodeIfPresent(String.self, forKey: .gitStatus)
        shortcutEncoded = try c.decodeIfPresent(String.self, forKey: .shortcutEncoded)
        widgetIDs = try c.decodeIfPresent([String].self, forKey: .widgetIDs) ?? WorkspaceWidget.all.map(\.rawValue)
        isBuiltIn = try c.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        windowLayout = try c.decodeIfPresent([String: WindowFrame].self, forKey: .windowLayout) ?? [:]
    }
}

public struct Snippet: Identifiable, Codable, Sendable {
    public var id: UUID
    public var title: String
    public var body: String
    public var language: String?
    public var tags: [String]
    public var createdAt: Date
    /// Expansion trigger: typing it and
    /// pressing Expand pastes the body. Nil = no trigger. Unique
    /// across snippets (case-insensitive); the service enforces it.
    public var trigger: String?
    /// Organisation folder: a plain name, nil = Unfiled.
    /// Folders are just this string; renaming one renames it on all
    /// its snippets (SnippetsService.renameFolder).
    public var folder: String?
    public var updatedAt: Date
    public var lastUsedAt: Date?
    public var useCount: Int

    public init(id: UUID = UUID(), title: String, body: String, language: String? = nil,
                tags: [String] = [], createdAt: Date = Date(), trigger: String? = nil,
                folder: String? = nil, updatedAt: Date? = nil, lastUsedAt: Date? = nil,
                useCount: Int = 0) {
        self.id = id; self.title = title; self.body = body; self.language = language
        self.tags = tags; self.createdAt = createdAt; self.trigger = trigger
        self.folder = folder; self.updatedAt = updatedAt ?? createdAt
        self.lastUsedAt = lastUsedAt; self.useCount = useCount
    }
}

extension Snippet {
    /// Backward-compatible decoding: snippets written before have
    /// no trigger/folder/updatedAt/lastUsedAt/useCount keys. The
    /// synthesised decoder would fail on those rows, so missing keys
    /// fall back to the pre-values instead of dropping the snippet.
    /// Defined in an extension so the memberwise init above is kept.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        body = try c.decode(String.self, forKey: .body)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        trigger = try c.decodeIfPresent(String.self, forKey: .trigger)
        folder = try c.decodeIfPresent(String.self, forKey: .folder)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        useCount = try c.decodeIfPresent(Int.self, forKey: .useCount) ?? 0
    }
}

public struct ShelfFile: Identifiable, Codable, Sendable {
    public var id: UUID
    public var url: String
    public var name: String
    public var sizeBytes: Int64
    public var pinned: Bool
    public var addedAt: Date
    public var expiresAt: Date?
}

// MARK: - Automation and notification models

/// One automation recipe: user-defined triggers + actions from
/// A library, never a visual builder in v1. Triggers/actions are stored
/// as JSON in SQLite; the pure evaluation lives in Core AutomationRules.
/// A recipe never runs a destructive action without confirmation — the
/// service asks via `needsConfirmation` before executing such a run.
public struct AutomationRecipe: Identifiable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var triggers: [AutomationRules.Trigger]
    public var actions: [AutomationRules.Action]
    public var createdAt: Date
    public var lastRunAt: Date?
    public var runCount: Int

    public init(id: UUID = UUID(), name: String, isEnabled: Bool = true,
                triggers: [AutomationRules.Trigger] = [], actions: [AutomationRules.Action] = [],
                createdAt: Date = Date(), lastRunAt: Date? = nil, runCount: Int = 0) {
        self.id = id; self.name = name; self.isEnabled = isEnabled; self.triggers = triggers
        self.actions = actions; self.createdAt = createdAt; self.lastRunAt = lastRunAt; self.runCount = runCount
    }

    /// True when any action in this recipe is destructive (clear, delete,
    /// quit apps) and therefore needs a confirmation before a run.
    public var needsConfirmation: Bool { actions.contains { $0.isDestructive } }
}

public struct AutomationRun: Identifiable, Codable, Sendable {
    public var id: UUID
    public var recipeID: UUID
    public var startedAt: Date
    public var finishedAt: Date?
    public var status: Status
    public var detail: String?
    /// What started this run. The monthly cap counts
    /// automatic runs only — manual runs never count, which is
    /// the sold promise (Free is manual-only) — so the source is
    /// stored on every run row (schema v5), not inferred.
    public var source: Source

    public enum Status: String, Codable, Sendable { case running, succeeded, failed, cancelled }
    public enum Source: String, Codable, Sendable { case manual, automatic }

    public init(id: UUID = UUID(), recipeID: UUID, startedAt: Date = Date(),
                finishedAt: Date? = nil, status: Status = .running, detail: String? = nil,
                source: Source = .automatic) {
        self.id = id; self.recipeID = recipeID; self.startedAt = startedAt
        self.finishedAt = finishedAt; self.status = status; self.detail = detail
        self.source = source
    }
}

/// One entry in the in-app notification centre. This is the
/// ONLY notification history: macOS offers no sanctioned API to intercept
/// System notifications, so NotchDesk never claims to show them.
public struct AppNotification: Identifiable, Codable, Sendable {
    public var id: UUID
    public var kind: Kind
    public var title: String
    public var body: String
    public var createdAt: Date
    public var isRead: Bool
    /// Panel to open when the user taps the notification, if any.
    public var actionPanel: String?

    public enum Kind: String, Codable, Sendable, CaseIterable {
        case timer, task, calendar, automation, system

        /// The word the centre and Settings show for this kind.
        public var label: String {
            switch self {
            case .timer: return "Timer"
            case .task: return "Tasks"
            case .calendar: return "Calendar"
            case .automation: return "Automation"
            case .system: return "System"
            }
        }

        /// SF Symbol for the centre row and filter chip.
        public var symbol: String {
            switch self {
            case .timer: return "timer"
            case .task: return "checklist"
            case .calendar: return "calendar"
            case .automation: return "bolt"
            case .system: return "info.circle"
            }
        }

        /// Whether any code actually posts this kind. Timer
        /// (focus alerts), automation (`.notify` results) and
        /// task (due-task rows) have producers — no
        /// `.calendar` or
        /// `.system` post exists anywhere in Sources. Calendar
        /// reminders are the system Calendar app's EKAlarms,
        /// never a second in-app row (that would double-alert).
        /// The centre and Settings showed chips and toggles
        /// for all five kinds, so three of them always read "· 0"
        /// And their toggles could never change anything
        /// observable — dead controls pretending to be live. The
        /// Panel and Settings show only kinds with a producer;
        /// the enum cases, the SettingsStore toggles and the
        /// `notificationsEnabled(for:)` gate all stay, so a
        /// future producer only has to flip this one property to
        /// reappear. Rows of a producer-less kind are still
        /// decoded and listed if any ever exist.
        public var hasProducer: Bool {
            switch self {
            case .timer, .automation, .task: return true
            case .calendar, .system: return false
            }
        }
    }

    public init(id: UUID = UUID(), kind: Kind, title: String, body: String = "",
                createdAt: Date = Date(), isRead: Bool = false, actionPanel: String? = nil) {
        self.id = id; self.kind = kind; self.title = title; self.body = body
        self.createdAt = createdAt; self.isRead = isRead; self.actionPanel = actionPanel
    }
}
