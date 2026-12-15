import Foundation

/// Some providers redirect a stale property link to a different listing
/// while retaining the numeric ID. Check the named part of the share too.
package enum ELVLodgingURL {
    package static func matchesLanding(_ landing: URL, from url: URL) -> Bool {
        if let shared = hotel(in: url) {
            guard let destination = hotel(in: landing), shared.id == destination.id else { return false }
            return shared.slug == nil || shared.slug == destination.slug
        }
        if let shared = agodaHotel(in: url) {
            guard let destination = agodaHotel(in: landing), shared.city == destination.city else { return false }
            if let id = shared.id, let other = destination.id { return id == other }
            return shared.slug == destination.slug
        }
        return true
    }

    static func hotel(in url: URL) -> (id: Substring, slug: Substring?)? {
        guard let host = url.host, ELVHostMatcher.hostMatches(host, pattern: "hotels.com") else { return nil }
        let path = url.path.lowercased().split(separator: "/")
        guard let first = path.first, first.hasPrefix("ho"), path.count <= 2 else { return nil }
        let id = first.dropFirst(2)
        guard isID(id) else { return nil }
        return (id, path.count == 2 ? path[1] : nil)
    }

    /// The slug often contains the hotel's own city, then the same city
    /// again and the country. Clean the display slug only. A redirect
    /// comparison still needs the full city and country to distinguish sites.
    static func displaySlug(_ slug: Substring?) -> String? {
        guard let slug, slug.utf8.count <= 512 else { return nil }
        var words = slug.split(separator: "-")
        guard !words.isEmpty else { return nil }
        for count in (1 ... min(5, words.count)).reversed() where words.count > count + 1 {
            guard ELVCountry.namesCountry(words.suffix(count).joined(separator: " ")) else { continue }
            words.removeLast(count)
            for size in (1 ... min(5, words.count / 2)).reversed() where words.count > 2 * size {
                guard words.suffix(size) == words.dropLast(size).suffix(size) else { continue }
                words.removeLast(size)
                break
            }
            break
        }
        return words.joined(separator: "-")
    }

    static func agodaHotel(in url: URL) -> (slug: Substring, city: Substring, id: Substring?)? {
        guard let host = url.host, ELVHostMatcher.hostMatchesBrand(host, brand: "agoda") else { return nil }
        let path = url.path.lowercased().split(separator: "/").suffix(3)
        guard path.count == 3, path.dropFirst().first == "hotel", let city = path.last, city.hasSuffix(".html"),
              let slug = path.first, !ELVRegexCache.matches(#"^[a-z]{2}(?:-[a-z]{2})?$"#, in: String(slug)) else { return nil }
        if let suffix = slug.lastIndex(of: "-"), slug[suffix...].hasPrefix("-h") {
            let id = slug[suffix...].dropFirst(2)
            if isID(id) { return (slug[..<suffix], city, id) }
        }
        return (slug, city, nil)
    }

    private static func isID(_ value: Substring) -> Bool {
        !value.isEmpty && value.utf8.count <= 20 && value.utf8.allSatisfy { (48 ... 57).contains($0) }
    }
}
