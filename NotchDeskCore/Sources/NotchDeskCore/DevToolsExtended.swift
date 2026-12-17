import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Developer tools — extended toolkit.
/// Pure Foundation only, no AppKit, no CryptoKit: CryptoKit is Apple-only
/// and unavailable in the Linux Swift toolchain the Core tests run under,
/// so SHA-256 / SHA-1 / MD5 are implemented in pure Swift below. The hash
/// constants are derived at runtime from their definitions (cube roots of
/// primes for SHA-256, square roots for its initial state, sines for MD5)
/// Instead of transcribed tables, so there is no 64-constant table to
/// mistype. The `sin` / `pow` / `sqrt` used for those derivations come
/// from Darwin on macOS and Glibc on Linux (imported above). Nothing here
/// touches the network: the API builder only validates and describes a
/// request; execution belongs to the app layer.
public enum DevToolsExtended: Sendable {

    // MARK: - Regex tester

    public struct RegexMatch: Sendable, Equatable {
        /// The full matched substring.
        public let matchedText: String
        /// Range of the match inside the searched text.
        public let range: Range<String.Index>
        /// Capture groups in order; nil where a group did not participate.
        public let groups: [String?]

        public init(matchedText: String, range: Range<String.Index>, groups: [String?]) {
            self.matchedText = matchedText
            self.range = range
            self.groups = groups
        }
    }

    public struct RegexTestOutcome: Sendable, Equatable {
        public let matches: [RegexMatch]
        /// True when more matches existed than the cap below.
        public let truncated: Bool

        public init(matches: [RegexMatch], truncated: Bool) {
            self.matches = matches
            self.truncated = truncated
        }
    }

    /// Hard cap so a pattern like `.*` on a huge paste cannot build an
    /// unbounded match list for the UI.
    public static let maxRegexMatches = 500
    /// A catastrophic pattern on a huge text hangs the
    /// matcher — the test text is capped before matching, so
    /// the worst case is bounded. (The match still runs on a
    /// background task in the view; even a pathological
    /// pattern can only stall that worker, never the UI.)
    public static let maxRegexTextLength = 200_000

    public enum RegexTestError: Error, LocalizedError, Equatable {
        case emptyPattern
        case invalidPattern(String)
        case textTooLong(Int)

        public var errorDescription: String? {
            switch self {
            case .emptyPattern: return "Enter a pattern first."
            case .invalidPattern(let message): return "Invalid pattern: \(message)"
            case .textTooLong(let count):
                return "That text is \(count) characters — the regex tester handles up to \(maxRegexTextLength). Paste a smaller sample."
            }
        }
    }

