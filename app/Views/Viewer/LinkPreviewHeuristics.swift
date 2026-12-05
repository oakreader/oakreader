import Foundation

/// What an internal PDF link points at, read from the words around it.
///
/// A paper's links carry no type: `\cite`, `\ref{fig:x}` and `\ref{sec:y}` all
/// become the same GoTo action. The text the reader sees is what tells them
/// apart ("[12]", "Figure 3", "Table 2"), so that is what this reads.
enum LinkTargetKind: Equatable {
    /// A figure, with the number as printed ("3", "S2", "4.1").
    case figure(String)
    /// A table, with the number as printed.
    case table(String)
    /// A bibliography entry.
    case citation
    /// Anything else: a section, equation, footnote, theorem…
    case other

    var isFigure: Bool {
        if case .figure = self {
            true
        } else {
            false
        }
    }
}

/// One line of text on a page, in PDF page coordinates (y grows upward).
struct LinkPreviewLine: Equatable {
    var text: String
    var minX: CGFloat
    var maxX: CGFloat
    var minY: CGFloat
    var maxY: CGFloat

    var height: CGFloat {
        maxY - minY
    }
    var midY: CGFloat {
        (minY + maxY) / 2
    }
}

/// The text half of the link preview: classifying a link, finding a caption
/// in page text, and deciding where a reference entry ends. It works on
/// strings and line boxes only, with no PDFKit.
enum LinkPreviewHeuristics {
    // MARK: - Classifying the link

    private static let numberPattern = #"[A-Z]?\d+(?:\.\d+)*[a-z]?"#

    /// Words that, right before a number, mean the link is not a citation.
    private static let nonCitationWords: Set<String> = [
        "sec", "section", "sections", "eq", "eqs", "equation", "equations",
        "appendix", "app", "alg", "algorithm", "algorithms", "line", "lines",
        "thm", "theorem", "lemma", "lem", "prop", "proposition", "corollary",
        "cor", "def", "definition", "chapter", "ch", "chap", "step", "example",
        "remark", "listing", "part", "§"
    ]

