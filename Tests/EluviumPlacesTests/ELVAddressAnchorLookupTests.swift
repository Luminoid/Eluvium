import EluviumCore
import Foundation
import MapKit
import Synchronization
import Testing
@testable import EluviumPlaces

private typealias Point = ELVAnchorLadder.Point

/// A canned geocoder that counts its calls.
private final class StubGeocoder: ELVGeocoding, @unchecked Sendable {
    let forward: ELVGeocodedAddress?
    let reverse: ELVGeocodedAddress?
    private let calls = Mutex<[String]>([])

    init(forward: ELVGeocodedAddress? = nil, reverse: ELVGeocodedAddress? = nil) {
        self.forward = forward
        self.reverse = reverse
    }

    var callLog: [String] { calls.withLock { $0 } }

    func forwardGeocode(_ address: String) async throws -> ELVGeocodedAddress? {
        calls.withLock { $0.append("forward:\(address)") }
        return forward
    }

    func reverseGeocode(latitude _: Double, longitude _: Double) async throws -> ELVGeocodedAddress? {
        calls.withLock { $0.append("reverse") }
        return reverse
    }
}

/// A search stub that records the region it was biased to.
private final class RecordingSearch: ELVPlaceSearching, @unchecked Sendable {
    let results: [ELVGeocodedPlace]
    private let anchors = Mutex<[Point?]>([])

    init(results: [ELVGeocodedPlace]) {
        self.results = results
    }

    var searchedAnchors: [Point?] { anchors.withLock { $0 } }

    func search(_: String, near: Point?, radiusMeters _: Double) async throws -> [ELVGeocodedPlace] {
        anchors.withLock { $0.append(near) }
        return results
    }
}

private final class NearbySearch: ELVNearbyPlaceSearching, Sendable {
    let places: [ELVGeocodedPlace]
    let queryError: MKError.Code?
    let nearbyError: MKError.Code?
    let calls = Mutex<[Double]>([])
    let names = Mutex<[String]>([])

    init(_ places: [ELVGeocodedPlace], queryError: MKError.Code? = nil, nearbyError: MKError.Code? = nil) {
        self.places = places
        self.queryError = queryError
        self.nearbyError = nearbyError
    }

    func search(_: String, near _: Point?, radiusMeters _: Double) async throws -> [ELVGeocodedPlace] {
        if let queryError { throw MKError(queryError) }
        return []
    }

    func nearby(_ name: String, at _: Point, radiusMeters: Double) async throws -> [ELVGeocodedPlace] {
        calls.withLock { $0.append(radiusMeters) }
        names.withLock { $0.append(name) }
        if let nearbyError { throw MKError(nearbyError) }
        return places
    }
}

private struct MissingAddress: ELVGeocoding {
    func forwardGeocode(_: String) async throws -> ELVGeocodedAddress? {
        nil
    }

    func reverseGeocode(latitude _: Double, longitude _: Double) async throws -> ELVGeocodedAddress? {
        throw MKError(.placemarkNotFound)
    }
}

@Suite("Address-anchored place lookup")
struct ELVAddressAnchorLookupTests {
    private let lima = ELVGeocodedAddress(latitude: -12.0482, longitude: -77.0328, isoCountryCode: "PE", country: "Peru", echoFields: ["Lima", "Peru"])
    private let fremont = ELVGeocodedAddress(latitude: 37.5485, longitude: -121.9886, isoCountryCode: "US", country: "United States", echoFields: ["Fremont", "CA"])
    private let address = "Jr. de la Unión 621, Lima 15001, Peru"

    @Test
    func `a street-address tail is worth anchoring, a bare region is not`() {
        #expect(ELVAddressAnchor.looksLikeStreetAddress(address))
        #expect(ELVAddressAnchor.looksLikeStreetAddress("Moose, Teton County, WY"))
        #expect(!ELVAddressAnchor.looksLikeStreetAddress("Wyoming"))
        #expect(!ELVAddressAnchor.looksLikeStreetAddress("Lima, Peru"))
    }

    @Test
    func `an anchor must sit in the address's own country`() {
        #expect(!ELVAddressAnchor.isPlausible(fremont, for: address))
        #expect(ELVAddressAnchor.isPlausible(lima, for: address))
        var missingCode = lima
        missingCode.isoCountryCode = ""
        #expect(ELVAddressAnchor.isPlausible(missingCode, for: address))
        let nullIsland = ELVGeocodedAddress(latitude: 0, longitude: 0, isoCountryCode: "PE")
        #expect(!ELVAddressAnchor.isPlausible(nullIsland, for: address))
        #expect(ELVAddressAnchor.isPlausible(fremont, for: "12 Main St, Fremont, CA 94536"))
    }

