import AppKit
import Carbon
import NotchDeskCore

/// Global hotkeys via Carbon RegisterEventHotKey: open/close the panel,
/// open the Clipboard tab's save-text input, Spotify play/pause.
/// Registration failures are recorded, never silent.
final class HotkeyManager: @unchecked Sendable {
    private let appState: AppState
    private var hotKeyRefs: [Action: EventHotKeyRef?] = [:]
    private var handlerInstalled = false
    private var handlerRef: EventHandlerRef?
    private(set) var failedActions: Set<Action> = []
    /// Why the last rebind was refused, in words Settings can
    /// show verbatim. Nil after a successful rebind or a fresh
    /// registerDefaults (reset/delete-all).
    private(set) var lastRebindError: String?
    var onFailuresChanged: (() -> Void)?
    /// True while the Settings recorder is capturing keys:
    /// every global hotkey is unregistered, so pressing the
    /// current toggle combination to re-record it (or any
    /// bound combination) cannot fire the action mid-record.
    /// Bindings in Settings are untouched; resume
    /// re-registers from them.
    private var suspendedForRecording = false

    func suspendForRecording() {
        guard !suspendedForRecording else { return }
        suspendedForRecording = true
        for action in Action.allCases { unregister(action: action) }
    }

    func resumeAfterRecording() {
        guard suspendedForRecording else { return }
        suspendedForRecording = false
        for action in Action.allCases {
            register(action: action, shortcut: shortcut(for: action))
        }
        onFailuresChanged?()
    }

    init(appState: AppState) { self.appState = appState }

    enum Action: UInt32, CaseIterable {
        case toggleNotch = 1, saveClip, playPause
        var title: String {
            switch self {
            case .toggleNotch: return "Open / close NotchDesk"
            case .saveClip: return "Save new text (Clipboard)"
            case .playPause: return "Spotify play / pause"
            }
        }
    }

    /// (Re-)register every action from Settings. Bindings are
    /// validated again here (SettingsStore already validated at
    /// load, but reset/delete-all and any future writer go
    /// through this path too): an invalid, reserved or
    /// duplicate binding is replaced with the action's default
    /// — persisted, so Settings shows what is actually bound —
    /// rather than registered as-is or left silently dead.
    func registerDefaults() {
        lastRebindError = nil
        guard installHandlerOnce() else {
            // No event handler means registered hotkeys would
            // never fire. Say so for every action instead of
            // pretending registration succeeded.
            for action in Action.allCases { unregister(action: action) }
            failedActions = Set(Action.allCases)
            onFailuresChanged?()
            return
        }
        var claimed: [String: HotkeyConflict.Shortcut] = [:]
        for action in Action.allCases {
            var shortcut = shortcut(for: action)
            if HotkeyConflict.check(shortcut, existing: claimed) != .ok
                || Self.keyCode(for: shortcut.key) == nil {
                let fallback = Self.defaultShortcut(for: action)
                shortcut = HotkeyConflict.check(fallback, existing: claimed) == .ok
                    ? fallback
                    : (HotkeyConflict.suggestedAlternatives(
                        for: fallback, existing: claimed).first ?? fallback)
                persist(shortcut, for: action)
            }
            claimed[action.title] = shortcut
            register(action: action, shortcut: shortcut)
        }
        onFailuresChanged?()
    }

    static func defaultShortcut(for action: Action) -> HotkeyConflict.Shortcut {
        switch action {
        case .toggleNotch: return HotkeyConflict.defaultNotchShortcut
        case .saveClip:
            return HotkeyConflict.Shortcut(option: true, shift: true, key: "v")
        case .playPause:
            return HotkeyConflict.Shortcut(option: true, key: "p")
        }
    }

    private func persist(_ shortcut: HotkeyConflict.Shortcut, for action: Action) {
        switch action {
        case .toggleNotch: appState.settings.toggleShortcut = shortcut
        case .saveClip: appState.settings.saveClipShortcut = shortcut
        case .playPause: appState.settings.playPauseShortcut = shortcut
        }
        appState.settings.save()
    }

    /// Other actions' bindings, for duplicate detection.
    private func existingShortcuts(excluding action: Action)
        -> [String: HotkeyConflict.Shortcut] {
        var existing: [String: HotkeyConflict.Shortcut] = [:]
        for other in Action.allCases where other != action {
            existing[other.title] = shortcut(for: other)
        }
        return existing
    }

