import Foundation
import NaturalLanguage

// In-book search, the part that needs no model: the book is cut into passages of a paragraph or
// a few, and ranked with BM25 over two fields, the passage itself and the headings it sits under
// (a match in the chapter title counts for every passage of that chapter, a little). Words are
// reduced to their dictionary form ("theologians" and "theology's" find "theology"), so a search
// does not have to guess the book's exact wording. Everything stays on the Mac, in memory: the
// index of a long book builds in a second or two in the background and is dropped with the reader.
//
// Measured on a 750-passage philosophy textbook against 36 hand-judged searches: nDCG@10 0.44
// (plain BM25 0.41), with searches by meaning further improved by `SmartSearch` where the on-device
// model is available.

/// One stretch of the book a search can return: whole paragraphs (or a long one's sentences),
/// about a hundred words, in reading order.
struct SearchPassage: Sendable {
    let firstWord: Int      // index into the timeline's words
    let wordCount: Int
    let heading: String     // the headings it sits under, "Chapter / Section"
}

/// A ranked passage, and where in it the match is: the snippet, which is also where playback starts.
struct SearchMatch: Sendable, Identifiable, Equatable {
    var id: Int { passage }
    let passage: Int
    var score: Double
    /// The model's 0–3 rating, once the smart pass has run.
    var relevance: Int? = nil
    var snippetStart: Int   // index into the timeline's words, at a sentence start
    var snippetEnd: Int
    /// Words of the snippet that match the search, as indices into the timeline's words.
    var hits: [Int]
}

/// A bag of index terms with weights: the searcher's own words count 1, the model's suggestions less.
struct WeightedQuery: Sendable {
    private(set) var weights: [String: Double] = [:]
    var isEmpty: Bool { weights.isEmpty }
    var terms: [String] { Array(weights.keys) }

    mutating func add(_ terms: [String], weight: Double, sum: Bool = false) {
        for t in terms {
            if let old = weights[t] { weights[t] = sum ? old + weight : max(old, weight) } else { weights[t] = weight }
        }
    }
}

final class SearchIndex: Sendable {
    let passages: [SearchPassage]
    private let words: [String]
    private let analyzer: SearchAnalyzer
    private let termIDs: [String: Int32]
    private let postings: [[Posting]]           // by term id
    private let lengths: [(body: UInt16, heading: UInt16)]
    private let average: (body: Double, heading: Double)
    /// Global word index → its terms (a word like "self-knowledge" gives two), for snippets.
    private let wordTerms: [[Int32]]

    struct Posting: Sendable { let passage: Int32; let body: UInt16; let heading: UInt16 }

    static let headingWeight = 0.4
    static let k1 = 1.2, b = 0.75

    var passageCount: Int { passages.count }
    var wordCount: Int { words.count }

    /// O(words); run it off the main thread. `paragraphs` are the timeline's, words in reading order.
    /// `passages` is for tests: the book's own cut is used otherwise.
    init(paragraphs: [[String]], passages given: [SearchPassage]? = nil) {
        let words = paragraphs.flatMap { $0 }
        self.words = words
        let analyzer = SearchAnalyzer(sample: words.prefix(3000).joined(separator: " "))
        let passages = given ?? Self.passages(paragraphs)

        // Every distinct word form is lemmatized once, not every occurrence: a long book has a few
        // hundred thousand words but only some tens of thousands of forms.
        analyzer.learn(words)
        var termIDs: [String: Int32] = [:]
        func id(_ t: String) -> Int32 {
            if let i = termIDs[t] { return i }
            let i = Int32(termIDs.count); termIDs[t] = i; return i
        }
        var wordTerms = [[Int32]](); wordTerms.reserveCapacity(words.count)
        for w in words { wordTerms.append(analyzer.terms(ofWord: w).map(id)) }

        var headingTerms: [String: [Int32]] = [:]
        for p in passages where headingTerms[p.heading] == nil { headingTerms[p.heading] = analyzer.terms(ofText: p.heading).map(id) }

        var postings = [[Posting]](repeating: [], count: termIDs.count)
        var lengths: [(body: UInt16, heading: UInt16)] = []
        lengths.reserveCapacity(passages.count)
        var sumBody = 0.0, sumHeading = 0.0
        for (pi, p) in passages.enumerated() {
            var counts: [Int32: (UInt16, UInt16)] = [:]
            var body = 0
            for g in p.firstWord..<(p.firstWord + p.wordCount) {
                for t in wordTerms[g] { counts[t, default: (0, 0)].0 &+= 1; body += 1 }
            }
            let heading = headingTerms[p.heading] ?? []
            for t in heading { counts[t, default: (0, 0)].1 &+= 1 }
            for (t, c) in counts { postings[Int(t)].append(Posting(passage: Int32(pi), body: c.0, heading: c.1)) }
            lengths.append((UInt16(min(body, 65535)), UInt16(min(heading.count, 65535))))
            sumBody += Double(body); sumHeading += Double(heading.count)
        }
        let n = Double(max(1, passages.count))
        self.passages = passages
        self.analyzer = analyzer
        self.termIDs = termIDs
        self.postings = postings
        self.lengths = lengths
        self.average = (max(sumBody / n, 1e-9), max(sumHeading / n, 1e-9))
        self.wordTerms = wordTerms
    }

