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
        return Page(clean: Capture.linesToParagraphs(lines), all: Capture.linesToParagraphs(lines, clean: false))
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
