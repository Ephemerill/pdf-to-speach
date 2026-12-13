import AppKit
import PDFKit
import QuartzCore
import SwiftUI

/// The document as it really looks — the PDF, or the laid-out pages of an EPUB, slides or a Word
/// file — with the spoken word highlighted on the page. It follows the narration like the text
/// reader does (and steps aside for ten seconds when you scroll), and clicking a word plays from it.
struct DocumentReadView: View {
    @Environment(AppModel.self) private var model
    let timeline: Timeline
    let document: ReaderDocument
    let onPlayerKey: (ReaderTextView.PlayerKey) -> Void
    @State private var locator: WordLocator?
    @State private var failed = false

    var body: some View {
        DocumentPDFView(url: URL(fileURLWithPath: document.path), timeline: timeline, locator: locator,
                        currentTime: model.player.currentTime, isPlaying: model.player.isPlaying,
                        bottomInset: PlayerBar.height + 24,
                        onWordTap: { t in model.player.seek(to: t); if !model.player.isPlaying { model.player.play() } },
                        onPlayerKey: onPlayerKey)
            .overlay(alignment: .top) {
                if locator == nil, !failed {
                    Label("Finding the words on the pages…", systemImage: "text.viewfinder")
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 12)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: locator == nil)
            .task(id: "\(timeline.id)|\(document.path)") {
                locator = nil; failed = false
                let words = timeline.words, doc = document
                let built = await Task.detached(priority: .userInitiated) { WordLocator(document: doc, words: words) }.value
                if Task.isCancelled { return }
                locator = built
                failed = built == nil
                if let built { log.info("document view: placed \(built.placed) of \(words.count) words on the pages") }
            }
    }
}

// MARK: - PDFKit

struct DocumentPDFView: NSViewRepresentable {
    let url: URL
    let timeline: Timeline
    let locator: WordLocator?
    let currentTime: Double
    let isPlaying: Bool
    let bottomInset: CGFloat
    let onWordTap: (Double) -> Void
    let onPlayerKey: (ReaderTextView.PlayerKey) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ReaderPDFView {
        let v = ReaderPDFView()
        v.delegate = context.coordinator
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.displaysPageBreaks = true
        v.pageShadowsEnabled = true
        v.backgroundColor = .underPageBackgroundColor
        v.document = PDFDocument(url: url)
        context.coordinator.pdfView = v
        context.coordinator.url = url
        v.onClick = { [weak c = context.coordinator] page, char in c?.tapped(page: page, char: char) }
        v.onUserScroll = { [weak c = context.coordinator] in c?.userScrolled() }
        if let scroll = v.scrollView {
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
            NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.liveScroll),
                                                   name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        }
        return v
    }

    func updateNSView(_ v: ReaderPDFView, context: Context) {
        let c = context.coordinator
        if c.url != url {
            c.url = url
            v.document = PDFDocument(url: url)
            c.reset()
        }
        v.onPlayerKey = onPlayerKey
        c.onWordTap = onWordTap
        c.timeline = timeline
        c.isPlaying = isPlaying
        if c.locator !== locator { c.locator = locator; c.reset() }
        c.show(time: currentTime)
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency PDFViewDelegate {
        /// A link inside someone else's document opens only if it is an ordinary web or mail address.
        func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
            if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
        }

        weak var pdfView: ReaderPDFView?
        var url: URL?
        var timeline: Timeline?
        var locator: WordLocator?
        var onWordTap: ((Double) -> Void)?
        var isPlaying = false
        private var current = -1
        private var follow = true
        private var resumeFollow: DispatchWorkItem?

        func reset() { current = -1; follow = true }

        func show(time t: Double) {
            guard let timeline, let locator, let v = pdfView, let doc = v.document else { return }
            let i = timeline.wordIndex(at: t)
            guard i != current else { return }
            let jumped = current < 0 || abs(i - current) > 3
            current = i
            guard i < locator.page.count else { return }
            if locator.page[i] >= 0, let page = doc.page(at: Int(locator.page[i])),
               let sel = page.selection(for: NSRange(location: Int(locator.location[i]), length: Int(locator.length[i]))) {
                sel.color = ReadAlongTextView.Coordinator.highlight
                v.highlightedSelections = [sel]
                if jumped { follow = true; resumeFollow?.cancel(); resumeFollow = nil }
                keepVisible(sel.bounds(for: page), on: page, jump: jumped)
            } else {
                v.highlightedSelections = nil
                // Not printed on the pages (text read from a scan, say): keep its page in view.
                if let k = locator.lastPlaced(atOrBefore: i), let page = doc.page(at: Int(locator.page[k])),
                   let sel = page.selection(for: NSRange(location: Int(locator.location[k]), length: Int(locator.length[k]))) {
                    keepVisible(sel.bounds(for: page), on: page, jump: jumped)
                }
            }
        }

        // MARK: Following

        /// Puts the word about a third of the way down the view when it's near the edges or off screen,
        /// gliding there (or jumping, after a seek).
        private func keepVisible(_ rect: CGRect, on page: PDFPage, jump: Bool) {
            guard follow, let v = pdfView, let scroll = v.scrollView, let docView = scroll.documentView else { return }
            let inView = v.convert(rect, from: page)
            let r = docView.convert(inView, from: v)
            let clip = scroll.contentView
            let visible = clip.documentVisibleRect
            let flipped = docView.isFlipped
            // The part of the view not under the player bar, measured down from its top edge.
            let usable = visible.height - scroll.contentInsets.bottom
            let top = flipped ? visible.minY : visible.maxY
            func below(_ d: CGFloat) -> CGFloat { flipped ? top + d : top - d }
            let band = CGRect(x: visible.minX, y: min(below(usable * 0.12), below(usable * 0.82)),
                              width: visible.width, height: usable * 0.7)
            if band.contains(CGPoint(x: r.midX, y: r.midY)) { return }
            var origin = clip.bounds.origin
            origin.y = flipped ? r.midY - usable * 0.35 : r.midY + usable * 0.35 - visible.height
            if r.minX < visible.minX || r.maxX > visible.maxX { origin.x = r.midX - visible.width / 2 }
            let slack = scroll.contentInsets.bottom
            origin.y = min(max(origin.y, -slack), max(0, docView.frame.height - clip.bounds.height) + slack)
            origin.x = min(max(origin.x, 0), max(0, docView.frame.width - clip.bounds.width))
            if jump {
                clip.setBoundsOrigin(origin)
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.45
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    clip.animator().setBoundsOrigin(origin)
                }
            }
            scroll.reflectScrolledClipView(clip)
        }

        func userScrolled() {
            follow = false
            resumeFollow?.cancel()
            // After ten quiet seconds the narration takes over again: the next clock tick (while
            // playing) finds the word anew and brings it into view.
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.follow = true
                if self.isPlaying { self.current = -1 }
            }
            resumeFollow = work
            DispatchQueue.main.asyncAfter(deadline: .now() + ReadAlongTextView.Coordinator.idleBeforeFollowing, execute: work)
        }

        @objc func liveScroll() { userScrolled() }

        func tapped(page: PDFPage, char: Int) {
            guard let v = pdfView, let doc = v.document, let locator, let timeline else { return }
            let p = doc.index(for: page)
            guard let w = locator.word(onPage: p, at: char) else { return }
            let starts = timeline.wordStarts()
            guard starts.indices.contains(w) else { return }
            resumeFollow?.cancel(); resumeFollow = nil
            follow = true
            current = -1                    // the click may have cleared the highlight: draw it again
            onWordTap?(starts[w])
        }
    }
}