    @Test
    func `a name-only lookup requires a unique exact name consistent with the supplied city`() async throws {
        let unrelated = ELVGeocodedPlace(name: "Golden Bridge Park", latitude: 24.48, longitude: 118.1, locality: "Xiamen")
        let bridge = ELVGeocodedPlace(name: "Golden Gate Bridge", latitude: 37.8199, longitude: -122.4783, locality: "San Francisco", isoCountryCode: "US")
        let other = ELVGeocodedPlace(name: "Golden Gate Bridge", latitude: 40, longitude: -70, locality: "Elsewhere")
        func lookup(_ results: [ELVGeocodedPlace], locality: String? = nil) async throws -> ELVPlaceResolver.Resolution? {
            try await ELVPlaceResolver(searcher: StubSearch(results: results)).lookup(
                name: "Golden  Gate BRIDGE", locality: locality, urlPin: nil, viewport: nil, policy: ELVPlaceLookupPolicy(), geocoder: nil
            )
        }
        let unique = try await lookup([unrelated, bridge])
        #expect(unique?.place == bridge)
        #expect(unique?.point == nil)
        #expect(unique?.origin == nil)
        let ambiguous = try await lookup([other, bridge])
        #expect(ambiguous == nil)
        let withCity = try await lookup([other, bridge], locality: "San Francisco, USA")
        #expect(withCity?.place == bridge)
        let wrongCity = try await lookup([bridge], locality: "Xiamen")
        #expect(wrongCity == nil)
    }

    @Test
    func `a pin selects a nearby matching result over unrelated or distant first results`() async throws {
        let pin = Point(latitude: 35.6586, longitude: 139.7454)
        let other = ELVGeocodedPlace(name: "Central Park", latitude: 35.6586, longitude: 139.7454)
        let far = ELVGeocodedPlace(name: "Tokyo Tower", latitude: 35.68, longitude: 139.74)
        let tower = ELVGeocodedPlace(name: "Tokyo Tower", latitude: 35.6585, longitude: 139.7454)
        let resolution = try await ELVPlaceResolver(searcher: StubSearch(results: [other, far, tower])).lookup(
            name: "Tokyo Tower", locality: nil, urlPin: pin, viewport: nil, policy: ELVPlaceLookupPolicy(), geocoder: nil
        )
        #expect(resolution?.place == tower)
        #expect(resolution?.origin == .urlPin)
    }

    @Test
    func `an unmatched viewport does not become the place's locality`() async throws {
        let viewport = Point(latitude: 37.5485, longitude: -121.9886)
        let geocoder = StubGeocoder(reverse: fremont)
        let result = try await ELVPlaceResolver(searcher: StubSearch()).lookup(
            name: "Golden Gate Bridge", locality: nil, urlPin: nil, viewport: viewport, policy: ELVPlaceLookupPolicy(), geocoder: geocoder
        )
        #expect(result == nil)
        #expect(geocoder.callLog.isEmpty)
    }

    @Test
    func `a distant namesake or reverse geocode cannot supply metadata for a pin`() async throws {
        let towerPark = ELVGeocodedPlace(name: "Tokyo Tower Park", latitude: 35.68, longitude: 139.74)
        let geocoder = StubGeocoder(reverse: ELVGeocodedAddress(latitude: 24.48, longitude: 118.1, isoCountryCode: "CN", localitySubtitle: "Xiamen"))
        let result = try await ELVPlaceResolver(searcher: StubSearch(results: [towerPark])).lookup(
            name: "Tokyo Tower", locality: nil, urlPin: Point(latitude: 35.6586, longitude: 139.7454), viewport: nil,
            policy: ELVPlaceLookupPolicy(), geocoder: geocoder
        )
        #expect(result == nil)
        #expect(geocoder.callLog == ["reverse"])
    }

    @Test
    func `a country-less address anchor must echo an address token`() {
        let moose = ELVGeocodedAddress(latitude: 43.66, longitude: -110.71, isoCountryCode: "US", echoFields: ["Moose", "WY", "United States"])
        let springfield = ELVGeocodedAddress(latitude: 39.8, longitude: -89.6, isoCountryCode: "US", echoFields: ["Springfield", "IL", "United States"])
        #expect(ELVAddressAnchor.isPlausible(moose, for: "12170 Dornans Rd, Moose, WY 83012"))
        #expect(!ELVAddressAnchor.isPlausible(springfield, for: "12170 Dornans Rd, Moose, WY 83012"))
    }

