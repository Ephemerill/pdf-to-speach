import AppKit
import Foundation
import Observation
import os
import PDFKit
import UniformTypeIdentifiers

let log = Logger(subsystem: "com.narrate.app", category: "app")

/// All app state. The views render it; it drives the engine, the downloader, the browser and the player.
@Observable @MainActor
final class AppModel {
    static let shared = AppModel()

    enum Source: String, CaseIterable, Identifiable {
        case pdf = "PDF", text = "Text", link = "Link"     // .pdf: any file with pages (see DocumentKind)
        var id: String { rawValue }
    }

    /// The standard voices' readiness. Documents can be opened and set up in every state but
    /// `.failed` (the engine reads PDFs without any model); only generating waits for `.ready`.
    enum Status: Equatable {
        case starting
        case downloading            // first launch: the Kokoro voices are coming down in the background (see `kokoro`)
        case loading
        case ready
        case failed(String)

        var isReady: Bool { self == .ready }
    }

    struct GenerationProgress: Equatable {
        var label: String? = nil
        var done = 0, total = 0
        var seconds = 0.0
        var eta: Double? = nil
        var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
    }

    // Engine / setup
    var status: Status = .starting
    var ffmpegAvailable = false
    /// The engine can write HE-AAC (Apple's encoder, on every Mac): M4A then, at under half an MP3's size.
    var aacAvailable = false
    /// M4A is only offered when it really comes out as M4A: without Apple's encoder the engine
    /// writes MP3 for it.
    var formats: [String] { aacAvailable ? ["m4a", "mp3", "wav"] : ["mp3", "wav"] }

    // Input
    var source: Source = .pdf
    var document: SourceDocument?
    var pastedText = ""
    var linkText = ""
    /// The page-range field on the document card ("6-13, 24-50"); applied on submit.
    var rangesText = ""
    var isExtracting = false
    /// Picture-only pages of the open PDF (a scan, a cover, an illustration) that are still being read
    /// with OCR in the background. The book opens without waiting for them.
    var ocrPending = IndexSet()
    var ocrTotal = 0
    /// All the pages this OCR run reads, done or not: with `ocrPending`, how far it has got.
    private(set) var ocrPages = IndexSet()
    /// No scanned page has come back yet, a while after starting: Vision is still loading its models.
    private(set) var ocrStarting = false
    private var ocrTask: Task<Void, Never>?
    /// Those pages in the order they'll be read: the chosen ones first.
    private var ocrQueue: PDFScan.Queue?
    /// Generating has to wait: some of the chosen pages haven't been read yet.
    var waitsForOCR: Bool {
        guard let d = document, d.isPDF else { return false }
        return ocrPending.rangeView.contains { d.selection.intersects(integersIn: $0) }
    }
    var extractLabel = "Opening…"
    /// How far the engine is through the file's pages (or an EPUB's chapters), when it can tell:
    /// the home screen's orb fills its ring with it.
    var extractDone: Int?
    var extractTotal: Int?
    var extractUnit = "pages"

    var showVoicePicker = false

    // Options (remembered between launches)
    var voiceID = UserDefaults.standard.string(forKey: "voice") ?? "am_fenrir" {
        didSet { UserDefaults.standard.set(voiceID, forKey: "voice") }
    }
    /// New audiobooks are made at the voice's own pace; listening faster or slower is the player's
    /// speed control. (Settings used to have a reading speed baked into the file.)
    let speed = 1.0
    /// Until one is picked in Settings: M4A, the smallest (MP3 if this Mac can't write it).
    var format = UserDefaults.standard.string(forKey: "format") ?? "m4a" {
        didSet { UserDefaults.standard.set(format, forKey: "format") }
    }
    /// PDFs: leave out page numbers, running heads and footnotes (and the note marks in the text).
    var skipNotes = UserDefaults.standard.object(forKey: "skipNotes") as? Bool ?? true {
        didSet { UserDefaults.standard.set(skipNotes, forKey: "skipNotes"); document?.skipsNotes = skipNotes }
    }

    /// Generate on two threads instead of every core: about half the speed for a third of the CPU,
    /// so the Mac stays cool and quiet and the battery lasts. Takes effect from the next chunk.
    var lowPower = UserDefaults.standard.bool(forKey: "lowPowerGeneration") {
        didSet {
            guard lowPower != oldValue else { return }
            UserDefaults.standard.set(lowPower, forKey: "lowPowerGeneration")
            if engineUp { engine.send("power", ["low": lowPower]) }
            // The speed so far no longer says how long the rest will take: measure afresh, from the
            // first chunk made at the new setting (the one in the works finishes at the old speed).
            if isGenerating { realtimeFactor = nil; remeasure = true }
        }
    }
    /// Start measuring the speed again at the next chunk.
    private var remeasure = false

    // Work in flight
    var isGenerating = false {
        didSet { if !isGenerating { realtimeFactor = nil; synthesisStart = nil } }
    }
    var progress = GenerationProgress()
    /// How many seconds of audio the engine is making per second right now ("5.4× real time"): only
    /// chunks it synthesized count, not ones it found already made. nil until there's enough to tell.
    private(set) var realtimeFactor: Double?
    /// Audio synthesized by the current job, and when its synthesis began (its plan arrived).
    private var synthesizedSeconds = 0.0
    private var synthesisStart: Date?
    var isCapturing = false
    var captureLabel = "Capturing…"
    var loadingSampleID: String?

    // Output
    var timeline: Timeline?          // what the reader shows (streams in during generation)
    let search = BookSearch()        // search inside the book in the reader
    var narration: Narration?        // the finished, encoded file (nil until generation completes)
    var showReader = false
    private var chunkDir: URL?

    // Library
    /// Every audiobook made, and the policy keeping the audio folder small.
    let library = Library(folder: AppModel.audiobooksDir, index: AppModel.supportDir.appendingPathComponent("library.json"))
    /// Presents the Library sheet (hosted at the window root, so it opens over home and the reader alike).
    var showLibrary = false
    /// Opening another book now would abandon the one being generated.
    var canOpenLibraryItems: Bool { !isGenerating && !isPreparingRemake }
    /// A re-make is reading its sidecar (a moment), before it shows as generating.
    private(set) var isPreparingRemake = false
    /// A sidecar being read to reopen it: its audio is protected from the policy meanwhile.
    private var opening: String?
    /// When the open book last counted as played (touching the library on every tick would be wasteful).
    private var lastPlayTouch = Date.distantPast

    // Feedback
    var toast: (text: String, isError: Bool)?
    /// Opens one of the app's `Window` scenes by id; the root view hands this in (it lives in the SwiftUI environment).
    var openWindow: (String) -> Void = { _ in }

    /// Replaced by a fresh one on "Try Again" (a Process can only be launched once).
    private(set) var engine = Engine()
    let player = Player()
    let samplePlayer = SamplePlayer()
    let browser = BrowserController()
    let updater = Updater()
    let kokoro = ModelPack.kokoro(in: AppModel.modelDir)
    /// The engine process is up: PDFs can be read even while the voices are still downloading.
    private(set) var engineUp = false
    /// Generate was pressed before the voices were ready: start as soon as they are.
    var generateWhenReady = false
    /// Voice previews live on disk (Application Support/Narrate/samples/<key>/), rendered once per voice
    /// in the background right after the engine comes up, so pressing play is instant from then on.
    private var sampleKey = "default"
    private var sampleJobs: [String: Task<URL, Error>] = [:]
    private var prewarmTask: Task<Void, Never>?
    private(set) var cachedSampleIDs: Set<String> = []
    private var toastTask: Task<Void, Never>?
    private var started = false
    private var pendingOpen: [URL] = [] { didSet { isWaitingForEngine = !pendingOpen.isEmpty } }
    /// Something was opened before the engine was up; it opens as soon as it is.
    private(set) var isWaitingForEngine = false

    // MARK: - Locations