    // MARK: Searching

    /// The searcher's words as index terms (weight 1 each, repeated words count more).
    func query(_ text: String, weight: Double = 1) -> WeightedQuery {
        var q = WeightedQuery()
        q.add(analyzer.terms(ofText: text), weight: weight, sum: true)
        return q
    }

    /// Terms of `text` that the book contains (for the model's suggestions: words the book never
    /// uses can't find anything, so they're dropped before they cost anything).
    func knownTerms(_ text: String) -> [String] { analyzer.terms(ofText: text).filter { termIDs[$0] != nil } }

    /// Does the book contain any of the searcher's own words?
    func matchesAny(_ q: WeightedQuery) -> Bool { q.terms.contains { termIDs[$0] != nil } }

    func search(_ q: WeightedQuery, limit: Int) -> [SearchMatch] {
        let n = Double(passages.count)
        var scores = [Double](repeating: 0, count: passages.count)
        for (t, qw) in q.weights {
            guard let id = termIDs[t] else { continue }
            let list = postings[Int(id)]
            let df = Double(list.count)
            let idf = Foundation.log(1 + (n - df + 0.5) / (df + 0.5))
            for p in list {
                let d = Int(p.passage)
                var tf = 0.0
                if p.body > 0 { tf += Double(p.body) / (1 - Self.b + Self.b * Double(lengths[d].body) / average.body) }
                if p.heading > 0 {
                    tf += Self.headingWeight * Double(p.heading) / (1 - Self.b + Self.b * Double(lengths[d].heading) / average.heading)
                }
                if tf > 0 { scores[d] += qw * idf * tf * (Self.k1 + 1) / (tf + Self.k1) }
            }
        }
        // Top `limit` without sorting every passage of a long book.
        var top: [(Int, Double)] = []
        for (d, s) in scores.enumerated() where s > 0 {
            if top.count < limit { top.append((d, s)); if top.count == limit { top.sort { $0.1 > $1.1 } } }
            else if s > top[limit - 1].1 {
                top[limit - 1] = (d, s)
                var i = limit - 1
                while i > 0 && top[i].1 > top[i - 1].1 { top.swapAt(i, i - 1); i -= 1 }
            }
        }
        if top.count < limit { top.sort { $0.1 > $1.1 || ($0.1 == $1.1 && $0.0 < $1.0) } }
        return top.map { match(passage: $0.0, score: $0.1, query: q) }
    }

    /// The best window of a passage for these terms, started at a sentence start.
    func match(passage pi: Int, score: Double, query q: WeightedQuery) -> SearchMatch {
        let p = passages[pi]
        let first = p.firstWord, end = p.firstWord + p.wordCount
        let ids = Dictionary(uniqueKeysWithValues: q.weights.compactMap { t, w in termIDs[t].map { ($0, w) } })
        let window = Self.snippetWords
        var best = first, bestScore = -1.0
        var hits: [Int] = []
        for g in first..<end where wordTerms[g].contains(where: { ids[$0] != nil }) { hits.append(g) }
        // Slide over the hits: each window starts at a hit and scores the distinct terms inside it.
        for h in hits {
            var seen = Set<Int32>(), s = 0.0
            for g in h..<min(end, h + window) {
                for t in wordTerms[g] where ids[t] != nil && !seen.contains(t) { seen.insert(t); s += ids[t]! }
            }
            if s > bestScore + 1e-9 { bestScore = s; best = h }
        }
        // Back to the start of that sentence (or the passage), so playback starts somewhere sensible,
        // but never so far back that the match itself falls out of the snippet.
        var start = best
        while start > first && best - start < window / 2 && !Self.endsSentence(words[start - 1]) { start -= 1 }
        if start > first && !Self.endsSentence(words[start - 1]) { start = best }
        let snippetEnd = min(end, max(start + window, best + window / 2))
        return SearchMatch(passage: pi, score: score, snippetStart: start, snippetEnd: snippetEnd,
                           hits: hits.filter { $0 >= start && $0 < snippetEnd })
    }

    static let snippetWords = 40

