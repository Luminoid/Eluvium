import Foundation
import Testing
@testable import EluviumCore

@Suite("JSON-LD best place node")
struct ELVJSONLDPlaceNodeTests {
    private func nodes(_ json: String) throws -> [ELVRawJSON] {
        let parsed = try #require(ELVRawJSON.parse(Data(json.utf8)))
        return parsed.arrayValue ?? [parsed]
    }

    @Test
    func `A physical place beats an event; geo-bearing unmapped nodes qualify last`() throws {
        let ranked = try nodes("""
        [
          {"@type": "Event", "name": "Dinner Show"},
          {"@type": "Restaurant", "name": "Benu"},
          {"@type": "LocalBusiness", "name": "Trailhead", "geo": {"latitude": 43.7, "longitude": -110.7}}
        ]
        """)
        let best = try #require(ELVJSONLDPlaceNode.best(in: ranked))
        #expect(ELVJSONLDPlaceNode.asString(best.raw["name"]) == "Benu")
        #expect(best.category == "food")

        // Alone, the unmapped-but-located node still qualifies (the
        // AllTrails LocalBusiness case) with no category.
        let trailOnly = try nodes("""
        [{"@type": "LocalBusiness", "name": "Trailhead", "geo": {"latitude": 43.7, "longitude": -110.7}}]
        """)
        let trail = try #require(ELVJSONLDPlaceNode.best(in: trailOnly))
        #expect(trail.category == nil)
        #expect(ELVJSONLDPlaceNode.geo(from: trail.raw)?.latitude == 43.7)
    }

