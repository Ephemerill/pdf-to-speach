import AppKit
import CryptoKit
import PDFKit
import WebKit

/// Office documents, RTF, OpenDocument text, web pages and HEIC photos, laid out into a PDF that
/// looks like the original (the *rendition*, kept in the books cache like an EPUB's).
///
/// - Word, PowerPoint and Excel files go through Quick Look, which turns them into HTML the way
///   Finder's preview shows them (slides at their real size, with their pictures and backgrounds),
///   and WebKit draws that HTML into a PDF: a page per slide, or Letter pages for a document.
/// - RTF and OpenDocument text are laid out by the text system, as TextEdit would print them.
/// - Web pages saved to disk are printed by WebKit.
///
/// The PDF has real text in it, so the engine reads it like any PDF and the reader can find each
/// spoken word on the page.
enum WebRendition {
    enum Source: Equatable, Sendable {
        case word, slides, spreadsheet, richText, webPage, picture

        var label: String {
            switch self {
            case .word: return "Word"
            case .slides: return "Slides"
            case .spreadsheet: return "Spreadsheet"
            case .richText: return "Document"
            case .webPage: return "Web Page"
            case .picture: return "Image"
            }
        }
        var noun: String {
            switch self {
            case .word: return "Word document"
            case .slides: return "presentation"
            case .spreadsheet: return "spreadsheet"
            case .richText: return "document"
            case .webPage: return "web page"
            case .picture: return "picture"
            }
        }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Bump when renditions are made differently, so cached ones are rebuilt.
    private static let version = 3
    /// US Letter with ¾" margins, for documents (slides keep their own size).
    private static let paper = NSSize(width: 612, height: 792)
    private static let margin: CGFloat = 54

    /// The file laid out as a PDF in `cacheDir`, made once and reused while the file is unchanged.
    @MainActor
    static func make(_ url: URL, source: Source, cacheDir: URL, progress: @escaping (String) -> Void) async throws -> URL {
        let out = cacheDir.appendingPathComponent(signature(url) + ".pdf")
        let fm = FileManager.default
        if fm.fileExists(atPath: out.path) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: out.path)   // recently used
            return out
        }
        let work = fm.temporaryDirectory.appendingPathComponent("narrate-layout-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let tmp = out.appendingPathExtension("tmp")

        switch source {
        case .word, .slides, .spreadsheet:
            progress(source == .slides ? "Drawing the slides…" : "Laying out the pages…")
            let preview = try await quickLook(url, into: work)
            if preview.pathExtension.lowercased() == "pdf" {
                try fm.copyItem(at: preview, to: tmp)
            } else if source == .slides {
                try await WebPrinter().slides(html: preview, readAccess: preview.deletingLastPathComponent(), to: tmp)
            } else {
                // Quick Look clips a cell's text at the column's width, as Excel shows it; on paper
                // (and in the narration) the whole text is wanted, so cells wrap instead.
                let css = source == .spreadsheet ? """
                    table, col { width: auto !important; }
                    td { white-space: normal !important; max-width: 300px; }
                    td > div { width: auto !important; overflow: visible !important; white-space: normal !important; }
                    """ : nil
                try await WebPrinter().pages(html: preview, readAccess: preview.deletingLastPathComponent(), to: tmp, css: css)
            }
        case .webPage:
            progress("Laying out the page…")
            try await WebPrinter().pages(html: url, readAccess: url.deletingLastPathComponent(), to: tmp)
        case .richText:
            progress("Laying out the pages…")
            try printText(url, to: tmp)
        case .picture:
            try picture(url, to: tmp)
        }
        guard let doc = PDFDocument(url: tmp), doc.pageCount > 0 else {
            try? fm.removeItem(at: tmp)
            throw Failure(message: "That \(source.noun) came out blank — it may be empty or damaged.")
        }
        try? fm.removeItem(at: out)
        try fm.moveItem(at: tmp, to: out)
        return out
    }

