import Foundation

// MARK: - Voices

struct Voice: Identifiable, Hashable {
    let id: String
    let name: String
    let accent: String   // "US" | "UK"
    let gender: String   // "F" | "M"
    let grade: String    // Kokoro's published quality grade
    let note: String

    /// Curated English voices, ordered by Kokoro's quality grades (mirrors engine/narrate/tts.py).
    static let all: [Voice] = [
        Voice(id: "af_heart",    name: "Heart",    accent: "US", gender: "F", grade: "A",  note: "Warm, natural, the flagship voice"),
        Voice(id: "af_bella",    name: "Bella",    accent: "US", gender: "F", grade: "A-", note: "Bright and expressive"),
        Voice(id: "af_nicole",   name: "Nicole",   accent: "US", gender: "F", grade: "B-", note: "Soft, intimate, ASMR-like"),
        Voice(id: "bf_emma",     name: "Emma",     accent: "UK", gender: "F", grade: "B-", note: "Calm British narrator"),
        Voice(id: "af_aoede",    name: "Aoede",    accent: "US", gender: "F", grade: "C+", note: "Clear and even"),
        Voice(id: "af_kore",     name: "Kore",     accent: "US", gender: "F", grade: "C+", note: "Crisp, slightly formal"),
        Voice(id: "af_sarah",    name: "Sarah",    accent: "US", gender: "F", grade: "C+", note: "Friendly and light"),
        Voice(id: "am_fenrir",   name: "Fenrir",   accent: "US", gender: "M", grade: "C+", note: "Deep, steady"),
        Voice(id: "am_michael",  name: "Michael",  accent: "US", gender: "M", grade: "C+", note: "Neutral newsreader"),
        Voice(id: "am_puck",     name: "Puck",     accent: "US", gender: "M", grade: "C+", note: "Youthful, energetic"),
        Voice(id: "bf_isabella", name: "Isabella", accent: "UK", gender: "F", grade: "C",  note: "Measured British"),
        Voice(id: "bm_george",   name: "George",   accent: "UK", gender: "M", grade: "C",  note: "Classic British narrator"),
        Voice(id: "bm_fable",    name: "Fable",    accent: "UK", gender: "M", grade: "C",  note: "Storyteller tone"),
        Voice(id: "am_echo",     name: "Echo",     accent: "US", gender: "M", grade: "D",  note: "Relaxed baritone"),
        Voice(id: "bm_lewis",    name: "Lewis",    accent: "UK", gender: "M", grade: "D+", note: "Gruff, characterful"),
        Voice(id: "bm_daniel",   name: "Daniel",   accent: "UK", gender: "M", grade: "D",  note: "Low and quiet"),
    ]
    static func named(_ id: String) -> Voice { all.first { $0.id == id } ?? all[0] }
}

// MARK: - Source document

/// A chapter (or any bookmark/heading) of a PDF or EPUB and the pages it spans.
struct OutlineEntry: Identifiable, Equatable {
    let id: Int
    var title: String
    var level: Int              // 1 = top level
    var first: Int              // 1-based, inclusive
    var last: Int
    /// Pages no entry of the book's own covers (a cover, praise pages), listed so they can be left out.
    var loose = false
    var pages: ClosedRange<Int> { first...max(first, last) }
}

/// An outline entry's place in the tree: a group of chapters (a part, a book of the Bible), a
/// chapter, or a section inside one.
struct OutlineNode {
    enum Kind { case group, chapter, section }
    let entry: OutlineEntry
    let depth: Int
    let parent: Int?            // index of the entry it sits under
    var kind: Kind
    let hasChildren: Bool
}

