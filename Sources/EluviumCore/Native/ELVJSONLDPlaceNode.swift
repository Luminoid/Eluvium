import Foundation

/// Picks the most relevant place node out of a page's JSON-LD
/// (`jsonld.bestPlaceNode`) and normalizes its fields: a physical place
/// (food / lodging / attraction / shopping) beats an event, then a product / tour. A
/// node whose type maps to no category but that carries coordinates still
/// qualifies, last — AllTrails types its trails "LocalBusiness" (unmapped),
/// and dropping the node lost the trail's exact geo and name, leaving the
/// pin to a state-level forward geocode that once landed a Portola Redwoods
/// trail on a same-named Folsom street.
enum ELVJSONLDPlaceNode {
    struct Node: Equatable {
        var raw: ELVRawJSON
        var category: String?
    }

    static func best(in nodes: [ELVRawJSON]) -> Node? {
        let ranked = nodes.compactMap { node -> (node: ELVRawJSON, category: String?, priority: Int)? in
            let types = types(of: node)
            if let category = category(forTypes: types) {
                let priority = switch category {
                case "food", "lodging", "attraction", "shopping": 0
                case "event": 1
                default: 2
                }
                return (node, category, priority)
            }
            if geo(from: node) != nil || types.contains(where: { ["place", "localbusiness"].contains($0.lowercased()) }) {
                return (node, nil, 3)
            }
            return nil
        }
        guard let best = ranked.min(by: { $0.priority < $1.priority }) else { return nil }
        return Node(raw: best.node, category: best.category)
    }

    // MARK: - Type mapping

    static func types(of node: ELVRawJSON) -> [String] {
        if let single = node["@type"]?.stringValue { return [single] }
        if let array = node["@type"]?.arrayValue { return array.compactMap(\.stringValue) }
        return []
    }

    static func category(forTypes types: [String]) -> String? {
        for raw in types {
            switch raw.lowercased() {
            case "restaurant", "foodestablishment", "cafeorcoffeeshop", "barorpub", "bakery", "fastfoodrestaurant", "winery", "brewery":
                return "food"
            case "hotel", "lodgingbusiness", "resort", "motel", "bedandbreakfast", "hostel", "campground", "apartment", "vacationrental":
                return "lodging"
            case "touristattraction", "museum", "park", "amusementpark", "zoo", "aquarium", "landmarksorhistoricalbuildings", "touristdestination", "placeofworship", "beach", "nationalpark":
                return "attraction"
            case "store", "departmentstore", "shoppingcenter", "grocerystore", "bookstore", "clothingstore", "pharmacy":
                return "shopping"
            case "event", "theaterevent", "musicevent", "festival", "exhibitionevent", "businessevent", "sportsevent":
                return "event"
            // "productgroup" per the Chewy lesson: retailers type multi-variant
            // listings as ProductGroup, and a matcher that only knows Product
            // drops the page's one structured node.
            case "product", "productgroup", "touristtrip", "trip", "offer", "service":
                return "activity"
            default:
                continue
            }
        }
        return nil
    }

    // MARK: - Field extractors (defensive: string-or-number, object-or-array)

    static func countryCode(from node: ELVRawJSON) -> String? {
        let country = node["address"]?["addressCountry"] ?? node["addressCountry"]
        return ELVCountry.code(for: asString(country?["identifier"])) ?? ELVCountry.code(for: asString(country))
    }

    private struct Name {
        let text: String
        let language: String?
    }

    /// JSON-LD strings, language-tagged value objects, and compact language maps.
    /// Keep the two fields on the same node so a nearby venue cannot supply a translation.
    private static func names(_ value: ELVRawJSON?) -> [Name] {
        guard let value else { return [] }
        return (value.arrayValue ?? [value]).prefix(64).flatMap { part -> [Name] in
            if let text = asString(part["@value"] ?? part) {
                return [Name(text: text, language: part["@language"]?.stringValue)]
            }
            guard let entries = part.objectValue, entries.count <= 64 else { return [] }
            return entries.keys.sorted().compactMap { tag in
                guard tag.utf8.count <= 35, let code = Locale.Language(identifier: tag).languageCode, code.isISOLanguage,
                      let text = entries[tag]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
                return Name(text: text, language: tag)
            }
        }
    }