    /// Tests `pattern` against `text`. Never crashes on an invalid pattern:
    /// It comes back as `.failure` with the system's message.
    public static func testRegex(pattern: String, in text: String) -> Result<RegexTestOutcome, RegexTestError> {
        guard !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.emptyPattern)
        }
        guard text.count <= maxRegexTextLength else {
            return .failure(.textTooLong(text.count))
        }
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: pattern)
        } catch {
            return .failure(.invalidPattern(error.localizedDescription))
        }
        let nsRange = NSRange(text.startIndex..., in: text)
        // The old code called `matches(in:)` first, which
        // builds EVERY match (up to ~200k for a pattern like
        // `\d` on a long text) and only then took the first 500.
        // Enumerate instead and stop after one past the cap —
        // the +1 is what tells us the list was truncated.
        var found: [NSTextCheckingResult] = []
        found.reserveCapacity(maxRegexMatches + 1)
        regex.enumerateMatches(in: text, options: [], range: nsRange) { match, _, stop in
            guard let match else { return }
            found.append(match)
            if found.count > maxRegexMatches { stop.pointee = true }
        }
        let truncated = found.count > maxRegexMatches
        var matches: [RegexMatch] = []
        matches.reserveCapacity(min(found.count, maxRegexMatches))
        for m in found.prefix(maxRegexMatches) {
            guard let range = Range(m.range, in: text) else { continue }
            var groups: [String?] = []
            for i in 1..<m.numberOfRanges {
                let gr = m.range(at: i)
                if let swiftRange = Range(gr, in: text) {
                    groups.append(String(text[swiftRange]))
                } else {
                    // Group did not participate in this match.
                    groups.append(nil)
                }
            }
            matches.append(RegexMatch(matchedText: String(text[range]), range: range, groups: groups))
        }
        return .success(RegexTestOutcome(matches: matches, truncated: truncated))
    }

    // MARK: - Hash generator (pure Swift; no CryptoKit)

    public enum HashAlgorithm: String, CaseIterable, Sendable {
        case sha256 = "SHA-256"
        case sha1 = "SHA-1"
        case md5 = "MD5"
    }

    /// Lowercase hex digest of the UTF-8 bytes of `text`.
    public static func hash(_ text: String, algorithm: HashAlgorithm) -> String {
        hash(Data(text.utf8), algorithm: algorithm)
    }

    /// Lowercase hex digest of `data`.
    public static func hash(_ data: Data, algorithm: HashAlgorithm) -> String {
        let digest: [UInt8]
        switch algorithm {
        case .sha256: digest = SHA256.digest(data)
        case .sha1: digest = SHA1.digest(data)
        case .md5: digest = MD5.digest(data)
        }
        return hexString(digest)
    }

    private static func hexString(_ bytes: [UInt8]) -> String {
        let digits: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7",
                                   "8", "9", "a", "b", "c", "d", "e", "f"]
        var out = ""
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0x0F)])
        }
        return out
    }

    // MARK: - Text diff (line-based)

    public enum DiffLine: Sendable, Equatable {
        case unchanged(String)
        case added(String)
        case removed(String)
    }

    /// Line-based diff via longest-common-subsequence. For very large
    /// inputs (line-count product over the cap) the LCS table would be
    /// huge, so it falls back to a coarse whole-block diff instead of
    /// allocating unbounded memory; the result is still a correct
    /// description of what changed, just not line-minimal.
    public static func diff(old: String, new: String) -> [DiffLine] {
        // Normalise line endings first: CharacterSet.newlines
        // contains BOTH \r and \n and components(separatedBy:) splits at
        // each one, so "a\r\nb" became ["a", "", "b"] — a phantom empty
        // line after every real line of a CRLF file. CRLF and lone CR
        // (old Mac) both become LF before splitting; a CRLF file and
        // the same file with LF endings now diff as identical.
        func lines(of text: String) -> [String] {
            guard !text.isEmpty else { return [] }
            let normalised = text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            return normalised.components(separatedBy: .newlines)
        }
        let a = lines(of: old)
        let b = lines(of: new)
        if a == b { return a.map { .unchanged($0) } }
        if a.count * b.count > 2_000_000 {
            return a.map { .removed($0) } + b.map { .added($0) }
        }
        // Dp[i][j] = LCS length of a[i...] and b[j...].
        var dp = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in (0..<a.count).reversed() {
            for j in (0..<b.count).reversed() {
                dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var out: [DiffLine] = []
        var i = 0, j = 0
        while i < a.count, j < b.count {
            if a[i] == b[j] {
                out.append(.unchanged(a[i])); i += 1; j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                out.append(.removed(a[i])); i += 1
            } else {
                out.append(.added(b[j])); j += 1
            }
        }
        while i < a.count { out.append(.removed(a[i])); i += 1 }
        while j < b.count { out.append(.added(b[j])); j += 1 }
        return out
    }

    // MARK: - API request builder (describe only — never executes)

    public enum HTTPMethod: String, CaseIterable, Sendable {
        case get = "GET"
        case post = "POST"
        case put = "PUT"
        case delete = "DELETE"

        /// POST/PUT/DELETE can change server state — the
        /// API tool asks first before sending one.
        public var isMutating: Bool { self != .get }
    }

    /// A validated request description. `urlRequest(timeout:)` turns it
    /// into a URLRequest the app layer executes with URLSession; Core
    /// itself never performs network I/O.
    public struct ApiRequestSpec: Sendable {
        public let method: HTTPMethod
        public let url: URL
        public let headers: [(String, String)]
        public let body: Data?

        public init(method: HTTPMethod, url: URL, headers: [(String, String)], body: Data?) {
            self.method = method
            self.url = url
            self.headers = headers
            self.body = body
        }

        public func urlRequest(timeout: TimeInterval = 30) -> URLRequest {
            var request = URLRequest(url: url, timeoutInterval: timeout)
            request.httpMethod = method.rawValue
            for (key, value) in headers where !key.trimmingCharacters(in: .whitespaces).isEmpty {
                request.setValue(value, forHTTPHeaderField: key)
            }
            request.httpBody = body
            return request
        }
    }

    public enum ApiRequestError: Error, LocalizedError, Equatable {
        case emptyURL
        case invalidURL
        case unsupportedScheme(String)
        case missingHost
        case duplicateHeader(String)

        public var errorDescription: String? {
            switch self {
            case .emptyURL: return "Enter a URL first."
            case .invalidURL: return "That URL is not valid."
            case .unsupportedScheme(let scheme):
                return "Only http:// and https:// URLs are supported (got \"\(scheme)\")."
            case .missingHost: return "That URL has no host (e.g. https://api.example.com/items)."
            case .duplicateHeader(let key):
                return "“\(key)” appears twice — header names are case-insensitive, so the second value would silently replace the first. Remove one."
            }
        }
    }

    /// Validates strictly: non-empty, parseable, http(s) only, host
    /// present. A body is attached only for POST / PUT / DELETE and only
    /// when it is non-empty; a GET body is dropped, never silently sent.
    public static func buildApiRequest(method: HTTPMethod, urlString: String,
                                       headers: [(String, String)],
                                       body: String?) -> Result<ApiRequestSpec, ApiRequestError> {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyURL) }
        guard let url = URL(string: trimmed) else { return .failure(.invalidURL) }
        guard let scheme = url.scheme?.lowercased() else { return .failure(.invalidURL) }
        guard scheme == "http" || scheme == "https" else {
            return .failure(.unsupportedScheme(scheme))
        }
        guard let host = url.host, !host.isEmpty else { return .failure(.missingHost) }
        let bodyData: Data?
        switch method {
        case .get:
            bodyData = nil
        case .post, .put, .delete:
            let text = body ?? ""
            bodyData = text.isEmpty ? nil : Data(text.utf8)
        }
        let cleanHeaders = headers.filter { !$0.0.trimmingCharacters(in: .whitespaces).isEmpty }
        // Header names are case-insensitive and urlRequest
        // uses setValue, so a second "content-type" silently
        // replaced the first. Refuse duplicates at validation
        // time, where the editor already shows the reason.
        var seenKeys: Set<String> = []
        for (key, _) in cleanHeaders {
            let lowered = key.lowercased()
            if seenKeys.contains(lowered) { return .failure(.duplicateHeader(key)) }
            seenKeys.insert(lowered)
        }
        return .success(ApiRequestSpec(method: method, url: url, headers: cleanHeaders, body: bodyData))
    }

    // MARK: - Smart Detection

    public enum DetectedContent: String, Sendable, Equatable {
        case json, base64, url, jwt, uuid

        /// Full tool name shown on the "Open in …" button.
        public var toolName: String {
            switch self {
            case .json: return "JSON"
            case .base64: return "Base64"
            case .url: return "URL"
            case .jwt: return "JWT"
            case .uuid: return "UUID"
            }
        }
    }

    public struct SmartSuggestion: Sendable, Equatable {
        public let kind: DetectedContent
        public let reason: String

        public init(kind: DetectedContent, reason: String) {
            self.kind = kind
            self.reason = reason
        }
    }

    /// The single best tool for `text`, or nil when nothing fits.
    /// Never suggests a tool for empty / whitespace-only input.
    /// Priority: JWT > URL > JSON > UUID > Base64, so a JWT is not
    /// misread as Base64 and a URL is not misread as JSON.
    public static func suggestTool(for text: String) -> SmartSuggestion? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if isJWT(trimmed) {
            return SmartSuggestion(kind: .jwt, reason: "looks like a JSON Web Token (three Base64URL parts)")
        }
        if isURL(trimmed) {
            return SmartSuggestion(kind: .url, reason: "looks like a web URL")
        }
        if isJSON(trimmed) {
            return SmartSuggestion(kind: .json, reason: "looks like JSON")
        }
        if isUUID(trimmed) {
            return SmartSuggestion(kind: .uuid, reason: "looks like a UUID")
        }
        if isBase64(trimmed) {
            return SmartSuggestion(kind: .base64, reason: "looks like Base64-encoded text")
        }
        return nil
    }

    public static func isJSON(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{" || trimmed.first == "[" else { return false }
        guard let data = trimmed.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: data)) != nil
    }

    public static func isURL(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(" ") else { return false }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else { return false }
        return true
    }

    public static func isUUID(_ text: String) -> Bool {
        UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
    }

    public static func isJWT(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.split(separator: ".").count == 3 else { return false }
        guard let decoded = DevTools.decodeJWT(trimmed) else { return false }
        // Both segments must decode to JSON objects; a token whose header
        // or payload is not JSON is not a JWT the viewer can show.
        return decoded.header != nil && decoded.payload != nil
    }

    /// Strict Base64: canonical alphabet, correct padding, decodes to
    /// valid UTF-8 with no control characters, and re-encodes to exactly
    /// the same string. The round-trip check is what stops ordinary
    /// words of the right length ("testtest") being flagged as encoded.
    /// Whitespace anywhere is ignored first (matching
    /// DevTools.base64Decode): line-wrapped Base64 is still Base64,
    /// and Smart Detection must offer it instead of missing it. The
    /// strict checks then run on the compacted string, so wrapping
    /// cannot smuggle a non-canonical blob past the round-trip check.
    public static func isBase64(_ text: String) -> Bool {
        let compact = text.filter { !$0.isWhitespace }
        guard compact.count >= 8, compact.count % 4 == 0 else { return false }
        let alphabet = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")
        guard compact.unicodeScalars.allSatisfy({ alphabet.contains($0) }) else { return false }
        guard let data = Data(base64Encoded: compact),
              let decoded = String(data: data, encoding: .utf8) else { return false }
        // No control characters other than tab / newline / carriage return.
        guard decoded.unicodeScalars.allSatisfy({ scalar in
            scalar.value >= 0x20 || scalar.value == 0x09 || scalar.value == 0x0A || scalar.value == 0x0D
        }) else { return false }
        // Canonical round-trip: padding and alphabet must be exactly right.
        return Data(decoded.utf8).base64EncodedString() == compact
    }
}