extension Array where Element == OutlineEntry {
    /// The outline in order, each entry with its depth and what kind of heading it is.
    var nodes: [OutlineNode] {
        var open: [(index: Int, level: Int)] = []          // the ancestors of the current entry
        var parents: [Int?] = [], depths: [Int] = []
        for (i, e) in enumerated() {
            while let top = open.last, top.level >= e.level { open.removeLast() }
            parents.append(open.last?.index)
            depths.append(open.count)
            if !e.loose { open.append((i, e.level)) }      // a loose row never holds what follows it
        }
        // What makes an entry a group: chapters with sections under it, a title saying it is a part,
        // or numbered chapters directly inside it.
        var hasChildren = [Bool](repeating: false, count: count)
        var isGroup = [Bool](repeating: false, count: count)
        for i in indices.reversed() {
            guard let p = parents[i] else { continue }
            hasChildren[p] = true
            let title = self[i].title.lowercased()
            if hasChildren[i] || title.hasPrefix("chapter ") || title.hasPrefix("psalm ") { isGroup[p] = true }
        }
        for i in indices where hasChildren[i] {
            if self[i].title.range(of: #"^(part|book|volume)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
                isGroup[i] = true
            }
        }
        return indices.map { i in
            let underGroup = parents[i].map { isGroup[$0] } ?? true
            let kind: OutlineNode.Kind = isGroup[i] ? .group : (underGroup || hasChildren[i] ? .chapter : .section)
            return OutlineNode(entry: self[i], depth: depths[i], parent: parents[i], kind: kind, hasChildren: hasChildren[i])
        }
    }

    /// How many chapters the outline holds, not counting parts or the sections inside chapters.
    var chapterCount: Int {
        let named = filter { $0.title.lowercased().hasPrefix("chapter ") }.count
        if named >= 2 { return named }
        return nodes.filter { $0.kind == .chapter && !$0.entry.loose }.count
    }

    /// The outline with a row for each run of pages no entry covers: otherwise those pages (the cover
    /// and praise pages before the first entry) stay in whatever is read, with nothing to untick.
    func withLoosePages(total: Int) -> [OutlineEntry] {
        guard !isEmpty, total > 0 else { return self }
        var covered = IndexSet()
        for e in self { covered.insert(integersIn: e.pages.clamped(to: 1...total)) }
        let gaps = IndexSet(integersIn: 1...total).subtracting(covered).rangeView
        guard !gaps.isEmpty else { return self }
        var out: [OutlineEntry] = []
        var next = gaps.makeIterator(), gap = next.next()
        // At the level of the entry it comes before, so it sits beside it (a book whose bookmarks all
        // start at level 2 keeps its chapters at the top, not under "Opening pages").
        func row(_ r: Range<Int>, level: Int) -> OutlineEntry {
            let first = r.lowerBound, last = r.upperBound - 1
            let title = first == 1 ? "Opening pages"
                : last == total ? "Closing pages"
                : first == last ? "Page \(first)" : "Pages \(first)–\(last)"
            return OutlineEntry(id: 0, title: title, level: level, first: first, last: last, loose: true)
        }
        for e in self {
            while let g = gap, g.lowerBound < e.first { out.append(row(g, level: e.level)); gap = next.next() }
            out.append(e)
        }
        let top = self.map(\.level).min() ?? 1
        while let g = gap { out.append(row(g, level: top)); gap = next.next() }
        return out.enumerated().map { i, e in
            OutlineEntry(id: i, title: e.title, level: e.level, first: e.first, last: e.last, loose: e.loose)
        }
    }

    /// The name of the one entry that spans exactly these pages, with the parts or books it sits in
    /// when other entries are called the same ("Genesis – Chapter 3"). nil when none or several do.
    func name(covering pages: IndexSet) -> String? {
        let matches = indices.filter { IndexSet(integersIn: self[$0].pages) == pages }
        guard !matches.isEmpty else { return nil }
        let all = nodes
        // A part with one chapter (or a chapter with one section) spanning the same pages: the outer name.
        let outermost = matches.filter { i in
            var p = all[i].parent
            while let j = p { if matches.contains(j) { return false }; p = all[j].parent }
            return true
        }
        guard outermost.count == 1 else { return nil }
        let i = outermost[0]
        var name = self[i].title
        var p = all[i].parent
        while let j = p, filter({ $0.title == self[i].title }).count > 1 {
            name = "\(self[j].title) – \(name)"
            p = all[j].parent
        }
        return name
    }
}

