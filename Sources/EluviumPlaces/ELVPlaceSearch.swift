import Contacts
import EluviumCore
import Foundation
import MapKit
import Synchronization

/// One place candidate from a search backend.
public struct ELVGeocodedPlace: Sendable, Equatable {
    public var name: String
    public var latitude: Double
    public var longitude: Double
    public var address: String?
    /// The city-level component (the placemark's locality), separate from
    /// the full address line so packs can fill a `locality` field directly.
    public var locality: String?
    public var phone: String?
    /// The backend's point-of-interest category, verbatim (an
    /// `MKPointOfInterestCategory` raw value for the MapKit backend).
    public var category: String?
    /// The region above the locality (state, prefecture, or the country
    /// when there is none), for `localitySubtitle`.
    public var region: String?
    /// The county-level area (the placemark's `subAdministrativeArea`):
    /// `localitySubtitle`'s stand-in for a place outside any city (a lake,
    /// a trailhead), so it reads "Teton County, WY" rather than "WY".
    public var county: String?
    /// The ISO country code reported by the search backend, when available.
    public var isoCountryCode: String?
    /// Raw MapKit identifier, subject to a stricter match before it can
    /// select a place page. Address geocodes never supply this identifier.
    var placeID: String?

    /// Creates a candidate from a named point and optional place details.
    /// Supply `locality`, `county`, and `region` to populate `localitySubtitle`.
    public init(
        name: String, latitude: Double, longitude: Double, address: String? = nil, locality: String? = nil,
        phone: String? = nil, category: String? = nil, region: String? = nil, county: String? = nil, isoCountryCode: String? = nil
    ) {
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.address = address
        self.locality = locality
        self.phone = phone
        self.category = category
        self.region = region
        self.county = county
        self.isoCountryCode = isoCountryCode
    }