// MARK: - Pure-Swift hashes

/// SHA-256 (FIPS 180-4). Constants derived from cube roots of the first
/// 64 primes and square roots of the first 8 primes, per the standard.
private enum SHA256 {
    private static let primes: [Int] = [
        2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47, 53, 59, 61,
        67, 71, 73, 79, 83, 89, 97, 101, 103, 107, 109, 113, 127, 131, 137, 139,
        149, 151, 157, 163, 167, 173, 179, 181, 191, 193, 197, 199, 211, 223, 227,
        229, 233, 239, 241, 251, 257, 263, 269, 271, 277, 281, 283, 293, 307, 311
    ] // 64 primes: SHA-256 needs exactly 64 round constants.

    /// First 32 bits of the fractional parts of the cube roots of the
    /// first 64 primes.
    private static let k: [UInt32] = primes.map { prime in
        let root = pow(Double(prime), 1.0 / 3.0)
        return UInt32((root - floor(root)) * 4294967296.0)
    }

    /// First 32 bits of the fractional parts of the square roots of the
    /// first 8 primes.
    private static let initialH: [UInt32] = Array(primes.prefix(8)).map { prime in
        let root = sqrt(Double(prime))
        return UInt32((root - floor(root)) * 4294967296.0)
    }

    private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x >> n) | (x << (32 - n))
    }

    static func digest(_ data: Data) -> [UInt8] {
        var bytes = [UInt8](data)
        let bitLength = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLength >> UInt64(shift)) & 0xFF))
        }
        var h = initialH
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let o = chunkStart + i * 4
                w[i] = (UInt32(bytes[o]) << 24) | (UInt32(bytes[o + 1]) << 16)
                     | (UInt32(bytes[o + 2]) << 8) | UInt32(bytes[o + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        var out: [UInt8] = []
        out.reserveCapacity(32)
        for word in h {
            out.append(UInt8((word >> 24) & 0xFF))
            out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF))
            out.append(UInt8(word & 0xFF))
        }
        return out
    }
}

