import Foundation
import PDFKit
import AppKit
import Combine

class PDFViewCoordinator: NSObject, PDFViewDelegate {
    var viewModel: DocumentViewModel
    weak var pdfView: PDFView?
    var isAutoScaling = false
    /// The last `state.fitWidthRequest` this view applied.
    var appliedFitWidthRequest = 0
    /// Last citation-highlight sequence we scrolled to, so a citation recentres the view
    /// only once (not on every subsequent `updateNSView`).
    var lastScrolledCitationSeq = 0
    /// The search match last put on screen, so `updateNSView` acts only when the
    /// match changes — and can take it off again when the search is cleared.
    var shownSearchSelection: PDFSelection?
    private var pageChangeObserver: Any?
    private var scaleChangeObserver: Any?
    private var annotationHitObserver: Any?
    private var scrollBoundsObserver: Any?

    // Annotation interaction
    private var mouseMonitor: Any?
    private var rightClickMonitor: Any?
    private var keyMonitor: Any?
    private var scrollMonitor: Any?
    private var dragStart: NSPoint?

    // Text selection popup
    private var selectionPopup: TextSelectionPopupPanel?
    private var selectionChangeObserver: Any?
    private var goToPageObserver: Any?
    private var pendingPopupWork: DispatchWorkItem?

    // Annotation-edit popup — Shneiderman direct-manipulation entry for the
    // re-edit lifecycle. Click an existing annotation → popup appears anchored
    // to its bounds. Right-click context menu remains as the parallel modeless
    // alternative; both call into the same AnnotationViewModel mutations.
    private var annotationEditPopup: AnnotationEditPopupPanel?

    // Selection-instrument keyboard observers (⌃⌘H / U / C / T / K).
    // Scoped to this tab's viewModel via notification.object so cross-tab
    // shortcuts don't fire on the wrong document.
    private var selectionInstrumentObservers: [Any] = []

    // Link preview — resting the pointer on an internal link (a citation,
    // "Figure 3") peeks at its target without jumping there.
    private var linkHoverTracker: LinkHoverTracker?
    private var linkTrackingArea: NSTrackingArea?
    private weak var hoveredLink: PDFAnnotation?
    private var pendingLinkPreview: DispatchWorkItem?
    private var linkPreviewPanel: LinkPreviewPanel?
    /// Closing the preview once the pointer has left both link and panel,
    /// after a moment to cross from one to the other.
    private var pendingLinkPreviewHide: DispatchWorkItem?
    /// When a preview last went away, so moving straight on to the next link
    /// ("[3, 5]") shows its preview without the full hover delay.
    private var lastLinkPreviewHidden: Date = .distantPast

    init(viewModel: DocumentViewModel) {
        self.viewModel = viewModel
        super.init()
    }

