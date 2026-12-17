import EluviumCatalog
import EluviumCore
import EluviumNet
import Foundation
import Testing
@testable import EluviumPlaces

/// Serialized: every test re-registers ops in the shared process-wide
/// registry, and parallel re-registration would race across tests.
@Suite("Places native ops", .serialized)
struct ELVPlacesOpsTests {
    private let match = ELVGeocodedPlace(name: "Benu Restaurant", latitude: 37.7855, longitude: -122.3994, address: "22 Hawthorne St", locality: "San Francisco")

    @Test
    func `geo anchorLadder registers as a sync op with config knobs as inputs`() throws {
        ELVPlacesOps.register(searcher: StubSearch(results: [match]))
        let op = try #require(ELVNativeOps.lookup("geo.anchorLadder"))
        let outputs = try #require(op(["urlLat": "37.7854", "urlLng": "-122.3993"], ELVExtractionContext()))
        #expect(outputs["geo"] == .geo(latitude: 37.7854, longitude: -122.3993))
        #expect(outputs["origin"] == .text("urlPin"))
        // The pack's own radii ride as inputs: a 100 m far radius rejects a
        // ~70 m-off geocode's plausible tier only when tightened below it.
        let tightened = op([
            "geoLat": "37.7860", "geoLng": "-122.3990",
            "viewportLat": "37.7854", "viewportLng": "-122.3993",
            "nearMeters": "10", "farMeters": "20",
        ], ELVExtractionContext())
        #expect(tightened == nil)
    }

    @Test
    func `place mapKitLookup registers as an async op and gates capabilities`() async throws {
        ELVPlacesOps.register(searcher: StubSearch(results: [match]))
        #expect(ELVNativeOps.isRegistered("place.mapKitLookup"))
        #expect(ELVNativeOps.isRegistered("place.mapKitLookup@1"))
        let op = try #require(ELVNativeOps.lookupAsync("place.mapKitLookup"))
        let outputs = try #require(await op(["name": "Benu", "urlLat": "37.7854", "urlLng": "-122.3993"], ELVExtractionContext()))
        #expect(outputs["geo"] == .geo(latitude: 37.7855, longitude: -122.3994))
        #expect(outputs["address"] == .text("22 Hawthorne St"))
        #expect(outputs["locality"] == .text("San Francisco"))
        #expect(outputs["origin"] == .text("urlPin"))
        let skipped = try await op(["name": "Benu"], ELVExtractionContext())
        #expect(skipped == nil)
    }

    @Test
    func `Absurd pack radii are clamped before they dissolve the trust ladder`() throws {
        ELVPlacesOps.register(searcher: StubSearch())
        let op = try #require(ELVNativeOps.lookup("geo.anchorLadder"))
        // farMeters 1e9 clamps to 200 km (`ELVAnchorLadder.Config`): a
        // geocode ~250 km from the viewport still fails the plausible tier.
        let outputs = op([
            "geoLat": "40.0354", "geoLng": "-122.3993",
            "viewportLat": "37.7854", "viewportLng": "-122.3993",
            "farMeters": "1000000000",
        ], ELVExtractionContext())
        #expect(outputs == nil)
    }

    @Test
    func `Out-of-range and null-island coordinates never enter the ladder`() throws {
        ELVPlacesOps.register(searcher: StubSearch())
        let op = try #require(ELVNativeOps.lookup("geo.anchorLadder"))
        #expect(op(["urlLat": "91", "urlLng": "-122.3993"], ELVExtractionContext()) == nil)
        #expect(op(["urlLat": "37.7854", "urlLng": "181"], ELVExtractionContext()) == nil)
        #expect(op(["urlLat": "0", "urlLng": "0"], ELVExtractionContext()) == nil)
    }