    static let supportDir: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Narrate")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static let modelDir = supportDir.appendingPathComponent("models")
    /// Where finished audiobooks are written. Nothing is saved into the user's own folders unless
    /// they export it; the library's policy removes audio that isn't being listened to (the text stays).
    static let audiobooksDir: URL = {
        let dir = supportDir.appendingPathComponent("Audiobooks")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// EPUBs laid out into pages, as PDFs (the engine writes them; the page picker, OCR and Save as
    /// PDF read them). Re-made whenever needed, so they're a cache: unused ones go after two weeks.
    nonisolated static let booksCacheDir: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Narrate").appendingPathComponent("Books")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// The engine touches a rendition each time its book is opened, so the modification date says when
    /// it was last used.
    nonisolated private static func pruneBooksCache() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
        let files = (try? fm.contentsOfDirectory(at: booksCacheDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var removed = 0
        for f in files {
            let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            // Leftovers of an interrupted layout go at once; renditions once they're unused.
            if f.lastPathComponent.hasSuffix(".tmp") ? date < Date().addingTimeInterval(-3600) : date < cutoff {
                if (try? fm.removeItem(at: f)) != nil { removed += 1 }
            }
        }
        if removed > 0 { log.info("pruned \(removed) laid-out books and documents from the cache") }
    }

    /// The embedded Python runtime and engine script (overridable for development runs outside the bundle).
    static var pythonURL: URL {
        if let p = ProcessInfo.processInfo.environment["NARRATE_PYTHON"] { return URL(fileURLWithPath: p) }
        return Bundle.main.resourceURL!.appendingPathComponent("python/bin/python3")
    }
    static var engineScriptURL: URL {
        if let p = ProcessInfo.processInfo.environment["NARRATE_ENGINE"] { return URL(fileURLWithPath: p) }
        return Bundle.main.resourceURL!.appendingPathComponent("engine/narrate_engine.py")
    }

    // MARK: - Startup

    func start() {
        guard !started else { return }
        started = true
        Self.removeHighQualityLeftovers()
        Task.detached(priority: .background) { Self.pruneBooksCache() }
        library.load()
        Self.removeStaleChunkFolders()
        browser.onDownloadedPDF = { [weak self] file in
            self?.showToast("Saved the \(file.pathExtension.uppercased()) to Downloads.", isError: false)
            self?.openPDF(file, kind: DocumentKind(url: file) ?? .pdf)
        }
        Task { await bootstrap() }
        // Get OCR ready in the background (see PDFScan.warmUp): a moment's work when it already is,
        // and the first launch after an update does its long compile here rather than on a scan.
        // Not when the Mac or Fenrir is set to save power: then it waits for the first scanned page.
        Task {
            try? await Task.sleep(for: .seconds(5))
            guard !lowPower, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
            PDFScan.warmUp(priority: .utility)
        }
    }

    /// The engine starts straight away — it reads PDFs without any model — and the voices download
    /// in the background meanwhile on first launch. Only generating has to wait for them.
    private func bootstrap() async {
        log.info("bootstrap: python=\(Self.pythonURL.path, privacy: .public) engine=\(Self.engineScriptURL.path, privacy: .public)")
        do {
            engine.onExit = { [weak self] code in
                Task { @MainActor in
                    guard let self, self.engineUp else { return }
                    self.engineUp = false
                    self.status = .failed("The narration engine stopped (exit \(code)). See engine.log in Application Support.")
                }
            }
            try engine.start(python: Self.pythonURL, script: Self.engineScriptURL, modelDir: Self.modelDir,
                             log: Self.supportDir.appendingPathComponent("engine.log"))
            let hello = try await engine.call("hello")
            log.info("bootstrap: hello ok, ffmpeg=\(hello["ffmpeg"] as? Bool ?? false)")
            ffmpegAvailable = hello["ffmpeg"] as? Bool ?? false
            aacAvailable = hello["aac"] as? Bool ?? false
            if !formats.contains(format) { format = "mp3" }
            if let key = hello["sample_key"] as? String { sampleKey = key }
            if lowPower { engine.send("power", ["low": true]) }      // before the model loads, so it loads once
            engineUp = true
            let queued = pendingOpen; pendingOpen = []
            if !queued.isEmpty { open(queued) }
            if kokoro.isReady {
                await loadVoices()
            } else {
                log.info("bootstrap: downloading the voices in the background")
                status = .downloading
                kokoro.onReady = { [weak self] in Task { await self?.loadVoices() } }
                kokoro.download()
            }
        } catch {
            log.error("bootstrap failed: \(error.localizedDescription, privacy: .public)")
            status = .failed(error.localizedDescription)
        }
    }

    private func loadVoices() async {
        do {
            status = .loading
            _ = try await engine.call("warm_up")
            log.info("bootstrap: engine ready")
            status = .ready
            prewarmSamples()
            if generateWhenReady { generateWhenReady = false; generate() }
        } catch {
            log.error("warm_up failed: \(error.localizedDescription, privacy: .public)")
            status = .failed(error.localizedDescription)
        }
    }

    func retrySetup() {
        prewarmTask?.cancel(); prewarmTask = nil
        sampleJobs.removeAll()
        engineUp = false
        engine.onExit = nil
        engine.stop()
        engine = Engine()
        status = .starting
        started = false
        start()
    }

    /// 2.5–2.6 had a "High Quality" option (Fish Audio S2 Pro, a 6.7 GB download). It's gone: free
    /// the space its model, voice references and samples took, wherever an older version left them.
    private static func removeHighQualityLeftovers() {
        let fm = FileManager.default
        var removed: [String] = []
        for dir in [modelDir.appendingPathComponent("fish-s2-pro"), supportDir.appendingPathComponent("fish-references")]
        where fm.fileExists(atPath: dir.path) {
            if (try? fm.removeItem(at: dir)) != nil { removed.append(dir.lastPathComponent) }
        }
        let samples = supportDir.appendingPathComponent("samples")
        for key in (try? fm.contentsOfDirectory(atPath: samples.path)) ?? [] {
            let dir = samples.appendingPathComponent(key)
            for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix("hq-") {
                try? fm.removeItem(at: dir.appendingPathComponent(f))
            }
        }
        UserDefaults.standard.removeObject(forKey: "quality")
        if !removed.isEmpty { log.info("removed high quality leftovers: \(removed.joined(separator: ", "), privacy: .public)") }
    }

    // MARK: - Opening things

    func open(_ urls: [URL]) {
        dismissOpenPanel()
        log.info("open: \(urls.map(\.lastPathComponent).joined(separator: ", "), privacy: .public) status=\(String(describing: self.status), privacy: .public)")
        showLibrary = false                     // what was opened comes to the front (a text-only sidecar reopens it)
        // Files opened from Finder before the engine is up (e.g. double-clicking a PDF at launch): wait for it.
        if !engineUp, urls.contains(where: { DocumentKind(url: $0) != nil }) {
            pendingOpen = urls
            return
        }
        guard leaveReader() else { return }
        // A link dragged in from a browser.
        if let web = urls.first(where: { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }) {
            readArticle(web.absoluteString); return
        }
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if url.lastPathComponent.lowercased().hasSuffix(".narrate.json") { reopen(sidecar: url); return }
            if let kind = DocumentKind(url: url) { openPDF(url, kind: kind); return }
            if ["mp3", "m4a", "wav"].contains(ext) {
                let sidecar = url.deletingPathExtension().appendingPathExtension("narrate.json")
                if FileManager.default.fileExists(atPath: sidecar.path) { reopen(sidecar: sidecar); return }
            }
        }
        let ext = urls.first?.pathExtension.lowercased() ?? ""
        let message = switch ext {
        case "kfx": "Kindle books from the Kindle app are copy-protected, so they can't be read aloud."
        case "key", "pages", "numbers": "Export it from \(ext == "key" ? "Keynote" : ext == "pages" ? "Pages" : "Numbers") as a PDF or PowerPoint/Word file, then drop that here."
        default: "Drop \(DocumentKind.summary), a link, or an audiobook Fenrir made earlier."
        }
        showToast(message, isError: true)
    }

    /// A new document arrived while the reader was showing an earlier audiobook: go back to the
    /// setup screen so it can be looked over (and pages chosen) instead of loading behind the reader.
    /// A generation in progress is never thrown away by an accidental drop.
    private func leaveReader() -> Bool {
        guard showReader else { return true }
        if isGenerating {
            showToast("An audiobook is still being generated — cancel it first (⌘N) to open something else.", isError: true)
            return false
        }
        closeReader()
        return true
    }

    /// ⌘V on the home screen: read whatever is on the clipboard. Files copied in Finder open as if
    /// dropped; a lone web address is read as a link; anything else with words in it is the text.
    func pasteFromClipboard() {
        guard !isExtracting, !isCapturing, !isWaitingForEngine else { return }
        dismissOpenPanel()
        let pb = NSPasteboard.general
        if let files = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
            open(files); return
        }
        let raw = pb.string(forType: .string)
            ?? (pb.readObjects(forClasses: [NSURL.self]) as? [URL])?.first?.absoluteString ?? ""
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains(where: \.isLetter) || text.contains(where: \.isNumber) else {
            showToast("Nothing to read on the clipboard. Copy a link or some text, or drop a file here.", isError: true)
            return
        }
        guard leaveReader() else { return }
        if let link = Self.link(in: text) { readArticle(link); return }
        pastedText = raw
        useText(detectLink: false)          // "notes.txt" is text here, whatever it looks like
    }

    /// The clipboard's text as a link, if that's all it is: "https://…", "www.…", or a bare
    /// "example.com/path" (maybe in <…> or quotes). One word with a dot ("notes.txt", "e.g.") stays text.
    static func link(in text: String) -> String? {
        let s = text.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'“”‘’").union(.whitespacesAndNewlines))
        guard let url = BrowserController.webURL(from: s) else { return nil }
        let lower = s.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.") { return s }
        let common: Set<String> = ["com", "org", "net", "edu", "gov", "io", "co", "uk", "us", "ca", "au", "de", "fr", "nl",
                                   "eu", "info", "ac", "app", "dev", "me", "ly", "news", "blog", "jp", "in", "nz", "ie", "ch", "se"]
        if url.path.count > 1 || common.contains(url.host?.split(separator: ".").last.map(String.init)?.lowercased() ?? "") { return s }
        return nil
    }

    /// The open panel while it's up: choosing again brings it forward instead of opening a second one.
    @ObservationIgnored private var openPanel: NSOpenPanel?

