import Foundation
import Observation

/// Search inside the open book. Typing finds passages by their words at once; Return also asks the
/// on-device model what the search means, which widens the search and re-ranks the closest
/// passages. Choosing a result plays the book from there.
///
/// The index is built the first time the search opens (a second or two for a long book, off the
/// main thread), kept while the book is open and dropped with it: nothing is written to disk.
@Observable @MainActor
final class BookSearch {
    enum Stage: Equatable {
        case idle
        case understanding      // the model is reading the search
        case ranking            // the model is rating the passages
        case rankingMore        // the first dozen are rated and shown; it's rating the next
    }

    var isPresented = false {
        didSet { if isPresented && !oldValue { opened() } }
    }
    /// What's typed. Changing it searches again (by words; by meaning only on Return).
    var query = "" {
        didSet { if query != oldValue { typed() } }
    }
    private(set) var results: [SearchMatch] = []
    /// The (trimmed) search `results` are for: for a moment after a keystroke, the previous one.
    private(set) var resultsQuery = ""
    /// The search the latest keyword search was started for (edits that only add spaces don't redo it).
    private var searchedQuery = ""
    /// Bumped to put the cursor in the search field (⌘F while the panel is already open).
    private(set) var focusRequest = 0
    private(set) var isIndexing = false
    private(set) var stage: Stage = .idle
    /// The search the results were ranked by meaning for (nil while they're keyword matches).
    private(set) var rankedQuery: String?
    /// Said above the results when they're only the nearest thing (see `finishSmart`).
    private(set) var note: String?
    private(set) var smart = SmartSearch.availability

    private(set) var index: SearchIndex?
    private weak var timeline: Timeline?
    private var buildTask: Task<Void, Never>?
    private var typingTask: Task<Void, Never>?
    private var smartTask: Task<Void, Never>?

    nonisolated static let resultLimit = 12
    /// How many passages the model rates when searching by meaning (in dozens).
    nonisolated static let meaningCandidates = 24

    var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isRankedByMeaning: Bool { rankedQuery != nil && rankedQuery == trimmedQuery }
    var canSearchByMeaning: Bool { smart == .available && index != nil && !trimmedQuery.isEmpty && !isRankedByMeaning }

    /// Opens the panel, or puts the cursor back in its field if it's open.
    func show() {
        isPresented = true
        focusRequest += 1
    }

    /// A new book in the reader (or none): forget the last one's index and search.
    func attach(_ t: Timeline?) {
        guard t !== timeline else { return }
        buildTask?.cancel(); typingTask?.cancel(); smartTask?.cancel()
        buildTask = nil; typingTask = nil; smartTask = nil
        timeline = t
        index = nil; isIndexing = false
        isPresented = false
        query = ""
        results = []; resultsQuery = ""; searchedQuery = ""
        stage = .idle; rankedQuery = nil; note = nil
    }

