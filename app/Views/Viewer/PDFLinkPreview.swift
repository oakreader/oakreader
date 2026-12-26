import AppKit
import PDFKit

/// Where an internal PDF link goes: the reference entry a citation names, the
/// figure or table a "Figure 3" points at, or the passage around any other
/// in-document anchor. `LinkPreviewPanel` shows the target page scrolled to
/// `targetRect`, so the reader can check a citation without losing their place.
struct PDFLinkPreview {
    let title: String
    let targetPage: PDFPage
    /// The entry, caption or line the link names, in page coordinates. The
    /// preview marks it and opens with it at the top, or at the bottom when
    /// `showsAbove` is set.
    let targetRect: CGRect
    /// A figure's caption: the figure is above it, so the preview opens with
    /// the caption low in the window and the figure in view.
    let showsAbove: Bool

    /// Builds the preview for a link annotation, or nil when the link leaves
    /// the document (URLs, other files) or its target cannot be found.
    static func make(for annotation: PDFAnnotation, in document: PDFDocument) -> PDFLinkPreview? {
        guard let sourcePage = annotation.page,
              let destination = internalDestination(of: annotation),
              let targetPage = destination.page,
              document.index(for: targetPage) != NSNotFound else { return nil }

        let linkText = sourcePage.selection(for: annotation.bounds)?.string ?? ""
        let before = precedingText(of: annotation, on: sourcePage)
        var kind = LinkPreviewHeuristics.classify(linkText: linkText, precedingText: before)

        let resolver = TargetRegionResolver(page: targetPage, anchor: destination.point)
        // A bare year ("2013") names no author; the words before it do
        // ("Dolan & Dayan, 2013" with only the year linked).
        let bareYear = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: #"^(?:19|20)\d{2}[a-z]?[,;)]?$"#, options: .regularExpression) != nil
        let searchText = bareYear ? before + " " + linkText : linkText
        let rect: CGRect
        switch kind {
        case .figure, .table:
            rect = resolver.caption(for: kind) ?? resolver.anchorLine()
        case .citation:
            if let entry = resolver.referenceEntryRegion(searchText: searchText, requireReferenceText: false) {
                rect = entry
            } else {
                // No entry where the link points (some publishers link every
                // citation to the first page): show the page, not a "Reference".
                kind = .other
                rect = resolver.anchorLine()
            }
        case .other:
            // An author–year citation split over two lines links "Burak and" on
            // one line: nothing in the text says citation, the target does.
            if linkText.first?.isUppercase == true,
               let entry = resolver.referenceEntryRegion(searchText: searchText, requireReferenceText: true)
            {
                kind = .citation
                rect = entry
            } else {
                rect = resolver.anchorLine()
            }
        }
        guard rect.width > 4, rect.height > 2 else { return nil }

        let pageLabel = targetPage.label ?? "\(document.index(for: targetPage) + 1)"
        return PDFLinkPreview(
            title: title(for: kind, linkText: linkText, pageLabel: pageLabel),
            targetPage: targetPage,
            targetRect: rect,
            showsAbove: kind.isFigure
        )
    }

    /// The in-document destination of a link, if it has one.
    static func internalDestination(of annotation: PDFAnnotation) -> PDFDestination? {
        guard annotation.type == "Link" else { return nil }
        if let goTo = annotation.action as? PDFActionGoTo {
            return goTo.destination
        }
        if annotation.action == nil {
            return annotation.destination
        }
        return nil
    }

    /// The link annotation under `point` (page coordinates) that goes somewhere
    /// inside the document.
    static func internalLink(at point: CGPoint, on page: PDFPage) -> PDFAnnotation? {
        page.annotations.first { annotation in
            annotation.type == "Link"
                && annotation.bounds.insetBy(dx: -1, dy: -1).contains(point)
                && internalDestination(of: annotation) != nil
        }
    }

    // MARK: - Private

