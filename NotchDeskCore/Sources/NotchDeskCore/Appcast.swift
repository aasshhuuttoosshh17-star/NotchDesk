import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Sparkle appcast parsing + update decision.
/// Pure logic only: no Sparkle, no network, no AppKit. The app
/// target (`UpdateService`) owns the Sparkle controller and the
/// network; this file decides, from a downloaded feed, whether
/// there is an update worth offering — so the decision is unit
/// testable without a feed, a signature, or a download.
/// Feed format: Sparkle 2 appcast (RSS 2.0 with the
/// `http://www.andymatuschak.org/xml-namespaces/sparkle`
/// Namespace). An item is usable only when it has an enclosure
/// with a URL and a parseable `sparkle:shortVersionString`; an
/// item without either is skipped, never offered. The EdDSA
/// signature (`sparkle:edSignature`) is *recorded* here, not
/// verified — Sparkle itself verifies it before installing, and
/// the service refuses to check at all when no public key is
/// configured (see UpdateService).
public enum Appcast {

    // MARK: - Versions

    /// A dotted numeric version ("1.2.3", "26.0", "42"). Compared
    /// component-wise, missing components counting as 0, so "1.0"
    /// == "1.0.0" and "1.10" > "1.9". A non-numeric suffix
    /// ("1.0-beta") is kept as `prerelease` and sorts *below*
    /// the same version without one, so a beta never outranks
    /// its own release. Anything with no leading number at all
    /// ("latest") is invalid — it can never be compared, so it
    /// can never be offered as an update.
    public struct Version: Comparable, Equatable, Hashable, Sendable {
        public let raw: String
        /// Numeric components, e.g. [1, 2, 3]. Empty when invalid.
        public let components: [Int]
        /// Suffix after the numeric part, e.g. "beta" in "1.0-beta".
        public let prerelease: String?
        public var isValid: Bool { !components.isEmpty }

        public init(_ raw: String) {
            self.raw = raw
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // Numeric prefix: digits and dots from the start.
            var numericEnd = trimmed.startIndex
            while numericEnd < trimmed.endIndex,
                  trimmed[numericEnd].isNumber || trimmed[numericEnd] == "." {
                numericEnd = trimmed.index(after: numericEnd)
            }
            let numericPart = String(trimmed[..<numericEnd])
            let suffix = String(trimmed[numericEnd...])
                .trimmingCharacters(in: CharacterSet(charactersIn: "-._"))
            // Strict numeric components. Every dot-separated
            // part of the numeric prefix must be a plain integer —
            // an empty part ("1..2", "1.") or a part too large for
            // int is invalid, not silently dropped. The old
            // compactMap turned "1..2" into [1, 2] and an
            // overflowing component into nothing, so a hand-edited
            // feed was silently misread and the misread version
            // drove the update decision. A non-numeric tail
            // ("1.x") never reaches here as a suffix: the scan
            // stops at "x", so the numeric part is "1." — invalid
            // for its empty trailing part. The raw string is kept
            // so the UI never shows a re-formatted version.
            let rawComponents = numericPart.split(separator: ".", omittingEmptySubsequences: false)
            var parsed: [Int] = []
            var invalid = false
            for part in rawComponents {
                guard let value = Int(part) else { invalid = true; break }
                parsed.append(value)
            }
            self.components = invalid ? [] : parsed
            self.prerelease = suffix.isEmpty ? nil : suffix
        }

        /// Equality is ordering-equality, not string-equality:
        /// "1.0" == "1.0.0" (missing components count as 0), so
        /// `==` agrees with `<` — a build-only update inside
        /// "1.0" vs "1.0.0" is still detected as newer by build.
        /// The synthesised == would have compared the component
        /// arrays directly and said "1.0"!= "1.0.0", which would
        /// have hidden exactly that update.
        public static func == (lhs: Version, rhs: Version) -> Bool {
            !(lhs < rhs) && !(rhs < lhs)
        }

        /// Hashable must agree with ==: "1.0" and "1.0.0" are
        /// equal, so they must hash equal too — the synthesised
        /// hash (over the raw component arrays) would not. Trailing
        /// zeros are stripped before hashing, so [1, 0] and
        /// [1, 0, 0] hash the same; the prerelease is hashed in its
        /// normalised form, so "beta.02" and "beta.2" —
        /// equal by comparison — hash equal too.
        public func hash(into hasher: inout Hasher) {
            var comps = components
            while comps.last == 0 { comps.removeLast() }
            hasher.combine(comps)
            hasher.combine(normalizedPrerelease)
        }