    @Test
    func `place mapKitLookup propagates a backend failure as a thrown error`() async throws {
        ELVPlacesOps.register(searcher: ThrowingStubSearch())
        let op = try #require(ELVNativeOps.lookupAsync("place.mapKitLookup"))
        await #expect(throws: ThrowingStubSearch.StubError()) {
            _ = try await op(["name": "Benu", "urlLat": "37.7854", "urlLng": "-122.3993"], ELVExtractionContext())
        }
    }

    @Test
    func `place mapKitLookup returns nil only for genuinely-no-results`() async throws {
        ELVPlacesOps.register(searcher: StubSearch(results: []))
        let op = try #require(ELVNativeOps.lookupAsync("place.mapKitLookup"))
        // Viewport-only with an empty answer: nothing matched, so nil.
        let empty = try await op(["name": "Benu", "viewportLat": "37.7854", "viewportLng": "-122.3993"], ELVExtractionContext())
        #expect(empty == nil)
        // URL-pin with an empty answer: the pin itself still resolves.
        let pinned = try await op(["name": "Benu", "urlLat": "37.7854", "urlLng": "-122.3993"], ELVExtractionContext())
        #expect(pinned?["geo"] == .geo(latitude: 37.7854, longitude: -122.3993))
        #expect(pinned?["origin"] == .text("urlPin"))
    }

    // MARK: - The starter pack's mapkit place flow

    private struct ParkCard: ELVFetching {
        var localName = "Expo Culture Park"

        func fetch(_ url: URL, persona _: ELVUAPersona, referer _: URL?, accept _: String?, budget _: ELVFetchBudget) async throws -> ELVFetchResponse {
            #expect(url.query == "place-id=I123")
            let name = ELVRequestLocalization.language == "zh-Hans" ? localName : "Expo Culture Park"
            let card = #"{"placeId":"I123","name":"\#(name)","location":{"latitude":31.179629,"longitude":121.477068}}"#
            let body = #"<script id="shell-props">{"initialState":{"cards":[{"opts":{"placeRefinement":\#(card)}}]}}</script>"#
            return ELVFetchResponse(finalURL: url, status: 200, data: Data(body.utf8), bodyText: body, truncated: false)
        }
    }

    private actor ParkSearch: ELVLocalizedPlaceSearching {
        let localID: String?
        let latitude: Double
        private(set) var languages: [String] = []

        init(localID: String? = "I123", latitude: Double = 31.179629) {
            self.localID = localID
            self.latitude = latitude
        }

        func search(_: String, near _: ELVAnchorLadder.Point?, radiusMeters _: Double) async throws -> [ELVGeocodedPlace] {
            var park = ELVGeocodedPlace(name: "Expo Culture Park", latitude: 31.179629, longitude: 121.477068, address: "Jikun Road No.100", category: "Park", isoCountryCode: "CN")
            park.placeID = "I123"
            return [park]
        }

        func localizedPlaces(at pin: ELVAnchorLadder.Point, language: String) async throws -> [ELVGeocodedPlace] {
            languages.append(language)
            #expect(pin == ELVAnchorLadder.Point(latitude: 31.179641, longitude: 121.477081))
            var park = ELVGeocodedPlace(name: "世博文化公园", latitude: latitude, longitude: 121.477068, address: "济坤路100号")
            park.placeID = localID
            return [park]
        }
    }

    private func parkRecord(using search: ParkSearch, card: ParkCard = ParkCard(), language: String = "en") async throws -> ELVRecord {
        ELVPlacesOps.register(searcher: search)
        let (_, pack) = try starterSource("applemaps.place.mapkit")
        let url = try #require(URL(string: "https://maps.apple.com/place?coordinate=31.179641,121.477081&name=Expo%20Culture%20Park&map=explore"))
        let pipeline = ELVPipeline(pack: pack, fetcher: card)
        let run = await ELVRequestLocalization.$requestedLanguage.withValue(language) { await pipeline.run(url: url) }
        let record = try #require(run.record)
        #expect(record.sourceURL == url)
        #expect(record.fields["label"] == .text("Expo Culture Park"))
        #expect(record.fields["geo"] == .geo(latitude: 31.179641, longitude: 121.477081))
        #expect(record.fields["address"] == .text("Jikun Road No.100"))
        return record
    }

    @Test(arguments: ["en", "zh-Hans"])
    func `An Apple card echoing the shared name can use the same park's local MapKit name`(language: String) async throws {
        let search = ParkSearch()
        let record = try await parkRecord(using: search, language: language)
        #expect(await search.languages == ["zh-Hans"])
        #expect(record.fields["originalPlaceName"] == .text("世博文化公园"))
        #expect(record.provenance["originalPlaceName"]?.origin == "native:place.localizedAppleName@1")
    }

    @Test
    func `A nearby attraction, unidentified result or distant pin cannot supply the park name`() async throws {
        for search in [ParkSearch(localID: "I999"), ParkSearch(localID: nil), ParkSearch(latitude: 31.19)] {
            let record = try await parkRecord(using: search)
            #expect(await search.languages == ["zh-Hans"])
            #expect(record.fields["originalPlaceName"] == nil)
        }
    }

    @Test
    func `A localized Apple card needs no reverse lookup`() async throws {
        let search = ParkSearch()
        let record = try await parkRecord(using: search, card: ParkCard(localName: "世博文化公园"))
        #expect(record.fields["originalPlaceName"] == .text("世博文化公园"))
        #expect(await search.languages.isEmpty)
    }

    @Test
    func `An unverified pin or conflicting card ID cannot trigger a native name lookup`() async throws {
        let search = ParkSearch()
        ELVPlacesOps.register(searcher: search)
        let lookup = try #require(ELVNativeOps.lookupAsync("place.localizedAppleName@1"))
        let shared = try #require(URL(string: "https://maps.apple.com/place?coordinate=31.179641,121.477081&name=Expo%20Culture%20Park"))
        var context = ELVExtractionContext(url: shared, fields: ["geo": .geo(latitude: 31.179641, longitude: 121.477081)])
        let unverified = try await lookup(["language": "zh-Hans"], context)
        #expect(unverified == nil)
        context.url = try #require(URL(string: "https://maps.apple.com/place?place-id=I999"))
        context.fields["mapKitPlaceID"] = .text("I123")
        let conflicting = try await lookup(["language": "zh-Hans"], context)
        #expect(conflicting == nil)
        #expect(await search.languages.isEmpty)
    }

    private actor IdentifiedSearch: ELVIdentifiedPlaceSearching {
        private(set) var requests: [String] = []

        func identified(_ id: String) async throws -> ELVGeocodedPlace? {
            requests.append(id)
            var place = ELVGeocodedPlace(name: "Tokyo Tower", latitude: 35.6586, longitude: 139.7454, address: "Minato, Tokyo, Japan")
            place.placeID = "I123"
            return place
        }

        func search(_: String, near _: ELVAnchorLadder.Point?, radiusMeters _: Double) async throws -> [ELVGeocodedPlace] {
            Issue.record("The ID fallback must not search by name")
            return []
        }
    }

    @Test
    func `Apple ID-only cards fill missing details once and reject other identifiers`() async throws {
        let backend = IdentifiedSearch()
        ELVPlacesOps.register(searcher: backend)
        let (source, _) = try starterSource("applemaps.place.mapkit")
        let fields = try #require(source.fetch?.resolvedSteps.last?.fields)
        let url = try #require(URL(string: "https://maps.apple.com/place?place-id=I123"))
        let markup = #"<meta property="og:title" content="Tower on Apple Maps">"#
        let context = ELVExtractionContext(url: url, document: ELVDocument(html: markup))
        let result = try await ELVExtractor.extractAsync(fields: fields, context: context)
        #expect(result.values["metaName"] == .text("Tower"))
        #expect(result.values["pageAddress"] == .text("Minato, Tokyo, Japan"))
        #expect(result.values["pageGeo"] == .geo(latitude: 35.6586, longitude: 139.7454))
        let complete = """
        <script type="application/ld+json">
        {"@type":"TouristAttraction","name":"Tower","address":"Tokyo, Japan","geo":{"latitude":35.6586,"longitude":139.7454}}
        </script>
        """
        let page = ELVExtractionContext(url: url, document: ELVDocument(html: complete))
        let filled = try await ELVExtractor.extractAsync(fields: fields, context: page)
        #expect(filled.values["pageAddress"] == .text("Tokyo, Japan"))
        for link in ["maps://place?place-id=I123", "https://example.org/place?place-id=I123", "https://maps.apple.com/place?place-id=I123&coordinate=1,2"] {
            let input = try #require(URL(string: link))
            let skipped = try await ELVExtractor.extractAsync(fields: fields, context: ELVExtractionContext(url: input))
            #expect(skipped.values["pageGeo"] == nil)
        }
        #expect(await backend.requests == ["I123"])
        let different = try #require(URL(string: "https://maps.apple.com/place?place-id=I999"))
        let wrong = try await ELVExtractor.extractAsync(fields: fields, context: ELVExtractionContext(url: different))
        #expect(wrong.values["pageAddress"] == nil)
        #expect(wrong.values["pageGeo"] == nil)
        #expect(await backend.requests == ["I123", "I999"])
    }

    @Test
    func `a Golden Gate Bridge search cannot borrow a similarly named park's address`() async throws {
        let park = ELVGeocodedPlace(
            name: "Century Golden Bridge Park", latitude: 24.48, longitude: 118.1, address: "101 Jinqiao Road",
            locality: "Xiamen", phone: "123", category: "Park", region: "Fujian", isoCountryCode: "CN"
        )
        ELVPlacesOps.register(searcher: StubSearch(results: [park]))
        let (source, _) = try starterSource("applemaps.place.mapkit")
        let url = try #require(URL(string: "https://maps.apple.com/?q=Golden+Gate+Bridge"))
        let context = ELVExtractionContext(url: url)
        let result = try await ELVExtractor.extractAsync(fields: source.fields, context: context)
        let record = ELVAssembler.assemble(source: source, context: context, preExtracted: result)
        #expect(record.fields["label"] == .text("Golden Gate Bridge"))
        for field in ["address", "locality", "placeCountryCode", "phone", "poiCategory", "geo", "mapKitName"] {
            #expect(record.fields[field] == nil, "\(field)")
        }
    }

    @Test
    func `Apple keeps the address separate from the city and the two names`() async throws {
        let tower = ELVGeocodedPlace(name: "Tokyo Tower", latitude: 35.6586, longitude: 139.7454, address: "Tokyo Tower", locality: "Minato", isoCountryCode: "JP")
        ELVPlacesOps.register(searcher: StubSearch(results: [tower]))
        let (source, pack) = try starterSource("applemaps.place.mapkit")
        let input = try #require(ELVPastedInput.parse("https://maps.apple.com/place?name=東京タワー&address=4%20Chome,%20Tokyo,%20Japan&coordinate=35.6586,139.7454"))
        #expect(pack.registry.recognize(input.url)?.sourceId == source.id)
        let context = ELVExtractionContext(url: input.url)
        let result = try await ELVExtractor.extractAsync(fields: source.fields, context: context)
        let record = ELVAssembler.assemble(source: source, context: context, preExtracted: result)
        #expect(record.fields["label"] == .text("Tokyo Tower"))
        #expect(record.fields["originalPlaceName"] == .text("東京タワー"))
        #expect(record.fields["address"] == .text("4 Chome, Tokyo, Japan"))
        #expect(record.fields["locality"] == .text("Minato"))
        #expect(record.fields["placeCountryCode"] == .text("JP"))
    }

    private let benu = ELVGeocodedPlace(
        name: "Benu",
        latitude: 37.7855, longitude: -122.3994,
        address: "22 Hawthorne St, San Francisco",
        locality: "San Francisco",
        phone: "+1 415-685-4860",
        category: "MKPOICategoryRestaurant"
    )

    private func starterSource(_ id: String) throws -> (source: ELVSource, pack: ELVLoadedPack) {
        let pack = try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "json", "archive", "feed", "dom"], binaryVersion: "0.1"))
        let source = try #require(pack.source(withId: id))
        return (source, pack)
    }

    @Test
    func `The mapkit place source wins recognition when the ops are registered and serves address, phone, and refined geo`() async throws {
        ELVPlacesOps.register(searcher: StubSearch(results: [benu]))
        let (source, pack) = try starterSource("gmaps.place.mapkit")
        // Priority 110 shadows plain gmaps.place only in a Places binary.
        let url = try #require(URL(string: "https://www.google.com/maps/place/Benu/@37.7854,-122.3993,17z/data=!8m2!3d37.7854!4d-122.3993"))
        let recognition = try #require(pack.registry.recognize(url))
        #expect(recognition.sourceId == "gmaps.place.mapkit")
        // The pack loads diagnostic-free with the async ops live in fields.
        #expect(pack.diagnostics.isEmpty, "\(pack.diagnostics)")

        let result = try await ELVExtractor.extractAsync(fields: source.fields, context: ELVExtractionContext(url: url, params: recognition.params))
        #expect(result.values["title"] == .text("Benu"))
        // The URL's own pin stands (the place IS where the link points); the
        // match fills what the URL lacked.
        #expect(result.values["geo"] == .geo(latitude: 37.7854, longitude: -122.3993))
        #expect(result.values["mapKitName"] == .text("Benu"))
        #expect(result.values["address"] == .text("22 Hawthorne St, San Francisco"))
        // A place-path URL with no comma segments has no URL-derived
        // locality; the lookup's placemark fills it (the COIN DE RUE case).
        #expect(result.values["locality"] == .text("San Francisco"))
        #expect(result.values["phone"] == .text("+1 415-685-4860"))
        #expect(result.values["poiCategory"] == .text("MKPOICategoryRestaurant"))
    }

    @Test
    func `A failed MapKit backend degrades to the anchor ladder's raw URL pin, metadata absent`() async throws {
        ELVPlacesOps.register(searcher: ThrowingStubSearch())
        let (source, _) = try starterSource("gmaps.place.mapkit")
        let url = try #require(URL(string: "https://www.google.com/maps/place/Benu/@37.7854,-122.3993,17z/data=!8m2!3d37.7854!4d-122.3993"))
        let result = try await ELVExtractor.extractAsync(fields: source.fields, context: ELVExtractionContext(url: url))
        // The throw invalidated the mapKit candidates; geo.anchorLadder's
        // URL-pin tier still lands the coordinate (skip beats wrong never
        // means losing the pin the URL itself carries).
        #expect(result.values["geo"] == .geo(latitude: 37.7854, longitude: -122.3993))
        #expect(result.values["title"] == .text("Benu"))
        #expect(result.values["address"] == nil)
        #expect(result.values["phone"] == nil)
    }

    @Test
    func `A viewport-only Maps URL fills metadata but never a coordinate`() async throws {
        ELVPlacesOps.register(searcher: StubSearch(results: [benu]))
        let (source, _) = try starterSource("gmaps.place.mapkit")
        // No !3d!4d pair: the /@ segment is only the viewport.
        let url = try #require(URL(string: "https://www.google.com/maps/place/Benu/@37.7854,-122.3993,15z"))
        let result = try await ELVExtractor.extractAsync(fields: source.fields, context: ELVExtractionContext(url: url))
        #expect(result.values["title"] == .text("Benu"))
        // The viewport-biased lookup serves metadata only.
        #expect(result.values["mapKitName"] == nil)
        #expect(result.values["address"] == .text("22 Hawthorne St, San Francisco"))
        #expect(result.values["phone"] == .text("+1 415-685-4860"))
        // Viewport biases, never pins (geo.anchorLadder).
        #expect(result.values["geo"] == nil)
        #expect(result.values["viewport"] == .geo(latitude: 37.7854, longitude: -122.3993))
    }
}