    /// "City, Region" ("Moose, WY"), the county standing in for a missing
    /// city ("Teton County, WY"), or whichever half exists.
    public var localitySubtitle: String? {
        let city = [locality, county]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        let area = region?.trimmingCharacters(in: .whitespaces)
        let parts = [city, area == city ? nil : area].compactMap { $0?.isEmpty == false ? $0 : nil }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

/// A place search backend. `near` biases the search region; it must never be
/// treated as a filter by implementations — the guards do the filtering.
public protocol ELVPlaceSearching: Sendable {
    func search(_ query: String, near: ELVAnchorLadder.Point?, radiusMeters: Double) async throws -> [ELVGeocodedPlace]
}

/// An optional second search by name in a small region around a trusted
/// pin. A street address from the first query is omitted on this pass.
protocol ELVNearbyPlaceSearching: ELVPlaceSearching {
    func nearby(_ name: String, at pin: ELVAnchorLadder.Point, radiusMeters: Double) async throws -> [ELVGeocodedPlace]
}

/// An exact Apple place identifier, separate from a free-text search.
protocol ELVIdentifiedPlaceSearching: ELVPlaceSearching {
    func identified(_ id: String) async throws -> ELVGeocodedPlace?
}

/// Reverse geocoding can request a specific locale. A result may be a
/// street or a neighboring POI, so the resolver must verify its identifier.
protocol ELVLocalizedPlaceSearching: ELVPlaceSearching {
    func localizedPlaces(at pin: ELVAnchorLadder.Point, language: String) async throws -> [ELVGeocodedPlace]
}

/// A place lookup that outran its deadline (`place.mapKitLookup`).
/// `MKLocalSearch.start`-based backends cannot be cancelled reliably, so on
/// expiry the search is abandoned, not awaited; the enrichment layer's catch
/// maps this like any other lookup failure — never a silent nil.
public struct ELVPlaceLookupTimeout: Error, Sendable, Equatable {
    public let seconds: Double

    public init(seconds: Double) {
        self.seconds = seconds
    }
}

/// The distance / echo guards a lookup result must pass
/// (`place.mapKitLookup`). Ported from TripDays' `PlaceGeocoder`.
public enum ELVPlaceLookupGuards {
    /// Whether any candidate field echoes any token of the query. Geocoders
    /// pattern-match aggressively on names they can't really resolve
    /// ("Shinjuku Gyoen National Garden 新宿御苑" once returned a Tateyama
    /// placemark, ~90 km off but inside the radius), so a result that
    /// repeats none of the query's words is a junk match. Tokens are Latin
    /// letter/digit runs and CJK runs, 2+ characters each, compared case-
    /// and diacritic-insensitively by containment in either direction (so
    /// "Kamakura" matches a "Kamakura-shi" locality). Permissive by design:
    /// a query with no usable tokens passes as unjudgeable, and a false
    /// pass just leaves the distance guard to decide.
    public static func echoes(query: String, fields: [String?]) -> Bool {
        let tokens = queryTokens(query)
        guard !tokens.isEmpty else { return true }
        let folded = fields.compactMap { field -> String? in
            guard let field, !field.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return fold(field)
        }
        guard !folded.isEmpty else { return false }
        return tokens.contains { token in
            folded.contains { $0.contains(token) || token.contains($0) }
        }
    }

    /// The first result that passes both guards: echoes the query, and sits
    /// within `maxMeters` of `anchor` (a match implausibly far from the
    /// anchor is discarded — same-named places exist everywhere).
    public static func firstTrusted(
        query: String,
        results: [ELVGeocodedPlace],
        anchor: ELVAnchorLadder.Point,
        maxMeters: Double
    ) -> ELVGeocodedPlace? {
        results.first { candidate in
            guard validCoordinate(candidate.latitude, candidate.longitude), echoes(query: query, fields: [candidate.name, candidate.address]) else { return false }
            let distance = ELVPlaceMatcher.distanceMeters(
                fromLatitude: candidate.latitude, longitude: candidate.longitude,
                toLatitude: anchor.latitude, longitude: anchor.longitude
            )
            return distance <= maxMeters
        }
    }

    static func validCoordinate(_ latitude: Double, _ longitude: Double) -> Bool {
        abs(latitude) <= 90 && abs(longitude) <= 180 && (latitude != 0 || longitude != 0)
    }

    /// A name-only query can return something near the device with a few
    /// words in common. Require a unique full name and check any locality
    /// supplied by the share before accepting even the postal address.
    fileprivate static func unanchoredMatch(name: String, locality: String?, results: [ELVGeocodedPlace]) -> ELVGeocodedPlace? {
        let key = normalized(name)
        guard !key.isEmpty else { return nil }
        let components = locality?.split(separator: ",").map { normalized(String($0)) }.filter { !$0.isEmpty } ?? []
        var match: ELVGeocodedPlace?
        for place in results where validCoordinate(place.latitude, place.longitude) && normalized(place.name) == key {
            let fields = [place.locality, place.region, place.county, place.address].compactMap { $0.map(normalized) }
            guard components.allSatisfy({ part in
                if ELVCountry.namesCountry(part), let country = ELVCountry.code(for: place.isoCountryCode) {
                    return ELVCountry.code(for: part) == country
                }
                return fields.contains { $0.contains(part) }
            }) else { continue }
            if let match, match != place { return nil }
            match = place
        }
        return match
    }

    /// MapKit ranks by relevance to the device as well as the query. Look
    /// through all results, prioritizing a matching name, then proximity.
    /// Only a nearby pin can support an alias ("Benu Restaurant" for
    /// "Benu") or a spelling in another script.
    fileprivate static func nearbyMatch(
        name: String, results: [ELVGeocodedPlace], anchor: ELVAnchorLadder.Point,
        maxMeters: Double, trusted: Bool, country: String?, requireVerifiedAlias: Bool = false
    ) -> ELVGeocodedPlace? {
        let key = normalized(name)
        guard !key.isEmpty else { return nil }
        var best: (place: ELVGeocodedPlace, distance: Double)?
        var alias: ELVGeocodedPlace?
        var ambiguous = false
        for place in results where validCoordinate(place.latitude, place.longitude) {
            if let country, let code = ELVCountry.code(for: place.isoCountryCode), country != code { continue }
            let distance = ELVPlaceMatcher.distanceMeters(
                fromLatitude: place.latitude, longitude: place.longitude,
                toLatitude: anchor.latitude, longitude: anchor.longitude
            )
            guard distance <= maxMeters else { continue }
            let candidate = normalized(place.name)
            guard !candidate.isEmpty else { continue }
            if candidate == key {
                if let best, best.distance <= distance { continue }
                best = (place, distance)
                continue
            }
            // A group of businesses can share a building. Proximity cannot
            // decide which of several names is the translated spelling.
            guard trusted, best == nil, distance <= 100 else { continue }
            let localized = key.unicodeScalars.contains(where: isCJK) != candidate.unicodeScalars.contains(where: isCJK)
            guard localized || ELVPlaceMatcher.score(.init(name: key), .init(name: candidate))?.nameSimilarity == 1 else { continue }
            if let alias, alias != place { ambiguous = true }
            alias = place
        }
        if let best { return best.place }
        guard let alias, !ambiguous else { return nil }
        if requireVerifiedAlias, verifiedPlaceID(for: alias, name: name, anchor: anchor, results: results) == nil { return nil }
        return alias
    }

    /// A web card can replace a shared name and photo. Require a unique
    /// POI near a trusted pin, even if a broader match can supply metadata.
    fileprivate static func verifiedPlaceID(
        for place: ELVGeocodedPlace, name: String, anchor: ELVAnchorLadder.Point?, results: [ELVGeocodedPlace]
    ) -> String? {
        guard let anchor, let id = place.placeID, !id.isEmpty, place.category?.isEmpty == false else { return nil }
        func distance(_ point: ELVGeocodedPlace) -> Double {
            ELVPlaceMatcher.distanceMeters(
                fromLatitude: point.latitude, longitude: point.longitude,
                toLatitude: anchor.latitude, longitude: anchor.longitude
            )
        }
        let key = normalized(name)
        let matched = normalized(place.name)
        let exact = key == matched
        let translated = key.unicodeScalars.contains(where: isCJK) != matched.unicodeScalars.contains(where: isCJK)
        guard (exact && distance(place) <= 100) || (translated && distance(place) <= 30) else { return nil }
        for other in results where other.placeID != id && validCoordinate(other.latitude, other.longitude) {
            if distance(other) <= 100, !exact || normalized(other.name) == key { return nil }
        }
        return id
    }

    private static func normalized(_ name: String) -> String {
        fold(name).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func queryTokens(_ query: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var currentIsCJK = false
        func flush() {
            if current.count >= 2 { tokens.append(fold(current)) }
            current = ""
        }
        for scalar in query.unicodeScalars {
            if isCJK(scalar) {
                if !currentIsCJK { flush() }
                currentIsCJK = true
                current.unicodeScalars.append(scalar)
            } else if CharacterSet.alphanumerics.contains(scalar) {
                if currentIsCJK { flush() }
                currentIsCJK = false
                current.unicodeScalars.append(scalar)
            } else {
                flush()
            }
        }
        flush()
        return tokens
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00 ... 0x9FFF).contains(scalar.value)
            || (0x3400 ... 0x4DBF).contains(scalar.value)
            || (0x3040 ... 0x30FF).contains(scalar.value)
            || (0xAC00 ... 0xD7AF).contains(scalar.value)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}

/// The MapKit backend: MKLocalSearch with the anchor as a region bias.
public struct ELVMapKitPlaceSearch: ELVNearbyPlaceSearching, ELVIdentifiedPlaceSearching, ELVLocalizedPlaceSearching {
    /// Keep system I/O separate from request construction and error handling.
    var searchItems: @Sendable (MKLocalSearch.Request) async throws -> [MKMapItem] = { request in
        try await MKLocalSearch(request: request).start().mapItems
    }

    /// Creates a search backend that uses MapKit.
    public init() {}

    /// Searches for addresses, points of interest, and physical features.
    /// When supplied, `near` and `radiusMeters` bias the results.
    public func search(_ query: String, near: ELVAnchorLadder.Point?, radiusMeters: Double) async throws -> [ELVGeocodedPlace] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.address, .pointOfInterest, .physicalFeature]
        if let near {
            request.region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: near.latitude, longitude: near.longitude),
                latitudinalMeters: radiusMeters * 2,
                longitudinalMeters: radiusMeters * 2
            )
        }
        return try await places(from: request)
    }

    func nearby(_ name: String, at pin: ELVAnchorLadder.Point, radiusMeters: Double) async throws -> [ELVGeocodedPlace] {
        let request = Self.nearbyRequest(name, at: pin, radiusMeters: radiusMeters)
        return try await places(from: request)
    }

    /// A spatial POI listing can be unavailable even when named searches
    /// work. Ask for the actual landmark inside this pin's small region.
    static func nearbyRequest(_ name: String, at pin: ELVAnchorLadder.Point, radiusMeters: Double) -> MKLocalSearch.Request {
        let center = CLLocationCoordinate2D(latitude: pin.latitude, longitude: pin.longitude)
        let region = MKCoordinateRegion(center: center, latitudinalMeters: radiusMeters * 2, longitudinalMeters: radiusMeters * 2)
        let request = MKLocalSearch.Request(naturalLanguageQuery: name, region: region)
        request.regionPriority = .required
        request.resultTypes = [.pointOfInterest, .physicalFeature]
        return request
    }

    private func places(from request: MKLocalSearch.Request) async throws -> [ELVGeocodedPlace] {
        do {
            return try await searchItems(request).compactMap(Self.place)
        } catch let error as MKError where error.code == .placemarkNotFound {
            // MapKit reports an empty answer as an error; the resolver must
            // see "no results", not "MapKit failed".
            return []
        }
    }

    func identified(_ id: String) async throws -> ELVGeocodedPlace? {
        guard let identifier = MKMapItem.Identifier(rawValue: id) else { return nil }
        let item = try await MKMapItemRequest(mapItemIdentifier: identifier).mapItem
        return Self.place(from: item)
    }

    func localizedPlaces(at pin: ELVAnchorLadder.Point, language: String) async throws -> [ELVGeocodedPlace] {
        guard #available(iOS 26, macOS 26, macCatalyst 26, *),
              let request = MKReverseGeocodingRequest(location: CLLocation(latitude: pin.latitude, longitude: pin.longitude)) else { return [] }
        request.preferredLocale = Locale(identifier: language)
        return try await request.mapItems.compactMap(Self.place)
    }

    private static func place(from item: MKMapItem) -> ELVGeocodedPlace? {
        // Reusing the search text for a nameless result would make an
        // unrelated address look like an exact match.
        guard let name = item.name, !name.isEmpty else { return nil }
        let coordinate = item.placemark.coordinate
        let postal = item.placemark.postalAddress.map {
            CNPostalAddressFormatter.string(from: $0, style: .mailingAddress).split(whereSeparator: \.isNewline).joined(separator: ", ")
        }
        var place = ELVGeocodedPlace(
            name: name,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            address: ELVPlaceNames.distinct(postal, from: item.name),
            locality: item.placemark.locality,
            phone: item.phoneNumber,
            category: item.pointOfInterestCategory?.rawValue,
            region: item.placemark.administrativeArea ?? item.placemark.country,
            county: item.placemark.subAdministrativeArea,
            isoCountryCode: item.placemark.isoCountryCode
        )
        place.placeID = item.identifier?.rawValue
        return place
    }
}