struct SourceDocument: Equatable {
    var name: String
    var path: String?          // nil for pasted / captured text
    var pages: Int             // 0 when not a file with pages
    var method: String?        // how a web capture got its text
    var link: String?          // the page that text was read from
    /// "PDF", "EPUB", "Slides", "Word"… for a paged document (see DocumentKind).
    var format = "PDF"
    /// The PDF the pages are shown and copied from: the file itself, or for anything else the
    /// laid-out rendition of it (in Caches). Page numbers are this file's.
    var pdfPath: String?
    var isEPUB: Bool { format == "EPUB" }
    /// What kind of file it is, by its name; nil for pasted text and web captures.
    var kind: DocumentKind? { path.flatMap { DocumentKind(url: URL(fileURLWithPath: $0)) } }
    /// "PDF", "book", "slides"… — what the page picker is said to flip through.
    var pagedNoun: String {
        guard let kind else { return "PDF" }
        if kind.isBook { return "book" }
        if case .web(.slides) = kind { return "slides" }
        return kind == .pdf ? "PDF" : "pages"
    }

    /// Pasted / captured text, already in paragraphs.
    private var text: [String] = []
    private var textWords = 0
    /// PDFs: text blocks per page (index 0 = page 1), in two readings — clean (no page numbers,
    /// running heads, footnotes or note marks) and literal. Everything the file has, so any set of
    /// pages can be narrated either way without going back to the engine.
    private var cleanBlocks: [[String]] = []
    private var allBlocks: [[String]] = []
    private var cleanWords: [Int] = []
    private var allWords: [Int] = []
    /// The selected pages' word totals in each reading. Views show them on every redraw, so they're
    /// kept up to date as the selection changes rather than summed over a thousand pages each time.
    private var selectedClean = 0, selectedAll = 0
    /// Skip page numbers, running heads and footnotes (the "Skip page numbers & footnotes" option).
    var skipsNotes = true
    var pageBlocks: [[String]] { skipsNotes ? cleanBlocks : allBlocks }
    /// How many words the clean reading leaves out of the selected pages.
    var skippedWords: Int { isPDF ? selectedAll - selectedClean : 0 }
    var outline: [OutlineEntry] = []
    var outlineSource = "none"
    /// PDFs and EPUBs: the 1-based page numbers that will be narrated. Everything else in the file is ignored —
    /// the preview, the word count and the reader only ever see these pages.
    var selection = IndexSet() { didSet { countSelected() } }

    init(name: String, path: String?, pages: Int, paragraphs: [String], method: String?) {
        self.name = name; self.path = path; self.pages = pages; self.method = method
        text = paragraphs
        textWords = paragraphs.reduce(0) { $0 + Self.wordCount($1) }
    }

    init(pdfName name: String, path: String, pageBlocks: [[String]], allBlocks: [[String]]?,
         outline: [OutlineEntry], outlineSource: String, format: String = "PDF", pdfPath: String? = nil) {
        self.name = name; self.path = path; self.pages = pageBlocks.count
        self.format = format; self.pdfPath = pdfPath ?? path
        cleanBlocks = pageBlocks
        self.allBlocks = allBlocks?.count == pageBlocks.count ? allBlocks! : pageBlocks
        let count = { (b: [String]) in b.reduce(0) { $0 + Self.wordCount($1) } }
        cleanWords = cleanBlocks.map(count); allWords = self.allBlocks.map(count)
        self.outline = outline; self.outlineSource = outlineSource
        selection = IndexSet(1...max(1, pages))
        countSelected()
    }

    var isPDF: Bool { pages > 0 }

    /// A page read later (OCR of a picture-only page, done in the background) gets its text.
    mutating func fillPage(_ page: Int, clean: [String], all: [String]) {
        guard cleanBlocks.indices.contains(page - 1) else { return }
        let count = { (b: [String]) in b.reduce(0) { $0 + Self.wordCount($1) } }
        let (c, a) = (count(clean), count(all))
        if selection.contains(page) {
            selectedClean += c - cleanWords[page - 1]; selectedAll += a - allWords[page - 1]
        }
        cleanBlocks[page - 1] = clean; allBlocks[page - 1] = all
        cleanWords[page - 1] = c; allWords[page - 1] = a
    }

    private mutating func countSelected() {
        var c = 0, a = 0
        for range in selection.rangeView {
            let lo = max(0, range.lowerBound - 1), hi = min(cleanWords.count, range.upperBound - 1)
            for i in lo..<max(lo, hi) { c += cleanWords[i]; a += allWords[i] }
        }
        selectedClean = c; selectedAll = a
    }

