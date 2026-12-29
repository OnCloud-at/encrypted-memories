import Foundation
import MapKit
import PhotosCore

public actor NativePlaceNameResolver: PlaceNameResolving {
    public static let shared = NativePlaceNameResolver()

    private let defaults: UserDefaults
    private var activeRequests: [UUID: MKReverseGeocodingRequest] = [:]
    private(set) var requestGeneration: UInt64 = 0
    private(set) var startedRequestCount = 0
    private struct Lookup: Hashable {
        let latitude: Double
        let longitude: Double
        let city: Bool
        let generation: UInt64
    }

    private let requests = SharedInFlightOperations<Lookup, String?>()
    private var cache: [String: String?] = [:]

    public init(defaultsSuiteName: String? = nil) {
        self.defaults = defaultsSuiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    public func cancelPending() {
        guard !MapAndPlacesPolicy.isEnabled(defaults: defaults) else { return }
        requestGeneration &+= 1
        for request in activeRequests.values { request.cancel() }
        activeRequests.removeAll()
    }

    public func placeName(latitude: Double, longitude: Double) async -> String? {
        await resolve(latitude, longitude, city: false)
    }

    /// Round before matching requests so Apple only receives a coarse city location.
    public func cityName(latitude: Double, longitude: Double) async -> String? {
        await resolve((latitude * 100).rounded() / 100, (longitude * 100).rounded() / 100, city: true)
    }

    private func resolve(_ latitude: Double, _ longitude: Double, city: Bool) async -> String? {
        guard !Task.isCancelled, MapAndPlacesPolicy.isEnabled(defaults: defaults),
            CLLocationCoordinate2DIsValid(.init(latitude: latitude, longitude: longitude))
        else { return nil }
        let key = String(format: city ? "city:%.4f,%.4f" : "%.4f,%.4f", latitude, longitude)
        if let cached = cache[key] { return cached }
        let lookup = Lookup(latitude: latitude, longitude: longitude, city: city, generation: requestGeneration)
        let name = try? await requests.run(lookup) { await self.fetch(lookup, key: key) }
        return isCurrent(lookup) ? name : nil
    }

    private func isCurrent(_ lookup: Lookup) -> Bool {
        !Task.isCancelled && lookup.generation == requestGeneration && MapAndPlacesPolicy.isEnabled(defaults: defaults)
    }

    private func fetch(_ lookup: Lookup, key: String) async -> String? {
        guard isCurrent(lookup) else { return nil }
        let name = await reverseGeocode(lookup)
        guard isCurrent(lookup) else { return nil }
        cache[key] = name
        return name
    }

    private func reverseGeocode(_ lookup: Lookup) async -> String? {
        let latitude = lookup.latitude
        let longitude = lookup.longitude
        let location = CLLocation(latitude: latitude, longitude: longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        startedRequestCount += 1
        let id = UUID()
        activeRequests[id] = request
        defer { activeRequests[id] = nil }
        let items = await withTaskCancellationHandler {
            (try? await request.mapItems) ?? []
        } onCancel: {
            Task { await self.cancel(id) }
        }
        return items.lazy.compactMap { lookup.city ? Self.cityName($0) : Self.bestName($0) }.first
    }

    private func cancel(_ id: UUID) { activeRequests[id]?.cancel() }

    private static func cityName(_ item: MKMapItem) -> String? {
        let representations = item.addressRepresentations
        if let city = representations?.cityName, !city.isEmpty { return city }
        if let region = representations?.regionName, !region.isEmpty { return region }
        return nil
    }

    private static func bestName(_ item: MKMapItem) -> String? {
        let address = item.address
        let addressRepresentations = item.addressRepresentations
        if let name = item.name, !name.isEmpty {
            let isAddress = [address?.shortAddress, address?.fullAddress]
                .compactMap { $0 }
                .contains(name)
            if !isAddress { return name }
        }
        if let city = addressRepresentations?.cityName, !city.isEmpty { return city }
        if let city = addressRepresentations?.cityWithContext, !city.isEmpty { return city }
        if let region = addressRepresentations?.regionName, !region.isEmpty { return region }
        return address?.shortAddress ?? address?.fullAddress
    }
}
