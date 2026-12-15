import EluviumCore
import EluviumNet
import Foundation
import Testing
@testable import EluviumExample

/// The app's own log lines. The framework logs every resolve, walk, import,
/// and pack load itself (its tests pin those); what is left here is the
/// corpus verdict, which must agree with the Examples screen's status line
/// and never carry a full URL.
@Suite("Logging")
@MainActor
struct LoggingTests {
    private let example = ELVExample(input: "https://example.com/trail/1?s=token", expectedKind: "trail", expectedNonEmpty: ["title"])

    @Test
    func `the travel corpus flags partial previews from blocked and incomplete pages`() async throws {
        await ExampleStore.shared.ready()
        let pack = ExampleStore.shared.loadedPack
        for (id, marker) in [
            ("agoda.lodging", "hotel-zephyr"), ("agoda.lodging", "the-okura"), ("alltrails.trail", "praia-da-ursa"), ("applemaps.place.mapkit", "Tokyo+Tower"),
            ("dining.reservations", "4-charles"), ("expedia.lodging", "The-Savoy"), ("gmaps.place.mapkit", "Golden+Gate+Bridge"), ("hostelworld.lodging", "/Rome/3552"),
            ("klook.tour", "ngong-ping"), ("yelp.review", "franklin-barbecue"), ("hotels.lodging", "hotel-zephyr"),
            ("applemaps.place.mapkit", "place-id="), ("shortlinks.travel", "n4iYsKAYcxnpNxjG8"),
        ] {
            let source = try #require(pack.source(withId: id))
            let example = try #require(source.examples.first { $0.input.contains(marker) })
            let url = try #require(URL(string: example.input))
            let record = pack.preview(ELVPastedInput(url: url)).record
            let verdict = try #require(ParseLog.verdict(example: example, result: .record(record), host: url.host))
            #expect(!verdict.passed, "\(id) passed on its URL alone")
            #expect(!verdict.message.contains(marker))
        }
    }

    @Test
    func `A blocked page remains a partial result until another step recovers it`() throws {
        let record = ELVRecord(sourceId: "alltrails.trail", kind: "trail", fields: ["title": .text("Hidden Falls")])
        let blocked = ELVStepTrace(sourceId: record.sourceId, index: 1, mode: "http", host: "example.com", outcome: .failed(.blocked(status: 403)))
        let skipped = ELVStepTrace(sourceId: record.sourceId, index: 2, mode: "dom", host: "example.com", outcome: .declined)
        var trace = ELVRunTrace(steps: [blocked, skipped])
        let verdict = try #require(ParseLog.verdict(example: example, result: .record(record), host: "example.com", trace: trace))
        #expect(!verdict.passed)
        #expect(verdict.message.contains("partial"))
        #expect(verdict.message.contains("403"))
        #expect(!verdict.message.contains("token"))
        trace.steps[1].outcome = .produced
        trace.steps[1].extracted = 0
        #expect(FailureCopy.partialResult(trace)?.contains("403") == true)
        trace.steps[0].outcome = .failed(.unauthenticated)
        #expect(FailureCopy.partialResult(trace)?.contains("signed in") == true)
        trace.steps[0].outcome = .failed(.transport(code: -1005))
        #expect(FailureCopy.partialResult(trace)?.contains("-1005") == true)
        trace.steps[1].extracted = 1
        #expect(FailureCopy.partialResult(trace) == nil)
        trace.steps[1].settled = false
        #expect(FailureCopy.partialResult(trace)?.contains("finish loading") == true)
        trace.steps[1].settled = true
        trace.steps[1].truncated = true
        #expect(FailureCopy.partialResult(trace)?.contains("size limit") == true)
    }

