import EluviumCatalog
import Foundation
import Testing
@testable import EluviumCore

@Suite("Google Maps place pages")
struct ELVGoogleMapsPageTests {
    private let photo = "https://lh3.googleusercontent.com/p/tower=w900"

    private func declared(_ id: String) throws -> ELVSource {
        let capabilities = ELVCapabilities(fetchModes: ["http", "dom", "json", "archive", "feed"], binaryVersion: "0.1")
        let pack = try ELVStarterPack.load(capabilities: capabilities)
        return try #require(pack.pack.sources.first { $0.id == id })
    }

    private func extract(_ document: ELVDocument) throws -> [String: ELVValue] {
        let source = try declared("gmaps.place")
        let fields = try #require(source.fetch?.resolvedSteps[1].fields)
        return ELVExtractor.extract(fields: fields, context: ELVExtractionContext(document: document)).values
    }

    @Test(arguments: ["gmaps.place", "gmaps.place.mapkit"])
    func `a generic Maps page cannot pass the Tokyo Tower corpus check`(id: String) throws {
        let source = try declared(id)
        let example = try #require(source.examples.first { $0.input.contains("Tokyo+Tower") })
        let url = try #require(URL(string: example.input))
        let document = ELVDocument(html: """
        <title>Google Maps</title><meta property="og:title" content="Google Maps">
        <meta name="description" content="Find local businesses, view maps and get driving directions in Google Maps.">
        <meta itemprop="image" content="https://lh3.googleusercontent.com/a-/avatar">
        """)
        #expect(try extract(document).isEmpty)
        let record = ELVAssembler.assemble(source: source, context: ELVExtractionContext(url: url, document: document))
        #expect(record.fields["title"] == .text("Tokyo Tower"))
        #expect(record.fields["geo"] != nil)
        #expect(example.unmetExpectations(for: record) == ["non-empty address (missing)", "non-empty image (missing)"])
    }

    @Test(arguments: ["gmaps.place.mapkit", "gmaps.share"])
    func `the DOM pass waits for place content and reads only the place panel`(id: String) throws {
        let source = try declared(id)
        let step = try #require(source.fetch?.resolvedSteps.last)
        #expect(step.mode == "dom")
        #expect(step.settle?.signals.contains("og:title") == false)
        #expect(source.cssQueries(for: step).map(\.key) == ["@mapHeading", "@mapAddress", "@mapPhoto"])
        let document = ELVDocument(metas: ["og:title": "Google Maps"], cssResults: [
            "@mapHeading": "Tokyo Tower", "@mapAddress": "\u{e0c8}\n4 Chome, Tokyo, Japan", "@mapPhoto": photo,
        ])
        let values = try extract(document)
        #expect(values["metaName"] == .text("Tokyo Tower"))
        #expect(values["address"] == .text("4 Chome, Tokyo, Japan"))
        let imageURL = try #require(URL(string: photo))
        #expect(values["image"] == .media(ELVMediaRef(url: imageURL, kind: ELVMediaRef.image)))
    }

    @Test(arguments: ["itemprop", "twitter"])
    func `microdata and Twitter metadata fill missing Open Graph fields`(source: String) throws {
        let name = source == "itemprop" ? "itemprop=\"name\"" : "name=\"twitter:title\""
        let image = source == "itemprop" ? "itemprop=\"image\"" : "name=\"twitter:image\""
        let document = ELVDocument(html: """
        <meta property="og:title" content="Google Maps">
        <meta property="og:image" content="https://maps.googleapis.com/maps/api/staticmap">
        <meta \(name) content="Tokyo Tower · 4 Chome, Tokyo, Japan">
        <meta \(image) content="\(photo)">
        """)
        let values = try extract(document)
        #expect(values["metaName"] == .text("Tokyo Tower"))
        #expect(values["address"] == .text("4 Chome, Tokyo, Japan"))
        #expect(values["image"] != nil)
    }

    @Test
    func `structured names address and photo must belong to the same place`() throws {
        let document = ELVDocument(html: """
        <script type="application/ld+json">
          {"@type":"TouristAttraction","name":{"ja":"東京タワー","en":"Tokyo Tower"},
           "address":{"streetAddress":"4 Chome","addressLocality":"Minato","addressCountry":"JP"},
           "image":["https://lh3.googleusercontent.com/a-/avatar",{"contentUrl":"\(photo)"}]}
        </script>
        """)
        let values = try ELVRequestLocalization.$requestedLanguage.withValue("en") { try extract(document) }
        #expect(values["metaName"] == .text("Tokyo Tower"))
        #expect(values["originalPlaceName"] == .text("東京タワー"))
        #expect(values["placeCountryCode"] == .text("JP"))
        #expect(values["address"] == .text("4 Chome, Minato, JP"))
        #expect(values["locality"] == .text("Minato"))
        #expect(values["image"] != nil)

        var unrelated = document
        unrelated.title = "A different place - Google Maps"
        let other = try extract(unrelated)
        #expect(other["metaName"] == .text("A different place"))
        #expect(other["originalPlaceName"] == nil)
        #expect(other["address"] == nil)
        #expect(other["image"] == nil)
    }
}
