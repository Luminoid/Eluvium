import Foundation

/// Both spellings come from the source. Only the comparison is normalized.
public enum ELVPlaceNames {
    /// Returns the trimmed second spelling, or nil for blank and equivalent names.
    public static func distinct(_ candidate: String?, from primary: String?) -> String? {
        guard let candidate = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !candidate.isEmpty else { return nil }
        guard let primary else { return candidate }
        return key(candidate) == key(primary) ? nil : candidate
    }

    private static func key(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// ICU's likely language is a request hint only. A provider may return
    /// the same name in both languages, or no translation at all.
    package static func localLanguage(countryCode: String?) -> String? {
        guard let region = ELVCountry.code(for: countryCode) else { return nil }
        let locale = Locale.Language(identifier: "und-\(region)").maximalIdentifier
        guard let code = locale.split(separator: "-").first, code != "und" else { return nil }
        return code == "zh" ? locale.split(separator: "-").prefix(2).joined(separator: "-") : String(code)
    }

    package static func text(_ field: ELVValue?) -> String? {
        guard case let .text(value) = field else { return nil }
        return value
    }

    /// Prefer a reported country. A two-letter state or province at the end
    /// of an address cannot safely identify a country.
    package static func alternateLanguage(for fields: [String: ELVValue], url: URL) -> String? {
        let country = text(fields["placeCountryCode"]) ?? addressCountry(fields)
        var secondary = localLanguage(countryCode: country)
        if secondary == nil, fields["metaName"] != nil || (fields["geo"] != nil && fields["sharedName"] != nil),
           let locale = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "hl" })?.value,
           locale.utf8.count <= 35, let code = Locale.Language(identifier: locale).languageCode, code.isISOLanguage {
            secondary = code.identifier
        }
        guard let secondary else { return nil }
        let preferred = Locale.Language(identifier: ELVRequestLocalization.language)
        let alternate = Locale.Language(identifier: secondary)
        return preferred.languageCode == alternate.languageCode && preferred.script == alternate.script ? nil : secondary
    }

    /// Only skip the optional request when the share names the language or
    /// uses a distinctive script. Han characters alone can be ambiguous.
    package static func hasLocalSpelling(_ name: String, language: String, url: URL) -> Bool {
        if let hint = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "hl" })?.value,
           hint.caseInsensitiveCompare(language) == .orderedSame { return true }
        switch language {
        case "ja": return name.contains(#/[\p{Hiragana}\p{Katakana}]/#)
        case "ko": return name.contains(#/[\p{Hangul}]/#)
        default: return false
        }
    }

    static func addressCountry(_ fields: [String: ELVValue]) -> String? {
        for key in ["address", "urlLocality", "locality"] {
            guard let address = text(fields[key]) else { continue }
            let parts = address.split(whereSeparator: { $0 == "," || $0 == "，" })
            let tail = parts.last.map { part in
                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                // A card can end in "Japan 100-0001". Strip only a separate
                // postal token for comparison, keeping the displayed address.
                guard let space = trimmed.lastIndex(where: \.isWhitespace),
                      trimmed[trimmed.index(after: space)...].wholeMatch(of: #/[0-9]{3,7}|[0-9]{3,5}-[0-9]{3,4}/#) != nil else { return trimmed }
                return trimmed[..<space].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            for name in [tail, parts.first?.trimmingCharacters(in: .whitespacesAndNewlines)] {
                guard let name, name.count > 2 else { continue }
                if let code = ELVCountry.code(for: name) ?? localizedCountries[name] { return code }
            }
        }
        return nil
    }

    private static let localizedCountries: [String: String] = {
        var countries = [String: String]()
        let locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
        for region in Locale.Region.isoRegions where region.identifier.count == 2 {
            if let name = locale.localizedString(forRegionCode: region.identifier) { countries[name] = region.identifier }
        }
        return countries
    }()

    /// A shared place name can differ from the app-language page heading.
    /// A paste caption, a search query or a user-edited label isn't evidence
    /// of a second spelling.
    static func reconcile(_ result: inout ELVExtractor.FieldResult, brand: String?) {
        let fields = result.values
        let primary = text(fields["metaName"]) ?? text(fields["placeName"]) ?? text(fields["mapKitName"]) ?? text(fields["title"])
        guard let primary else { return }
        for key in ["originalPlaceName", "sharedName"] {
            guard let name = distinct(text(fields[key]), from: primary),
                  !ELVLabelResolver.isWeak(name, brand: brand),
                  distinct(name, from: text(fields["address"])) != nil,
                  distinct(name, from: text(fields["locality"])) != nil,
                  distinct(name, from: text(fields["label"])) != nil else { continue }
            result.values["originalPlaceName"] = .text(name)
            result.provenance["originalPlaceName"] = result.provenance[key]
            return
        }
        result.values["originalPlaceName"] = nil
        result.provenance["originalPlaceName"] = nil
    }
}
