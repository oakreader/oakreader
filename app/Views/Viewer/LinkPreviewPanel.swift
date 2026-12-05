import AppKit
import PDFKit

/// Floating peek at an internal link's target, shown while the pointer rests
/// on the link: the target page itself, live, opened at the entry, figure or
/// table the link names, with a bar beside it. The reader can move the
/// pointer onto the panel and scroll the page to read around the target; a
/// click opens that spot in the document. The panel never takes focus, so the
/// document keeps the keyboard.
final class LinkPreviewPanel: NSPanel {
    private static let cornerRadius: CGFloat = 12
    private static let inset: CGFloat = 8

    /// The pointer came onto or left the panel.
    var onPointerEnter: (() -> Void)?
    var onPointerExit: (() -> Void)?

    private let preview: PDFLinkPreview
    private let pageView = LinkPreviewPDFView()
    private let marker = NSView()
    private let pointerTracker = LinkHoverTracker()
    private var scrollObserver: NSObjectProtocol?

    /// - Parameter scale: the document view's zoom, so the preview's text is
    ///   the size the reader is already reading at (within limits).
    init(preview: PDFLinkPreview, document: PDFDocument, scale: CGFloat, anchorScreenRect: NSRect) {
        self.preview = preview
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isOpaque = false
        backgroundColor = .clear
        level = .floating
        hasShadow = true
        isReleasedWhenClosed = false

        let screen = NSScreen.screens.first { $0.frame.intersects(anchorScreenRect) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let pageSize = Self.displayedSize(of: preview.targetPage)
        let width = min(max(pageSize.width * scale, 480), 720, visible.width - 40)
        let height = min((width * 0.62).rounded(), visible.height * 0.6)
        let viewSize = CGSize(width: width.rounded(), height: height)

        configurePageView(document: document, size: viewSize, pageWidth: pageSize.width)
        let content = buildContent(viewSize: viewSize)
        contentView = content
        setContentSize(content.fittingSize)
        content.layoutSubtreeIfNeeded()

        pointerTracker.onEnter = { [weak self] _ in self?.onPointerEnter?() }
        pointerTracker.onExit = { [weak self] in self?.onPointerExit?() }
        content.addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: pointerTracker,
            userInfo: nil
        ))

