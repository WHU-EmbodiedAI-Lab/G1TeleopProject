import CoreLocation
import Foundation
import Network
import NetworkExtension
import QuartzCore
import UIKit

@MainActor
final class CaptureMetadata: NSObject, @preconcurrency CLLocationManagerDelegate {
    private let location = CLLocationManager()
    private let network = NWPathMonitor()
    private let geocoder = CLGeocoder()
    private var open = true, requestedFix = false
    private var place: [String: Any] = ["status": "waiting"]
    private var wifi: [String: Any] = ["ssid_status": "waiting", "interface": "unknown"]

    func begin() {
        location.delegate = self
        location.desiredAccuracy = kCLLocationAccuracyHundredMeters
        updateAuthorization()
        network.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self, self.open else { return }
                self.wifi["interface"] = path.usesInterfaceType(.wifi) ? "wifi" :
                    (path.usesInterfaceType(.wiredEthernet) ? "ethernet" : "other")
            }
        }
        network.start(queue: DispatchQueue(label: "g1.capture.network"))
        fetchSSID()
    }

    private func fetchSSID() {
        NEHotspotNetwork.fetchCurrent { [weak self] current in
            Task { @MainActor in
                guard let self, self.open else { return }
                self.wifi["ssid_status"] = current == nil ? "unavailable_or_not_authorized" : "available"
                if let current { self.wifi["ssid"] = current.ssid }
            }
        }
    }

    private func updateAuthorization() {
        switch location.authorizationStatus {
        case .notDetermined:
            place = ["status": "waiting_for_permission"]
            location.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            guard !requestedFix else { return }
            requestedFix = true
            place = ["status": "waiting_for_fix"]
            location.requestLocation()
        case .denied: place = ["status": "denied"]
        case .restricted: place = ["status": "restricted"]
        @unknown default: place = ["status": "unknown"]
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard open else { return }
        updateAuthorization()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard open, let fix = locations.last, fix.horizontalAccuracy >= 0 else { return }
        place = ["status": "available", "latitude": fix.coordinate.latitude, "longitude": fix.coordinate.longitude,
                 "accuracy_m": fix.horizontalAccuracy, "location_unix_s": fix.timestamp.timeIntervalSince1970]
        fetchSSID()
        Task { @MainActor in
            do {
                let records = try await geocoder.reverseGeocodeLocation(fix)
                guard open, let label = records.first else { return }
                place["place_name"] = [label.country, label.administrativeArea, label.locality, label.name]
                    .compactMap { $0 }.joined(separator: " ")
            } catch { if open { place["place_name_error"] = error.localizedDescription } }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if open { place = ["status": "unavailable", "error": error.localizedDescription] }
    }

    func snapshot() -> [String: Any] {
        let bundle = Bundle.main
        return ["avp_date": ISO8601DateFormatter().string(from: Date()), "time_zone": TimeZone.current.identifier,
                "utc_offset_seconds": TimeZone.current.secondsFromGMT(), "avp_unix_ns": CaptureAPI.unixNS(),
                "avp_monotonic_s": CACurrentMediaTime(), "device_model": UIDevice.current.model,
                "system": UIDevice.current.systemName, "system_version": UIDevice.current.systemVersion,
                "system_build_description": ProcessInfo.processInfo.operatingSystemVersionString,
                "bundle_id": bundle.bundleIdentifier ?? "", "app_version": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "",
                "build": bundle.object(forInfoDictionaryKey: "CFBundleVersion") ?? "",
                "location": place, "network": wifi]
    }

    func end() {
        open = false
        network.cancel()
        location.stopUpdatingLocation()
        geocoder.cancelGeocode()
    }
}
