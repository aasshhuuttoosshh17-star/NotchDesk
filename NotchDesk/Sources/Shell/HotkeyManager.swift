import AppKit
import Carbon
import NotchDeskCore

/// Global hotkeys.
/// Carbon `RegisterEventHotKey` — the sanctioned route for a global hotkey
/// that works when another app is frontmost. The default (⌥Space) was chosen
/// because ⌘Space is Spotlight and ⌃Space is input switching (see Core
/// HotkeyConflict.reserved).
/// Conflicts: registration failure is never silent. A
/// shortcut another app already owns fails RegisterEventHotKey;
/// the failure is recorded in `failedActions` /
/// `failedWorkspaceNames`, AppState surfaces it in Settings and
/// onboarding with a one-click alternative, and a failed rebind
/// keeps the old shortcut registered and saved. The Settings
/// recorder additionally checks the reserved list and every
/// existing shortcut (app actions and per-workspace) before
/// attempting a rebind.
/// The Carbon API used here has been stable since macOS 10.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class HotkeyManager: @unchecked Sendable {
    private let appState: AppState
    /// One ref per action: re-registering an action unregisters the old
    /// ref first, so a rebind never leaks duplicate hotkeys.
    private var hotKeyRefs: [Action: EventHotKeyRef?] = [:]
    private var handlerInstalled = false
    /// Per-workspace restore hotkeys: each workspace can
    /// have its own global shortcut. Carbon hot-key IDs are a flat
    /// UInt32 space; workspace shortcuts live at 1000+ so they never
    /// collide with the fixed Action ids (1...). The mapping id ->
    /// workspace id is rebuilt whenever the workspace list changes
    /// (registerWorkspaceShortcuts), so a deleted workspace never
    /// leaves a stale hotkey behind, and a reordered list never
    /// restores the wrong workspace.
    private var workspaceHotKeyRefs: [UInt32: EventHotKeyRef?] = [:]
    private var workspaceHotKeys: [UInt32: UUID] = [:]
    private var workspaceRestoreHandler: ((UUID) -> Void)?
    /// Actions whose shortcut could not be registered —
    /// another app owns the combination, or the key is unmappable.
    /// AppState reads this to surface the conflict; a hotkey that
    /// silently never fires is the glitch this exists to prevent.
    private(set) var failedActions: Set<Action> = []
    /// Names of workspaces whose restore shortcut could not be
    /// registered (the old code skipped them silently).
    private(set) var failedWorkspaceNames: [String] = []
    /// Ids of the same workspaces, so the Workspaces panel can
    /// warn on the exact row whose shortcut chip does not work
    /// (remainder: Settings surfacing alone left the row
    /// looking functional).
    private(set) var failedWorkspaceIDs: Set<UUID> = []
    /// Called whenever the failure sets change, so AppState can
    /// republish its conflict lines for Settings/onboarding.
    var onFailuresChanged: (() -> Void)?

    init(appState: AppState) { self.appState = appState }

    /// Registers (or re-registers) every workspace's restore
    /// Shortcut, replacing any previous registration. Workspaces
    /// with no shortcut are skipped. A shortcut that cannot be
    /// registered — unmappable key, or another app already owns
    /// the combination — is recorded in `failedWorkspaceNames`
    /// And surfaced in Settings; it is never skipped
    /// silently, because the user set that shortcut expecting it
    /// to work.
    func registerWorkspaceShortcuts(_ workspaces: [Workspace], restore: @escaping (UUID) -> Void) {
        unregisterWorkspaceShortcuts()
        workspaceRestoreHandler = restore
        installHandlerOnce()
        var failures: [String] = []
        var failedIDs: Set<UUID> = []
        for (index, workspace) in workspaces.enumerated() {
            guard let shortcut = workspace.shortcut else { continue }
            let id = UInt32(1000 + index)
            guard let ref = registerRaw(id: id, shortcut: shortcut) else {
                failures.append(workspace.name)
                failedIDs.insert(workspace.id)
                continue
            }
            workspaceHotKeyRefs[id] = ref
            workspaceHotKeys[id] = workspace.id
        }
        failedWorkspaceNames = failures
        failedWorkspaceIDs = failedIDs
        onFailuresChanged?()
    }

    func unregisterWorkspaceShortcuts() {
        for ref in workspaceHotKeyRefs.values { if let ref { UnregisterEventHotKey(ref) } }
        workspaceHotKeyRefs.removeAll()
        workspaceHotKeys.removeAll()
        workspaceRestoreHandler = nil
        // No workspace shortcuts are registered now, so no row
        // May keep a stale failure warning.
        if !failedWorkspaceIDs.isEmpty || !failedWorkspaceNames.isEmpty {
            failedWorkspaceIDs = []
            failedWorkspaceNames = []
            onFailuresChanged?()
        }
    }

    func registerDefaults() {
        installHandlerOnce()
        let settings = appState.settings
        register(action: .toggleNotch, shortcut: settings.notchShortcut)
        register(action: .quickSearch, shortcut: settings.searchShortcut)
        register(action: .quickNote, shortcut: settings.noteShortcut)
        register(action: .pastePrevious, shortcut: settings.pastePreviousShortcut)
        register(action: .snippets, shortcut: settings.snippetsShortcut)
        register(action: .calendar, shortcut: settings.calendarShortcut)
    }

    /// Rebinds one action (from Settings or a one-click
    /// alternative). The new shortcut is saved only when it
    /// actually registers: if another app owns the combination,
    /// the OLD shortcut is re-registered and kept (the old
    /// code unregistered the old hotkey, ignored the failure,
    /// saved the new shortcut and returned true, leaving the
    /// action with no working hotkey and Settings showing the
    /// dead combination). Returns false on failure; the caller
    /// shows the reason and the old shortcut stays in place.
    @discardableResult
    func rebind(action: Action, to shortcut: HotkeyConflict.Shortcut) -> Bool {
        guard Self.keyCode(for: shortcut.key) != nil else { return false }
        let old = self.shortcut(for: action)
        // A rebind to the SAME shortcut used to return true
        // without checking anything — if the shortcut failed to
        // register at launch (in `failedActions`), the rebind
        // reported success while the hotkey still never fired.
        // A healthy hotkey is still a no-op success; a failed
        // one retries the registration and reports the true
        // result (the conflicting app may have quit since launch).
        // No unregister first: nothing is registered to free, and
        // re-registering an already-registered id fails in Carbon.
        if old == shortcut {
            guard failedActions.contains(action) else { return true }
            guard let ref = registerRaw(id: action.rawValue, shortcut: shortcut) else { return false }
            hotKeyRefs[action] = ref
            failedActions.remove(action)
            onFailuresChanged?()
            return true
        }
        unregister(action: action)
        guard let ref = registerRaw(id: action.rawValue, shortcut: shortcut) else {
            // Taken: restore the old registration. It was freed a
            // moment ago, so this succeeds unless another app
            // grabbed it in between — recorded honestly either way.
            if let oldRef = registerRaw(id: action.rawValue, shortcut: old) {
                hotKeyRefs[action] = oldRef
                failedActions.remove(action)
            } else {
                failedActions.insert(action)
            }
            onFailuresChanged?()
            return false
        }
        hotKeyRefs[action] = ref
        failedActions.remove(action)
        switch action {
        case .toggleNotch: appState.settings.notchShortcut = shortcut
        case .quickSearch: appState.settings.searchShortcut = shortcut
        case .quickNote: appState.settings.noteShortcut = shortcut
        case .pastePrevious: appState.settings.pastePreviousShortcut = shortcut
        case .snippets: appState.settings.snippetsShortcut = shortcut
        case .calendar: appState.settings.calendarShortcut = shortcut
        }
        appState.settings.save()
        onFailuresChanged?()
        return true
    }

    /// The current shortcut for an action, for the Settings UI.
    func shortcut(for action: Action) -> HotkeyConflict.Shortcut {
        switch action {
        case .toggleNotch: return appState.settings.notchShortcut
        case .quickSearch: return appState.settings.searchShortcut
        case .quickNote: return appState.settings.noteShortcut
        case .pastePrevious: return appState.settings.pastePreviousShortcut
        case .snippets: return appState.settings.snippetsShortcut
        case .calendar: return appState.settings.calendarShortcut
        }
    }

    enum Action: UInt32, CaseIterable {
        case toggleNotch = 1, quickSearch, quickNote, pastePrevious, snippets, calendar
        var title: String {
            switch self {
            case .toggleNotch: return "Open / close NotchDesk"
            case .quickSearch: return "Quick search"
            case .quickNote: return "Quick note"
            case .pastePrevious: return "Paste previous clipboard item"
            case .snippets: return "Open Snippets"
            case .calendar: return "Open Calendar"
            }
        }
    }

    private func installHandlerOnce() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        // The handler reads the hot-key ID from the event and dispatches on
        // the main queue. `self` is passed as user data; the app lives as
        // long as the hotkeys do, so there is no lifetime hazard here.
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard let userData, let manager = Optional(Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()) else {
                return noErr
            }
            if let action = Action(rawValue: hotKeyID.id) {
                DispatchQueue.main.async { manager.perform(action) }
            } else if let workspaceID = manager.workspaceHotKeys[hotKeyID.id] {
                // A workspace restore hotkey (id 1000+): restore that
                // workspace and open the Workspaces panel.
                DispatchQueue.main.async { manager.workspaceRestoreHandler?(workspaceID) }
            }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), nil)
    }

    /// Internal (not private) so app tests can drive it: perform must
    /// expand the panel frame, not just flip a Bool.
    func perform(_ action: Action) {
        // The panel toggle drives state AND frame together.
        // The old code only flipped the panelVisible Bool, leaving the
        // NSPanel frame at pill size so expanded content was clipped.
        switch action {
        case .toggleNotch:
            appState.togglePanel()
        case .quickSearch:
            appState.activePanel = .search
            appState.expandPanel()
        case .quickNote:
            // The hotkey is for CAPTURE — open Notes with
            // A fresh note created and selected (pendingNoteID),
            // not a bare panel the user must then click into
            // twice. Same as the dashboard "New note" button.
            let note = appState.notes.create(body: "")
            appState.pendingNoteID = note.id
            appState.activePanel = .notes
            appState.expandPanel()
        case .pastePrevious:
            appState.clipboard.pastePrevious()
        case .snippets:
            // Expansion via hotkey: the hotkey opens the
            // Snippets panel, where the user types a trigger (or taps
            // expand on a snippet) to paste it into the frontmost app.
            appState.activePanel = .snippets
            appState.expandPanel()
        case .calendar:
            // Calendar had no global hotkey while Search,
            // note, paste-previous and snippets did.
            appState.activePanel = .calendar
            appState.expandPanel()
        }
    }

    private func register(action: Action, shortcut: HotkeyConflict.Shortcut) {
        // Re-registering replaces the old ref for this action.
        // A failure is recorded, never dropped: at launch
        // this is the first-run conflict check — Settings and
        // onboarding surface it with a one-click alternative.
        unregister(action: action)
        if let ref = registerRaw(id: action.rawValue, shortcut: shortcut) {
            hotKeyRefs[action] = ref
            failedActions.remove(action)
        } else {
            failedActions.insert(action)
        }
        onFailuresChanged?()
    }

    /// Registers one Carbon hotkey for a raw id (a fixed Action id or
    /// A 1000+ workspace id). Returns the ref on success, nil when the
    /// key cannot be mapped or registration fails — callers never
    /// register a wrong key.
    private func registerRaw(id: UInt32, shortcut: HotkeyConflict.Shortcut) -> EventHotKeyRef? {
        guard let code = Self.keyCode(for: shortcut.key) else { return nil } // Unmapped key: never register a wrong key
        var modifiers: UInt32 = 0
        if shortcut.command { modifiers |= UInt32(cmdKey) }
        if shortcut.option { modifiers |= UInt32(optionKey) }
        if shortcut.control { modifiers |= UInt32(controlKey) }
        if shortcut.shift { modifiers |= UInt32(shiftKey) }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(code, modifiers,
                                         EventHotKeyID(signature: OSType(0x4E44_444B /* 'NDDK' */), id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return nil }
        return ref
    }

    private func unregister(action: Action) {
        if let ref = hotKeyRefs[action] ?? nil {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs[action] = nil
    }

    /// Key names to virtual keycodes (US layout). Returns nil for keys
    /// this table does not know — callers must reject them with a clear
    /// message, NEVER fall back to Space (the old default of
    /// 49 silently registered the wrong hotkey for any unlisted key).
    /// Key names are the Shortcut.key strings: single characters, or
    /// "space", "return", "tab", "escape", "delete", "up", "down",
    /// "left", "right", "f1"…"f12".
    static func keyCode(for key: String) -> UInt32? {
        switch key.lowercased() {
        case "a": return 0
        case "s": return 1
        case "d": return 2
        case "f": return 3
        case "h": return 4
        case "g": return 5
        case "z": return 6
        case "x": return 7
        case "c": return 8
        case "v": return 9
        case "b": return 11
        case "q": return 12
        case "w": return 13
        case "e": return 14
        case "r": return 15
        case "y": return 16
        case "t": return 17
        case "1": return 18
        case "2": return 19
        case "3": return 20
        case "4": return 21
        case "6": return 22
        case "5": return 23
        case "=": return 24
        case "9": return 25
        case "7": return 26
        case "-": return 27
        case "8": return 28
        case "0": return 29
        case "]": return 30
        case "o": return 31
        case "u": return 32
        case "[": return 33
        case "i": return 34
        case "p": return 35
        case "l": return 37
        case "j": return 38
        case "'": return 39
        case "k": return 40
        case ";": return 41
        case "\\": return 42
        case ",": return 43
        case "/": return 44
        case "n": return 45
        case "m": return 46
        case ".": return 47
        case "`": return 50
        case "space": return 49
        case "return": return 36
        case "tab": return 48
        case "delete": return 51
        case "escape": return 53
        case "f1": return 122
        case "f2": return 120
        case "f3": return 99
        case "f4": return 118
        case "f5": return 96
        case "f6": return 97
        case "f7": return 98
        case "f8": return 100
        case "f9": return 101
        case "f10": return 109
        case "f11": return 103
        case "f12": return 111
        case "left": return 123
        case "right": return 124
        case "down": return 125
        case "up": return 126
        default: return nil
        }
    }

    /// Reverse of keyCode(for:): the key name for a hardware keycode, for
    /// the Settings rebind recorder. `characters` is
    /// event.charactersIgnoringModifiers for printable keys. Returns nil
    /// for keys NotchDesk cannot bind.
    static func keyName(forKeyCode code: UInt32, characters: String?) -> String? {
        switch code {
        case 49: return "space"
        case 36: return "return"
        case 48: return "tab"
        case 53: return "escape"
        case 51: return "delete"
        case 122: return "f1"
        case 120: return "f2"
        case 99: return "f3"
        case 118: return "f4"
        case 96: return "f5"
        case 97: return "f6"
        case 98: return "f7"
        case 100: return "f8"
        case 101: return "f9"
        case 109: return "f10"
        case 103: return "f11"
        case 111: return "f12"
        case 123: return "left"
        case 124: return "right"
        case 125: return "down"
        case 126: return "up"
        default:
            guard let chars = characters?.lowercased(), chars.count == 1,
                  let first = chars.first, first.isLetter || first.isNumber
                    || "=-[];',./`\\".contains(first) else { return nil }
            return String(first)
        }
    }

    func unregisterAll() {
        for ref in hotKeyRefs.values { if let ref { UnregisterEventHotKey(ref) } }
        hotKeyRefs.removeAll()
        unregisterWorkspaceShortcuts()
    }
}