        /// The prerelease with numeric segments canonicalised
        /// ("beta.02" → "beta.2"), so == and hash agree.
        private var normalizedPrerelease: String? {
            guard let prerelease else { return nil }
            return prerelease.split(separator: ".").map { part in
                if let value = Int(part) { return String(value) }
                return String(part)
            }.joined(separator: ".")
        }

        /// Compare prerelease strings segment by segment
        /// ("beta.2" < "beta.10"). A plain lexicographic compare
        /// says "beta.2" > "beta.10", which is wrong; numeric
        /// segments compare as numbers, a numeric segment sorts
        /// before a non-numeric one (the semver rule), and
        /// anything else compares lexicographically. A segment too
        /// large for Int falls back to lexicographic — feed
        /// versions are short, and generate_appcast never emits
        /// one. Fewer segments sorts first ("beta" < "beta.1").
        private static func prereleaseLessThan(_ lhs: String, _ rhs: String) -> Bool {
            let lParts = lhs.split(separator: ".").map(String.init)
            let rParts = rhs.split(separator: ".").map(String.init)
            for i in 0..<max(lParts.count, rParts.count) {
                if i >= lParts.count { return true }
                if i >= rParts.count { return false }
                let l = lParts[i], r = rParts[i]
                if l == r { continue }
                if let ln = Int(l), let rn = Int(r) { return ln < rn }
                if Int(l) != nil { return true }
                if Int(r) != nil { return false }
                return l < r
            }
            return false
        }

        public static func < (lhs: Version, rhs: Version) -> Bool {
            let count = max(lhs.components.count, rhs.components.count)
            for i in 0..<count {
                let l = i < lhs.components.count ? lhs.components[i] : 0
                let r = i < rhs.components.count ? rhs.components[i] : 0
                if l != r { return l < r }
            }
            // Same numbers: a prerelease is older than the release.
            switch (lhs.prerelease, rhs.prerelease) {
            case (nil, nil): return false
            case (nil, _): return false
            case (_, nil): return true
            case let (l?, r?): return prereleaseLessThan(l, r)
            }
        }
    }

    // MARK: - Feed items

    /// one `<item>` in the appcast. `version` is the display
    /// version (`sparkle:shortVersionString`); `build` is the
    /// build number (`sparkle:version`) used as the tie-breaker
    /// when two items share a display version.
    public struct Item: Equatable, Sendable {
        public var title: String
        public var version: Version
        /// Raw `sparkle:version` (build number), e.g. "42".
        public var build: String
        public var buildVersion: Version { Version(build) }
        /// Download URL from the enclosure.
        public var downloadURL: URL
        public var length: Int64?
        /// EdDSA signature from the enclosure. Nil means the item
        /// is unsigned — Sparkle refuses to install it, and the
        /// service must never present it as installable.
        public var edSignature: String?
        /// Minimum macOS version the item needs, if stated
        /// (enclosure attribute or `<sparkle:minimumSystemVersion>`
        /// Element). Nil means "no requirement stated".
        public var minimumSystemVersion: Version?
        /// Maximum macOS version the item supports, if stated
        /// (enclosure attribute or `<sparkle:maximumSystemVersion>`
        /// element). Sparkle refuses to offer an item to a Mac
        /// running a newer macOS than this, so the decision must
        /// honour it too — offering it would be a dead end.
        /// Nil means "no ceiling stated".
        public var maximumSystemVersion: Version?
        /// True when any enclosure of the item is a delta from
        /// another build (`sparkle:deltaFrom` present). Deltas are
        /// sparkle's business — the decision here is the same
        /// either way — but the UI says a delta is available.
        /// The download URL stays the full file: a delta
        /// enclosure never replaces it (see the parser).
        public var isDelta: Bool
        public var publicationDate: Date?
        /// Release-notes links by language tag, from
        /// `<sparkle:releaseNotesLink xml:lang="…">`. An item with
        /// no link has no notes to show; the UI says so instead of
        /// showing another version's notes.
        public var releaseNotesLinks: [String: URL]
        /// `<description>` fallback notes (feed's default language).
        public var descriptionNotes: String?

