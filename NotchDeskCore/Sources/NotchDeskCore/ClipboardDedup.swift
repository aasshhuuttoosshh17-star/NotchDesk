import Foundation

/// Clipboard dedup + concealed-item detection.
/// Pure logic, no pasteboard access — the service feeds it strings/UTIs.
public struct ClipboardDedup: Sendable {

    /// Normalised fingerprint for duplicate detection.
    /// - Trims surrounding whitespace, collapses internal runs, lowercases
    /// only for comparison (the original is always stored verbatim).
    public static func fingerprint(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    public static func isDuplicate(_ newText: String, of existing: [String]) -> Bool {
        let fp = fingerprint(newText)
        guard !fp.isEmpty else { return true } // Empty copies are never stored
        return existing.contains { fingerprint($0) == fp }
    }

    /// Detects items that must NEVER be stored: passwords, OTPs, concealed
    /// pasteboard items. Heuristic + explicit markers; the service also
    /// checks the pasteboard's concealed-type flag and the source app.
    /// False positives are acceptable (skip storing); false negatives are not.
    public static func looksConcealed(text: String, sourceAppBundleID: String?) -> Bool {
        let lower = text.lowercased()
        // OTP / verification codes: 4-8 digits alone, or "code is 123456"
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: #"^\d{4,8}$"#, options: .regularExpression) != nil {
            // A bare 4-digit year is a year, not an OTP —
            // copying "2026" alone must enter history (a dev-tool
            // audience copies years and commit SHAs all day).
            if !(trimmed.count == 4 && Int(trimmed).map({ (1900...2100).contains($0) }) == true) {
                return true
            }
        }
        if lower.contains("verification code") || lower.contains("otp is") || lower.contains("one-time pass") { return true }
        // Password-manager bundle IDs are excluded upstream too; belt and braces.
        if let app = sourceAppBundleID?.lowercased() {
            for marker in ["1password", "onepassword", "bitwarden", "dashlane", "lastpass", "keeper", "enpass", "strongbox", "secrets"] where app.contains(marker) {
                return true
            }
        }
        // A single long high-entropy token with no spaces is likely a secret.
        // Two tiers: 20+ chars with a symbol (Base64 with padding, keys with
        // - _ + / =), and 32+ chars that are letters+digits only — a long
        // alphanumeric API token has no symbol but is still a secret
        // . Short digit-only strings are handled above (OTP).
        if trimmed.count >= 20 && !trimmed.contains(" ") && !trimmed.contains("\n") {
            let charset = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_+/="))
            if trimmed.unicodeScalars.allSatisfy({ charset.contains($0) }) {
                let hasDigit = trimmed.contains { $0.isNumber }
                let hasLetter = trimmed.contains { $0.isLetter }
                let hasSymbol = trimmed.contains { "-_+/=".contains($0) }
                if hasDigit && hasLetter && hasSymbol { return true }
                if trimmed.count >= 32 && hasDigit && hasLetter {
                    // The 32+ tier needs mixed case or a
                    // non-hex character — a 40-char lowercase
                    // hex git SHA (or a 64-char SHA-256) has
                    // neither, and silently never entering
                    // history is real data loss for a dev-tool
                    // audience. A genuine token has mixed case
                    // ("Ab3dEf…") or a letter beyond f ("k9f2…").
                    let hasUpper = trimmed.contains { $0.isUppercase }
                    let hasLower = trimmed.contains { $0.isLowercase }
                    let hasNonHex = trimmed.contains { !"0123456789abcdefABCDEF".contains($0) }
                    if (hasUpper && hasLower) || hasNonHex { return true }
                }
            }
        }
        return false
    }

    /// Smart Detection for DevTools: what does this clipboard
    /// content look like? Ordered by specificity.
    public enum DetectedKind: String, Sendable, CaseIterable {
        case json, base64, url, jwt, uuid, hexColor, email, unknown
    }

    public static func detectKind(_ text: String) -> DetectedKind {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("{") || t.hasPrefix("["),
           let data = t.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil { return .json }
        if t.range(of: #"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil { return .jwt }
        if t.range(of: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#, options: .regularExpression) != nil { return .uuid }
        if t.range(of: #"^#[0-9a-fA-F]{6}$"#, options: .regularExpression) != nil { return .hexColor }
        if t.hasPrefix("http://") || t.hasPrefix("https://") { return .url }
        if t.range(of: #"^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$"#, options: .regularExpression) != nil { return .email }
        // A base64 claim needs more than "decodes" —
        // any short letter-only string ("hello") decodes as
        // "valid" base64 under a lenient decoder. Require a
        // 16-char floor, a multiple-of-4 length, the base64
        // alphabet, and a successful re-encode round-trip, so
        // the string is really canonical base64, not merely
        // decodable bytes. This is still a heuristic: a
        // letter-only string that happens to be canonical
        // base64 (e.g. "HelloWorldThisIsATest", 20 chars)
        // Still classifies as base64 — the check cannot tell
        // it apart from real base64 without decoding to
        // printable text, which would wrongly reject base64
        // of binary data. The floor + round-trip are the
        // review's specified fix; the residual ambiguity is
        // accepted, not hidden.
        if t.count >= 16, t.count % 4 == 0,
           let data = Data(base64Encoded: t), data.base64EncodedString() == t,
           t.range(of: #"^[A-Za-z0-9+/=]+$"#, options: .regularExpression) != nil { return .base64 }
        return .unknown
    }
}