    @Test
    func `wrong venue titles and redirect dates cannot pass the example screen`() async throws {
        await ExampleStore.shared.ready()
        let pack = ExampleStore.shared.loadedPack
        let resy = try #require(pack.source(withId: "dining.reservations")?.examples.first { $0.input.contains("resy.com") })
        let wrong = ELVRecord(sourceId: "dining.reservations", kind: "food", fields: ["title": .text("Resy | Right This Way"), "brand": .text("Resy")])
        let result = try #require(ParseLog.verdict(example: resy, result: .record(wrong), host: "resy.com"))
        #expect(!result.passed)
        #expect(result.message.contains("unexpected value for title"))
        let hostel = try #require(pack.source(withId: "hostelworld.lodging")?.examples.first { $0.input.contains("/Rome/3552") })
        let dated = ELVRecord(sourceId: "hostelworld.lodging", kind: "lodging", fields: ["checkIn": .text("2026-12-16")])
        let verdict = try #require(ParseLog.verdict(example: hostel, result: .record(dated), host: "www.hostelworld.com"))
        #expect(verdict.message.contains("unexpected field checkIn"))
        #expect(!verdict.message.contains("2026-12-16"))
    }

    @Test
    func `A passing example logs its host and source, never the full URL`() throws {
        let record = ELVRecord(sourceId: "alltrails.trail", kind: "trail", fields: ["title": .text("Hidden Falls")])
        let verdict = try #require(ParseLog.verdict(example: example, result: .record(record), host: "example.com"))
        #expect(verdict == ParseLog.Verdict(passed: true, message: "Example passed host=example.com source=alltrails.trail"))
        #expect(!verdict.message.contains("token"))
    }

    @Test
    func `An unmet example reports the same lines the status line shows`() throws {
        let record = ELVRecord(sourceId: "alltrails.trail", kind: "product")
        let verdict = try #require(ParseLog.verdict(example: example, result: .record(record), host: "example.com"))
        let unmet = example.unmetExpectations(for: record)
        #expect(unmet == ["kind trail (got product)", "non-empty title (missing)"])
        #expect(!verdict.passed)
        #expect(verdict.message == "Example unmet host=example.com source=alltrails.trail: \(unmet.joined(separator: "; "))")
    }

    @Test
    func `A failed example names the failure, and a cancelled one logs nothing`() throws {
        let failed = try #require(ParseLog.verdict(example: example, result: .failed(.blocked(status: 403), sourceId: "alltrails.trail"), host: "example.com"))
        #expect(!failed.passed)
        #expect(failed.message.hasPrefix("Example failed host=example.com source=alltrails.trail: "))
        #expect(failed.message.contains("403"))
        let unrecognized = try #require(ParseLog.verdict(example: example, result: .unrecognized, host: nil))
        #expect(unrecognized.message == "Example failed host=-: no source matched")
        #expect(ParseLog.verdict(example: example, result: .failed(ELVPipeline.cancelledMarker, sourceId: nil), host: "example.com") == nil)
    }

    @Test
    func `Only Debug includes free-form fetch errors in example logs`() throws {
        let detail = "https://example.com/private?token=marker"
        for failure in [ELVFetchFailure.formatDrift(detail), .egressBlocked(detail)] {
            let result = ELVPipelineResult.failed(failure, sourceId: "alltrails.trail")
            let verdict = try #require(ParseLog.verdict(example: example, result: result, host: "example.com"))
            #if DEBUG
                #expect(verdict.message.contains(detail))
            #else
                #expect(!verdict.message.contains("marker"))
                #expect(!verdict.message.contains("/private"))
            #endif
        }
    }

    @Test
    func `A collection pin's unmet line reaches the verdict as the framework wrote it`() throws {
        let pinned = ELVExample(input: "https://example.com/feed", expectedKind: "feed", expectedNonEmptyCollections: ["items"])
        let record = ELVRecord(sourceId: "generic.feed", kind: "feed")
        let unmet = pinned.unmetExpectations(for: record)
        try #require(!unmet.isEmpty)
        let verdict = try #require(ParseLog.verdict(example: pinned, result: .record(record), host: "example.com"))
        #expect(!verdict.passed)
        #expect(verdict.message.hasSuffix(unmet.joined(separator: "; ")))
    }
}