    /// How many words `s.split(separator: " ")` gives, without building them: the runs of non-space
    /// scalars. A space only splits there if it's a character of its own: a combining mark right after
    /// it, or one of the few "prepended" marks right before it, joins it into a different character, so
    /// text with one of those beside a space is counted character by character instead.
    static func wordCount(_ s: String) -> Int {
        var n = 0, prev: Unicode.Scalar = " ", start = true
        for u in s.unicodeScalars {
            if u == " " {
                if !start, prev.value >= 0x600, joinsSpace(before: prev) { return characterWordCount(s) }
            } else if prev == " " {
                if !start, u.value >= 0x300, joinsSpace(after: u) { return characterWordCount(s) }
                n += 1
            }
            prev = u; start = false
        }
        return n
    }

    private static func characterWordCount(_ s: String) -> Int {
        var n = 0, inWord = false
        for c in s { if c == " " { inWord = false } else if !inWord { inWord = true; n += 1 } }
        return n
    }

    /// Could `u` share a character with the space before it? Marks, emoji modifiers and the like (and,
    /// to be safe, anything not in this Mac's Unicode tables).
    private static func joinsSpace(after u: Unicode.Scalar) -> Bool {
        let p = u.properties
        switch p.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .format, .unassigned, .surrogate: return true
        default: return p.isGraphemeExtend || p.isEmojiModifier || u.value == 0xE33 || u.value == 0xEB3
        }
    }

    /// Could `u` share a character with the space after it? Only Unicode's prepended marks, all in these ranges.
    private static func joinsSpace(before u: Unicode.Scalar) -> Bool {
        0x600...0x8FF ~= u.value || u.value == 0xD4E || 0x11000...0x11FFF ~= u.value
    }

    /// The paragraphs that will be narrated.
    var paragraphs: [String] {
        guard isPDF else { return text }
        return Self.join(pageBlocks, pages: selection)
    }

    var words: Int { isPDF ? (skipsNotes ? selectedClean : selectedAll) : textWords }

    var preview: String {
        guard isPDF else { return String(text.joined(separator: "\n\n").prefix(600)) }
        var out = ""
        for p in selection where pageBlocks.indices.contains(p - 1) {
            for b in pageBlocks[p - 1] {
                out += (out.isEmpty ? "" : "\n\n") + b
                if out.count > 600 { return String(out.prefix(600)) }
            }
        }
        return out
    }

    /// Blocks of the selected pages → paragraphs. A paragraph cut by a page break is re-joined, but
    /// only across pages that are both selected and adjacent (mirrors the engine's join_paragraphs).
    static func join(_ blocks: [[String]], pages: IndexSet) -> [String] {
        var out: [String] = []
        for range in pages.rangeView {
            var joinable = false
            for p in range where blocks.indices.contains(p - 1) {
                for b in blocks[p - 1] {
                    if joinable, let last = out.last, !last.hasSuffix(where: ".!?\":)"), let c = b.first, c.isLowercase {
                        out[out.count - 1] = last + " " + b
                    } else {
                        out.append(b)
                    }
                    joinable = true
                }
            }
        }
        return out
    }

    // MARK: Selection

    var selectedRanges: [ClosedRange<Int>] { selection.rangeView.map { $0.lowerBound...($0.upperBound - 1) } }
    var isEverythingSelected: Bool { selection.count == pages }

    /// "Pages 6–13, 24–50" / "All 300 pages" / "No pages selected".
    var selectionSummary: String {
        if selection.isEmpty { return "No pages selected" }
        if isEverythingSelected { return "All \(pages) pages" }
        return "Pages " + rangesText
    }

    /// The selection the way people type it: "6-13, 24-50".
    var rangesText: String { Self.rangesText(selection) }

    /// Some pages of a book, the way file names and the library show them: "pp. 12–14", "p. 5". A
    /// long scattered selection is summed up instead, so the file name stays short: "pp. 3–198,
    /// 66 pages #a1b2". The tag is a hash of the exact pages, so two different selections with the
    /// same span and count get different files instead of one replacing the other.
    static func pagesLabel(_ pages: IndexSet) -> String {
        let ranges = rangesText(pages, dash: "–")
        let full = (pages.count == 1 ? "p. " : "pp. ") + ranges
        guard full.count > 60, let first = pages.first, let last = pages.last else { return full }
        // FNV-1a: stable across launches, unlike Hasher.
        var h: UInt32 = 2_166_136_261
        for b in ranges.utf8 { h = (h ^ UInt32(b)) &* 16_777_619 }
        let tag = String(format: "%04x", (h >> 16) ^ (h & 0xFFFF))
        return "pp. \(first)–\(last), \(pages.count) pages #\(tag)"
    }

    static func rangesText(_ pages: IndexSet, dash: String = "-") -> String {
        pages.rangeView.map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)\(dash)\($0.upperBound - 1)" }
            .joined(separator: ", ")
    }

    /// "6-13, 24-50" (or "6–13; 24 to 50", any separators) → pages, clamped to the document. nil when
    /// nothing in it parses.
    static func parseRanges(_ text: String, pages: Int) -> IndexSet? {
        var set = IndexSet()
        let parts = text.replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: " to ", with: "-")
            .components(separatedBy: CharacterSet(charactersIn: ",;\n"))
        var any = false
        for part in parts {
            let nums = part.components(separatedBy: "-").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard !nums.isEmpty, nums.allSatisfy({ $0 != nil }) else { continue }
            let a = nums[0]!, b = nums.count > 1 ? nums.last!! : a
            let lo = max(1, min(a, b)), hi = min(pages, max(a, b))
            guard lo <= hi else { continue }
            set.insert(integersIn: lo...hi)
            any = true
        }
        return any ? set : nil
    }

    func isSelected(_ e: OutlineEntry) -> Bool { selection.contains(integersIn: e.pages) }
    func isPartlySelected(_ e: OutlineEntry) -> Bool { !isSelected(e) && selection.intersects(integersIn: e.pages) }

    mutating func setSelected(_ e: OutlineEntry, _ on: Bool) {
        if on { selection.insert(integersIn: e.pages) } else { selection.remove(integersIn: e.pages) }
    }
}

