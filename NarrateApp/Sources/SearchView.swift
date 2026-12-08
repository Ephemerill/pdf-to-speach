import SwiftUI

/// The search panel over the reader: a field, a line saying what the results are, and the results.
/// Choosing one plays the book from there and puts the panel away (⌘F brings it back as it was).
///
/// Keys: typing searches by words; ↑/↓ pick a result; Return plays the picked one, otherwise asks the
/// on-device model to search by meaning (and once it has, plays the best); Esc closes.
struct SearchPanel: View {
    @Environment(AppModel.self) private var model
    let timeline: Timeline
    @FocusState private var fieldFocused: Bool
    @State private var selection: Int?
    @State private var listHeight: CGFloat = 0

    private var search: BookSearch { model.search }

    var body: some View {
        @Bindable var search = model.search
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                TextField("Search this book", text: $search.query, prompt: Text("Search this book"))
                    .textFieldStyle(.plain)
                    .font(.system(size: 17))
                    .focused($fieldFocused)
                    .onSubmit(submit)
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                if !search.query.isEmpty {
                    Button { search.query = ""; fieldFocused = true } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain).help("Clear")
                }
            }
            .padding(.horizontal, 16).frame(height: 48)

            SearchStatus(search: search).padding(.horizontal, 16).padding(.bottom, 12)

            if !search.results.isEmpty {
                Divider().padding(.horizontal, 12)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(search.results.enumerated()), id: \.element.id) { i, m in
                                SearchRow(match: m, index: search.index, timeline: timeline, rate: Double(model.player.rate),
                                          selected: selection == i) { play(m) }
                            }
                        }
                        .padding(6)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                    }
                    // As tall as the results, up to 440pt, and less where the window is short (the
                    // panel stops above the player bar).
                    .frame(maxHeight: min(max(listHeight, 1), 440))
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: selection) { _, s in
                        if let s, search.results.indices.contains(s) {
                            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(search.results[s].id) }
                        }
                    }
                    // A new search starts at the top of its list.
                    .onChange(of: search.resultsQuery) { if let top = search.results.first?.id { proxy.scrollTo(top, anchor: .top) } }
                }
            }
        }
        .frame(width: 420)
        // Glass alone lets the book's text show through the results; a wash of the window colour keeps them legible.
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.7), in: RoundedRectangle(cornerRadius: 20))
        .glassPanel(cornerRadius: 20)
        .background {
            // Esc closes the panel wherever the focus is (after a click in the book, the field no
            // longer has it, and the text view would take Esc for itself).
            Button("Close Search") { search.isPresented = false }
                .keyboardShortcut(.cancelAction)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .onAppear { fieldFocused = true }
        .onChange(of: search.focusRequest) { fieldFocused = true }
        .onExitCommand { search.isPresented = false }
        .onChange(of: search.results) { selection = nil }
        .onChange(of: search.query) { selection = nil }
        .animation(.easeOut(duration: 0.18), value: search.results)
    }

    private func move(_ d: Int) {
        let n = search.results.count
        guard n > 0 else { return }
        selection = selection.map { max(0, min(n - 1, $0 + d)) } ?? (d > 0 ? 0 : n - 1)
    }

    private func submit() {
        search.catchUp()        // Return right after a keystroke acts on what's typed, not the last results
        if let s = selection, search.results.indices.contains(s) { play(search.results[s]) }
        else if search.stage != .idle { return }
        else if search.canSearchByMeaning { search.searchByMeaning() }
        else if let first = search.results.first { play(first) }
    }

    private func play(_ m: SearchMatch) {
        model.player.seek(toWord: m.snippetStart)
        if !model.player.isPlaying { model.player.play() }
        search.isPresented = false
    }
}

/// One line under the field: what the results are, what's happening, or what Return will do.
private struct SearchStatus: View {
    let search: BookSearch

    var body: some View {
        let q = search.trimmedQuery
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if search.isIndexing {
                spinner; Text("Getting the book ready to search…")
            } else if search.stage == .understanding {
                spinner; Text("Working out what you mean…")
            } else if search.stage == .ranking {
                spinner; Text("Reading the closest passages…")
            } else if search.stage == .rankingMore {
                spinner; Text("Reading a few more…")
            } else if q.isEmpty {
                Text(hint)
            } else if let note = search.note {
                Image(systemName: "info.circle"); Text(note)
            } else if search.isRankedByMeaning {
                Image(systemName: "sparkles").foregroundStyle(.tint); Text("Ranked by meaning, on this Mac")
            } else if search.results.isEmpty && search.resultsQuery != q {
                Text(" ")       // the search for what was just typed is a moment away: don't flash "no passage"
            } else if search.results.isEmpty {
                Text(search.canSearchByMeaning ? "No passage uses these words. Press Return to search by meaning."
                                               : "No passage uses these words.")
            } else if search.canSearchByMeaning {
                Text("Matching words. Press Return to search by meaning too.")
            } else {
                Text(search.results.count == 1 ? "1 passage uses these words." : "Passages that use these words.")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var spinner: some View { ProgressView().controlSize(.small).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 } }

    private var hint: String {
        switch search.smart {
        case .available: return "A name, a phrase, or a question. Return searches by meaning."
        case .unavailable(let why): return "A name or a phrase. " + why
        }
    }
}

private struct SearchRow: View {
    let match: SearchMatch
    let index: SearchIndex?
    let timeline: Timeline
    let rate: Double
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(heading).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 8)
                    Image(systemName: "play.fill").font(.system(size: 8)).foregroundStyle(.tertiary)
                        .opacity(hovering || selected ? 1 : 0)
                    Text(time).font(.caption).monospacedDigit().foregroundStyle(.tertiary)
                }
                Text(snippet).font(.callout).lineLimit(3)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(selected ? 0.09 : hovering ? 0.05 : 0), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Play from here")
    }

    private var heading: String {
        guard let index, index.passages.indices.contains(match.passage) else { return "" }
        return index.passages[match.passage].heading
    }

    /// Where it starts, in listening time (as the player bar counts).
    private var time: String {
        let starts = timeline.wordStarts()
        guard starts.indices.contains(match.snippetStart) else { return "" }
        return Format.time(starts[match.snippetStart] / max(0.1, rate))
    }

    /// The snippet, the search's words in bold.
    private var snippet: AttributedString {
        guard let index else { return "" }
        let hits = Set(match.hits)
        var s = AttributedString()
        for g in match.snippetStart..<match.snippetEnd {
            var w = AttributedString(index.word(g) + " ")
            if hits.contains(g) {
                w.font = .callout.weight(.semibold)
                w.foregroundColor = .primary
            } else {
                w.foregroundColor = .secondary
            }
            s += w
        }
        s += AttributedString("…")
        return s
    }
}