        public init(title: String, version: Version, build: String, downloadURL: URL) {
            self.title = title
            self.version = version
            self.build = build
            self.downloadURL = downloadURL
            self.length = nil
            self.edSignature = nil
            self.minimumSystemVersion = nil
            self.maximumSystemVersion = nil
            self.isDelta = false
            self.publicationDate = nil
            self.releaseNotesLinks = [:]
            self.descriptionNotes = nil
        }

        /// The release-notes link for the user's language, in
        /// sparkle's own order: exact tag ("en-GB"), then the
        /// primary subtag ("en"), then English, then the
        /// untagged (default-language) link, then any
        /// link at all. Nil when the item carries no notes link.
        public func releaseNotesLink(preferredLanguages: [String]) -> URL? {
            for tag in preferredLanguages {
                if let url = releaseNotesLinks[tag] { return url }
                let primary = tag.split(separator: "-").first.map(String.init)
                if let primary, let url = releaseNotesLinks[primary] { return url }
            }
            if let url = releaseNotesLinks["en"] { return url }
            // An untagged link is the feed's default-
            // language notes — it is a real answer, not a
            // last resort, so it is consulted before the
            // sorted any-link fallback.
            if let url = releaseNotesLinks[""] { return url }
            return releaseNotesLinks.values.sorted { $0.absoluteString < $1.absoluteString }.first
        }
    }

    /// What went wrong parsing a feed. The service turns these
    /// into plain-language state, never a raw error string.
    public enum ParseError: Error, Equatable {
        case invalidXML(String)
        case notAFeed
    }

    /// Parse an appcast. Returns the usable items, newest first
    /// (by version, then build). Items that cannot be offered —
    /// no enclosure, no URL, no parseable short version — are
    /// skipped and counted in `skipped`, so a feed that lists
    /// three versions but only one usable item does not silently
    /// look like a feed with one version.
    public static func parse(_ data: Data) -> Result<(items: [Item], skipped: Int), ParseError> {
        let parser = AppcastParser(data: data)
        return parser.parse()
    }