/// SHA-1 (FIPS 180-4).
private enum SHA1 {
    private static let initialH: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]

    private static func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x << n) | (x >> (32 - n))
    }

    static func digest(_ data: Data) -> [UInt8] {
        var bytes = [UInt8](data)
        let bitLength = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLength >> UInt64(shift)) & 0xFF))
        }
        var h = initialH
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 80)
            for i in 0..<16 {
                let o = chunkStart + i * 4
                w[i] = (UInt32(bytes[o]) << 24) | (UInt32(bytes[o + 1]) << 16)
                     | (UInt32(bytes[o + 2]) << 8) | UInt32(bytes[o + 3])
            }
            for i in 16..<80 {
                w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1)
            }
            var (a, b, c, d, e) = (h[0], h[1], h[2], h[3], h[4])
            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                switch i {
                case 0..<20:
                    f = (b & c) | (~b & d); k = 0x5A827999
                case 20..<40:
                    f = b ^ c ^ d; k = 0x6ED9EBA1
                case 40..<60:
                    f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
                default:
                    f = b ^ c ^ d; k = 0xCA62C1D6
                }
                let temp = rotl(a, 5) &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = rotl(b, 30); b = a; a = temp
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c
            h[3] = h[3] &+ d; h[4] = h[4] &+ e
        }
        var out: [UInt8] = []
        out.reserveCapacity(20)
        for word in h {
            out.append(UInt8((word >> 24) & 0xFF))
            out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF))
            out.append(UInt8(word & 0xFF))
        }
        return out
    }
}

