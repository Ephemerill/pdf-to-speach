import AppKit
import Foundation
import PDFKit

/// Scanned PDFs have pictures of pages and no text. The engine reports which pages came back empty
/// (`scanned_pages`); this renders each one and reads it with the same on-device Vision OCR the
/// browser capture uses, so those pages narrate like any other.
enum PDFScan {
    struct Page { var clean: [String]; var all: [String] }

    /// OCR the given 1-based pages, a few at a time: each takes Vision a second or two, and the Mac has
    /// the cores for several. As each page finishes, `onPage` gets its text (nil if nothing could be
    /// read) along with how many are done, so callers can fill pages in and show progress as they go.
    static func ocr(path: String, pages: [Int], priority: TaskPriority = .userInitiated,
                    onPage: @escaping @MainActor (_ page: Int, _ text: Page?, _ done: Int, _ total: Int) -> Void = { _, _, _, _ in })
        async -> [Int: Page] {
        guard !pages.isEmpty else { return [:] }
        let workers = max(1, min(pages.count, ProcessInfo.processInfo.activeProcessorCount / 2, 4))
        // Round-robin slices with a PDFDocument per worker: PDFKit can't render one document from several threads.
        let slices = (0..<workers).map { w in stride(from: w, to: pages.count, by: workers).map { pages[$0] } }
        let (stream, sink) = AsyncStream.makeStream(of: (Int, Page?).self)
        let producer = Task.detached(priority: priority) {
            await withTaskGroup(of: Void.self) { group in
                for slice in slices {
                    group.addTask(priority: priority) {
                        let doc = PDFDocument(url: URL(fileURLWithPath: path))
                        for p in slice {
                            if Task.isCancelled { return }
                            sink.yield((p, doc.flatMap { read($0, p) }))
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
                await onPage(p, page, done, pages.count)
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
