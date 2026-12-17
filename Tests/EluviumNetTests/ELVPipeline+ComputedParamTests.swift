import EluviumCatalog
import EluviumCore
import Foundation
import Synchronization
import Testing
@testable import EluviumNet

/// A canned fetcher keyed by host, logging every requested URL — the
/// computed-param template's assertable surface is the exact URL the
/// pipeline built.
private final class HostFetcher: ELVFetching, @unchecked Sendable {
    private let bodies: [String: String]
    private let requestLog = Mutex<[String]>([])

    init(bodies: [String: String]) {
        self.bodies = bodies
    }

    var requestedURLs: [String] { requestLog.withLock { $0 } }

    func fetch(_ url: URL, persona _: ELVUAPersona, referer _: URL?, accept _: String?, budget _: ELVFetchBudget) async throws -> ELVFetchResponse {
        requestLog.withLock { $0.append(url.absoluteString) }
        guard let body = bodies[url.host ?? ""] else { throw ELVFetchFailure.httpError(status: 404) }
        return ELVFetchResponse(finalURL: url, status: 200, data: Data(body.utf8), bodyText: body, truncated: false)
    }
}

/// The computed-param URL template and the x.post source,
/// end to end over the REAL starter pack against canned bodies — plus the
/// awaited field walk that serves async native ops to field candidates.
@Suite("Computed-param pipeline")
struct ELVPipelineComputedParamTests {
    private func starterPipeline(fetcher: any ELVFetching) throws -> ELVPipeline {
        let pack = try ELVPackLoader.load(
            embedded: ELVStarterPack.data,
            capabilities: ELVCapabilities(fetchModes: ["http", "json", "archive", "feed"], binaryVersion: "0.1")
        )
        return ELVPipeline(pack: pack, fetcher: fetcher)
    }

    private let syndicationBody = """
    {
      "__typename": "Tweet", "id_str": "20",
      "text": "just setting up my twttr",
      "created_at": "2006-03-21T20:50:14.000Z",
      "user": { "id_str": "12", "name": "jack", "screen_name": "jack" },
      "favorite_count": 176089
    }
    """

    @Test
    func `A tweet URL fetches the syndication endpoint with the computed token and keeps the page as sourceURL`() async throws {
        let fetcher = HostFetcher(bodies: ["cdn.syndication.twimg.com": syndicationBody])
        let pipeline = try starterPipeline(fetcher: fetcher)
        // Share tracking params ride in and are canonicalized away.
        let url = try #require(URL(string: "https://x.com/jack/status/20?s=46&t=AbCdEf"))
        let result = await pipeline.run(url: url).result
        guard case let .record(record) = result else {
            Issue.record("Expected a record, got \(result)")
            return
        }
        // The token is computed from the id by the template's native op —
        // the value ELVSyndicationToken's own tests pin for id 20.
        #expect(fetcher.requestedURLs == ["https://cdn.syndication.twimg.com/tweet-result?id=20&token=6dq1a2xwd93"])
        #expect(record.sourceId == "x.post")
        #expect(record.externalId == "20")
        #expect(record.fields["text"] == .text("just setting up my twttr"))
        #expect(record.fields["handle"] == .text("jack"))
        #expect(record.fields["likeCount"] == .number(176_089))
        // The record's sourceURL is the recognized page (canonicalized),
        // never the API endpoint the template fetched.
        #expect(record.sourceURL?.absoluteString == "https://x.com/jack/status/20")
        #expect(record.identities == [ELVIdentity(namespace: "x.tweet", value: "20", origin: .declared)])
    }

    @Test
    func `An empty syndication answer (token churn) escalates to the oEmbed step`() async throws {
        let oembed = """
        {
          "author_name": "jack",
          "author_url": "https://twitter.com/jack",
          "html": "<blockquote><p>just setting up my twttr</p>&mdash; jack (@jack)</blockquote>"
        }
        """
        let fetcher = HostFetcher(bodies: [
            "cdn.syndication.twimg.com": "{}",
            "publish.x.com": oembed,
        ])
        let pipeline = try starterPipeline(fetcher: fetcher)
        let url = try #require(URL(string: "https://x.com/jack/status/20"))
        let result = await pipeline.run(url: url).result
        guard case let .record(record) = result else {
            Issue.record("Expected a record, got \(result)")
            return
        }
        // Exactly two fetches: the churned `{}` fired the oEmbed escalation,
        // and the oEmbed text satisfied the third step's trigger.
        #expect(fetcher.requestedURLs.count == 2)
        #expect(fetcher.requestedURLs.first?.contains("cdn.syndication.twimg.com") == true)
        #expect(fetcher.requestedURLs.last == "https://publish.x.com/oembed?url=https%3A%2F%2Fx.com%2Fjack%2Fstatus%2F20")
        guard case let .text(text)? = record.fields["text"] else {
            Issue.record("Expected oEmbed text")
            return
        }
        #expect(text.contains("just setting up my twttr"))
        #expect(record.fields["author"] == .text("jack"))
    }