/// Some pages of a PDF or EPUB — the ones chosen for narration — to be saved as a PDF of their own.
struct PDFExtract: Equatable, Sendable {
    let path: String            // the PDF the pages are copied from (an EPUB's rendition)
    let sourcePath: String      // the file that was opened, PDF or EPUB
    let name: String            // the source file's name
    let pages: IndexSet         // 1-based
    let total: Int
    let outline: [OutlineEntry]

    init?(_ doc: SourceDocument) {
        guard doc.isPDF, let source = doc.path, let path = doc.pdfPath, !doc.selection.isEmpty else { return nil }
        self.path = path; sourcePath = source; name = doc.name; pages = doc.selection; total = doc.pages; outline = doc.outline
    }

    /// Fewer pages than the whole file — otherwise there's nothing to trim.
    var isTrimmed: Bool { pages.count < total }

    /// "Book – Chapter 3.pdf" when the pages are exactly one chapter, else "Book – pp. 6–13, 24–50.pdf".
    var suggestedName: String {
        let stem = (name as NSString).deletingPathExtension
        let part: String
        if let chapter = outline.name(covering: pages) {
            part = chapter
        } else {
            part = (pages.count == 1 ? "p. " : "pp. ") + SourceDocument.rangesText(pages, dash: "–")
        }
        let clean = "\(stem) – \(part)".replacing(regex: #"[\\/:*?"<>|]+"#, with: " ")
        return String(clean.prefix(120)).trimmingCharacters(in: .whitespaces) + ".pdf"
    }
}

private extension String {
    func hasSuffix(where chars: String) -> Bool { last.map { chars.contains($0) } ?? false }
}

// MARK: - Finished narration (+ .narrate.json sidecar so audio files can be re-opened later)

struct TimedWord: Codable, Equatable {
    var text: String
    var start: Double
    var end: Double

    init(text: String, start: Double, end: Double) { self.text = text; self.start = start; self.end = end }