    @discardableResult
    func rebind(action: Action, to shortcut: HotkeyConflict.Shortcut) -> Bool {
        // Validate before touching Carbon: ⌘/⌥/⌃ required, known
        // key, not macOS-reserved, not already bound to another
        // action. Every refusal is surfaced, never silent.
        switch HotkeyConflict.check(
            shortcut, existing: existingShortcuts(excluding: action)) {
        case .ok:
            break
        case .needsModifier:
            return refuse("\(shortcut.description) needs ⌘, ⌥ or ⌃ — shortcuts without one would steal normal typing.")
        case .unknownKey:
            return refuse("That key can't be used as a shortcut — try a letter, number or function key.")
        case .conflictsWithSystem(let owner):
            return refuse("\(shortcut.description) is reserved by macOS (\(owner)) — pick different keys.")
        case .conflictsWithExisting(let owner):
            return refuse("\(shortcut.description) is already used for \(owner) — pick different keys.")
        }
        guard Self.keyCode(for: shortcut.key) != nil else {
            return refuse("That key can't be used as a shortcut — try a letter, number or function key.")
        }
        // A rebind ends any recording suspension first, so
        // the other actions are live again whatever happens
        // to this one. (The recorder normally resumes before
        // calling here; this is the guarantee.)
        resumeAfterRecording()
        guard installHandlerOnce() else {
            return refuse("Hotkeys couldn't be set up — \(action.title) keeps its current shortcut.")
        }
        let old = self.shortcut(for: action)
        if old == shortcut {
            guard failedActions.contains(action) else {
                lastRebindError = nil
                onFailuresChanged?()
                return true
            }
            guard let ref = registerRaw(id: action.rawValue, shortcut: shortcut) else {
                return refuse("\(shortcut.description) (\(action.title)) could not be registered — another app may already use it.")
            }
            hotKeyRefs[action] = ref
            failedActions.remove(action)
            lastRebindError = nil
            onFailuresChanged?()
            return true
        }
        unregister(action: action)
        guard let ref = registerRaw(id: action.rawValue, shortcut: shortcut) else {
            // Keep the old binding working if it still can.
            if let oldRef = registerRaw(id: action.rawValue, shortcut: old) {
                hotKeyRefs[action] = oldRef
                failedActions.remove(action)
            } else {
                failedActions.insert(action)
            }
            return refuse("\(shortcut.description) could not be registered — another app may already use it. \(action.title) keeps \(old.description).")
        }
        hotKeyRefs[action] = ref
        failedActions.remove(action)
        lastRebindError = nil
        persist(shortcut, for: action)
        onFailuresChanged?()
        return true
    }

    private func refuse(_ message: String) -> Bool {
        lastRebindError = message
        onFailuresChanged?()
        return false
    }

    func shortcut(for action: Action) -> HotkeyConflict.Shortcut {
        switch action {
        case .toggleNotch: return appState.settings.toggleShortcut
        case .saveClip: return appState.settings.saveClipShortcut
        case .playPause: return appState.settings.playPauseShortcut
        }
    }

    func perform(_ action: Action) {
        switch action {
        case .toggleNotch:
            appState.togglePanel()
        case .saveClip:
            appState.openClipboardEditor()
        case .playPause:
            appState.media.togglePlayPause()
        }
    }

    /// Install the Carbon event handler, checking the status:
    /// the old code ignored it and marked the handler installed
    /// either way, so a failed install left every hotkey
    /// registered-but-dead with no failure recorded. Returns
    /// false (and stays uninstalled, so a later attempt can
    /// retry) when Carbon refuses.
    @discardableResult
    private func installHandlerOnce() -> Bool {
        guard !handlerInstalled else { return true }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        var ref: EventHandlerRef?
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            var hotKeyID = EventHotKeyID()
            let parameterStatus = GetEventParameter(
                event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil,
                MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard parameterStatus == noErr, let userData else {
                return OSStatus(eventNotHandledErr)
            }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            if let action = Action(rawValue: hotKeyID.id) {
                DispatchQueue.main.async { manager.perform(action) }
            }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &ref)
        guard status == noErr else {
            handlerInstalled = false
            handlerRef = nil
            return false
        }
        handlerInstalled = true
        handlerRef = ref
        return true
    }

    private func register(action: Action, shortcut: HotkeyConflict.Shortcut) {
        unregister(action: action)
        // Reset/delete-all during recording revalidates and
        // persists bindings but must not re-arm global
        // hotkeys under the recorder; resume registers the
        // persisted bindings when recording ends.
        if suspendedForRecording {
            hotKeyRefs[action] = nil
            return
        }
        if let ref = registerRaw(id: action.rawValue, shortcut: shortcut) {
            hotKeyRefs[action] = ref
            failedActions.remove(action)
        } else {
            failedActions.insert(action)
        }
        onFailuresChanged?()
    }

    private func registerRaw(id: UInt32, shortcut: HotkeyConflict.Shortcut) -> EventHotKeyRef? {
        guard let code = Self.keyCode(for: shortcut.key) else { return nil }
        var modifiers: UInt32 = 0
        if shortcut.command { modifiers |= UInt32(cmdKey) }
        if shortcut.option { modifiers |= UInt32(optionKey) }
        if shortcut.control { modifiers |= UInt32(controlKey) }
        if shortcut.shift { modifiers |= UInt32(shiftKey) }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            code, modifiers,
            EventHotKeyID(signature: OSType(0x4E44_444B), id: id),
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
        if let handlerRef { RemoveEventHandler(handlerRef) }
        handlerRef = nil
        handlerInstalled = false
    }
}
