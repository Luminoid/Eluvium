import Foundation

/// Trail stat extraction from freeform prose (`trail.statsFromText@2`):
/// the clustered / labeled / template parsers ported from TripDays'
/// `TrailInfo`, hardened at the port with URL stripping (a share token like
/// "?sh=7mixyz" otherwise reads as "7 mi") so callers don't each carry that
/// guard. Share text gets the benefit of the doubt; page text is skeptical —
/// AllTrails metas are freeform trail prose these days ("…preserve with 15
/// miles of multi-use trails…" on a 0.9 mi trail), so page stats must arrive
/// as a clustered stats block, a value/label block, or the hyphenated
/// template phrasing. Never a lone distance.
struct ELVTrailStats: Equatable {
    var distance: String? // "1.8 mi"
    var difficulty: String? // "Moderate"
    var duration: String? // "38 min"

    var hasAny: Bool { distance != nil || difficulty != nil || duration != nil }

    /// Best-effort extraction from a pasted share blurb ("Mist Trail ·
    /// Moderate · 3.0 mi · 2 h 30 m"). Embedded URLs are stripped first.
    static func parse(fromText text: String) -> Self? {
        var cleaned = beforeRelatedTrails(strippingURLs(text))
        // A name like "Hard Rock Trail on AllTrails" is not a difficulty.
        // Only remove the title on the brand's own line. Stats may precede
        // that line or sit between the title and the brand.
        if let marker = cleaned.range(of: " on AllTrails", options: .caseInsensitive) {
            let start = cleaned[..<marker.lowerBound].lastIndex(where: \.isNewline).map { cleaned.index(after: $0) } ?? cleaned.startIndex
            let divider = cleaned[start ..< marker.lowerBound].firstIndex(where: { $0 == "·" || $0 == "•" })
            cleaned.removeSubrange(start ..< (divider ?? marker.upperBound))
        }
        let info = Self(
            distance: distance(in: cleaned),
            difficulty: difficulty(in: cleaned),
            duration: duration(in: cleaned)
        )
        return info.hasAny ? info : nil
    }

    /// Skeptical extraction for PAGE-sourced text: the three shapes
    /// complement each other (the cluster window can clip a trailing "…to
    /// complete" phrase; the label-value block keeps its difficulty far away
    /// in the title row), so each fills the others' gaps; the cluster wins
    /// where they overlap.
    static func parseFromPage(_ text: String) -> Self? {
        let cleaned = strippingURLs(text)
        let info = [parseClustered(fromText: cleaned), parseLabeled(fromText: cleaned), parseTemplate(fromText: cleaned)]
            .compactMap(\.self)
            .reduce(nil as Self?) { $0?.merging($1) ?? $1 }
        return (info?.hasAny ?? false) ? info : nil
    }

    /// The receiver's values kept, `other`'s used only to fill nil fields.
    func merging(_ other: Self?) -> Self {
        guard let other else { return self }
        return Self(
            distance: distance ?? other.distance,
            difficulty: difficulty ?? other.difficulty,
            duration: duration ?? other.duration
        )
    }

    /// Scans free-running body text line by line for the rendered description
    /// paragraph. A line counts only when the template yields two or more
    /// fields there: the phrasings are specific to the page's own
    /// description, but a lone hyphenated distance ("a 28-mile scenic
    /// drive") is still just prose. Line-scoped so fields from unrelated
    /// paragraphs can never combine.
    static func parseTemplateLine(fromText text: String) -> Self? {
        for line in text.components(separatedBy: "\n") {
            guard let info = parseTemplate(fromText: strippingURLs(line)) else { continue }
            let fieldCount = [info.distance, info.difficulty, info.duration].compactMap(\.self).count
            if fieldCount >= 2 { return info }
        }
        return nil
    }

    // MARK: - Fixed patterns

