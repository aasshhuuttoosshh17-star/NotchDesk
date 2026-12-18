import Foundation

/// Global shortcut conflict detection.
/// Pure: a proposed shortcut is described as modifiers + key; this checks it
/// against the macOS-reserved set and a list of shortcuts the user already
/// has. The AppKit layer converts between `NSEvent.ModifierFlags` / keycodes
/// and this model.
public struct HotkeyConflict: Sendable {

    public struct Shortcut: Sendable, Hashable, CustomStringConvertible {
        public var command: Bool
        public var option: Bool
        public var control: Bool
        public var shift: Bool
        public var key: String // Single character or key name, e.g. "space", "d"

        /// Display form for the key: a single character uppercases
        /// ("d" → "D"); a named key capitalises ("space" → "Space",
        /// "tab" → "Tab", "escape" → "Escape"). the old code
        /// uppercased the whole key, so the default hotkey read
        /// "⌥SPACE" instead of "⌥Space".
        public var description: String {
            var parts: [String] = []
            if control { parts.append("⌃") }
            if option { parts.append("⌥") }
            if shift { parts.append("⇧") }
            if command { parts.append("⌘") }
            parts.append(Self.displayName(for: key))
            return parts.joined()
        }

        /// Display form for a stored key name. Single characters
        /// uppercase; named keys capitalise (first letter upper,
        /// rest lower) so "space" reads "Space", not "SPACE".
        public static func displayName(for key: String) -> String {
            if key.count == 1 { return key.uppercased() }
            return key.prefix(1).uppercased() + key.dropFirst().lowercased()
        }

        public init(command: Bool = false, option: Bool = false, control: Bool = false,
                    shift: Bool = false, key: String) {
            self.command = command; self.option = option; self.control = control
            self.shift = shift
            self.key = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        /// Keys the app can actually register (the Carbon keycode
        /// table in HotkeyManager). Anything else — a hand-edited
        /// defaults value, a future key name — is invalid and must
        /// fall back to the default, never register as some other
        /// key. Keep in sync with HotkeyManager.keyCode(for:).
        public static let knownKeys: Set<String> = {
            var keys: Set<String> = [
                "space", "return", "tab", "delete", "escape",
                "left", "right", "down", "up",
                "=", "-", "[", "]", "'", ";", "\\", ",", ".", "/", "`",
            ]
            for letter in "abcdefghijklmnopqrstuvwxyz" { keys.insert(String(letter)) }
            for digit in "0123456789" { keys.insert(String(digit)) }
            for number in 1...12 { keys.insert("f\(number)") }
            return keys
        }()

        public var isKnownKey: Bool { Self.knownKeys.contains(key) }

        /// ⌘, ⌥ or ⌃ is required. Shift alone is not a modifier
        /// for this purpose — ⇧A is just typing a capital letter,
        /// and registering it would steal normal typing.
        public var hasRequiredModifier: Bool { command || option || control }

        /// Stable string form, e.g. "option+shift:1", as persisted
        /// by SettingsStore. A shortcut with no modifiers encodes
        /// fine (":space") but is rejected by validation, not here.
        public var encoded: String {
            var mods: [String] = []
            if command { mods.append("command") }
            if option { mods.append("option") }
            if control { mods.append("control") }
            if shift { mods.append("shift") }
            return "\(mods.joined(separator: "+")):\(key)"
        }

        /// Parses `encoded`. Returns nil for a string with no colon or
        /// an empty key — a stored shortcut that fails to parse is
        /// treated as "no shortcut", never as a wrong shortcut.
        /// An unknown modifier token also returns nil —
        /// "foo:space" used to parse as a bare Space shortcut,
        /// silently dropping the token.
        public init?(encoded: String) {
            guard let colon = encoded.lastIndex(of: ":") else { return nil }
            let mods = encoded[..<colon].components(separatedBy: "+").filter { !$0.isEmpty }
            let key = String(encoded[encoded.index(after: colon)...])
            guard !key.isEmpty else { return nil }
            let knownModifiers: Set<String> = ["command", "option", "control", "shift"]
            guard mods.allSatisfy({ knownModifiers.contains($0) }) else { return nil }
            self.init(command: mods.contains("command"), option: mods.contains("option"),
                      control: mods.contains("control"), shift: mods.contains("shift"), key: key)
        }
    }

