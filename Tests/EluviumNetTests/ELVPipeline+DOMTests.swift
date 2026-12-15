import EluviumCatalog
import EluviumCore
import Foundation
import Synchronization
import Testing
@testable import EluviumNet

/// A stub DOM renderer that records the request it was handed and returns a
/// canned settled result — proving the pipeline compiles the right CSS
/// queries and consumes the result, without a real WebKit render.
private final class StubDOMRenderer: ELVDOMRendering, @unchecked Sendable {
    let result: ELVDOMResult
    private let lastRequestBox = Mutex<ELVDOMRequest?>(nil)

    init(result: ELVDOMResult) {
        self.result = result
    }

    var lastRequest: ELVDOMRequest? { lastRequestBox.withLock { $0 } }

    func render(_ request: ELVDOMRequest) async throws -> ELVDOMResult {
        lastRequestBox.withLock { $0 = request }
        return result
    }
}

private struct FailingHTTPFetcher: ELVFetching {
    var status = 403

    func fetch(_: URL, persona _: ELVUAPersona, referer _: URL?, accept _: String?, budget _: ELVFetchBudget) async throws -> ELVFetchResponse {
        throw ELVFetchFailure.blocked(status: status)
    }
}

@Suite("DOM pipeline")
struct ELVPipelineDOMTests {
    private struct RedirectedPage: ELVFetching {
        let url: URL
        let html: String

        func fetch(_: URL, persona _: ELVUAPersona, referer _: URL?, accept _: String?, budget _: ELVFetchBudget) async throws -> ELVFetchResponse {
            ELVFetchResponse(finalURL: url, status: 200, data: Data(html.utf8), bodyText: html, truncated: false)
        }
    }

