import Foundation

/// Live synced lyrics for the Spotify track, from LRCLIB
/// (lrclib.net — free, no API key). Fetched per track, cached for
/// the session (capped), network off-main. Only active while Home
/// is on screen; the hover peek never shows lyrics. A network or
/// server failure is NOT "no lyrics": it is shown as unavailable,
/// never cached, and retried after a cooldown — only a genuine
/// LRCLIB not-found is cached as notFound.
final class LyricsService: ObservableObject, @unchecked Sendable {
    struct Line: Identifiable, Equatable {
        var id: Int
        var time: Double?   // nil for unsynced (plain) lyrics
        var text: String
    }

    enum State: Equatable {
        case idle
        case loading
        case synced([Line])
        case plain([Line])
        case instrumental
        case notFound
        /// Network/server failure: distinct from a true
        /// not-found, and never stored in the cache.
        case unavailable
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var trackKey: String?

    private var cache: [String: State] = [:]
    /// Insertion order for cache eviction (oldest first).
    private var cacheOrder: [String] = []
    private static let cacheCap = 50
    /// Last transient failure per key, for the retry cooldown.
    /// Pruned to the same cap; failures are never cached as
    /// results, only remembered long enough to avoid hammering
    /// LRCLIB on every track-position publish.
    private var failedAt: [String: Date] = [:]
    private static let failureCooldown: TimeInterval = 60
    private var fetchingKey: String?
    private var isActive = false
    private var currentTrack: MediaService.Track?

    /// Delete-all-data: forget every cached lyric and failure.
    /// An in-flight fetch may still land for the current track;
    /// it re-derives from the live track, like a fresh launch.
    func clearCache() {
        cache.removeAll()
        cacheOrder.removeAll()
        failedAt.removeAll()
        if state != .loading { state = .idle }
    }

    /// Home appeared/disappeared. Fetching only happens while active.
    func setActive(_ active: Bool) {
        isActive = active
        if active { fetchIfNeeded() }
    }

    func trackChanged(_ track: MediaService.Track?) {
        currentTrack = track
        let key = track.map(Self.key(for:))
        if key != trackKey {
            trackKey = key
            if let key, let cached = cache[key] {
                state = cached
            } else if let key, let failed = failedAt[key],
                      Date().timeIntervalSince(failed)
                        < Self.failureCooldown {
                state = .unavailable
            } else {
                state = .idle
            }
        }
        fetchIfNeeded()
    }

    /// Duration clamped in Double space before any Int use:
    /// finite, 0...7 days.
    private static func safeDuration(_ track: MediaService.Track) -> Double {
        let raw = track.durationSeconds
        return raw.isFinite ? min(max(raw, 0), 604_800) : 0
    }

    private static func key(for track: MediaService.Track) -> String {
        track.id.isEmpty
            ? "\(track.title)|\(track.artist)|\(Int(safeDuration(track)))"
            : track.id
    }

    private func storeInCache(_ result: State, for key: String) {
        if cache[key] == nil { cacheOrder.append(key) }
        cache[key] = result
        while cacheOrder.count > Self.cacheCap {
            let oldest = cacheOrder.removeFirst()
            cache[oldest] = nil
        }
    }

