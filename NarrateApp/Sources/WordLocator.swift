import Foundation
import PDFKit

/// The PDF a reader's narration was made from, and the pages that were read.
struct ReaderDocument: Equatable, Sendable {
    let path: String
    let pages: IndexSet        // 1-based
}

/// Where each word of the narration is on the pages: the page and the characters of the page's
/// text it matches. The narration's text is a cleaned-up reading of the pages (no page numbers,
/// footnotes or running heads, hyphenated words rejoined, ligatures spelled out), so the two are
/// walked together, skipping whatever the narration left out.
final class WordLocator: @unchecked Sendable {
    /// Per word: the 0-based PDF page, or -1 where it couldn't be found (OCR'd text on a scan, say).
    private(set) var page: [Int32]
    private(set) var location: [Int32]
    private(set) var length: [Int32]
    /// Per page: the words found on it, by where they start on the page (for clicks).
    private var byPage: [Int: [(location: Int, word: Int)]] = [:]
    private(set) var placed = 0

    private struct Token { let norm: String; let page: Int32; let range: NSRange }

    init?(document: ReaderDocument, words: [String]) {
        guard let pdf = PDFDocument(url: URL(fileURLWithPath: document.path)) else { return nil }
        let n = words.count
        page = Array(repeating: -1, count: n)
        location = Array(repeating: 0, count: n)
        length = Array(repeating: 0, count: n)

        var tokens: [Token] = []
        for p in document.pages where p >= 1 && p <= pdf.pageCount {
            guard let text = pdf.page(at: p - 1)?.string as NSString? else { continue }
            tokens += Self.tokenize(text, page: Int32(p - 1))
        }
        guard !tokens.isEmpty else { return }

        let norms = words.map(Self.normalize)
        // Where each word occurs on the pages, for finding the place again after a stretch the
        // narration and the pages don't share (a table read in another order, a skipped note).
        var index: [String: [Int]] = [:]
        for (j, t) in tokens.enumerated() { index[t.norm, default: []].append(j) }

        var cursor = 0
        // A piece of a page token still to match ("andor" when "and" has matched "and/or").
        var partial: (token: Int, rest: Substring)? = nil
        for i in 0..<n {
            let w = norms[i]
            guard !w.isEmpty else { continue }
            if let p = partial {
                if p.rest.hasPrefix(w) {
                    assign(i, tokens[p.token])
                    let rest = p.rest.dropFirst(w.count)
                    partial = rest.isEmpty ? nil : (p.token, rest)
                    if rest.isEmpty { cursor = p.token + 1 }
                    continue
                }
                partial = nil
                cursor = p.token + 1
            }
            if let (j, span, rest) = Self.near(w, from: cursor, tokens: tokens) {
                if span == 2 { assign(i, tokens[j], tokens[j + 1]) } else { assign(i, tokens[j]) }
                if let rest { partial = (j, rest); cursor = j } else { cursor = j + span }
            } else if let j = Self.far(i, norms: norms, around: cursor, tokens: tokens, index: index) {
                assign(i, tokens[j])
                cursor = j + 1
            }
        }
        for i in 0..<n where page[i] >= 0 {
            byPage[Int(page[i]), default: []].append((Int(location[i]), i))
            placed += 1
        }
        for p in byPage.keys { byPage[p]?.sort { $0.location < $1.location } }
    }

    private func assign(_ i: Int, _ t: Token, _ next: Token? = nil) {
        page[i] = t.page
        location[i] = Int32(t.range.location)
        let end = next.map { $0.page == t.page ? NSMaxRange($0.range) : NSMaxRange(t.range) } ?? NSMaxRange(t.range)
        length[i] = Int32(end - t.range.location)
    }

    /// The word just ahead on the pages: the token, how many tokens it spans (2 for a word
    /// hyphenated across a line), and what's left of the token when the word is only its
    /// beginning ("and" of "and/or").
    private static func near(_ w: String, from: Int, tokens: [Token]) -> (Int, Int, Substring?)? {
        let end = min(tokens.count, from + 40)
        guard from < end else { return nil }
        for j in from..<end {
            let t = tokens[j].norm
            if t == w { return (j, 1, nil) }
            if w.hasPrefix(t), j + 1 < tokens.count, t + tokens[j + 1].norm == w { return (j, 2, nil) }
            if t.hasPrefix(w), w.count >= 2 { return (j, 1, t.dropFirst(w.count)) }
        }
        return nil
    }

    /// The place on the pages, further back or ahead, where this word and the four after it appear
    /// together — the nearest such place to where reading was. Five words in a row rarely recur,
    /// so a common word ("the") a few pages on isn't taken for this one.
    private static func far(_ i: Int, norms: [String], around cursor: Int, tokens: [Token],
                            index: [String: [Int]]) -> Int? {
        guard let spots = index[norms[i]] else { return nil }
        var next: [String] = []
        var k = i + 1
        while next.count < 4, k < norms.count { if !norms[k].isEmpty { next.append(norms[k]) }; k += 1 }
        var best: Int? = nil
        for j in spots where abs(j - cursor) < 20_000 {
            guard j + next.count < tokens.count else { continue }
            var ok = true
            for (d, w) in next.enumerated() where tokens[j + 1 + d].norm != w { ok = false; break }
            if ok, best.map({ abs(j - cursor) < abs($0 - cursor) }) ?? true { best = j }
        }
        return best
    }

    static func normalize(_ s: String) -> String {
        let folded = s.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(String.UnicodeScalarView(folded.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }))
    }

    private static func tokenize(_ text: NSString, page: Int32) -> [Token] {
        var out: [Token] = []
        let len = text.length
        var i = 0
        let space = CharacterSet.whitespacesAndNewlines
        while i < len {
            while i < len, let u = UnicodeScalar(text.character(at: i)), space.contains(u) { i += 1 }
            let start = i
            while i < len {
                let c = text.character(at: i)
                if let u = UnicodeScalar(c), space.contains(u) { break }
                i += 1
            }
            guard i > start else { continue }
            let r = NSRange(location: start, length: i - start)
            let norm = normalize(text.substring(with: r))
            if !norm.isEmpty { out.append(Token(norm: norm, page: page, range: r)) }
        }
        return out
    }

    /// The word at a character on a page (a click), or the nearest one before it.
    func word(onPage p: Int, at char: Int) -> Int? {
        guard let list = byPage[p], !list.isEmpty else { return nil }
        var lo = 0, hi = list.count - 1, ans = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if list[mid].location <= char { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return list[max(0, ans)].word
    }

    /// The nearest word at or before `i` that was found on a page (to keep a page in view while the
    /// narration reads something that isn't printed there).
    func lastPlaced(atOrBefore i: Int) -> Int? {
        var k = min(i, page.count - 1)
        while k >= 0, i - k < 400 {
            if page[k] >= 0 { return k }
            k -= 1
        }
        return nil
    }
}