    private func opened() {
        smart = SmartSearch.availability
        if smart == .available { SmartSearch.prewarm() }
        guard index == nil, buildTask == nil, let t = timeline else { return }
        isIndexing = true
        let paragraphs = t.paragraphs
        buildTask = Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) { SearchIndex(paragraphs: paragraphs) }.value
            guard let self, !Task.isCancelled, self.timeline === t else { return }
            self.index = built
            self.isIndexing = false
            self.buildTask = nil
            if !self.trimmedQuery.isEmpty { self.typed(force: true) }
        }
    }

    // MARK: By words, as you type

    private func typed(force: Bool = false) {
        let q = trimmedQuery
        // Spaces added or taken away at the ends change nothing: keep the results (and a ranking by
        // meaning, or one under way).
        guard force || q != searchedQuery else { return }
        smartTask?.cancel(); smartTask = nil
        stage = .idle; note = nil; rankedQuery = nil
        typingTask?.cancel(); typingTask = nil
        guard let index else { return }          // searched once the index is ready
        searchedQuery = q
        guard !q.isEmpty else { results = []; resultsQuery = ""; return }
        typingTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(90))     // one search per pause, not per key
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .userInitiated) {
                index.search(index.query(q), limit: Self.resultLimit)
            }.value
            guard let self, !Task.isCancelled, self.trimmedQuery == q else { return }
            self.results = found
            self.resultsQuery = q
        }
    }

    /// Makes sure `results` are for what's in the field right now (Return straight after a keystroke
    /// must not act on the previous search's results). A keyword search takes milliseconds.
    func catchUp() {
        let q = trimmedQuery
        guard let index, resultsQuery != q, stage == .idle else { return }
        typingTask?.cancel(); typingTask = nil
        searchedQuery = q
        results = q.isEmpty ? [] : index.search(index.query(q), limit: Self.resultLimit)
        resultsQuery = q
    }

    // MARK: By meaning, on Return

    func searchByMeaning() {
        let q = trimmedQuery
        guard canSearchByMeaning, let index else { return }
        typingTask?.cancel()
        smartTask?.cancel()
        note = nil
        stage = .understanding
        smartTask = Task { [weak self] in
            let original = index.query(q)
            let ownWords = index.matchesAny(original)
            var widened = original
            var answered = false
            // 1. What the search means, in words the book might use.
            if let x = try? await SmartSearch.expand(q) {
                answered = true
                widened.add(x.keywords.flatMap(index.knownTerms), weight: 0.6)
                widened.add(x.related.flatMap(index.knownTerms), weight: 0.4)
                widened.add(Array(Set(index.knownTerms(x.passage))), weight: 0.25)
            }
            guard let self, !Task.isCancelled else { return }
            let candidates = await Task.detached(priority: .userInitiated) { [widened] in
                index.search(widened, limit: Self.meaningCandidates)
            }.value
            guard !Task.isCancelled else { return }
            self.results = Array(candidates.prefix(Self.resultLimit))
            self.resultsQuery = q
            guard !candidates.isEmpty else { self.finishSmart(q, ownWords: ownWords, best: nil, answered: answered); return }

            // 2. Which of those are about it: the first dozen, shown as soon as they're rated, then
            // the next dozen (rating 24 rather than 12 ranks better, but takes about 6 s instead of 4).
            let texts = candidates.map { index.text(from: $0.snippetStart, count: 80) }
            var ratings: [Int: Int] = [:]
            for batch in stride(from: 0, to: candidates.count, by: Self.resultLimit) {
                self.stage = batch == 0 ? .ranking : .rankingMore
                let range = batch..<min(candidates.count, batch + Self.resultLimit)
                if let r = try? await SmartSearch.rate(q, passages: Array(texts[range])) {
                    for (k, v) in r { ratings[batch + k] = v }
                }
                guard !Task.isCancelled else { return }
                // Nothing rated in the first dozen: the model isn't answering for this search, and
                // asking about another dozen would only keep the panel waiting.
                if ratings.isEmpty { break }
                self.results = Self.rank(candidates, ratings, through: range.upperBound)
            }
            self.finishSmart(q, ownWords: ownWords, best: ratings.values.max(), answered: answered || !ratings.isEmpty)
        }
    }

    /// The first `count` candidates by the model's rating, and among equal ratings in keyword order.
    /// A passage the model didn't rate counts as 1.5, between "loosely related" and "discusses it".
    nonisolated static func rank(_ candidates: [SearchMatch], _ ratings: [Int: Int], through count: Int) -> [SearchMatch] {
        let n = Double(candidates.count)
        var ranked = Array(candidates.prefix(count))
        for i in ranked.indices {
            ranked[i].relevance = ratings[i]
            ranked[i].score = (ratings[i].map(Double.init) ?? 1.5) + 0.9 * (1 - Double(i) / n)
        }
        ranked.sort { $0.score > $1.score }
        return ranked
    }

    /// Results are never hidden on the model's say-so (it misjudges now and then), but when nothing
    /// is clearly about the search, or the book never uses its words, the panel says so.
    private func finishSmart(_ q: String, ownWords: Bool, best: Int?, answered: Bool) {
        stage = .idle
        rankedQuery = answered ? q : nil     // unanswered, Return tries again
        smartTask = nil
        if !answered {
            note = results.isEmpty ? "The on-device model didn't answer. Press Return to try again."
                                   : "The on-device model didn't answer, so these just match your words. Press Return to try again."
        } else if results.isEmpty {
            note = "Nothing in the book comes close to this."
        } else if !ownWords {
            note = "The book doesn't use these words. These passages come closest in meaning."
        } else if let best, best < 3 {
            note = "Nothing here is mainly about this. These passages come closest."
        } else {
            note = nil
        }
    }
}
