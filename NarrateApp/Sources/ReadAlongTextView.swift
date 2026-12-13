import AppKit
import QuartzCore
import SwiftUI

/// Book-style text with the spoken word highlighted. Built on NSTextView so a whole book stays
/// cheap to render: the text is laid out once, and only the ranges that change get re-attributed.
///
/// Scrolling: the view follows the narration, but the moment you scroll it stops following and
/// lets you read ahead or back. It picks the narration up again after ten seconds without a
/// scroll (and only while something is playing), or at once when you click a word / seek.
struct ReadAlongTextView: NSViewRepresentable {
    let timeline: Timeline
    let timelineVersion: Int
    let currentTime: Double
    let isPlaying: Bool
    /// Speed reading is drawn over the text: while it is, the highlight and the scrolling stand still.
    let covered: Bool
    let bottomInset: CGFloat          // space under the text for the floating player bar
    let onWordTap: (Double) -> Void
    let onPlayerKey: (ReaderTextView.PlayerKey) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        // Lay out only what's on screen (and what a seek asks about), not the whole book up front:
        // contiguous layout of a 500k-character book took seconds every time it was invalidated.
        layout.allowsNonContiguousLayout = true
        // And don't lay the rest out behind the reader's back either: background layout works through
        // the whole book on the main thread whenever it idles (again after every width change), and
        // each slice it finishes moves the text below it as estimated heights turn into real ones.
        layout.backgroundLayoutEnabled = false
        storage.addLayoutManager(layout)

