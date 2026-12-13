import Foundation
import PDFKit

/// Writes some pages of a PDF out as a new PDF ("Save Pages as PDF…"): the pages themselves,
/// untouched, plus bookmarks for the chapters that start inside them so the shorter file still has
/// a table of contents.
enum PDFTrim {
    struct Failure: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    /// Returns how many pages were written. Slow for big books, so call it off the main thread.
    static func write(_ x: PDFExtract, to dest: URL) throws -> Int {
        guard let src = PDFDocument(url: URL(fileURLWithPath: x.path)) else {
            throw Failure("Couldn't open \(x.name) — has it been moved or deleted?")
        }
        if src.isLocked { throw Failure("\(x.name) is password-protected, so its pages can't be copied.") }

        let out = PDFDocument()
        var newIndex: [Int: Int] = [:]          // source page (1-based) → page index in `out`
        for p in x.pages where p >= 1 && p <= src.pageCount {
            guard let page = src.page(at: p - 1)?.copy() as? PDFPage else { continue }
            out.insert(page, at: out.pageCount)
            newIndex[p] = out.pageCount - 1
        }
        guard out.pageCount > 0 else { throw Failure("None of those pages could be copied.") }

        // Chapters whose first page made it in, nested by level like the original.
        let root = PDFOutline()
        var stack: [(level: Int, node: PDFOutline)] = [(0, root)]
        for e in x.outline {
            // (Close the levels first: an entry left out mustn't adopt what follows its level.)
            while stack.count > 1, stack[stack.count - 1].level >= e.level { stack.removeLast() }
            // (Rows for pages the book has no entry for are the chooser's, not the book's bookmarks.)
            guard !e.loose, let i = newIndex[e.first], let page = out.page(at: i) else { continue }
            let item = PDFOutline()
            item.label = e.title
            item.destination = PDFDestination(page: page, at: CGPoint(x: 0, y: page.bounds(for: .mediaBox).maxY))
            let parent = stack[stack.count - 1].node
            parent.insertChild(item, at: parent.numberOfChildren)
            stack.append((e.level, item))
        }
        if root.numberOfChildren > 0 { out.outlineRoot = root }

        var attrs = src.documentAttributes ?? [:]
        attrs[PDFDocumentAttribute.titleAttribute] = (dest.lastPathComponent as NSString).deletingPathExtension
        attrs[PDFDocumentAttribute.creatorAttribute] = "Fenrir"
        out.documentAttributes = attrs

        // Write next to the destination and move into place, so a failed write never leaves half a file.
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).pdf")
        guard out.write(to: tmp) else {
            try? FileManager.default.removeItem(at: tmp)
            throw Failure("Couldn't write the PDF there — is the folder writable?")
        }
        if FileManager.default.fileExists(atPath: dest.path) {
            _ = try FileManager.default.replaceItemAt(dest, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: dest)
        }
        return out.pageCount
    }
}
