import Foundation
import UniformTypeIdentifiers

/// Every kind of file Narrate reads, and who lays it out into pages.
///
/// Whatever the file, it ends up as a PDF (the file itself, or a *rendition* in the cache), so the
/// page picker, OCR, Save as PDF and the reader's document view treat everything the same way:
/// - PDFs are read as they are.
/// - EPUBs, Kindle books, FictionBook, XPS, comics, text, Markdown and pictures are laid out by the
///   engine (MuPDF).
/// - Office documents (Word, PowerPoint, Excel), RTF, OpenDocument text and web pages are laid out
///   here, by Quick Look and WebKit, which draw them much as Word, PowerPoint or Safari would.
enum DocumentKind: Equatable, Sendable {
    case pdf
    case engine(String)             // laid out by the engine: its label ("EPUB", "MOBI", …)
    case web(WebRendition.Source)   // laid out by the app

    /// The kind of a file, by its extension (an unpacked EPUB is a folder ending in .epub). nil when
    /// Narrate can't read it.
    init?(url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" { self = .pdf; return }
        if let label = Self.engineTypes[ext] { self = .engine(label); return }
        if let source = Self.webTypes[ext] { self = .web(source); return }
        return nil
    }

    /// "PDF", "Word document", "Slides"… — how the setup screen and messages name it.
    var label: String {
        switch self {
        case .pdf: return "PDF"
        case .engine(let l): return l
        case .web(let s): return s.label
        }
    }

    /// What the file is called in a sentence: "that PDF", "that EPUB", "that presentation".
    var noun: String {
        switch self {
        case .pdf: return "PDF"
        case .engine(let l): return ["Text", "Markdown", "Image", "Comic", "SVG"].contains(l) ? "file" : l
        case .web(let s): return s.noun
        }
    }

    /// The SF Symbol on the setup screen's document card.
    var symbol: String {
        switch self {
        case .pdf: return "doc.text.fill"
        case .engine(let l):
            switch l {
            case "EPUB", "MOBI", "Kindle", "FB2": return "book.closed.fill"
            case "Image", "SVG": return "photo.fill"
            case "Comic": return "book.pages.fill"
            default: return "doc.plaintext.fill"
            }
        case .web(let s):
            switch s {
            case .slides: return "rectangle.on.rectangle.angled.fill"
            case .spreadsheet: return "tablecells.fill"
            case .webPage: return "globe"
            case .picture: return "photo.fill"
            default: return "doc.richtext.fill"
            }
        }
    }

    /// Paged like a book (the picker says "book" rather than "PDF").
    var isBook: Bool {
        if case .engine(let l) = self { return ["EPUB", "MOBI", "Kindle", "FB2"].contains(l) }
        return false
    }

    // MARK: The tables

    /// Laid out by the engine (see engine/narrate/formats.py and epub_text.py).
    static let engineTypes: [String: String] = [
        "epub": "EPUB",
        "mobi": "MOBI", "azw": "Kindle", "azw3": "Kindle", "prc": "MOBI", "pdb": "MOBI",
        "fb2": "FB2", "fbz": "FB2",
        "xps": "XPS", "oxps": "XPS", "cbz": "Comic", "cbr": "Comic", "svg": "SVG",
        "txt": "Text", "text": "Text", "md": "Markdown", "markdown": "Markdown",
        "png": "Image", "jpg": "Image", "jpeg": "Image", "gif": "Image", "bmp": "Image", "tif": "Image",
        "tiff": "Image", "webp": "Image", "jp2": "Image", "psd": "Image",
    ]

    /// Laid out here (see WebRendition).
    static let webTypes: [String: WebRendition.Source] = [
        "docx": .word, "doc": .word, "docm": .word, "dotx": .word, "dot": .word,
        "pptx": .slides, "ppt": .slides, "pptm": .slides, "ppsx": .slides, "pps": .slides, "potx": .slides,
        "xlsx": .spreadsheet, "xls": .spreadsheet, "xlsm": .spreadsheet,
        "rtf": .richText, "rtfd": .richText, "odt": .richText, "wpd": .richText, "wordml": .richText,
        "html": .webPage, "htm": .webPage, "xhtml": .webPage, "webarchive": .webPage,
        // iPhone photos: MuPDF doesn't read HEIC, ImageIO does.
        "heic": .picture, "heif": .picture,
    ]

    /// The types the Open panel accepts (besides Narrate's own audiobooks).
    static var contentTypes: [UTType] {
        var types: [UTType] = [.pdf, .epub]
        if let folder = UTType("org.idpf.epub-folder") { types.append(folder) }
        for ext in engineTypes.keys.sorted() + webTypes.keys.sorted() {
            if let t = UTType(filenameExtension: ext), !types.contains(t) { types.append(t) }
        }
        return types
    }

    /// "PDF, EPUB, Word, PowerPoint…" — for messages that list what can be opened.
    static let summary = "a PDF, EPUB, Word or PowerPoint file, text, a picture"
}