        let tv = ReaderTextView(frame: .zero, textContainer: container)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.drawsBackground = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)  // grow with the text
        tv.autoresizingMask = .width
        tv.textContainerInset = NSSize(width: 48, height: 40)
        tv.postsFrameChangedNotifications = true
        tv.onWordTap = { [weak coord = context.coordinator] idx in coord?.tapped(charIndex: idx) }
        tv.onPlayerKey = onPlayerKey
        tv.onUserScroll = { [weak coord = context.coordinator] in coord?.userScrolled() }

        let scroll = FollowScrollView()
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
        scroll.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
        scroll.onUserScroll = { [weak coord = context.coordinator] in coord?.userScrolled() }

        let c = context.coordinator
        c.textView = tv
        c.scrollView = scroll
        c.onWordTap = onWordTap
        c.load(timeline)
        NotificationCenter.default.addObserver(c, selector: #selector(Coordinator.frameChanged),
                                               name: NSView.frameDidChangeNotification, object: tv)
        NotificationCenter.default.addObserver(c, selector: #selector(Coordinator.liveScroll),
                                               name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.onWordTap = onWordTap
        c.textView?.onPlayerKey = onPlayerKey
        c.isPlaying = isPlaying
        if c.timelineID != timeline.id { c.load(timeline) }
        else if c.version != timelineVersion { c.refreshTimings(timeline) }
        if covered { c.cover() } else { c.highlight(time: currentTime) }
    }

    @MainActor
    final class Coordinator: NSObject {
        weak var textView: ReaderTextView?
        weak var scrollView: FollowScrollView?
        var onWordTap: ((Double) -> Void)?
        var timelineID: UUID?
        var version = -1
        var isPlaying = false
        /// How long the reader gets to look around after scrolling before the view goes back to the narration.
        static let idleBeforeFollowing: TimeInterval = 10

        private var ranges: [NSRange] = []       // one per word, reading order
        private var starts: [Double] = []
        private var current = -1
        private var follow = true
        private var resumeFollow: DispatchWorkItem?
        /// Hidden under speed reading: no highlighting, no scrolling, until it's uncovered.
        private var covered = false

        static let bodyFont: NSFont = {
            let base = NSFont.systemFont(ofSize: 18.5)
            let d = base.fontDescriptor.withDesign(.serif) ?? base.fontDescriptor
            return NSFont(descriptor: d, size: 18.5) ?? base
        }()
        static let baseColor = NSColor.labelColor
        static let doneColor = NSColor.secondaryLabelColor
        static let highlight = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor.systemOrange.withAlphaComponent(0.6) : NSColor.systemYellow.withAlphaComponent(0.55)
        }

        func load(_ t: Timeline) {
            guard let tv = textView, let storage = tv.textStorage else { return }
            timelineID = t.id
            current = -1
            follow = true
            resumeFollow?.cancel(); resumeFollow = nil
            stopGlide()
            onWord = false
            ranges.removeAll(keepingCapacity: true)

            // One string, one attribute run: a whole book builds in milliseconds this way, where
            // appending an attributed string per word took seconds and stalled the window.
            let head = t.title.uppercased() + "\n"
            var text = head
            text.reserveCapacity(t.paragraphs.reduce(0) { $0 + $1.count * 7 })
            var utf16 = (head as NSString).length
            for para in t.paragraphs where !para.isEmpty {
                for (wi, w) in para.enumerated() {
                    let len = (w as NSString).length
                    ranges.append(NSRange(location: utf16, length: len))
                    text += w
                    text += wi == para.count - 1 ? "\n" : " "
                    utf16 += len + 1
                }
            }
            text += "\n"
            let headStyle = NSMutableParagraphStyle()
            headStyle.paragraphSpacing = 22
            let paraStyle = NSMutableParagraphStyle()
            paraStyle.lineHeightMultiple = 1.32
            paraStyle.paragraphSpacing = 15
            let tail = NSMutableParagraphStyle(); tail.paragraphSpacingBefore = 320   // keeps the last lines up where the eye is
            let body = NSMutableAttributedString(string: text, attributes: [
                .font: Self.bodyFont, .foregroundColor: Self.baseColor, .paragraphStyle: paraStyle,
            ])
            body.setAttributes([
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.tertiaryLabelColor,
                .kern: 1.4, .paragraphStyle: headStyle,
            ], range: NSRange(location: 0, length: (head as NSString).length))
            body.addAttribute(.paragraphStyle, value: tail, range: NSRange(location: body.length - 1, length: 1))
            storage.setAttributedString(body)
            if let lm = tv.layoutManager {
                let all = NSRange(location: 0, length: storage.length)
                lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
                lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
            }
            refreshTimings(t)
            scrollView?.contentView.scroll(to: .zero)
            scrollView?.reflectScrolledClipView(scrollView!.contentView)
            frameChanged()
        }

        func refreshTimings(_ t: Timeline) {
            version = t.version
            starts = t.wordStarts()
            if starts.count != ranges.count {     // shouldn't happen; keep the arrays consistent anyway
                starts = Array(starts.prefix(ranges.count)) + Array(repeating: .greatestFiniteMagnitude, count: max(0, ranges.count - starts.count))
            }
        }

        private var insetUpdate: DispatchWorkItem?

        /// Keep the column readable: centre it and cap its measure on wide windows. Changing the inset
        /// relays out the whole text, so during a live resize it waits for the frames to settle.
        @objc func frameChanged() {
            guard let tv = textView else { return }
            retarget(widthChanged: tv.bounds.width != lastWidth)
            lastWidth = tv.bounds.width
            let inset = max(44, (tv.bounds.width - 720) / 2)
            guard abs(tv.textContainerInset.width - inset) > 0.5 else { return }
            insetUpdate?.cancel()
            let work = DispatchWorkItem { [weak self, weak tv] in
                guard let self, let tv else { return }
                let inset = max(44, (tv.bounds.width - 720) / 2)
                if abs(tv.textContainerInset.width - inset) > 0.5 {
                    tv.textContainerInset = NSSize(width: inset, height: 40)
                    // Layout starts over: put the spoken word back where it was.
                    if self.current >= 0, self.follow { self.keepVisible(self.ranges[self.current], force: true) }
                }
            }
            insetUpdate = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (tv.textStorage?.length ?? 0 > 200_000 ? 0.25 : 0.08), execute: work)
        }

        private func index(for t: Double) -> Int {   // binary search on start times
            var lo = 0, hi = starts.count - 1, ans = -1
            while lo <= hi {
                let mid = (lo + hi) / 2
                if starts[mid] <= t { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
            }
            return ans
        }

        /// Speed reading went over the text. Nothing here can be seen, so the highlight stays where it
        /// is and the glide stops: no recolouring, no display-link scrolling under the overlay.
        func cover() {
            guard !covered else { return }
            covered = true
            stopGlide()
        }

        func highlight(time t: Double) {
            guard let tv = textView, let lm = tv.layoutManager, !ranges.isEmpty else { return }
            let i = index(for: t)
            let uncovered = covered
            covered = false
            guard i != current || uncovered else { return }
            let jumped = current >= 0 && abs(i - current) > 1     // a seek / click, not the narration advancing
            // Colours are the layout manager's temporary attributes, not the text storage's: they only
            // affect drawing, so moving the highlight never invalidates layout — editing the storage
            // did, and a seek across a whole book relaid out every page up to it.
            if current >= 0 { lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: ranges[current]) }
            // The spaces between words are recoloured too, which is invisible — and it makes a seek
            // across the whole book one attribute run instead of one edit per word.
            if i > current {
                let from = ranges[max(0, current)].location
                lm.addTemporaryAttribute(.foregroundColor, value: Self.doneColor, forCharacterRange: NSRange(location: from, length: ranges[i].location - from))
            } else if i < current {
                let from = ranges[max(0, i)].location
                lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: from, length: NSMaxRange(ranges[current]) - from))
            }
            if i >= 0 {
                lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: ranges[i])
                lm.addTemporaryAttribute(.backgroundColor, value: Self.highlight, forCharacterRange: ranges[i])
            }
            current = i
            if i >= 0 {
                if jumped || uncovered { follow = true; resumeFollow?.cancel(); resumeFollow = nil }
                // Back from speed reading the narration may be pages on: land on the word at once
                // rather than gliding in from where the text was left.
                keepVisible(ranges[i], force: uncovered)
            }
        }

        // MARK: Following

        // The view glides with the narration instead of turning a page whenever the word nears the
        // bottom. The spoken line is held about 38% down the view, and the goal moves on with each
        // word (in proportion to how far along its line the word sits), so the text rises at reading
        // pace. A display link eases the scroll towards that goal every frame, which irons the
        // word-by-word steps and the line breaks into one continuous motion.
        private var scrollGoal: CGFloat?
        private var scrollLink: CADisplayLink?
        private var lastFrame: CFTimeInterval = 0
        /// How quickly the scroll catches up with the goal: about two thirds of the way in this many seconds.
        private static let glide: Double = 0.32

        /// Where the reading line sits in the document: the word's line, plus how far along it the word is.
        private func readingY(_ range: NSRange) -> CGFloat? {
            guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer, range.location < (tv.textStorage?.length ?? 0) else { return nil }
            let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return nil }
            let line = lm.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let used = lm.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let word = lm.boundingRect(forGlyphRange: glyphs, in: tc)
            guard line.height > 0, line.height < 400, line.minY.isFinite else { return nil }   // not laid out yet
            let along = used.width > 0 ? min(1, max(0, (word.minX - used.minX) / used.width)) : 0
            return line.minY + along * line.height + tv.textContainerOrigin.y
        }

        /// The scroll position that puts a word on the reading line.
        private func goal(for range: NSRange) -> CGFloat? {
            guard let scroll = scrollView, let tv = textView, let y = readingY(range) else { return nil }
            let visible = scroll.contentView.bounds
            // While a big document is still being laid out its frame lags behind the text, so the
            // clamp trusts the word's own position over the frame height.
            let docHeight = max(tv.bounds.height, y + 400)
            return max(0, min(y - visible.height * 0.38, docHeight - visible.height))
        }

        /// The view is resting on the spoken word or gliding to it, rather than where the reader scrolled it.
        private var onWord = false

        private func keepVisible(_ range: NSRange, force: Bool = false) {
            guard follow, !covered, let scroll = scrollView, let goal = goal(for: range) else { return }
            onWord = true
            if force { setScroll(goal); stopGlide(); return }
            // A long jump (a seek far away) starts most of the way there, so it doesn't race past pages.
            let visible = scroll.contentView.bounds
            let far = visible.height * 1.5
            if abs(goal - visible.minY) > far { setScroll(goal + (visible.minY < goal ? -far : far) / 3) }
            scrollGoal = goal
            startGlide()
        }

        private var lastWidth: CGFloat = 0
        private var retargetPending = false

        /// With non-contiguous layout the text view's height is an estimate that firms up as pages get
        /// laid out, and the lines after a page move when it does, the spoken word with them. AppKit
        /// shifts the view along with text that moves above it, but not exactly (by a line or so in
        /// a long book), and a glide keeps aiming at where the word used to be. So when the height
        /// changes while the view is on the word, the word is measured again and the view glides
        /// the rest of the way. A width change is left alone: it relays out everything, and the
        /// inset update puts the word back once the frames settle.
        /// Only while the narration plays or a glide is under way: a paused reader resting on the word
        /// may have moved off it in a way that never reaches userScrolled (a scroller-track click, say),
        /// and pulling them back would undo that. A paused view gets no layout of its own to correct.
        private func retarget(widthChanged: Bool) {
            guard !widthChanged, onWord, isPlaying || scrollGoal != nil, !retargetPending else { return }
            retargetPending = true
            // Not from inside the frame change itself: that arrives in the middle of layout, which
            // mustn't be asked about the text it's still laying out.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.retargetPending = false
                guard self.onWord, self.isPlaying || self.scrollGoal != nil, self.current >= 0, let scroll = self.scrollView,
                      let goal = self.goal(for: self.ranges[self.current]),
                      abs(goal - (self.scrollGoal ?? scroll.contentView.bounds.minY)) > 0.5 else { return }
                self.keepVisible(self.ranges[self.current])
            }
        }

        private func setScroll(_ y: CGFloat) {
            guard let scroll = scrollView else { return }
            scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        private func startGlide() {
            guard let scroll = scrollView else { return }
            guard scrollLink == nil else { return }
            lastFrame = 0
            let link = scroll.displayLink(target: self, selector: #selector(glideStep(_:)))
            link.add(to: .main, forMode: .common)
            scrollLink = link
        }

        private func stopGlide() {
            scrollGoal = nil
            scrollLink?.invalidate(); scrollLink = nil    // a link holds on to its target, so it goes when idle
        }

        @objc private func glideStep(_ link: CADisplayLink) {
            guard let scroll = scrollView, let goal = scrollGoal else { stopGlide(); return }
            let now = link.timestamp
            let dt = lastFrame == 0 ? link.duration : min(0.05, now - lastFrame)
            lastFrame = now
            let y = scroll.contentView.bounds.minY
            let gap = goal - y
            if abs(gap) < 0.25 { setScroll(goal); stopGlide(); return }
            setScroll(y + gap * CGFloat(1 - exp(-dt / Self.glide)))
        }

        func userScrolled() {
            stopGlide()
            follow = false
            onWord = false
            // Every scroll restarts the clock; after ten quiet seconds the narration takes over again
            // — but only if it's playing, so a paused reader stays where you left it.
            resumeFollow?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.follow = true
                if self.isPlaying, self.current >= 0 { self.keepVisible(self.ranges[self.current]) }
            }
            resumeFollow = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleBeforeFollowing, execute: work)
        }

        @objc func liveScroll() { userScrolled() }

        func tapped(charIndex: Int) {
            // Find the word whose range contains (or immediately precedes) the click.
            var lo = 0, hi = ranges.count - 1, ans = -1
            while lo <= hi {
                let mid = (lo + hi) / 2
                if ranges[mid].location <= charIndex { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
            }
            guard ans >= 0, charIndex < NSMaxRange(ranges[ans]) + 1 else { return }
            resumeFollow?.cancel(); resumeFollow = nil
            follow = true
            onWordTap?(starts[ans])
        }
    }
}