    /// Text on the same line just before the link: "Figure" in "Figure 3" when
    /// only the number is linked.
    private static func precedingText(of annotation: PDFAnnotation, on page: PDFPage) -> String {
        let b = annotation.bounds
        let rect = CGRect(x: b.minX - 80, y: b.minY + b.height * 0.25, width: 80, height: b.height * 0.5)
        return page.selection(for: rect)?.string ?? ""
    }

    private static func title(for kind: LinkTargetKind, linkText: String, pageLabel: String) -> String {
        let page = String(localized: "Page \(pageLabel)")
        switch kind {
        case let .figure(n): return String(localized: "Figure \(n)") + " · " + page
        case let .table(n): return String(localized: "Table \(n)") + " · " + page
        case .citation: return String(localized: "Reference") + " · " + page
        case .other:
            let text = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty || text.count > 40 ? page : text + " · " + page
        }
    }
}

// MARK: - Finding the region to show

/// Finds where on the target page the thing a link names sits, so the preview
/// can open there and mark it.
private struct TargetRegionResolver {
    let page: PDFPage
    let box: CGRect
    /// Where the destination lands, nil coordinates where the PDF leaves them
    /// unspecified (a "fit page" destination, or an XYZ with null left/top).
    let anchorX: CGFloat?
    let anchorY: CGFloat?

    init(page: PDFPage, anchor: CGPoint) {
        self.page = page
        box = page.bounds(for: .cropBox)
        // kPDFDestinationUnspecifiedValue is FLT_MAX.
        anchorX = abs(anchor.x) < 100_000 ? anchor.x : nil
        anchorY = abs(anchor.y) < 100_000 ? anchor.y : nil
    }

    /// Top of the target, or the top of the page's content (below any running
    /// header) when the link names no position.
    private var topY: CGFloat {
        min(anchorY ?? box.maxY, box.maxY)
    }

    private var margin: CGFloat {
        box.width * 0.05
    }

    // MARK: Reference entry

    /// The lines of the bibliography entry the link names.
    ///
    /// Most PDFs anchor a citation at its entry. Some (APA journals) only name
    /// the page; the entry is then found by the first author's surname. With
    /// `requireReferenceText`, the lines found must read like a reference.
    func referenceEntryRegion(searchText: String, requireReferenceText: Bool) -> CGRect? {
        var starts: [(top: CGFloat, x: CGFloat?)] = []
        if anchorY != nil {
            starts.append((topY, anchorX))
        }
        if let text = page.string,
           let range = LinkPreviewHeuristics.referenceStart(in: text, linkText: searchText),
           let found = page.selection(for: range)?.bounds(for: page), !found.isEmpty
        {
            starts.append((found.maxY + 2, found.minX))
        }

        for start in starts {
            let lines = lines(below: start.top, in: column(at: start.x, near: start.top))
            let count = LinkPreviewHeuristics.referenceEntryLineCount(lines)
            guard count > 0 else { continue }
            let entry = Array(lines.prefix(count))
            if requireReferenceText || starts.count > 1,
               !LinkPreviewHeuristics.looksLikeReferenceEntry(entry.map(\.text).joined(separator: " "))
            {
                continue
            }
            return bounds(of: entry)
        }
        return nil
    }

    // MARK: Figures and tables

    private var fullWidth: ClosedRange<CGFloat> {
        (box.minX + margin) ... (box.maxX - margin)
    }

    /// The caption a figure or table link names: its label line plus up to
    /// three more lines. Found by its label rather than the anchor, which
    /// plain hyperref puts on the caption, `hypcap` on the top of the float,
    /// and publishers anywhere.
    func caption(for kind: LinkTargetKind) -> CGRect? {
        guard let text = page.string else { return nil }
        let candidates = LinkPreviewHeuristics.captionRanges(in: text, kind: kind)
            .compactMap { range -> CGRect? in
                guard let selection = page.selection(for: range) else { return nil }
                let bounds = selection.bounds(for: page)
                return bounds.isEmpty ? nil : bounds
            }
        guard let label = candidates.first else { return nil }

        let columns = column(at: label.minX, near: label.maxY)
        let lines = lines(below: label.maxY + 1, in: columns, depth: 80)
        guard !lines.isEmpty else { return label }
        var paragraph: [LinkPreviewLine] = [lines[0]]
        for line in lines.dropFirst().prefix(3) {
            let previous = paragraph[paragraph.count - 1]
            if previous.minY - line.maxY > max(3, line.height * 0.5) {
                break
            }
            paragraph.append(line)
        }
        return bounds(of: paragraph).union(label)
    }