    @Test
    func `the address anchor vouches for a nearby match`() async throws {
        let church = ELVGeocodedPlace(name: "Church of La Merced", latitude: -12.0485, longitude: -77.0330, category: "MKPOICategoryChurch")
        let search = RecordingSearch(results: [church])
        let resolution = try await ELVPlaceResolver(searcher: search).lookup(
            name: "Church of La Merced", locality: address, urlPin: nil, viewport: nil,
            policy: ELVPlaceLookupPolicy(), geocoder: StubGeocoder(forward: lima)
        )
        #expect(resolution?.point == Point(latitude: -12.0485, longitude: -77.0330))
        #expect(resolution?.origin == .geocodeAnchored)
        #expect(resolution?.place == church)
        #expect(search.searchedAnchors == [Point(latitude: -12.0482, longitude: -77.0328)])
    }

    @Test
    func `a same-named match 3 km from the address anchor is refused, and the anchor is the pin`() async throws {
        let elsewhere = ELVGeocodedPlace(name: "Church of La Merced", latitude: -12.0752, longitude: -77.0328)
        let resolution = try await ELVPlaceResolver(searcher: StubSearch(results: [elsewhere])).lookup(
            name: "Church of La Merced", locality: address, urlPin: nil, viewport: nil,
            policy: ELVPlaceLookupPolicy(), geocoder: StubGeocoder(forward: lima)
        )
        #expect(resolution?.place == nil)
        #expect(resolution?.point == Point(latitude: -12.0482, longitude: -77.0328))
        #expect(resolution?.origin == .geocodeAnchored)
    }

    @Test
    func `no valid anchor means no search and no pin`() async throws {
        let search = RecordingSearch(results: [ELVGeocodedPlace(name: "Church of La Merced", latitude: 37.55, longitude: -121.99)])
        let junkAnchor = try await ELVPlaceResolver(searcher: search).lookup(
            name: "Church of La Merced", locality: address, urlPin: nil, viewport: nil,
            policy: ELVPlaceLookupPolicy(), geocoder: StubGeocoder(forward: fremont)
        )
        #expect(junkAnchor == nil)
        let noGeocoder = try await ELVPlaceResolver(searcher: search).lookup(
            name: "Church of La Merced", locality: address, urlPin: nil, viewport: nil,
            policy: ELVPlaceLookupPolicy(), geocoder: nil
        )
        #expect(noGeocoder == nil)
        #expect(search.searchedAnchors.isEmpty)
    }

    @Test
    func `a URL pin trusts a match within the loose radius and skips the geocoder`() async throws {
        let pin = Point(latitude: 43.7650, longitude: -110.7290)
        let lake = ELVGeocodedPlace(name: "Jenny Lake", latitude: 43.7520, longitude: -110.7270, locality: "Moose", region: "WY")
        let geocoder = StubGeocoder(forward: lima)
        let resolution = try await ELVPlaceResolver(searcher: StubSearch(results: [lake])).lookup(
            name: "Jenny Lake", locality: "12170 Dornans Rd, Moose, WY", urlPin: pin, viewport: nil,
            policy: ELVPlaceLookupPolicy(), geocoder: geocoder
        )
        #expect(resolution?.point == Point(latitude: 43.7520, longitude: -110.7270))
        #expect(resolution?.origin == .urlPin)
        #expect(resolution?.place?.localitySubtitle == "Moose, WY")
        #expect(geocoder.callLog.isEmpty)
    }

    @Test
    func `a place outside any city names its county in the locality subtitle`() {
        let lake = ELVGeocodedPlace(name: "Jenny Lake", latitude: 43.7520, longitude: -110.7270, region: "WY", county: "Teton County")
        #expect(lake.localitySubtitle == "Teton County, WY")
        // A city still wins over its county.
        let town = ELVGeocodedPlace(name: "Dornans", latitude: 43.66, longitude: -110.71, locality: "Moose", region: "WY", county: "Teton County")
        #expect(town.localitySubtitle == "Moose, WY")
    }

    @Test
    func `a viewport match fills metadata but never the pin`() async throws {
        let viewport = Point(latitude: 43.75, longitude: -110.72)
        let lake = ELVGeocodedPlace(name: "Jenny Lake", latitude: 43.7520, longitude: -110.7270, category: "MKPOICategoryNationalPark")
        let resolution = try await ELVPlaceResolver(searcher: StubSearch(results: [lake])).lookup(
            name: "Jenny Lake", locality: nil, urlPin: nil, viewport: viewport,
            policy: ELVPlaceLookupPolicy(), geocoder: nil
        )
        #expect(resolution?.point == nil)
        #expect(resolution?.place?.category == "MKPOICategoryNationalPark")
    }

