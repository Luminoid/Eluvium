import Foundation

extension ELVNativeOps {
    static func registerTravelPageOps() {
        register("travel.bookingPage", version: 1) { _, context in
            ELVBookingPage.fields(in: context)
        }
    }
}

/// Venue pages can start as a site-wide social card. Only a detail URL
/// and a venue-specific heading can promote that card to place fields.
private struct ELVBookingPage {
    private let url: URL
    private let context: ELVExtractionContext
    private let brand: String
    private var document: ELVDocument { context.document }

    static func fields(in context: ELVExtractionContext) -> [String: ELVValue]? {
        guard let url = context.url, let host = url.host,
              let brand = ["agoda", "hotels", "hostelworld", "resy", "opentable", "thefork", "expedia", "yelp", "klook"].first(where: {
                  ELVHostMatcher.hostMatchesBrand(host, brand: $0)
              }) else { return nil }
        let page = Self(url: url, context: context, brand: brand)
        let fields = page.fields()
        return fields.isEmpty ? nil : fields
    }

    private func fields() -> [String: ELVValue] {
        var result: [String: ELVValue] = [:]
        let path = url.path
        var hostelID: String?
        var hotelID: String?
        switch brand {
        case "agoda":
            guard let hotel = ELVLodgingURL.agodaHotel(in: url) else { return [:] }
            let property = bootstrapID ?? agodaPhotoID
            if let property, let expected = hotel.id, property != expected { return [:] }
            hotelID = property ?? hotel.id.map(String.init)
            if let hotelID { result["propertyId"] = .text(hotelID) }
            if let heading = document.cssResults["@h1"] ?? capture(Self.heading),
               let stars = Self.capture(Self.hotelRating, in: heading as NSString).flatMap(Double.init) {
                result["hotelStars"] = .number(stars)
            }
            addHotelLocality(to: &result)
        case "hotels":
            guard let hotel = ELVLodgingURL.hotel(in: url) else { return [:] }
            if let slug = ELVLodgingURL.displaySlug(hotel.slug) { result["hotelSlug"] = .text(slug) }
        case "hostelworld":
            guard let property = Self.hostelID(in: path) else {
                if path.contains("/hostels/"), let name = pageName { result["listingTitle"] = .text(name) }
                return result
            }
            if let advertised = document.metas["og:url"], let canonical = ELVURLPolicy.resolve(advertised, relativeTo: url),
               let other = Self.hostelID(in: canonical.path), property != other { return [:] }
            hostelID = property
        default: guard isVenueDetail(path) else { return [:] }
        }
        guard let name = pageName else { return result }
        result["name"] = .text(name)
        if let image = photo(hostelID: hostelID, hotelID: hotelID) { result["image"] = .media(ELVMediaRef(url: image, kind: ELVMediaRef.image)) }
        if let address, let distinct = ELVPlaceNames.distinct(address, from: name), !distinct.localizedCaseInsensitiveContains("from city centre") {
            result["address"] = .text(distinct)
        }
        if let summary { result["summary"] = .text(summary) }
        return result
    }