    // Stored compactly as [text, start, end] to match the Python app's sidecar format.
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        text = try c.decode(String.self); start = try c.decode(Double.self); end = try c.decode(Double.self)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(text); try c.encode(start); try c.encode(end)
    }
}

struct Narration: Codable, Equatable, Identifiable {
    var path: String
    var name: String
    var title: String
    var voice: String
    var duration: Double
    var paragraphs: [[TimedWord]]
    /// Added in 2.5; absent from older sidecars (then derived from the voice name). Sidecars from
    /// 2.5–2.6 may also carry a "quality" key; it's ignored.
    var voiceID: String? = nil
    /// The reading speed built into the audio, and where it came from (added with the library;
    /// absent from older sidecars).
    var speed: Double? = nil
    var info: Info? = nil

    /// What the app tells the engine about a generation; the engine copies it into the sidecar as is.
    struct Info: Codable, Equatable, Sendable {
        var pages: String? = nil        // "pp. 12–14"; nil for a whole document, pasted text or a link
        var source: String? = nil       // the PDF's path or the page's address
        var created: String? = nil      // ISO 8601, UTC
        /// The PDF the reader shows as the original document: the file itself, or the laid-out
        /// rendition of an EPUB, slides, a Word file… (in Caches, so it may be gone later). Added in 2.8.
        var document: String? = nil
        /// The pages that were read, "6-13, 24-50" (absent: all of them). Added in 2.8.
        var selection: String? = nil
    }

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }
    var sidecarURL: URL { URL(fileURLWithPath: (path as NSString).deletingPathExtension + ".narrate.json") }
    var fileSize: Int64 { (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64 ?? 0 }
    var format: String { (path as NSString).pathExtension.uppercased() }

    /// O(words): a whole book's sidecar is megabytes, so call it off the main thread. Atomic, so a
    /// crash mid-write never leaves a half sidecar that would make the audiobook unreopenable.
    func writeSidecar() throws {
        try JSONEncoder().encode(self).write(to: sidecarURL, options: .atomic)
    }

    /// Also O(words) — the engine writes a finished book's sidecar, and the app loads it off the main thread.
    static func load(sidecar: URL) throws -> Narration {
        var n = try decode(sidecar: sidecar)
        if !FileManager.default.fileExists(atPath: n.path) {
            // An exported pair: the audio sits next to the sidecar ("Book – Heart.mp3" beside
            // "Book – Heart.narrate.json"), not where Narrate first wrote it.
            let base = sidecar.path.replacingOccurrences(of: ".narrate.json", with: "", options: [.anchored, .backwards])
            let ext = (n.path as NSString).pathExtension
            let candidates = [ext] + ["mp3", "m4a", "wav"].filter { $0 != ext }
            guard let found = candidates.map({ base + "." + $0 }).first(where: { FileManager.default.fileExists(atPath: $0) }) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: n.path])
            }
            n.path = found
            n.name = (found as NSString).lastPathComponent
        }
        return n
    }

    /// The sidecar alone, whether or not its audio is still there (a book whose audio was removed to
    /// save space is re-made from this). O(words): off the main thread.
    static func decode(sidecar: URL) throws -> Narration {
        try JSONDecoder().decode(Narration.self, from: Data(contentsOf: sidecar))
    }
}

// MARK: - Formatting helpers

enum Format {
    static func time(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        let h = s / 3600, m = s % 3600 / 60, x = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, x) : String(format: "%d:%02d", m, x)
    }
    /// "5.4× real time" (whole numbers past 10: "23× real time").
    static func realtime(_ factor: Double) -> String {
        (factor >= 10 ? String(format: "%.0f", factor) : String(format: "%.1f", factor)) + "× real time"
    }
    /// "About 2 hr 5 min", "About 4 min", "Under a minute".
    static func remaining(_ seconds: Double) -> String {
        if seconds < 60 { return "Under a minute" }
        let rounded = max(60, (seconds / 60).rounded() * 60)
        let f = DateComponentsFormatter()
        f.unitsStyle = .short
        f.allowedUnits = rounded >= 3600 ? [.hour, .minute] : [.minute]
        f.maximumUnitCount = 2
        return "About " + (f.string(from: rounded) ?? time(seconds))
    }
    static func bytes(_ b: Int64) -> String {
        b > 1_000_000 ? String(format: "%.1f MB", Double(b) / 1e6) : "\(b / 1000) KB"
    }
}