    /// The update decision. Returns the newest item that is
    /// actually an update for this Mac, or nil when there is
    /// none. An item counts only when:
    /// - its version is newer than the running version, or the
    /// same version with a newer build number;
    /// - it has no prerelease suffix (stable channel only
    /// in v1 — a beta is never offered as an ordinary update);
    /// - its minimum system version (if stated and parseable)
    /// Is not above the running macOS version;
    /// - it has an EdDSA signature (an unsigned item can never
    /// be installed by Sparkle, so offering it would be a dead
    /// end — see "update failed" with a way back).
    /// Items are considered newest-first, so the first eligible
    /// item wins. `skipped` counts the items that were newer
    /// but ineligible, for the service's diagnostics.
    /// `systemTooOld` is the newest item that is newer
    /// and signed but needs a newer macOS than this Mac runs —
    /// or nil when no such item exists. It is reported even when
    /// an eligible older item wins, so Settings can say "Version
    /// 1.2 needs macOS 27" instead of a misleading "up to
    /// date". An unsigned item is never reported here: it can
    /// never be installed anyway, so an unsigned-only feed still
    /// reads "up to date" (pinned by
    /// testUnsignedOnlyFeedIsUpToDateNeverOffered).
    public static func newestUpdate(
        in items: [Item],
        currentVersion: Version,
        currentBuild: String?,
        runningSystemVersion: Version
    ) -> (item: Item?, skipped: Int, systemTooOld: (version: Version, minimumSystemVersion: Version)?) {
        let sorted = items.sorted {
            if $0.version != $1.version { return $0.version > $1.version }
            return $0.buildVersion > $1.buildVersion
        }
        var skipped = 0
        var systemTooOld: (version: Version, minimumSystemVersion: Version)? = nil
        // Sparkle decides by build number (`sparkle:version`
        // against CFBundleVersion), not by the display version:
        // an item whose short version is newer but whose build
        // is not newer than the running build is one Sparkle
        // will refuse to offer. Never advertise it here either.
        // An item with no build stated falls back to its display
        // version, as Sparkle does.
        let runningBuild = currentBuild.map(Version.init)
        for item in sorted {
            let effectiveBuild = item.build.isEmpty ? item.version : item.buildVersion
            let buildIsNewer: Bool
            if let runningBuild, runningBuild.isValid {
                guard effectiveBuild.isValid else {
                    // A build Sparkle cannot compare can never
                    // be offered; count it only if it otherwise
                    // looked newer, so diagnostics stay honest.
                    if item.version > currentVersion { skipped += 1 }
                    continue
                }
                buildIsNewer = effectiveBuild > runningBuild
            } else {
                buildIsNewer = true
            }
            let isNewer: Bool
            if item.version > currentVersion {
                isNewer = buildIsNewer
            } else if item.version == currentVersion {
                isNewer = buildIsNewer
                    && (runningBuild?.isValid == true
                        || effectiveBuild > currentVersion)
            } else {
                isNewer = false
            }
            guard isNewer else { continue }
            // Stable channel only in v1 (D-F26-2) — a
            // prerelease is never offered as an ordinary update.
            // Version("1.2-beta") > Version("1.1"), so without
            // this a signed beta in the default feed would be
            // offered to every user with no opt-in and no
            // downgrade path (Sparkle will not downgrade a user
            // from 1.2-beta back to 1.1). Counted in `skipped`,
            // like the other ineligible items.
            guard item.version.prerelease == nil else { skipped += 1; continue }
            // Signed only, before the system-version check: an
            // unsigned item is ineligible for the signature
            // reason, and must not be reported as system-blocked.
            // An empty/whitespace signature is not a signature —
            // `sparkle:edSignature=""` in a hand-edited feed used
            // to count as signed here while Sparkle refused it.
            let signature = item.edSignature?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let signature, !signature.isEmpty else {
                skipped += 1
                continue
            }
            if let maximum = item.maximumSystemVersion {
                guard maximum.isValid else {
                    // An unparseable ceiling must not install on
                    // an unknown OS — skip it, do not guess.
                    skipped += 1
                    continue
                }
                if runningSystemVersion > maximum {
                    // This Mac's macOS is newer than the item
                    // supports; Sparkle will not offer it.
                    skipped += 1
                    continue
                }
            }
            guard let minimum = item.minimumSystemVersion else {
                // No requirement stated: eligible.
                return (item, skipped, systemTooOld)
            }
            guard minimum.isValid else {
                // A requirement that cannot be parsed must not
                // install on an unknown OS — skip it, do not guess.
                skipped += 1
                continue
            }
            if minimum > runningSystemVersion {
                // Newest-first, so the first one recorded is
                // the newest version this Mac cannot run.
                if systemTooOld == nil { systemTooOld = (item.version, minimum) }
                skipped += 1
                continue
            }
            return (item, skipped, systemTooOld)
        }
        return (nil, skipped, systemTooOld)
    }
}

/// XMLParser delegate for the appcast. RSS only: anything that is
/// not `<rss><channel><item>` is `notAFeed`. Element and attribute
/// names arrive with their prefixes ("sparkle:releaseNotesLink",
/// "xml:lang"), which is what this parser matches on — Sparkle's
/// own namespace prefix is `sparkle` by convention, and the
/// appcast template the project ships uses it.
private final class AppcastParser: NSObject, XMLParserDelegate {
    private let data: Data
    private var items: [Appcast.Item] = []
    private var skipped = 0
    private var parseError: Appcast.ParseError?
    private var inChannel = false
    private var inItem = false
    private var currentText = ""

    // Per-item scratch state.
    private var title = ""
    private var enclosureURL: String?
    private var enclosureVersion: String?
    private var enclosureShortVersion: String?
    private var enclosureSignature: String?
    private var enclosureLength: Int64?
    private var enclosureMinimumSystemVersion: String?
    private var enclosureMaximumSystemVersion: String?
    private var enclosureIsDelta = false
    /// Whether the CHOSEN enclosure (above) is itself a
    /// delta. A delta-first feed used to win by order — the
    /// first enclosure's URL became the download, so the item
    /// pointed at a delta file. Now a full enclosure always
    /// replaces a provisional delta choice, whatever the order.
    private var chosenEnclosureIsDelta = false
    private var minimumSystemVersionElement: String?
    private var maximumSystemVersionElement: String?
    private var releaseNotesLinks: [String: URL] = [:]
    private var descriptionNotes: String?
    private var publicationDate: Date?
    /// The xml:lang of the release-notes link currently being
    /// read. XMLParser gives attributes only in didStartElement,
    /// while the URL text arrives later — so the language is
    /// parked here between the two callbacks.
    private var pendingReleaseNotesLanguage: String?