    @Test
    func `Names favor the app and destination languages across name and alternateName`() throws {
        let node = try #require(nodes("""
        {"@type":"Store", "name":[{"@value":"Boutique","@language":"fr"}, {"@value":"本店","@language":"ja-JP"}],
         "alternateName":[{"@value":"Main Store","@language":"en-GB"}, {"@value":"总店","@language":"zh-CN"}],
         "address":{"addressCountry":{"@type":"Country","name":"Japan"}}}
        """).first)
        let country = ELVJSONLDPlaceNode.countryCode(from: node)
        #expect(country == "JP")
        let english = ELVJSONLDPlaceNode.names(from: node, countryCode: country, language: "en")
        #expect(english.name == "Main Store")
        #expect(english.original == "本店")
        let chinese = ELVJSONLDPlaceNode.names(from: node, countryCode: country, language: "zh-Hans")
        #expect(chinese.name == "总店")
        #expect(chinese.original == "本店")
        let japanese = ELVJSONLDPlaceNode.names(from: node, countryCode: country, language: "ja")
        #expect(japanese.name == "本店")
        #expect(japanese.original == nil)
    }

    @Test
    func `Language maps and untagged names never duplicate the primary spelling`() throws {
        let names = try nodes("""
        [
          {"name":{"en":"City Museum","ja":"市立博物館"}},
          {"name":"City Museum", "alternateName":["city   museum", "市立博物館"]},
          {"name":"City Museum", "alternateName":"ＣＩＴＹ Museum"}
        ]
        """)
        for node in names.prefix(2) {
            let pair = ELVJSONLDPlaceNode.names(from: node, countryCode: "JP", language: "en")
            #expect(pair.name == "City Museum")
            #expect(pair.original == "市立博物館")
        }
        let same = try #require(names.last)
        #expect(ELVJSONLDPlaceNode.names(from: same, countryCode: "JP", language: "en").original == nil)
    }

    @Test
    func `Shopping photos use safe URLs from the selected node and never a product variant`() throws {
        ELVNativeOps.registerBuiltins()
        let op = try #require(ELVNativeOps.lookup("jsonld.bestPlaceNode"))
        let document = try ELVDocument(jsonLDNodes: nodes("""
        [
          {"@type":"ProductGroup","name":"Shirt","alternateName":"Blue","image":"https://example.org/logo.png"},
          {"@type":"ShoppingCenter","name":"Main Street","address":{"addressCountry":"US"},
           "image":["data:text/plain,ignored",{"@type":"ImageObject","url":"http://example.org/store.jpg"}]}
        ]
        """))
        let outputs = try #require(op([:], ELVExtractionContext(document: document)))
        #expect(outputs["category"] == .text("shopping"))
        #expect(outputs["name"] == .text("Main Street"))
        #expect(outputs["placeCountryCode"] == .text("US"))
        let photo = try #require(URL(string: "https://example.org/store.jpg"))
        #expect(outputs["image"] == .media(ELVMediaRef(url: photo, kind: ELVMediaRef.image)))
        let product = try #require(document.jsonLDNodes.first)
        let commerce = try #require(op([:], ELVExtractionContext(document: ELVDocument(jsonLDNodes: [product]))))
        #expect(commerce["name"] == .text("Shirt"))
        #expect(commerce["image"] == nil)
        #expect(commerce["originalPlaceName"] == nil)
    }

    @Test
    func `The op normalizes address, price, rating, stars, and duration defensively`() throws {
        ELVNativeOps.registerBuiltins()
        let json = """
        {"@type": ["Thing", "Hotel"], "name": "The Ritz",
         "address": {"@type": "PostalAddress", "streetAddress": "150 Piccadilly", "addressLocality": "London", "addressCountry": "GB"},
         "telephone": "+44 20 7300 2345",
         "geo": {"latitude": "51.5074", "longitude": "-0.1418"},
         "aggregateRating": {"ratingValue": 4.7, "reviewCount": 2000},
         "starRating": {"ratingValue": 1e300},
         "offers": [{"price": "1299.50", "priceCurrency": "gbp"}],
         "timeRequired": "PT2H30M"}
        """
        let document = try ELVDocument(jsonLDNodes: nodes(json))
        let op = try #require(ELVNativeOps.lookup("jsonld.bestPlaceNode"))
        let outputs = try #require(op([:], ELVExtractionContext(document: document)))
        #expect(outputs["category"] == .text("lodging"))
        #expect(outputs["name"] == .text("The Ritz"))
        #expect(outputs["address"] == .text("150 Piccadilly, London, GB"))
        #expect(outputs["geo"] == .geo(latitude: 51.5074, longitude: -0.1418))
        #expect(outputs["rating"] == .rating(value: 4.7, scale: 0 ... 5))
        #expect(outputs["onlineRating"] == nil)
        #expect(outputs["hotelStars"] == .number(5)) // clamped in Double space, no trap
        #expect(outputs["price"] == .money(minorUnits: 129_950, currencyCode: "GBP"))
        #expect(outputs["duration"] == .duration(9000))
    }

    @Test
    func `An address whose street line already holds the rest is not repeated`() throws {
        let repeated = try #require(ELVRawJSON.parse(Data("""
        {"@type": "PostalAddress", "streetAddress": "10 Bayfront Avenue, Marina Bay, 018956 Singapore, Singapore",
         "addressRegion": "10 Bayfront Avenue", "postalCode": "018956", "addressCountry": "Singapore"}
        """.utf8)))
        #expect(ELVJSONLDPlaceNode.addressString(from: repeated) == "10 Bayfront Avenue, Marina Bay, 018956 Singapore, Singapore")
        // A city inside a street name is a different piece, and a postal
        // code only inside a longer number is not repeated: both stay.
        let distinct = try #require(ELVRawJSON.parse(Data("""
        {"@type": "PostalAddress", "streetAddress": "5 Paris Street, Unit 175001", "addressLocality": "Paris",
         "postalCode": "75001", "addressCountry": "FR"}
        """.utf8)))
        #expect(ELVJSONLDPlaceNode.addressString(from: distinct) == "5 Paris Street, Unit 175001, Paris, 75001, FR")
    }

    @Test
    func `Non-finite and out-of-range coordinates are absent, and a record built from a valid node encodes`() throws {
        for latitude in ["\"NaN\"", "\"inf\"", "\"-Infinity\"", "200", "-91"] {
            let node = try #require(ELVRawJSON.parse(Data("{\"@type\": \"Restaurant\", \"geo\": {\"latitude\": \(latitude), \"longitude\": 10}}".utf8)))
            #expect(ELVJSONLDPlaceNode.geo(from: node) == nil, "latitude \(latitude)")
        }
        let longitude = try #require(ELVRawJSON.parse(Data(#"{"@type": "Restaurant", "geo": {"latitude": 10, "longitude": "181"}}"#.utf8)))
        #expect(ELVJSONLDPlaceNode.geo(from: longitude) == nil)
        #expect(ELVJSONLDPlaceNode.asDouble(.string("nan")) == nil)
        #expect(ELVJSONLDPlaceNode.asDouble(.number(.infinity)) == nil)
        #expect(ELVJSONLDPlaceNode.asDouble(.string(" 4.5 ")) == 4.5)

        let valid = try #require(ELVRawJSON.parse(Data(#"{"@type": "Restaurant", "name": "Benu", "geo": {"latitude": "37.7854", "longitude": "-122.3993"}}"#.utf8)))
        let geo = try #require(ELVJSONLDPlaceNode.geo(from: valid))
        let record = ELVRecord(sourceId: "s", kind: "food", fields: ["geo": .geo(latitude: geo.latitude, longitude: geo.longitude)])
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(ELVRecord.self, from: data) == record)
    }

    @Test
    func `A zero-zero geo and a rating of zero are treated as absent`() throws {
        let node = try #require(ELVRawJSON.parse(Data("""
        {"@type": "Restaurant", "geo": {"latitude": 0, "longitude": 0}, "aggregateRating": {"ratingValue": 0}}
        """.utf8)))
        #expect(ELVJSONLDPlaceNode.geo(from: node) == nil)
        #expect(ELVJSONLDPlaceNode.rating(from: node) == nil)
    }

    @Test
    func `The aggregate rating keeps a declared bestRating scale and drops off-scale values`() throws {
        let tenScale = try #require(ELVRawJSON.parse(Data(#"{"aggregateRating": {"ratingValue": "8.7", "bestRating": 10}}"#.utf8)))
        #expect(ELVJSONLDPlaceNode.rating(from: tenScale) == .rating(value: 8.7, scale: 0 ... 10))
        // No bestRating: the schema.org default of 5, so 87 is off-scale.
        let offScale = try #require(ELVRawJSON.parse(Data(#"{"aggregateRating": {"ratingValue": 87}}"#.utf8)))
        #expect(ELVJSONLDPlaceNode.rating(from: offScale) == nil)
        let hostile = try #require(ELVRawJSON.parse(Data(#"{"aggregateRating": {"ratingValue": 4, "bestRating": 1e300}}"#.utf8)))
        #expect(ELVJSONLDPlaceNode.rating(from: hostile) == .rating(value: 4, scale: 0 ... 5))
    }
}