        position(near: anchorScreenRect, in: visible)
        scrollToTarget()
        animatePopupEntrance(self)
        // PDFView settles its layout once on screen; scroll again after it has.
        DispatchQueue.main.async { [weak self] in self?.scrollToTarget() }
    }

    deinit {
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
        }
    }

    override var canBecomeKey: Bool {
        false
    }
    override var canBecomeMain: Bool {
        false
    }

    /// Whether the pointer is over the panel.
    var containsPointer: Bool {
        isVisible && frame.contains(NSEvent.mouseLocation)
    }

    /// The spot the preview shows at its top, for opening it in the document.
    var visibleDestination: PDFDestination? {
        pageView.currentDestination
    }

    func dismiss() {
        ignoresMouseEvents = true
        onPointerEnter = nil
        onPointerExit = nil
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.08
            self.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            self?.orderOut(nil)
        }
    }

    // MARK: - Content

    private func configurePageView(document: PDFDocument, size: CGSize, pageWidth: CGFloat) {
        pageView.document = document
        pageView.displayMode = .singlePageContinuous
        pageView.displayDirection = .vertical
        pageView.displaysPageBreaks = true
        pageView.pageBreakMargins = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        pageView.pageShadowsEnabled = false
        pageView.autoScales = false
        pageView.backgroundColor = .underPageBackgroundColor
        // Fit the page's width: the panel only ever scrolls up and down.
        pageView.scaleFactor = size.width / max(pageWidth, 1)
        pageView.wantsLayer = true
        pageView.layer?.cornerRadius = OakStyle.Radius.small + 2
        pageView.layer?.masksToBounds = true
        pageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            pageView.widthAnchor.constraint(equalToConstant: size.width),
            pageView.heightAnchor.constraint(equalToConstant: size.height)
        ])
        pageView.setAccessibilityLabel(preview.title)

        marker.wantsLayer = true
        marker.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        marker.layer?.cornerRadius = 1.5
        pageView.addSubview(marker)

        if let clipView = pageView.documentView?.enclosingScrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                self?.updateMarker()
            }
        }
    }

    private func buildContent(viewSize: CGSize) -> NSView {
        let title = NSTextField(labelWithString: preview.title)
        title.font = .systemFont(ofSize: 11, weight: .medium)
        title.textColor = .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        title.widthAnchor.constraint(lessThanOrEqualToConstant: viewSize.width).isActive = true

        let stack = NSStackView(views: [title, pageView])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 7, left: Self.inset, bottom: Self.inset, right: Self.inset)
        return makePopupGlassContainer(content: stack, cornerRadius: Self.cornerRadius)
    }

    /// Opens the page with the target near the top, a little of what comes
    /// before it still showing; a figure's caption near the bottom instead.
    private func scrollToTarget() {
        let page = preview.targetPage
        let box = page.bounds(for: pageView.displayBox)
        let target = preview.targetRect
        var top = target.maxY + 14
        if preview.showsAbove {
            // Caption low in the window, the figure above it in view.
            let visibleHeight = pageView.bounds.height / max(pageView.scaleFactor, 0.01)
            top = max(top, target.minY - 14 + visibleHeight)
        }
        top = min(top, box.maxY)
        pageView.go(to: PDFDestination(page: page, at: CGPoint(x: box.minX, y: top)))
        updateMarker()
    }

    /// A bar in the margin beside the target, so it stands out among the
    /// entries or floats around it.
    private func updateMarker() {
        let rect = pageView.convert(preview.targetRect, from: preview.targetPage)
        let x = max(rect.minX - 7, 2)
        marker.frame = NSRect(x: x, y: rect.minY, width: 3, height: rect.height)
    }

    /// Below the link when it fits, otherwise above, otherwise beside it. Kept
    /// close to the link, so the pointer can cross to the panel in one move.
    private func position(near anchor: NSRect, in visible: NSRect) {
        let size = frame.size
        let gap: CGFloat = 2

        var origin = NSPoint(x: anchor.midX - size.width / 2, y: anchor.minY - gap - size.height)
        if origin.y < visible.minY {
            origin.y = anchor.maxY + gap
        }
        if origin.y + size.height > visible.maxY {
            origin.y = max(visible.minY + 4, visible.maxY - size.height - 4)
            origin.x = anchor.maxX + gap
            if origin.x + size.width > visible.maxX {
                origin.x = anchor.minX - gap - size.width
            }
        }
        origin.x = max(visible.minX + 4, min(origin.x, visible.maxX - size.width - 4))
        setFrameOrigin(origin)
    }

    /// The page's size as shown, after its rotation.
    private static func displayedSize(of page: PDFPage) -> CGSize {
        let box = page.bounds(for: .cropBox)
        return page.rotation % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
    }
}

/// The page view inside the preview. It only scrolls: clicks are handled by
/// the coordinator (they open the spot in the document), and there is no
/// context menu to act on a document that is not in front.
final class LinkPreviewPDFView: PDFView {
    override func menu(for event: NSEvent) -> NSMenu? {
        nil
    }
}

/// Receives mouse-tracking messages for the link preview. A separate
/// responder keeps the tracking off `PDFView`'s own mouse handling, which
/// drives its link cursor and text selection.
final class LinkHoverTracker: NSResponder {
    var onMove: ((NSEvent) -> Void)?
    var onEnter: ((NSEvent) -> Void)?
    var onExit: (() -> Void)?

    override func mouseMoved(with event: NSEvent) {
        onMove?(event)
    }
    override func mouseEntered(with event: NSEvent) {
        onEnter?(event)
    }
    override func mouseExited(with event: NSEvent) {
        onExit?()
    }
}