    /// The elements whose character data this parser
    /// consumes. Only these reset `currentText` on start (and
    /// clear it on end). A nested element inside one of them
    /// (e.g. `<b>` inside a `<description>`) must NOT reset
    /// it — the old code reset on every start element, so
    /// "Text <b>bold</b> more" became only "more".
    private static let textElements: Set<String> = [
        "title", "sparkle:releaseNotesLink", "sparkle:minimumSystemVersion",
        "sparkle:maximumSystemVersion", "description", "pubDate"
    ]
    /// Open text-consuming elements. > 0 while inside one (e.g.
    /// Inside a <description> with nested markup) — a nested
    /// start/end must not touch currentText.
    private var textDepth = 0

    init(data: Data) {
        self.data = data
    }

    func parse() -> Result<(items: [Appcast.Item], skipped: Int), Appcast.ParseError> {
        let xml = XMLParser(data: data)
        xml.delegate = self
        xml.shouldProcessNamespaces = false
        guard xml.parse() else {
            return .failure(.invalidXML(xml.parserError?.localizedDescription ?? "Unknown XML error"))
        }
        if let error = parseError { return .failure(error) }
        guard inChannel || !items.isEmpty else { return .failure(.notAFeed) }
        let sorted = items.sorted {
            if $0.version != $1.version { return $0.version > $1.version }
            return $0.buildVersion > $1.buildVersion
        }
        return .success((sorted, skipped))
    }

    // MARK: XMLParserDelegate

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        // Only a text-consuming element resets the
        // accumulator — and only when not already inside one
        // (nested markup inside a <description> accumulates
        // into the same text).
        if Self.textElements.contains(elementName) {
            if textDepth == 0 { currentText = "" }
            textDepth += 1
        }
        switch elementName {
        case "channel":
            inChannel = true
        case "item":
            guard inChannel else { return }
            inItem = true
            // A malformed previous item must not leave a
            // text depth behind for this one.
            textDepth = 0
            currentText = ""
            title = ""
            enclosureURL = nil
            enclosureVersion = nil
            enclosureShortVersion = nil
            enclosureSignature = nil
            enclosureLength = nil
            enclosureMinimumSystemVersion = nil
            enclosureMaximumSystemVersion = nil
            enclosureIsDelta = false
            chosenEnclosureIsDelta = false
            minimumSystemVersionElement = nil
            maximumSystemVersionElement = nil
            releaseNotesLinks = [:]
            descriptionNotes = nil
            publicationDate = nil
            // A language parked by a release-notes link
            // outside any item (or left over from a malformed
            // previous item) must not leak into this item's links.
            pendingReleaseNotesLanguage = nil
        case "enclosure":
            guard inItem else { return }
            // An item can carry several enclosures: the full
            // download and delta enclosures (each with
            // Sparkle:deltaFrom). The item's download is the FULL
            // enclosure regardless of order — a delta-first feed
            // used to win by order and point the item at
            // A delta file. A delta is only the download when
            // no full enclosure exists at all (then Sparkle
            // applies it as a delta update). The delta flag is
            // OR-ed across all of them, so "a delta is available
            // for this version" survives even though the URL
            // stays the full file.
            let isDelta = attributeDict["sparkle:deltaFrom"] != nil
            enclosureIsDelta = enclosureIsDelta || isDelta
            if enclosureURL == nil || (!isDelta && chosenEnclosureIsDelta) {
                // All attributes are assigned together (missing
                // ones become nil) — a full enclosure replacing
                // A provisional delta must not inherit the
                // delta's length or signature.
                enclosureURL = attributeDict["url"]
                enclosureVersion = attributeDict["sparkle:version"]
                enclosureShortVersion = attributeDict["sparkle:shortVersionString"]
                enclosureSignature = attributeDict["sparkle:edSignature"]
                enclosureLength = attributeDict["length"].flatMap(Int64.init)
                enclosureMinimumSystemVersion = attributeDict["sparkle:minimumSystemVersion"]
                enclosureMaximumSystemVersion = attributeDict["sparkle:maximumSystemVersion"]
                chosenEnclosureIsDelta = isDelta
            }
        case "sparkle:releaseNotesLink":
            // The URL is the element text, which arrives later;
            // the language tag only exists in this call's
            // attribute dict, so park it until didEndElement.
            pendingReleaseNotesLanguage = attributeDict["xml:lang"]
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATAData: Data) {
        // Foundation delivers CDATA sections here, not via
        // foundCharacters — without this, a <description> wrapped
        // in CDATA (the common way to put a URL or HTML in it)
        // Reached didEndElement with an empty currentText and the
        // fallback notes were silently dropped. Accumulated the
        // same way as foundCharacters, so a description split
        // across CDATA and text still joins up.
        currentText += String(data: CDATAData, encoding: .utf8) ?? ""
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        guard inItem else { return }
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "title":
            // The first <title> inside an item is the item title;
            // A second one would be a nested element, which the
            // appcast format does not use.
            if title.isEmpty { title = text }
        case "sparkle:releaseNotesLink":
            if let url = URL(string: text), !text.isEmpty {
                // Xml:lang is read in didStartElement via the
                // attribute dict — but the delegate does not hand
                // it to didEndElement, so it is captured in a
                // stored property instead (see below).
                // An untagged link is the default-language
                // link — the first one wins, so two untagged
                // links do not silently overwrite each other.
                let key = pendingReleaseNotesLanguage ?? ""
                if key.isEmpty {
                    if releaseNotesLinks[""] == nil { releaseNotesLinks[""] = url }
                } else {
                    releaseNotesLinks[key] = url
                }
            }
            // Reset on EVERY link end, not only after a
            // successfully parsed one — an empty/invalid link
            // used to park its language onto the next link.
            pendingReleaseNotesLanguage = nil
        case "sparkle:minimumSystemVersion":
            minimumSystemVersionElement = text
        case "sparkle:maximumSystemVersion":
            maximumSystemVersionElement = text
        case "description":
            if descriptionNotes == nil { descriptionNotes = text.isEmpty ? nil : text }
        case "pubDate":
            publicationDate = AppcastParser.parseDate(text)
        case "item":
            finishItem()
            inItem = false
        default:
            break
        }
        // Only a text-consuming element's end clears the
        // accumulator. A nested element's end (e.g. </b> inside
        // A <description>) leaves it alone — the text belongs
        // to the enclosing element and is read when *it* ends.
        if Self.textElements.contains(elementName) {
            textDepth = max(0, textDepth - 1)
            currentText = ""
        } else if elementName == "item" {
            textDepth = 0
            currentText = ""
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        self.parseError = .invalidXML(parseError.localizedDescription)
    }

