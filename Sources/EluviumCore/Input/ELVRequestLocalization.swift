import Foundation

/// Request language follows the hosting app's selected localization, independent
/// of the device region or the country in which a link was shared.
public enum ELVRequestLocalization {
    /// Scoped to one alternate-language fetch, including URL construction
    /// and parsing. Concurrent runs keep the host app's chosen language.
    @TaskLocal package static var requestedLanguage: String?

    /// The current request's language identifier. Defaults to the app's preferred
    /// localization, then the user's preferred language, then English.
    public static var language: String {
        requestedLanguage ?? Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en"
    }

    /// Returns the request URL for the given language. Links without a supported
    /// localized form pass through unchanged. Keep the original URL for sharing.
    public static func url(_ url: URL, language: String = language) -> URL {
        if let path = tabelogRestaurantPath(url), var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            let locale = Locale.Language(identifier: language)
            let prefix: String
            switch locale.languageCode?.identifier {
            case "ja": prefix = ""
            case "en", "th": prefix = "/" + String(language.prefix(2)).lowercased()
            case "ko": prefix = "/kr"
            case "zh": prefix = locale.script?.identifier == "Hant" ? "/tw" : "/cn"
            default: return url
            }
            components.path = prefix + path
            return components.url ?? url
        }
        guard let host = url.host,
              ELVHostMatcher.hostMatchesBrand(host, brand: "google"),
              url.path.hasPrefix("/maps") || host.hasPrefix("maps.google."),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        // The fetched URL changes; the original share remains available to hosts.
        components.host = host.hasPrefix("maps.google.") ? "maps.google.com" : "www.google.com"
        // Keep escaped plus signs and other provider parameters byte-exact.
        var items = components.percentEncodedQueryItems ?? []
        items.removeAll { $0.name == "hl" || $0.name == "gl" }
        if url.path.hasPrefix("/maps/place/"), googlePlaceID(url) != nil {
            // These identify a sharing session. They do not identify the
            // place and can route a web request back to an app handoff.
            items.removeAll { ["entry", "g_ep", "g_st", "skid"].contains($0.name) }
        }
        guard language.utf8.allSatisfy({ (65 ... 90).contains($0) || (97 ... 122).contains($0) || (48 ... 57).contains($0) || $0 == 45 || $0 == 95 }) else { return url }
        items.append(URLQueryItem(name: "hl", value: language))
        components.percentEncodedQueryItems = items
        return components.url ?? url
    }

    private static func isApplePlacePage(_ url: URL) -> Bool {
        url.scheme == "https" && url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
            && ["maps.apple.com", "maps.apple.com.cn"].contains(url.host?.lowercased())
            && url.path == "/place"
    }

    static func applePlaceID(_ url: URL) -> String? {
        guard isApplePlacePage(url) else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "place-id" }?.value.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Resolve only an identified web card. Shares with a name or pin
    /// already have a guarded lookup and native app links stay offline.
    package static func appleLookupID(_ url: URL) -> String? {
        guard let id = applePlaceID(url), validAppleID(id),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.filter({ $0.name == "place-id" }).count == 1,
              !items.contains(where: { ["q", "name", "address", "ll", "sll", "coordinate", "center"].contains($0.name.lowercased()) }) else { return nil }
        return id
    }

    private static func validAppleID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// A name on a share can be echoed straight back by the page. Ask for
    /// the identified card without the shared spelling to get the provider's
    /// localized name. The original URL still supplies the pin and address.
    package static func applePlacePageURL(_ url: URL, matchedID: String?) -> URL {
        guard isApplePlacePage(url), let id = applePlaceID(url) ?? matchedID,
              validAppleID(id),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let provider = parts.queryItems?.filter { $0.name == "_provider" } ?? []
        parts.queryItems = [URLQueryItem(name: "place-id", value: id)] + provider
        return parts.url ?? url
    }

    /// The regional Maps site serves the same place IDs. A path match on
    /// its own cannot distinguish two different /place links.
    package static func applePlaceLanding(_ final: URL, matches original: URL) -> Bool {
        guard isApplePlacePage(original), isApplePlacePage(final) else { return false }
        if let id = applePlaceID(original) { return applePlaceID(final) == id }
        if let pin = ELVGoogleMapsURL.pinCoordinate(in: original.absoluteString) {
            guard let other = ELVGoogleMapsURL.pinCoordinate(in: final.absoluteString) else { return false }
            return pin == other && ELVGoogleMapsURL.placeLabel(in: original.absoluteString) == ELVGoogleMapsURL.placeLabel(in: final.absoluteString)
        }
        return original.query == final.query
    }

    /// A coordinate-only data block lacks a feature ID. On the rendered
    /// retry it can open an empty pin instead of the named place. Ask for
    /// the name, keeping the original URL for identity and storage.
    package static func googlePlacePageURL(_ url: URL, render: Bool = false) -> URL {
        guard isGoogleMapsPage(url), var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let path = parts.percentEncodedPath.wholeMatch(of: #/(/maps/place/[^/]+/)(?:@[-0-9.,]+z/)?data=!8m2!3d(-?[0-9.]+)!4d(-?[0-9.]+)/?/#),
              googlePlaceID(url) == nil, let name = ELVGoogleMapsURL.placeLabel(in: url.absoluteString),
              let pin = ELVGoogleMapsURL.pinCoordinate(in: url.absoluteString), pin.latitude != 0 || pin.longitude != 0
        else { return url }
        // Use the same web query as a coordinate-less share. Leave out the
        // original query and fragment. A literal plus in the name must not
        // turn into a space on this second pass.
        if render {
            var query = URLComponents()
            query.scheme = "https"
            query.host = "maps.google.com"
            query.path = "/maps"
            query.queryItems = [URLQueryItem(name: "q", value: name)]
            query.percentEncodedQuery = query.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").replacingOccurrences(of: "%20", with: "+")
            return query.url ?? url
        }
        parts.percentEncodedPath = "\(path.1)@\(path.2),\(path.3),17z"
        return parts.url ?? url
    }

    /// A share query often includes the town after the name. A canonical
    /// place URL may only carry the name. Require an exact name match.
    package static func googleShareLocality(_ share: URL, canonical: URL) -> String? {
        guard isGoogleMapsPage(share), isGoogleMapsPage(canonical),
              let query = ELVGoogleMapsURL.placeLabel(in: share.absoluteString),
              let label = ELVGoogleMapsURL.placeLabel(in: canonical.absoluteString) else { return nil }
        let parts = ELVGoogleMapsURL.splitPlaceLabel(query)
        guard ELVPlaceNames.distinct(parts.name, from: ELVGoogleMapsURL.splitPlaceLabel(label).name) == nil else { return nil }
        return parts.locality
    }

    /// A confirmed landing with a feature ID is a better language request
    /// target than the share's less specific coordinates.
    package static func googleIdentifiedLanding(_ landing: URL, matches share: URL) -> Bool {
        googlePlaceID(landing) != nil && googlePlaceLanding(landing, matches: share)
    }

    /// A rendered place page may redirect to a localized slug or a full
    /// feature URL. Refuse search results, empty pins and other places before
    /// accepting their metadata, including photos.
    package static func googlePlaceLanding(_ final: URL, matches original: URL) -> Bool {
        guard isGoogleMapsPage(original), isGoogleMapsPage(final), let host = final.host?.lowercased(),
              !final.path.hasPrefix("/maps/place//"), !final.path.hasPrefix("/maps/dir/") else { return false }
        let pin = ELVGoogleMapsURL.pinCoordinate(in: original.absoluteString)
        let landingPin = ELVGoogleMapsURL.pinCoordinate(in: final.absoluteString)
        if let pin, let landingPin,
           ELVPlaceMatcher.distanceMeters(fromLatitude: pin.latitude, longitude: pin.longitude, toLatitude: landingPin.latitude, longitude: landingPin.longitude) > 500 { return false }
        if let id = googlePlaceID(original) {
            return (original.path == final.path || final.path.hasPrefix("/maps/place/")) && googlePlaceID(final) == id
        }
        guard host == original.host?.lowercased() || ["www.google.com", "google.com", "maps.google.com"].contains(host) else { return false }
        if original.path == final.path {
            if let pin {
                guard let landingPin, pin == landingPin else { return false }
            }
            return original.path.hasPrefix("/maps/place/") || ELVGoogleMapsURL.placeLabel(in: original.absoluteString) == ELVGoogleMapsURL.placeLabel(in: final.absoluteString)
        }
        guard final.path.hasPrefix("/maps/place/"),
              let name = ELVGoogleMapsURL.placeLabel(in: original.absoluteString),
              let candidate = ELVGoogleMapsURL.placeLabel(in: final.absoluteString) else { return false }
        let sameName = ELVPlaceNames.distinct(candidate, from: name) == nil
        // Without a stable ID the place name must still agree. An adjacent
        // venue can occupy the same building or use the same drop-off pin.
        guard sameName else { return false }
        guard let pin, landingPin == nil else { return true }
        guard let target = ELVGoogleMapsURL.viewportCoordinate(in: final.absoluteString) else { return false }
        return ELVPlaceMatcher.distanceMeters(fromLatitude: pin.latitude, longitude: pin.longitude, toLatitude: target.latitude, longitude: target.longitude) <= 500
    }

    private static func isGoogleMapsPage(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased(),
              let match = host.wholeMatch(of: #/(?:(?:www|maps)\.)?google\.(?:com|(?:(?:co|com)\.)?([a-z]{2}))/#) else { return false }
        if let region = match.1, region != "uk", ELVCountry.code(for: String(region)) == nil { return false }
        return url.path == "/maps" || url.path.hasPrefix("/maps/") || (host.hasPrefix("maps.google.") && url.path == "/")
    }

    private static func googlePlaceID(_ url: URL) -> String? {
        if let data = url.path.range(of: "/data=") {
            for token in url.path[data.upperBound...].split(separator: "!").reversed() where token.hasPrefix("1s") {
                let value = token.dropFirst(2)
                if value.wholeMatch(of: #/0x[0-9a-fA-F]+:0x[0-9a-fA-F]+/#) != nil { return "feature:\(value)" }
                if value.wholeMatch(of: #/ChI[A-Za-z0-9_-]+/#) != nil { return "place:\(value)" }
            }
        }
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            guard let value = item.value, !value.isEmpty else { continue }
            switch item.name {
            case "ftid" where value.wholeMatch(of: #/0x[0-9a-fA-F]+:0x[0-9a-fA-F]+/#) != nil: return "feature:\(value)"
            case "query_place_id", "place_id":
                if value.wholeMatch(of: #/[A-Za-z0-9_-]{6,256}/#) != nil { return "place:\(value)" }
            case "cid" where value.wholeMatch(of: #/[0-9]{1,20}/#) != nil: return "cid:\(value)"
            default: continue
            }
        }
        return nil
    }

    /// The published language variants differ only in their first segment.
    /// Match detail pages narrowly so searches, reviews and other paths are untouched.
    package static func tabelogRestaurantPath(_ url: URL) -> String? {
        guard let host = url.host?.lowercased(), ["tabelog.com", "s.tabelog.com", "www.tabelog.com"].contains(host),
              let match = url.path.wholeMatch(of: #//(?:en/|cn/|tw/|kr/|th/)?([a-z-]+/A[0-9]{4}/A[0-9]{6}/[0-9]{8})/?/#)
        else { return nil }
        return "/" + match.1 + "/"
    }
}
