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
    private static let version = 5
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
                let folder = preview.deletingLastPathComponent()
                if source == .spreadsheet {
                    // Quick Look clips a cell's text at the column's width, as Excel shows it; on paper
                    // (and in the narration) the whole text is wanted, so cells wrap instead.
                    let css = """
                        table, col { width: auto !important; }
                        td { white-space: normal !important; max-width: 300px; }
                        td > div { width: auto !important; overflow: visible !important; white-space: normal !important; }
                        """
                    try await printSheets(preview, to: tmp, css: css)
                } else {
                    // Quick Look's page is taller than a printed one, which left a blank page behind.
                    try await WebPrinter().pages(html: preview, readAccess: folder, to: tmp,
                                                 css: "body > div { min-height: 0 !important; overflow: visible !important; }")
                }
            }
        case .webPage:
            progress("Laying out the page…")
            // Scripts are off, so hide the "please turn on JavaScript" notices pages keep for that.
            try await WebPrinter().pages(html: url, readAccess: url.deletingLastPathComponent(), to: tmp,
                                         css: "noscript { display: none !important; } pre { white-space: pre-wrap !important; }")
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

    /// A workbook's preview is a row of tabs over a frame showing one sheet, which would print as just
    /// the first screenful of the first sheet. So each sheet's own page is printed, and they're joined.
    @MainActor
    private static func printSheets(_ preview: URL, to out: URL, css: String) async throws {
        let folder = preview.deletingLastPathComponent()
        let html = (try? String(contentsOf: preview, encoding: .utf8)) ?? ""
        let tab = #/class="TabViewItem[^"]*">\s*<div class="TabHeader">.*?</div>\s*<a href="([^"/]+)"/#
        var sheets = html.matches(of: tab).map { folder.appendingPathComponent(String($0.1)) }
        if sheets.isEmpty { sheets = [preview] }
        let joined = PDFDocument()
        var parts: [PDFDocument] = []                          // pages belong to these until written
        for (i, sheet) in sheets.enumerated() {
            let part = out.deletingLastPathComponent().appendingPathComponent("sheet-\(UUID().uuidString).pdf.tmp")
            defer { try? FileManager.default.removeItem(at: part) }
            try await WebPrinter().pages(html: sheet, readAccess: folder, to: part, css: css, fitWidth: true)
            guard let data = try? Data(contentsOf: part), let doc = PDFDocument(data: data) else { continue }
            // An empty sheet would only add a blank page.
            let text = (doc.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let pictured = (try? String(contentsOf: sheet, encoding: .utf8))?.contains("<img") ?? false
            if text.isEmpty && !pictured && !(joined.pageCount == 0 && i == sheets.count - 1) { continue }
            parts.append(doc)
            for p in 0..<doc.pageCount {
                if let page = doc.page(at: p) { joined.insert(page, at: joined.pageCount) }
            }
        }
        guard joined.pageCount > 0, withExtendedLifetime(parts, { joined.write(to: out) }) else {
            throw Failure(message: "That spreadsheet couldn't be laid out.")
        }
    }

    // MARK: Text system

    /// RTF, RTFD, OpenDocument and friends, a text view to a page, as TextEdit wraps to page.
    @MainActor
    private static func printText(_ url: URL, to out: URL) throws {
        var attrs: NSDictionary? = nil
        let text: NSAttributedString
        do {
            let types: [String: NSAttributedString.DocumentType] =
                ["rtf": .rtf, "rtfd": .rtfd, "odt": .openDocument, "wordml": .wordML]
            var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [:]
            if let type = types[url.pathExtension.lowercased()] { options[.documentType] = type }
            text = try NSAttributedString(url: url, options: options, documentAttributes: &attrs)
        } catch {
            throw Failure(message: "That document couldn't be opened: \(error.localizedDescription)")
        }
        // Printing one long view would leave each page holding its neighbours' lines, clipped out of
        // sight, and they would be read twice.
        if let pages = paginate(text) {
            guard pages.write(to: out) else { throw Failure(message: "That document couldn't be laid out.") }
            return
        }
        // Something that fits no page (a very tall picture): print it, repeats and all, rather than lose text.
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

    /// Each page drawn from its own view holding only its own lines; nil if not everything fits.
    @MainActor
    private static func paginate(_ text: NSAttributedString) -> PDFDocument? {
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let size = NSSize(width: paper.width - 2 * margin, height: paper.height - 2 * margin)
        let joined = PDFDocument()
        var parts: [PDFDocument] = []                          // pages belong to these until written
        var laid = 0
        while laid < layout.numberOfGlyphs || joined.pageCount == 0 {
            let container = NSTextContainer(size: size)
            layout.addTextContainer(container)
            let view = NSTextView(frame: NSRect(origin: .zero, size: paper), textContainer: container)
            view.isVerticallyResizable = false
            view.isHorizontallyResizable = false
            view.textContainerInset = NSSize(width: margin, height: margin)
            view.appearance = NSAppearance(named: .aqua)
            let range = layout.glyphRange(for: container)
            guard range.length > 0, let part = PDFDocument(data: view.dataWithPDF(inside: view.bounds)),
                  let page = part.page(at: 0) else { return nil }
            laid = NSMaxRange(range)
            parts.append(part)
            joined.insert(page, at: joined.pageCount)
        }
        // Written out in full while `parts` still holds the pages.
        guard let data = withExtendedLifetime(parts, { joined.dataRepresentation() }),
              let written = PDFDocument(data: data), holds(written.string ?? "", text.string) else { return nil }
        return written
    }

    /// Whether every letter and digit of `text` can be found on the pages (a table row taller than the
    /// room left can be cut off without the layout saying so).
    private static func holds(_ pages: String, _ text: String) -> Bool {
        func counts(_ s: String) -> [Unicode.Scalar: Int] {
            var n: [Unicode.Scalar: Int] = [:]
            for c in s.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars
            where CharacterSet.alphanumerics.contains(c) { n[c, default: 0] += 1 }
            return n
        }
        let found = counts(pages)
        return counts(text).allSatisfy { found[$0.key, default: 0] >= $0.value }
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
///
/// The file is someone else's, so it is only drawn: its scripts don't run, nothing is fetched from
/// the network, and it can't go anywhere else (another file, or another app's link).
@MainActor
private final class WebPrinter: NSObject, WKNavigationDelegate {
    private var web: WKWebView!
    private var window: NSWindow!
    private var loaded: CheckedContinuation<Void, Error>?
    private var printed: CheckedContinuation<Bool, Never>?
    private var mayLoad = false

    private func load(_ html: URL, readAccess: URL, width: CGFloat, inWindow: Bool) async throws {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.preferences.shouldPrintBackgrounds = true
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false     // ours still runs
        let archive = html.pathExtension.lowercased() == "webarchive" ? try? Data(contentsOf: html) : nil
        cfg.userContentController.add(try await Self.offline(archive: archive))
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 1000), configuration: cfg)
        web.navigationDelegate = self
        // Printing wants the view in a window; this one is never shown. Slides are captured without
        // one: in a hidden window WebKit may never paint a large slide background.
        if inWindow {
            window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = web
        }
        let timeout = Task { [weak self] in
            try await Task.sleep(for: .seconds(60))
            self?.web.stopLoading()
            self?.settle(WebRendition.Failure(message: "That page took too long to lay out."))
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            loaded = c
            mayLoad = true
            if let data = archive {
                web.load(data, mimeType: "application/x-webarchive", characterEncodingName: "utf-8", baseURL: html)
            } else {
                web.loadFileURL(html, allowingReadAccessTo: readAccess)
            }
        }
        // The pictures, decoded, so none is missing from the PDF. A "lazy" one far down the page is
        // never fetched off screen, and waiting for it would never end.
        await run("""
            for (const i of document.images) i.loading = 'eager';
            await Promise.all([...document.images].map(i => i.decode().catch(() => 0))); return 1
            """)
    }

    /// One of our own scripts (the page's never run), given up on after `seconds`.
    @discardableResult
    private func run(_ script: String, _ arguments: [String: Any] = [:], seconds: Double = 20) async -> Any? {
        await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
            var answered = false
            func answer(_ value: Any?) {
                if !answered { answered = true; c.resume(returning: value) }
            }
            web.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { answer(try? $0.get()) }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                answer(nil)
            }
        }
    }

    /// Blocks every network address. A web archive carries its own pictures and styles under their
    /// web addresses, so exactly those are let through (they come out of the file, not the network).
    private static func offline(archive: Data?) async throws -> WKContentRuleList {
        func rule(_ filter: String, _ action: String, only types: [String]? = nil) -> [String: Any] {
            var trigger: [String: Any] = ["url-filter": filter]
            trigger["resource-type"] = types
            return ["trigger": trigger, "action": ["type": action]]
        }
        let block = ["^https?://", "^wss?://", "^ftp://"].map { rule($0, "block") }
        // Not every kind of request is answered from the archive (a preconnect goes out), so only these.
        let drawn = ["image", "style-sheet", "font", "media", "svg-document"]
        var allow: [[String: Any]] = []
        if let archive, let plist = try? PropertyListSerialization.propertyList(from: archive, format: nil) as? [String: Any],
           let resources = plist["WebSubresources"] as? [[String: Any]] {
            var seen: Set<String> = [], length = 0
            for case let url as String in resources.prefix(3000).map({ $0["WebResourceURL"] as Any })
            where url.utf8.count <= 2000 && url.allSatisfy(\.isASCII) && url.lowercased().hasPrefix("http") {
                // A crafted archive must not be able to make this list huge.
                guard length < 300_000, seen.insert(url).inserted else { continue }
                length += url.utf8.count
                var pattern = "^"
                for c in url {
                    if #".*+?()[]{}|^$\"#.contains(c) { pattern.append("\\") }
                    pattern.append(c)
                }
                allow.append(rule(pattern + "$", "ignore-previous-rules", only: drawn))
            }
        }
        func compile(_ rules: [[String: Any]], _ id: String) async throws -> WKContentRuleList? {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
            return try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: id, encodedContentRuleList: json)
        }
        if !allow.isEmpty, let list = try? await compile(block + allow, "offline-archive") { return list }
        guard let list = try await compile(block, "offline") else {     // no rules, no loading
            throw WebRendition.Failure(message: "That page couldn't be laid out safely.")
        }
        return list
    }

    /// Only the file itself is loaded: no frames, redirects, or links that open other apps.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard mayLoad, action.targetFrame?.isMainFrame == true else { return .cancel }
        mayLoad = false
        return .allow
    }

    private func settle(_ error: Error?) {
        guard let c = loaded else { return }
        loaded = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { settle(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { settle(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        settle(error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        settle(WebRendition.Failure(message: "That page couldn't be laid out."))
    }

    /// One page per slide, each exactly the slide (Quick Look's HTML draws every slide as a
    /// `div.slide` of the presentation's size).
    func slides(html: URL, readAccess: URL, to out: URL) async throws {
        try await load(html, readAccess: readAccess, width: 1000, inWindow: false)
        let rects = await run("""
            return [...document.querySelectorAll('div.slide')].map(d => {
                const r = d.getBoundingClientRect(); return [r.left + scrollX, r.top + scrollY, r.width, r.height] })
            """) as? [[Double]] ?? []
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
    func pages(html: URL, readAccess: URL, to out: URL, css: String? = nil, fitWidth: Bool = false) async throws {
        // WebKit lays a printed page out 1.25× wider than the paper: the text column then matches a page's.
        try await load(html, readAccess: readAccess, width: 504 * 1.25, inWindow: true)
        if let css {
            await run("const s = document.createElement('style'); s.textContent = css; document.head.appendChild(s); return 1",
                      ["css": css])
        }
        // Some 4,000 pages: past that it is a broken or hostile file, and printing it takes minutes.
        if let height = await run("return document.documentElement.scrollHeight") as? Double, height > 3_500_000 {
            throw WebRendition.Failure(message: "That document is too long to lay out. Save it as a PDF and drop that here.")
        }
        // Something wider than the page (a many-column sheet, a fixed-width web page) would be cut off:
        // lay it out at its own width on a proportionally bigger page.
        var wide: CGFloat?
        if fitWidth, let w = await run("return document.documentElement.scrollWidth") as? Double,
           w > Double(web.frame.width) + 1 {
            wide = CGFloat(min(w, 6000))
            web.setFrameSize(NSSize(width: wide!, height: web.frame.height))
            window.setContentSize(web.frame.size)
        }
        try await printPages(to: out, contentWidth: wide)
    }

    private func printPages(to out: URL, contentWidth: CGFloat?) async throws {
        let info = WebRendition.printInfo(to: out)
        if let contentWidth {
            let width = max(612, contentWidth / 1.25 + 108)
            info.paperSize = NSSize(width: width, height: width * 792 / 612)
        }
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
