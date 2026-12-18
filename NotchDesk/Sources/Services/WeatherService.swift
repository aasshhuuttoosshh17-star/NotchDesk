import CoreLocation
import Foundation

/// Current weather for the hover peek, from Open-Meteo (free, no API key).
/// Location comes from CoreLocation only, and only when the user
/// allows it: an explicit denial or restriction means weather is
/// unavailable — there is no IP-geolocation bypass around that
/// choice, and any cached reading is dropped. Coordinates are
/// rounded to 2 decimal places (~1 km) before they are sent.
/// Cached readings expire: older than 2 hours is unavailable,
/// never shown as current. A watchdog guarantees a fetch can
/// never stick in the loading state. Network always off-main.
final class WeatherService: NSObject, ObservableObject,
                            CLLocationManagerDelegate, @unchecked Sendable {
    struct Reading: Equatable {
        var temperatureC: Double
        var weatherCode: Int
        var isDay: Bool
        var city: String
        var updatedAt: Date

        var symbol: String { WeatherService.symbol(code: weatherCode, isDay: isDay) }
        var temperatureText: String {
            // Clamp in Double space before Int(): finite, -90...60.
            let safe = temperatureC.isFinite ? temperatureC : 0
            return "\(Int(min(max(safe.rounded(), -90), 60)))°"
        }
    }

    enum State: Equatable {
        case idle
        case loading
        case ready(Reading)
        case unavailable(String)
    }

    @Published private(set) var state: State = .idle

    private let locationManager = CLLocationManager()
    private var fetching = false
    private var lastFetchAt: Date?
    private var lastAttemptAt: Date?
    private var pendingLocationRequest = false
    /// Bumped on every fetch, denial and watchdog firing so a
    /// late callback from a superseded fetch can never overwrite
    /// newer state or clear a newer fetch's flags.
    private var generation = 0
    private var watchdogWork: DispatchWorkItem?
    /// Set when a denial has been handled, so a later grant can
    /// retry immediately instead of waiting out the cooldown.
    /// (The initial authorization callback must not fetch.)
    private var deniedOnce = false
    /// The watchdog fired while the user was still answering
    /// the location prompt: a grant arriving afterwards must
    /// fetch immediately, not sit unavailable until the next
    /// hover happens to retry.
    private var grantAfterWatchdogPending = false

    private static let cacheKey = "nd.weather.cache.v1"
    private static let freshInterval: TimeInterval = 30 * 60
    /// Older than this, a reading is not "current weather" any
    /// more: it is discarded and weather shows unavailable until
    /// a fresh fetch succeeds.
    private static let maxAge: TimeInterval = 2 * 60 * 60
    private static let watchdogInterval: TimeInterval = 20

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyKilometer
        if let cached = Self.loadCache() {
            state = .ready(cached)
            lastFetchAt = cached.updatedAt
        }
    }

    /// Delete-all-data: drop the cached reading (memory + disk)
    /// and cancel any in-flight fetch so nothing repopulates it.
    func clearAll() {
        generation += 1
        watchdogWork?.cancel()
        watchdogWork = nil
        fetching = false
        pendingLocationRequest = false
        lastFetchAt = nil
        lastAttemptAt = nil
        deniedOnce = false
        grantAfterWatchdogPending = false
        state = .idle
        UserDefaults.standard.removeObject(forKey: Self.cacheKey)
    }

    /// Call when the hover peek becomes visible — the only
    /// place weather is shown, and the only context in which
    /// a location prompt makes sense. No-ops while data is
    /// fresh, and failed attempts
    /// cool down for 5 minutes so repeated hovers never spam the
    /// network or re-prompt for location.
    func refreshIfStale() {
        // Explicit denial/restriction wins over everything,
        // including a fresh cached reading.
        switch locationManager.authorizationStatus {
        case .denied, .restricted:
            handleDenial()
            return
        default:
            break
        }
        expireStaleReading()
        if fetching { return }
        if let lastFetchAt,
           Date().timeIntervalSince(lastFetchAt) < Self.freshInterval,
           case .ready = state {
            return
        }
        if let lastAttemptAt,
           Date().timeIntervalSince(lastAttemptAt) < 5 * 60 {
            return
        }
        lastAttemptAt = Date()
        fetching = true
        generation += 1
        let gen = generation
        scheduleWatchdog(generation: gen)
        if case .ready = state {} else { state = .loading }
        switch locationManager.authorizationStatus {
        case .authorized, .authorizedAlways, .authorizedWhenInUse:
            pendingLocationRequest = true
            locationManager.requestLocation()
        case .notDetermined:
            pendingLocationRequest = true
            locationManager.requestWhenInUseAuthorization()
        default:
            finishUnavailable(generation: gen)
        }
    }

    /// Denied/restricted: weather is unavailable, full stop. No
    /// approximate-location fallback, and the cached reading is
    /// dropped so it cannot reappear on the next launch.
    private func handleDenial() {
        generation += 1
        watchdogWork?.cancel()
        watchdogWork = nil
        fetching = false
        pendingLocationRequest = false
        deniedOnce = true
        lastFetchAt = nil
        UserDefaults.standard.removeObject(forKey: Self.cacheKey)
        grantAfterWatchdogPending = false
        let unavailable = State.unavailable("Location off")
        if state != unavailable { state = unavailable }
    }

    /// A reading older than maxAge (or dated in the future) is
    /// discarded rather than shown as current.
    private func expireStaleReading() {
        guard case .ready(let reading) = state else { return }
        let age = Date().timeIntervalSince(reading.updatedAt)
        guard age > Self.maxAge || age < -60 else { return }
        lastFetchAt = nil
        UserDefaults.standard.removeObject(forKey: Self.cacheKey)
        state = .unavailable("Weather unavailable")
    }

    /// If location or network never answers, reset to
    /// unavailable after a bounded wait instead of loading
    /// forever. The generation bump makes any late callback a
    /// no-op, and clearing the attempt time lets the next hover
    /// retry straight away.
    private func scheduleWatchdog(generation gen: Int) {
        watchdogWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen, self.fetching
            else { return }
            self.generation += 1
            self.fetching = false
            // Still waiting on the user's prompt answer when
            // the watchdog fired: remember, so the eventual
            // grant fetches instead of doing nothing.
            if self.pendingLocationRequest,
               self.locationManager.authorizationStatus
                   == .notDetermined {
                self.grantAfterWatchdogPending = true
            }
            self.pendingLocationRequest = false
            self.lastAttemptAt = nil
            self.expireStaleReading()
            if case .ready = self.state {} else {
                self.state = .unavailable("Weather unavailable")
            }
        }
        watchdogWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.watchdogInterval, execute: work)
    }

    // MARK: - CoreLocation

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorized, .authorizedAlways, .authorizedWhenInUse:
            if pendingLocationRequest {
                manager.requestLocation()
            } else if grantAfterWatchdogPending {
                grantAfterWatchdogPending = false
                deniedOnce = false
                lastAttemptAt = nil
                refreshIfStale()
            } else if deniedOnce {
                // Granted after a denial: retry now rather than
                // waiting out the failure cooldown.
                deniedOnce = false
                lastAttemptAt = nil
                refreshIfStale()
            }
        case .denied, .restricted:
            handleDenial()
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager,
                         didUpdateLocations locations: [CLLocation]) {
        guard pendingLocationRequest, let location = locations.last else { return }
        pendingLocationRequest = false
        // Reject stale/invalid fixes: CoreLocation may hand
        // back a cached location from somewhere else entirely,
        // and weather for the wrong place is worse than none.
        let age = Date().timeIntervalSince(location.timestamp)
        guard age >= -60, age <= 5 * 60,
              location.horizontalAccuracy >= 0,
              location.horizontalAccuracy <= 100_000 else {
            finishUnavailable(generation: generation,
                              reason: "Location unavailable")
            return
        }
        fetchWeather(latitude: location.coordinate.latitude,
                     longitude: location.coordinate.longitude,
                     generation: generation)
    }

    func locationManager(_ manager: CLLocationManager,
                         didFailWithError error: Error) {
        guard pendingLocationRequest else { return }
        pendingLocationRequest = false
        switch manager.authorizationStatus {
        case .denied, .restricted:
            handleDenial()
        default:
            finishUnavailable(generation: generation,
                              reason: "Location unavailable")
        }
    }

    // MARK: - Fetching (off-main)

    /// Coordinates are rounded to 2 decimal places before they
    /// leave the Mac: enough for weather, not a precise location.
    private static func coordinateText(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        let normalized = rounded == 0 ? 0.0 : rounded  // never "-0.00"
        return String(format: "%.2f",
                      locale: Locale(identifier: "en_US_POSIX"),
                      normalized)
    }

    private func fetchWeather(latitude: Double, longitude: Double,
                              generation gen: Int) {
        // Generation + authorization rechecked before any
        // coordinate leaves the Mac: a denial or delete-all
        // since the location arrived stops the fetch here.
        guard generation == gen else { return }
        switch locationManager.authorizationStatus {
        case .denied, .restricted:
            handleDenial()
            return
        default:
            break
        }
        let coordinate = CLLocationCoordinate2D(latitude: latitude,
                                                longitude: longitude)
        guard latitude.isFinite, longitude.isFinite,
              (-90...90).contains(latitude),
              (-180...180).contains(longitude),
              CLLocationCoordinate2DIsValid(coordinate) else {
            finishUnavailable(generation: gen)
            return
        }
        var components = URLComponents(
            string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            URLQueryItem(name: "latitude",
                         value: Self.coordinateText(latitude)),
            URLQueryItem(name: "longitude",
                         value: Self.coordinateText(longitude)),
            URLQueryItem(name: "current",
                         value: "temperature_2m,weather_code,is_day"),
            URLQueryItem(name: "timezone", value: "auto"),
        ]
        guard let url = components.url else {
            finishUnavailable(generation: gen)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let self else { return }
            struct Response: Decodable {
                struct Current: Decodable {
                    var temperature_2m: Double
                    var weather_code: Int
                    var is_day: Int
                }
                var current: Current
            }
            guard let data, data.count <= 100_000,
                  let decoded = try? JSONDecoder().decode(Response.self, from: data)
            else {
                self.finishUnavailable(generation: gen)
                return
            }
            let current = decoded.current
            guard current.temperature_2m.isFinite,
                  (-90...60).contains(current.temperature_2m),
                  (0...99).contains(current.weather_code) else {
                self.finishUnavailable(generation: gen)
                return
            }
            // Recheck on the main queue before the second
            // coordinate send (BigDataCloud reverse geocode):
            // if the user denied location, deleted all data,
            // or a newer fetch superseded this one while
            // Open-Meteo was answering, the coordinates go
            // nowhere else.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == gen else { return }
                switch self.locationManager.authorizationStatus {
                case .denied, .restricted:
                    self.handleDenial()
                    return
                default:
                    break
                }
                self.fetchCity(latitude: latitude,
                               longitude: longitude) { city in
                    self.finish(
                        Reading(temperatureC: current.temperature_2m,
                                weatherCode: current.weather_code,
                                isDay: current.is_day == 1,
                                city: city, updatedAt: Date()),
                        generation: gen)
                }
            }
        }.resume()
    }

    /// Free no-key reverse geocode for the city name only, with
    /// the same 2-decimal-place rounding as the weather fetch.
    private func fetchCity(latitude: Double, longitude: Double,
                           completion: @escaping @Sendable (String) -> Void) {
        var components = URLComponents(
            string: "https://api.bigdatacloud.net/data/reverse-geocode-client")!
        components.queryItems = [
            URLQueryItem(name: "latitude",
                         value: Self.coordinateText(latitude)),
            URLQueryItem(name: "longitude",
                         value: Self.coordinateText(longitude)),
            URLQueryItem(name: "localityLanguage", value: "en"),
        ]
        guard let url = components.url else {
            completion("Nearby")
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        URLSession.shared.dataTask(with: request) { data, _, _ in
            struct Response: Decodable {
                var city: String?
                var locality: String?
                var principalSubdivision: String?
                var countryName: String?
            }
            var name = ""
            if let data, data.count <= 100_000,
               let decoded = try? JSONDecoder().decode(Response.self, from: data) {
                // Fallback chain: rural/ocean fixes often have
                // no city but do have a region or country.
                name = [decoded.city, decoded.locality,
                        decoded.principalSubdivision,
                        decoded.countryName]
                    .compactMap { $0 }
                    .first {
                        !$0.trimmingCharacters(
                            in: .whitespacesAndNewlines).isEmpty
                    } ?? ""
            }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            completion(trimmed.isEmpty
                       ? "Nearby" : String(trimmed.prefix(100)))
        }.resume()
    }

    private func finish(_ reading: Reading, generation gen: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == gen else { return }
            // Denied while fetching: the reading is dropped,
            // never shown or cached.
            switch self.locationManager.authorizationStatus {
            case .denied, .restricted:
                self.handleDenial()
                return
            default:
                break
            }
            self.watchdogWork?.cancel()
            self.watchdogWork = nil
            self.fetching = false
            self.pendingLocationRequest = false
            self.lastFetchAt = reading.updatedAt
            self.state = .ready(reading)
            Self.saveCache(reading)
        }
    }

    private func finishUnavailable(
        generation gen: Int,
        reason: String = "Weather unavailable") {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == gen else { return }
            self.watchdogWork?.cancel()
            self.watchdogWork = nil
            self.fetching = false
            self.pendingLocationRequest = false
            // Keep showing the last good reading only while it is
            // still current enough to be honest.
            self.expireStaleReading()
            if case .ready = self.state { return }
            let unavailable = State.unavailable(reason)
            if self.state != unavailable { self.state = unavailable }
        }
    }

    // MARK: - Cache

    private struct CachedReading: Codable {
        var temperatureC: Double
        var weatherCode: Int
        var isDay: Bool
        var city: String
        var updatedAt: Date
    }

    private static func loadCache() -> Reading? {
        guard let data = UserDefaults.standard.data(forKey: cacheKey) else {
            return nil
        }
        let decoded = try? JSONDecoder().decode(CachedReading.self, from: data)
        let age = decoded.map { Date().timeIntervalSince($0.updatedAt) }
        guard let cached = decoded, let age,
              cached.temperatureC.isFinite,
              (-90...60).contains(cached.temperatureC),
              (0...99).contains(cached.weatherCode),
              age <= maxAge, age >= -60 else {
            // Expired, future-dated or out of range: discard it
            // rather than presenting it as current weather.
            UserDefaults.standard.removeObject(forKey: cacheKey)
            return nil
        }
        let city = cached.city.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return Reading(temperatureC: cached.temperatureC,
                       weatherCode: cached.weatherCode, isDay: cached.isDay,
                       city: city.isEmpty
                           ? "Nearby" : String(city.prefix(100)),
                       updatedAt: cached.updatedAt)
    }

    private static func saveCache(_ reading: Reading) {
        let cached = CachedReading(temperatureC: reading.temperatureC,
                                   weatherCode: reading.weatherCode,
                                   isDay: reading.isDay, city: reading.city,
                                   updatedAt: reading.updatedAt)
        if let data = try? JSONEncoder().encode(cached) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }

    // MARK: - WMO weather codes

    static func symbol(code: Int, isDay: Bool) -> String {
        switch code {
        case 0: return isDay ? "sun.max.fill" : "moon.stars.fill"
        case 1, 2: return isDay ? "cloud.sun.fill" : "cloud.moon.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51, 53, 55, 56, 57: return "cloud.drizzle.fill"
        case 61, 63, 65, 66, 67, 80, 81, 82: return "cloud.rain.fill"
        case 71, 73, 75, 77, 85, 86: return "cloud.snow.fill"
        case 95, 96, 99: return "cloud.bolt.rain.fill"
        default: return "cloud.fill"
        }
    }
}