    @Test(arguments: ["/new-york-city-l59/museums-exhibitions-tc132/", "/new-york-l59/different-trip-t12345/", "/en/new-york-l59/renamed-trip-t53542/"])
    func `a tour redirect must keep its original identity before the page can enrich the record`(path: String) async throws {
        let pack = try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: "0.1"))
        let source = try #require(pack.source(withId: "gyg.tour"))
        let example = try #require(source.examples.first { $0.input.contains("t53542/") })
        let input = try #require(URL(string: example.input))
        let target = try #require(URL(string: "https://www.getyourguide.com" + path))
        let html = """
        <script type="application/ld+json">
        {"@type":"Product","name":"Museum visit","offers":{"price":"17.00","priceCurrency":"USD"},"aggregateRating":{"ratingValue":4.6}}
        </script>
        """
        let renderer = StubDOMRenderer(result: ELVDOMResult(finalURL: target, html: html, cssResults: [:], settled: true))
        let pipeline = ELVPipeline(pack: pack, fetcher: RedirectedPage(url: target, html: html), domRenderer: renderer)
        let run = await pipeline.run(url: input)
        guard case let .record(record) = run.result else {
            Issue.record("Expected the tour record")
            return
        }
        #expect(record.externalId == "53542")
        #expect(record.identities == [ELVIdentity(namespace: "gyg.tour", value: "53542", origin: .declared)])
        if path.hasSuffix("-t53542/") {
            #expect(record.fields["placeName"] == .text("Museum visit"))
            #expect(example.unmetExpectations(for: record).isEmpty)
        } else {
            #expect(record.sourceURL == input)
            #expect(record.fields["label"] == pipeline.preview(input: ELVPastedInput(url: input)).record.fields["label"])
            #expect(record.fields["price"] == nil)
            #expect(record.fields["rating"] == nil)
            #expect(record.fields["placeName"] == nil)
            #expect(!example.unmetExpectations(for: record).isEmpty)
            #expect(run.trace.steps.count == 3)
            for step in run.trace.steps.dropFirst() {
                #expect(step.outcome == .failed(.formatDrift("detail identity changed on redirect")))
            }
        }
    }

    @Test(arguments: ["", "?from=2027-01-08", "?from=2027-01-08&to=2027-01-13"])
    func `hotel redirects cannot insert or change stay dates in either page pass`(query: String) async throws {
        let pack = try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: "0.1"))
        let path = "https://www.hostelworld.com/pwa/hosteldetails.php/Hotel-Verde/Rome/12345"
        let input = try #require(URL(string: path + query))
        let landing = try #require(URL(string: path + "?from=2026-12-16&to=2026-12-17&guests=2"))
        let renderer = StubDOMRenderer(result: ELVDOMResult(finalURL: landing, html: "<h1>Hotel Verde</h1>", cssResults: ["@h1": "Hotel Verde"], settled: true))
        let pipeline = ELVPipeline(pack: pack, fetcher: RedirectedPage(url: landing, html: "<html></html>"), domRenderer: renderer)
        let shared = pipeline.preview(input: ELVPastedInput(url: input)).record
        let run = await pipeline.run(url: input)
        let record = try #require(run.record)
        #expect(run.trace.steps.map(\.outcome) == [.produced, .produced, .produced])
        #expect(run.trace.steps.last?.finalURL == landing)
        #expect(record.sourceURL == input)
        #expect(record.fields["checkIn"] == shared.fields["checkIn"])
        #expect(record.fields["checkOut"] == shared.fields["checkOut"])
        #expect((record.fields["checkIn"] != nil) == query.contains("from="))
        #expect((record.fields["checkOut"] != nil) == query.contains("to="))
        #expect(record.fields["title"] == .text("Hotel Verde"))
    }

    @Test(arguments: ["expedia.lodging", "yelp.review", "klook.tour"])
    func `blocked travel pages keep the URL record without retrying or passing a detail check`(id: String) async throws {
        let pack = try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: "0.1"))
        let source = try #require(pack.source(withId: id))
        let example = try #require(source.examples.first)
        let url = try #require(URL(string: example.input))
        let renderer = StubDOMRenderer(result: ELVDOMResult(finalURL: url, html: "<h1>Forbidden</h1>", cssResults: [:], settled: true))
        for status in [403, 429] {
            let pipeline = ELVPipeline(pack: pack, fetcher: FailingHTTPFetcher(status: status), domRenderer: renderer)
            let run = await pipeline.run(url: url)
            let record = try #require(run.record)
            #expect(run.trace.steps.map(\.outcome) == [.produced, .failed(.blocked(status: status)), .declined])
            #expect(renderer.lastRequest == nil)
            #expect(record.fields["title"] != nil)
            #expect(record.fields["placeName"] == nil)
            #expect(example.unmetExpectations(for: record) == ["non-empty placeName (missing)"])
        }
    }

    @Test
    func `named shares survive blocked pages without claiming a verified name`() async throws {
        let pack = try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: "0.1"))
        for (id, marker, name) in [
            ("expedia.lodging", "The-Savoy.h27158", "The Savoy"),
            ("klook.tour", "695-tokyo-disney-resort", "Tokyo Disney Resort"),
            ("yelp.review", "tartine-bakery", "Tartine Bakery"),
        ] {
            let source = try #require(pack.source(withId: id))
            let example = try #require(source.examples.first { $0.input.contains(marker) })
            let brand = try #require(source.title)
            let input = try #require(ELVPastedInput.parse("Check out \(name) on \(brand)!\n\(example.input)"))
            let pipeline = ELVPipeline(pack: pack, fetcher: FailingHTTPFetcher())
            let blocked = await pipeline.run(input: input)
            let record = try #require(blocked.record)
            #expect(record.fields["title"] == .text(name))
            #expect(record.fields["placeName"] == nil)
            #expect(example.unmetExpectations(for: record) == ["non-empty placeName (missing)"])

            let page = RedirectedPage(url: input.url, html: "<h1>Verified venue</h1>")
            let success = await ELVPipeline(pack: pack, fetcher: page).run(input: input)
            #expect(success.record?.fields["title"] == .text("Verified venue"))
            #expect(success.record?.fields["placeName"] == .text("Verified venue"))
        }
    }

    @Test
    func `a Klook activity ID remains an identity even when the title is unavailable`() async throws {
        let pack = try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: "0.1"))
        let url = try #require(URL(string: "https://www.klook.com/en-US/activity/12345/?ref=travel"))
        let html = #"<h1>Forbidden</h1><meta property="og:image" content="https://example.org/error.png">"#
        let pipeline = ELVPipeline(pack: pack, fetcher: RedirectedPage(url: url, html: html))
        let run = await pipeline.run(url: url)
        let record = try #require(run.record)
        #expect(record.externalId == "12345")
        #expect(record.identities == [ELVIdentity(namespace: "klook.activity", value: "12345", origin: .declared)])
        #expect(record.fields["title"] == nil)
        #expect(record.fields["label"] == .text("Klook"))
        #expect(record.fields["placeName"] == nil)
        #expect(record.fields["image"] == nil)
    }

    @Test
    func `a trail retains its region when blocked and still needs statistics to pass`() async throws {
        let pack = try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: "0.1"))
        let source = try #require(pack.source(withId: "alltrails.trail"))
        let example = try #require(source.examples.first { $0.input.contains("lisboa--6") })
        let url = try #require(URL(string: example.input))
        let renderer = StubDOMRenderer(result: ELVDOMResult(finalURL: url, html: "<html></html>", cssResults: [:], settled: false))
        for status in [429, 403] {
            let pipeline = ELVPipeline(pack: pack, fetcher: FailingHTTPFetcher(status: status), domRenderer: renderer)
            let run = await pipeline.run(url: url)
            let record = try #require(run.record)
            #expect(record.fields["title"] == .text("Praia Da Ursa Cabo Da Roca"))
            #expect(record.fields["locality"] == .text("Lisboa, PT"))
            #expect(example.unmetExpectations(for: record).count == 4)
            #expect(run.trace.steps.map(\.outcome) == [.produced, .failed(.blocked(status: status)), .declined])
            #expect(renderer.lastRequest == nil)
        }
    }

    @Test
    func `a blocked trail retains the shared name and explicitly supplied stats`() async throws {
        let pack = try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: "0.1"))
        let url = try #require(URL(string: "https://www.alltrails.com/trail/portugal/lisboa--6/coastal-loop"))
        let input = try #require(ELVPastedInput.parse("""
        Coastal Loop on AllTrails
        Moderate · 5,3 km · 1 hr 45 min · 4,7 ★
        \(url.absoluteString)
        """))
        let renderer = StubDOMRenderer(result: ELVDOMResult(finalURL: url, html: "<h1>Forbidden</h1>", cssResults: [:], settled: true))
        let pipeline = ELVPipeline(pack: pack, fetcher: FailingHTTPFetcher(), domRenderer: renderer)
        let run = await pipeline.run(input: input)
        let record = try #require(run.record)
        #expect(run.trace.steps.map(\.outcome) == [.produced, .failed(.blocked(status: 403)), .declined])
        #expect(renderer.lastRequest == nil)
        #expect(record.fields["title"] == .text("Coastal Loop"))
        #expect(record.fields["locality"] == .text("Lisboa, PT"))
        #expect(record.fields["distance"] == .text("5,3 km"))
        #expect(record.fields["duration"] == .text("1 hr 45 min"))
        #expect(record.fields["difficulty"] == .text("Moderate"))
        #expect(record.fields["rating"] == .rating(value: 4.7, scale: 0 ... 5))
        #expect(record.fields["trailStatSources"] == .text("share"))
        #expect(record.fields["placeName"] == nil)
    }

    @Test
    func `a thin successful trail page can still render stats and outvote the rounded shared score`() async throws {
        let pack = try ELVStarterPack.load(capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: "0.1"))
        let url = try #require(URL(string: "https://www.alltrails.com/trail/us/california/beach-trail"))
        let input = try #require(ELVPastedInput.parse("Beach Trail on AllTrails · 2.3 mi · 4.5 ★ \(url.absoluteString)"))
        let renderer = StubDOMRenderer(result: ELVDOMResult(
            finalURL: url, html: "<h1>Beach Trail</h1>",
            cssResults: ["@h1": "Beach Trail", "@body": "Beach Trail\n4.6 (273 reviews)\nEasy · 2.3 mi · Est. 50 min"], settled: true
        ))
        let pipeline = ELVPipeline(pack: pack, fetcher: RedirectedPage(url: url, html: "<html></html>"), domRenderer: renderer)
        let run = await pipeline.run(input: input)
        let record = try #require(run.record)
        #expect(renderer.lastRequest != nil)
        #expect(record.fields["difficulty"] == .text("Easy"))
        #expect(record.fields["duration"] == .text("50 min"))
        #expect(record.fields["rating"] == .rating(value: 4.6, scale: 0 ... 5))
    }

    private func mapRetryPack() throws -> ELVLoadedPack {
        // Exercise the MapKit source's transport rule without registering a
        // platform searcher in the process-wide native op registry.
        let data = Data(#"""
        {"schemaVersion":1,"packVersion":"test","sources":[{
          "id":"gmaps.place.mapkit","kind":"place","match":{"host":"www.google.com","path":"/maps/**"},
          "fetch":{"mode":"composite","steps":[
            {"mode":"none"},
            {"mode":"http","url":"{origin}","fields":[
              {"name":"metaName","candidates":[{"from":{"meta":"og:title"}}]},
              {"name":"image","candidates":[{"from":{"meta":"og:image"},"as":"image"}]},
              {"name":"address","candidates":[{"from":{"meta":"address"}}]}
            ]},
            {"mode":"dom","url":"{origin}","when":{"missingAny":["metaName"]},"fields":[
              {"name":"metaName","candidates":[{"from":{"meta":"og:title"}}]},
              {"name":"image","candidates":[{"from":{"meta":"og:image"},"as":"image"}]},
              {"name":"address","candidates":[{"from":{"meta":"address"}}]}
            ]}
          ]},
          "fields":[{"name":"geo","candidates":[{"from":{"native":"maps.pinCoordinate@1"},"select":"geo"}]}]
        }]}
        """#.utf8)
        return try ELVPackLoader.load(embedded: data, capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: "0.1"))
    }

    private actor FeatureFetcher: ELVFetching {
        private(set) var requested: [URL] = []
        let page: String

        init(page: String) {
            self.page = page
        }

        func fetch(_ url: URL, persona _: ELVUAPersona, referer _: URL?, accept _: String?, budget _: ELVFetchBudget) async throws -> ELVFetchResponse {
            requested.append(url)
            let html = requested.count == 1 ? "<html></html>" : page
            return ELVFetchResponse(finalURL: url, status: 200, data: Data(html.utf8), bodyText: html, truncated: false)
        }
    }

    @Test(arguments: ["thin", "complete", "other", "distant"])
    func `a pinned share fetches only missing details from a new matching feature and keeps its original pin`(variant: String) async throws {
        let base = "https://www.google.com/maps/place/"
        let input = try #require(URL(string: base + "Tokyo+Tower/data=!8m2!3d35.6585805!4d139.7454329"))
        let slug = variant == "other" ? "Other+Tower" : "Tokyo+Tower"
        let point = variant == "distant" ? "36.6" : "35.65861"
        let target = try #require(URL(string: base + slug + "/data=!1s0x12:0x34!8m2!3d" + point + "!4d139.7454"))
        let heading = #"<meta property="og:title" content="Tokyo Tower">"#
        let page = heading + #"<meta name="address" content="4 Chome"><meta property="og:image" content="https://lh3.googleusercontent.com/p/test">"#
        let fetcher = FeatureFetcher(page: page)
        let renderer = StubDOMRenderer(result: ELVDOMResult(finalURL: target, html: variant == "complete" ? page : heading, cssResults: [:], settled: true, canonicalURL: target))
        let pipeline = try ELVPipeline(pack: mapRetryPack(), fetcher: fetcher, domRenderer: renderer)
        let run = await pipeline.run(url: input)
        let record = try #require(run.record)
        #expect(record.sourceURL == input)
        #expect(record.fields["geo"] == .geo(latitude: 35.6585805, longitude: 139.7454329))
        let expected = variant == "thin" ? [input, target] : [input]
        #expect(await fetcher.requested == expected)
        if variant == "thin" || variant == "complete" {
            #expect(record.fields["address"] == .text("4 Chome"))
            #expect(record.fields["image"] != nil)
        } else {
            #expect(record.fields["metaName"] == nil)
            #expect(record.fields["image"] == nil)
        }
    }

    @Test(arguments: ["Golden+Gate+Bridge", "", "Other+Venue"])
    func `a map retry keeps the shared pin and only accepts metadata for the requested place`(slug: String) async throws {
        let pack = try mapRetryPack()
        let base = "https://www.google.com/maps/place/"
        let path = "/@37.8199286,-122.4782551,17z"
        let retry = base + "Golden+Gate+Bridge" + path
        let input = try #require(URL(string: retry + "/data=!8m2!3d37.8199286!4d-122.4782551"))
        let landing = try #require(URL(string: base + slug + path + "?hl=en"))
        let page = #"<meta property="og:title" content="Golden Gate Bridge"><meta property="og:image" content="https://lh3.googleusercontent.com/p/test">"#
        let renderer = StubDOMRenderer(result: ELVDOMResult(finalURL: landing, html: page, cssResults: [:], settled: true))
        let pipeline = ELVPipeline(pack: pack, fetcher: RedirectedPage(url: input, html: "<html></html>"), domRenderer: renderer)
        let run = await pipeline.run(url: input)
        let record = try #require(run.record)
        #expect(renderer.lastRequest?.url.absoluteString == "https://maps.google.com/maps?q=Golden+Gate+Bridge")
        #expect(record.sourceURL == input)
        #expect(record.fields["geo"] == .geo(latitude: 37.8199286, longitude: -122.4782551))
        if slug == "Golden+Gate+Bridge" {
            #expect(record.fields["metaName"] == .text("Golden Gate Bridge"))
            #expect(record.fields["image"] != nil)
        } else {
            #expect(record.fields["metaName"] == nil)
            #expect(record.fields["image"] == nil)
            #expect(run.trace.steps.last?.outcome == .failed(.formatDrift("map place identity changed on redirect")))
        }
    }

    private let domPackJSON = """
    {
      "schemaVersion": 1, "packVersion": "test",
      "sources": [{
        "id": "alltrails.trail",
        "kind": "trail",
        "match": {"host": ["alltrails.com"], "path": "/trail/:country/:region/:slug", "priority": 100},
        "fetch": {"mode": "dom", "ua": "desktopSafari", "settle": {"signals": ["h1", "jsonld"]}},
        "requires": ["fetch:dom"],
        "fields": [
          {"name": "externalId", "candidates": [{"from": {"urlParam": "slug"}}]},
          {"name": "title", "candidates": [
            {"from": {"css": "h1"}, "pipe": ["trim"]},
            {"from": {"meta": "og:title"}}
          ]},
          {"name": "difficulty", "candidates": [{"from": {"css": ".difficulty", "attr": "text"}}]}
        ]
      }]
    }
    """

    private func loadDOMPack() throws -> ELVLoadedPack {
        try ELVPackLoader.load(embedded: Data(domPackJSON.utf8), capabilities: ELVCapabilities(fetchModes: ["http", "json", "dom"], binaryVersion: "0.1"))
    }

    @Test
    func `A dom source renders through the injected engine, extracting CSS and HTML`() async throws {
        let html = "<html><head><title>t</title></head><body><h1>Hidden Falls Trail</h1></body></html>"
        let renderer = try StubDOMRenderer(result: ELVDOMResult(
            finalURL: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail")),
            html: html,
            cssResults: ["h1": "Hidden Falls Trail", ".difficulty": "Moderate"],
            settled: true
        ))
        let pipeline = try ELVPipeline(pack: loadDOMPack(), fetcher: FailingHTTPFetcher(), domRenderer: renderer)
        let result = try await pipeline.run(url: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail"))).result

        guard case let .record(record) = result else {
            Issue.record("Expected a record, got \(result)")
            return
        }
        #expect(record.fields["title"] == .text("Hidden Falls Trail"))
        #expect(record.fields["difficulty"] == .text("Moderate"))
        #expect(record.externalId == "hidden-falls-trail")

        // The pipeline compiled exactly the source's CSS queries into the
        // request; the key carries the attr so `.difficulty` with attr "text"
        // becomes `.difficulty@text`.
        let requested = renderer.lastRequest?.css.map(\.key).sorted()
        #expect(requested == [".difficulty@text", "h1"])
        #expect(renderer.lastRequest?.settle.signals == ["h1", "jsonld"])
        #expect(renderer.lastRequest?.userAgent.contains("Macintosh") == true)
    }

    @Test
    func `Without an injected renderer, a dom-only source is unreachable (recognized but no runnable step)`() async throws {
        // Load with dom capability so the source stays active, but inject no
        // renderer: the dom step can't run, so the pipeline reports failure
        // rather than a bare record.
        let pipeline = try ELVPipeline(pack: loadDOMPack(), fetcher: FailingHTTPFetcher(), domRenderer: nil)
        let result = try await pipeline.run(url: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail"))).result
        guard case let .failed(failure, _) = result else {
            Issue.record("Expected .failed with no renderer, got \(result)")
            return
        }
        // The skipped step is named, not collapsed to a bare httpError(-1).
        #expect(failure == .formatDrift("no runnable fetch step (modes: dom)"))
    }

    @Test
    func `A settled-but-empty render (challenge shell) surfaces as blocked, not an empty record`() async throws {
        let renderer = try StubDOMRenderer(result: ELVDOMResult(
            finalURL: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail")),
            html: "",
            cssResults: [:],
            settled: true
        ))
        let pipeline = try ELVPipeline(pack: loadDOMPack(), fetcher: FailingHTTPFetcher(), domRenderer: renderer)
        let result = try await pipeline.run(url: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail"))).result
        guard case let .failed(failure, _) = result else {
            Issue.record("Expected .failed, got \(result)")
            return
        }
        #expect(failure == .blocked(status: 200))
    }

    @Test
    func `A composite http→dom source escalates to dom on an empty http record`() async throws {
        let compositeJSON = """
        {
          "schemaVersion": 1, "packVersion": "test",
          "sources": [{
            "id": "chewy.product",
            "kind": "product",
            "match": {"host": ["chewy.com"], "path": "/dp/:id", "priority": 100},
            "fetch": {"mode": "composite", "steps": [
              {"mode": "http", "ua": "mobileSafari"},
              {"mode": "dom", "ua": "desktopSafari", "when": {"emptyRecord": true}}
            ]},
            "requires": ["fetch:dom"],
            "fields": [
              {"name": "title", "candidates": [{"from": {"css": "h1"}}, {"from": {"meta": "og:title"}}]}
            ]
          }]
        }
        """
        // http returns a challenge shell (empty), dom returns the real title.
        struct ShellFetcher: ELVFetching {
            func fetch(_ url: URL, persona _: ELVUAPersona, referer _: URL?, accept _: String?, budget _: ELVFetchBudget) async throws -> ELVFetchResponse {
                ELVFetchResponse(finalURL: url, status: 200, data: Data("<html></html>".utf8), bodyText: "<html></html>", truncated: false)
            }
        }
        let renderer = try StubDOMRenderer(result: ELVDOMResult(
            finalURL: #require(URL(string: "https://www.chewy.com/dp/54767")),
            html: "<h1>Prescription Diet</h1>",
            cssResults: ["h1": "Prescription Diet"],
            settled: true
        ))
        let pack = try ELVPackLoader.load(embedded: Data(compositeJSON.utf8), capabilities: ELVCapabilities(fetchModes: ["http", "dom"], binaryVersion: "0.1"))
        let pipeline = ELVPipeline(pack: pack, fetcher: ShellFetcher(), domRenderer: renderer)
        let result = try await pipeline.run(url: #require(URL(string: "https://www.chewy.com/dp/54767"))).result
        guard case let .record(record) = result else {
            Issue.record("Expected a record, got \(result)")
            return
        }
        #expect(record.fields["title"] == .text("Prescription Diet"))
        #expect(renderer.lastRequest != nil) // dom step actually ran
    }

    @Test
    func `A settled render whose final evaluate failed reports the evaluate error, not a bot wall`() async throws {
        let renderer = try StubDOMRenderer(result: ELVDOMResult(
            finalURL: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail")),
            html: "",
            cssResults: [:],
            settled: true,
            extractionError: "evaluate timed out"
        ))
        let pipeline = try ELVPipeline(pack: loadDOMPack(), fetcher: FailingHTTPFetcher(), domRenderer: renderer)

        let run = try await pipeline.run(url: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail")))

        guard case let .failed(failure, sourceId) = run.result else {
            Issue.record("Expected a failure, got \(run.result)")
            return
        }
        #expect(failure == .formatDrift("final evaluate failed: evaluate timed out"))
        #expect(sourceId == "alltrails.trail")
        let step = try #require(run.trace.steps.first)
        #expect(step.outcome == .failed(.formatDrift("final evaluate failed: evaluate timed out")))
        #expect(step.settled == true)
        #expect(step.bytes == 0)
        #expect(step.notes == ["final evaluate failed: evaluate timed out"])

        // The same empty render with an evaluate that ran is still the
        // challenge-shell case.
        let shell = try StubDOMRenderer(result: ELVDOMResult(
            finalURL: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail")),
            html: "",
            cssResults: [:],
            settled: true
        ))
        let shellRun = try await ELVPipeline(pack: loadDOMPack(), fetcher: FailingHTTPFetcher(), domRenderer: shell)
            .run(url: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail")))
        guard case let .failed(shellFailure, _) = shellRun.result else {
            Issue.record("Expected a failure, got \(shellRun.result)")
            return
        }
        #expect(shellFailure == .blocked(status: 200))
        #expect(shellRun.trace.steps.first?.settled == true)
    }

    @Test
    func `An unsettled render that yields nothing fails with the load error instead of an empty record`() async throws {
        let renderer = try StubDOMRenderer(result: ELVDOMResult(
            finalURL: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail")),
            html: "",
            cssResults: [:],
            settled: false,
            loadError: "NSURLErrorDomain -1003",
            extractionError: "evaluate timed out"
        ))
        // Without the URL-derived externalId, nothing can fill the record.
        let urlFreeJSON = domPackJSON.replacingOccurrences(of: #"{"name": "externalId", "candidates": [{"from": {"urlParam": "slug"}}]},"#, with: "")
        let pack = try ELVPackLoader.load(embedded: Data(urlFreeJSON.utf8), capabilities: ELVCapabilities(fetchModes: ["http", "json", "dom"], binaryVersion: "0.1"))
        let pipeline = ELVPipeline(pack: pack, fetcher: FailingHTTPFetcher(), domRenderer: renderer)

        let run = try await pipeline.run(url: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail")))

        guard case let .failed(failure, sourceId) = run.result else {
            Issue.record("Expected a failure, got \(run.result)")
            return
        }
        #expect(failure == .formatDrift("render did not settle; load failed: NSURLErrorDomain -1003; final evaluate failed: evaluate timed out"))
        #expect(sourceId == "alltrails.trail")
        let step = try #require(run.trace.steps.first)
        #expect(step.settled == false)
        #expect(step.notes == ["load failed: NSURLErrorDomain -1003", "final evaluate failed: evaluate timed out"])
    }

    @Test
    func `An unsettled render that still extracted keeps its record, with settled false in the trace`() async throws {
        let html = "<html><head><title>t</title></head><body><h1>Hidden Falls Trail</h1></body></html>"
        let renderer = try StubDOMRenderer(result: ELVDOMResult(
            finalURL: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail")),
            html: html,
            cssResults: ["h1": "Hidden Falls Trail"],
            settled: false
        ))
        let pipeline = try ELVPipeline(pack: loadDOMPack(), fetcher: FailingHTTPFetcher(), domRenderer: renderer)

        let run = try await pipeline.run(url: #require(URL(string: "https://www.alltrails.com/trail/us/wyoming/hidden-falls-trail")))

        #expect(run.record?.fields["title"] == .text("Hidden Falls Trail"))
        let step = try #require(run.trace.steps.first)
        #expect(step.mode == "dom")
        #expect(step.settled == false)
        #expect(step.bytes == html.utf8.count)
        #expect(run.trace.isDegraded)
        #expect(run.trace.fieldMisses.map(\.field) == ["difficulty"])
    }
}

/// The canonical-URL capture flow over the REAL starter pack: the iOS
/// Google Maps `?q=` share (coordinate-less everywhere a fetch can see)
/// captures the client-side rewrite and re-enters recognition at
/// gmaps.place, which owns the `!3d!4d` pin.
@Suite("Canonical capture pipeline")
struct ELVCanonicalCapturePipelineTests {
    private func starterPipeline(renderer: StubDOMRenderer, fetcher: any ELVFetching = FailingHTTPFetcher()) throws -> ELVPipeline {
        let pack = try ELVPackLoader.load(
            embedded: ELVStarterPack.data,
            capabilities: ELVCapabilities(fetchModes: ["http", "json", "archive", "feed", "dom"], binaryVersion: "0.1")
        )
        return ELVPipeline(pack: pack, fetcher: fetcher, domRenderer: renderer)
    }

    private struct CapturedPage: ELVFetching {
        let target: URL

        func fetch(_ url: URL, persona _: ELVUAPersona, referer _: URL?, accept _: String?, budget _: ELVFetchBudget) async throws -> ELVFetchResponse {
            #expect(url == target)
            let html = """
            <meta property="og:title" content="Grand Prismatic Spring Overlook">
            <meta property="og:image" content="https://lh3.googleusercontent.com/p/overlook">
            """
            return ELVFetchResponse(finalURL: target, status: 200, data: Data(html.utf8), bodyText: html, truncated: false)
        }
    }

    @Test
    func `Google reads metadata from the identified capture and keeps the matching share locality`() async throws {
        let target = try #require(URL(string: "https://www.google.com/maps/place/Grand+Prismatic+Spring+Overlook/data=!1s0x12:0x34!8m2!3d44.5251!4d-110.8382"))
        let renderer = StubDOMRenderer(result: ELVDOMResult(finalURL: target, html: "", cssResults: [:], settled: false, canonicalURL: target))
        let pipeline = try starterPipeline(renderer: renderer, fetcher: CapturedPage(target: target))
        let share = try #require(URL(string: "https://maps.google.com/?q=Grand+Prismatic+Spring+Overlook,+Yellowstone+National+Park,+WY"))
        let run = await pipeline.run(url: share)
        let record = try #require(run.record)
        #expect(record.sourceURL == target)
        #expect(record.fields["geo"] == .geo(latitude: 44.5251, longitude: -110.8382))
        #expect(record.fields["locality"] == .text("Yellowstone National Park, WY"))
        #expect(record.fields["metaName"] == .text("Grand Prismatic Spring Overlook"))
        #expect(record.fields["image"] != nil)
        let another = try #require(URL(string: "https://maps.google.com/?q=Other+Place,+Singapore"))
        #expect(ELVRequestLocalization.googleShareLocality(another, canonical: target) == nil)
    }

    @Test
    func `A coordinate-less ?q= share captures the canonical URL and re-enters recognition at gmaps.place`() async throws {
        let canonical = try #require(URL(
            string: "https://www.google.com/maps/place/Grand+Prismatic+Spring+Overlook/@44.5251,-110.8382,17z/data=!8m2!3d44.5251!4d-110.8382"
        ))
        // Mid-rewrite pages are legitimately empty: the capture alone drives
        // the outcome, never the shell's contents.
        let renderer = StubDOMRenderer(result: ELVDOMResult(
            finalURL: canonical, html: "", cssResults: [:], settled: false, canonicalURL: canonical
        ))
        let pipeline = try starterPipeline(renderer: renderer)
        let share = try #require(URL(string: "https://maps.google.com/?q=Grand+Prismatic+Spring+Overlook,+Yellowstone+National+Park,+WY"))
        let result = await pipeline.run(url: share).result
        guard case let .record(record) = result else {
            Issue.record("Expected a record, got \(result)")
            return
        }
        // The final record is gmaps.place's: the iOS share became the
        // desktop share, pin included.
        #expect(record.sourceId == "gmaps.place")
        #expect(record.fields["title"] == .text("Grand Prismatic Spring Overlook"))
        #expect(record.fields["geo"] == .geo(latitude: 44.5251, longitude: -110.8382))
        #expect(record.sourceURL == canonical)
        #expect(record.provenance["captureCanonical"] == nil)
        // The dom request carried the pack-declared capture predicate.
        #expect(renderer.lastRequest?.captureCanonical?.untilURLRegex.contains("!3d") == true)
    }

    @Test
    func `A captured canonical that maps back to a capturing source fails instead of looping`() async throws {
        let loop = try #require(URL(string: "https://maps.google.com/?q=Second+Place"))
        let renderer = StubDOMRenderer(result: ELVDOMResult(
            finalURL: loop, html: "", cssResults: [:], settled: false, canonicalURL: loop
        ))
        let pipeline = try starterPipeline(renderer: renderer)
        let result = try await pipeline.run(url: #require(URL(string: "https://maps.google.com/?q=First+Place"))).result
        guard case let .failed(failure, sourceId) = result else {
            Issue.record("Expected .failed, got \(result)")
            return
        }
        #expect(failure == .formatDrift("canonical capture landed on a capturing source (loop)"))
        #expect(sourceId == "gmaps.share")
    }

    @Test
    func `A capture timeout falls through to the ?q= extraction with a diagnostic`() async throws {
        let share = try #require(URL(string: "https://maps.google.com/?q=Grand+Prismatic+Spring+Overlook,+Yellowstone+National+Park,+WY&ftid=0x5351eb:0"))
        // The render landed somewhere that never rewrote to /maps/place/…:
        // no canonical, just the shell.
        let renderer = StubDOMRenderer(result: ELVDOMResult(
            finalURL: share, html: "<html><body><div>maps shell</div></body></html>", cssResults: [:], settled: false, canonicalURL: nil
        ))
        let pipeline = try starterPipeline(renderer: renderer)
        let result = await pipeline.run(url: share).result
        guard case let .record(record) = result else {
            Issue.record("Expected a record, got \(result)")
            return
        }
        // The step's own URL extraction still lands name + locality + ftid —
        // and no pin (skip beats wrong).
        #expect(record.sourceId == "gmaps.share")
        #expect(record.fields["title"] == .text("Grand Prismatic Spring Overlook"))
        #expect(record.fields["locality"] == .text("Yellowstone National Park, WY"))
        #expect(record.fields["geo"] == nil)
        #expect(record.externalId == "0x5351eb:0")
        // The miss is diagnosable from the record alone.
        #expect(record.provenance["captureCanonical"]?.origin.contains("timed out") == true)
    }
}