    @Test
    func `A label-less Maps URL escalates from none to http and classifies the page metas`() async throws {
        let html = """
        <html><head>
          <meta property="og:title" content="Benu · 4.6★(3,067) · Fine dining restaurant" />
          <meta property="og:description" content="★★★★☆ · Restaurant · 22 Hawthorne St, San Francisco" />
        </head></html>
        """
        let fetcher = HostFetcher(bodies: ["www.google.com": html])
        let pipeline = try starterPipeline(fetcher: fetcher)
        let url = try #require(URL(string: "https://www.google.com/maps?ftid=0x808f7fc5d3d0f0f9:0x3a0e2"))
        let result = await pipeline.run(url: url).result
        guard case let .record(record) = result else {
            Issue.record("Expected a record, got \(result)")
            return
        }
        // A missing photo triggers one retry. Metadata survives both passes.
        #expect(fetcher.requestedURLs.count == 2)
        #expect(record.sourceId == "gmaps.place")
        #expect(record.externalId == "0x808f7fc5d3d0f0f9:0x3a0e2")
        #expect(record.fields["label"] == .text("Benu"))
        #expect(record.fields["placeType"] == .text("Fine dining restaurant"))
        #expect(record.fields["category"] == .text("food"))
        #expect(record.fields["rating"] == .rating(value: 4.6, scale: 0 ... 5))
        #expect(record.fields["address"] == .text("22 Hawthorne St, San Francisco"))
    }

    @Test
    func `a thin coordinate only place retries with the name and keeps the original pin`() async throws {
        let page = "https://www.google.com/maps/place/Golden+Gate+Bridge/@37.8199286,-122.4782551,17z"
        let input = try #require(URL(string: page + "/data=!8m2!3d37.8199286!4d-122.4782551"))
        let fetcher = HostFetcher(bodies: ["www.google.com": "<title>Google Maps</title>"])
        let pipeline = try starterPipeline(fetcher: fetcher)
        let run = await pipeline.run(url: input)
        let record = try #require(run.record)
        #expect(fetcher.requestedURLs == [input.absoluteString, page])
        #expect(record.sourceURL == input)
        #expect(record.fields["geo"] == .geo(latitude: 37.8199286, longitude: -122.4782551))
        #expect(record.fields["image"] == nil)
    }

    private struct AppleCardFetcher: ELVFetching {
        var redirectedID = "I123"
        var cardID = "I123"
        var alternatePinConflict = false
        var addressTail = "Tokyo, Japan"

