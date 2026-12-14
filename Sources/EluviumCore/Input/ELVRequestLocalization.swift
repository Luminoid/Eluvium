import Foundation

/// Request language follows the hosting app's selected localization, independent
/// of the device region or the country in which a link was shared.
public enum ELVRequestLocalization {
    public static var language: String {
        Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en"
    }

    public static func url(_ url: URL, language: String = language) -> URL {
        guard let host = url.host,
              ELVHostMatcher.hostMatchesBrand(host, brand: "google"),
              url.path.hasPrefix("/maps") || host.hasPrefix("maps.google."),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        // The fetched URL changes; the original share remains available to hosts.
        components.host = host.hasPrefix("maps.google.") ? "maps.google.com" : "www.google.com"
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "hl" || $0.name == "gl" }
        items.append(URLQueryItem(name: "hl", value: language))
        components.queryItems = items
        return components.url ?? url
    }
}