    @Test
    func `a miss reverse-geocodes the anchor for a missing locality`() async throws {
        let pin = Point(latitude: 43.7650, longitude: -110.7290)
        let geocoder = StubGeocoder(reverse: ELVGeocodedAddress(latitude: 43.765, longitude: -110.729, isoCountryCode: "us", localitySubtitle: "Moose, WY"))
        let resolution = try await ELVPlaceResolver(searcher: StubSearch(results: [])).lookup(
            name: "Signal Mountain Overlook", locality: nil, urlPin: pin, viewport: nil,
            policy: ELVPlaceLookupPolicy(), geocoder: geocoder
        )
        #expect(resolution?.reverseLocality == "Moose, WY")
        #expect(resolution?.anchorCountryCode == "US")
        #expect(resolution?.point == nil)
        #expect(geocoder.callLog == ["reverse"])
    }

    @Test
    func `a missing placemark gets one nearby search for the trusted pin and accepts only the named place`() async throws {
        let pin = Point(latitude: 35.6586, longitude: 139.7454)
        let wrong = ELVGeocodedPlace(name: "芝公園", latitude: pin.latitude, longitude: pin.longitude)
        let tower = ELVGeocodedPlace(name: "Tokyo Tower", latitude: 35.65858, longitude: 139.74543, address: "4 Chome", locality: "Minato", isoCountryCode: "JP")
        let backend = NearbySearch([wrong, tower], queryError: .placemarkNotFound)
        let result = try await ELVPlaceResolver(searcher: backend).lookup(
            name: "Tokyo Tower", locality: nil, urlPin: pin, viewport: nil, policy: ELVPlaceLookupPolicy(), geocoder: MissingAddress()
        )
        #expect(result?.place == tower)
        #expect(result?.origin == .urlPin)
        #expect(backend.calls.withLock { $0 } == [300])
    }

    @Test
    func `the nearby search respects tighter distance limits and a failed reverse lookup is an ordinary miss`() async throws {
        let pin = Point(latitude: 35.6586, longitude: 139.7454)
        let backend = NearbySearch([
            ELVGeocodedPlace(name: "Unrelated", latitude: pin.latitude, longitude: pin.longitude),
            ELVGeocodedPlace(name: "Tokyo Tower", latitude: 35.66, longitude: 139.7454),
        ])
        let resolver = ELVPlaceResolver(searcher: backend)
        let policy = ELVPlaceLookupPolicy(pinMeters: 25)
        let result = try await resolver.lookup(name: "Tokyo Tower", locality: nil, urlPin: pin, viewport: nil, policy: policy, geocoder: MissingAddress())
        #expect(result == nil)
        let hinted = try await resolver.lookup(name: "Tokyo Tower", locality: nil, urlPin: nil, viewport: pin, policy: policy, geocoder: MissingAddress())
        #expect(hinted == nil)
        #expect(backend.calls.withLock { $0 } == [25])
    }

    @Test
    func `the fallback asks for the named landmark inside a required region`() {
        let pin = Point(latitude: -13.1631988, longitude: -72.5452621)
        let name = "Historic Sanctuary of Machu Picchu"
        let request = ELVMapKitPlaceSearch.nearbyRequest(name, at: pin, radiusMeters: 300)
        #expect(request.naturalLanguageQuery == name)
        #expect(request.regionPriority == .required)
        #expect(request.resultTypes == [.pointOfInterest, .physicalFeature])
        #expect(abs(request.region.center.latitude - pin.latitude) < 0.00001)
        #expect(abs(request.region.center.longitude - pin.longitude) < 0.00001)
    }

    @Test
    func `an unavailable nearby search still reverse geocodes the Machu Picchu pin`() async throws {
        let pin = Point(latitude: -13.1631988, longitude: -72.5452621)
        let backend = NearbySearch([], queryError: .placemarkNotFound, nearbyError: .directionsNotFound)
        let geocoder = StubGeocoder(reverse: ELVGeocodedAddress(latitude: pin.latitude, longitude: pin.longitude, isoCountryCode: "PE", localitySubtitle: "Urubamba, Cusco"))
        let resolution = try await ELVPlaceResolver(searcher: backend).lookup(
            name: "Historic Sanctuary of Machu Picchu", locality: nil, urlPin: pin, viewport: nil, policy: ELVPlaceLookupPolicy(), geocoder: geocoder
        )
        #expect(resolution?.reverseLocality == "Urubamba, Cusco")
        #expect(resolution?.anchorCountryCode == "PE")
        #expect(resolution?.place == nil)
        #expect(backend.calls.withLock { $0 } == [300])
        #expect(geocoder.callLog == ["reverse"])
    }