/// PDFView that reports clicks on words (not drags that select text), scrolling by the user, and
/// the player keys, as the text reader's view does.
final class ReaderPDFView: PDFView {
    var onClick: ((PDFPage, Int) -> Void)?
    var onPlayerKey: ((ReaderTextView.PlayerKey) -> Void)?
    var onUserScroll: (() -> Void)?

    var scrollView: NSScrollView? {
        func find(_ v: NSView) -> NSScrollView? {
            if let s = v as? NSScrollView { return s }
            for sub in v.subviews { if let s = find(sub) { return s } }
            return nil
        }
        return find(self)
    }

    private var downAt: NSPoint?

    /// PDFView sometimes runs its own tracking loop inside mouseDown (and the mouse-up never comes
    /// here), sometimes not: the click is handled whichever way it ends, once.
    override func mouseDown(with event: NSEvent) {
        downAt = event.clickCount == 1 ? event.locationInWindow : nil
        super.mouseDown(with: event)
        if downAt != nil, let up = NSApp.currentEvent, up.type == .leftMouseUp { finishClick(at: up.locationInWindow) }
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        finishClick(at: event.locationInWindow)
    }

    // A click on a word plays from it, even in a window that isn't in front.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func finishClick(at end: NSPoint) {
        guard let start = downAt else { return }
        downAt = nil
        // A click, not a drag selecting text.
        guard hypot(end.x - start.x, end.y - start.y) < 4, currentSelection?.string?.isEmpty ?? true else { return }
        let p = convert(start, from: nil)
        guard let page = page(for: p, nearest: false), let word = page.selectionForWord(at: convert(p, to: page)),
              word.numberOfTextRanges(on: page) > 0 else { return }
        // A text range counts as `page.string` does; `characterIndex(at:)` leaves out the line breaks.
        onClick?(page, word.range(at: 0, on: page).location)
    }

    /// Right-click offers to fix how the word under the pointer (or the selected words) is spoken,
    /// as in the text view.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let p = convert(event.locationInWindow, from: nil)
        guard let page = page(for: p, nearest: false) else { return menu }
        let at = convert(p, to: page)
        let selected = currentSelection.flatMap { $0.bounds(for: page).contains(at) ? $0 : nil }
        guard let raw = (selected ?? page.selectionForWord(at: at))?.string,
              let phrase = ReaderTextView.speakable(raw) else { return menu }
        let item = NSMenuItem(title: "Fix Pronunciation of “\(phrase)”…", action: #selector(fixPronunciation(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = phrase
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    @objc private func fixPronunciation(_ sender: NSMenuItem) {
        guard let phrase = sender.representedObject as? String else { return }
        MainActor.assumeIsolated { AppModel.shared.fixPronunciation(phrase) }
    }

    override func scrollWheel(with event: NSEvent) {
        onUserScroll?()
        super.scrollWheel(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 49: onPlayerKey?(.playPause)
        case 123: onPlayerKey?(.back)
        case 124: onPlayerKey?(.forward)
        case 126: onPlayerKey?(.previousParagraph)
        case 125: onPlayerKey?(.nextParagraph)
        default: onUserScroll?(); super.keyDown(with: event)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }
}