    /// Shortcuts macOS reserves. A proposed shortcut that equals one of these
    /// must be rejected on first run with a one-click alternative.
    public static let reserved: [(Shortcut, String)] = [
        (Shortcut(command: true, key: "space"), "Spotlight"),
        (Shortcut(command: true, option: true, key: "space"), "Spotlight (Finder search window)"),
        (Shortcut(command: true, key: "tab"), "App switcher"),
        (Shortcut(command: true, key: "q"), "Quit app"),
        (Shortcut(command: true, key: "w"), "Close window"),
        (Shortcut(command: true, key: "h"), "Hide app"),
        (Shortcut(command: true, key: "m"), "Minimise window"),
        (Shortcut(control: true, key: "space"), "Input source switching"),
        (Shortcut(command: true, control: true, key: "d"), "Dictionary lookup"),
        (Shortcut(command: true, control: true, key: "f"), "Full screen"),
        (Shortcut(command: true, shift: true, key: "3"), "Screenshot (full screen)"),
        (Shortcut(command: true, shift: true, key: "4"), "Screenshot (selection)"),
        (Shortcut(command: true, shift: true, key: "5"), "Screenshot toolbar"),
        (Shortcut(command: true, control: true, key: "space"), "Emoji & Symbols picker"),
        (Shortcut(command: true, option: true, key: "d"), "Hide/show Dock"),
        (Shortcut(command: true, option: true, key: "escape"), "Force Quit window"),
        (Shortcut(command: true, control: true, key: "q"), "Lock screen"),
        // Standard editing / document shortcuts. Binding one
        // globally would steal it from every app — ⌘C must
        // copy, ⌘V must paste, everywhere, always.
        (Shortcut(command: true, key: "c"), "Copy"),
        (Shortcut(command: true, key: "v"), "Paste"),
        (Shortcut(command: true, key: "x"), "Cut"),
        (Shortcut(command: true, key: "a"), "Select All"),
        (Shortcut(command: true, key: "z"), "Undo"),
        (Shortcut(command: true, shift: true, key: "z"), "Redo"),
        (Shortcut(command: true, key: "s"), "Save"),
        (Shortcut(command: true, key: "p"), "Print"),
        (Shortcut(command: true, key: "f"), "Find"),
        (Shortcut(command: true, key: "g"), "Find Next"),
        (Shortcut(command: true, shift: true, key: "g"), "Find Previous"),
        (Shortcut(command: true, key: "t"), "New Tab"),
        (Shortcut(command: true, key: "n"), "New Window"),
        (Shortcut(command: true, key: "o"), "Open"),
        (Shortcut(command: true, key: ","), "Settings"),
        (Shortcut(command: true, key: "`"), "Cycle Windows"),
        (Shortcut(command: true, shift: true, key: "`"), "Cycle Windows (reverse)"),
        (Shortcut(command: true, shift: true, key: "tab"), "App switcher (reverse)"),
        (Shortcut(command: true, shift: true, key: "q"), "Log Out"),
        (Shortcut(command: true, option: true, shift: true, key: "escape"),
         "Force Quit frontmost app"),
        (Shortcut(command: true, option: true, key: "h"), "Hide other apps"),
        // Mission Control / Spaces: Control-arrows are the
        // system defaults and a global binding would fight them.
        (Shortcut(control: true, key: "up"), "Mission Control"),
        (Shortcut(control: true, key: "down"), "App Exposé"),
        (Shortcut(control: true, key: "left"), "Move left a Space"),
        (Shortcut(control: true, key: "right"), "Move right a Space"),
        // Screenshots beyond the plain ⇧⌘3/4/5 above: the
        // Control variants copy to the clipboard instead of
        // saving a file, and ⇧⌘6 is the Touch Bar shot.
        (Shortcut(command: true, control: true, shift: true, key: "3"),
         "Screenshot to clipboard (full screen)"),
        (Shortcut(command: true, control: true, shift: true, key: "4"),
         "Screenshot to clipboard (selection)"),
        (Shortcut(command: true, shift: true, key: "6"), "Screenshot (Touch Bar)"),
        // Keyboard access to the menu bar / Dock / toolbar.
        (Shortcut(control: true, key: "f2"), "Menu bar keyboard access"),
        (Shortcut(control: true, key: "f3"), "Dock keyboard access"),
        (Shortcut(control: true, key: "f4"), "Window keyboard access"),
        (Shortcut(control: true, key: "f5"), "Toolbar keyboard access"),
        (Shortcut(control: true, key: "f6"), "Floating window keyboard access"),
        (Shortcut(control: true, key: "f7"), "Full keyboard access"),
        (Shortcut(control: true, key: "f8"), "Status menu keyboard access"),
    ]
    // Best-effort list: macOS has more reserved shortcuts than
    // any static list can hold (per-app and input-method shortcuts vary).
    // The UI calls this check best-effort. A reserved shortcut is
    // rejected with the reason and a one-click alternative
    // (suggestedAlternatives) — there is no override-after-warning,
    // because a shortcut macOS or another app already owns would
    // simply never fire.