/// Reports scroll gestures so auto-follow can step aside.
final class FollowScrollView: NSScrollView {
    var onUserScroll: (() -> Void)?

    override func scrollWheel(with event: NSEvent) {
        onUserScroll?()
        super.scrollWheel(with: event)
    }
}

/// A non-editable text view that reports single clicks (not drags/selections) as word taps.
final class ReaderTextView: NSTextView {
    var onWordTap: ((Int) -> Void)?

    override func mouseDown(with event: NSEvent) {
        let before = selectedRange()
        super.mouseDown(with: event)      // runs the tracking loop; returns on mouse up
        let after = selectedRange()
        guard event.clickCount == 1, after.length == 0, before.length == 0 || after != before else { return }
        let p = convert(event.locationInWindow, from: nil)
        onWordTap?(characterIndexForInsertion(at: p))
    }

    /// Right-click offers to fix how the word under the pointer (or the selected words) is spoken.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard let phrase = phrase(at: convert(event.locationInWindow, from: nil)) else { return menu }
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

    /// The selection if the click is inside it (up to a few words), else the word under the point,
    /// without surrounding punctuation.
    private func phrase(at point: NSPoint) -> String? {
        let text = string as NSString
        guard text.length > 0 else { return nil }
        let idx = min(characterIndexForInsertion(at: point), text.length - 1)
        let sel = selectedRange()
        var range: NSRange
        if sel.length > 0, NSLocationInRange(idx, sel) || idx == NSMaxRange(sel) {
            range = sel
        } else {
            var lo = idx, hi = idx
            let ws = CharacterSet.whitespacesAndNewlines
            func isSpace(_ i: Int) -> Bool { ws.contains(UnicodeScalar(text.character(at: i)) ?? " ") }
            if isSpace(idx) { return nil }
            while lo > 0 && !isSpace(lo - 1) { lo -= 1 }
            while hi < text.length - 1 && !isSpace(hi + 1) { hi += 1 }
            range = NSRange(location: lo, length: hi - lo + 1)
        }
        return Self.speakable(text.substring(with: range))
    }