    func setupObservers(for pdfView: PDFView) {
        removeObservers()

        let center = NotificationCenter.default

        pageChangeObserver = center.addObserver(
            forName: .PDFViewPageChanged,
            object: pdfView,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let pdfView = notification.object as? PDFView,
                  let currentPage = pdfView.currentPage,
                  let doc = pdfView.document else { return }
            let index = doc.index(for: currentPage)
            if self.viewModel.state.currentPageIndex != index {
                self.viewModel.state.currentPageIndex = index
            }
        }

        scaleChangeObserver = center.addObserver(
            forName: .PDFViewScaleChanged,
            object: pdfView,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let pdfView = notification.object as? PDFView else { return }
            let newZoom = pdfView.scaleFactor
            if abs(self.viewModel.state.zoomLevel - newZoom) > 0.001 {
                self.viewModel.state.zoomLevel = newZoom
            }
        }

        annotationHitObserver = center.addObserver(
            forName: .PDFViewAnnotationHit,
            object: pdfView,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let annotation = notification.userInfo?["PDFAnnotationHit"] as? PDFAnnotation else { return }
            self.viewModel.state.selectedAnnotation = annotation

            // Direct-manipulation entry: clicking an annotation pops the edit
            // panel. Skip widgets (form fields, handled separately) and skip
            // when the user is actively marking up with a tool — they want
            // to continue creating, not re-edit.
            guard annotation.type != "Widget" else { return }
            let mode = self.viewModel.state.editorMode
            let tool = self.viewModel.annotation.currentTool
            if mode == .annotate && tool != .none { return }

            self.presentAnnotationEditPopup(for: annotation)
        }

        selectionChangeObserver = center.addObserver(
            forName: .PDFViewSelectionChanged,
            object: pdfView,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let pdfView = notification.object as? PDFView else { return }
            self.updateSelectionState(pdfView: pdfView)
        }

        // Every scroll, by wheel, keyboard or a jump, moves the clip view's
        // bounds. Page-change notifications alone would miss scrolling within a page.
        if let clipView = pdfView.documentView?.enclosingScrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            scrollBoundsObserver = center.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self, weak pdfView] _ in
                // Content moved under the pointer: the hovered link is stale.
                self?.hideLinkPreview(forgetHoveredLink: true)
                guard let self, let pdfView,
                      let position = Self.readingPosition(in: pdfView) else { return }
                self.viewModel.recordReadingPosition(position)
            }
        }

        setupMouseMonitor(for: pdfView)
        setupRightClickMonitor(for: pdfView)
        setupKeyMonitor()
        setupScrollMonitor(for: pdfView)
        setupSelectionInstrumentObservers()
        setupGoToPageObserver()
        setupLinkHoverTracking(for: pdfView)
    }

    /// Go ▸ Go to Page… fires a DocumentAction, which the view model turns into
    /// this notification so the sheet is presented by the coordinator that owns
    /// the window — the same sheet the context menu opens.
    private func setupGoToPageObserver() {
        goToPageObserver.map(NotificationCenter.default.removeObserver)
        goToPageObserver = NotificationCenter.default.addObserver(
            forName: .pdfGoToPagePrompt, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, (note.object as AnyObject) === self.viewModel else { return }
            self.menuGoToPage()
        }
    }

    /// Listen for selection-anchored "instrument" notifications (highlight /
    /// underline / attach-to-chat / translate / ask-AI). The popup bypasses
    /// these because it already holds the PDFSelection; the keyboard path
    /// (MainMenuBuilder shortcuts) and the toolbar's quick-actions enter here.
    /// Both end up calling the same downstream code as the popup so all three
    /// handles converge — Beaudouin-Lafon polymorphism over one instrument.
    private func setupSelectionInstrumentObservers() {
        removeSelectionInstrumentObservers()
        let center = NotificationCenter.default

        func observe(_ name: Notification.Name, _ handler: @escaping (PDFSelection) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self,
                      (note.object as AnyObject) === self.viewModel,
                      let pdfView = self.pdfView,
                      let selection = pdfView.currentSelection,
                      let text = selection.string,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                handler(selection)
                pdfView.clearSelection()
                self.dismissSelectionPopup()
            }
            selectionInstrumentObservers.append(token)
        }

        observe(.selectionApplyHighlight) { [weak self] sel in
            self?.viewModel.annotation.addHighlight(for: sel)
        }
        observe(.selectionApplyUnderline) { [weak self] sel in
            self?.viewModel.annotation.addUnderline(for: sel)
        }
        observe(.selectionAttachToChat) { [weak self] sel in
            guard let self, let text = sel.string else { return }
            self.viewModel.chat.addTextAttachment(text, pageIndex: self.viewModel.state.currentPageIndex)
            self.viewModel.state.rightPanelMode = .aiChat
        }
        observe(.selectionTranslate) { [weak self] sel in
            guard let self, let text = sel.string else { return }
            self.viewModel.translation.setSourceText(text)
            self.viewModel.state.rightPanelMode = .translation
        }
        observe(.selectionAskAI) { [weak self] sel in
            guard let self, let text = sel.string else { return }
            self.viewModel.chat.addTextAttachment(text, pageIndex: self.viewModel.state.currentPageIndex)
            self.viewModel.state.rightPanelMode = .aiChat
            // Caller (ChatViewModel/View) can pre-fill a canned prompt — for
            // now we just stage the attachment and open Chat; the prompt-template
            // system is a separate task.
        }

        // Open the note in the right-panel Notes stream (fired after the selection
        // popup creates a note, or by a click on a note marker).
        let noteToken = center.addObserver(forName: .openNoteEditor, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  (note.object as AnyObject) === self.viewModel,
                  let id = note.userInfo?["id"] as? String else { return }
            self.openNoteInPanel(markupId: id)
        }
        selectionInstrumentObservers.append(noteToken)

    }

    // MARK: - Note → right-panel Notes stream

    /// Route note capture/editing to the right-panel Notes stream (the single,
    /// flomo-style surface). A freshly-created note (empty comment) starts an
    /// anchored compose; an existing note scrolls to + flashes its card.
    private func openNoteInPanel(markupId: String) {
        dismissSelectionPopup()
        viewModel.state.rightPanelMode = .comments
        let comment = viewModel.markupOverlay.markup(withId: markupId)?.markup.comment
        if (comment?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) {
            viewModel.comments.focusCard(id: markupId)
        } else {
            Task { await viewModel.comments.startNote(forAnnotationId: markupId) }
        }
    }

    /// Left-click on a note marker/highlight opens it in the Notes panel. Returns true if handled.
    private func handleOverlayNoteClick(at locationInPDFView: NSPoint) -> Bool {
        guard let pdfView,
              let page = pdfView.page(for: locationInPDFView, nearest: false),
              let doc = pdfView.document else { return false }
        // Ignore if the user is actively selecting text.
        if let s = pdfView.currentSelection?.string,
           !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        let pagePoint = pdfView.convert(locationInPDFView, to: page)
        let pageIndex = doc.index(for: page)
        guard let markup = viewModel.markupOverlay.markup(at: pagePoint, pageIndex: pageIndex),
              markup.isNote else { return false }
        openNoteInPanel(markupId: markup.id)
        return true
    }

    private func removeSelectionInstrumentObservers() {
        let center = NotificationCenter.default
        for token in selectionInstrumentObservers {
            center.removeObserver(token)
        }
        selectionInstrumentObservers.removeAll()
    }

    /// Install or remove global event monitors when the tab becomes active/inactive.
    /// Called from `updateNSView` in response to SwiftUI state changes.
    func setActive(_ active: Bool) {
        guard let pdfView else { return }
        if active {
            // Only install if not already present
            if mouseMonitor == nil { setupMouseMonitor(for: pdfView) }
            if rightClickMonitor == nil { setupRightClickMonitor(for: pdfView) }
            if keyMonitor == nil { setupKeyMonitor() }
            if scrollMonitor == nil { setupScrollMonitor(for: pdfView) }
            if linkTrackingArea == nil { setupLinkHoverTracking(for: pdfView) }
        } else {
            removeMouseMonitor()
            removeRightClickMonitor()
            removeKeyMonitor()
            removeScrollMonitor()
            removeLinkHoverTracking()
            dismissSelectionPopup()
            dismissAnnotationEditPopup()
        }
    }

    // MARK: - Mouse Monitor for Annotation Tools

    private func setupMouseMonitor(for pdfView: PDFView) {
        removeMouseMonitor()

        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self,
                  let pdfView = self.pdfView else { return event }

            // A click on the link preview opens what it shows; nothing else
            // sees it (its coordinates are the panel's, not the document's).
            if let panel = self.linkPreviewPanel, event.window === panel {
                if event.type == .leftMouseDown { self.openLinkPreviewLocation() }
                return nil
            }

            // Dismiss popups on any mouse down outside of them.
            if event.type == .leftMouseDown {
                // A click follows the link (or starts a selection); the peek is done.
                self.hideLinkPreview(forgetHoveredLink: false)
                let eventWindow = event.window
                let onSelectionPopup = (self.selectionPopup?.ownsWindow(eventWindow ?? NSWindow())) ?? false
                let onAnnotationPopup = (self.annotationEditPopup?.ownsWindow(eventWindow ?? NSWindow())) ?? false
                if !onSelectionPopup { self.dismissSelectionPopup() }
                if !onAnnotationPopup { self.dismissAnnotationEditPopup() }
            }

            let mode = self.viewModel.state.editorMode

            // In viewer mode: detect text selection on mouse up → show popup
            if mode == .viewer {
                if event.type == .leftMouseUp {
                    let locationInPDFView = pdfView.convert(event.locationInWindow, from: nil)
                    if pdfView.bounds.contains(locationInPDFView) {
                        if self.handleOverlayNoteClick(at: locationInPDFView) { return event }
                        self.scheduleSelectionPopup(pdfView: pdfView)
                    }
                }
                return event
            }

            guard mode == .annotate else { return event }

            let tool = self.viewModel.annotation.currentTool

            // Select tool — pass all events to PDFView (for annotation selection, text selection)
            if tool == .none {
                if event.type == .leftMouseUp {
                    let locationInPDFView = pdfView.convert(event.locationInWindow, from: nil)
                    if pdfView.bounds.contains(locationInPDFView) {
                        if self.handleOverlayNoteClick(at: locationInPDFView) { return event }
                        self.scheduleSelectionPopup(pdfView: pdfView)
                    }
                }
                return event
            }

            // Check if event is within the PDFView
            let locationInPDFView = pdfView.convert(event.locationInWindow, from: nil)
            guard pdfView.bounds.contains(locationInPDFView) else { return event }

            // Text markup tools: let PDFView handle text selection normally,
            // but apply annotation on mouse up
            if tool == .highlight || tool == .underline || tool == .strikethrough {
                if event.type == .leftMouseUp {
                    // Delay slightly to let PDFView finish updating its selection
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        self.applyTextMarkup(pdfView: pdfView, tool: tool)
                    }
                }
                return event // Pass through so PDFView handles text selection
            }

            // Drawing/shape/note tools: consume events
            switch event.type {
            case .leftMouseDown:
                self.handleMouseDown(event: event, pdfView: pdfView, tool: tool)
                return nil
            case .leftMouseDragged:
                self.handleMouseDragged(event: event, pdfView: pdfView, tool: tool)
                return nil
            case .leftMouseUp:
                self.handleMouseUp(event: event, pdfView: pdfView, tool: tool)
                return nil
            default:
                return event
            }
        }
    }

    // MARK: - Link Preview

    private static let linkPreviewDelay: TimeInterval = 0.35
    private static let linkPreviewChainDelay: TimeInterval = 0.08

    private func setupLinkHoverTracking(for pdfView: PDFView) {
        removeLinkHoverTracking()
        let tracker = LinkHoverTracker()
        tracker.onMove = { [weak self] event in self?.linkHoverMoved(event) }
        tracker.onExit = { [weak self] in self?.linkHoverExited() }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: tracker,
            userInfo: nil
        )
        pdfView.addTrackingArea(area)
        linkHoverTracker = tracker
        linkTrackingArea = area
    }

    private func removeLinkHoverTracking() {
        if let area = linkTrackingArea { pdfView?.removeTrackingArea(area) }
        linkTrackingArea = nil
        linkHoverTracker = nil
        hideLinkPreview(forgetHoveredLink: true)
    }

    private func linkHoverMoved(_ event: NSEvent) {
        linkHover(atWindowLocation: event.locationInWindow)
    }

    /// The pointer left the document view: for the preview, which it may be
    /// crossing to, or for somewhere else.
    private func linkHoverExited() {
        if linkPreviewPanel != nil {
            scheduleLinkPreviewHide()
        } else {
            hideLinkPreview(forgetHoveredLink: true)
        }
    }

    private func linkHover(atWindowLocation windowLocation: NSPoint) {
        guard let pdfView, !pdfView.isHidden else { return }

        // Only while reading: in snapshot mode or with a markup tool the pointer
        // is doing something else.
        let mode = viewModel.state.editorMode
        let reading = mode == .viewer || (mode == .annotate && viewModel.annotation.currentTool == .none)
        let location = pdfView.convert(windowLocation, from: nil)
        var link: PDFAnnotation?
        if reading, NSEvent.pressedMouseButtons == 0,
           let page = pdfView.page(for: location, nearest: false) {
            link = PDFLinkPreview.internalLink(at: pdfView.convert(location, to: page), on: page)
        }

        // While a preview is up, leaving its link may be the way to the
        // panel, even across other links: close it only once the pointer has
        // settled somewhere that is neither.
        if linkPreviewPanel != nil {
            if link === hoveredLink {
                cancelLinkPreviewHide()
            } else {
                scheduleLinkPreviewHide()
            }
            return
        }

        guard link !== hoveredLink else { return }
        hideLinkPreview(forgetHoveredLink: true)
        hoveredLink = link
        guard let link else { return }

        let chained = Date().timeIntervalSince(lastLinkPreviewHidden) < 0.4
        let work = DispatchWorkItem { [weak self, weak link] in
            guard let self, let link, self.hoveredLink === link else { return }
            self.pendingLinkPreview = nil
            self.showLinkPreview(for: link)
        }
        pendingLinkPreview = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (chained ? Self.linkPreviewChainDelay : Self.linkPreviewDelay),
            execute: work
        )
    }

    private func showLinkPreview(for link: PDFAnnotation) {
        guard let pdfView, let window = pdfView.window, let page = link.page,
              let document = pdfView.document,
              NSEvent.pressedMouseButtons == 0,
              selectionPopup == nil, annotationEditPopup == nil,
              let preview = PDFLinkPreview.make(for: link, in: document) else { return }

        let viewRect = pdfView.convert(link.bounds, from: page)
        let screenRect = window.convertToScreen(pdfView.convert(viewRect, to: nil))
        let panel = LinkPreviewPanel(
            preview: preview,
            document: document,
            scale: pdfView.scaleFactor,
            anchorScreenRect: screenRect
        )
        panel.onPointerEnter = { [weak self] in self?.cancelLinkPreviewHide() }
        panel.onPointerExit = { [weak self] in self?.scheduleLinkPreviewHide() }
        linkPreviewPanel = panel
    }

    private static let linkPreviewHideDelay: TimeInterval = 0.3

    private func scheduleLinkPreviewHide() {
        guard linkPreviewPanel != nil, pendingLinkPreviewHide == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingLinkPreviewHide = nil
            guard let panel = self.linkPreviewPanel, !panel.containsPointer else { return }
            self.hideLinkPreview(forgetHoveredLink: true)
            // The pointer may have come to rest on another link meanwhile.
            if let window = self.pdfView?.window, window.isKeyWindow {
                self.linkHover(atWindowLocation: window.mouseLocationOutsideOfEventStream)
            }
        }
        pendingLinkPreviewHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.linkPreviewHideDelay, execute: work)
    }

    private func cancelLinkPreviewHide() {
        pendingLinkPreviewHide?.cancel()
        pendingLinkPreviewHide = nil
    }

    /// Jumps the document to the spot the preview shows at its top, as if the
    /// reader had followed the link and scrolled to the same place.
    private func openLinkPreviewLocation() {
        guard let pdfView, let destination = linkPreviewPanel?.visibleDestination else { return }
        hideLinkPreview(forgetHoveredLink: false)
        pdfView.go(to: destination)
    }

    /// Hides the preview. `forgetHoveredLink` is false after a click, so the
    /// same link does not pop its preview again until the pointer leaves it.
    private func hideLinkPreview(forgetHoveredLink: Bool) {
        pendingLinkPreview?.cancel()
        pendingLinkPreview = nil
        cancelLinkPreviewHide()
        if forgetHoveredLink { hoveredLink = nil }
        guard let panel = linkPreviewPanel else { return }
        panel.dismiss()
        linkPreviewPanel = nil
        lastLinkPreviewHidden = Date()
    }

    // MARK: - Text Selection Popup

    private func showSelectionPopupIfNeeded(pdfView: PDFView) {
        guard let selection = pdfView.currentSelection,
              let selString = selection.string,
              !selString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        // Get the selection bounds in screen coordinates
        guard let page = selection.pages.first else { return }
        let selBounds = selection.bounds(for: page)

        // Convert PDF page coords → PDFView coords → screen coords
        // Use maxY (top of selection) so popup appears above the selected text
        let viewPoint = pdfView.convert(
            NSPoint(x: selBounds.midX, y: selBounds.maxY),
            from: page
        )
        guard let window = pdfView.window else { return }
        let windowPoint = pdfView.convert(viewPoint, to: nil)
        let screenPoint = window.convertPoint(toScreen: windowPoint)

        // Dismiss old popup without auto-highlight (we're replacing it)
        selectionPopup?.autoHighlightOnDismiss = false
        dismissSelectionPopup()

        let popup = TextSelectionPopupPanel(
            at: screenPoint,
            viewModel: viewModel,
            selection: selection,
            pdfView: pdfView,
            anchorPage: page,
            anchorPoint: NSPoint(x: selBounds.midX, y: selBounds.maxY)
        ) { [weak self] in
            self?.selectionPopup = nil
        }
        selectionPopup = popup
    }

    private func scheduleSelectionPopup(pdfView: PDFView) {
        pendingPopupWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingPopupWork = nil
            self?.showSelectionPopupIfNeeded(pdfView: pdfView)
        }
        pendingPopupWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func dismissSelectionPopup() {
        pendingPopupWork?.cancel()
        pendingPopupWork = nil
        selectionPopup?.dismiss()
        selectionPopup = nil
    }

    // MARK: - Annotation Edit Popup

    /// Replaces any open annotation popup (clicking a second annotation while
    /// the first one's popup is showing should swap, not stack).
    private func presentAnnotationEditPopup(for annotation: PDFAnnotation) {
        dismissAnnotationEditPopup()
        // Also dismiss any open selection popup — they're mutually exclusive
        // contexts (one is about new marks, one is about existing marks).
        dismissSelectionPopup()
        guard let pdfView, let page = annotation.page else { return }
        let popup = AnnotationEditPopupPanel(
            viewModel: viewModel,
            annotation: annotation,
            pdfView: pdfView,
            anchorPage: page,
            onDismiss: { [weak self] in self?.annotationEditPopup = nil }
        )
        annotationEditPopup = popup
    }

    private func dismissAnnotationEditPopup() {
        annotationEditPopup?.dismiss()
        annotationEditPopup = nil
    }

    // MARK: - Selection State for AI Chat

    private func updateSelectionState(pdfView: PDFView) {
        guard let selection = pdfView.currentSelection,
              let selString = selection.string,
              !selString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            viewModel.state.selectedText = nil
            return
        }

        viewModel.state.selectedText = selString
    }

    // MARK: - Right-Click Context Menu

    private func setupRightClickMonitor(for pdfView: PDFView) {
        removeRightClickMonitor()

        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
            guard let self,
                  let pdfView = self.pdfView else { return event }

            let locationInPDFView = pdfView.convert(event.locationInWindow, from: nil)
            guard pdfView.bounds.contains(locationInPDFView) else { return event }

            // Find annotation at click point
            let page = pdfView.page(for: locationInPDFView, nearest: false)
            var annotation: PDFAnnotation?
            if let page {
                let pdfPoint = pdfView.convert(locationInPDFView, to: page)
                // Try PDFKit's built-in hit testing first
                if let hit = page.annotation(at: pdfPoint), hit.type != "Widget" {
                    annotation = hit
                } else {
                    // Fall back: check bounds and quad points for markup annotations
                    annotation = page.annotations.first { ann in
                        guard ann.type != "Widget" else { return false }
                        if ann.bounds.contains(pdfPoint) { return true }
                        // For markup annotations, check quad point rectangles
                        if let quadPoints = ann.value(forAnnotationKey: .quadPoints) as? [NSValue] {
                            for i in stride(from: 0, to: quadPoints.count - 3, by: 4) {
                                let pts = (0...3).map { quadPoints[i + $0].pointValue }
                                let quadRect = CGRect(
                                    x: min(pts[0].x, pts[2].x),
                                    y: min(pts[0].y, pts[1].y),
                                    width: max(pts[1].x, pts[3].x) - min(pts[0].x, pts[2].x),
                                    height: max(pts[2].y, pts[3].y) - min(pts[0].y, pts[1].y)
                                )
                                if quadRect.contains(pdfPoint) { return true }
                            }
                        }
                        return false
                    }
                }
            }

            let menu: NSMenu
            if let annotation {
                self.viewModel.state.selectedAnnotation = annotation
                menu = self.buildAnnotationContextMenu(for: annotation)
            } else if let page,
                      let overlayMarkup = self.viewModel.markupOverlay.markup(
                          at: pdfView.convert(locationInPDFView, to: page),
                          pageIndex: pdfView.document?.index(for: page) ?? -1
                      ) {
                menu = self.buildOverlayMarkupContextMenu(for: overlayMarkup)
            } else {
                menu = self.buildGeneralContextMenu()
            }

            NSMenu.popUpContextMenu(menu, with: event, for: pdfView)
            return nil // Consume the event
        }
    }

    // MARK: - General Context Menu (empty area)

    /// Right-clicking empty page space offers only what has no visible control
    /// elsewhere.
    ///
    /// It used to carry Zoom In/Out/Fit and Previous/Next Page. Every one of
    /// those is now a button in the PDF toolbar, and a context menu that repeats
    /// the chrome teaches the reader nothing about where they are — it just
    /// costs a scan. What is left is the pair with nowhere else to live: a typed
    /// page destination (the toolbar's page readout is deliberately not
    /// editable), true 100% zoom (the toolbar's percentage fits the page
    /// instead), and the page-display modes, which have no control anywhere.
    private func buildGeneralContextMenu() -> NSMenu {
        let menu = NSMenu()

        menu.addItem(makeItem("Go to Page\u{2026}", action: #selector(menuGoToPage), key: "", icon: "doc.text.magnifyingglass"))
        menu.addItem(makeItem("Actual Size", action: #selector(menuActualSize), key: "", icon: "1.magnifyingglass"))

        menu.addItem(.separator())

        let displayItem = NSMenuItem(title: "Page Display", action: nil, keyEquivalent: "")
        displayItem.image = NSImage(systemSymbolName: "book.pages", accessibilityDescription: nil)
        let displayMenu = NSMenu()
        let modes: [(String, PDFDisplayMode, String)] = [
            ("Single Page", .singlePage, "doc"),
            ("Single Page Continuous", .singlePageContinuous, "doc.text"),
            ("Two Pages", .twoUp, "book.closed"),
            ("Two Pages Continuous", .twoUpContinuous, "book"),
        ]
        for (title, mode, symbol) in modes {
            let item = makeItem(title, action: #selector(menuSetDisplayMode(_:)), key: "", icon: symbol)
            item.representedObject = mode.rawValue
            item.state = viewModel.viewer.displayMode == mode ? .on : .off
            displayMenu.addItem(item)
        }
        displayItem.submenu = displayMenu
        menu.addItem(displayItem)

        return menu
    }

    @objc private func menuSetDisplayMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
              let mode = PDFDisplayMode(rawValue: raw) else { return }
        viewModel.viewer.setDisplayMode(mode)
    }

    // MARK: - Annotation Context Menu (right-click on annotation)

    private func buildAnnotationContextMenu(for annotation: PDFAnnotation) -> NSMenu {
        let menu = NSMenu()

        // Color submenu (for this annotation)
        let colorItem = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        colorItem.image = NSImage(systemSymbolName: "paintpalette", accessibilityDescription: nil)
        let colorMenu = NSMenu()

        let colors: [(String, NSColor)] = [
            ("Yellow", .systemYellow),
            ("Red", .systemRed),
            ("Green", .systemGreen),
            ("Blue", .systemBlue),
            ("Purple", .systemPurple),
            ("Orange", .systemOrange),
            ("Pink", .systemPink),
            ("Gray", .systemGray),
        ]

        for (name, color) in colors {
            let item = NSMenuItem(title: name, action: #selector(changeAnnotationColor(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = AnnotationColorChange(annotation: annotation, color: color)
            item.image = colorSwatchImage(color)
            if colorsAreClose(annotation.color, color) { item.state = .on }
            colorMenu.addItem(item)
        }

        colorItem.submenu = colorMenu
        menu.addItem(colorItem)

        // Delete
        let deleteItem = NSMenuItem(title: "Delete", action: #selector(deleteAnnotationFromMenu(_:)), keyEquivalent: "")
        deleteItem.target = self
        deleteItem.representedObject = annotation
        deleteItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        menu.addItem(deleteItem)

        return menu
    }

    // MARK: - Overlay Markup Context Menu (right-click on a DB-backed highlight)

    private func buildOverlayMarkupContextMenu(for markup: PDFTextMarkup) -> NSMenu {
        let menu = NSMenu()

        let colorItem = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        colorItem.image = NSImage(systemSymbolName: "paintpalette", accessibilityDescription: nil)
        let colorMenu = NSMenu()
        let colors: [(String, NSColor)] = [
            ("Yellow", .systemYellow),
            ("Red", .systemRed),
            ("Green", .systemGreen),
            ("Blue", .systemBlue),
            ("Purple", .systemPurple),
            ("Orange", .systemOrange),
            ("Pink", .systemPink),
            ("Gray", .systemGray),
        ]
        for (name, color) in colors {
            let item = NSMenuItem(title: name, action: #selector(changeOverlayMarkupColor(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = OverlayColorChange(id: markup.id, color: color)
            item.image = colorSwatchImage(color)
            if colorsAreClose(markup.color, color) { item.state = .on }
            colorMenu.addItem(item)
        }
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)

        let deleteItem = NSMenuItem(title: "Delete", action: #selector(deleteOverlayMarkupFromMenu(_:)), keyEquivalent: "")
        deleteItem.target = self
        deleteItem.representedObject = markup.id
        deleteItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        menu.addItem(deleteItem)

        return menu
    }

    @objc private func changeOverlayMarkupColor(_ sender: NSMenuItem) {
        guard let change = sender.representedObject as? OverlayColorChange else { return }
        viewModel.annotation.updateOverlayMarkupColor(id: change.id, color: change.color)
    }

    @objc private func deleteOverlayMarkupFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        viewModel.annotation.deleteOverlayMarkup(id: id)
    }

    // MARK: - Menu Helpers

    private func makeItem(_ title: String, action: Selector, key: String, icon: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        if let icon {
            item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        }
        return item
    }

    private func colorSwatchImage(_ color: NSColor) -> NSImage {
        let size = NSSize(width: 14, height: 14)
        return NSImage(size: size, flipped: false) { rect in
            color.setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 2, yRadius: 2).fill()
            return true
        }
    }

    // MARK: - Menu Actions: Zoom

    @objc private func menuActualSize() {
        viewModel.viewer.zoomToActualSize()
    }

    // MARK: - Menu Actions: Page Navigation

    /// Prompts for a destination page. The toolbar's page readout is deliberately
    /// not editable — paging is the chevrons' job and ↑/↓'s — so this sheet is
    /// the one place a reader types a number, reached from Go ▸ Go to Page…
    /// (⌥⌘G) and the context menu.
    @objc private func menuGoToPage() {
        guard let window = pdfView?.window else { return }

        let alert = NSAlert()
        alert.messageText = "Go to Page"
        alert.informativeText = "Enter a page number (1–\(viewModel.pageCount)):"
        alert.addButton(withTitle: "Go")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
        field.stringValue = "\(viewModel.state.currentPageIndex + 1)"
        field.alignment = .center
        alert.accessoryView = field

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn,
                  let page = Int(field.stringValue.trimmingCharacters(in: .whitespaces)),
                  page >= 1, page <= self.viewModel.pageCount else { return }
            // A typed destination is a deliberate jump, so it files a return
            // point — see ViewerViewModel.PageChangeKind.
            self.viewModel.viewer.goToPage(page - 1, kind: .jump)
        }
        DispatchQueue.main.async { field.selectText(nil) }
    }

    // MARK: - Annotation Actions

    @objc private func changeAnnotationColor(_ sender: NSMenuItem) {
        guard let change = sender.representedObject as? AnnotationColorChange else { return }
        viewModel.annotation.updateAnnotationColor(change.annotation, color: change.color)
    }

    @objc private func deleteAnnotationFromMenu(_ sender: NSMenuItem) {
        guard let annotation = sender.representedObject as? PDFAnnotation else { return }
        viewModel.annotation.deleteAnnotation(annotation)
    }

    private func colorsAreClose(_ c1: NSColor, _ c2: NSColor) -> Bool {
        guard let c1RGB = c1.usingColorSpace(.sRGB),
              let c2RGB = c2.usingColorSpace(.sRGB) else { return false }
        let threshold: CGFloat = 0.15
        return abs(c1RGB.redComponent - c2RGB.redComponent) < threshold
            && abs(c1RGB.greenComponent - c2RGB.greenComponent) < threshold
            && abs(c1RGB.blueComponent - c2RGB.blueComponent) < threshold
    }

    // MARK: - Key Monitor (Delete annotations)

    private func setupKeyMonitor() {
        removeKeyMonitor()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }

            // Escape: dismiss the annotation-edit popup if open, otherwise
            // exit annotate / snapshot mode. Tesler "every mode needs a fast
            // exit" — Escape is the universal one.
            if event.keyCode == 53 {
                if self.annotationEditPopup != nil {
                    self.dismissAnnotationEditPopup()
                    return nil
                }
                if self.viewModel.state.editorMode != .viewer {
                    self.viewModel.annotation.currentTool = .none
                    self.viewModel.setEditorMode(.viewer)
                    self.pdfView?.window?.invalidateCursorRects(for: self.pdfView!)
                    return nil
                }
            }

            // Delete / Backspace removes the currently-selected annotation
            // (only when in annotate mode with a selection).
            if self.viewModel.state.editorMode == .annotate,
               let annotation = self.viewModel.state.selectedAnnotation,
               (event.keyCode == 51 || event.keyCode == 117) {
                self.viewModel.annotation.deleteAnnotation(annotation)
                return nil
            }
            return event
        }
    }

    // MARK: - Scroll Zoom (Cmd/Shift + Scroll Wheel)

    private func setupScrollMonitor(for pdfView: PDFView) {
        removeScrollMonitor()

        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self,
                  let pdfView = self.pdfView,
                  event.window === pdfView.window,
                  event.modifierFlags.contains(.command) || event.modifierFlags.contains(.shift)
            else { return event }

            // Only handle events within the PDF view
            let locationInView = pdfView.convert(event.locationInWindow, from: nil)
            guard pdfView.bounds.contains(locationInView) else { return event }

            // Trackpads report pixel-precise `scrollingDeltaY`; a traditional mouse
            // wheel leaves that at 0 and uses the line-based `deltaY` instead.
            let precise = event.hasPreciseScrollingDeltas
            let delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.deltaY
            guard abs(delta) > 0.001 else { return nil }

            // Per-pixel step for trackpads; a larger per-detent step for mouse wheels.
            let step: CGFloat = precise ? 0.01 : 0.12
            let zoomFactor: CGFloat = 1.0 + (delta * step)
            let newZoom = pdfView.scaleFactor * zoomFactor
            self.viewModel.viewer.setZoom(newZoom)

            return nil // Consume the event
        }
    }

    private func removeScrollMonitor() {
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
            scrollMonitor = nil
        }
    }

    // MARK: - Text Markup

    private func applyTextMarkup(pdfView: PDFView, tool: AnnotationTool) {
        guard let selection = pdfView.currentSelection,
              let selString = selection.string,
              !selString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        switch tool {
        case .highlight:
            viewModel.annotation.addHighlight(for: selection)
        case .underline:
            viewModel.annotation.addUnderline(for: selection)
        case .strikethrough:
            viewModel.annotation.addStrikethrough(for: selection)
        default:
            break
        }

        pdfView.clearSelection()
    }

    // MARK: - Drawing Tool Mouse Handling

    private func handleMouseDown(event: NSEvent, pdfView: PDFView, tool: AnnotationTool) {
        let point = pdfView.convert(event.locationInWindow, from: nil)
        dragStart = point
    }

    private func handleMouseDragged(event: NSEvent, pdfView: PDFView, tool: AnnotationTool) {
        let point = pdfView.convert(event.locationInWindow, from: nil)
    }

    private func handleMouseUp(event: NSEvent, pdfView: PDFView, tool: AnnotationTool) {
        let endPoint = pdfView.convert(event.locationInWindow, from: nil)

        guard let startPoint = dragStart,
              let page = pdfView.currentPage,
              let doc = pdfView.document else {
            dragStart = nil
            return
        }

        let pageIndex = doc.index(for: page)

        // Convert view points to PDF page coordinates
        let pdfStart = pdfView.convert(startPoint, to: page)
        let _ = pdfView.convert(endPoint, to: page)

        switch tool {
        default:
            break
        }

        dragStart = nil
    }

    // MARK: - Cleanup

    private func removeRightClickMonitor() {
        if let monitor = rightClickMonitor {
            NSEvent.removeMonitor(monitor)
            rightClickMonitor = nil
        }
    }

    private func removeMouseMonitor() {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    func removeObservers() {
        let center = NotificationCenter.default
        if let obs = pageChangeObserver { center.removeObserver(obs) }
        if let obs = scaleChangeObserver { center.removeObserver(obs) }
        if let obs = annotationHitObserver { center.removeObserver(obs) }
        if let obs = selectionChangeObserver { center.removeObserver(obs) }
        if let obs = scrollBoundsObserver { center.removeObserver(obs) }
        removeSelectionInstrumentObservers()
        pageChangeObserver = nil
        scaleChangeObserver = nil
        annotationHitObserver = nil
        selectionChangeObserver = nil
        scrollBoundsObserver = nil
        removeMouseMonitor()
        removeRightClickMonitor()
        removeKeyMonitor()
        removeScrollMonitor()
        removeLinkHoverTracking()
        dismissSelectionPopup()
    }

    deinit {
        removeObservers()
    }

    // MARK: - Reading Position

    /// The top of the visible area as page index + fraction down that page —
    /// the PDF format `ReadingPositionStore` documents.
    static func readingPosition(in pdfView: PDFView) -> Double? {
        guard let destination = pdfView.currentDestination,
              let page = destination.page,
              let doc = pdfView.document else { return nil }
        let box = page.bounds(for: pdfView.displayBox)
        guard box.height > 0 else { return nil }
        let fromTop = (box.maxY - destination.point.y) / box.height
        let index = doc.index(for: page)
        // The top of the view is in the gap below this page: the reader is at
        // the top of the next one, not at the bottom of this one.
        if fromTop >= 1, index + 1 < doc.pageCount { return Double(index + 1) }
        return Double(index) + Double(min(max(fromTop, 0), 0.999))
    }

    /// Scroll to the saved position, once. Runs after the first layout: a
    /// destination set before the view has a size lands on the wrong spot.
    func restoreReadingPosition(in pdfView: PDFView) {
        guard let position = viewModel.pendingRestorePosition else { return }
        viewModel.pendingRestorePosition = nil
        guard let doc = pdfView.document, doc.pageCount > 0 else { return }
        let savedIndex = Int(position)
        let index = min(savedIndex, doc.pageCount - 1)
        guard let page = doc.page(at: index) else { return }
        // The file has fewer pages than when it was read: go to the top of the last one.
        let fraction = index == savedIndex ? CGFloat(position - Double(savedIndex)) : 0
        let box = page.bounds(for: pdfView.displayBox)
        pdfView.go(to: PDFDestination(page: page, at: NSPoint(x: box.minX, y: box.maxY - fraction * box.height)))
    }

    // MARK: - PDFViewDelegate

    func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        let allowedSchemes: Set<String> = ["http", "https", "mailto"]
        guard let scheme = url.scheme?.lowercased(), allowedSchemes.contains(scheme) else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
