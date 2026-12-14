import AppKit
import Foundation
import PDFKit

/// Scanned PDFs have pictures of pages and no text. The engine reports which pages came back empty
/// (`scanned_pages`); this renders each one and reads it with the same on-device Vision OCR the
/// browser capture uses, so those pages narrate like any other.
enum PDFScan {
    struct Page { var clean: [String]; var all: [String] }

    /// The pages still to be read, shared by all the workers: each takes the next one when it's free, so
    /// the order can change while they run. The chosen pages come first, in reading order, then the rest.
    final class Queue: @unchecked Sendable {
        enum Next { case page(Int), wait, done }
        private let lock = NSLock()
        private var first: [Int] = []
        private var rest: [Int]

        init(_ pages: [Int], first selection: IndexSet) {
            rest = pages.sorted()
            prioritize(selection)
        }

        /// The selection changed: what's left of it goes to the front.
        func prioritize(_ selection: IndexSet) {
            lock.withLock {
                let left = (first + rest).sorted()
                first = left.filter { selection.contains($0) }
                rest = left.filter { !selection.contains($0) }
            }
        }

        /// The next page to read. With `holdingRest`, the unchosen pages wait (`.wait`) rather than come out.
        func next(holdingRest: Bool) -> Next {
            lock.withLock {
                if !first.isEmpty { return .page(first.removeFirst()) }
                if rest.isEmpty { return .done }
                return holdingRest ? .wait : .page(rest.removeFirst())
            }
        }

        var onlyRestLeft: Bool { lock.withLock { first.isEmpty } }
    }

    /// The first time an app reads text with Vision, macOS compiles the recognition models for the
    /// Neural Engine and caches the result for that app: about 45 s on an M-series Mac, again after
    /// each update of the app. After that a page takes a fraction of a second. Reading one line of
    /// sample text gets the compile done before anyone is waiting on a scan: at launch, and again as
    /// soon as a book turns out to have scanned pages (if the launch one hasn't run yet). Once
    /// compiled it's about 0.2 s and 20–30 MB.
    /// A warm-up has finished, so the models are compiled: a page that's slow now is just a slow page.
    static var isWarm: Bool { warmth.isWarm }

    static func warmUp(priority: TaskPriority = .userInitiated) {
        guard warmth.begin() else { return }
        Task.detached(priority: priority) {
            defer { warmth.end() }
            guard let image = sampleText() else { return }
            _ = try? Capture.ocr(image)
        }
    }

    private static let warmth = Warmth()

    /// Whether a warm-up is under way or was done lately (the models stay in for a while after).
    private final class Warmth: @unchecked Sendable {
        private let lock = NSLock()
        private var running = false
        private var doneAt: Date?
        func begin() -> Bool {
            lock.withLock {
                if running { return false }
                if let doneAt, Date().timeIntervalSince(doneAt) < 300 { return false }
                running = true
                return true
            }
        }
        func end() { lock.withLock { running = false; doneAt = Date() } }
        var isWarm: Bool { lock.withLock { !running && doneAt != nil } }
    }