/// The anchored place resolver: ladder + search + guards in one call. Skip
/// beats wrong throughout — an unanchored lookup may fill METADATA (name,
/// address, phone, category) but never lands a coordinate.
public struct ELVPlaceResolver: Sendable {
    public struct Resolution: Sendable, Equatable {
        /// The trusted pin, nil when nothing earned one.
        public var point: ELVAnchorLadder.Point?
        public var origin: ELVAnchorLadder.Origin?
        /// The matched place's metadata, nil when no search match passed.
        public var place: ELVGeocodedPlace?
        /// A reverse-geocoded subtitle for an unmatched URL pin when the
        /// link provides a street address or no locality.
        public var reverseLocality: String?
        /// Country from a geocode or an explicit country in the shared address.
        var anchorCountryCode: String?
        /// The POI identifier, only when the pin and search agree.
        var verifiedPlaceID: String?
    }

    private let searcher: any ELVPlaceSearching
    private let config: ELVAnchorLadder.Config
    /// Per-search deadline (seconds), clamped to 0.1 ... 60. MapKit is the
    /// only async platform lookup with no budget of its own — `MKLocalSearch`
    /// can hang — so the race in `search` unblocks the caller at this bound.
    private let timeoutSeconds: Double

    public init(
        searcher: any ELVPlaceSearching = ELVMapKitPlaceSearch(),
        config: ELVAnchorLadder.Config = ELVAnchorLadder.Config(),
        timeoutSeconds: Double = 10
    ) {
        self.searcher = searcher
        self.config = config
        self.timeoutSeconds = timeoutSeconds.isNaN ? 10 : min(max(timeoutSeconds, 0.1), 60)
    }

