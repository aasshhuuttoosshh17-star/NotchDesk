import Foundation

/// Live synced lyrics for the Spotify track, from LRCLIB
/// (lrclib.net — free, no API key). Fetched per track, cached for
/// the session, network off-main. Only active while Home is on
/// screen; the hover peek never shows lyrics.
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
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var trackKey: String?

    private var cache: [String: State] = [:]
    private var fetchingKey: String?
    private var isActive = false
    private var currentTrack: MediaService.Track?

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
            state = key.flatMap { cache[$0] } ?? .idle
        }
        fetchIfNeeded()
    }

    private static func key(for track: MediaService.Track) -> String {
        track.id.isEmpty
            ? "\(track.title)|\(track.artist)|\(Int(track.durationSeconds))"
            : track.id
    }

    private func fetchIfNeeded() {
        guard isActive, let track = currentTrack,
              let key = trackKey, cache[key] == nil,
              fetchingKey != key else { return }
        fetchingKey = key
        state = .loading
        fetch(track: track) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.cache[key] = result
                if self.fetchingKey == key { self.fetchingKey = nil }
                if self.trackKey == key { self.state = result }
            }
        }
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
                       completion: @escaping (State) -> Void) {
        var components = URLComponents(string: "https://lrclib.net/api/get")!
        components.queryItems = [
            URLQueryItem(name: "track_name", value: track.title),
            URLQueryItem(name: "artist_name", value: track.artist),
            URLQueryItem(name: "album_name", value: track.album),
            URLQueryItem(name: "duration",
                         value: String(Int(track.durationSeconds.rounded()))),
        ]
        guard let url = components.url else {
            completion(.notFound)
            return
        }
        request(url) { [weak self] data in
            guard let self else { return }
            if let data,
               let decoded = try? JSONDecoder().decode(Response.self, from: data),
               let state = Self.state(from: decoded) {
                completion(state)
                return
            }
            // Exact match failed: search and take the closest duration.
            self.search(track: track, completion: completion)
        }
    }

    private func search(track: MediaService.Track,
                        completion: @escaping (State) -> Void) {
        var components = URLComponents(string: "https://lrclib.net/api/search")!
        components.queryItems = [
            URLQueryItem(name: "track_name", value: track.title),
            URLQueryItem(name: "artist_name", value: track.artist),
        ]
        guard let url = components.url else {
            completion(.notFound)
            return
        }
        request(url) { data in
            guard let data,
                  let results = try? JSONDecoder().decode([Response].self, from: data),
                  !results.isEmpty else {
                completion(.notFound)
                return
            }
            let best = results.min {
                abs(($0.duration ?? 0) - track.durationSeconds)
                    < abs(($1.duration ?? 0) - track.durationSeconds)
            }
            // Reject wild duration mismatches (wrong song/version).
            if let best, let duration = best.duration,
               abs(duration - track.durationSeconds) > 15,
               track.durationSeconds > 0 {
                completion(.notFound)
                return
            }
            completion(best.flatMap(Self.state(from:)) ?? .notFound)
        }
    }

    private func request(_ url: URL, completion: @escaping (Data?) -> Void) {
        var request = URLRequest(url: url)
        request.setValue("NotchDesk/1.0 (https://github.com/aasshhuuttoosshh17-star/NotchDesk)",
                         forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 12
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            completion(status == 200 ? data : nil)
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
        // mm:ss, mm:ss.xx or mm:ss.xxx
        let parts = stamp.split(separator: ":")
        guard parts.count == 2,
              let minutes = Double(parts[0]),
              let seconds = Double(parts[1]) else { return nil }
        return minutes * 60 + seconds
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
