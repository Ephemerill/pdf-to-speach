import Foundation
import FoundationModels

// Searching by meaning, with Apple's on-device language model (macOS 26 and later, Apple Intelligence
// turned on). Nothing leaves the Mac. The model does two small jobs around the keyword index:
//
//   1. expand  — turns "Luther's basic theological writings" into words the book would use
//                ("justification", "faith", "Ninety-five Theses"…), which widen the keyword search;
//   2. rate    — reads the dozen best passages and scores each 0–3 for how much it is about the
//                search, which puts the passages that discuss it above ones that only share words.
//
// On the benchmark this lifted nDCG@10 from 0.44 to 0.55 (searches phrased as questions or in
// other words than the book's gained most), for about four seconds of model time per search.
//
// Both run as plain text on the model with permissive guardrails: with structured output the default
// guardrails refused about four searches in ten over ordinary book topics (God, death, free will),
// and plain text is also the faster of the two. Every answer has a hard length cap: without one the
// model occasionally repeats itself until its context runs out, which took minutes.

enum SmartSearch {
    struct Expansion: Sendable, Equatable {
        var keywords: [String] = []
        var related: [String] = []
        var passage = ""
    }

    enum Availability: Equatable {
        case available
        case unavailable(String)     // why, in words for the search panel
    }

    static var availability: Availability {
        if #available(macOS 26, *) { return SmartModel.availability }
        return .unavailable("Searching by meaning needs macOS 26 or later with Apple Intelligence.")
    }

    /// Loads the model ahead of the first search (call when the search field opens). Cheap if loaded.
    static func prewarm() {
        if #available(macOS 26, *) { Task { await SmartModel.shared.prewarm() } }
    }

    static func expand(_ query: String) async throws -> Expansion {
        guard #available(macOS 26, *) else { throw CancellationError() }
        return try await SmartModel.shared.expand(query)
    }

    /// 0–3 for each passage the model rated, keyed by position in `passages`. Passages it skipped
    /// (or that it refused to read) are simply missing.
    static func rate(_ query: String, passages: [String]) async throws -> [Int: Int] {
        guard #available(macOS 26, *) else { throw CancellationError() }
        return try await SmartModel.shared.rate(query, passages: passages)
    }

    // MARK: Parsing (plain functions, so they're testable without the model)

    /// "KEYWORDS: a, b" / "RELATED: c, d" / "PASSAGE: …" (the model sometimes adds bold or dashes).
    static func parseExpansion(_ text: String) -> Expansion {
        var x = Expansion()
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "**", with: "")
            func value(_ label: String) -> String? {
                guard line.uppercased().hasPrefix(label) else { return nil }
                return String(line.dropFirst(label.count)).trimmingCharacters(in: CharacterSet(charactersIn: ":- ").union(.whitespaces))
            }
            let list: (String) -> [String] = {
                $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            if let v = value("KEYWORDS") { x.keywords = Array(list(v).prefix(6)) }
            else if let v = value("RELATED") { x.related = Array(list(v).prefix(8)) }
            else if let v = value("PASSAGE") { x.passage = v }
            else if !x.passage.isEmpty { x.passage += " " + line }
        }
        return x
    }

    /// One "number: score" line per passage ("[3]: 2", "3 - 2", "Passage 3: 2" all read the same).
    static func parseRatings(_ text: String, count: Int) -> [Int: Int] {
        var out: [Int: Int] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let nums = line.split { !$0.isNumber }.compactMap { Int($0) }
            if nums.count >= 2, (1...count).contains(nums[0]), (0...3).contains(nums[1]), out[nums[0] - 1] == nil {
                out[nums[0] - 1] = nums[1]
            }
        }
        return out
    }
}