    @Test
    func `a missed Tokyo Tower pin preserves the explicit country while dropping the postal address from the second query`() async throws {
        let pin = Point(latitude: 35.6586, longitude: 139.7454)
        let backend = NearbySearch([], queryError: .placemarkNotFound)
        let resolver = ELVPlaceResolver(searcher: backend)
        let resolution = try await resolver.lookup(
            name: "東京タワー", locality: "4 Chome, Tokyo, Japan", urlPin: pin, viewport: nil, policy: ELVPlaceLookupPolicy(), geocoder: MissingAddress()
        )
        #expect(backend.names.withLock { $0 } == ["東京タワー"])
        #expect(resolution?.anchorCountryCode == "JP")
        #expect(resolution?.place == nil)
        #expect(resolution?.reverseLocality == nil)
        let ambiguous = try await resolver.lookup(name: "Tower", locality: "San Francisco, CA", urlPin: pin, viewport: nil, policy: ELVPlaceLookupPolicy(), geocoder: nil)
        #expect(ambiguous == nil)
    }

    @Test
    func `the narrower query can recover an identified translated POI but cannot promote a neighboring business`() async throws {
        let pin = Point(latitude: 35.6586, longitude: 139.7454)
        func lookup(_ place: ELVGeocodedPlace) async throws -> ELVPlaceResolver.Resolution? {
            try await ELVPlaceResolver(searcher: NearbySearch([place])).lookup(
                name: "東京タワー", locality: "4 Chome, Tokyo, Japan", urlPin: pin, viewport: nil, policy: ELVPlaceLookupPolicy(), geocoder: nil
            )
        }
        var tower = ELVGeocodedPlace(name: "Tokyo Tower", latitude: 35.6585, longitude: 139.7454, category: "MKPOICategoryLandmark", isoCountryCode: "JP")
        let unidentified = try await lookup(tower)
        #expect(unidentified?.place == nil)
        tower.placeID = "I1234567890ABCDEF"
        let translated = try await lookup(tower)
        #expect(translated?.place == tower)
        #expect(translated?.verifiedPlaceID == tower.placeID)
        tower.name = "Tower Shop"
        tower.latitude = 35.6592
        let neighboring = try await lookup(tower)
        #expect(neighboring?.place == nil)
    }

    @Test
    func `multiple possible translations at the same pin cannot supply a name`() async throws {
        let pin = Point(latitude: 35.6586, longitude: 139.7454)
        let backend = StubSearch(results: [
            ELVGeocodedPlace(name: "Tokyo Tower", latitude: pin.latitude, longitude: pin.longitude),
            ELVGeocodedPlace(name: "Tower Shop", latitude: 35.6587, longitude: pin.longitude),
        ])
        let resolution = try await ELVPlaceResolver(searcher: backend).lookup(
            name: "東京タワー", locality: nil, urlPin: pin, viewport: nil, policy: ELVPlaceLookupPolicy(), geocoder: nil
        )
        #expect(resolution == nil)
    }

    @Test
    func `a cancelled lookup never starts another search or reverse geocode`() async {
        let backend = NearbySearch([])
        let geocoder = StubGeocoder()
        let resolver = ELVPlaceResolver(searcher: backend)
        let pin = Point(latitude: 35.6586, longitude: 139.7454)
        await #expect(throws: CancellationError.self) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.cancelAll()
                group.addTask {
                    _ = try await resolver.lookup(name: "Tokyo Tower", locality: nil, urlPin: pin, viewport: nil, policy: ELVPlaceLookupPolicy(), geocoder: geocoder)
                }
                try await group.waitForAll()
            }
        }
        #expect(backend.calls.withLock { $0 }.isEmpty)
        #expect(geocoder.callLog.isEmpty)
    }

    @Test
    func `throttling does not trigger another request`() async {
        let backend = NearbySearch([], queryError: .loadingThrottled)
        let pin = Point(latitude: 35.6586, longitude: 139.7454)
        await #expect(throws: MKError.self) {
            try await ELVPlaceResolver(searcher: backend).lookup(
                name: "Tokyo Tower", locality: nil, urlPin: pin, viewport: nil, policy: ELVPlaceLookupPolicy(), geocoder: nil
            )
        }
        #expect(backend.calls.withLock { $0 }.isEmpty)
    }

    @Test
    func `policy radii clamp so a pack can tune but never disable the guards`() {
        let wide = ELVPlaceLookupPolicy(pinMeters: 1e9, addressMeters: -5, regionMeters: .nan)
        #expect(wide.pinMeters == 200_000)
        #expect(wide.addressMeters == 1)
        #expect(wide.regionMeters == 20000)
    }
}