    /// The words of a stretch, joined for display or for the model.
    func text(from start: Int, count: Int) -> String {
        let a = max(0, start), b = min(words.count, start + count)
        return a < b ? words[a..<b].joined(separator: " ") : ""
    }
    func word(_ g: Int) -> String { words.indices.contains(g) ? words[g] : "" }

    // MARK: Passages

    /// A word that ends a sentence ("know." "why?" "end.”"), but not a bare ". . ." of an ellipsis.
    static func endsSentence(_ w: String) -> Bool {
        var s = Substring(w)
        while let l = s.last, "\"'”’)]".contains(l) { s.removeLast() }
        guard let l = s.last, l == "." || l == "!" || l == "?" else { return false }
        return s.contains { $0.isLetter || $0.isNumber } && !s.hasSuffix("..") && !s.hasSuffix("…")
    }

    /// A short line that doesn't end like a sentence: a chapter or section title.
    static func isHeading(_ p: [String]) -> Bool {
        guard !p.isEmpty, p.count <= 12, let f = p[0].first, f.isUppercase || f.isNumber else { return false }
        if isChapterNumber(p.joined(separator: " ")) { return true }      // "Chapter 3." ends like a sentence
        guard let last = p.last, !endsSentence(last), last.last != ",", last.last != ":" else { return false }
        return !p[0].hasPrefix("-")
    }