// MARK: - Streaming timeline

/// The narration as it is being synthesized: the full text is known from the start, audio arrives
/// one chunk at a time (in whatever order the listener asked for). Chunk start offsets are exact
/// for synthesized chunks and estimated from word counts for the rest, so the reader can already
/// place every word on a time axis and seek anywhere.
@Observable @MainActor
final class Timeline {
    struct Chunk {
        let index: Int
        let paragraph: Int
        let wordOffset: Int          // first word of this chunk within its paragraph
        let wordCount: Int
        var url: URL? = nil          // set once synthesized
        var duration: Double? = nil
        var words: [(start: Double, end: Double)] = []   // relative to chunk start
        var isReady: Bool { url != nil }
    }

    let id = UUID()
    let title: String
    /// The voice speaking right now. A voice switched mid-book replaces the chunks (`adopt`) but
    /// keeps the timeline — and so the reader's text, scroll position and identity.
    private(set) var voiceID: String
    var voice: String { Voice.named(voiceID).name }
    let paragraphs: [[String]]       // words per paragraph (whitespace-split, same as the engine's)
    private(set) var chunks: [Chunk]
    /// Bumped whenever timings change so views can resync cheaply.
    private(set) var version = 0
    private(set) var offsets: [Double] = []      // chunk start times
    private(set) var duration: Double = 0
    private var secondsPerWord: Double

    init(title: String, voiceID: String, paragraphs: [[String]], chunks: [Chunk], speed: Double) {
        self.title = title; self.voiceID = voiceID
        self.paragraphs = paragraphs; self.chunks = chunks
        words = paragraphs.flatMap { $0 }
        var first: [Int] = [], n = 0
        first.reserveCapacity(paragraphs.count)
        for p in paragraphs { first.append(n); n += p.count }
        paragraphFirstWord = first
        secondsPerWord = 0.36 / speed
        recount()
        relayout()
    }

    /// A finished narration (one audio file, exact timings) as a single-chunk timeline.
    convenience init(narration n: Narration) {
        let paras = n.paragraphs.map { $0.map(\.text) }
        var chunk = Chunk(index: 0, paragraph: 0, wordOffset: 0, wordCount: paras.reduce(0) { $0 + $1.count })
        chunk.url = n.url; chunk.duration = n.duration
        chunk.words = n.paragraphs.flatMap { $0.map { (start: $0.start, end: $0.end) } }
        let id = n.voiceID ?? Voice.all.first { n.voice.hasPrefix($0.name) }?.id ?? Voice.all[0].id
        self.init(title: n.title, voiceID: id, paragraphs: paras, chunks: [chunk], speed: 1)
        singleFile = true
    }
    private(set) var singleFile = false

    /// Switch to another voice's chunks (from a second narration of the same paragraphs).
    func adopt(voiceID: String, chunks: [Chunk]) {
        self.voiceID = voiceID
        self.chunks = chunks
        singleFile = false
        recount()
        relayout()
    }

    /// The running totals, from scratch (a finished book's timeline arrives with its one chunk ready).
    private func recount() {
        readyCount = 0; readyWords = 0; readySeconds = 0
        for c in chunks where c.isReady { readyCount += 1; readyWords += c.wordCount; readySeconds += c.duration ?? 0 }
        if readyWords > 20 { secondsPerWord = readySeconds / Double(readyWords) }
    }

    /// Seconds a stretch of words should take in this voice, from what has been made so far.
    func estimatedSeconds(words: Int) -> Double { Double(words) * secondsPerWord }

    /// The chunk (in `chunks`) holding a word, by its position in reading order.
    static func chunk(containingWord g: Int, in chunks: [Chunk]) -> Int {
        var n = 0
        for c in chunks {
            if g < n + c.wordCount { return c.index }
            n += c.wordCount
        }
        return max(0, chunks.count - 1)
    }

    /// The chunk holding a word (by its position in reading order), and the word's place in it.
    func locate(word g: Int) -> (chunk: Int, offset: Int) {
        var n = 0
        for c in chunks {
            if g < n + c.wordCount { return (c.index, g - n) }
            n += c.wordCount
        }
        return (max(0, chunks.count - 1), 0)
    }