extension ELVPlacesOpsTests {
    @Test
    func `a place ID requires one named POI close to the shared pin`() async throws {
        var tower = ELVGeocodedPlace(name: "Tokyo Tower", latitude: 35.6586, longitude: 139.7454, category: "MKPOICategoryLandmark")
        tower.placeID = "I1234567890ABCDEF"
        let input = ["name": "Tokyo Tower", "urlLat": "35.6586", "urlLng": "139.7454"]
        func placeID(_ results: [ELVGeocodedPlace], for input: [String: String]) async throws -> ELVValue? {
            ELVPlacesOps.register(searcher: StubSearch(results: results))
            let op = try #require(ELVNativeOps.lookupAsync("place.mapKitLookup@2"))
            return try await op(input, ELVExtractionContext())?["placeID"]
        }

        let exact = try await placeID([tower], for: input)
        #expect(exact == .text("I1234567890ABCDEF"))
        let translated = try await placeID([tower], for: ["name": "東京タワー", "urlLat": "35.6586", "urlLng": "139.7454"])
        #expect(translated == exact)
        let viewport = try await placeID([tower], for: ["name": "Tokyo Tower", "viewportLat": "35.6586", "viewportLng": "139.7454"])
        #expect(viewport == nil)
        let unanchored = try await placeID([tower], for: ["name": "Tokyo Tower"])
        #expect(unanchored == nil)
        let distant = try await placeID([tower], for: ["name": "Tokyo Tower", "urlLat": "35.66", "urlLng": "139.7454"])
        #expect(distant == nil)
        var other = tower
        other.placeID = "I1234567890ABCDE0"
        let ambiguous = try await placeID([other, tower], for: input)
        #expect(ambiguous == nil)
        tower.category = nil
        let address = try await placeID([tower], for: input)
        #expect(address == nil)
    }

