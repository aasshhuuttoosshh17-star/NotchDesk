import Foundation

/// Note parsing: Markdown-lite helpers + note -> task conversion.
/// Pure string logic; the service owns persistence.
public struct NoteParsing: Sendable {

    /// First non-empty line, stripped of a leading `#` heading marker.
    public static func title(of body: String) -> String {
        for line in body.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { continue }
            return t.replacingOccurrences(of: #"^#+\s*"#, with: "", options: .regularExpression)
        }
        return "Untitled note"
    }

    /// `#tag` words found anywhere in the body, lowercased, de-duplicated.
    public static func tags(of body: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        let pattern = #"(?:^|\s)#([A-Za-z0-9][A-Za-z0-9_-]*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        for m in regex.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
            guard let r = Range(m.range(at: 1), in: body) else { continue }
            let tag = body[r].lowercased()
            if seen.insert(tag).inserted { out.append(tag) }
        }
        return out
    }

    /// "Note -> task in one keystroke": the selected line (or the note title
    /// if no selection) becomes a task title. Checkbox lines `- [ ]...`
    /// Are unwrapped.
    public static func taskTitle(from body: String, selectedLine: String? = nil) -> String {
        let line = selectedLine ?? title(of: body)
        var t = line.trimmingCharacters(in: .whitespaces)
        t = t.replacingOccurrences(of: #"^- \[[ xX]\]\s*"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"^[-*]\s+"#, with: "", options: .regularExpression)
        return t.isEmpty ? "Untitled task" : t
    }

    /// The full line containing a character offset (clamped into
    /// the body), for "make task from the line the cursor is on"
    /// (the panel used to always pass the FIRST line, so
    /// the differentiator only ever worked on line one). Returns
    /// nil for an empty body or a blank line, so the caller falls
    /// back to the note title instead of "Untitled task".
    public static func line(in body: String, atCharacterOffset offset: Int) -> String? {
        guard !body.isEmpty else { return nil }
        let clamped = min(max(offset, 0), body.count)
        let idx = body.index(body.startIndex, offsetBy: clamped)
        let line = String(body[body.lineRange(for: idx..<idx)])
            .trimmingCharacters(in: .newlines)
        return line.trimmingCharacters(in: .whitespaces).isEmpty ? nil : line
    }

    /// Due-date words a user might type: "tomorrow", "today", "next monday",
    /// "in 3 days", "friday". Returns a date at 09:00 local time, or nil.
    /// The service, not the parser, decides the default time.
    public static func parseDueDate(_ text: String, from now: Date = Date()) -> Date? {
        let lower = text.lowercased()
        var calendar = Calendar.current
        calendar.timeZone = .current
        func at9(_ date: Date) -> Date {
            calendar.date(bySettingHour: 9, minute: 0, second: 0, of: date) ?? date
        }
        if lower.contains("today") { return at9(now) }
        if lower.contains("tomorrow") {
            return calendar.date(byAdding: .day, value: 1, to: now).map(at9)
        }
        if let m = lower.range(of: #"in (\d+) days?"#, options: .regularExpression),
           let num = Int(lower[m].components(separatedBy: CharacterSet.decimalDigits.inverted).joined()) {
            return calendar.date(byAdding: .day, value: num, to: now).map(at9)
        }
        // Fixed order (Sunday first), NOT dictionary iteration: Swift
        // dictionary order is arbitrary, so two weekday names in one note
        // used to resolve nondeterministically.
        let weekdays: [(String, Int)] = [("sunday", 1), ("monday", 2), ("tuesday", 3), ("wednesday", 4),
                                         ("thursday", 5), ("friday", 6), ("saturday", 7)]
        for (name, num) in weekdays where lower.contains(name) {
            var comps = DateComponents(); comps.weekday = num
            if let next = calendar.nextDate(after: now, matching: comps, matchingPolicy: .nextTime) {
                return at9(next)
            }
        }
        return nil
    }
}

/// Developer tools — pure transformations. No network, no AppKit.
public struct DevTools: Sendable {

    public static func prettyJSON(_ text: String) -> Result<String, Error> {
        guard let data = text.data(using: .utf8) else { return .failure(DevError.invalidInput) }
        do {
            let obj = try JSONSerialization.jsonObject(with: data)
            let pretty = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            return .success(String(decoding: pretty, as: UTF8.self))
        } catch { return .failure(error) }
    }

    public static func minifyJSON(_ text: String) -> Result<String, Error> {
        guard let data = text.data(using: .utf8) else { return .failure(DevError.invalidInput) }
        do {
            let obj = try JSONSerialization.jsonObject(with: data)
            let min = try JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])
            return .success(String(decoding: min, as: UTF8.self))
        } catch { return .failure(error) }
    }

    public static func base64Encode(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    public static func base64Decode(_ text: String) -> String? {
        // Strip ALL whitespace, not just the ends: real
        // base64 arrives line-wrapped (PEM bodies, 64-column wraps,
        // pasted terminal output), and Data(base64Encoded:) without
        // .ignoreUnknownCharacters returns nil for embedded newlines —
        // valid Base64 was reported as "Not valid Base64." Only
        // whitespace is removed, so genuinely invalid characters
        // still fail the decode below.
        let compact = text.filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: compact) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Percent-encode a single VALUE (e.g. one query parameter), not a
    /// whole URL or query string. The old `.urlQueryAllowed` set left
    /// `&`, `=`, `+` and `?` untouched because they are
    /// query delimiters — so encoding `name=John&age=30` as one value
    /// returned it effectively unchanged and broke the URL it was
    /// pasted into. Only the RFC 3986 unreserved characters
    /// (A–Z a–z 0–9 -. _ ~) pass through now; everything else,
    /// delimiters included, is percent-encoded. Decoding is the
    /// exact inverse for anything this produces.
    public static func urlEncode(_ text: String) -> String {
        let unreserved = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? text
    }

    public static func urlDecode(_ text: String) -> String {
        text.removingPercentEncoding ?? text
    }

    public enum DevError: Error { case invalidInput }

    /// JWT viewer: decodes header + payload without verifying the signature.
    /// The UI must label this "unverified — never trust a decoded JWT alone".
    public static func decodeJWT(_ token: String) -> (header: [String: Any]?, payload: [String: Any]?)? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        func decode(_ s: Substring) -> [String: Any]? {
            var b64 = String(s).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while b64.count % 4 != 0 { b64.append("=") }
            guard let data = Data(base64Encoded: b64),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj
        }
        return (decode(parts[0]), decode(parts[1]))
    }
}