    /// Resolves `name` against the available anchors. A URL pin anchors the
    /// search tightly (`nearMeters`) and stays the pin even when the search
    /// misses; a viewport biases a metadata-only lookup (`farMeters`)
    /// whose coordinate is never adopted; no anchor at all skips the
    /// search entirely rather than gamble on a same-named place anywhere.
    ///
    /// A backend failure or deadline expiry throws — "MapKit failed" must
    /// stay distinguishable from "no results" — while nil remains the
    /// genuinely-nothing answer: no anchor at all, or no trusted match on
    /// the metadata-only path.
    public func resolve(name: String, urlPin: ELVAnchorLadder.Point?, viewport: ELVAnchorLadder.Point? = nil) async throws -> Resolution? {
        if let urlPin {
            let results = try await search(name, near: urlPin, radiusMeters: config.nearMeters)
            let match = ELVPlaceLookupGuards.firstTrusted(query: name, results: results, anchor: urlPin, maxMeters: config.nearMeters)
            // The match's own coordinate is the exact one; the pin validated it.
            let point = match.map { ELVAnchorLadder.Point(latitude: $0.latitude, longitude: $0.longitude) } ?? urlPin
            return Resolution(point: point, origin: .urlPin, place: match)
        }
        if let viewport {
            let results = try await search(name, near: viewport, radiusMeters: config.farMeters)
            let match = ELVPlaceLookupGuards.firstTrusted(query: name, results: results, anchor: viewport, maxMeters: config.farMeters)
            return match.map { Resolution(point: nil, origin: nil, place: $0) }
        }
        return nil
    }