    private static func signature(_ url: URL) -> String {
        let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .totalFileSizeKey])
        let size = v?.fileSize ?? v?.totalFileSize ?? 0
        let date = v?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let key = "\(url.resolvingSymlinksInPath().path)|\(size)|\(date)|web\(version)"
        return SHA256.hash(data: Data(key.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Quick Look

    /// The file's Quick Look preview, written out by `qlmanage` (the same converter Finder's
    /// preview uses): an HTML page with its pictures beside it, or occasionally a PDF.
    private static func quickLook(_ url: URL, into dir: URL) async throws -> URL {
        // qlmanage names its output after the file; a plain name avoids any trouble with odd characters.
        let input = dir.appendingPathComponent("document." + url.pathExtension.lowercased())
        try FileManager.default.copyItem(at: url, to: input)
        let out = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
            p.arguments = ["-p", "-o", out.path, input.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            // A file Quick Look chokes on mustn't hang the app: give it two minutes.
            let deadline = Date().addingTimeInterval(120)
            while p.isRunning, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
            if p.isRunning { p.terminate() }
        }.value
        let preview = out.appendingPathComponent(input.lastPathComponent + ".qlpreview")
        for name in ["Preview.html", "Preview.pdf"] {
            let f = preview.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: f.path) { return f }
        }
        throw Failure(message: "macOS couldn't open that file to lay it out. If it opens in Word or PowerPoint, save it as a PDF and drop that here.")
    }

    // MARK: Text system

    /// RTF, RTFD, OpenDocument and friends, paginated by an NSTextView as TextEdit prints them.
    @MainActor
    private static func printText(_ url: URL, to out: URL) throws {
        var attrs: NSDictionary? = nil
        let text: NSAttributedString
        do {
            text = try NSAttributedString(url: url, options: [:], documentAttributes: &attrs)
        } catch {
            throw Failure(message: "That document couldn't be opened: \(error.localizedDescription)")
        }
        let width = paper.width - 2 * margin
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        view.isRichText = true
        view.textContainer?.widthTracksTextView = true
        view.textStorage?.setAttributedString(text)
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        view.sizeToFit()
        let info = printInfo(to: out)
        info.topMargin = margin; info.bottomMargin = margin; info.leftMargin = margin; info.rightMargin = margin
        let op = NSPrintOperation(view: view, printInfo: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        guard op.run() else { throw Failure(message: "That document couldn't be laid out.") }
    }

    fileprivate static func printInfo(to out: URL) -> NSPrintInfo {
        let info = NSPrintInfo()
        info.paperSize = paper
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = out
        return info
    }

    // MARK: Pictures

    /// A HEIC photo (MuPDF doesn't read those) as a one-page PDF; its words are read with OCR.
    private static func picture(_ url: URL, to out: URL) throws {
        guard let image = NSImage(contentsOf: url), let page = PDFPage(image: image) else {
            throw Failure(message: "That picture couldn't be opened.")
        }
        let doc = PDFDocument()
        doc.insert(page, at: 0)
        guard doc.write(to: out) else { throw Failure(message: "That picture couldn't be laid out.") }
    }
}

/// An off-screen WebKit view that loads one HTML file and prints it to a PDF.
@MainActor
private final class WebPrinter: NSObject, WKNavigationDelegate {
    private var web: WKWebView!
    private var window: NSWindow!
    private var loaded: CheckedContinuation<Void, Error>?
    private var printed: CheckedContinuation<Bool, Never>?

    private func load(_ html: URL, readAccess: URL, width: CGFloat, inWindow: Bool) async throws {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.preferences.shouldPrintBackgrounds = true
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 1000), configuration: cfg)
        web.navigationDelegate = self
        // Printing wants the view in a window; this one is never shown. Slides are captured without
        // one: in a hidden window WebKit may never paint a large slide background.
        if inWindow {
            window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = web
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            loaded = c
            if html.pathExtension.lowercased() == "webarchive", let data = try? Data(contentsOf: html) {
                web.load(data, mimeType: "application/x-webarchive", characterEncodingName: "utf-8", baseURL: html)
            } else {
                web.loadFileURL(html, allowingReadAccessTo: readAccess)
            }
        }
        // The pictures, decoded, so none is missing from the PDF.
        _ = try? await web.callAsyncJavaScript(
            "await Promise.all([...document.images].map(i => i.decode().catch(() => 0))); return 1",
            contentWorld: .page)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded?.resume(); loaded = nil
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error); loaded = nil
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error); loaded = nil
    }

    /// One page per slide, each exactly the slide (Quick Look's HTML draws every slide as a
    /// `div.slide` of the presentation's size).
    func slides(html: URL, readAccess: URL, to out: URL) async throws {
        try await load(html, readAccess: readAccess, width: 1000, inWindow: false)
        let rects = try await web.callAsyncJavaScript("""
            return [...document.querySelectorAll('div.slide')].map(d => {
                const r = d.getBoundingClientRect(); return [r.left + scrollX, r.top + scrollY, r.width, r.height] })
            """, contentWorld: .page) as? [[Double]] ?? []
        guard !rects.isEmpty else {
            // Not slides after all: print it as a document.
            return try await pages(html: html, readAccess: readAccess, to: out)
        }
        let doc = PDFDocument()
        for r in rects where r.count == 4 && r[2] > 1 && r[3] > 1 {
            let c = WKPDFConfiguration()
            c.rect = CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
            if let data = try? await web.pdf(configuration: c), let page = PDFDocument(data: data)?.page(at: 0) {
                doc.insert(page, at: doc.pageCount)
            }
        }
        guard doc.pageCount > 0, doc.write(to: out) else {
            throw WebRendition.Failure(message: "The slides couldn't be drawn.")
        }
    }

    /// A flowing document, in Letter pages.
    func pages(html: URL, readAccess: URL, to out: URL, css: String? = nil) async throws {
        // WebKit lays a printed page out 1.25× wider than the paper: the text column then matches a page's.
        try await load(html, readAccess: readAccess, width: 504 * 1.25, inWindow: true)
        if let css {
            _ = try? await web.callAsyncJavaScript(
                "const s = document.createElement('style'); s.textContent = css; document.head.appendChild(s); return 1",
                arguments: ["css": css], contentWorld: .page)
        }
        try await printPages(to: out)
    }

    private func printPages(to out: URL) async throws {
        let info = WebRendition.printInfo(to: out)
        info.topMargin = 54; info.bottomMargin = 54; info.leftMargin = 54; info.rightMargin = 54
        let op = web.printOperation(with: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        op.view?.frame = web.bounds
        let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            printed = c
            op.runModal(for: window, delegate: self, didRun: #selector(printDone(_:success:context:)), contextInfo: nil)
        }
        guard ok else { throw WebRendition.Failure(message: "That document couldn't be laid out.") }
    }

    @objc private func printDone(_ op: NSPrintOperation, success: Bool, context: UnsafeMutableRawPointer?) {
        printed?.resume(returning: success); printed = nil
    }
}