    // Every pattern here is a compile-time constant compiled once (the
    // static-pattern rule); the field parsers run several of them per call
    // site per record, and all are case-insensitive.
    // swiftlint:disable force_try
    private static let lengthLineRegex = try! NSRegularExpression(pattern: "^[0-9]+(?:[.,][0-9]+)?\\s*(?:mi(?:les?)?|km|kilomet(?:er|re)s?)$", options: [.caseInsensitive])
    private static let durationLineRegex = try! NSRegularExpression(pattern: "^[0-9][0-9.\\s:–-]*(?:h(?:rs?)?|hours?|m(?:ins?)?|minutes?)(?:\\s*[0-9]+\\s*m(?:ins?)?)?$", options: [.caseInsensitive])
    private static let distanceRegex = try! NSRegularExpression(pattern: #"(?<![0-9.,])([0-9]+(?:[.,][0-9]+)?)\s*(?:-\s*)?(km|kilomet(?:er|re)s?|mi(?:les?)?)\b"#, options: [.caseInsensitive])
    private static let templateDistanceRegex = try! NSRegularExpression(pattern: "([0-9]+(?:\\.[0-9]+)?)-(mile|km|kilomet(?:er|re))\\b", options: [.caseInsensitive])
    private static let difficultyPhraseRegex = try! NSRegularExpression(pattern: "considered an?\\s+(.+?)\\s+route", options: [.caseInsensitive])
    private static let difficultyWordRegex = try! NSRegularExpression(pattern: "\\b(easy|moderately challenging|moderate|hard|difficult|challenging)\\b", options: [.caseInsensitive])
    private static let durationPhraseRegex = try! NSRegularExpression(pattern: "average of\\s+(.+?)\\s+to complete", options: [.caseInsensitive])
    // The score must start the title row, optionally after the difficulty.
    // A review count rules out a length, duration or elevation in the same block.
    private static let reviewScoreRegex = try! NSRegularExpression(
        pattern: #"^[\s·•★]+(?:(?:easy|moderate|moderately challenging|hard|challenging|difficult)[\s·•★]+)?"#
            + #"([0-5](?:[.,][0-9]{1,2})?)\s*★?\s*\(\s*[1-9][0-9]*(?:[.,\p{Zs}][0-9]{3})*(?:\s+reviews?)?\s*\)"#,
        options: [.caseInsensitive]
    )
    private static let sharedScoreRegex = try! NSRegularExpression(
        pattern: #"(?<![0-9.,])([0-5](?:[.,][0-9]{1,2})?)\s*(?:[★⭐]|\(\s*[1-9][0-9.,\p{Zs}]*\s+reviews?\s*\))"#,
        options: [.caseInsensitive]
    )
    private static let sharedScaleRegex = try! NSRegularExpression(pattern: #"(?<![0-9.,])([0-5][.,][0-9]{1,2})\s*/\s*5(?![0-9/])"#)
    private static let relatedTrailsRegex = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:(?:popular )?trails nearby|(?:nearby|related|similar) trails)\b"#,
        options: [.caseInsensitive, .anchorsMatchLines]
    )
    /// Bare duration shapes in fallback order: "2 h 30 m" / "1h"; "45 min";
    /// AllTrails' rendered header "Est. 15m" (the anchor keeps metric
    /// elevation like "22 m gain" out); and the label-value block's hour
    /// range "1.5–2hr" (the required hour unit keeps bare numbers out).
    private static let bareDurationRegexes: [NSRegularExpression] = [
        #"(?<![0-9.,–-])([0-9]+\s*h(?:rs?|ours?)?(?:\s*[0-9]+\s*m(?:ins?|inutes?)?)?)\b"#,
        "\\b([0-9]+\\s*min(?:utes)?)\\b",
        "\\bEst\\.?\\s*([0-9]+\\s*m)\\b",
        "\\b([0-9]+(?:\\.[0-9]+)?(?:\\s*[–-]\\s*[0-9]+(?:\\.[0-9]+)?)?\\s*h(?:rs?|ours?)?)\\b",
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    // swiftlint:enable force_try

    // MARK: - Shapes

    /// The stats block AllTrails renders as value/label line pairs
    /// ("3.9mi\nLength\n518ft\nElevation gain\n1.5–2hr\nEstimated time"),
    /// with the difficulty up in the title row as its own line. The distance
    /// only counts against a "Length" label so elevation ("518ft") can't
    /// bleed in, and difficulty / duration ride along only when that label
    /// hit exists — a free-floating "Hard" line alone is someone else's badge.
    static func parseLabeled(fromText text: String) -> Self? {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        func value(around label: String, matching regex: NSRegularExpression) -> String? {
            // Rendered flex rows may put a value and its label on one line.
            for line in lines where line.hasSuffix(" " + label) {
                let value = String(line.dropLast(label.count)).trimmingCharacters(in: .whitespaces)
                if regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil { return value }
            }
            guard let index = lines.firstIndex(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) else { return nil }
            let neighbors = [index > 0 ? lines[index - 1] : nil, index + 1 < lines.count ? lines[index + 1] : nil]
            return neighbors.compactMap(\.self).first {
                regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
            }
        }
        guard let lengthLine = value(around: "Length", matching: lengthLineRegex),
              let distance = distance(in: lengthLine)
        else { return nil }
        let levelWords: Set = ["easy", "moderate", "moderately challenging", "hard", "difficult", "challenging"]
        return Self(
            distance: distance,
            difficulty: lines.first { levelWords.contains($0.lowercased()) }.map(capitalizedFirst),
            duration: value(around: "Estimated time", matching: durationLineRegex)
        )
    }

    /// The generated-description template phrasing alone ("this 0.9-mile
    /// out-and-back trail…", "considered an easy route", "average of 15 min
    /// to complete"). Nil when no template phrase matched.
    static func parseTemplate(fromText text: String) -> Self? {
        var distance: String?
        if let groups = captures(templateDistanceRegex, in: text), groups.count >= 2 {
            distance = "\(groups[0]) \(groups[1].lowercased().hasPrefix("m") ? "mi" : "km")"
        }
        let info = Self(
            distance: distance,
            difficulty: captures(difficultyPhraseRegex, in: text)?.first.flatMap { $0.isEmpty ? nil : capitalizedFirst($0) },
            duration: captures(durationPhraseRegex, in: text)?.first.flatMap { $0.isEmpty ? nil : $0 }
        )
        return info.hasAny ? info : nil
    }

    /// Cluster extraction for noisy free-running text: a lone "15 mi" there
    /// is usually some OTHER trail's stat (related-trail cards), a search
    /// radius, or area prose, so a distance only counts when a second stat
    /// sits within `window` characters of it — the shape of a rendered stats
    /// block ("Easy · 0.9 mi · Est. 15 min"). The first such cluster wins:
    /// the page's own stats header precedes related cards in DOM order.
    static func parseClustered(fromText text: String, window: Int = 90) -> Self? {
        let nsText = text as NSString
        for match in distanceRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
            guard match.numberOfRanges >= 3 else { continue }
            let start = max(0, match.range.location - window)
            let end = min(nsText.length, match.range.location + match.range.length + window)
            let windowText = nsText.substring(with: NSRange(location: start, length: end - start))
            let difficulty = difficulty(in: windowText)
            let duration = duration(in: windowText)
            guard difficulty != nil || duration != nil else { continue }
            let unit = nsText.substring(with: match.range(at: 2)).lowercased().hasPrefix("k") ? "km" : "mi"
            return Self(
                distance: "\(nsText.substring(with: match.range(at: 1))) \(unit)",
                difficulty: difficulty,
                duration: duration
            )
        }
        return nil
    }

