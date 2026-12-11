import Foundation
import CoreLocation
import os

/// Lightweight foreground-only GPS + reverse-geocoded city provider for EXIF GPS tags,
/// Photos asset location, and automatic border city stamps (e.g. `SHANGHAI`).
/// Implements 500m distance debounce caching and minimum failure backoff so `CLGeocoder`
/// never hits Apple's system rate limit.
final class LocationMetadataService: NSObject, CLLocationManagerDelegate, @unchecked Sendable {
    /// Invoked on the main queue whenever the resolved city stamp text updates.
    var onCityNameUpdated: ((String?) -> Void)?

    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var lock = os_unfair_lock_s()

    private var _latestLocation: CLLocation?
    private var _resolvedCityName: String?
    private var _lastGeocodedLocation: CLLocation?
    private var _lastGeocodeAttemptTime: Date?
    private var _isGeocoding = false
    private var _isRunning = false
    private var _didRequestAuthorization = false

    private let geocodeDistanceThresholdMeters: CLLocationDistance = 500.0
    private let geocodeRetryCooldownSeconds: TimeInterval = 20.0

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 50.0
    }

    /// Returns the most recent valid foreground location (or nil if unauthorized/stale).
    var currentLocation: CLLocation? {
        os_unfair_lock_lock(&lock)
        let loc = _latestLocation
        os_unfair_lock_unlock(&lock)

        guard let loc, loc.horizontalAccuracy >= 0 else { return nil }
        if abs(loc.timestamp.timeIntervalSinceNow) > 300 {
            return nil
        }
        return loc
    }

    /// Returns the cached reverse-geocoded city stamp (preferring uppercase English e.g. `SHANGHAI`).
    var currentCityName: String? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _resolvedCityName
    }

    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            os_unfair_lock_lock(&self.lock)
            self._isRunning = true
            let alreadyAsked = self._didRequestAuthorization
            os_unfair_lock_unlock(&self.lock)

            let status = self.manager.authorizationStatus
            switch status {
            case .authorizedWhenInUse, .authorizedAlways:
                self.manager.startUpdatingLocation()
            case .notDetermined:
                if !alreadyAsked {
                    os_unfair_lock_lock(&self.lock)
                    self._didRequestAuthorization = true
                    os_unfair_lock_unlock(&self.lock)
                    self.manager.requestWhenInUseAuthorization()
                }
            default:
                break
            }
        }
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            os_unfair_lock_lock(&self.lock)
            self._isRunning = false
            os_unfair_lock_unlock(&self.lock)
            self.manager.stopUpdatingLocation()
        }
    }

    // MARK: - CLLocationManagerDelegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        os_unfair_lock_lock(&lock)
        let running = _isRunning
        os_unfair_lock_unlock(&lock)

        guard running else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            manager.startUpdatingLocation()
        default:
            manager.stopUpdatingLocation()
            os_unfair_lock_lock(&lock)
            _latestLocation = nil
            _resolvedCityName = nil
            _lastGeocodedLocation = nil
            os_unfair_lock_unlock(&lock)
            DispatchQueue.main.async { [weak self] in
                self?.onCityNameUpdated?(nil)
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last, latest.horizontalAccuracy >= 0 else { return }

        var shouldGeocode = false
        let now = Date()

        os_unfair_lock_lock(&lock)
        _latestLocation = latest
        if !_isGeocoding {
            let movedFarEnough: Bool
            if let prev = _lastGeocodedLocation {
                movedFarEnough = latest.distance(from: prev) > geocodeDistanceThresholdMeters
            } else {
                movedFarEnough = true
            }
            let cooldownElapsed: Bool
            if let lastAttempt = _lastGeocodeAttemptTime {
                cooldownElapsed = now.timeIntervalSince(lastAttempt) >= geocodeRetryCooldownSeconds
            } else {
                cooldownElapsed = true
            }

            if movedFarEnough && cooldownElapsed {
                _isGeocoding = true
                _lastGeocodeAttemptTime = now
                shouldGeocode = true
            }
        }
        os_unfair_lock_unlock(&lock)

        if shouldGeocode {
            reverseGeocodeCity(for: latest)
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Silently ignore transient GPS errors so capture is never impacted
    }

    // MARK: - Distance-Debounced Reverse Geocoding (English Uppercase First, Chinese Fallback)

    private func reverseGeocodeCity(for location: CLLocation) {
        let englishLocale = Locale(identifier: "en_US")
        geocoder.reverseGeocodeLocation(location, preferredLocale: englishLocale) { [weak self] placemarks, error in
            guard let self else { return }

            if error == nil, let placemark = placemarks?.first,
               let englishCity = Self.extractCleanCityName(from: placemark, preferUppercaseASCII: true) {
                self.finishGeocode(city: englishCity, location: location)
                return
            }

            // Fallback to system/Chinese locale if English city extraction yielded nothing
            let zhLocale = Locale(identifier: "zh_CN")
            self.geocoder.reverseGeocodeLocation(location, preferredLocale: zhLocale) { [weak self] fallbackMarks, _ in
                guard let self else { return }
                let fallbackCity = fallbackMarks?.first.flatMap {
                    Self.extractCleanCityName(from: $0, preferUppercaseASCII: false)
                }
                self.finishGeocode(city: fallbackCity, location: location)
            }
        }
    }

    private func finishGeocode(city: String?, location: CLLocation) {
        var didChange = false
        os_unfair_lock_lock(&lock)
        _isGeocoding = false
        if let city, !city.isEmpty {
            _lastGeocodedLocation = location
            if _resolvedCityName != city {
                _resolvedCityName = city
                didChange = true
            }
        }
        let currentCity = _resolvedCityName
        os_unfair_lock_unlock(&lock)

        if didChange {
            DispatchQueue.main.async { [weak self] in
                self?.onCityNameUpdated?(currentCity)
            }
        }
    }

    private static func extractCleanCityName(from placemark: CLPlacemark, preferUppercaseASCII: Bool) -> String? {
        let candidates = [
            placemark.locality,
            placemark.administrativeArea,
            placemark.subAdministrativeArea,
            placemark.country
        ]

        for raw in candidates {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                continue
            }
            var cleaned = trimmed
            for suffix in [" Municipality", " City", " Shi", " Prefecture", " Special Administrative Region"] {
                if cleaned.hasSuffix(suffix) {
                    cleaned = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                }
            }
            guard !cleaned.isEmpty else { continue }

            if preferUppercaseASCII {
                // Only accept ASCII/Latin city name on the English pass; otherwise trigger Chinese fallback cleanly
                let isMostlyLatin = cleaned.unicodeScalars.allSatisfy { scalar in
                    scalar.isASCII || CharacterSet.letters.contains(scalar) || CharacterSet.whitespaces.contains(scalar) || scalar == "-"
                }
                let containsCJK = cleaned.unicodeScalars.contains { scalar in
                    (0x4E00...0x9FFF).contains(scalar.value)
                }
                if isMostlyLatin && !containsCJK {
                    return cleaned.uppercased()
                }
            } else {
                if cleaned.hasSuffix("市") && cleaned.count >= 2 {
                    cleaned = String(cleaned.dropLast())
                }
                return cleaned
            }
        }
        return nil
    }
}
