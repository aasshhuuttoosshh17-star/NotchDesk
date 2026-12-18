import AppKit
import Carbon
import NotchDeskCore

/// Global hotkeys via Carbon RegisterEventHotKey: open/close the panel,
/// save the current clipboard as a clip, Spotify play/pause.
/// Registration failures are recorded, never silent.
final class HotkeyManager: @unchecked Sendable {
    private let appState: AppState
    private var hotKeyRefs: [Action: EventHotKeyRef?] = [:]
    private var handlerInstalled = false
    private(set) var failedActions: Set<Action> = []
    var onFailuresChanged: (() -> Void)?

    init(appState: AppState) { self.appState = appState }

    enum Action: UInt32, CaseIterable {
        case toggleNotch = 1, saveClip, playPause
        var title: String {
            switch self {
            case .toggleNotch: return "Open / close NotchDesk"
            case .saveClip: return "Save current clipboard"
            case .playPause: return "Spotify play / pause"
            }
        }
    }

    func registerDefaults() {
        installHandlerOnce()
        for action in Action.allCases {
            register(action: action, shortcut: shortcut(for: action))
        }
    }

    @discardableResult
    func rebind(action: Action, to shortcut: HotkeyConflict.Shortcut) -> Bool {
        guard Self.keyCode(for: shortcut.key) != nil else { return false }
        let old = self.shortcut(for: action)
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
        case .toggleNotch: appState.settings.toggleShortcut = shortcut
        case .saveClip: appState.settings.saveClipShortcut = shortcut
        case .playPause: appState.settings.playPauseShortcut = shortcut
        }
        appState.settings.save()
        onFailuresChanged?()
        return true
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
            appState.clips.saveCurrentClipboard()
            appState.open(tab: .clips)
        case .playPause:
            appState.media.togglePlayPause()
        }
    }

    private func installHandlerOnce() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard let userData else { return noErr }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            if let action = Action(rawValue: hotKeyID.id) {
                DispatchQueue.main.async { manager.perform(action) }
            }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), nil)
    }

    private func register(action: Action, shortcut: HotkeyConflict.Shortcut) {
        unregister(action: action)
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
    }
}
