import Foundation

/// Metadata shared by the map page selectors. Photo URLs are optional:
/// generic app artwork and static map previews are common on place shares.
package enum ELVMapPage {
    static func appleFields(in context: ELVExtractionContext) -> [String: ELVValue]? {
        let document = context.document
        var fields: [String: ELVValue] = [:]
        let card = document.json.flatMap { cardID($0) == nil ? nil : $0 }
        if let image = photo(in: context, apple: true, appleCard: card) { fields["image"] = image }
        let sharedAddress = context.url.flatMap { ELVGoogleMapsURL.appleAddress(in: $0.absoluteString) }
        let lines = card?["formattedAddressLines"]?.arrayValue?.prefix(8).compactMap(\.stringValue) ?? []
        let addressLine = lines.isEmpty
            ? card?["formattedAddressLines"]?.stringValue ?? card?["formattedAddress"]?.stringValue ?? ELVJSONLDPlaceNode.addressString(from: card?["address"])
            : lines.joined(separator: ", ")
        let postal = ELVPlaceNames.distinct(addressLine, from: card?["name"]?.stringValue)
        if let postal { fields["address"] = .text(postal) }
        if let country = ELVPlaceNames.addressCountry(fields) {
            fields["placeCountryCode"] = .text(country)
        } else if let postal, postal.contains(","), postal.lowercased().hasSuffix(" china") {
            // The regional card prints the city and country together.
            fields["placeCountryCode"] = .text("CN")
        }
        if let pin = card.flatMap(applePin) { fields["geo"] = .geo(latitude: pin.latitude, longitude: pin.longitude) }
        let address = sharedAddress ?? postal
        if var name = card?["name"]?.stringValue ?? document.metas["og:title"] ?? document.metas["twitter:title"] {
            for suffix in [" on Apple Maps", " - Apple Maps", " | Apple Maps", " · Apple Maps", " - Apple 地图", " - Apple 地圖"] where name.hasSuffix(suffix) {
                name.removeLast(suffix.count)
            }
            if let address, name.hasSuffix(", " + address) { name.removeLast(address.count + 2) }
            if let name = ELVPlaceNames.distinct(name, from: address), ELVPlaceNames.distinct(name, from: postal) != nil,
               !ELVLabelResolver.isWeak(name, brand: "Apple Maps"),
               !["Maps", "Apple 地图", "Apple 地圖", "地图", "地圖"].contains(name) {
                fields["name"] = .text(name)
            }
        }
        return fields.isEmpty ? nil : fields
    }

    /// Keep the share's pin and address for both languages. The request may
    /// contain only an ID from MapKit. Reject a conflicting card before any
    /// selector can use the same venue's Open Graph or JSON-LD metadata.
    package static func prepareAppleCard(in context: inout ELVExtractionContext, requestedURL: URL, originalURL: URL, primaryGeo: ELVValue? = nil) -> Bool {
        context.url = originalURL
        let id = ELVRequestLocalization.applePlaceID(requestedURL)
        var pin = ELVGoogleMapsURL.pinCoordinate(in: originalURL.absoluteString)
        if pin == nil, case let .geo(latitude, longitude) = primaryGeo { pin = (latitude, longitude) }
        if let node = ELVJSONLDPlaceNode.best(in: context.document.jsonLDNodes), let other = ELVJSONLDPlaceNode.geo(from: node.raw) {
            if let pin, ELVPlaceMatcher.distanceMeters(fromLatitude: pin.latitude, longitude: pin.longitude, toLatitude: other.latitude, longitude: other.longitude) > 500 { return false }
            if pin == nil { pin = other }
        }
        guard let html = context.document.html,
              let state = ELVHTMLScanner.jsonIsland(id: "shell-props", in: html)?["initialState"] else { return true }
        var cards = (state["cards"]?.arrayValue ?? []).prefix(12).compactMap { $0["opts"]?["placeRefinement"] }
        if let id, let cached = state["placeCache"]?[id] { cards.append(cached) }
        var foundID = false
        for item in cards {
            let card: ELVRawJSON
            if let raw = item.stringValue {
                guard raw.utf8.count <= 65536, let decoded = ELVRawJSON.parse(Data(raw.utf8)) else { continue }
                card = decoded
            } else {
                card = item
            }
            guard let candidate = cardID(card) else { continue }
            if let id {
                foundID = true
                guard candidate == id else { continue }
            }
            if let pin, let other = applePin(card),
               ELVPlaceMatcher.distanceMeters(fromLatitude: pin.latitude, longitude: pin.longitude, toLatitude: other.latitude, longitude: other.longitude) > 500 { return false }
            if id != nil {
                context.document.json = card
                return true
            }
        }
        return !foundID
    }

    private static func cardID(_ card: ELVRawJSON) -> String? {
        (card["placeId"]?.stringValue ?? card["placeID"]?.stringValue).flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func applePin(_ card: ELVRawJSON) -> (latitude: Double, longitude: Double)? {
        ELVJSONLDPlaceNode.geo(from: card["location"] ?? card["coordinate"] ?? card)
    }

    static func googleFields(in context: ELVExtractionContext, input: [String: String]) -> [String: ELVValue]? {
        let document = context.document
        let metas = document.metas
        let meta = ELVMapsMetaClassifier.classify(
            titles: [input["title"], metas["og:title"], metas["name"], metas["twitter:title"], document.cssResults[ELVDOMRegion.mapHeading.key], document.title],
            descriptions: [input["description"], metas["og:description"], metas["twitter:description"], metas["description"]]
        )
        var fields: [String: ELVValue] = [:]
        if let name = meta.name { fields["name"] = .text(name) }
        if let locality = meta.locality { fields["locality"] = .text(locality) }
        if let type = meta.typeText {
            fields["type"] = .text(type)
            if let category = ELVMapsMetaClassifier.category(forTypeText: type) {
                fields["category"] = .text(category)
            }
        }
        if let rating = meta.rating { fields["rating"] = .rating(value: rating, scale: 0 ... 5) }

        let node = googlePlace(in: document, matching: meta.name, fields: &fields)
        let name = ELVPlaceNames.text(fields["name"])
        // The address button's rendered text can begin with a private-use
        // map pin glyph on a line of its own.
        let button = document.cssResults[ELVDOMRegion.mapAddress.key]?
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{E000}" ... "\u{F8FF}")))
        let addresses = [button, ELVJSONLDPlaceNode.addressString(from: node?["address"]), metas["address"], metas["streetAddress"], meta.address]
        if let address = addresses.lazy.compactMap({ ELVPlaceNames.distinct($0, from: name) }).first {
            fields["address"] = .text(address)
        }
        if fields["placeCountryCode"] == nil, let country = ELVCountry.code(for: metas["addressCountry"]) {
            fields["placeCountryCode"] = .text(country)
        }
        if fields["placeCountryCode"] == nil, let country = ELVPlaceNames.addressCountry(fields) {
            fields["placeCountryCode"] = .text(country)
        }
        fields["image"] = photo(in: context, apple: false, googlePlace: node)
        return fields.isEmpty ? nil : fields
    }

    /// Avoid borrowing another business's details from recommendation cards.
    /// Without a heading, require a single structured place on the page.
    private static func googlePlace(in document: ELVDocument, matching heading: String?, fields: inout [String: ELVValue]) -> ELVRawJSON? {
        let places = document.jsonLDNodes.lazy.compactMap { ELVJSONLDPlaceNode.best(in: [$0]) }
            .filter { $0.category != "event" && $0.category != "activity" }
        if heading == nil, places.prefix(2).count > 1 { return nil }
        for place in places {
            let node = place.raw
            let country = ELVJSONLDPlaceNode.countryCode(from: node)
            let names = ELVJSONLDPlaceNode.names(from: node, countryCode: country)
            guard let name = names.name, !ELVLabelResolver.isGeneric(name, brand: "Google Maps") else { continue }
            if let heading, ELVPlaceNames.distinct(heading, from: name) != nil, ELVPlaceNames.distinct(heading, from: names.original) != nil { continue }
            fields["name"] = .text(name)
            if let original = names.original { fields["originalPlaceName"] = .text(original) }
            if let country { fields["placeCountryCode"] = .text(country) }
            if let city = ELVJSONLDPlaceNode.asString(node["address"]?["addressLocality"]) { fields["locality"] = .text(city) }
            if fields["category"] == nil, let category = place.category { fields["category"] = .text(category) }
            if fields["rating"] == nil { fields["rating"] = ELVJSONLDPlaceNode.rating(from: node) }
            return node
        }
        return nil
    }

    static func photo(in context: ELVExtractionContext, apple: Bool, googlePlace: ELVRawJSON? = nil, appleCard: ELVRawJSON? = nil) -> ELVValue? {
        let keys = ["og:image:secure_url", "og:image", "twitter:image"] + (apple ? [] : ["twitter:image:src", "image"])
        var urls = keys
            .compactMap { context.document.metas[$0] }
            .compactMap { ELVURLPolicy.resolve($0, relativeTo: context.url) }
        if !apple, let src = context.document.cssResults[ELVDOMRegion.mapPhoto.key], let hero = ELVURLPolicy.resolve(src, relativeTo: context.url) {
            urls.insert(hero, at: 0)
        }
        if let appleCard, let image = ELVJSONLDPlaceNode.image(from: appleCard, context: context, accepting: { isPhoto($0, apple: true) }) {
            return image
        }
        if let url = urls.first(where: { isPhoto($0, apple: apple) }) {
            return .media(ELVMediaRef(url: url, kind: ELVMediaRef.image))
        }
        let place = apple ? ELVJSONLDPlaceNode.best(in: context.document.jsonLDNodes)?.raw : googlePlace
        guard let place else { return nil }
        return ELVJSONLDPlaceNode.image(from: place, context: context) { isPhoto($0, apple: apple) }
    }

    private static func isPhoto(_ url: URL, apple: Bool) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
        let path = url.path.lowercased()
        guard !path.isEmpty, !path.hasSuffix(".svg"),
              !["staticmap", "snapshot", "maptile", "appicon", "placeholder", "logo", "favicon"].contains(where: path.contains) else { return false }
        if apple {
            let photoHost = host.hasSuffix(".mzstatic.com") || ELVHostMatcher.hostMatches(host, pattern: "maps.apple.com")
                || ELVHostMatcher.hostMatches(host, pattern: "maps.apple.com.cn")
            let partner = (host.hasSuffix(".yelpcdn.com") && path.contains("/bphoto/")) || host.hasSuffix(".tripadvisor.com")
            return partner || (photoHost && ["photo", "placesource", "placecard", "poiimage"].contains(where: path.contains))
        }
        guard !path.hasPrefix("/a/"), !path.hasPrefix("/a-/") else { return false }
        return host.hasSuffix(".googleusercontent.com") || (host == "streetviewpixels-pa.googleapis.com" && path == "/v1/thumbnail")
    }
}
