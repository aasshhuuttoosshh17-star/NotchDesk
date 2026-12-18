import CoreLocation
import Foundation

/// Current weather for the hover peek, from Open-Meteo (free, no API key).
/// Location comes from CoreLocation when allowed; if the user
/// declines, it falls back to approximate IP-based location so the
/// feature still works. Cached for 30 minutes; network always
/// off the main thread. States are honest — no invented weather.
final class WeatherService: NSObject, ObservableObject,
                            CLLocationManagerDelegate, @unchecked Sendable {
    struct Reading: Equatable {
        var temperatureC: Double
        var weatherCode: Int
        var isDay: Bool
        var city: String
        var updatedAt: Date

        var symbol: String { WeatherService.symbol(code: weatherCode, isDay: isDay) }
        var condition: String { WeatherService.condition(code: weatherCode) }
        var temperatureText: String {
            "\(Int(temperatureC.rounded()))°"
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

    private static let cacheKey = "nd.weather.cache.v1"
    private static let freshInterval: TimeInterval = 30 * 60

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyKilometer
        if let cached = Self.loadCache() {
            state = .ready(cached)
            lastFetchAt = cached.updatedAt
        }
    }

    /// Call when the hover peek (or expanded panel) becomes
    /// visible. No-ops while data is fresh, and failed attempts
    /// cool down for 5 minutes so repeated hovers never spam the
    /// network or re-prompt for location.
    func refreshIfStale() {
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
        if case .ready = state {} else { state = .loading }
        switch locationManager.authorizationStatus {
        case .authorized, .authorizedAlways:
            pendingLocationRequest = true
            locationManager.requestLocation()
        case .notDetermined:
            pendingLocationRequest = true
            locationManager.requestWhenInUseAuthorization()
        default:
            // Denied/restricted: approximate location from IP.
            fetchByIP()
        }
    }

    // MARK: - CoreLocation

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard pendingLocationRequest else { return }
        switch manager.authorizationStatus {
        case .authorized, .authorizedAlways:
            manager.requestLocation()
        case .denied, .restricted:
            pendingLocationRequest = false
            fetchByIP()
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager,
                         didUpdateLocations locations: [CLLocation]) {
        guard pendingLocationRequest, let location = locations.last else { return }
        pendingLocationRequest = false
        fetchWeather(latitude: location.coordinate.latitude,
                     longitude: location.coordinate.longitude,
                     knownCity: nil)
    }

    func locationManager(_ manager: CLLocationManager,
                         didFailWithError error: Error) {
        guard pendingLocationRequest else { return }
        pendingLocationRequest = false
        fetchByIP()
    }

    // MARK: - Fetching (off-main)

    private func fetchByIP() {
        guard let url = URL(string: "https://ipapi.co/json/") else {
            finishUnavailable()
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self else { return }
            struct IPResponse: Decodable {
                var latitude: Double?
                var longitude: Double?
                var city: String?
            }
            guard let data,
                  let decoded = try? JSONDecoder().decode(IPResponse.self, from: data),
                  let latitude = decoded.latitude,
                  let longitude = decoded.longitude else {
                self.finishUnavailable()
                return
            }
            self.fetchWeather(latitude: latitude, longitude: longitude,
                              knownCity: decoded.city)
        }.resume()
    }

    private func fetchWeather(latitude: Double, longitude: Double,
                              knownCity: String?) {
        var components = URLComponents(
            string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(latitude)),
            URLQueryItem(name: "longitude", value: String(longitude)),
            URLQueryItem(name: "current",
                         value: "temperature_2m,weather_code,is_day"),
            URLQueryItem(name: "timezone", value: "auto"),
        ]
        guard let url = components.url else {
            finishUnavailable()
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self else { return }
            struct Response: Decodable {
                struct Current: Decodable {
                    var temperature_2m: Double
                    var weather_code: Int
                    var is_day: Int
                }
                var current: Current
            }
            guard let data,
                  let decoded = try? JSONDecoder().decode(Response.self, from: data)
            else {
                self.finishUnavailable()
                return
            }
            let current = decoded.current
            if let knownCity, !knownCity.isEmpty {
                self.finish(Reading(temperatureC: current.temperature_2m,
                                    weatherCode: current.weather_code,
                                    isDay: current.is_day == 1,
                                    city: knownCity, updatedAt: Date()))
            } else {
                self.fetchCity(latitude: latitude, longitude: longitude) { city in
                    self.finish(Reading(temperatureC: current.temperature_2m,
                                        weatherCode: current.weather_code,
                                        isDay: current.is_day == 1,
                                        city: city, updatedAt: Date()))
                }
            }
        }.resume()
    }

    /// Free no-key reverse geocode for the city name only.
    private func fetchCity(latitude: Double, longitude: Double,
                           completion: @escaping (String) -> Void) {
        var components = URLComponents(
            string: "https://api.bigdatacloud.net/data/reverse-geocode-client")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(latitude)),
            URLQueryItem(name: "longitude", value: String(longitude)),
            URLQueryItem(name: "localityLanguage", value: "en"),
        ]
        guard let url = components.url else {
            completion("")
            return
        }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            struct Response: Decodable {
                var city: String?
                var locality: String?
            }
            var name = ""
            if let data,
               let decoded = try? JSONDecoder().decode(Response.self, from: data) {
                name = decoded.city ?? decoded.locality ?? ""
            }
            completion(name)
        }.resume()
    }

    private func finish(_ reading: Reading) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.fetching = false
            self.lastFetchAt = reading.updatedAt
            self.state = .ready(reading)
            Self.saveCache(reading)
        }
    }

    private func finishUnavailable() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.fetching = false
            // Keep showing the last good reading if there is one.
            if case .ready = self.state { return }
            self.state = .unavailable("Weather unavailable")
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
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let cached = try? JSONDecoder().decode(CachedReading.self, from: data)
        else { return nil }
        return Reading(temperatureC: cached.temperatureC,
                       weatherCode: cached.weatherCode, isDay: cached.isDay,
                       city: cached.city, updatedAt: cached.updatedAt)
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

    static func condition(code: Int) -> String {
        switch code {
        case 0: return "Clear"
        case 1: return "Mostly clear"
        case 2: return "Partly cloudy"
        case 3: return "Cloudy"
        case 45, 48: return "Fog"
        case 51, 53, 55: return "Drizzle"
        case 56, 57: return "Freezing drizzle"
        case 61, 63, 65: return "Rain"
        case 66, 67: return "Freezing rain"
        case 71, 73, 75, 77: return "Snow"
        case 80, 81, 82: return "Showers"
        case 85, 86: return "Snow showers"
        case 95, 96, 99: return "Thunderstorm"
        default: return "—"
        }
    }
}