    private func isVenueDetail(_ path: String) -> Bool {
        switch brand {
        case "resy": ELVRegexCache.matches(#"^/cities/[^/]+/venues/[^/]+/?$"#, in: path)
        case "opentable": path.contains("/r/")
        case "thefork": path.contains("/restaurant/")
        case "expedia": ELVRegexCache.matches(#"\.h[0-9]+(?:[./]|$)"#, in: path)
        case "yelp": path.hasPrefix("/biz/")
        case "klook": ELVRegexCache.matches(#"/activity/[0-9]+(?:-|/?$)"#, in: path)
        default: false
        }
    }

    private static let genericHeadings: Set<String> = [
        "right this way", "access denied", "bot or not?", "just a moment...", "attention required! | cloudflare",
        "pardon our interruption", "verify you are human", "are you a robot?", "security check", "page not found",
        "cookie preferences", "please verify you are a human", "are you human?", "your privacy choices",
        "forbidden", "access to this page has been denied", "just a moment…", "verify you're human", "please verify you are human",
    ]

    private var pageName: String? {
        let heading = document.cssResults["@h1"] ?? capture(Self.heading)
        let bootstrap = brand == "agoda" ? hotelName : nil
        for candidate in [heading, bootstrap, document.metas["og:title"], document.metas["twitter:title"], document.title] {
            guard var name = candidate, name.utf8.count < 1024 else { continue }
            name = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if brand == "agoda" {
                name = Self.hotelRating.stringByReplacingMatches(in: name, range: NSRange(name.startIndex..., in: name), withTemplate: "")
            }
            if brand == "hostelworld", let suffix = name.range(of: " - Online Hostel Bookings", options: .caseInsensitive) {
                name = String(name[..<suffix.lowerBound])
                if let city = name.range(of: ", ", options: .backwards) { name = String(name[..<city.lowerBound]) }
            }
            if brand == "hotels", let suffix = name.range(of: " - Book on Hotels.com", options: .caseInsensitive) {
                name = String(name[..<suffix.lowerBound])
                if let city = name.range(of: " in ", options: [.backwards, .caseInsensitive]) { name = String(name[..<city.lowerBound]) }
            }
            if brand == "resy", name.hasPrefix("Book Your "), name.hasSuffix(" Reservation Now on Resy") {
                name = String(name.dropFirst("Book Your ".count).dropLast(" Reservation Now on Resy".count))
            }
            for separator in [" | ", " - ", " · "] {
                if let tail = name.range(of: separator, options: .backwards),
                   name[tail.upperBound...].lowercased().hasPrefix(brand) {
                    name = String(name[..<tail.lowerBound])
                }
            }
            let lower = name.lowercased()
            guard !ELVLabelResolver.isWeak(name, brand: brand), !lower.hasPrefix(brand + " | "), !lower.hasPrefix(brand + " - "),
                  !lower.hasPrefix(brand + "."), !lower.contains("{{"), !lower.contains("captcha"),
                  !Self.genericHeadings.contains(lower)
            else { continue }
            return name
        }
        return nil
    }

    private var address: String? {
        switch brand {
        case "hostelworld": capture(Self.hostelAddress)
        case "agoda": document.cssResults[ELVDOMRegion.hotelAddress.key] ?? capture(Self.hotelAddress)
        default: nil
        }
    }

    private var summary: String? {
        if brand == "hostelworld", let about = capture(Self.hostelAbout) { return about }
        for key in ["og:description", "description", "twitter:description"] {
            guard let value = document.metas[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
            let lower = value.prefix(128).lowercased()
            guard !lower.hasPrefix("stay in a hostel and meet the real world"), !lower.hasPrefix("discover restaurants to love"),
                  !lower.contains("{{") else { continue }
            return value
        }
        return nil
    }

    private var bootstrapID: String? {
        capture(Self.hotelDesktopID) ?? capture(Self.hotelSearchID) ?? capture(Self.hotelMobileID)
    }

    /// Bind the bootstrap name to its own hotel. A blank search default
    /// or another property's recommendation must not promote a slug.
    private var hotelName: String? {
        guard let id = bootstrapID,
              let raw = capture(Self.hotelCriteria), let criteria = ELVRawJSON.parse(Data(raw.utf8)),
              criteria["hotelId"]?.numberValue == Double(id) else { return nil }
        return criteria["hotelName"]?.stringValue
    }

    private func photo(hostelID: String?, hotelID: String? = nil) -> URL? {
        for key in ["og:image:secure_url", "og:image", "twitter:image"] {
            guard let value = document.metas[key], let image = ELVURLPolicy.resolve(value, relativeTo: url),
                  image.user == nil, image.password == nil else { continue }
            let path = image.path.lowercased()
            guard !["/images/social/", "facebook-preview", "twitter-preview", "logo", "placeholder", "favicon", ".svg"].contains(where: path.contains) else { continue }
            if let hostelID, path.contains("/propertyimages/"), !path.contains("/\(hostelID)/") { continue }
            if let hotelID, path.contains("/hotelimages/"), Self.photoID(image) != hotelID { continue }
            return image
        }
        if let hotelID, let src = document.cssResults[ELVDOMRegion.hotelPhoto.key],
           let image = ELVURLPolicy.resolve(src, relativeTo: url), Self.photoID(image) == hotelID { return image }
        return nil
    }

    /// Only the detail page's primary photo is eligible. An arbitrary
    /// image in the page may belong to a recommendation or another hotel.
    private var agodaPhotoID: String? {
        var photos: [URL] = []
        if let best = ELVJSONLDPlaceNode.best(in: document.jsonLDNodes), best.category == "lodging",
           case let .media(image) = ELVJSONLDPlaceNode.image(from: best.raw, context: context) {
            photos.append(image.url)
        }
        if pageName != nil, let social = photo(hostelID: nil) { photos.append(social) }
        let ids = Set(photos.compactMap(Self.photoID))
        return ids.count == 1 ? ids.first : nil
    }

    private static func photoID(_ photo: URL) -> String? {
        guard let host = photo.host?.lowercased(), ELVRegexCache.matches(#"^pix[0-9]{1,3}\.agoda\.net$"#, in: host),
              photo.user == nil, photo.password == nil else { return nil }
        return capture(hotelPhotoID, in: photo.path as NSString)
    }

    private static func hostelID(in path: String) -> String? {
        let parts = path.split(separator: "/")
        let id: Substring?
        if let index = parts.firstIndex(of: "hosteldetails.php") {
            id = parts.dropFirst(index + 1).last
        } else if let index = parts.firstIndex(of: "hostels"), parts.dropFirst(index + 1).first == "p" {
            id = parts.dropFirst(index + 2).first
        } else {
            return nil
        }
        guard let id, id.utf8.allSatisfy({ (48 ... 57).contains($0) }) else { return nil }
        return String(id)
    }

    /// The hotel's city slug provides a locality, never a street address.
    private func addHotelLocality(to result: inout [String: ELVValue]) {
        var parts = url.deletingPathExtension().lastPathComponent.split(separator: "-").map(String.init)
        guard let code = parts.popLast(), code.count == 2, let country = ELVCountry.code(for: code),
              !parts.isEmpty, parts.allSatisfy({ $0.allSatisfy(\.isLetter) }) else { return }
        var state: String?
        if ["US", "CA"].contains(country), parts.count > 1, parts.last?.count == 2 {
            state = parts.popLast()?.uppercased()
        }
        let city = parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        result["country"] = .text(country)
        result["locality"] = .text([city, state, country].compactMap(\.self).joined(separator: ", "))
    }

    private func capture(_ regex: NSRegularExpression) -> String? {
        guard let html = document.regexText else { return nil }
        return Self.capture(regex, in: html)
    }

    private static func capture(_ regex: NSRegularExpression, in html: NSString) -> String? {
        guard let match = regex.firstMatch(in: html as String, range: NSRange(location: 0, length: html.length)) else { return nil }
        let value = ELVEntityDecoder.decode(html.substring(with: match.range(at: 1))).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return value.isEmpty ? nil : value
    }

    // All captures are bounded to a detail-page element or a named bootstrap block.
    // swiftlint:disable force_try
    private static let heading = try! NSRegularExpression(pattern: #"(?i)<h1\b[^<>]{0,512}>([^<]{1,256})</h1>"#)
    private static let hostelAddress = try! NSRegularExpression(pattern: #"location-snippet-address[^>]{0,128}>[\s\S]{0,2048}?<span class="location-snippet-link"[^>]{0,128}>([^<]{1,512})</span>"#)
    private static let hostelAbout = try! NSRegularExpression(pattern: #"about-description"[^>]{0,128}>\s*<p\b[^>]{0,200}>([^<]{1,4096})"#)
    private static let hotelAddress = try! NSRegularExpression(pattern: #"data-selenium=["']hotel-address["'][^>]{0,200}>([^<]{1,512})<"#)
    private static let hotelPhotoID = try! NSRegularExpression(pattern: #"^/hotelImages/([1-9][0-9]{0,14})/[0-9]+/[^/]+\.(?:jpe?g|webp|png)$"#)
    private static let hotelDesktopID = try! NSRegularExpression(pattern: #"window\.agBootstrap\s*=[^<]{0,2048}?"propertyId"\s*:\s*([1-9][0-9]{0,14})\s*[,}]"#)
    // A desktop page can put the selected hotel in a JavaScript object
    // before the JSON bootstrap. Ignore IDs on the list of nearby hotels.
    private static let hotelSearchID = try! NSRegularExpression(
        pattern: #"searchCriteria\s*:\s*\{[^<]{0,512}?/Hotel/RedirectToSSR"\s*\}\s*,\s*hotelId\s*:\s*([1-9][0-9]{0,14})\s*,\s*checkIn\s*:"#
    )
    private static let hotelMobileID = try! NSRegularExpression(pattern: #""criteria"\s*:\s*\{[^{}]{0,512}?"hotelId"\s*:\s*([1-9][0-9]{0,14})\s*[,}]"#)
    private static let hotelCriteria = try! NSRegularExpression(pattern: #""criteria"\s*:\s*(\{[^{}]{0,2048}\})"#)
    private static let hotelRating = try! NSRegularExpression(pattern: #"(?i)\s*(?:酒店等[级級][为為]|star rating[: ]*)\s*([1-5])\s*(?:星[级級]?)?\s*$"#)
    // swiftlint:enable force_try
}