    /// Searches for a place by name, using a pin, street address, or viewport
    /// to narrow the results when available.
    ///
    /// - A URL pin anchors the search and the match must sit within
    ///   `policy.pinMeters` of it.
    /// - Without a pin, a street address in `locality` requires a valid
    ///   result from `geocoder` before a search can run. If no place matches
    ///   within `policy.addressMeters`, the result retains the geocoded pin.
    /// - A viewport can supply metadata within `policy.pinMeters` only.
    /// - With no anchor, only one unambiguous matching name can supply metadata.
    ///
    /// On a missed URL pin, `geocoder` can supply a locality subtitle when
    /// the link provides a street address or no locality.
    public func lookup(
        name: String,
        locality: String?,
        urlPin: ELVAnchorLadder.Point?,
        viewport: ELVAnchorLadder.Point?,
        policy: ELVPlaceLookupPolicy,
        geocoder: (any ELVGeocoding)?
    ) async throws -> Resolution? {
        try Task.checkCancellation()
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let trimmedLocality = locality?.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = [name, trimmedLocality].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: ", ")
        let hasAddress = trimmedLocality.map(ELVAddressAnchor.looksLikeStreetAddress) ?? false

        var addressAnchor: ELVAnchorLadder.Point?
        var country: String?
        if urlPin == nil, let address = trimmedLocality, hasAddress {
            guard let geocoder, let place = try await geocoder.forwardGeocode(address),
                  ELVAddressAnchor.isPlausible(place, for: address)
            else { return nil }
            addressAnchor = ELVAnchorLadder.Point(latitude: place.latitude, longitude: place.longitude)
            country = place.countryCode
        } else if urlPin != nil, let address = trimmedLocality, address.contains(","),
                  let last = address.split(separator: ",").last, ELVCountry.namesCountry(String(last)) {
            // A two-letter postal region such as CA cannot establish a country.
            country = ELVCountry.code(for: String(last))
        }
        let trusted = urlPin ?? addressAnchor
        let anchor = trusted ?? viewport
        let radius = addressAnchor != nil ? policy.addressMeters : policy.pinMeters
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        var results = try await boundedSearch(until: deadline) {
            try await searcher.search(query, near: anchor, radiusMeters: policy.regionMeters / 2)
        }