    // MARK: Any other target

    /// The line the anchor lands on, or a thin strip there when no text
    /// follows it (a figure with no caption found).
    func anchorLine() -> CGRect {
        let columns = column(at: anchorX, near: topY)
        if let line = lines(below: topY + 2, in: columns, depth: 40).first {
            return bounds(of: [line])
        }
        let top = min(topY, box.maxY)
        return CGRect(x: columns.lowerBound, y: top - 12, width: columns.upperBound - columns.lowerBound, height: 12)
    }

    // MARK: Columns and lines

    /// The column at `x` around height `y`: half the page when nothing crosses
    /// the middle there (a two-column layout), otherwise the full text width.
    /// `spanning` widens it to full when that rectangle already crosses the middle.
    private func column(at x: CGFloat?, near y: CGFloat, spanning: CGRect? = nil) -> ClosedRange<CGFloat> {
        guard let x else { return fullWidth }
        if let spanning, spanning.minX < box.midX - 8, spanning.maxX > box.midX + 8 {
            return fullWidth
        }
        // Above and below: an anchor near the page bottom has few lines under it.
        let probe = CGRect(x: box.midX - 3, y: y - 90, width: 6, height: 180).intersection(box)
        let crossing = page.selection(for: probe)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard crossing.count <= 2 else { return fullWidth }
        return x < box.midX
            ? fullWidth.lowerBound ... (box.midX - 2)
            : (box.midX + 2) ... fullWidth.upperBound
    }

    /// Text lines below `top` within `columns`, top first, with fragments on
    /// one baseline ("6." and the entry beside it) merged into one line.
    private func lines(
        below top: CGFloat,
        in columns: ClosedRange<CGFloat>,
        depth: CGFloat = 160
    ) -> [LinkPreviewLine] {
        let bottom = max(box.minY, top - depth)
        let area = CGRect(
            x: columns.lowerBound - 2,
            y: bottom,
            width: columns.upperBound - columns.lowerBound + 4,
            height: min(top + 4, box.maxY) - bottom
        )
        guard area.height > 2, let selection = page.selection(for: area) else { return [] }

        let fragments = selection.selectionsByLine().compactMap { line -> LinkPreviewLine? in
            guard let text = line.string,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let b = line.bounds(for: page)
            guard !b.isEmpty, b.height < 40, b.maxY <= top + 4 else { return nil }
            return LinkPreviewLine(text: text, minX: b.minX, maxX: b.maxX, minY: b.minY, maxY: b.maxY)
        }
        .sorted { a, b in
            abs(a.minY - b.minY) < 2 ? a.minX < b.minX : a.minY > b.minY
        }

        var merged: [LinkPreviewLine] = []
        for fragment in fragments {
            if var last = merged.last, abs((last.minY + last.maxY) / 2 - (fragment.minY + fragment.maxY) / 2) < min(
                last.height,
                fragment.height
            ) * 0.4 {
                last.text += " " + fragment.text
                last.minX = min(last.minX, fragment.minX)
                last.maxX = max(last.maxX, fragment.maxX)
                last.minY = min(last.minY, fragment.minY)
                last.maxY = max(last.maxY, fragment.maxY)
                merged[merged.count - 1] = last
            } else {
                merged.append(fragment)
            }
        }
        return merged
    }

    private func bounds(of lines: [LinkPreviewLine]) -> CGRect {
        let minX = lines.map(\.minX).min() ?? 0
        let maxX = lines.map(\.maxX).max() ?? 0
        let minY = lines.map(\.minY).min() ?? 0
        let maxY = lines.map(\.maxY).max() ?? 0
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