        func fetch(_ url: URL, persona _: ELVUAPersona, referer _: URL?, accept _: String?, budget _: ELVFetchBudget) async throws -> ELVFetchResponse {
            #expect(url.query == "place-id=I123")
            let local = ELVRequestLocalization.language == "ja"
            let name = local ? "東京タワー" : "Tokyo Tower"
            let photo = local ? "local" : "tower"
            let page = try #require(URL(string: "https://maps.apple.com.cn/place?place-id=" + redirectedID))
            let latitude = alternatePinConflict && local ? 30.0 : 35.6586
            let value = #"""
            {"placeId":"\#(cardID)","name":"\#(name)","location":{"latitude":\#(latitude),"longitude":139.7454},
             "formattedAddressLines":["4 Chome","\#(addressTail)"],"image":["https://maps.apple.com/staticmap","https://is1-ssl.mzstatic.com/image/thumb/PlaceSource/\#(photo).jpg"]}
            """#
            let cards = [["opts": ["placeRefinement": value]]]
            let island = try JSONSerialization.data(withJSONObject: ["initialState": ["cards": cards]])
            let json = try #require(String(data: island, encoding: .utf8))
            var body = #"<script type="application/json" id="shell-props">\#(json)</script>"#
            if cardID != "I123" || alternatePinConflict && local {
                body += #"<meta property="og:title" content="Other"><meta property="og:image" content="https://is1-ssl.mzstatic.com/image/thumb/PlaceSource/other.jpg">"#
                body += #"<script type="application/ld+json">{"@type":"Place","name":"Other"}</script>"#
            }
            return ELVFetchResponse(finalURL: page, status: 200, data: Data(body.utf8), bodyText: body, truncated: false)
        }
    }

    @Test(arguments: ["Tokyo, Japan", "Tokyo, Japan 100-0001", "Tokyo, Japan 1000001"])
    func `An ID-only Apple card keeps its original URL and adds the provider pin photo address and two names`(addressTail: String) async throws {
        let url = try #require(URL(string: "https://maps.apple.com/place?place-id=I123"))
        let pipeline = try starterPipeline(fetcher: AppleCardFetcher(addressTail: addressTail))
        let run = await ELVRequestLocalization.$requestedLanguage.withValue("en") { await pipeline.run(url: url) }
        let record = try #require(run.record)
        #expect(record.sourceURL == url)
        #expect(record.fields["label"] == .text("Tokyo Tower"))
        #expect(record.fields["originalPlaceName"] == .text("東京タワー"))
        #expect(record.fields["geo"] == .geo(latitude: 35.6586, longitude: 139.7454))
        #expect(record.fields["address"] == .text("4 Chome, " + addressTail))
        #expect(record.fields["placeCountryCode"] == .text("JP"))
        let photo = try #require(URL(string: "https://is1-ssl.mzstatic.com/image/thumb/PlaceSource/tower.jpg"))
        #expect(record.fields["image"] == .media(ELVMediaRef(url: photo, kind: ELVMediaRef.image)))
    }

    @Test
    func `A two-letter region followed by a postal code cannot select a country or language`() async throws {
        let url = try #require(URL(string: "https://maps.apple.com/place?place-id=I123"))
        let pipeline = try starterPipeline(fetcher: AppleCardFetcher(addressTail: "San Francisco, CA 94105"))
        let run = await ELVRequestLocalization.$requestedLanguage.withValue("en") { await pipeline.run(url: url) }
        let record = try #require(run.record)
        #expect(record.fields["placeCountryCode"] == nil)
        #expect(!run.trace.steps.contains { $0.notes.contains("local place name") })
    }

    @Test
    func `Apple accepts matching object cards and structured place coordinates without a shared pin`() async throws {
        let url = try #require(URL(string: "https://maps.apple.com/place?place-id=I123"))
        let pin = #"{"latitude":"35.6586","longitude":"139.7454"}"#
        let card = #"{"placeId":"I123","name":"Tokyo Tower","formattedAddress":"Minato, Tokyo, Japan","location":\#(pin)}"#
        let node = #"{"@type":"TouristAttraction","name":"Tokyo Tower","address":"Minato, Tokyo, Japan","geo":\#(pin)}"#
        for body in [
            #"<script id="shell-props">{"initialState":{"cards":[{"opts":{"placeRefinement":\#(card)}}]}}</script>"#,
            #"<script id="shell-props">{"initialState":{"placeCache":{"I123":\#(card)}}}</script>"#,
            #"<script type="application/ld+json">\#(node)</script>"#,
        ] {
            let pipeline = try starterPipeline(fetcher: HostFetcher(bodies: ["maps.apple.com": body]))
            let run = await pipeline.run(url: url)
            let record = try #require(run.record)
            #expect(record.fields["label"] == .text("Tokyo Tower"))
            #expect(record.fields["address"] == .text("Minato, Tokyo, Japan"))
            #expect(record.fields["geo"] == .geo(latitude: 35.6586, longitude: 139.7454))
        }
    }

    @Test
    func `An Apple card can print the city and country together on a single postal line`() async throws {
        let url = try #require(URL(string: "https://maps.apple.com/place?place-id=I123"))
        let value = #"{"placeId":"I123","name":"Climbing","formattedAddressLines":["218 Road, Jing'an, Shanghai China"]}"#
        let cards = [["opts": ["placeRefinement": value]]]
        let data = try JSONSerialization.data(withJSONObject: ["initialState": ["cards": cards]])
        let json = try #require(String(data: data, encoding: .utf8))
        let body = #"<script type="application/json" id="shell-props">\#(json)</script>"#
        let pipeline = try starterPipeline(fetcher: HostFetcher(bodies: ["maps.apple.com": body]))
        let run = await pipeline.run(url: url)
        let record = try #require(run.record)
        #expect(record.fields["placeCountryCode"] == .text("CN"))
        #expect(record.fields["address"] == .text("218 Road, Jing'an, Shanghai China"))
    }

    @Test
    func `An unrelated Apple card cannot replace the title pin or photo`() async throws {
        for fetcher in [AppleCardFetcher(redirectedID: "I345"), AppleCardFetcher(cardID: "I345"), AppleCardFetcher()] {
            let url = try #require(URL(string: "https://maps.apple.com/place?name=A%2BB&coordinate=30,110&place-id=I123&address=Tokyo%2C%20Japan"))
            let pipeline = try starterPipeline(fetcher: fetcher)
            let run = await ELVRequestLocalization.$requestedLanguage.withValue("en") { await pipeline.run(url: url) }
            let record = try #require(run.record)
            #expect(record.fields["label"] == .text("A+B"))
            #expect(record.fields["geo"] == .geo(latitude: 30, longitude: 110))
            #expect(record.fields["image"] == nil)
            #expect(record.fields["originalPlaceName"] == nil)
        }
    }

    @Test(arguments: ["coordinate=35.6586,139.7454&", ""])
    func `The alternate Apple card must match the shared or primary pin`(query: String) async throws {
        let url = try #require(URL(string: "https://maps.apple.com/place?\(query)place-id=I123"))
        let pipeline = try starterPipeline(fetcher: AppleCardFetcher(alternatePinConflict: true))
        let run = await ELVRequestLocalization.$requestedLanguage.withValue("en") { await pipeline.run(url: url) }
        let record = try #require(run.record)
        #expect(record.fields["label"] == .text("Tokyo Tower"))
        #expect(record.fields["originalPlaceName"] == nil)
        #expect(run.trace.steps.last?.notes.contains("local place name") == true)
    }

    @Test(arguments: ["maps.apple.com", "www.google.com"])
    func `a shared local name and a place photo need no second request`(host: String) async throws {
        let apple = host == "maps.apple.com"
        let image = apple ? "https://is1-ssl.mzstatic.com/image/thumb/PlaceSource/example/640x480.jpg" : "https://lh5.googleusercontent.com/p/example=w900"
        let heading = apple ? "Tokyo Tower on Apple Maps" : "Tokyo Tower · 4.5★ · Landmark"
        let html = """
        <meta property="og:title" content="\(heading)">
        <meta property="og:description" content="4 Chome, Tokyo, Japan">
        <meta property="og:image" content="\(image)">
        """
        let fetcher = HostFetcher(bodies: [host: html])
        let path = apple ? "/place?name=東京タワー&address=4%20Chome,%20Tokyo,%20Japan&coordinate=35.6586,139.7454" : "/maps/place/東京タワー/data=!3d35.6586!4d139.7454"
        let input = try #require(ELVPastedInput.parse("https://\(host)\(path)"))
        let pipeline = try starterPipeline(fetcher: fetcher)
        let preview = pipeline.preview(input: input)
        #expect(preview.pending.contains(.fetch))
        #expect(preview.record.fields["label"] == .text("東京タワー"))
        #expect(preview.record.fields["locality"] == nil)
        if apple { #expect(preview.record.fields["address"] == .text("4 Chome, Tokyo, Japan")) }
        let run = await pipeline.run(input: input)
        guard case let .record(record) = run.result else {
            Issue.record("Missing Maps record")
            return
        }
        #expect(fetcher.requestedURLs.count == 1)
        #expect(record.fields["label"] == .text("Tokyo Tower"))
        #expect(record.fields["originalPlaceName"] == .text("東京タワー"))
        #expect(record.fields["address"] == .text("4 Chome, Tokyo, Japan"))
        #expect(record.fields["geo"] == .geo(latitude: 35.6586, longitude: 139.7454))
        let photo = try #require(URL(string: image))
        #expect(record.fields["image"] == .media(ELVMediaRef(url: photo, kind: ELVMediaRef.image)))
    }

    @Test
    func `a second language supplies only the original name even with a user label`() async throws {
        let fetcher = LocalizedPlaceFetcher()
        let pipeline = try starterPipeline(fetcher: fetcher)
        let url = try #require(URL(string: "https://www.google.com/maps/place/Tokyo+Tower/data=!3d35.6586!4d139.7454"))
        let run = await ELVRequestLocalization.$requestedLanguage.withValue("en") {
            await pipeline.run(input: ELVPastedInput(url: url), userLabel: "Our first stop")
        }
        guard case let .record(record) = run.result else {
            Issue.record("Missing bilingual record")
            return
        }
        #expect(record.fields["label"] == .text("Our first stop"))
        #expect(record.fields["metaName"] == .text("Tokyo Tower"))
        #expect(record.fields["originalPlaceName"] == .text("東京タワー"))
        #expect(record.fields["address"] == .text("4 Chome, Tokyo, Japan"))
        #expect(fetcher.languages.withLock { $0 } == ["en", "ja"])
    }

    @Test
    func `a thin Google page can still supply a local name for a pinned share without fetching an Apple search`() async throws {
        let fetcher = LocalizedPlaceFetcher(thin: true)
        let pipeline = try starterPipeline(fetcher: fetcher)
        let url = try #require(URL(string: "https://www.google.com/maps/place/Tokyo+Tower/data=!3d35.6586!4d139.7454?hl=ja"))
        let run = await ELVRequestLocalization.$requestedLanguage.withValue("en") {
            await pipeline.run(url: url)
        }
        guard case let .record(record) = run.result else {
            Issue.record("Expected a pinned share")
            return
        }
        #expect(record.fields["label"] == .text("Tokyo Tower"))
        #expect(record.fields["originalPlaceName"] == .text("東京タワー"))
        #expect(record.fields["image"] == nil)
        #expect(record.fields["address"] == nil)
        let apple = try #require(URL(string: "https://maps.apple.com/?q=Tokyo+Tower&ll=35.6586,139.7454&hl=ja"))
        _ = await ELVRequestLocalization.$requestedLanguage.withValue("en") {
            await pipeline.run(url: apple)
        }
        #expect(fetcher.languages.withLock { $0 } == ["en", "en", "ja"])
    }

    @Test
    func `The local name follows a successful Google retry and supersedes a foreign slug`() async throws {
        let fetcher = LocalizedPlaceFetcher(retryOnly: true)
        let pipeline = try starterPipeline(fetcher: fetcher)
        let url = try #require(URL(string: "https://www.google.com/maps/place/Tour+de+Tokyo/data=!8m2!3d35.6586!4d139.7454"))
        let run = await ELVRequestLocalization.$requestedLanguage.withValue("en") { await pipeline.run(url: url) }
        let record = try #require(run.record)
        #expect(record.fields["label"] == .text("Tokyo Tower"))
        #expect(record.fields["originalPlaceName"] == .text("東京タワー"))
        #expect(fetcher.languages.withLock { $0 } == ["en", "en", "ja"])
    }

    private enum RestaurantMode { case alias, bilingual, same, wrongRestaurant }

    private final class RestaurantFetcher: ELVFetching {
        let mode: RestaurantMode
        let requests = Mutex<[String]>([])

        init(_ mode: RestaurantMode) {
            self.mode = mode
        }

        func fetch(_ url: URL, persona _: ELVUAPersona, referer _: URL?, accept _: String?, budget _: ELVFetchBudget) async throws -> ELVFetchResponse {
            var page = ELVRequestLocalization.url(url)
            requests.withLock { $0.append(page.absoluteString) }
            let japanese = !page.path.hasPrefix("/en/")
            if japanese, mode == .wrongRestaurant {
                page = page.deletingLastPathComponent().appendingPathComponent("13000001")
            }
            let name = japanese && mode != .same ? "レペトワ" : "Repertoire"
            var html = """
            <script type="application/ld+json">{"@type":"Restaurant","name":"\(name)","address":{"addressCountry":"JP"}}</script>
            """
            if mode == .alias {
                html += #"<h2 class="display-name"><span>Repertoire</span></h2> <span class="alias">(レペトワ)</span>"#
            }
            return ELVFetchResponse(finalURL: page, status: 200, data: Data(html.utf8), bodyText: html, truncated: false)
        }
    }

    @Test
    func `Tabelog uses the app language and only accepts a distinct original from the same restaurant`() async throws {
        let path = "/tokyo/A1301/A130101/13002251/"
        for mode in [RestaurantMode.alias, .bilingual, .same, .wrongRestaurant] {
            let fetcher = RestaurantFetcher(mode)
            let pipeline = try starterPipeline(fetcher: fetcher)
            let prefix = mode == .alias ? "" : "/en"
            let url = try #require(URL(string: "https://tabelog.com" + prefix + path))
            let run = await ELVRequestLocalization.$requestedLanguage.withValue("en") {
                await pipeline.run(input: ELVPastedInput(url: url), userLabel: mode == .bilingual ? "Dinner" : nil)
            }
            guard case let .record(record) = run.result else {
                Issue.record("Expected a restaurant")
                return
            }
            #expect(record.sourceURL == url)
            #expect(record.fields["placeName"] == .text("Repertoire"))
            #expect(record.fields["label"] == .text(mode == .bilingual ? "Dinner" : "Repertoire"))
            let expected: ELVValue? = mode == .alias || mode == .bilingual ? .text("レペトワ") : nil
            #expect(record.fields["originalPlaceName"] == expected)
            let requests = fetcher.requests.withLock { $0 }
            let expectedPaths = mode == .alias ? ["/en" + path] : ["/en" + path, path]
            #expect(requests == expectedPaths.map { "https://tabelog.com" + $0 })
        }
    }

    private final class LocalizedPlaceFetcher: ELVFetching {
        let languages = Mutex<[String]>([])
        let thin: Bool
        let retryOnly: Bool

        init(thin: Bool = false, retryOnly: Bool = false) {
            self.thin = thin
            self.retryOnly = retryOnly
        }

        func fetch(_ url: URL, persona _: ELVUAPersona, referer _: URL?, accept _: String?, budget _: ELVFetchBudget) async throws -> ELVFetchResponse {
            let language = ELVRequestLocalization.language
            languages.withLock { $0.append(language) }
            if (thin && language == "en") || (retryOnly && !url.path.contains("@35.6586,139.7454,17z")) {
                let shell = "<title>Google Maps</title>"
                return ELVFetchResponse(finalURL: url, status: 200, data: Data(shell.utf8), bodyText: shell, truncated: false)
            }
            let name = language == "ja" ? "東京タワー" : "Tokyo Tower"
            let address = language == "ja" ? "東京都港区芝公園４丁目" : "4 Chome, Tokyo, Japan"
            let body = """
            <meta property="og:title" content="\(name) · \(address)">
            <meta property="og:image" content="https://lh3.googleusercontent.com/p/example">
            """
            return ELVFetchResponse(finalURL: url, status: 200, data: Data(body.utf8), bodyText: body, truncated: false)
        }
    }

    @Test
    func `The awaited field walk serves async native ops to candidates, in declared order`() async throws {
        ELVNativeOps.registerAsync("test.pipeline.asyncField", version: 1) { input, _ in
            ["value": .text("async:\(input["seed"] ?? "-")")]
        }
        let packJSON = """
        {"schemaVersion": 1, "packVersion": "t", "sources": [{
          "id": "async.example", "kind": "thing",
          "match": {"host": ["api.example"], "path": "/thing/:id", "priority": 100},
          "fetch": {"mode": "json"},
          "fields": [
            {"name": "externalId", "candidates": [{"from": {"urlParam": "id"}}]},
            {"name": "title", "candidates": [
              {"from": {"json": "$.missing"}},
              {"from": {"native": "test.pipeline.asyncField@1", "input": {"seed": "$param.id"}}, "select": "value"}
            ]}
          ]
        }]}
        """
        let pack = try ELVPackLoader.load(embedded: Data(packJSON.utf8), capabilities: ELVCapabilities(fetchModes: ["json"], binaryVersion: "0.1"))
        // The async op in a field candidate list is live through the
        // pipeline, so the validator has nothing to flag.
        #expect(pack.diagnostics.isEmpty, "\(pack.diagnostics)")
        let pipeline = ELVPipeline(pack: pack, fetcher: HostFetcher(bodies: ["api.example": "{}"]))
        let result = try await pipeline.run(url: #require(URL(string: "https://api.example/thing/7"))).result
        guard case let .record(record) = result else {
            Issue.record("Expected a record, got \(result)")
            return
        }
        #expect(record.fields["title"] == .text("async:7"))
        #expect(record.externalId == "7")
    }
}