    // MARK: - Page regions

    /// Every page source of trail stats, most trusted first, each with its
    /// provenance tag: the rendered h1 header block, the rendered body
    /// ANCHORED at the page's own name, the body's template prose (line
    /// scoped), then the place's description and the og and plain metas. Unanchored body
    /// text never contributes: a related-trail card's "Hard · 8.2 mi" is a
    /// perfectly shaped cluster for someone else's trail. Anchors are tried
    /// in order (the first h1 is not always the trail title; og:title can
    /// name a different route than the page renders) and the first region
    /// that PARSES wins per source. Regions come from a dom step's
    /// `regions` (`@h1`, `@header`, `@body`); an http document has only the
    /// metas and JSON-LD.
    static func pageSources(in document: ELVDocument, node: ELVRawJSON?) -> [(tag: String, stats: Self?)] {
        let regions = document.cssResults
        let nodeName = ELVJSONLDPlaceNode.asString(node?["name"])
        let anchors = [regions["@h1"], nodeName, document.metas["og:title"] ?? document.title].compactMap { $0.flatMap(nonEmpty) }
        func firstParse(_ candidates: [String]) -> Self? {
            candidates.lazy.map(beforeRelatedTrails).compactMap(parseFromPage).first
        }
        let header = regions["@header"].flatMap(nonEmpty).map { text in anchors.compactMap { regionNear(name: $0, in: text) } + [text] } ?? []
        let body = regions["@body"].flatMap(nonEmpty)
        let anchoredBody = body.map { text in anchors.compactMap { regionNear(name: $0, in: text) } } ?? []
        return [
            ("header", firstParse(header)),
            ("body", firstParse(anchoredBody)),
            ("prose", body.map(beforeRelatedTrails).flatMap(parseTemplateLine(fromText:))),
            ("jsonld", ELVJSONLDPlaceNode.asString(node?["description"]).flatMap { parseTemplateLine(fromText: String($0.prefix(4096))) }),
            ("og", document.metas["og:description"].flatMap(nonEmpty).flatMap(parseFromPage)),
            ("meta", document.metas["description"].flatMap(nonEmpty).flatMap(parseFromPage)),
        ]
    }