    func chooseFile() {
        if let openPanel { openPanel.makeKeyAndOrderFront(nil); return }
        let panel = NSOpenPanel()
        // Apple Books keeps EPUBs as folders ("org.idpf.epub-folder"); they show as files here when that
        // type is known, and are opened like any EPUB.
        panel.allowedContentTypes = DocumentKind.contentTypes + [.mp3, .wav, UTType(filenameExtension: "m4a") ?? .audio, .json]
        panel.message = "Choose a document — PDF, EPUB, Word, PowerPoint, text… — or an audiobook Fenrir made earlier"
        // Not runModal: a modal loop holds up the main actor, so a document already being read (its OCR,
        // its page count) would stall until the panel closed.
        openPanel = panel
        panel.begin { [weak self] response in
            guard let self, self.openPanel === panel else { return }   // closed for a drop or a paste
            self.openPanel = nil
            if response == .OK, let url = panel.url { self.open([url]) }
        }
    }

    /// Something was dropped or pasted while the open panel is up: that wins, and the panel goes, so
    /// a file picked in it afterwards isn't quietly ignored.
    private func dismissOpenPanel() {
        guard let panel = openPanel else { return }
        openPanel = nil
        panel.cancel(nil)
    }

    /// Read the whole file once — every page's text plus its chapters — then let the user pick pages.
    /// Anything but a PDF is laid out into pages first, as a PDF kept in the cache (by the engine, or
    /// for Office documents and web pages by `WebRendition`), and from then on is handled exactly
    /// like a PDF.
    func openPDF(_ url: URL, kind: DocumentKind = .pdf) {
        guard !isExtracting, leaveReader() else { return }
        isExtracting = true
        extractLabel = "Opening…"
        extractDone = nil; extractTotal = nil; extractUnit = "pages"
        source = .pdf
        let engine = engine
        Task {
            defer { isExtracting = false }
            do {
                // Office documents and web pages are laid out here (the engine has no WebKit).
                var rendition: String? = nil, slides = false
                if case .web(let source) = kind {
                    rendition = try await WebRendition.make(url, source: source, cacheDir: Self.booksCacheDir) { label in
                        self.extractLabel = label
                    }.path
                    slides = source == .slides
                }
                let label = kind.label
                // The reply is every page's text: turning it into Swift strings and counting its words
                // takes the better part of a second on a long book, so that happens off the main thread.
                let read = try await Task.detached(priority: .userInitiated) {
                    var request: Engine.JSON = ["path": url.path, "cache_dir": Self.booksCacheDir.path]
                    if let rendition { request["rendition"] = rendition; request["slides"] = slides; request["format"] = label }
                    let r = try await engine.call("extract", request) { p in
                        let label = p["label"] as? String
                        let done = p["done"] as? Int, total = p["total"] as? Int, unit = p["unit"] as? String
                        let scanned = p["scanned"] as? Int ?? 0
                        // The first scanned page: get OCR ready while the rest of the book is read.
                        if scanned > 0 { PDFScan.warmUp() }
                        Task { @MainActor in
                            if let label { self.extractLabel = label }
                            if let done, let total, total > 0 {
                                self.extractDone = done; self.extractTotal = total; self.extractUnit = unit ?? "pages"
                            }
                        }
                    }
                    return Self.document(fromExtract: r, url: url)
                }.value
                guard let (doc, scanned) = read else {
                    showToast("No readable text found in that \(kind.noun).", isError: true); return
                }
                setDocument(doc)
                if !scanned.isEmpty, let pdf = doc.pdfPath { readPictures(path: pdf, pages: scanned) }
                let outline = doc.outline
                if !outline.isEmpty, doc.pages > 30 {
                    // Count chapters, not parts or the section headings inside them.
                    let n = outline.chapterCount
                    let found = n > 1 ? "Found \(n) chapters" : "Found the chapters"
                    showToast("\(found) — tick the ones you want, or choose pages.", isError: false)
                }
            } catch {
                // The engine's and the layout's errors are already sentences ("This EPUB is copy-protected…").
                let message = error.localizedDescription
                showToast(kind != .pdf && message.hasSuffix(".") ? message : "Couldn't read that \(kind.noun): \(message)",
                          isError: true)
            }
        }
    }

    /// The engine's `extract` reply as a document, plus its picture-only pages. nil when there's nothing to read.
    nonisolated private static func document(fromExtract r: Engine.JSON, url: URL) -> (SourceDocument, [Int])? {
        let blocks = r["page_blocks"] as? [[String]] ?? []
        var allBlocks = r["page_blocks_all"] as? [[String]] ?? []
        if allBlocks.count != blocks.count { allBlocks = blocks }
        // Pages that are only pictures (a scan, a cover, a cartoon) are read with on-device OCR
        // after the book is open, so there's no wait to start choosing pages and a voice.
        let scanned = (r["scanned_pages"] as? [Int] ?? []).filter { blocks.indices.contains($0 - 1) }
        guard blocks.contains(where: { !$0.isEmpty }) || allBlocks.contains(where: { !$0.isEmpty }) || !scanned.isEmpty else {
            return nil
        }
        let outline = (r["outline"] as? [[String: Any]] ?? []).enumerated().map { i, e in
            OutlineEntry(id: i, title: e["title"] as? String ?? "Untitled", level: e["level"] as? Int ?? 1,
                         first: e["first"] as? Int ?? 1, last: e["last"] as? Int ?? 1)
        }.withLoosePages(total: blocks.count)
        let format = switch r["format"] as? String ?? "pdf" { case "pdf": "PDF"; case "epub": "EPUB"; case let f: f }
        let doc = SourceDocument(pdfName: r["name"] as? String ?? url.lastPathComponent, path: url.path,
                                 pageBlocks: blocks, allBlocks: allBlocks, outline: outline,
                                 outlineSource: r["outline_source"] as? String ?? "none",
                                 format: format, pdfPath: r["pdf"] as? String ?? url.path)
        return (doc, scanned)
    }