    /// A line of dark text on white, enough for Vision to go through every stage it uses on a page.
    private static func sampleText() -> CGImage? {
        let size = CGSize(width: 640, height: 96)
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: size))
        let text = NSAttributedString(string: "Reading the scanned pages", attributes: [
            .font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black])
        ctx.textPosition = CGPoint(x: 16, y: 30)
        CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
        return ctx.makeImage()
    }

    /// OCR the queue's pages, a few at a time: each takes Vision a second or two, and the Mac has the
    /// cores for several. While `holdsRest` says so (a narration is being generated), the pages that
    /// weren't chosen wait, so they don't slow it down. As each page finishes, `onPage` gets its text
    /// (nil if nothing could be read) along with how many are done, so callers can fill pages in and
    /// show progress as they go.
    static func ocr(path: String, queue: Queue, total: Int, priority: TaskPriority = .userInitiated,
                    holdsRest: @escaping @MainActor @Sendable () -> Bool = { false },
                    onPage: @escaping @MainActor (_ page: Int, _ text: Page?, _ done: Int, _ total: Int) -> Void = { _, _, _, _ in })
        async -> [Int: Page] {
        guard total > 0 else { return [:] }
        let workers = max(1, min(total, ProcessInfo.processInfo.activeProcessorCount / 2, 4))
        let (stream, sink) = AsyncStream.makeStream(of: (Int, Page?).self)
        let producer = Task.detached(priority: priority) {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<workers {
                    group.addTask(priority: priority) {
                        // A PDFDocument per worker: PDFKit can't render one document from several threads.
                        let doc = PDFDocument(url: URL(fileURLWithPath: path))
                        while !Task.isCancelled {
                            let held = queue.onlyRestLeft ? await holdsRest() : false
                            switch queue.next(holdingRest: held) {
                            case .done: return
                            case .wait: try? await Task.sleep(for: .seconds(1))
                            case .page(let p):
                                // Each page's bitmap and Vision's buffers are autoreleased (~23 MB a page):
                                // drain them per page, or a long scan holds gigabytes until the end.
                                let text = autoreleasepool { doc.flatMap { read($0, p) } }
                                sink.yield((p, text))
                                await Task.yield()     // a cancel (another file opened) lands between pages
                            }
                        }
                    }
                }
            }
            sink.finish()
        }
        var out: [Int: Page] = [:]
        var done = 0
        await withTaskCancellationHandler {
            for await (p, page) in stream {
                done += 1
                if let page { out[p] = page }
                await onPage(p, page, done, total)
            }
        } onCancel: { producer.cancel() }
        return out
    }

    private static func read(_ doc: PDFDocument, _ p: Int) -> Page? {
        guard let page = doc.page(at: p - 1), let image = render(page),
              let lines = try? Capture.ocr(image), !lines.isEmpty else { return nil }
        if let halves = spread(lines, aspect: Double(image.width) / Double(max(1, image.height))) {
            // Each book page is read as a page of its own, left then right; a sentence that runs on
            // from one to the other is re-joined like any page break.
            return Page(clean: halves.flatMap { Capture.linesToParagraphs(bookFurnitureRemoved($0)) },
                        all: halves.flatMap { Capture.linesToParagraphs($0, clean: false) })
        }
        return Page(clean: Capture.linesToParagraphs(lines), all: Capture.linesToParagraphs(lines, clean: false))
    }

    // MARK: Two-page spreads

    /// A scan of an open book often has two book pages side by side on one landscape page; read top
    /// to bottom, their lines interleave. When the lines leave a clear vertical gutter near the middle
    /// with a fair share of the text on each side, this returns each side's lines, with x rescaled
    /// to 0…1 across that side so it reads like a page of its own. nil for anything else.
    static func spread(_ lines: [Capture.Line], aspect: Double) -> [[Capture.Line]]? {
        guard aspect >= 1.2 else { return nil }
        let solid = lines.filter { $0.text.count >= 20 }        // margin numbers and specks don't block a gutter
        let total = solid.reduce(0) { $0 + $1.text.count }
        guard total >= 400 else { return nil }
        let lo = 0.38, hi = 0.62
        // The widest stretch of the middle band no line crosses.
        var cuts: [(Double, Double)] = solid.filter { $0.x1 > lo && $0.x0 < hi }.map { l in (max(lo, l.x0), min(hi, l.x1)) }
        cuts.sort { $0.0 < $1.0 }
        cuts.append((hi, hi))
        var edge = lo, widest = 0.0, gutter: Double? = nil
        for (x0, x1) in cuts {
            if x0 - edge > widest { widest = x0 - edge; gutter = (edge + x0) / 2 }
            edge = max(edge, x1)
        }
        guard let g = gutter, widest >= 0.02 else { return nil }
        let left = solid.filter { $0.x1 <= g }.reduce(0) { $0 + $1.text.count }
        let right = solid.filter { $0.x0 >= g }.reduce(0) { $0 + $1.text.count }
        guard Double(min(left, right)) >= 0.2 * Double(total) else { return nil }
        func side(_ isLeft: Bool) -> [Capture.Line] {
            let (a, b) = isLeft ? (0.0, g) : (g, 1.0)
            return lines.filter { (($0.x0 + $0.x1) / 2 < g) == isLeft }.map { l in
                var l = l
                l.x0 = (l.x0 - a) / (b - a); l.x1 = (l.x1 - a) / (b - a)
                return l
            }
        }
        return [side(true), side(false)]
    }

    /// One book page of a spread, without what a book prints around the text: the running head at
    /// the top with the folio at one end ("10 Meditations on First Philosophy", "Meditation One 11",
    /// "xxii Introduction", which OCR may read as "X:Xll"), the same at the foot, and the short
    /// numbered references in the margin beside the column (Adam–Tannery's "19", "AT VIII, 1"), which
    /// would otherwise land in the middle of a sentence. Page numbers are left to `linesToParagraphs`.
    static func bookFurnitureRemoved(_ lines: [Capture.Line]) -> [Capture.Line] {
        let wide = lines.filter { $0.text.count >= 40 }
        guard wide.count >= 4 else { return lines }
        let col0 = Capture.median(wide.map(\.x0)), col1 = Capture.median(wide.map(\.x1))
        let marginRef = { (l: Capture.Line) in
            l.text.count <= 14 && l.text.contains { $0.isNumber } && (l.x1 <= col0 + 0.01 || l.x0 >= col1 - 0.01)
        }
        var kept = lines.filter { !marginRef($0) }.sorted { $0.y < $1.y }
        let folio = #"^\s*(\d{1,4}|[ivxlcIVXLC:;.]{2,8})\s+\S|\S\s+(\d{1,4}|[ivxlc]{2,8})\s*$"#
        // The top (or bottom) row, which Vision may have read as several pieces ("10" … "Meditations…").
        func row(_ edge: Capture.Line) -> [Capture.Line] {
            kept.filter { abs($0.y - edge.y) < 0.6 * max($0.h, edge.h) }.sorted { $0.x0 < $1.x0 }
        }
        func isHead(_ r: [Capture.Line]) -> Bool {
            let text = r.map(\.text).joined(separator: " ")
            return text.split(separator: " ").count <= 10 && text.range(of: folio, options: .regularExpression) != nil
        }
        if let top = kept.first, top.y < 0.1 {
            let r = row(top)
            if isHead(r) { kept.removeAll { l in r.contains { $0.y == l.y && $0.x0 == l.x0 } } }
        }
        if let foot = kept.last, foot.y + foot.h > 0.9 {
            let r = row(foot)
            if isHead(r) { kept.removeAll { l in r.contains { $0.y == l.y && $0.x0 == l.x0 } } }
        }
        return kept
    }

    /// The page as a bitmap about 2400 px on its long side — enough for Vision to read body text from a phone scan.
    private static func render(_ page: PDFPage) -> CGImage? {
        let b = page.bounds(for: .mediaBox)
        guard b.width > 0, b.height > 0 else { return nil }
        let scale = min(6, max(1, 2400 / max(b.width, b.height)))
        let size = CGSize(width: (b.width * scale).rounded(), height: (b.height * scale).rounded())
        return page.thumbnail(of: size, for: .mediaBox).cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}
