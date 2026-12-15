import Foundation
import Testing
@testable import EluviumCore

@Suite("Travel share regressions")
struct ELVTravelRegressionTests {
    @Test func `Tabelog language paths apply only to restaurant details and preserve escaped parameters`() throws {
        let path = "/tokyo/A1301/A130101/13002251/"
        let link = try #require(URL(string: "https://tabelog.com/en" + path + "?q=C%2B%2B#menu"))
        for (language, prefix) in ["ja": "", "en-US": "/en", "zh-Hans": "/cn", "zh-TW": "/tw", "ko": "/kr", "th": "/th"] {
            let localized = ELVRequestLocalization.url(link, language: language)
            #expect(localized.absoluteString == "https://tabelog.com" + prefix + path + "?q=C%2B%2B#menu")
        }
        for url in ["https://tabelog.com/tokyo/A1301/", "https://tabelog.com" + path + "dtlrvwlst/", "https://not-tabelog.com" + path] {
            let other = try #require(URL(string: url))
            #expect(ELVRequestLocalization.url(other, language: "en") == other)
        }
    }

    @Test func `encoded plus signs survive localization and form query decoding`() throws {
        let link = try #require(URL(string: "https://maps.google.co.jp/?q=C%2B%2B+Cafe&hl=ja"))
        let rewritten = ELVRequestLocalization.url(link, language: "en")
        #expect(ELVGoogleMapsURL.placeLabel(in: rewritten.absoluteString) == "C++ Cafe")
        #expect(ELVGoogleMapsURL.placeLabel(in: "maps://?q=C%2B%2B+Cafe") == "C++ Cafe")
        #expect(ELVGoogleMapsURL.placeLabel(in: "https://maps.apple.com/place?name=One+Two") == "One+Two")
    }

    @Test func `Apple search centers and addresses are not place identities`() {
        let link = "https://maps.apple.com/?q=123+Main+St&address=123%20Main%20St&sll=35.1,139.2"
        #expect(ELVGoogleMapsURL.placeLabel(in: link) == nil)
        #expect(ELVGoogleMapsURL.appleAddress(in: link) == "123 Main St")
        #expect(ELVGoogleMapsURL.pinCoordinate(in: link) == nil)
        #expect(ELVGoogleMapsURL.viewportCoordinate(in: link)?.latitude == 35.1)
    }

    @Test func `names compare by case width and whitespace without dropping accents`() {
        #expect(ELVPlaceNames.distinct("   ＡBC  Bar  ", from: "abc bar") == nil)
        #expect(ELVPlaceNames.distinct("Café", from: "Cafe") == "Café")
        #expect(ELVPlaceNames.distinct("東京タワー", from: "Tokyo Tower") == "東京タワー")
    }

    @Test func `Map providers never use an icon or a map preview as a photo`() {
        for image in [
            "https://maps.apple.com/snapshot?size=600", "https://is1-ssl.mzstatic.com/image/thumb/AppIcon/photo.png",
            "https://maps.googleapis.com/maps/api/staticmap?size=100", "https://lh3.googleusercontent.com.evil.example/p/42",
            "https://streetviewpixels-pa.googleapis.com/logo", "https://www.google.com/images/branding/googlelogo.png",
        ] {
            let context = ELVExtractionContext(document: ELVDocument(metas: ["og:image": image]))
            #expect(ELVMapPage.photo(in: context, apple: true) == nil)
            #expect(ELVMapPage.photo(in: context, apple: false) == nil)
        }
    }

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

    @Test func `Regional map redirects retain the exact place identity`() throws {
        let place = try #require(URL(string: "https://maps.apple.com/place?place-id=I123&name=A%2BB&coordinate=35.5,139"))
        let request = ELVRequestLocalization.applePlacePageURL(place, matchedID: "I999")
        #expect(request.absoluteString == "https://maps.apple.com/place?place-id=I123")
        let base = "https://maps.apple.com.cn/place?place-id="
        let regional = try #require(URL(string: base + "I123"))
        #expect(ELVRequestLocalization.applePlaceLanding(regional, matches: request))
        for link in [base + "I124", "https://maps.apple.com.example.org/place?place-id=I123", "https://maps.apple.com/search?place-id=I123"] {
            let other = try #require(URL(string: link))
            #expect(!ELVRequestLocalization.applePlaceLanding(other, matches: request))
        }
        let named = try #require(URL(string: "https://maps.apple.com/place?name=A%2BB&coordinate=35.5,139"))
        #expect(ELVRequestLocalization.applePlacePageURL(named, matchedID: "I123") == request)
        #expect(ELVRequestLocalization.applePlacePageURL(named, matchedID: nil) == named)
        let share = try #require(URL(string: "https://www.google.com/maps/place/Tower/data=!1s0x12:0x34?entry=tts&g_ep=old&skid=123&query=A%2BB"))
        let localized = ELVRequestLocalization.url(share, language: "en")
        #expect(localized.query == "query=A%2BB&hl=en")
        let translated = try #require(URL(string: "https://www.google.co.jp/maps/place/タワー/data=!1s0x12:0x34"))
        #expect(ELVRequestLocalization.googlePlaceLanding(translated, matches: share))
    }