    /// `text` as a word to look up: without the punctuation around it or a possessive, and no longer
    /// than a few words.
    static func speakable(_ text: String) -> String? {
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
            .subtracting(CharacterSet(charactersIn: "ʾʿ'’-"))
        var phrase = text.trimmingCharacters(in: trim)
        phrase = phrase.replacingOccurrences(of: "’s", with: "").replacingOccurrences(of: "'s", with: "")
        let words = phrase.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, words.count <= 4, phrase.count <= 60 else { return nil }
        return words.joined(separator: " ")
    }

    /// Player keys. SwiftUI's shortcuts normally catch these first; this is the fallback when the
    /// text view is first responder, so space never page-scrolls the text instead of pausing.
    var onPlayerKey: ((PlayerKey) -> Void)?
    enum PlayerKey { case playPause, back, forward, previousParagraph, nextParagraph }
    /// Scrolling from the keyboard (Page Down, End, ⌘↓…) or by dragging a selection past the edge
    /// is the reader looking around, just like the scroll wheel, so auto-follow steps aside for it too.
    var onUserScroll: (() -> Void)?

    override func doCommand(by selector: Selector) {
        let name = NSStringFromSelector(selector)
        if name.hasPrefix("scroll") || name.hasPrefix("page") || name.hasPrefix("move") { onUserScroll?() }
        super.doCommand(by: selector)
    }

    override func autoscroll(with event: NSEvent) -> Bool {
        let scrolled = super.autoscroll(with: event)
        if scrolled { onUserScroll?() }
        return scrolled
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 49: onPlayerKey?(.playPause)              // space
        case 123: onPlayerKey?(.back)                  // ←
        case 124: onPlayerKey?(.forward)               // →
        case 126: onPlayerKey?(.previousParagraph)     // ↑
        case 125: onPlayerKey?(.nextParagraph)         // ↓
        default: super.keyDown(with: event)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }
}