    /// "Chapter 3", "PART IV.", "Book 2": a line that only numbers the chapter whose title follows.
    static func isChapterNumber(_ line: String) -> Bool {
        line.range(of: #"^(chapter|part|book)\s+[0-9ivxlc]+\.?$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static let targetWords = 80, longParagraph = 220, pieceWords = 120

    static func passages(_ paragraphs: [[String]]) -> [SearchPassage] {
        var out: [SearchPassage] = []
        var chapter = "", section = "", afterChapterNumber = false
        // The passage being gathered; `headingsOnly` while it holds nothing but headings so far, and
        // `opensWithHeading` if it began at one (a chapter's title and epigraph, say).
        var pending: (start: Int, count: Int, heading: String, headingsOnly: Bool, opensWithHeading: Bool)? = nil
        func emit() {
            if let p = pending, p.count > 0 { out.append(SearchPassage(firstWord: p.start, wordCount: p.count, heading: p.heading)) }
            pending = nil
        }
        func headingText() -> String {
            chapter.isEmpty || chapter == section ? section : section.isEmpty ? chapter : chapter + " / " + section
        }
        var g = 0
        for p in paragraphs {
            let first = g
            g += p.count
            guard !p.isEmpty else { continue }
            if isHeading(p) {
                let line = p.joined(separator: " ")
                let chapterNumber = isChapterNumber(line)
                if chapterNumber || afterChapterNumber
                    || line.range(of: #"^(chapter|part)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
                    || (line == line.uppercased() && line.contains(where: \.isLetter)) {
                    if !chapterNumber { chapter = line; section = "" }
                } else {
                    section = line
                }
                afterChapterNumber = chapterNumber
                // A heading opens a passage (and is part of it: it's spoken too). Consecutive headings
                // ("Chapter 3", then its title) stay together; a few stray words before a heading join
                // the passage before them rather than standing alone.
                // A long run of heading-like lines (a contents page, an index, verse) is cut like text.
                if var q = pending, q.headingsOnly, q.count + p.count <= targetWords {
                    q.count += p.count; q.heading = headingText(); pending = q
                    continue
                }
                if let q = pending, q.count < 25, !q.opensWithHeading, let last = out.popLast() {
                    out.append(SearchPassage(firstWord: last.firstWord, wordCount: last.wordCount + q.count, heading: last.heading))
                    pending = nil
                }
                emit()
                pending = (first, p.count, headingText(), true, true)
                continue
            }
            afterChapterNumber = false
            if pending == nil { pending = (first, 0, headingText(), false, false) }
            pending!.headingsOnly = false
            if p.count > longParagraph {
                // A long paragraph goes in sentence-sized pieces; the first joins what's pending.
                var i = 0
                while i < p.count {
                    let n = cut(p, from: i)
                    if pending == nil { pending = (first + i, 0, headingText(), false, false) }
                    pending!.count += n
                    emit()
                    i += n
                }
                continue
            }
            pending!.count += p.count
            if pending!.count >= targetWords { emit() }
        }
        emit()
        return out
    }

    /// How many words from `i` make the next piece of a long paragraph: about `pieceWords`, ended at
    /// a sentence end where there is one, and never leaving a scrap at the end.
    private static func cut(_ p: [String], from i: Int) -> Int {
        let left = p.count - i
        if left <= pieceWords + 40 { return left }
        var j = i + pieceWords
        let lo = i + pieceWords / 2, hi = min(p.count - 20, i + pieceWords + 60)
        if let e = (j..<hi).first(where: { endsSentence(p[$0]) }) { return e - i + 1 }
        j = i + pieceWords
        if let e = stride(from: j, to: lo, by: -1).first(where: { endsSentence(p[$0]) }) { return e - i + 1 }
        return pieceWords
    }
}

/// Words → index terms: lower case, dictionary form, without the commonest function words.
final class SearchAnalyzer: @unchecked Sendable {
    private let language: NLLanguage?
    private var lemmas: [String: String] = [:]      // word form → lemma ("" = a stopword)
    private let lock = NSLock()

    init(sample: String) {
        let r = NLLanguageRecognizer()
        r.processString(sample)
        let lang = r.dominantLanguage
        language = lang.flatMap { NLTagger.availableTagSchemes(for: .word, language: $0).contains(.lemma) ? $0 : nil }
    }

    /// Splits a word as printed ("Luther’s," "self-knowledge") into lower-case forms.
    static func forms(_ word: String) -> [String] {
        var out: [String] = [], cur = ""
        var w = word.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        if w.hasSuffix("'s") || w.hasSuffix("'s,") || w.hasSuffix("'s.") {
            if let r = w.range(of: "'s", options: .backwards) { w.removeSubrange(r) }
        }
        for ch in w {
            if ch.isLetter || ch.isNumber { cur.append(ch) } else if !cur.isEmpty { out.append(cur); cur = "" }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// Lemmatizes every new form among `words` in one tagger pass.
    func learn<S: Sequence>(_ words: S) where S.Element == String {
        var fresh = Set<String>()
        lock.lock()
        for w in words { for f in Self.forms(w) where lemmas[f] == nil { fresh.insert(f) } }
        lock.unlock()
        guard !fresh.isEmpty else { return }
        let list = Array(fresh)
        var found: [String: String] = [:]
        found.reserveCapacity(list.count)
        if let language {
            // One form per line: the tagger lemmatizes each on its own, without sentence context. A
            // little less accurate than in place, but it's per distinct form, so a long book takes a
            // second instead of a minute, and a search is analyzed exactly the same way as the book.
            let text = list.joined(separator: "\n")
            let tagger = NLTagger(tagSchemes: [.lemma])
            tagger.string = text
            tagger.setLanguage(language, range: text.startIndex..<text.endIndex)
            var i = 0
            var lineStart = text.startIndex
            // Walk lines and tokens together: lines are in `list` order.
            tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lemma,
                                 options: [.omitPunctuation, .omitWhitespace, .omitOther]) { tag, r in
                while i < list.count, let nl = text[lineStart...].firstIndex(of: "\n"), nl < r.lowerBound {
                    i += 1; lineStart = text.index(after: nl)
                }
                if i < list.count, found[list[i]] == nil, let l = tag?.rawValue.lowercased(), !l.isEmpty {
                    found[list[i]] = Self.forms(l).first ?? list[i]
                }
                return true
            }
        }
        lock.lock()
        for f in list {
            let lemma = found[f] ?? f
            // Only the word as written is checked: "beings" and "wills" lemmatize to "be" and "will"
            // but are what a philosophy book is about.
            let stop = f.count < 2 || lemma.count < 2 || Self.stopwords.contains(f)
                || f.allSatisfy(\.isNumber) && f.count < 3
            lemmas[f] = stop ? "" : lemma
        }
        lock.unlock()
    }

    func terms(ofWord w: String) -> [String] {
        let fs = Self.forms(w)
        lock.lock(); defer { lock.unlock() }
        return fs.compactMap { f in
            guard let l = lemmas[f] else { return nil }
            return l.isEmpty ? nil : l
        }
    }

    func terms(ofText text: String) -> [String] {
        let ws = text.split(whereSeparator: \.isWhitespace).map(String.init)
        learn(ws)
        return ws.flatMap { terms(ofWord: $0) }
    }

    static let stopwords: Set<String> = Set("""
    a about above after again against all also am an and any are as at be because been before below between both \
    but by can cannot could did do does doing done down during each either else ever every few for from further get gets got \
    had has have having he her here hers herself him himself his how however i if in into is it its itself just let \
    may me might more most much must my myself neither no nor not now of off often on once only or other others \
    otherwise our ours ourselves out over own per perhaps quite rather really same say says said shall she should since so \
    some something such than that the their theirs them themselves then there these they this those though \
    through thus to too under until up upon us very via was we were what whatever when whenever where whether which \
    while who whom whose why will with within without would yet you your yours yourself yourselves \
    s t d ll m re ve dont doesnt didnt isnt arent wasnt werent cant couldnt wouldnt shouldnt wont im ive youre theyre \
    thats whats lets heres theres hes shes okay
    """.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init))
}