    /// The word being spoken at `time`, by its position in reading order.
    func wordIndex(at time: Double) -> Int {
        let starts = wordStarts()
        guard !starts.isEmpty else { return 0 }
        var lo = 0, hi = starts.count - 1, ans = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= time { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return ans
    }

    /// Every word in reading order, flattened (built once: a book has hundreds of thousands).
    let words: [String]
    /// Index in `words` of each paragraph's first word.
    let paragraphFirstWord: [Int]

    /// Kept up to date as chunks arrive, so the player bar can read them every frame for free.
    private(set) var readyCount = 0
    private(set) var readyWords = 0
    /// Audio made so far, in seconds of recording.
    private(set) var readySeconds = 0.0
    var isComplete: Bool { readyCount == chunks.count }
    /// How much of the book has been generated, by words (chunks vary in length), 0…1.
    var readyFraction: Double { words.isEmpty ? (isComplete ? 1 : 0) : min(1, Double(readyWords) / Double(words.count)) }
    /// Recording still to be made, in seconds (estimated from word counts).
    var remainingSeconds: Double { max(0, duration - readySeconds) }

    /// The stretches of the recording that have been generated, as times: neighbouring ready chunks
    /// make one stretch, so a book of thousands of chunks draws as a handful of shapes.
    func readyRuns() -> [ClosedRange<Double>] {
        var runs: [ClosedRange<Double>] = []
        var start: Double? = nil, end = 0.0
        for c in chunks {
            let s = offsets[c.index], e = s + estimatedDuration(of: c)
            if c.isReady {
                if start == nil { start = s }
                end = e
            } else if let s0 = start {
                runs.append(s0...end); start = nil
            }
        }
        if let s0 = start { runs.append(s0...end) }
        return runs
    }

    func receive(index: Int, url: URL, duration: Double, words: [(start: Double, end: Double)]) {
        guard chunks.indices.contains(index) else { return }
        if !chunks[index].isReady { readyCount += 1; readyWords += chunks[index].wordCount; readySeconds += duration }
        else { readySeconds += duration - (chunks[index].duration ?? 0) }
        chunks[index].url = url; chunks[index].duration = duration; chunks[index].words = words
        if readyWords > 20 { secondsPerWord = readySeconds / Double(readyWords) }
        relayout()
    }

    private func relayout() {
        var t = 0.0
        offsets = chunks.map { c in
            let start = t
            t += c.duration ?? Double(c.wordCount) * secondsPerWord
            return start
        }
        duration = t
        cachedStarts = nil
        version += 1
    }

    func estimatedDuration(of c: Chunk) -> Double { c.duration ?? Double(c.wordCount) * secondsPerWord }

    /// Which chunk a time falls in, and how far into it.
    func locate(_ time: Double) -> (chunk: Int, within: Double) {
        var lo = 0, hi = chunks.count - 1, ans = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if offsets[mid] <= time { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return (ans, max(0, time - offsets[ans]))
    }

    /// Absolute start time of every word, flattened in reading order. Unsynthesized chunks spread
    /// their words evenly across the chunk's estimated duration.
    func wordStarts() -> [Double] {
        if let c = cachedStarts { return c }
        let s = computeWordStarts()
        cachedStarts = s
        return s
    }
    /// `wordStarts()` for the current `version`. It's asked for many times a second (the reader,
    /// speed reading, paragraph jumps, voice switching); rebuilding it each time is O(words).
    @ObservationIgnored private var cachedStarts: [Double]?

    private func computeWordStarts() -> [Double] {
        var out: [Double] = []
        out.reserveCapacity(paragraphs.reduce(0) { $0 + $1.count })
        // Chunks are in reading order already (paragraph, wordOffset ascending).
        for c in chunks {
            let base = offsets[c.index]
            if c.isReady, c.words.count == c.wordCount {
                out += c.words.map { base + $0.start }
            } else {
                let step = estimatedDuration(of: c) / Double(max(1, c.wordCount))
                out += (0..<c.wordCount).map { base + Double($0) * step }
            }
        }
        return out
    }
}