/// MD5 (RFC 1321). K constants derived from sines, per the standard.
private enum MD5 {
    /// Per-round left-rotate amounts.
    private static let s: [UInt32] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
    ]

    /// K[i] = floor(2^32 * abs(sin(i + 1))).
    private static let k: [UInt32] = (1...64).map { i in
        UInt32(abs(sin(Double(i))) * 4294967296.0)
    }

    private static func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x << n) | (x >> (32 - n))
    }

    static func digest(_ data: Data) -> [UInt8] {
        var bytes = [UInt8](data)
        let bitLength = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        // MD5 appends the length little-endian (unlike SHA).
        for shift in stride(from: 0, through: 56, by: 8) {
            bytes.append(UInt8((bitLength >> UInt64(shift)) & 0xFF))
        }
        var (a0, b0, c0, d0): (UInt32, UInt32, UInt32, UInt32) =
            (0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476)
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            var m = [UInt32](repeating: 0, count: 16)
            for i in 0..<16 {
                let o = chunkStart + i * 4
                m[i] = UInt32(bytes[o]) | (UInt32(bytes[o + 1]) << 8)
                     | (UInt32(bytes[o + 2]) << 16) | (UInt32(bytes[o + 3]) << 24)
            }
            var (a, b, c, d) = (a0, b0, c0, d0)
            for i in 0..<64 {
                var f: UInt32
                var g: Int
                switch i / 16 {
                case 0:
                    f = (b & c) | (~b & d); g = i
                case 1:
                    f = (d & b) | (~d & c); g = (5 * i + 1) % 16
                case 2:
                    f = b ^ c ^ d; g = (3 * i + 5) % 16
                default:
                    f = c ^ (b | ~d); g = (7 * i) % 16
                }
                f = f &+ a &+ k[i] &+ m[g]
                a = d; d = c; c = b
                b = b &+ rotl(f, s[i])
            }
            a0 = a0 &+ a; b0 = b0 &+ b; c0 = c0 &+ c; d0 = d0 &+ d
        }
        var out: [UInt8] = []
        out.reserveCapacity(16)
        for word in [a0, b0, c0, d0] {
            out.append(UInt8(word & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF))
            out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 24) & 0xFF))
        }
        return out
    }
}