        var match = if let anchor {
            ELVPlaceLookupGuards.nearbyMatch(
                name: name, results: results, anchor: anchor, maxMeters: radius, trusted: trusted != nil, country: country
            )
        } else {
            ELVPlaceLookupGuards.unanchoredMatch(name: name, locality: trimmedLocality, results: results)
        }
        if match == nil, let urlPin, let backend = searcher as? any ELVNearbyPlaceSearching,
           ELVPlaceLookupGuards.validCoordinate(urlPin.latitude, urlPin.longitude), ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let radius = min(300, radius)
            results = try await nearbyPlaces(name, at: urlPin, radius: radius, backend: backend, deadline: deadline)
            // The second pass omitted any supplied address. Accept a
            // translated spelling only for an identified POI at the pin.
            match = ELVPlaceLookupGuards.nearbyMatch(
                name: name, results: results, anchor: urlPin, maxMeters: radius, trusted: true, country: country, requireVerifiedAlias: true
            )
        }
        if let match {
            let origin: ELVAnchorLadder.Origin? = urlPin != nil ? .urlPin : (addressAnchor != nil ? .geocodeAnchored : nil)
            let point = trusted.map { _ in ELVAnchorLadder.Point(latitude: match.latitude, longitude: match.longitude) }
            let placeID = ELVPlaceLookupGuards.verifiedPlaceID(for: match, name: name, anchor: trusted, results: results)
            return Resolution(point: point, origin: origin, place: match, anchorCountryCode: country, verifiedPlaceID: placeID)
        }
        var resolution = Resolution(point: addressAnchor, origin: addressAnchor != nil ? .geocodeAnchored : nil, place: nil, anchorCountryCode: country)
        // A full street address and a city subtitle are separate fields.
        if (trimmedLocality?.isEmpty ?? true) || (urlPin != nil && hasAddress), let trusted, let geocoder,
           let reversed = try await reverseGeocode(trusted, using: geocoder),
           ELVPlaceLookupGuards.validCoordinate(reversed.latitude, reversed.longitude),
           country == nil || reversed.countryCode == nil || country == reversed.countryCode,
           ELVPlaceMatcher.distanceMeters(
               fromLatitude: reversed.latitude, longitude: reversed.longitude,
               toLatitude: trusted.latitude, longitude: trusted.longitude
           ) <= policy.addressMeters {
            resolution.reverseLocality = reversed.localitySubtitle
            resolution.anchorCountryCode = reversed.countryCode ?? country
        }
        return resolution.point == nil && resolution.reverseLocality == nil && resolution.anchorCountryCode == nil ? nil : resolution
    }

    private func nearbyPlaces(
        _ name: String, at pin: ELVAnchorLadder.Point, radius: Double,
        backend: any ELVNearbyPlaceSearching, deadline: ContinuousClock.Instant
    ) async throws -> [ELVGeocodedPlace] {
        do {
            return try await boundedSearch(until: deadline) {
                try await backend.nearby(name, at: pin, radiusMeters: radius)
            }
        } catch let error as MKError where error.code == .directionsNotFound {
            // Some MapKit backends report this for an unavailable nearby
            // lookup. The pin is still valid for the host's reverse geocoder.
            try Task.checkCancellation()
            return []
        }
    }

    private func reverseGeocode(_ pin: ELVAnchorLadder.Point, using geocoder: any ELVGeocoding) async throws -> ELVGeocodedAddress? {
        try Task.checkCancellation()
        do {
            let address = try await geocoder.reverseGeocode(latitude: pin.latitude, longitude: pin.longitude)
            try Task.checkCancellation()
            return address
        } catch let error as MKError where error.code == .placemarkNotFound {
            // A pin can sit on a bridge or in a park with no postal address.
            return nil
        }
    }

    func identified(_ id: String) async throws -> ELVGeocodedPlace? {
        guard let backend = searcher as? any ELVIdentifiedPlaceSearching else { return nil }
        let results = try await boundedSearch(until: .now.advanced(by: .seconds(timeoutSeconds))) {
            guard let place = try await backend.identified(id) else { return [] }
            return [place]
        }
        guard let place = results.first, place.placeID == id, ELVPlaceLookupGuards.validCoordinate(place.latitude, place.longitude) else { return nil }
        return place
    }

    func localizedName(for id: String, at pin: ELVAnchorLadder.Point, language: String) async throws -> String? {
        guard let backend = searcher as? any ELVLocalizedPlaceSearching,
              ELVPlaceLookupGuards.validCoordinate(pin.latitude, pin.longitude) else { return nil }
        let results = try await boundedSearch(until: .now.advanced(by: .seconds(timeoutSeconds))) {
            try await backend.localizedPlaces(at: pin, language: language)
        }
        return results.first { place in
            place.placeID == id && ELVPlaceLookupGuards.validCoordinate(place.latitude, place.longitude)
                && ELVPlaceMatcher.distanceMeters(fromLatitude: pin.latitude, longitude: pin.longitude, toLatitude: place.latitude, longitude: place.longitude) <= 100
        }?.name
    }

    // MARK: - Deadline race

    /// One backend search raced against `timeoutSeconds`, first result
    /// winning. The losing search is abandoned (`abandonableSearch`) rather
    /// than awaited, so the group — and the caller — unblocks the moment
    /// either child finishes.
    private func search(_ query: String, near anchor: ELVAnchorLadder.Point?, radiusMeters: Double) async throws -> [ELVGeocodedPlace] {
        try await boundedSearch(until: .now.advanced(by: .seconds(timeoutSeconds))) {
            try await searcher.search(query, near: anchor, radiusMeters: radiusMeters)
        }
    }

    private typealias BackendSearch = @Sendable () async throws -> [ELVGeocodedPlace]

    private func boundedSearch(until deadline: ContinuousClock.Instant, operation: @escaping BackendSearch) async throws -> [ELVGeocodedPlace] {
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: [ELVGeocodedPlace].self) { group in
            group.addTask {
                do {
                    return try await Self.abandonableSearch(operation)
                } catch let error as MKError where error.code == .placemarkNotFound {
                    return []
                }
            }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw ELVPlaceLookupTimeout(seconds: timeoutSeconds)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw ELVPlaceLookupTimeout(seconds: timeoutSeconds) }
            try Task.checkCancellation()
            return first
        }
    }

    private typealias SearchContinuation = CheckedContinuation<[ELVGeocodedPlace], any Error>

    /// The exactly-once resume state for `abandonableSearch`.
    private enum SearchState {
        case pending
        case running(SearchContinuation, Task<Void, Never>)
        case finished

        /// The continuation if still resumable, transitioning to `finished`.
        mutating func take() -> (continuation: SearchContinuation, task: Task<Void, Never>)? {
            defer { self = .finished }
            guard case let .running(continuation, task) = self else { return nil }
            return (continuation, task)
        }
    }

    /// Reference box around the exactly-once state: `Mutex` is `~Copyable`,
    /// so closures capture the *local* by reference, which region analysis
    /// refuses to send into the unstructured task — a `Sendable` class box
    /// gives every closure the same shareable reference instead.
    private final class SearchStateBox: Sendable {
        let state = Mutex<SearchState>(.pending)
    }

    /// Runs one backend search behind an exactly-once continuation.
    /// Cancellation — the deadline racer winning — resumes early with
    /// `CancellationError`; the backend's own completion resumes only when
    /// it gets there first, otherwise it lands in the void instead of
    /// double-resuming. Cancel the backend task too, but don't force the
    /// deadline to wait for a backend that ignores cancellation.
    private static func abandonableSearch(_ operation: @escaping BackendSearch) async throws -> [ELVGeocodedPlace] {
        let box = SearchStateBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: SearchContinuation) in
                let started = box.state.withLock { current -> Bool in
                    guard case .pending = current else { return false }
                    let task = Task {
                        do {
                            try Task.checkCancellation()
                            let results = try await operation()
                            box.state.withLock { $0.take() }?.continuation.resume(returning: results)
                        } catch {
                            box.state.withLock { $0.take() }?.continuation.resume(throwing: error)
                        }
                    }
                    current = .running(continuation, task)
                    return true
                }
                if !started { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let pending = box.state.withLock { $0.take() }
            pending?.task.cancel()
            pending?.continuation.resume(throwing: CancellationError())
        }
    }
}