    private func fetchIfNeeded() {
        guard isActive, let track = currentTrack,
              let key = trackKey, cache[key] == nil,
              fetchingKey != key else { return }
        if let failed = failedAt[key],
           Date().timeIntervalSince(failed) < Self.failureCooldown {
            return
        }
        fetchingKey = key
        state = .loading
        fetch(track: track) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.fetchingKey == key { self.fetchingKey = nil }
                switch result {
                case .resolved(let resolved):
                    self.failedAt[key] = nil
                    self.storeInCache(resolved, for: key)
                    if self.trackKey == key { self.state = resolved }
                case .transientFailure:
                    // Not cached as a result: shown as
                    // unavailable, retried after the cooldown
                    // (the next track publish or re-show).
                    self.failedAt[key] = Date()
                    if self.failedAt.count > Self.cacheCap,
                       let oldest = self.failedAt
                           .min(by: { $0.value < $1.value })?.key {
                        self.failedAt[oldest] = nil
                    }
                    if self.trackKey == key { self.state = .unavailable }
                }
            }
        }
    }

    /// A fetch either resolves to a real answer (including a
    /// genuine not-found) or fails transiently (offline, timeout,
    /// rate limit, server error) and must not be cached.
    private enum FetchResult {
        case resolved(State)
        case transientFailure
    }

    // MARK: - LRCLIB

    private struct Response: Decodable {
        var trackName: String?
        var artistName: String?
        var duration: Double?
        var instrumental: Bool?
        var plainLyrics: String?
        var syncedLyrics: String?
    }

    private func fetch(track: MediaService.Track,
                       completion: @escaping @Sendable (FetchResult) -> Void) {
        var components = URLComponents(string: "https://lrclib.net/api/get")!
        components.queryItems = [
            URLQueryItem(name: "track_name", value: track.title),
            URLQueryItem(name: "artist_name", value: track.artist),
            URLQueryItem(name: "album_name", value: track.album),
            URLQueryItem(name: "duration",
                         value: String(Int(Self.safeDuration(track).rounded()))),
        ]
        guard let url = components.url else {
            completion(.transientFailure)
            return
        }
        request(url) { [weak self] data, status in
            guard let self else { return }
            if status == 200, let data,
               let decoded = try? JSONDecoder().decode(Response.self, from: data),
               let state = Self.state(from: decoded) {
                completion(.resolved(state))
                return
            }
            // Offline/timeout (no status), rate limit or server
            // error: transient. Do not fall through to search and
            // do not cache this as "no lyrics".
            if status == 0 || status == 429 || status >= 500 {
                completion(.transientFailure)
                return
            }
            // 404 (exact match not found) or another client error,
            // or a 200 with no usable lyrics: search and take the
            // closest duration.
            self.search(track: track, completion: completion)
        }
    }

    private func search(track: MediaService.Track,
                        completion: @escaping @Sendable (FetchResult) -> Void) {
        var components = URLComponents(string: "https://lrclib.net/api/search")!
        components.queryItems = [
            URLQueryItem(name: "track_name", value: track.title),
            URLQueryItem(name: "artist_name", value: track.artist),
        ]
        guard let url = components.url else {
            completion(.transientFailure)
            return
        }
        request(url) { data, status in
            if status == 404 {
                completion(.resolved(.notFound))
                return
            }
            guard status == 200, let data,
                  let results = try? JSONDecoder().decode([Response].self, from: data)
            else {
                // No response, rate limit, server error or a
                // malformed body: transient, never notFound.
                completion(.transientFailure)
                return
            }
            guard !results.isEmpty else {
                completion(.resolved(.notFound))
                return
            }
            let duration = Self.safeDuration(track)
            func clean(_ value: Double?) -> Double {
                guard let value, value.isFinite else { return 0 }
                return min(max(value, 0), 604_800)
            }
            let best = results.min {
                abs(clean($0.duration) - duration)
                    < abs(clean($1.duration) - duration)
            }
            // Reject wild duration mismatches (wrong song/version).
            if let best, let bestDuration = best.duration,
               bestDuration.isFinite,
               abs(bestDuration - duration) > 15,
               duration > 0 {
                completion(.resolved(.notFound))
                return
            }
            completion(.resolved(best.flatMap(Self.state(from:)) ?? .notFound))
        }
    }

    /// Completion carries the HTTP status (0 = no response at
    /// all) so callers can tell a true not-found from a network
    /// or server failure.
    private func request(_ url: URL,
                         completion: @escaping @Sendable (Data?, Int) -> Void) {
        var request = URLRequest(url: url)
        request.setValue("NotchDesk/1.0 (https://github.com/aasshhuuttoosshh17-star/NotchDesk)",
                         forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 12
        URLSession.shared.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            completion(error == nil ? data : nil, status)
        }.resume()
    }

    private static func state(from response: Response) -> State? {
        if response.instrumental == true { return .instrumental }
        if let synced = response.syncedLyrics, !synced.isEmpty {
            let lines = parseLRC(synced)
            if !lines.isEmpty { return .synced(lines) }
        }
        if let plain = response.plainLyrics, !plain.isEmpty {
            let lines = plain
                .components(separatedBy: .newlines)
                .enumerated()
                .map { Line(id: $0.offset, time: nil, text: $0.element) }
            if !lines.isEmpty { return .plain(lines) }
        }
        return nil
    }

    /// Parses "[mm:ss.xx] text" lines. Lines may carry several
    /// timestamps; each becomes its own entry. Sorted by time.
    static func parseLRC(_ text: String) -> [Line] {
        var parsed: [(time: Double, text: String)] = []
        for rawLine in text.components(separatedBy: .newlines) {
            var rest = Substring(rawLine)
            var times: [Double] = []
            while rest.hasPrefix("["),
                  let close = rest.firstIndex(of: "]") {
                let stamp = rest[rest.index(after: rest.startIndex)..<close]
                guard let time = parseTimestamp(stamp) else { break }
                times.append(time)
                rest = rest[rest.index(after: close)...]
            }
            guard !times.isEmpty else { continue }
            let lyric = rest.trimmingCharacters(in: .whitespaces)
            for time in times {
                parsed.append((time, lyric))
            }
        }
        return parsed
            .sorted { $0.time < $1.time }
            .enumerated()
            .map { Line(id: $0.offset, time: $0.element.time,
                        text: $0.element.text) }
    }

    private static func parseTimestamp(_ stamp: Substring) -> Double? {
        // mm:ss, mm:ss.xx or mm:ss.xxx — digits only, so signs,
        // exponents, "nan" and "inf" (all of which Double would
        // otherwise accept) are rejected outright.
        let parts = stamp.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              !parts[0].isEmpty,
              parts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              !parts[1].isEmpty,
              parts[1].allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "." }),
              parts[1].filter({ $0 == "." }).count <= 1,
              let minutes = Double(parts[0]),
              let seconds = Double(parts[1]),
              minutes.isFinite, seconds.isFinite,
              minutes >= 0, seconds >= 0, seconds < 60 else { return nil }
        let total = minutes * 60 + seconds
        // Reject absurd stamps (over a day) rather than letting
        // them poison line ordering/highlighting.
        guard total.isFinite, total >= 0, total <= 86_400 else { return nil }
        return total
    }

    /// Index of the line being sung at `position` (last line whose
    /// timestamp has passed), or nil before the first line.
    static func currentLineIndex(in lines: [Line], position: Double) -> Int? {
        var low = 0
        var high = lines.count - 1
        var result: Int?
        while low <= high {
            let mid = (low + high) / 2
            if let time = lines[mid].time, time <= position {
                result = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return result
    }
}