    private func finishItem() {
        guard let urlString = enclosureURL,
              let url = URL(string: urlString),
              let shortVersion = enclosureShortVersion,
              !shortVersion.isEmpty else {
            skipped += 1
            return
        }
        let version = Appcast.Version(shortVersion)
        guard version.isValid else { skipped += 1; return }
        var item = Appcast.Item(
            title: title.isEmpty ? "NotchDesk \(shortVersion)" : title,
            version: version,
            build: enclosureVersion ?? "",
            downloadURL: url)
        item.length = enclosureLength
        // An empty signature attribute is no signature at all.
        let signature = enclosureSignature?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        item.edSignature = (signature?.isEmpty == false) ? signature : nil
        item.isDelta = enclosureIsDelta
        item.publicationDate = publicationDate
        item.releaseNotesLinks = releaseNotesLinks
        item.descriptionNotes = descriptionNotes
        let minimumRaw = enclosureMinimumSystemVersion ?? minimumSystemVersionElement
        if let minimumRaw, !minimumRaw.isEmpty {
            item.minimumSystemVersion = Appcast.Version(minimumRaw)
        }
        let maximumRaw = enclosureMaximumSystemVersion ?? maximumSystemVersionElement
        if let maximumRaw, !maximumRaw.isEmpty {
            item.maximumSystemVersion = Appcast.Version(maximumRaw)
        }
        items.append(item)
    }

    /// RFC 822 dates ("Tue, 16 Dec 2026 10:00:00 +0000"), the
    /// format Sparkle's generate_appcast writes. A date that does
    /// not parse is nil, never a crash — the date is display-only.
    static func parseDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: text) { return date }
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.date(from: text)
    }
}
