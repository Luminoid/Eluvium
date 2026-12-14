import Foundation
import Testing
@testable import EluviumCore

@Suite("Travel share regressions")
struct ELVTravelRegressionTests {
    @Test func `apple place parameters preserve plus and pin`() throws {
        let url = "https://maps.apple.com/place?address=Tianmu%20West%20Road%20No.218,%20Shanghai%20China"
            + "&coordinate=31.244932,121.456808&name=BANANA+Banana%20Panyan%20(Jiali%20Heji%20Shop)&place-id=H2710I3F968D54C2DBE"
        #expect(ELVGoogleMapsURL.placeLabel(in: url) == "BANANA+Banana Panyan (Jiali Heji Shop)")
        #expect(ELVGoogleMapsURL.appleAddress(in: url) == "Tianmu West Road No.218, Shanghai China")
        #expect(try #require(ELVGoogleMapsURL.pinCoordinate(in: url)).latitude == 31.244932)
    }

    @Test func `markdown share does not keep wrapper or escapes`() throws {
        let input = try #require(ELVPastedInput.parse(#"[BANANA+Banana (Shop)](https://maps.apple.com/place?name=BANANA+Banana\&coordinate=31.244932,121.456808)"#))
        #expect(input.leadingText == "BANANA+Banana (Shop)")
        #expect(input.urlText == "https://maps.apple.com/place?name=BANANA+Banana&coordinate=31.244932,121.456808")
    }

    @Test func `map language uses app language and global host`() throws {
        let original = try #require(URL(string: "https://www.google.co.jp/maps/place/Tower?hl=ja&gl=jp&query_place_id=ChIJ123"))
        let localized = ELVRequestLocalization.url(original, language: "en")
        #expect(localized.host == "www.google.com")
        let items = try #require(URLComponents(url: localized, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.first { $0.name == "hl" }?.value == "en")
        #expect(!items.contains { $0.name == "gl" })
        #expect(items.first { $0.name == "query_place_id" }?.value == "ChIJ123")
        let unrelated = try #require(URL(string: "https://www.google.co.jp/search?q=Tower"))
        #expect(ELVRequestLocalization.url(unrelated, language: "en") == unrelated)
    }

    @Test func `markdown link after shared name keeps the name`() throws {
        let text = "【BANANA+香蕉攀岩 (嘉里合集店)】 "
            + "[https://m.dianping.com/shopshare/example](https://m.dianping.com/shopshare/example)"
        let input = try #require(ELVPastedInput.parse(text))
        #expect(input.leadingText == "【BANANA+香蕉攀岩 (嘉里合集店)】")
        #expect(input.urlText == "https://m.dianping.com/shopshare/example")
    }
}