    func useText(detectLink: Bool = true) {
        // Someone pasted a link into the text box: treat it as one.
        if detectLink, BrowserController.webURL(from: pastedText) != nil { readArticle(pastedText); return }
        let paras = pastedText.components(separatedBy: #"\n\s*\n"#, regex: true)
            .map { $0.replacing(regex: #"\s+"#, with: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !paras.isEmpty else { showToast("Paste some text first.", isError: true); return }
        let title = paras[0].count > 60 ? String(paras[0].prefix(60)) + "…" : paras[0]
        setDocument(SourceDocument(name: title, path: nil, pages: 0, paragraphs: paras, method: nil))
    }

    /// OCR the picture-only pages in the background, filling each in as it's read. A Generate pressed
    /// meanwhile waits only if it needs one of those pages, and starts by itself once they're in.
    /// The chosen pages are read first; the rest wait while a narration is being generated.
    private func readPictures(path: String, pages: [Int]) {
        ocrPending = IndexSet(pages); ocrTotal = pages.count
        ocrPages = IndexSet(pages); ocrStarting = false
        let queue = PDFScan.Queue(pages, first: document?.selection ?? [])
        ocrQueue = queue
        // If no page is back after a moment and Vision's models may still be compiling (no warm-up
        // has finished), or nothing at all is back after a long while, the ring says it's getting
        // ready rather than look stuck. A dense page can take a second or two even when warm.
        Task {
            for wait in [1.2, 4.8] {
                try? await Task.sleep(for: .seconds(wait))
                guard ocrQueue === queue, ocrPending.count == ocrPages.count, !ocrPending.isEmpty else { return }
                if !PDFScan.isWarm || wait > 2 { ocrStarting = true; return }
            }
        }
        ocrTask = Task {
            let found = await PDFScan.ocr(path: path, queue: queue, total: pages.count,
                                          holdsRest: { self.isGenerating }) { p, text, _, _ in
                // Cancelled (another file, or this one again): pages still in the pipe belong to the old one.
                guard !Task.isCancelled, self.document?.pdfPath == path else { return }
                if let text { self.document?.fillPage(p, clean: text.clean, all: text.all) }
                self.ocrPending.remove(p)
                self.ocrStarting = false
                if self.generateWhenReady, self.canGenerate { self.generateWhenReady = false; self.generate() }
            }
            guard !Task.isCancelled, document?.pdfPath == path else { return }
            ocrPending = []; ocrStarting = false
            if found.isEmpty, document?.words == 0 {
                showToast("No readable text found — the scanned pages couldn't be read.", isError: true)
                clearDocument()
            }
        }
    }

    private func stopReadingPictures() {
        ocrTask?.cancel(); ocrTask = nil; ocrQueue = nil
        ocrPending = []; ocrTotal = 0; ocrPages = []; ocrStarting = false
        if generateWhenReady, status.isReady { generateWhenReady = false }
    }

    private func setDocument(_ doc: SourceDocument) {
        stopReadingPictures()
        generateWhenReady = false           // a Generate queued for the last document isn't for this one
        var doc = doc
        doc.skipsNotes = skipNotes
        document = doc
        rangesText = doc.isPDF ? doc.rangesText : ""
    }

    func clearDocument() { stopReadingPictures(); generateWhenReady = false; document = nil; rangesText = "" }

    // MARK: - Choosing pages

    /// Commit whatever is typed in the ranges field ("6-13, 24-50").
    func applyRanges() {
        guard let doc = document, doc.isPDF else { return }
        let text = rangesText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { document?.selection = IndexSet(1...doc.pages); selectionChanged(); return }
        guard let set = SourceDocument.parseRanges(text, pages: doc.pages) else {
            showToast("Type page ranges like 6-13, 24-50.", isError: true); return
        }
        document?.selection = set
        selectionChanged()
    }

    func setPages(_ set: IndexSet) {
        guard let doc = document, doc.isPDF else { return }
        document?.selection = set.intersection(IndexSet(1...doc.pages))
        selectionChanged()
    }

    func selectAllPages() { if let doc = document, doc.isPDF { setPages(IndexSet(1...doc.pages)) } }
    func clearPages() { setPages([]) }

    func select(_ range: ClosedRange<Int>, _ on: Bool) {
        guard var doc = document, doc.isPDF else { return }
        if on { doc.selection.insert(integersIn: range) } else { doc.selection.remove(integersIn: range) }
        setPages(doc.selection)
    }

    func setSelected(_ entry: OutlineEntry, _ on: Bool) { select(entry.pages, on) }

    /// Show the new selection in the ranges field, and read whichever of its pages are still scans first.
    private func selectionChanged() {
        rangesText = document?.rangesText ?? ""
        if let d = document { ocrQueue?.prioritize(d.selection) }
    }

    func openPagePicker() {
        guard document?.isPDF == true else { return }
        openWindow("pages")
    }

    /// Open a finished audiobook in the reader. The sidecar is read off the main thread (a long book's
    /// is megabytes), and its audio is protected from the library's policy from this moment on.
    func reopen(sidecar: URL, announce: Bool = true) {
        guard opening == nil else { return }
        let id = sidecar.lastPathComponent
        let inLibrary = sidecar.deletingLastPathComponent().standardizedFileURL.path == library.folder.path
        opening = id
        syncProtected()
        Task {
            defer { opening = nil; syncProtected() }
            do {
                let n = try await Task.detached(priority: .userInitiated) { try Narration.load(sidecar: sidecar) }.value
                // Something else started meanwhile (a generation, another book): leave it be.
                guard !isGenerating, !showReader else { return }
                narration = n
                script = nil
                try openReader(Timeline(narration: n))
                if inLibrary {
                    // Opening it counts as playing it, for the policy.
                    if library.item(id) != nil { library.touch(id) } else { library.record(sidecar: sidecar, narration: n) }
                }
                if announce { showToast("Reopened an audiobook Fenrir made earlier. Drop a document to make a new one.", isError: false) }
            } catch let error as CocoaError where error.code == .fileNoSuchFile && inLibrary {
                // The sidecar is there but its audio isn't: the policy removed it. The Library can make it again.
                let title = library.item(id)?.title ?? Library.stem(of: id, voice: "")
                showLibrary = true
                library.load()
                showToast("The audio for “\(title)” was removed to save space. Its text is kept, so it can be made again from the Library.", isError: false)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                showToast("Couldn't find the audio for that read-along file. Keep the two files together in one folder.", isError: true)
            } catch {
                showToast("Couldn't reopen narration: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: - Library

    /// A book from the Library: back into the reader if its audio is still here, otherwise its audio
    /// is made again.
    func openLibraryItem(_ item: LibraryItem) {
        guard canOpenLibraryItems else {
            showToast("An audiobook is still being generated. Cancel it first (⌘N) to open another.", isError: true); return
        }
        if showReader, let n = narration ?? lastNarration, n.sidecarURL.lastPathComponent == item.id {
            showLibrary = false                     // already open
            library.touch(item.id)
            return
        }
        guard item.hasAudio else { remakeAudio(item); return }
        showLibrary = false
        if showReader { closeReader() }
        reopen(sidecar: library.sidecarURL(item), announce: false)
    }

    /// Make a book's audio again from its sidecar: the same words, voice and reading speed, into the
    /// same file name, so the library entry is updated in place. It runs like any generation — the
    /// reader opens and plays while the rest is made. The voice chosen for new books doesn't change.
    func remakeAudio(_ item: LibraryItem) {
        guard canOpenLibraryItems else {
            showToast("An audiobook is still being generated. Cancel it first (⌘N) to open another.", isError: true); return
        }
        guard status.isReady else {
            showToast(status == .downloading ? "The voices are still downloading — \(Int(kokoro.fraction * 100))% so far." : "The voices are still loading.", isError: true)
            return
        }
        showLibrary = false
        if showReader { closeReader() }
        isPreparingRemake = true
        let url = library.sidecarURL(item)
        Task {
            defer { isPreparingRemake = false }
            do {
                let n = try await Task.detached(priority: .userInitiated) { try Narration.decode(sidecar: url) }.value
                // The engine split these words on whitespace, so joined by single spaces they split back
                // into exactly the same words (and the same chunks).
                let paragraphs = n.paragraphs.map { $0.map(\.text).joined(separator: " ") }.filter { !$0.isEmpty }
                guard !paragraphs.isEmpty else { showToast("There's no text in “\(item.title)” to read.", isError: true); return }
                guard !isGenerating, !showReader, status.isReady else { return }
                let voice = Voice.named(item.voiceID ?? Self.voiceID(of: n) ?? voiceID)
                var info = n.info ?? Narration.Info()
                info.pages = info.pages ?? item.pages
                info.source = info.source ?? item.source
                info.created = info.created ?? Library.iso(item.created)
                script = Script(title: n.title, paragraphs: paragraphs, folder: Self.audiobooksDir.path,
                                stem: Library.stem(of: item.id, voice: item.voice), speed: item.speed, info: info)
                cleanupChunks()
                chunkDir = Self.newChunkRoot()
                progress = GenerationProgress(label: "Warming up…")
                log.info("remakeAudio: \(item.id, privacy: .public)")
                startJob(voiceID: voice.id, startWord: 0, switching: false)
            } catch {
                showToast("Couldn't read “\(item.title)”: \(error.localizedDescription)", isError: true)
            }
        }
    }

    /// The books the policy must leave alone: what's open in the reader (and the voice it was switched
    /// from), what's being made, and what's being opened. Call after any of those change.
    private func syncProtected() {
        var ids = Set<String>()
        for n in [narration, lastNarration].compactMap({ $0 }) { ids.insert(n.sidecarURL.lastPathComponent) }
        if let j = job { ids.insert(j.output) }
        for a in abandoned.values { ids.insert(a.output) }
        if let opening { ids.insert(opening) }
        guard ids != library.protected else { return }
        let freed = !library.protected.isSubset(of: ids)
        library.protected = ids
        // A book that was open may have been due for removal meanwhile.
        if freed { library.enforce() }
    }

    /// Playback of a finished book counts as playing it, for the policy (at most every few minutes).
    private func notePlayback() {
        guard player.isPlaying, let n = narration, Date().timeIntervalSince(lastPlayTouch) > 300 else { return }
        lastPlayTouch = Date()
        library.touch(n.sidecarURL.lastPathComponent)
    }

    // MARK: - Links

    /// Paste a link, get the article: the page loads in the (possibly hidden) web view and the
    /// readable text is pulled out of it. Links to PDFs are downloaded and opened like any PDF.
    /// When there's no article to be found — a login wall, a bot check, JSTOR's page scans — the
    /// browser window opens on the page so the user can deal with it and press Capture.
    func readArticle(_ text: String? = nil) {
        let raw = text ?? linkText
        guard let url = BrowserController.webURL(from: raw) else {
            showToast("That doesn't look like a web address.", isError: true); return
        }
        guard !isCapturing else { return }
        linkText = url.absoluteString
        source = .link
        isCapturing = true
        captureLabel = "Loading page…"
        log.info("readArticle: \(url.absoluteString, privacy: .public)")
        Task {
            defer { isCapturing = false }
            do {
                switch try await browser.load(url) {
                case .pdf(let file):
                    let kind = DocumentKind(url: file) ?? .pdf
                    if !browser.isOpen { browser.park() }
                    showToast("That link is \(kind == .pdf ? "a PDF" : kind.label == "EPUB" ? "an EPUB" : "a \(kind.noun)") — saved it to Downloads.", isError: false)
                    openPDF(file, kind: kind)
                case .page:
                    captureLabel = "Reading article…"
                    await browser.settle()
                    var article = try await Article.extract(browser.webView)
                    if (article?.words ?? 0) < Article.minimumWords {   // client-rendered pages can be a beat late
                        try await Task.sleep(for: .seconds(1.5))
                        article = try await Article.extract(browser.webView)
                    }
                    guard let a = article, a.words >= Article.minimumWords else {
                        log.info("readArticle: only \(article?.words ?? 0) words, falling back to the browser")
                        openWindow("browser")
                        showToast("Couldn't find an article there. If the page needs a login, sign in here, then press Capture Page Text.", isError: true)
                        return
                    }
                    var doc = SourceDocument(name: a.title, path: nil, pages: 0, paragraphs: a.spokenParagraphs, method: "article")
                    doc.link = browser.webView.url?.absoluteString ?? url.absoluteString
                    setDocument(doc)
                    // The text is out; the page isn't needed any more (the fallbacks above show it instead).
                    if !browser.isOpen { browser.park() }
                    showToast("Read “\(a.title)” — \(a.words.formatted()) words.", isError: false)
                    NSApp.activate(ignoringOtherApps: true)
                }
            } catch {
                log.error("readArticle failed: \(error.localizedDescription, privacy: .public)")
                openWindow("browser")
                showToast("Couldn't load that link: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: - Built-in browser

    func openLink() {
        guard BrowserController.webURL(from: linkText) != nil else { return }
        openWindow("browser")
        browser.load(linkText)
    }

    /// File ▸ Open in Browser…: for pages behind a login (JSTOR, a library proxy), where the article
    /// has to be got onto the screen by hand and then captured. Opens the link on the clipboard if
    /// there is one.
    func openBrowser() {
        // Already open (signed in, on the article, maybe capturing): just bring it forward.
        if browser.isOpen || isCapturing { openWindow("browser"); return }
        if let clip = NSPasteboard.general.string(forType: .string), let link = Self.link(in: clip) {
            linkText = BrowserController.webURL(from: link)?.absoluteString ?? link
            openLink()
        } else {
            openWindow("browser")
        }
    }

    /// The browser's page only stays loaded while something is using it: the window, or a read or
    /// capture in progress.
    func parkBrowserIfUnused() {
        if !browser.isOpen && !isCapturing { browser.park() }
    }

    func capturePage() {
        guard browser.isOpen, !isCapturing else { return }
        isCapturing = true
        captureLabel = "Capturing…"
        let link = browser.webView.url?.absoluteString
        Task {
            defer { isCapturing = false; parkBrowserIfUnused() }   // the window may have been closed meanwhile
            do {
                let r = try await Capture.run(browser.webView) { label, _ in
                    Task { @MainActor in self.captureLabel = label }
                }
                guard !r.paragraphs.isEmpty else { showToast("Couldn't find readable text on that page.", isError: true); return }
                var doc = SourceDocument(name: r.title, path: nil, pages: 0, paragraphs: r.paragraphs, method: r.method)
                doc.link = link
                setDocument(doc)
                source = .link
                showToast("Captured \(r.paragraphs.count) paragraphs via \(r.method).", isError: false)
                NSApp.activate(ignoringOtherApps: true)
            } catch {
                showToast("Capture failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: - Voices

    private var sampleDir: URL { Self.supportDir.appendingPathComponent("samples/\(sampleKey)") }
    private func sampleFile(_ id: String) -> URL { sampleDir.appendingPathComponent("\(id).wav") }
    func hasSample(_ id: String) -> Bool { cachedSampleIDs.contains(id) }

    /// Preview a voice at the current speed. Instant when the
    /// sample is cached; otherwise it's rendered now (and kept), jumping the queue ahead of the
    /// background pre-render.
    func sampleVoice(_ id: String) {
        if samplePlayer.playingID == id { samplePlayer.stop(); return }
        guard status.isReady else {
            showToast(status == .downloading ? "The voices are still downloading — \(Int(kokoro.fraction * 100))% so far." : "The voices are still loading.", isError: true)
            return
        }
        Task {
            do {
                if !hasSample(id) { loadingSampleID = id }
                defer { if loadingSampleID == id { loadingSampleID = nil } }
                let url = try await ensureSample(id)
                try samplePlayer.play(url: url, id: id, rate: speed)
            } catch is CancellationError {
            } catch {
                showToast("Sample failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    private var hoverTask: Task<Void, Never>?

    /// Hovering an orb plays its sample after a beat (so sweeping across the grid doesn't fire them
    /// all); leaving it stops. Pass nil to cancel everything.
    func hoverPreview(_ id: String?, _ inside: Bool) {
        hoverTask?.cancel(); hoverTask = nil
        guard let id, inside else {
            if id == nil || samplePlayer.playingID == id { samplePlayer.stop() }
            return
        }
        if samplePlayer.playingID == id { return }
        hoverTask = Task {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, status.isReady else { return }
            do {
                if !hasSample(id) { loadingSampleID = id }
                defer { if loadingSampleID == id { loadingSampleID = nil } }
                let url = try await ensureSample(id)
                guard !Task.isCancelled else { return }
                try samplePlayer.play(url: url, id: id, rate: speed)
            } catch {}
        }
    }

    /// Render every voice's sample that isn't on disk yet, selected voice first, one at a time and
    /// only while nothing else needs the engine. Also drops caches left by older sample scripts.
    private func prewarmSamples() {
        prewarmTask?.cancel()
        let fm = FileManager.default
        try? fm.createDirectory(at: sampleDir, withIntermediateDirectories: true)
        if let dirs = try? fm.contentsOfDirectory(at: sampleDir.deletingLastPathComponent(), includingPropertiesForKeys: nil) {
            for d in dirs where d.lastPathComponent != sampleKey { try? fm.removeItem(at: d) }
        }
        let names = (try? fm.contentsOfDirectory(atPath: sampleDir.path)) ?? []
        cachedSampleIDs = Set(names.filter { $0.hasSuffix(".wav") }.map { ($0 as NSString).deletingPathExtension })
        let order = [voiceID] + Voice.all.map(\.id).filter { $0 != voiceID }
        prewarmTask = Task {
            for id in order where !hasSample(id) {
                while isGenerating || isCapturing {                 // don't compete with real work
                    try? await Task.sleep(for: .seconds(1))
                    if Task.isCancelled { return }
                }
                if Task.isCancelled || !status.isReady { return }
                _ = try? await ensureSample(id)
            }
            log.info("samples: \(self.cachedSampleIDs.count) voice previews cached")
        }
    }

    /// The on-disk sample for a voice, rendering it if needed. Concurrent callers share one render.
    private func ensureSample(_ id: String) async throws -> URL {
        let file = sampleFile(id), name = id
        if FileManager.default.fileExists(atPath: file.path) { cachedSampleIDs.insert(name); return file }
        if let job = sampleJobs[name] { return try await job.value }
        let job = Task<URL, Error> {
            defer { sampleJobs[name] = nil }
            // Write to a temp name and rename, so a half-written file is never mistaken for a sample.
            let tmp = file.appendingPathExtension("part")
            _ = try await engine.call("sample", ["voice": id, "speed": 1.0, "out": tmp.path])
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: tmp, to: file)
            cachedSampleIDs.insert(name)
            return file
        }
        sampleJobs[name] = job
        return try await job.value
    }

    // MARK: - Generation

    var canGenerate: Bool { status.isReady && document != nil && !isGenerating && !isExtracting && !isCapturing && !waitsForOCR }
    /// The voices are still coming: Generate can be pressed anyway and starts once they're in.
    var canQueueGeneration: Bool {
        guard document != nil, !isExtracting, !isCapturing, !isGenerating else { return false }
        return status == .downloading || status == .loading || status == .starting || (status.isReady && waitsForOCR)
    }

    /// What's being narrated — kept so a voice switch can narrate the same thing again.
    private struct Script {
        let title: String
        let paragraphs: [String]
        let folder: String
        let stem: String
        let speed: Double
        /// The PDF pages this came from, so they can be saved as a PDF of their own.
        var pdf: PDFExtract? = nil
        /// Pages, source and when it was first made: goes into the sidecar, for the library.
        var info: Narration.Info? = nil
    }
    /// One engine `narrate` request: a voice reading the script.
    private struct Job {
        let id = UUID()
        let engineID: Int
        let voiceID: String
        /// The sidecar it writes, by name: the library entry it makes (and protects meanwhile).
        let output: String
        let startedAt = Date()
        /// Every chunk is synthesized from scratch, so its speed says how long a re-make takes.
        let fresh: Bool
    }
    /// A voice switch in progress. The new voice's chunks collect here while the old voice keeps
    /// talking; once the chunk the listener is in exists, the swap is armed for the next natural
    /// break (`armedWord`) and happens on the player's clock, mid-sentence, without a gap.
    private struct VoiceSwitch {
        let job: UUID
        var chunks: [Timeline.Chunk]
        var armedWord: Int? = nil
        var armedTime = 0.0          // when that word starts in the old voice
    }

    private var script: Script?
    private var job: Job?
    private var voiceSwitch: VoiceSwitch?
    /// The new voice's chunks while a switch to it is being prepared: what's generating then.
    var switchChunks: [Timeline.Chunk]? { voiceSwitch?.chunks }

    /// "Bella" while a switch to it is being prepared (the reader says so).
    var switchingTo: String? {
        guard voiceSwitch != nil, let j = job else { return nil }
        return Voice.named(j.voiceID).name
    }

    func generate() {
        if canQueueGeneration { generateWhenReady.toggle(); return }
        guard canGenerate, let doc = document else { return }
        if doc.isPDF, doc.selection.isEmpty { showToast("Choose at least one page or chapter first.", isError: true); return }
        let folder = Self.audiobooksDir.path
        let title = doc.isPDF ? (doc.name as NSString).deletingPathExtension : doc.name
        var stem = title.replacing(regex: #"[\\/:*?"<>|]+"#, with: " ").trimmingCharacters(in: .whitespaces)
        // A leading dot ("...and then", ".NET 9") would make the files hidden, out of sight in Finder.
        stem = String(String(stem.drop { $0 == "." || $0.isWhitespace }).prefix(80))
        if stem.isEmpty { stem = "Narration" }
        // Some pages of a PDF are a book of their own ("Book (pp. 12–14) – Heart"); the same pages in
        // the same voice again replace it.
        let pages = doc.isPDF && !doc.isEverythingSelected ? SourceDocument.pagesLabel(doc.selection) : nil
        if let pages { stem += " (\(pages))" }
        let info = Narration.Info(pages: pages, source: doc.path ?? doc.link, created: Library.iso(Date()),
                                  document: doc.isPDF ? doc.pdfPath : nil,
                                  selection: doc.isPDF && !doc.isEverythingSelected ? SourceDocument.rangesText(doc.selection) : nil)
        // Same whitespace normalisation as the engine, so word counts line up chunk for chunk.
        let paragraphs = doc.paragraphs
            .map { $0.replacing(regex: #"\s+"#, with: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        script = Script(title: title, paragraphs: paragraphs, folder: folder, stem: stem, speed: speed,
                        pdf: PDFExtract(doc), info: info)
        cleanupChunks()
        chunkDir = Self.newChunkRoot()
        progress = GenerationProgress(label: "Warming up…")
        startJob(voiceID: voiceID, startWord: 0, switching: false)
    }

    private func startJob(voiceID: String, startWord: Int, switching: Bool) {
        guard let s = script, let root = chunkDir else { return }
        let rid = engine.reserveID()
        let voice = Voice.named(voiceID)
        let label = voice.name
        let outBase = (s.folder as NSString).appendingPathComponent("\(s.stem) – \(label)")
        let dir = Self.voiceDir(root, voiceID: voice.id, speed: s.speed)
        let j = Job(engineID: rid, voiceID: voiceID, output: (outBase as NSString).lastPathComponent + ".narrate.json",
                    fresh: !FileManager.default.fileExists(atPath: dir.path))
        job = j
        isGenerating = true
        syncProtected()
        let t0 = j.startedAt
        var request: Engine.JSON = [
            "paragraphs": s.paragraphs, "voice": voice.id, "speed": s.speed, "fmt": format,
            "out_base": outBase, "chunk_dir": dir.path, "start_word": startWord,
            "title": s.title, "voice_name": label,
        ]
        if let info = s.info {
            var dict: [String: Any] = ["pages": info.pages ?? NSNull(), "source": info.source ?? NSNull(),
                                       "created": info.created ?? NSNull()]
            if let d = info.document { dict["document"] = d }
            if let sel = info.selection { dict["selection"] = sel }
            request["info"] = dict
        }
        Task {
            let outcome: Result<Narration, Error>
            do {
                let r = try await engine.call("narrate", request, id: rid) { p in
                    Task { @MainActor in self.handleGenerationEvent(p, job: j, switching: switching, startedAt: t0) }
                }
                var n: Narration
                if let sidecar = r["sidecar"] as? String {
                    // The engine wrote the read-along file itself; reading a book's worth back is O(words).
                    let url = URL(fileURLWithPath: sidecar)
                    n = try await Task.detached(priority: .userInitiated) { try Narration.load(sidecar: url) }.value
                    // An engine from before the library leaves these out.
                    if n.speed == nil { n.speed = s.speed }
                    if n.info == nil { n.info = s.info }
                } else {
                    n = Self.legacyNarration(r, title: s.title, voice: voice, outBase: outBase)
                    Task.detached(priority: .utility) {
                        do { try n.writeSidecar() } catch { log.error("sidecar not written: \(error.localizedDescription, privacy: .public)") }
                    }
                }
                outcome = .success(n)
            } catch {
                outcome = .failure(error)
            }
            finish(j, root: root, switching: switching, outcome)
        }
    }

    /// An engine older than the sidecar contract: the word timings come back in the result itself.
    private static func legacyNarration(_ r: Engine.JSON, title: String, voice: Voice, outBase: String) -> Narration {
        let words = (r["paragraphs"] as? [[[Any]]] ?? []).map { p in
            p.compactMap { w -> TimedWord? in
                guard w.count == 3, let t = w[0] as? String, let s = w[1] as? Double, let e = w[2] as? Double else { return nil }
                return TimedWord(text: t, start: s, end: e)
            }
        }
        let path = r["path"] as? String ?? outBase
        return Narration(path: path, name: (path as NSString).lastPathComponent, title: title,
                         voice: voice.name, duration: r["duration"] as? Double ?? 0, paragraphs: words, voiceID: voice.id)
    }

    private func finish(_ j: Job, root: URL, switching: Bool, _ outcome: Result<Narration, Error>) {
        // Whatever finished is remembered, even a job nobody is waiting for any more. It's the newest
        // book now, so the policy doesn't take it straight back.
        if case .success(let n) = outcome {
            library.record(sidecar: n.sidecarURL, narration: n)
        }
        if let abandonedJob = abandoned.removeValue(forKey: j.id) {
            // The reader was closed (or Cancel pressed) while this ran: open nothing, play nothing. A book
            // that finished anyway stays in the audiobook folder with its sidecar; its chunks can go now
            // that the engine is done with them.
            if let root = abandonedJob.root { Self.discard(root) }
            syncProtected()
            if case .success(let n) = outcome { log.info("abandoned job finished anyway; kept \(n.name, privacy: .public)") }
            return
        }
        guard job?.id == j.id else { return }       // superseded by another voice switch: nothing to say
        switch outcome {
        case .success(let n):
            if voiceSwitch?.job == j.id { performSwitch(at: voiceSwitch?.armedWord ?? currentWord()) }
            narration = n
            job = nil
            isGenerating = false
            syncProtected()
            measureSpeed(j, audio: n.duration)
            if !showReader { try? openReader(Timeline(narration: n)); cleanupChunks() }
            showToast("Finished. Use Export to keep a copy, or AirDrop it to your phone.", isError: false)
        case .failure(let error):
            job = nil
            isGenerating = false
            syncProtected()
            if voiceSwitch?.job == j.id { voiceSwitch = nil }
            if !showReader { cleanupChunks() }
            if let e = error as? Engine.Failure, e.cancelled {
                showToast("Cancelled", isError: false)
            } else {
                showToast((switching ? "Couldn't switch voices: " : "Generation failed: ") + error.localizedDescription, isError: true)
            }
        }
    }

    private func handleGenerationEvent(_ p: Engine.JSON, job j: Job, switching: Bool, startedAt: Date) {
        guard job?.id == j.id else { return }               // a job that's been replaced
        switch p["event"] as? String {
        case "plan":
            let chunks = (p["chunks"] as? [[String: Any]] ?? []).map {
                Timeline.Chunk(index: $0["index"] as? Int ?? 0, paragraph: $0["paragraph"] as? Int ?? 0,
                               wordOffset: $0["word_offset"] as? Int ?? 0, wordCount: $0["words"] as? Int ?? 0)
            }
            progress = GenerationProgress(label: nil, done: 0, total: chunks.count)
            synthesizedSeconds = 0; synthesisStart = Date(); realtimeFactor = nil; remeasure = false
            if switching, let t = timeline {
                voiceSwitch = VoiceSwitch(job: j.id, chunks: chunks)
                // The listener may have moved on since the switch was asked for.
                engine.send("prioritize", ["chunk": Timeline.chunk(containingWord: t.wordIndex(at: player.currentTime), in: chunks)])
            } else if !showReader, let s = script {
                let t = Timeline(title: s.title, voiceID: j.voiceID,
                                 paragraphs: s.paragraphs.map { $0.components(separatedBy: " ") }, chunks: chunks, speed: s.speed)
                try? openReader(t)
            }
        case "chunk":
            guard let index = p["index"] as? Int, let path = p["path"] as? String else { return }
            let words = (p["words"] as? [[Double]] ?? []).compactMap { $0.count == 2 ? (start: $0[0], end: $0[1]) : nil }
            let url = URL(fileURLWithPath: path), duration = p["duration"] as? Double ?? 0
            if p["cached"] as? Bool != true, remeasure {
                remeasure = false; synthesizedSeconds = 0; synthesisStart = Date()
            } else if p["cached"] as? Bool != true, let since = synthesisStart {
                synthesizedSeconds += duration
                // A couple of seconds in, so the first chunk (which also waits for the model) doesn't set it.
                let elapsed = Date().timeIntervalSince(since)
                if elapsed >= 2, synthesizedSeconds > 0 { realtimeFactor = synthesizedSeconds / elapsed }
            }
            if voiceSwitch?.job == j.id {
                guard index >= 0, index < voiceSwitch?.chunks.count ?? 0 else { return }
                // In place, holding no copy: copying the switch out and back duplicated the whole book's
                // chunk list on every chunk.
                voiceSwitch?.chunks[index].url = url
                voiceSwitch?.chunks[index].duration = duration
                voiceSwitch?.chunks[index].words = words
                trySwitch()
            } else if let t = timeline, t.chunks.indices.contains(index), !t.chunks[index].isReady {
                t.receive(index: index, url: url, duration: duration, words: words)
                player.chunkArrived(index)
            }
        default:
            if let label = p["label"] as? String {             // "Encoding…", with how far it has got
                progress.label = label
                if let total = p["total"] as? Int { progress.done = p["done"] as? Int ?? 0; progress.total = total }
                return
            }
            let done = p["done"] as? Int ?? 0, total = p["total"] as? Int ?? 0
            let elapsed = Date().timeIntervalSince(startedAt)
            progress = GenerationProgress(label: nil, done: done, total: total, seconds: timeline?.duration ?? 0,
                                          eta: done > 0 ? elapsed / Double(done) * Double(total - done) : nil)
        }
    }

    // MARK: - Switching voices mid-book

    /// Change the voice while listening. The new voice is narrated from where the listener is (then
    /// the rest of the book, then the beginning), and takes over at the next natural break as soon as
    /// that part exists — the old voice carries on until then, so there's no pause and no restart.
    /// When it's done, the finished file is the new voice's.
    func switchVoice(to id: String) {
        voiceID = id
        guard showReader, let t = timeline else { return }
        if id == t.voiceID {
            // Back to the voice that's already playing: drop the switch in progress (its plan may not
            // even have arrived yet, so it's the job's voice that tells).
            guard let j = job, j.voiceID != id else { return }
            cancel(j); job = nil; voiceSwitch = nil; isGenerating = false
            if t.isComplete, let n = lastNarration, Self.voiceID(of: n) == id {
                narration = n                       // this voice's finished file is still there: nothing to redo
                syncProtected()
            } else if !t.singleFile {
                // Carry on with this voice. Its chunks are cached on disk, so only the missing ones are
                // synthesized (none missing: the file is just encoded again).
                startJob(voiceID: id, startWord: currentWord(), switching: false)
            } else {
                syncProtected()
            }
            return
        }
        if script == nil, let n = narration ?? lastNarration {
            // A reopened audiobook: narrate its own text again, into the app's audiobook folder, at the
            // speed it was made at so both voices are the same book.
            let id = n.sidecarURL.lastPathComponent
            let item = library.item(id)
            let info = n.info ?? item.map { Narration.Info(pages: $0.pages, source: $0.source, created: Library.iso($0.created)) }
            script = Script(title: n.title, paragraphs: t.paragraphs.map { $0.joined(separator: " ") },
                            folder: Self.audiobooksDir.path, stem: Library.stem(of: id, voice: n.voice),
                            speed: n.speed ?? item?.speed ?? speed, info: info)
        }
        guard script != nil else { return }
        if chunkDir == nil { chunkDir = Self.newChunkRoot() }
        if let old = job { cancel(old) }
        voiceSwitch = nil
        if narration != nil { lastNarration = narration }
        narration = nil                     // the finished file is the old voice; the new one is saved when done
        let start = currentWord()
        startJob(voiceID: id, startWord: start, switching: true)
        log.info("switchVoice: → \(id, privacy: .public) from word \(start)")
    }
    /// The last finished file, kept so a reopened audiobook can still be re-voiced after a first switch.
    private var lastNarration: Narration?

    /// Sidecars older than 2.5 name only the voice (as `Timeline(narration:)` reads them too).
    private static func voiceID(of n: Narration) -> String? {
        n.voiceID ?? Voice.all.first { n.voice.hasPrefix($0.name) }?.id
    }

    private func cancel(_ j: Job) { engine.send("cancel", ["target": j.engineID]) }

    private func currentWord() -> Int { timeline?.wordIndex(at: player.currentTime) ?? 0 }

    /// New audio arrived for a pending switch: arm it if the part the listener is in now exists.
    private func trySwitch() {
        guard var sw = voiceSwitch, sw.armedWord == nil, let t = timeline else { return }
        let words = t.words
        guard !words.isEmpty else { return }
        let g = currentWord()
        var target = g
        if player.isPlaying, !player.isWaiting {
            // The next breath — a word after punctuation — within a few seconds, else the next word.
            target = min(g + 1, words.count - 1)
            for i in (g + 1)..<min(words.count, g + 20) where words[i - 1].last.map({ ".,;:!?".contains($0) }) == true {
                target = i; break
            }
        }
        let k = Timeline.chunk(containingWord: target, in: sw.chunks)
        guard sw.chunks[k].isReady else { engine.send("prioritize", ["chunk": k]); return }
        sw.armedWord = target
        sw.armedTime = t.wordStarts()[target]
        voiceSwitch = sw
        switchTick()
    }

    /// Runs on the player's clock (30×/s) while a switch is armed.
    private func switchTick() {
        guard let sw = voiceSwitch, let target = sw.armedWord else { return }
        let now = player.currentTime
        if !player.isPlaying || player.isWaiting || abs(now - sw.armedTime) < 0.035 || (now > sw.armedTime && now - sw.armedTime < 0.5) {
            performSwitch(at: !player.isPlaying || player.isWaiting ? currentWord() : target)
        } else if now > sw.armedTime + 0.5 || now < sw.armedTime - 12 {
            // The listener jumped somewhere else: pick a new moment from there.
            voiceSwitch?.armedWord = nil
            trySwitch()
        }
    }

    private func performSwitch(at word: Int) {
        guard let sw = voiceSwitch, let t = timeline, let j = job, j.id == sw.job else { return }
        let k = Timeline.chunk(containingWord: word, in: sw.chunks)
        guard sw.chunks.indices.contains(k), sw.chunks[k].isReady else { return }
        voiceSwitch = nil
        t.adopt(voiceID: j.voiceID, chunks: sw.chunks)
        let starts = t.wordStarts()
        let at = starts.indices.contains(word) ? starts[word] : 0
        player.reload(at: max(0, at - 0.03))
        log.info("switchVoice: now speaking \(j.voiceID, privacy: .public) at word \(word)")
        // The player has let go of the old voice's files (and no switch given up on is playing either):
        // only the voice now playing, which is also the one being generated, keeps its folder. Earlier
        // jobs have all ended — the engine runs one at a time and this one is already producing.
        if let root = chunkDir, let s = script {
            let keep = Self.voiceDir(root, voiceID: j.voiceID, speed: s.speed).lastPathComponent
            for d in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            where d.lastPathComponent != keep {
                Self.discard(d)
            }
        }
    }

    // MARK: - Chunk folders

    /// A session's chunks: one folder per generate (or per re-voiced reopened audiobook), in the temp folder.
    private static func newChunkRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("narrate-\(UUID().uuidString)")
    }

    /// Each voice and speed has one folder per session: the old voice's files keep playing while a new
    /// one writes, and the engine reuses the chunks already there, so going back to a voice (or narrating
    /// it again) only synthesizes what's missing.
    private static func voiceDir(_ root: URL, voiceID: String, speed: Double) -> URL {
        root.appendingPathComponent("\(voiceID)-" + String(format: "%.2f", speed))
    }

    /// Delete chunks without holding up the UI: a book's are thousands of files, a gigabyte or more.
    /// The folder is renamed out of the way at once, then removed in the background (a quit midway
    /// leaves a `narrate-trash-` folder, cleared at the next launch).
    private static func discard(_ dir: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return }
        let trash = fm.temporaryDirectory.appendingPathComponent("narrate-trash-\(UUID().uuidString)")
        let doomed = (try? fm.moveItem(at: dir, to: trash)) != nil ? trash : dir
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: doomed) }
    }

    /// Chunk folders a crash or force-quit left behind (one book's can be over a gigabyte). Another copy
    /// of Narrate may be running and using its own, so a folder goes only once nothing in it has changed
    /// for 12 hours — except `discard`'s leftovers, which nothing uses.
    private static func removeStaleChunkFolders() {
        Task.detached(priority: .background) { removeStaleChunkFolders(in: FileManager.default.temporaryDirectory, olderThan: 12 * 3600) }
    }

    nonisolated static func removeStaleChunkFolders(in tmp: URL, olderThan age: TimeInterval) {
        let fm = FileManager.default
        let key: URLResourceKey = .contentModificationDateKey
        let cutoff = Date().addingTimeInterval(-age)
        func modified(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [key]))?.contentModificationDate ?? .distantPast }
        let dirs = (try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [key])) ?? []
        var removed = 0
        for d in dirs where d.lastPathComponent.hasPrefix("narrate-") {
            if !d.lastPathComponent.hasPrefix("narrate-trash-") {
                var recent = modified(d) >= cutoff
                if !recent, let files = fm.enumerator(at: d, includingPropertiesForKeys: [key]) {
                    for case let f as URL in files where modified(f) >= cutoff { recent = true; break }
                }
                if recent { continue }
            }
            if (try? fm.removeItem(at: d)) != nil { removed += 1 }
        }
        if removed > 0 { log.info("removed \(removed) stale chunk folders") }
    }

    /// Stop a job nobody is waiting for any more (the reader was closed, or Cancel pressed before it
    /// opened). The app moves on at once; the engine may still be mid-chunk or mid-encode, so the
    /// session's chunks stay until the job has really ended (`finish`).
    private func abandon(_ j: Job) {
        cancel(j)
        // Its output stays protected until it has really ended: the engine may still be writing it.
        abandoned[j.id] = (root: chunkDir, output: j.output)
        job = nil
        isGenerating = false
        voiceSwitch = nil
        chunkDir = nil
        syncProtected()
    }
    /// Abandoned jobs still winding down in the engine: their sessions' chunk folders, and the
    /// sidecar each will write.
    private var abandoned: [UUID: (root: URL?, output: String)] = [:]

    /// How fast a generation went, for the Library's re-make estimates. Only a fresh one counts
    /// (chunks reused from disk would make it look far faster), and only a book long enough that
    /// warming up doesn't dominate.
    private func measureSpeed(_ j: Job, audio seconds: Double) {
        let wall = Date().timeIntervalSince(j.startedAt)
        guard j.fresh, seconds >= 60, wall >= 5 else { return }
        library.synthRate = seconds / wall
    }

    func cleanupChunks() {
        if let d = chunkDir { Self.discard(d) }
        chunkDir = nil
    }

    func cancelGeneration() {
        guard let j = job else { engine.cancelCurrent(); return }
        if showReader { cancel(j); return }
        // Still on the start screen: the reader mustn't pop open when the plan turns up after all.
        abandon(j)
        showToast("Cancelled", isError: false)
    }

    /// Quitting: stop the engine, and move the chunks out of the way (deleted now, or at the next launch).
    func willTerminate() {
        engine.stop()
        cleanupChunks()
        for a in abandoned.values { if let root = a.root { Self.discard(root) } }
        library.flush()
    }

    /// The listener skipped somewhere that isn't synthesized yet: make the engine go there next.
    private func prioritize(chunk: Int) {
        guard isGenerating else { return }
        if let sw = voiceSwitch, let t = timeline {
            // Still on the old voice: what matters is the new voice's chunk for that spot.
            let g = t.wordIndex(at: t.offsets.indices.contains(chunk) ? t.offsets[chunk] : 0)
            engine.send("prioritize", ["chunk": Timeline.chunk(containingWord: g, in: sw.chunks)])
            return
        }
        engine.send("prioritize", ["chunk": chunk])
    }

    // MARK: - Reader

    private func openReader(_ t: Timeline) throws {
        player.onNeedChunk = { [weak self] k in self?.prioritize(chunk: k) }
        player.onTick = { [weak self] in self?.switchTick(); self?.notePlayback() }
        player.load(t)
        timeline = t
        readerDocument = Self.readerDocument(pdf: script?.pdf, info: script?.info ?? narration?.info)
        search.attach(t)
        showReader = true
        lastPlayTouch = Date()                  // opening it counted already
        player.play()
    }

    /// The document the reader can show as it really looks, with the spoken word marked on the page.
    /// nil for pasted text and web articles, and for an old audiobook whose file is gone.
    private(set) var readerDocument: ReaderDocument?

    private static func readerDocument(pdf: PDFExtract?, info: Narration.Info?) -> ReaderDocument? {
        let fm = FileManager.default
        if let pdf, fm.fileExists(atPath: pdf.path) { return ReaderDocument(path: pdf.path, pages: pdf.pages) }
        guard let info else { return nil }
        let everything = IndexSet(integersIn: 1...100_000)       // clipped to the real page count when used
        let pages = info.selection.flatMap { SourceDocument.parseRanges($0, pages: 100_000) } ?? everything
        if let d = info.document, fm.fileExists(atPath: d) {
            // A rendition in the cache counts as used, so the cache keeps it.
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: d)
            return ReaderDocument(path: d, pages: pages)
        }
        // Audiobooks from before 2.8 only know the file: fine when it's a PDF read whole.
        if let src = info.source, src.lowercased().hasSuffix(".pdf"), info.pages == nil, fm.fileExists(atPath: src) {
            return ReaderDocument(path: src, pages: everything)
        }
        return nil
    }

    func jumpParagraph(_ delta: Int) {
        guard let tl = timeline else { return }
        let t = player.currentTime
        // First word of each paragraph, on the (possibly estimated) timeline.
        let flat = tl.wordStarts()
        var starts: [Double] = []
        starts.reserveCapacity(tl.paragraphs.count)
        for (p, first) in zip(tl.paragraphs, tl.paragraphFirstWord) where !p.isEmpty && flat.indices.contains(first) {
            starts.append(flat[first])
        }
        guard !starts.isEmpty else { return }
        // Binary search: a book has thousands of paragraphs.
        var lo = 0, hi = starts.count - 1, cur = 0
        while lo <= hi { let mid = (lo + hi) / 2; if starts[mid] <= t { cur = mid; lo = mid + 1 } else { hi = mid - 1 } }
        // Going back restarts the current paragraph first, like a track button.
        if delta < 0, t - starts[cur] > 2 { cur += 1 }
        let target = max(0, min(starts.count - 1, cur + delta))
        player.seek(to: starts[target])
    }

    func closeReader() {
        player.stop()
        // A job still running is let go: whatever it finishes is kept, but it never reopens the reader.
        if let j = job { abandon(j) } else { cleanupChunks() }
        voiceSwitch = nil
        showReader = false
        timeline = nil
        readerDocument = nil
        search.attach(nil)
        narration = nil
        lastNarration = nil
        script = nil
        syncProtected()
    }


    // MARK: - Getting the audio onto other devices

    /// Send the finished audio file straight to a nearby iPhone/iPad/Mac.
    func airDrop() {
        guard let n = narration else { return }
        guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: [n.url]) else {
            showToast("AirDrop isn't available — check that Wi-Fi and Bluetooth are on.", isError: true); return
        }
        service.perform(withItems: [n.url])
    }

    /// Save the audio file somewhere of the user's choosing (iCloud Drive is the other easy route to
    /// a phone). Until then it only lives in the app's own folder.
    func exportAudio() {
        guard let n = narration, !alreadyExporting() else { return }
        let panel = NSSavePanel()
        panel.title = "Export Audio"
        panel.message = "Save the audiobook as \(n.format). Save it in iCloud Drive to open it from the Files app on your phone."
        panel.nameFieldStringValue = n.name
        panel.canCreateDirectories = true
        if let type = UTType(filenameExtension: n.url.pathExtension) { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let source = n.url
        export(to: dest) { try FileManager.default.copyItem(at: source, to: $0) }
    }

    /// Save the read-along data (text with word timings) as JSON. Saved next to the exported audio
    /// with the name offered, dropping either file on Narrate reopens the book with read-along.
    func exportReadAlong() {
        guard let n = narration, !alreadyExporting() else { return }
        let panel = NSSavePanel()
        panel.title = "Export Read-Along Data"
        panel.message = "Save the text and word timings as JSON. Keep it next to the exported audio to reopen the book in Fenrir with read-along."
        panel.nameFieldStringValue = (n.name as NSString).deletingPathExtension + ".narrate.json"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        export(to: dest) { try JSONEncoder().encode(n).write(to: $0) }
    }

    private(set) var isExporting = false

    private func alreadyExporting() -> Bool {
        if isExporting { showToast("Already exporting…", isError: false) }
        return isExporting
    }

    /// Off the main thread: a long book is over a gigabyte as WAV, and copying it to iCloud Drive or a
    /// USB stick takes a while. Written under a temporary name beside `dest` and then swapped in, so
    /// a failure part-way never leaves a truncated file — nor destroys one that was already there.
    private func export(to dest: URL, _ write: @escaping @Sendable (URL) throws -> Void) {
        guard !alreadyExporting() else { return }
        isExporting = true
        showToast("Exporting “\(dest.lastPathComponent)”…", isError: false)
        Task {
            defer { isExporting = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    let tmp = dest.deletingLastPathComponent().appendingPathComponent(".\(dest.lastPathComponent).\(UUID().uuidString.prefix(8)).part")
                    do {
                        try write(tmp)
                        if fm.fileExists(atPath: dest.path) {
                            _ = try fm.replaceItemAt(dest, withItemAt: tmp)
                        } else {
                            try fm.moveItem(at: tmp, to: dest)
                        }
                    } catch {
                        try? fm.removeItem(at: tmp)
                        throw error
                    }
                }.value
                showToast("Saved “\(dest.lastPathComponent)” to \(dest.deletingLastPathComponent().lastPathComponent).", isError: false)
            } catch {
                log.error("export failed: \(error.localizedDescription, privacy: .public)")
                showToast("Couldn't save “\(dest.lastPathComponent)”: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: - Saving the chosen pages as a PDF

    /// The pages "Save Pages as PDF…" would write: the open book's while the reader is showing
    /// (whether it's still being narrated or done), otherwise the document being set up. nil when
    /// that isn't a PDF.
    var pdfExtract: PDFExtract? {
        if showReader { return script?.pdf }
        return document.flatMap(PDFExtract.init)
    }
    private(set) var isSavingPDF = false

    /// Save just the chosen pages (a chapter or two, say) as a PDF of their own, instead of — or as
    /// well as — having them read aloud. Works before narrating and while it's going.
    func savePagesAsPDF() {
        guard let x = pdfExtract, !isSavingPDF else { return }
        let panel = NSSavePanel()
        panel.title = "Save Pages as PDF"
        panel.message = "Saves the \(x.pages.count == 1 ? "chosen page" : "\(x.pages.count) chosen pages") of \(x.name) as a new PDF."
        panel.nameFieldStringValue = x.suggestedName
        // Next to the original — unless that's somewhere a new file would be out of place, like Apple
        // Books' library folder (it would turn up as a book) or the cache an EPUB's rendition lives in.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let beside = URL(fileURLWithPath: x.sourcePath).deletingLastPathComponent()
        panel.directoryURL = beside.path.hasPrefix(home + "/Library/") || !FileManager.default.isWritableFile(atPath: beside.path)
            ? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0] : beside
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        if [x.path, x.sourcePath].contains(where: { dest.standardizedFileURL.path == URL(fileURLWithPath: $0).standardizedFileURL.path }) {
            showToast("Choose another name — that would replace the original PDF.", isError: true); return
        }
        isSavingPDF = true
        Task {
            defer { isSavingPDF = false }
            do {
                let n = try await Task.detached(priority: .userInitiated) { try PDFTrim.write(x, to: dest) }.value
                log.info("savePagesAsPDF: \(n) pages → \(dest.lastPathComponent, privacy: .public)")
                showToast("Saved “\(dest.lastPathComponent)” — \(n) page\(n == 1 ? "" : "s").", isError: false)
            } catch {
                showToast("Couldn't save the PDF: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: - Toast

    func showToast(_ text: String, isError: Bool) {
        toast = (text, isError)
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { toast = nil }
        }
    }
}