    public enum Verdict: Sendable, Equatable {
        case ok
        case conflictsWithSystem(String)
        case conflictsWithExisting(String)
        /// A shortcut with no ⌘/⌥/⌃ modifier (bare key, or
        /// shift-only). The recorder rejects these before
        /// calling check, but the shared gate rejects them
        /// too, so no future caller can register a key that
        /// steals normal typing.
        case needsModifier
        /// A key name the app has no keycode for. Registering it
        /// would either fail or silently bind a different key.
        case unknownKey
    }

    public static func check(_ proposed: Shortcut, existing: [String: Shortcut]) -> Verdict {
        // Checked first — a bare key matches nothing
        // reserved, so without this it returned .ok.
        guard proposed.hasRequiredModifier else {
            return .needsModifier
        }
        guard proposed.isKnownKey else {
            return .unknownKey
        }
        for (reservedShortcut, owner) in reserved where reservedShortcut == proposed {
            return .conflictsWithSystem(owner)
        }
        // Sorted so the named owner is deterministic when more
        // than one existing shortcut somehow matches.
        for action in existing.keys.sorted() where existing[action] == proposed {
            return .conflictsWithExisting(action)
        }
        return .ok
    }

    /// One-click alternatives for a shortcut that cannot be
    /// registered: the same key with one more modifier,
    /// filtered to combinations that pass `check` against the
    /// reserved list and the user's existing shortcuts. The
    /// onboarding hotkey step and Settings offer these when
    /// Carbon registration fails (another app owns the
    /// combination), so fixing a conflict is one tap, not a
    /// trip through the recorder. Pure; order is stable.
    public static func suggestedAlternatives(for shortcut: Shortcut,
                                             existing: [String: Shortcut]) -> [Shortcut] {
        var candidates: [Shortcut] = []
        func variant(command: Bool? = nil, option: Bool? = nil,
                     control: Bool? = nil, shift: Bool? = nil) -> Shortcut {
            Shortcut(command: command ?? shortcut.command,
                     option: option ?? shortcut.option,
                     control: control ?? shortcut.control,
                     shift: shift ?? shortcut.shift,
                     key: shortcut.key)
        }
        if !shortcut.shift { candidates.append(variant(shift: true)) }
        if !shortcut.control { candidates.append(variant(control: true)) }
        if !shortcut.option { candidates.append(variant(option: true)) }
        if !shortcut.command { candidates.append(variant(command: true)) }
        if !shortcut.shift && !shortcut.control {
            candidates.append(variant(control: true, shift: true))
        }
        var seen = Set<Shortcut>()
        return candidates.filter { candidate in
            candidate != shortcut
                && seen.insert(candidate).inserted
                && check(candidate, existing: existing) == .ok
        }
    }

    /// The default hotkey for the notch: ⌃⌥⌘Space. It avoids
    /// every reserved Shortcut above (⌃Space is input switching,
    /// ⌘Space is Spotlight, ⌘⌥Space is Finder search, ⌘⌃Space
    /// is the emoji picker) and, just as importantly, ⌥Space —
    /// that combination is claimed by AI-assistant and launcher
    /// apps (Gemini, ChatGPT, Raycast), so a plain ⌥Space
    /// default made NotchDesk and the other app open together
    /// on one press. A modifier-only shortcut (⌃⌥⌘ with no key)
    /// was considered and rejected: macOS global hotkeys need a
    /// real key, and faking one from modifier changes either
    /// needs Accessibility/Input Monitoring permission or fires
    /// whenever another ⌃⌥⌘ shortcut is started.
    public static let defaultNotchShortcut = Shortcut(
        command: true, option: true, control: true, key: "space")

    /// Earlier defaults. Settings migrates a stored binding
    /// equal to one of these to the new default exactly once,
    /// so existing installs stop clashing too; a user who
    /// records one of them again afterwards keeps it.
    public static let legacyNotchShortcuts: [Shortcut] = [
        Shortcut(option: true, key: "space"),
        Shortcut(option: true, control: true, key: "space"),
    ]
}
