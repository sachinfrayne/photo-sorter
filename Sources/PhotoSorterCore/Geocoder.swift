import CoreLocation

public struct Place: Sendable, Equatable {
    public var country: String?
    public var city: String?

    public init(country: String? = nil, city: String? = nil) {
        self.country = country
        self.city = city
    }
}

/// Reverse-geocodes GPS coordinates to a country (and city) using Apple's
/// built-in geocoding service. Results are cached by rounded coordinate so
/// photos from the same trip only trigger one network lookup.
///
/// CLGeocoder cancels an in-flight request if a new one starts, and actors are
/// reentrant across `await`, so lookups are chained one after another and
/// concurrent callers asking for the same spot share a single request.
public actor GeocodeCache {
    private var cache: [String: Place?] = [:]
    private var inFlight: [String: Task<Place?, Never>] = [:]
    private var tail: Task<Void, Never>?
    private let geocoder = CLGeocoder()

    public init() {}

    public func country(for lat: Double, _ lon: Double) async -> String? {
        await place(for: lat, lon)?.country
    }

    public func place(for lat: Double, _ lon: Double) async -> Place? {
        let key = String(format: "%.2f,%.2f", lat, lon)
        if let cached = cache[key] {
            return cached
        }
        if let pending = inFlight[key] {
            return await pending.value
        }

        let previous = tail
        let geocoder = geocoder
        let task = Task<Place?, Never> {
            await previous?.value
            let location = CLLocation(latitude: lat, longitude: lon)
            guard let placemark = try? await geocoder.reverseGeocodeLocation(location).first else {
                return nil
            }
            return Place(country: placemark.country, city: placemark.locality)
        }
        inFlight[key] = task
        tail = Task { _ = await task.value }

        let place = await task.value
        cache[key] = place
        inFlight[key] = nil
        return place
    }
}
