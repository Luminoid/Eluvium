import EluviumCatalog
import EluviumCore
import EluviumNet
import Foundation
import Testing

@Suite("Lodging identity and fallback labels")
struct ELVLodgingTests {
    private struct Page: ELVFetching, ELVDOMRendering {
        let url: URL
        let html: String

        func fetch(_: URL, persona _: ELVUAPersona, referer _: URL?, accept _: String?, budget _: ELVFetchBudget) async throws -> ELVFetchResponse {
            ELVFetchResponse(finalURL: url, status: 200, data: Data(html.utf8), bodyText: html, truncated: false)
        }

        func render(_: ELVDOMRequest) async throws -> ELVDOMResult {
            ELVDOMResult(finalURL: url, html: html, cssResults: [:], settled: true)
        }
    }

    private let hotel = "https://www.hotels.com/ho123456/hotel-zephyr-san-francisco-san-francisco-united-states-of-america/"
    private let agoda = "https://www.agoda.com/hotel-zephyr/hotel/san-francisco-ca-us.html"

    private func pack() throws -> ELVLoadedPack {
        try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: ELVBinary.version))
    }

    private func resolve(_ link: String, landing: String? = nil, html: String) async throws -> ELVRecord {
        let input = try #require(URL(string: link))
        let page = try Page(url: #require(URL(string: landing ?? link)), html: html)
        let pipeline = try ELVPipeline(pack: pack(), fetcher: page, domRenderer: page)
        let run = await pipeline.run(url: input)
        return try #require(run.record)
    }

    @Test(arguments: [
        "https://www.hotels.com/ho123456/hotel-banke-opera-autograph-collection-paris-france/",
        "https://www.hotels.com/ho654321/hotel-zephyr-san-francisco-san-francisco-united-states-of-america/",
        "https://www.hotels.com/Hotel-Search",
        "https://hotels.com.example.org/ho123456/hotel-zephyr-san-francisco-san-francisco-united-states-of-america/",
    ])
    func `Redirects and social URLs for another property cannot supply the hotel details`(target: String) async throws {
        let html = """
        <h1>Another hotel</h1>
        <script type="application/ld+json">
        {"@type":"Hotel","name":"Another hotel","image":"https://example.org/other.jpg","address":"Paris, France"}
        </script>
        """
        for redirected in [true, false] {
            let body = redirected ? html : #"<meta property="og:url" content="\#(target)">"# + html
            let record = try await resolve(hotel, landing: redirected ? target : nil, html: body)
            #expect(record.externalId == "123456")
            #expect(record.fields["label"] == .text("Hotel Zephyr San Francisco"))
            for field in ["placeName", "address", "image"] {
                #expect(record.fields[field] == nil)
            }
        }
    }

    @Test
    func `Hotel examples require a fetched name matching the property`() async throws {
        let pack = try pack()
        let source = try #require(pack.source(withId: "hotels.lodging"))
        for example in source.examples {
            let url = try #require(URL(string: example.input))
            let preview = pack.preview(ELVPastedInput(url: url)).record
            #expect(!example.unmetExpectations(for: preview).isEmpty)
            let name = try #require(example.expectedTextIfPresent["placeName"])
            let detail = try await resolve(example.input, landing: example.input + "?locale=en", html: "<h1>\(name)</h1>")
            #expect(example.unmetExpectations(for: detail).isEmpty)
            let wrong = try await resolve(example.input, html: "<h1>Another hotel</h1>")
            #expect(!example.unmetExpectations(for: wrong).isEmpty)
        }
        let card = try await resolve(hotel, html: "<title>Hotel Zephyr San Francisco in San Francisco - Book on Hotels.com</title>")
        #expect(card.fields["placeName"] == .text("Hotel Zephyr San Francisco"))
    }

    @Test
    func `Agoda uses only the selected property's own photo for a missing bootstrap ID`() async throws {
        let photo = "https://pix8.agoda.net/hotelImages/123456/0/abcd.jpeg?ce=2&s=1024x768"
        let body = """
        <script type="application/ld+json">
        {"@type":"Hotel","name":"Hotel Zephyr San Francisco","image":{"@type":"ImageObject","url":"\(photo)"}}
        </script>
        """
        let detail = try await resolve(agoda, landing: "https://www.agoda.com/en-us/hotel-zephyr-h123456/hotel/san-francisco-ca-us.html", html: body)
        #expect(detail.fields["propertyId"] == .text("123456"))
        #expect(detail.externalId?.hasPrefix("url:") == true)
        let link = try #require(ELVPastedInput.parse("https://www.agoda.com/hotel-zephyr-h123456/hotel/san-francisco-ca-us.html"))
        let preview = try pack().preview(link).record
        #expect(preview.fields["propertyId"] == .text("123456"))
        let social = try await resolve(agoda, html: #"<h1>Hotel Zephyr</h1><meta property="og:image" content="\#(photo)">"#)
        #expect(social.fields["propertyId"] == .text("123456"))
        let wrong = try await resolve(agoda, landing: "https://www.agoda.com/unrelated-hotel/hotel/san-francisco-ca-us.html", html: body)
        #expect(wrong.fields["propertyId"] == nil)
        #expect(wrong.fields["placeName"] == nil)
        for html in [
            body.replacingOccurrences(of: "pix8.agoda.net", with: "pix8.agoda.net.example.org"),
            body.replacingOccurrences(of: "/hotelImages/", with: "/unrelated/hotelImages/"),
            body + #"<h1>Hotel Zephyr</h1><meta property="og:image" content="https://pix2.agoda.net/hotelImages/789123/0/b.jpeg">"#,
            #"<img src="\#(photo)">"#,
        ] {
            let ignored = try await resolve(agoda, html: html)
            #expect(ignored.fields["propertyId"] == nil)
        }
    }

    @Test
    func `Vrbo references come only from detail paths and yield to a shared name`() throws {
        let pack = try pack()
        let url = "https://www.vrbo.com/en-ca/p1234567vb"
        let listing = try pack.preview(#require(ELVPastedInput.parse(url))).record
        #expect(listing.externalId == "1234567")
        #expect(listing.fields["label"] == .text("Vrbo #1234567"))
        #expect(listing.fields["placeName"] == nil)
        #expect(listing.fields["title"] == nil)
        let shared = try pack.preview(#require(ELVPastedInput.parse("Check out Lake View Cabin on Vrbo! \(url)"))).record
        #expect(shared.fields["label"] == .text("Lake View Cabin"))
        for path in ["search/1234567", "1234567unrelated", "search?next=/1234567"] {
            let invalid = try pack.preview(#require(ELVPastedInput.parse("https://www.vrbo.com/\(path)"))).record
            #expect(invalid.fields["listingReference"] == nil)
            #expect(invalid.identities.isEmpty)
        }
    }
}