    @Test
    func `the v2 op emits a geo only off a trusted anchor`() async throws {
        let lake = ELVGeocodedPlace(name: "Jenny Lake", latitude: 43.7520, longitude: -110.7270, phone: "+1 307", category: "MKPOICategoryNationalPark", region: "WY")
        ELVPlacesOps.register(searcher: StubSearch(results: [lake]), geocoder: NoGeocoder())
        let op = try #require(ELVNativeOps.lookupAsync("place.mapKitLookup@2"))
        let anchored = try #require(try await op(["name": "Jenny Lake", "urlLat": "43.765", "urlLng": "-110.729"], ELVExtractionContext()))
        #expect(anchored["geo"] == .geo(latitude: 43.7520, longitude: -110.7270))
        #expect(anchored["origin"] == .text("urlPin"))
        #expect(anchored["category"] == .text("MKPOICategoryNationalPark"))
        let hinted = try #require(try await op(["name": "Jenny Lake", "viewportLat": "43.75", "viewportLng": "-110.72"], ELVExtractionContext()))
        #expect(hinted["geo"] == nil)
        #expect(hinted["phone"] == .text("+1 307"))
    }
}

/// A geocoder with no answers, for op registration in this serialized suite.
private struct NoGeocoder: ELVGeocoding {
    func forwardGeocode(_: String) async throws -> ELVGeocodedAddress? {
        nil
    }

    func reverseGeocode(latitude _: Double, longitude _: Double) async throws -> ELVGeocodedAddress? {
        nil
    }
}