    static func names(from node: ELVRawJSON, countryCode: String?, language: String = ELVRequestLocalization.language) -> (name: String?, original: String?) {
        let primary = names(node["name"])
        let alternatives = names(node["alternateName"])
        let all = primary + alternatives
        guard all.count > 1 else { return (all.first?.text, nil) }

        func matching(_ identifier: String) -> String? {
            let requested = Locale.Language(identifier: identifier)
            var sameScript: String?
            for name in all {
                guard let tag = name.language, tag.utf8.count <= 35 else { continue }
                let offered = Locale.Language(identifier: tag)
                if offered.minimalIdentifier == requested.minimalIdentifier { return name.text }
                if sameScript == nil, offered.languageCode == requested.languageCode, offered.script == requested.script { sameScript = name.text }
            }
            return sameScript
        }

        let local = ELVPlaceNames.localLanguage(countryCode: countryCode).flatMap(matching)
        let name = matching(language) ?? primary.first(where: { $0.language == nil })?.text ?? local ?? all.first?.text
        if let local { return (name, ELVPlaceNames.distinct(local, from: name)) }
        let original = all.first { entry in
            (entry.language == nil || countryCode == nil) && ELVPlaceNames.distinct(entry.text, from: name) != nil
        }
        return (name, original?.text)
    }

    /// A place can publish an ImageObject or a list of URLs and ImageObjects.
    /// Try each with the normal image coercion, including URL resolution and HTTPS upgrade.
    static func image(from node: ELVRawJSON, context: ELVExtractionContext, accepting: (URL) -> Bool = { _ in true }) -> ELVValue? {
        guard let image = node["image"] else { return nil }
        for entry in (image.arrayValue ?? [image]).prefix(32) {
            for raw in [entry.stringValue, entry["contentUrl"]?.stringValue, entry["url"]?.stringValue] {
                if let raw, case let .media(media)? = ELVCoercionEngine.apply(ELVCoercion(kind: "image"), to: .string(raw), context: context),
                   accepting(media.url) {
                    return .media(media)
                }
            }
        }
        return nil
    }

