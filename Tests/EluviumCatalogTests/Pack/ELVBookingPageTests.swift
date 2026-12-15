import EluviumCatalog
import EluviumCore
import Foundation
import Testing

@Suite("Venue detail pages")
struct ELVBookingPageTests {
    private let hostel = "https://www.hostelworld.com/pwa/hosteldetails.php/Colonnato-di-San-Pietro-B-B/Rome/3552"
    private let resy = "https://resy.com/cities/new-york-ny/venues/4-charles-prime-rib"
    private let agoda = "https://www.agoda.com/hotel-zephyr/hotel/san-francisco-ca-us.html"

    private func resolve(_ input: String, html: String, heading: String? = nil, regions: [String: String] = [:]) throws -> ELVRecord {
        let pack = try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: ELVBinary.version))
        let url = try #require(URL(string: input))
        let match = try #require(pack.registry.recognize(url))
        let source = try #require(pack.source(withId: match.sourceId))
        var document = ELVDocument(html: html)
        document.cssResults = regions
        document.cssResults["@h1"] = heading
        return ELVAssembler.assemble(source: source, context: ELVExtractionContext(url: url, params: match.params, document: document))
    }

    @Test
    func `Hostelworld reads the property details and drops site-wide advertising`() throws {
        let social = """
        <meta property="og:url" content="https://www.hostelworld.com/pwa/hosteldetails.php/3552">
        <meta property="og:title" content="Colonnato di San Pietro B &amp; B, Rome - Online Hostel Bookings, Ratings and Reviews">
        <meta property="og:description" content="Stay in a hostel and meet the real world, not the tourist brochure.">
        <meta property="og:image" content="https://a.hwstatic.com/v1/propertyimages/3/3552/26.jpg">
        """
        let thin = try resolve(hostel, html: social)
        #expect(thin.fields["title"] == .text("Colonnato di San Pietro B & B"))
        #expect(thin.fields["summary"] == nil)
        #expect(thin.fields["image"] != nil)

        let page = try resolve(hostel, html: social + """
        <h1 class="name title-4-bld"> Colonnato di San Pietro B &amp; B </h1>
        <div class="about-description"><p class="text line-clamp">A quiet B &amp; B in Rome.</p></div>
        <div class="location-snippet-address"><span class="location-snippet-link">Viale delle Mura Aurelie,19, Rome, Italy</span></div>
        <div class="location-snippet-city-center"><span class="location-snippet-link">2.2km from city centre</span></div>
        """)
        #expect(page.fields["placeName"] == .text("Colonnato di San Pietro B & B"))
        #expect(page.fields["address"] == .text("Viale delle Mura Aurelie,19, Rome, Italy"))
        #expect(page.fields["summary"] == .text("A quiet B & B in Rome."))
        let other = try resolve("https://www.hostelworld.com/hostels/p/48034/generator-copenhagen/", html: social)
        #expect(other.fields["label"] == .text("Generator Copenhagen"))
        #expect(other.fields["placeName"] == nil)
        #expect(other.fields["image"] == nil)
    }

    @Test
    func `Resy falls back to its venue slug without the default card`() throws {
        let shell = """
        <title>Resy | Right This Way</title>
        <meta property="og:title" content="Resy | Right This Way">
        <meta property="og:image" content="https://s3.amazonaws.com/resy.com/images/social/facebook-preview.png">
        <meta name="twitter:image" content="https://s3.amazonaws.com/resy.com/images/social/twitter-preview.png">
        <meta property="og:description" content="Discover restaurants to love in your city and beyond.">
        """
        let fallback = try resolve(resy, html: shell)
        #expect(fallback.fields["label"] == .text("4 Charles Prime Rib"))
        #expect(fallback.fields["placeName"] == nil)
        let hydrated = try resolve(resy, html: shell, heading: "4 CHARLES Prime Rib")
        #expect(hydrated.fields["label"] == .text("4 CHARLES Prime Rib"))
        #expect(hydrated.fields["placeName"] == .text("4 CHARLES Prime Rib"))
        for record in [fallback, hydrated] {
            #expect(record.fields["image"] == nil)
            #expect(record.fields["summary"] == nil)
        }
        let city = try resolve("https://resy.com/cities/new-york-ny?next=/venues/other", html: shell)
        #expect(city.fields["title"] == nil)
    }

    @Test
    func `Agoda separates a rendered star label and accepts only the requested hotel's image`() throws {
        let url = "https://www.agoda.com/the-okura-tokyo/hotel/tokyo-jp.html"
        let html = #"<script>{"criteria":{"hotelName":"The Okura Tokyo","rooms":1,"hotelId":7009454}}</script>"#
        let first = try resolve(url, html: html)
        #expect(first.fields["placeName"] == .text("The Okura Tokyo"))
        let pack = try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: ELVBinary.version))
        let source = try #require(pack.source(withId: "agoda.lodging"))
        let dom = try #require(source.fetch?.resolvedSteps.last)
        #expect(source.cssQueries(for: dom).map(\.key) == ["@h1", "@hotelAddress", "@hotelPhoto"])
        #expect(dom.when?.fires(status: 200, extractedFields: first.fields) == true)
        let image = "https://pix8.agoda.net/hotelImages/7009454/0/main.jpeg"
        let regions = ["@hotelAddress": "2 Chome, Minato, Tokyo", "@hotelPhoto": image]
        let record = try resolve(url, html: html, heading: "The Okura Tokyo\n酒店等级为5", regions: regions)
        #expect(record.fields["label"] == .text("The Okura Tokyo"))
        #expect(record.fields["hotelStars"] == .number(5))
        #expect(record.fields["address"] == .text("2 Chome, Minato, Tokyo"))
        #expect(record.fields["image"] != nil)
        #expect(dom.when?.fires(status: 200, extractedFields: record.fields) == false)
        for other in [image.replacingOccurrences(of: "7009454", with: "123"), image.replacingOccurrences(of: ".net/", with: ".net.example.org/")] {
            let rejected = try resolve(url, html: html, regions: ["@hotelPhoto": other])
            #expect(rejected.fields["image"] == nil)
        }
    }

    @Test
    func `Agoda distinguishes property bootstrap IDs from search defaults and preserves the URL record key`() throws {
        for body in [
            #"window.agBootstrap = new Promise(resolve => resolve({"application":{"propertyId":862967}}))"#,
            #"searchCriteria:{adults:2,route:{path:"/NewSite/en-us/Hotel/RedirectToSSR"},hotelId:862967,checkIn:"2025-03-10"}"#,
            #"{"criteria":{"checkIn":"2026-12-24","hotelName":" ","hotelId":862967,"cityId":0}}"#,
        ] {
            let record = try resolve(agoda, html: "<script>\(body)</script>")
            #expect(record.fields["title"] == .text("Hotel Zephyr"))
            #expect(record.fields["propertyId"] == .text("862967"))
            #expect(record.fields["locality"] == .text("San Francisco, CA, US"))
            #expect(record.fields["placeCountryCode"] == .text("US"))
            #expect(record.fields["checkIn"] == nil)
            #expect(record.externalId?.hasPrefix("url:") == true)
        }
        let unrelated = try resolve(agoda, html: #"<script>{"otherHotels":[{"propertyId":123},{hotelId:345,checkIn:"2025-03-10"}]}</script>"#)
        #expect(unrelated.fields["propertyId"] == nil)
        let wrongHotel = try resolve("https://www.agoda.com/the-okura-tokyo-h9835566/hotel/tokyo-jp.html", html: """
        <h1>Unrelated listing</h1><script>{"criteria":{"hotelId":123}}</script>
        """)
        #expect(wrongHotel.fields["propertyId"] == nil)
        #expect(wrongHotel.fields["title"] == .text("The Okura Tokyo"))
        let city = try resolve("https://www.agoda.com/en-us/hotel/bangkok-th.html", html: "<h1>Hotels in Bangkok</h1>")
        #expect(city.fields["placeName"] == nil)
        let rendered = try resolve(agoda, html: """
        <meta property="og:image" content="/hotel-photo.jpg">
        <span data-selenium="hotel-address">250 Beach St</span>
        """, heading: "Hotel Zephyr San Francisco")
        #expect(rendered.fields["label"] == .text("Hotel Zephyr San Francisco"))
        #expect(rendered.fields["address"] == .text("250 Beach St"))
        #expect(rendered.fields["image"] != nil)
    }

    @Test
    func `A structured place outranks a heading and a denial page cannot supply metadata`() throws {
        let page = try resolve(resy, html: """
        <script type="application/ld+json">{"@type":"Restaurant","name":"4 Charles Prime Rib","address":"4 Charles St"}</script>
        """, heading: "Make a reservation")
        #expect(page.fields["title"] == .text("4 Charles Prime Rib"))
        #expect(page.fields["address"] == .text("4 Charles St"))
        for url in [
            "https://www.opentable.com/r/benu-san-francisco", "https://www.thefork.com/restaurant/house-r123",
            "https://www.expedia.co.uk/London-Hotels-The-Savoy.h11689.Hotel-Information",
            "https://www.yelp.com/biz/franklin-barbecue-austin", "https://www.klook.com/activity/113-ngong-ping-360-cable-car-hong-kong/",
        ] {
            let denied = try resolve(url, html: #"<title>Access Denied</title><meta property="og:image" content="https://example.org/error.png">"#)
            #expect(denied.fields["placeName"] == nil)
            #expect(denied.fields["image"] == nil)
            let detail = try resolve(url, html: "<h1>Example venue</h1>")
            #expect(detail.fields["placeName"] == .text("Example venue"))
        }
    }
}