@available(macOS 26, *)
private actor SmartModel {
    static let shared = SmartModel()

    nonisolated static var availability: SmartSearch.Availability {
        switch SystemLanguageModel.default.availability {
        case .available: return .available
        case .unavailable(.appleIntelligenceNotEnabled):
            return .unavailable("Turn on Apple Intelligence in System Settings to search by meaning too.")
        case .unavailable(.deviceNotEligible):
            return .unavailable("This Mac can't run Apple Intelligence, so search matches words only.")
        case .unavailable(.modelNotReady):
            return .unavailable("Apple Intelligence is still getting ready; until then search matches words only.")
        case .unavailable:
            return .unavailable("Apple Intelligence isn't available, so search matches words only.")
        }
    }

    private let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    private var warm: LanguageModelSession?

    static let expandInstructions = """
    You help a reader search inside a long nonfiction book. Given the reader's search, list words the \
    relevant passages would contain. Prefer the book's likely vocabulary: names, technical terms, theories.
    """
    static let rateInstructions = """
    You judge search results inside a book. Rate how relevant each numbered passage is to the reader's \
    search: 3 = mainly about it, 2 = discusses it, 1 = only mentions it or is loosely related, 0 = unrelated. \
    Be strict: sharing a few words with the search is not enough.
    """

    private func options(_ maxTokens: Int) -> GenerationOptions {
        GenerationOptions(sampling: .greedy, maximumResponseTokens: maxTokens)
    }

    func prewarm() {
        guard warm == nil, model.isAvailable else { return }
        let s = LanguageModelSession(model: model, instructions: Self.expandInstructions)
        s.prewarm()
        warm = s
    }

    func expand(_ query: String) async throws -> SmartSearch.Expansion {
        let session = warm ?? LanguageModelSession(model: model, instructions: Self.expandInstructions)
        warm = nil
        let prompt = """
        Search: \(query)
        Answer in exactly three lines:
        KEYWORDS: 2 to 6 words a relevant passage would contain, comma-separated
        RELATED: up to 8 related terms, names, theories or thinkers, comma-separated
        PASSAGE: two sentences written as if from the book, about the search
        """
        let r = try await session.respond(to: prompt, options: options(160))
        return SmartSearch.parseExpansion(r.content)
    }

    func rate(_ query: String, passages: [String]) async throws -> [Int: Int] {
        var out: [Int: Int] = [:]
        var retries = 3
        try await rate(query, passages, 0..<passages.count, into: &out, retries: &retries)
        // Passages it left out of its list get one more, smaller try.
        let missing = passages.indices.filter { out[$0] == nil }
        if !missing.isEmpty && missing.count <= 4 && missing.count < passages.count {
            var again: [Int: Int] = [:]
            var none = 0
            try? await rate(query, missing.map { passages[$0] }, 0..<missing.count, into: &again, retries: &none)
            for (k, v) in again { out[missing[k]] = v }
        }
        return out
    }

    /// Rates `passages[range]`. If the model won't read a batch (a passage it refuses, or one that
    /// trips the length limits), the batch is halved and retried, so one passage loses only its own
    /// score. At most `retries` times in all: when it's the search itself the model balks at, every
    /// half fails the same way, and halving down to single passages would be two dozen calls.
    private func rate(_ query: String, _ passages: [String], _ range: Range<Int>, into out: inout [Int: Int],
                      retries: inout Int) async throws {
        try Task.checkCancellation()
        var prompt = "Search: \(query)\n\nPassages:\n"
        for (i, p) in passages[range].enumerated() { prompt += "[\(i + 1)] \(p)\n" }
        prompt += "\nFor each passage write one line \"number: score\" (score 0-3), for all \(range.count) passages, nothing else."
        do {
            let session = LanguageModelSession(model: model, instructions: Self.rateInstructions)
            let r = try await session.respond(to: prompt, options: options(8 * range.count + 24))
            for (k, v) in SmartSearch.parseRatings(r.content, count: range.count) { out[range.lowerBound + k] = v }
        } catch where Self.isAboutTheText(error) && range.count > 1 && retries > 0 {
            retries -= 1
            let mid = range.lowerBound + range.count / 2
            try await rate(query, passages, range.lowerBound..<mid, into: &out, retries: &retries)
            try await rate(query, passages, mid..<range.upperBound, into: &out, retries: &retries)
        } catch where Self.isAboutTheText(error) {
            return      // one passage it won't rate: it keeps its keyword place
        }
    }

    /// Failures caused by what's in the passages (rather than the model being unavailable), worth
    /// retrying on fewer of them. macOS 27 reports them as LanguageModelError, macOS 26 as GenerationError.
    private static func isAboutTheText(_ e: Error) -> Bool {
        #if compiler(>=6.4)     // LanguageModelError is in the macOS 27 SDK (Xcode 27); older SDKs build without it
        if #available(macOS 27, *), let l = e as? LanguageModelError {
            switch l {
            case .contextSizeExceeded, .guardrailViolation, .refusal: return true
            default: return false
            }
        }
        #endif
        if let g = e as? LanguageModelSession.GenerationError {
            switch g {
            case .guardrailViolation, .refusal, .exceededContextWindowSize, .decodingFailure: return true
            default: return false
            }
        }
        return false
    }
}
