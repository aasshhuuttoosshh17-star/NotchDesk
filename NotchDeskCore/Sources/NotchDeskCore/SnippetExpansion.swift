import Foundation

/// Snippet expansion. Pure logic: trigger validation and
/// matching a typed trigger against the user's snippets.
/// A trigger is a short text shortcut (e.g. `;sig`) that expands to a
/// snippet's body. The match is a suffix match on what the user typed:
/// The trigger must end exactly where typing stopped, and the character
/// before it must be the start of the text or whitespace — so typing
/// `email;sig` does not expand, but `;sig` after a space does. Matching
/// is case-insensitive; the stored trigger's own casing is kept for
/// display. The longest matching trigger wins when two triggers share a
/// suffix (e.g. `;sig` and `;sig2`).
/// Deliberate v1 scope: expansion runs from the Snippets panel (type a
/// trigger, press Expand) and from the per-snippet Expand button, pasting
/// via PasteService (Accessibility-gated, honest fallback to copy +
/// ⌘V). Live expansion while typing in *other* apps would need Input
/// monitoring permission plus a CGEvent keystroke tap, so it
/// isn't offered.
public struct SnippetExpansion: Sendable {

    /// Triggers must be 2–32 characters after trimming, with no
    /// whitespace or control characters — a one-character trigger
    /// would fire on ordinary typing, and a trigger with a space in
    /// it can never be a suffix of a word the user just typed.
    public static let minTriggerLength = 2
    public static let maxTriggerLength = 32

    /// The comparison form of a trigger: trimmed, lowercased.
    public static func normaliseTrigger(_ trigger: String) -> String {
        trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func isValidTrigger(_ trigger: String) -> Bool {
        let t = normaliseTrigger(trigger)
        guard t.count >= minTriggerLength, t.count <= maxTriggerLength else { return false }
        return !t.contains { $0.isWhitespace || $0.isNewline || $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
    }

    /// Finds the snippet trigger the typed text ends with, or nil.
    /// `triggers` are the stored trigger strings; the returned value
    /// is the stored trigger as given (not the normalised form), so
    /// the caller can look the snippet up by it.
    /// - Parameters:
    /// - typedText: what the user just typed (or pasted into the expander).
    /// - triggers: all non-empty stored triggers.
    public static func match(typedText: String, triggers: [String]) -> String? {
        // Trim the typed text — a trailing space (the
        // usual state right after typing a trigger) used to
        // make hasSuffix fail, so ";sig " never expanded.
        let typed = typedText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !typed.isEmpty else { return nil }
        var best: String?
        for trigger in triggers {
            let t = normaliseTrigger(trigger)
            guard !t.isEmpty, typed.hasSuffix(t) else { continue }
            // The character before the trigger must be the start of the
            // text or whitespace: `email;sig` must not expand `;sig`.
            // The boundary used to be a bare offsetBy:
            // T.count, which traps if the offset runs past
            // startIndex. Lowercasing can change character counts
            // (İ → i̇), so the trigger's count is not guaranteed
            // to match the typed suffix's length — limitedBy:
            // Makes that a skipped trigger, not a crash.
            guard let boundary = typed.index(typed.endIndex, offsetBy: -t.count,
                                              limitedBy: typed.startIndex) else { continue }
            if boundary != typed.startIndex {
                let before = typed[typed.index(before: boundary)]
                guard before.isWhitespace else { continue }
            }
            // Longest trigger wins: `;sig2` beats `;sig` on `;sig2`.
            if let current = best, normaliseTrigger(current).count >= t.count { continue }
            best = trigger
        }
        return best
    }
}