    @Test func `a named coordinate-only Google retry uses the actual pin and preserves URL escapes`() throws {
        let base = "https://www.google.com/maps/place/C%2B%2B+Cafe/"
        let original = try #require(URL(string: base + "@35.1,139.2,14z/data=!8m2!3d35.6586!4d139.7454?hl=en&q=C%2B%2B"))
        let retry = ELVRequestLocalization.googlePlacePageURL(original)
        #expect(retry.absoluteString == base + "@35.6586,139.7454,17z?hl=en&q=C%2B%2B")
        let rendered = ELVRequestLocalization.googlePlacePageURL(original, render: true)
        #expect(rendered.absoluteString == "https://maps.google.com/maps?q=C%2B%2B+Cafe")
        #expect(ELVGoogleMapsURL.placeLabel(in: rendered.absoluteString) == "C++ Cafe")
        #expect(!ELVRequestLocalization.googlePlaceLanding(rendered, matches: original))
        #expect(ELVRequestLocalization.googlePlaceLanding(retry, matches: original))
        #expect(ELVGoogleMapsURL.placeLabel(in: retry.absoluteString) == "C++ Cafe")
        for input in [
            original.absoluteString + "&query_place_id=ChIJ123",
            base + "data=!4m5!1s0x12:0x34!8m2!3d35.6586!4d139.7454",
            base + "data=!8m2!3d999!4d139.7454",
            base + "data=!8m2!3d0!4d0",
            "https://www.google.com.evil.example/maps/place/Cafe/data=!8m2!3d35.6586!4d139.7454",
        ] {
            let url = try #require(URL(string: input))
            #expect(ELVRequestLocalization.googlePlacePageURL(url) == url)
            #expect(ELVRequestLocalization.googlePlacePageURL(url, render: true) == url)
        }
    }

    @Test func `a dropped Google place slug does not promote a viewport or unrelated metadata`() throws {
        let base = "https://www.google.com/maps/place/"
        let original = try #require(URL(string: base + "Golden+Gate+Bridge/@37.8199,-122.4782,17z/data=!8m2!3d37.8199!4d-122.4782"))
        let empty = base + "/@37.8199,-122.4782,17z/data=!3m1!4b1"
        #expect(ELVGoogleMapsURL.placeLabel(in: empty) == nil)
        for url in [
            empty, base + "Another+Venue/data=!8m2!3d37.8199!4d-122.4782",
            base + "Golden+Gate+Bridge/data=!8m2!3d24.48!4d118.1",
            "https://www.google.com/maps/search/Golden+Gate+Bridge", "https://127.0.0.1" + original.path,
            "https://google.com.evil.example" + original.path, "https://www.google.com:8080" + original.path,
            "https://user@www.google.com" + original.path,
        ] {
            let landing = try #require(URL(string: url))
            #expect(!ELVRequestLocalization.googlePlaceLanding(landing, matches: original))
        }
        let withID = try #require(URL(string: base + "Golden+Gate+Bridge/data=!1s0x12:0x34"))
        let same = try #require(URL(string: base + "金门大桥/data=!1s0x12:0x34"))
        let other = try #require(URL(string: base + "Golden+Gate+Bridge/data=!1s0x12:0x56"))
        #expect(ELVRequestLocalization.googlePlaceLanding(same, matches: withID))
        #expect(!ELVRequestLocalization.googlePlaceLanding(other, matches: withID))
    }

    @Test func `Google redirects cannot substitute a pin or use an ambiguous token to change the place`() throws {
        let base = "https://www.google.com/maps"
        for (first, second) in [
            ("?q=35,139", "?q=30,110"),
            ("?q=35,139", "?hl=en"),
            ("/place/A?cid=", "/place/B?cid="),
            ("/place/A?cid=unknown", "/place/B?cid=unknown"),
            ("/place/A?cid=123456", "/place/B?place_id=123456"),
            ("/place/A/data=!1sfoo!1s0x1:0x2", "/place/B/data=!1sfoo!1s0x1:0x3"),
        ] {
            let original = try #require(URL(string: base + first))
            let landing = try #require(URL(string: base + second))
            #expect(!ELVRequestLocalization.googlePlaceLanding(landing, matches: original))
        }
        let original = try #require(URL(string: base + "/place/A?cid=1234"))
        let other = try #require(URL(string: "https://www.google.evil/maps/place/A?cid=1234"))
        #expect(!ELVRequestLocalization.googlePlaceLanding(other, matches: original))
    }

    @Test func `markdown link after shared name keeps the name`() throws {
        let text = "【BANANA+香蕉攀岩 (嘉里合集店)】 "
            + "[https://m.dianping.com/shopshare/example](https://m.dianping.com/shopshare/example)"
        let input = try #require(ELVPastedInput.parse(text))
        #expect(input.leadingText == "【BANANA+香蕉攀岩 (嘉里合集店)】")
        #expect(input.urlText == "https://m.dianping.com/shopshare/example")
    }
}