    private static func beforeRelatedTrails(_ text: String) -> String {
        guard let match = relatedTrailsRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return text }
        return String(text[..<range.lowerBound])
    }

    /// Shares lack a heading anchor. Require a star, an explicit five-point
    /// scale, or a review count, and stop before other trails.
    static func sharedRating(in text: String) -> Double? {
        let content = beforeRelatedTrails(strippingURLs(text))
        guard let score = captures(sharedScoreRegex, in: content)?.first ?? captures(sharedScaleRegex, in: content)?.first,
              let value = Double(score.replacingOccurrences(of: ",", with: ".")), value > 0, value <= 5 else { return nil }
        return value
    }

    /// Read only the score directly following the rendered trail heading.
    /// Related cards further down the same header can have their own scores.
    static func renderedRating(in document: ELVDocument) -> Double? {
        guard let heading = document.cssResults["@h1"].flatMap(nonEmpty) else { return nil }
        for key in ["@header", "@body"] {
            guard let text = document.cssResults[key], let range = text.range(of: heading) else { continue }
            // The last breadcrumb and the heading can be consecutive copies.
            var row = text[range.upperBound...]
            if let next = row.prefix(heading.count + 12).range(of: heading), row[..<next.lowerBound].allSatisfy(\.isWhitespace) {
                row = row[next.upperBound...]
            }
            guard let score = captures(reviewScoreRegex, in: String(row.prefix(120)))?.first,
                  let value = Double(score.replacingOccurrences(of: ",", with: ".")), value > 0, value <= 5
            else { continue }
            return value
        }
        return nil
    }

    /// The slice of `text` from the first occurrence of `name` (case- and
    /// diacritic-insensitive), at most `span` characters. Nil when absent.
    static func regionNear(name: String, in text: String, span: Int = 800) -> String? {
        guard let name = nonEmpty(name),
              let range = text.range(of: name, options: [.caseInsensitive, .diacriticInsensitive])
        else { return nil }
        let end = text.index(range.lowerBound, offsetBy: span, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[range.lowerBound ..< end])
    }

    private static func nonEmpty(_ string: String) -> String? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Field parsers

    private static func distance(in text: String) -> String? {
        guard let groups = captures(distanceRegex, in: text), groups.count >= 2 else { return nil }
        let unit = groups[1].lowercased().hasPrefix("k") ? "km" : "mi"
        return "\(groups[0]) \(unit)"
    }

    private static func difficulty(in text: String) -> String? {
        if let phrase = captures(difficultyPhraseRegex, in: text)?.first, !phrase.isEmpty {
            return capitalizedFirst(phrase)
        }
        if let word = captures(difficultyWordRegex, in: text)?.first {
            return capitalizedFirst(word)
        }
        return nil
    }

    private static func duration(in text: String) -> String? {
        if let phrase = captures(durationPhraseRegex, in: text)?.first, !phrase.isEmpty {
            return phrase
        }
        for regex in bareDurationRegexes {
            if let bare = captures(regex, in: text)?.first { return bare }
        }
        return nil
    }

    // MARK: - Helpers

    /// Removes URL-shaped tokens so query strings never feed the stat
    /// regexes (the "?sh=7mixyz" share token once read as "7 mi").
    /// Line-preserving: the labeled and template-line parsers read rendered
    /// text line by line, so only the URL tokens go, never the newlines.
    private static func strippingURLs(_ text: String) -> String {
        guard text.range(of: "://") != nil else { return text }
        return text.components(separatedBy: "\n").map { line in
            guard line.range(of: "://") != nil else { return line }
            return line.split(whereSeparator: \.isWhitespace)
                .filter { $0.range(of: "://") == nil }
                .joined(separator: " ")
        }.joined(separator: "\n")
    }

    /// Trimmed capture groups (1...) of the first match.
    private static func captures(_ regex: NSRegularExpression, in text: String) -> [String]? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1 else { return nil }
        return (1 ..< match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]).trimmingCharacters(in: .whitespaces) } ?? ""
        }
    }

    private static func capitalizedFirst(_ string: String) -> String {
        guard let first = string.first else { return string }
        return first.uppercased() + string.dropFirst()
    }
}