    static func asString(_ value: ELVRawJSON?) -> String? {
        guard let value else { return nil }
        if let string = value.stringValue {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value.numberValue { return ELVNumberFormat.compactString(number) }
        if value.objectValue != nil { return asString(value["name"]) }
        if let array = value.arrayValue { return array.lazy.compactMap { asString($0) }.first }
        return nil
    }

    /// A finite number from a JSON number or a numeric string. `Double(_:)`
    /// accepts "nan", "inf", and hex floats, and page JSON-LD is hostile
    /// input, so anything non-finite is absent rather than a value that
    /// poisons every consumer's arithmetic.
    static func asDouble(_ value: ELVRawJSON?) -> Double? {
        guard let value else { return nil }
        let parsed = value.numberValue ?? value.stringValue.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard let parsed, parsed.isFinite else { return nil }
        return parsed
    }

    /// A formatted address from either a plain string or a schema.org
    /// PostalAddress object. Some sites put the whole address in
    /// `streetAddress` and repeat its pieces in the other keys, so a part
    /// already present is skipped: one equal to a comma-separated piece so
    /// far, or a postal code that already appears as a whole word.
    static func addressString(from value: ELVRawJSON?) -> String? {
        guard let value else { return nil }
        if value.stringValue != nil { return asString(value) }
        guard value.objectValue != nil else { return asString(value) }
        var parts: [String] = []
        for key in ["streetAddress", "addressLocality", "addressRegion", "postalCode", "addressCountry"] {
            guard let part = asString(value[key]) else { continue }
            let pieces = parts.flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
            if pieces.contains(where: { $0.caseInsensitiveCompare(part) == .orderedSame }) { continue }
            if key == "postalCode", parts.contains(where: { containsWord(part, in: $0) }) { continue }
            parts.append(part)
        }
        let joined = parts.joined(separator: ", ")
        return joined.isEmpty ? nil : joined
    }

    /// Whether `word` occurs in `text` with no letter or digit on either
    /// side ("018956" in "018956 Singapore", not in "1018956").
    private static func containsWord(_ word: String, in text: String) -> Bool {
        func isWordCharacter(_ character: Character?) -> Bool {
            guard let character else { return false }
            return character.isLetter || character.isNumber
        }
        var searchStart = text.startIndex
        while let range = text.range(of: word, options: .caseInsensitive, range: searchStart ..< text.endIndex) {
            let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
            let after = range.upperBound < text.endIndex ? text[range.upperBound] : nil
            if !isWordCharacter(before), !isWordCharacter(after) { return true }
            searchStart = range.upperBound
        }
        return false
    }

    /// (latitude, longitude) from a `geo` GeoCoordinates child, or top-level
    /// latitude / longitude. Both must be present, finite, in range, and not
    /// null island: the same gate as the `geo` coercion, so a JSON-LD pin
    /// and a coerced pin are equally trustworthy.
    static func geo(from node: ELVRawJSON) -> (latitude: Double, longitude: Double)? {
        let source = node["geo"] ?? node
        guard let latitude = asDouble(source["latitude"]), let longitude = asDouble(source["longitude"]),
              abs(latitude) <= 90, abs(longitude) <= 180, latitude != 0 || longitude != 0 else { return nil }
        return (latitude, longitude)
    }

    /// A price + ISO currency from `offers` (object or first of an array),
    /// reaching into a nested `priceSpecification`. `lowPrice` rides along
    /// because AggregateOffer ranges (ProductGroup listings) publish it
    /// instead of `price`. The amount runs through the money coercion engine
    /// so minor-unit exponents stay in one place.
    static func money(from node: ELVRawJSON) -> ELVValue? {
        var offers = node["offers"]
        if offers?.objectValue == nil { offers = offers?.arrayValue?.first }
        guard let offers, offers.objectValue != nil else { return nil }
        let spec = offers["priceSpecification"]
        guard let amount = asString(offers["price"]) ?? asString(offers["lowPrice"])
            ?? asString(spec?["price"]) ?? asString(spec?["lowPrice"]),
            let currency = asString(offers["priceCurrency"]) ?? asString(spec?["priceCurrency"]),
            currency.count == 3 else { return nil }
        let coercion = ELVCoercion(kind: "money", currency: currency.uppercased())
        guard case let .money(minor, code)? = ELVCoercionEngine.apply(coercion, to: .string(amount), context: ELVExtractionContext()),
              minor > 0 else { return nil }
        return .money(minorUnits: minor, currencyCode: code)
    }

    /// The product's brand name, from a plain string or a schema.org Brand
    /// object (`asString` already walks `{"name": …}`).
    static func brand(from node: ELVRawJSON) -> String? {
        asString(node["brand"])
    }

    /// The public aggregate rating as a `.rating` leaf on the scale the
    /// page declares: schema.org `bestRating` when plausible (positive, at
    /// most 100), else the schema.org default of 5, with 0 as the lower
    /// bound like the rating coercion's default. A zero, non-finite, or
    /// off-scale value is absent: a public score is never squeezed onto a
    /// scale it was not given on.
    static func rating(from node: ELVRawJSON) -> ELVValue? {
        guard let rating = node["aggregateRating"],
              let value = asDouble(rating["ratingValue"]), value > 0, value.isFinite else { return nil }
        let best = asDouble(rating["bestRating"]).flatMap { $0 > 0 && $0 <= 100 ? $0 : nil } ?? 5
        guard value <= best else { return nil }
        return .rating(value: value, scale: 0 ... best)
    }

    /// A lodging's star class (1...5) from schema.org `starRating`, clamped
    /// in Double space BEFORE the Int conversion: these values come from
    /// arbitrary web-page JSON-LD, and `Int(1e300)` traps where a
    /// post-conversion clamp never runs.
    static func hotelStars(from node: ELVRawJSON) -> Int? {
        guard let star = node["starRating"],
              let value = asDouble(star["ratingValue"]), value > 0, value.isFinite else { return nil }
        let clamped = min(max(value, 1), 5)
        return Int(clamped.rounded())
    }

    /// Duration seconds from a schema.org `duration` / `timeRequired` value
    /// (ISO 8601 "PT2H30M"), through the duration coercion.
    static func durationSeconds(from node: ELVRawJSON) -> Double? {
        guard let raw = asString(node["duration"]) ?? asString(node["timeRequired"]) else { return nil }
        guard case let .duration(seconds)? = ELVCoercionEngine.apply(ELVCoercion(kind: "duration"), to: .string(raw), context: ELVExtractionContext()) else {
            return nil
        }
        return seconds
    }
}