    /// Classify a link from the text it covers and the text just before it on
    /// the same line. `linkText` is often only "3" with "Figure" left outside
    /// the link, so both are needed.
    static func classify(linkText: String, precedingText: String) -> LinkTargetKind {
        let link = normalize(linkText)
        let before = normalize(precedingText)
        let combined = (before + " " + link).trimmingCharacters(in: .whitespaces)

        // "Figure 3", "Fig. 3a", "Figures 2 and 3", "Table S1" — the label word
        // may sit inside the link or just before it, possibly with other numbers
        // of a list between.
        let labelPattern = "(?i)\\b(fig(?:ure)?s?|tab(?:le)?s?)\\.?\\s*"
            + "(?:\(numberPattern)\\s*(?:,|;|&|and|or|–|-)?\\s*)*"
            + "(\(numberPattern))"
            // Panel letters after the number: "Figure 1B and C", "Fig. 2a–c".
            + "(?:\\s*(?:,|and|&|–|-|to)\\s*[A-Za-z](?![A-Za-z]))*\\)?\\s*$"
        if let match = firstMatch(labelPattern, in: combined),
           match.numberOfRanges >= 3
        {
            let word = substring(combined, match.range(at: 1)).lowercased()
            let number = substring(combined, match.range(at: 2))
            return word.hasPrefix("fig") ? .figure(stripSubfigure(number)) : .table(stripSubfigure(number))
        }

        // A number preceded by "Section", "Eq." etc.
        if let lastWord = lastWord(of: before),
           nonCitationWords.contains(lastWord.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".~"))),
           firstMatch("^\\(?\(numberPattern)\\)?$", in: link) != nil
        {
            return .other
        }
        // An equation link usually reads "(3)".
        if firstMatch(#"^\(\d+(?:\.\d+)*[a-z]?\)$"#, in: link) != nil {
            return .other
        }

        // Citation shapes: "12", "[12]", "12–14", "Smith et al.", "2020", "Smith and Lee, 2020".
        let citationPatterns = [
            #"^\[?\d{1,3}(?:\s*[,–-]\s*\d{1,3})*\]?[,;]?$"#,
            #"(?i)\bet\s+al\b"#,
            #"\b(?:19|20)\d{2}[a-z]?\b"#
        ]
        if citationPatterns.contains(where: { firstMatch($0, in: link) != nil }) {
            return .citation
        }
        return .other
    }

    /// "3a" / "1A" → "3" / "1": captions name the whole figure, not its
    /// panels. A letter before the digits ("S1") is part of the number.
    private static func stripSubfigure(_ number: String) -> String {
        let chars = Array(number)
        guard chars.count > 1, let last = chars.last, last.isLetter,
              chars[chars.count - 2].isNumber else { return number }
        return String(chars.dropLast())
    }

    // MARK: - Finding a reference by name

    private static let nameStopWords: Set<String> = [
        "see", "e.g", "eg", "i.e", "ie", "cf", "and", "et", "al", "also", "the", "in"
    ]

    /// Where the bibliography entry a citation names starts in `pageText`, for
    /// links that only name the page.
    ///
    /// Numbered citations ("12", "[12]") find the entry by its number. Author–
    /// year ones ("Dolan & Dayan, 2013") by a capitalised word at the start of
    /// a line, preferring the entry that carries the cited year. `linkText` may
    /// include the words before the link: APA splits "Dolan & Dayan, 2013" so
    /// that only "2013" is linked.
    static func referenceStart(in pageText: String, linkText: String) -> NSRange? {
        let link = normalize(linkText)
        // Up to three digits: a four-digit number is a year, not an entry number.
        if let number = firstMatch(#"^\[?(\d{1,3})(?:\s*[,–-]\s*\d{1,3})*\]?[,;]?$"#, in: link) {
            let n = substring(link, number.range(at: 1))
            return matches("(?m)^[\\s\\u00a0]*(\\[\(n)\\]|\(n)\\.)(?=\\s)", in: pageText).first?.range(at: 1)
        }

        let names = link
            .split(whereSeparator: { !$0.isLetter && $0 != "-" && $0 != "'" && $0 != "’" })
            .map(String.init)
            .filter { $0.count >= 2 && $0.first?.isUppercase == true && !nameStopWords.contains($0.lowercased()) }
        guard !names.isEmpty else { return nil }
        let year = firstMatch(#"(?:19|20)\d{2}[a-z]?"#, in: link).map { substring(link, $0.range) }
        let text = pageText as NSString

        var fallback: NSRange?
        for name in names {
            let escaped = NSRegularExpression.escapedPattern(for: name)
            let candidates = matches("(?m)^[\\s\\u00a0]*(?:\\[?\\d{1,4}[\\].]?\\s*)?(\(escaped))\\b", in: pageText)
                .map { $0.range(at: 1) }
            guard !candidates.isEmpty else { continue }
            guard let year else { return candidates.first }
            fallback = fallback ?? candidates.first
            // The year must fall within this entry: before the next line that
            // starts with the same name, and within a few lines.
            for (index, range) in candidates.enumerated() {
                let end = index + 1 < candidates.count ? candidates[index + 1].location : text.length
                let length = min(end - range.location, 260)
                if text.substring(with: NSRange(location: range.location, length: length)).contains(year) {
                    return range
                }
            }
        }
        return fallback
    }

    /// Whether text read at a link's target looks like a bibliography entry:
    /// a year plus the commas or periods that separate authors, title, venue.
    static func looksLikeReferenceEntry(_ text: String) -> Bool {
        guard firstMatch(#"\b(?:19|20)\d{2}[a-z]?\b"#, in: text) != nil else { return false }
        let separators = text.filter { $0 == "," || $0 == "." }.count
        return separators >= 3
    }

    // MARK: - Finding a caption

    /// Ranges in `pageText` where the caption for `kind` begins ("Figure 3:",
    /// "Fig. 3.", "TABLE 2"), best candidates first: those starting a line
    /// come before mentions in running text.
    static func captionRanges(in pageText: String, kind: LinkTargetKind) -> [NSRange] {
        let words: String
        let number: String
        switch kind {
        case let .figure(n): words = "Figure|Fig\\.|FIGURE|FIG\\.|Figs?\\."; number = n
        case let .table(n): words = "Table|TABLE|Tab\\."; number = n
        default: return []
        }
        let escaped = NSRegularExpression.escapedPattern(for: number)
        // The number must end there: "Figure 1" must not match "Figure 12".
        let core = "(?:\(words))[\\s\\u00a0]*\(escaped)(?![\\d.]\\d)(?=[\\s\\u00a0:.|—–\\-(]|$)"

        let lineStart = matches("(?m)^[\\s\\u00a0]*(\(core))", in: pageText).map { $0.range(at: 1) }
        let anywhere = matches(core, in: pageText).map(\.range)
        var seen = Set<Int>()
        return (lineStart + anywhere).filter { seen.insert($0.location).inserted }
    }

    // MARK: - Reference entries

    /// How many of `lines` (the first being the line the citation lands on)
    /// belong to that one bibliography entry.
    ///
    /// Three cues end an entry: the next line starts its own number ("[13]",
    /// "13."), it returns to the left edge after continuation lines were
    /// indented (hanging-indent styles), or the gap to it is wider than the
    /// entry's own line spacing.
    static func referenceEntryLineCount(_ lines: [LinkPreviewLine], maxLines: Int = 8) -> Int {
        guard let first = lines.first else { return 0 }
        let numbered = startsNumberedEntry(first.text)
        var count = 1
        var lineGap: CGFloat?
        var hangingIndent: Bool?

        for index in 1 ..< min(lines.count, maxLines) {
            let previous = lines[index - 1]
            let line = lines[index]

            // Moved up: the entry continued into the next column; stop here.
            // Centres, not edges: some PDFs report line boxes taller than the
            // line spacing, so neighbouring boxes overlap.
            if line.midY >= previous.midY - 1 {
                break
            }
            if line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                break
            }
            if numbered, startsNumberedEntry(line.text) {
                break
            }

            if hangingIndent == nil {
                hangingIndent = line.minX > first.minX + 3
            } else if hangingIndent == true, abs(line.minX - first.minX) < 2 {
                break
            }

            let gap = previous.minY - line.maxY
            if let lineGap {
                if gap > lineGap + max(2, first.height * 0.3) {
                    break
                }
            } else {
                // The first gap sets the entry's spacing, unless it is already
                // wider than any line spacing would be.
                if gap > first.height * 0.9 {
                    break
                }
                lineGap = gap
            }
            count += 1
        }
        return count
    }

    /// "[12] …", "12. …", "12 …" at the start of a reference line.
    static func startsNumberedEntry(_ text: String) -> Bool {
        firstMatch(#"^\s*(?:\[\d{1,4}\]|\d{1,4}\.\s)"#, in: text) != nil
    }

    // MARK: - Helpers

    private static func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{00a0}", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func lastWord(of text: String) -> String? {
        text.split(whereSeparator: { $0 == " " || $0 == "~" }).last.map(String.init)
    }

    private static func firstMatch(_ pattern: String, in text: String) -> NSTextCheckingResult? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func matches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func substring(_ text: String, _ range: NSRange) -> String {
        guard let r = Range(range, in: text) else { return "" }
        return String(text[r])
    }
}
