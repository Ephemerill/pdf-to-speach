import AppKit
import SwiftUI

/// The user's pronunciation list: words the voices should say a particular way ("YHWH" → "YAH-way").
/// Kept in Application Support/Narrate/pronunciations.json, which the engine re-reads whenever it
/// changes, so an entry applies to the very next sentence it synthesizes, a book already generating
/// included. Audio made before keeps the old reading until it's made again.
@Observable @MainActor
final class Pronunciations {
    static let shared = Pronunciations(file: AppModel.supportDir.appendingPathComponent("pronunciations.json"))

    struct Entry: Identifiable, Hashable {
        var id = UUID()
        var word: String
        var soundsLike: String
    }

    private(set) var entries: [Entry] = []
    /// IPA the engine reported for an entry, keyed by "word|sounds like", shown once it's been heard.
    var phonetic: [String: String] = [:]
    /// The word the reader's "Fix Pronunciation…" asked about, picked up by the window.
    var draftWord: String?
    let file: URL

    init(file: URL) {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            load()
        } else {
            // Starts with the one almost every reader of the Old Testament needs.
            entries = [Entry(word: "YHWH", soundsLike: "YAH-way")]
            save()
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["entries"] as? [[String: Any]] else { return }
        entries = list.compactMap { e in
            guard let w = e["word"] as? String, let s = e["sounds_like"] as? String else { return nil }
            return Entry(word: w, soundsLike: s)
        }
    }

    private func save() {
        let obj: [String: Any] = ["entries": entries.map { ["word": $0.word, "sounds_like": $0.soundsLike] }]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// The list in the engine's format, optionally with one entry swapped in (an unsaved edit).
    func engineEntries(replacing id: UUID? = nil, with draft: Entry? = nil) -> [[String: String]] {
        var list = entries.filter { $0.id != id && $0.word.caseInsensitiveCompare(draft?.word ?? "") != .orderedSame }
        if let draft { list.append(draft) }
        return list.map { ["word": $0.word, "sounds_like": $0.soundsLike] }
    }

    func entry(matching word: String) -> Entry? {
        entries.first { $0.word.caseInsensitiveCompare(word) == .orderedSame }
    }

    /// Adds an entry, or updates the one for the same word (or the one being edited).
    @discardableResult
    func upsert(word: String, soundsLike: String, editing id: UUID?) -> Entry {
        let w = word.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = soundsLike.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id, let i = entries.firstIndex(where: { $0.id == id }) {
            entries[i].word = w; entries[i].soundsLike = s
            entries.removeAll { $0.id != id && $0.word.caseInsensitiveCompare(w) == .orderedSame }
            save()
            return entries.first { $0.id == id }!
        }
        if let i = entries.firstIndex(where: { $0.word.caseInsensitiveCompare(w) == .orderedSame }) {
            entries[i].soundsLike = s
            save()
            return entries[i]
        }
        let e = Entry(word: w, soundsLike: s)
        entries.append(e)
        save()
        return e
    }

    func remove(_ ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.id) }
        save()
    }

    static func key(_ word: String, _ soundsLike: String) -> String { "\(word)|\(soundsLike)" }
}

extension AppModel {
    /// Speaks `word` the way the pronunciation list (or `entries`, for an unsaved edit) says, in the
    /// current voice. Previews run beside a generation, so a word can be tried while a book is made.
    func previewPronunciation(word: String, soundsLike: String, entries: [[String: String]], id: String) async {
        if samplePlayer.playingID == id { samplePlayer.stop(); return }
        guard status.isReady else {
            showToast(status == .downloading ? "The voices are still downloading." : "The voices are still loading.", isError: true)
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("NarratePronunciations", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("\(UUID().uuidString).wav")
        loadingSampleID = id
        defer { if loadingSampleID == id { loadingSampleID = nil } }
        do {
            let r = try await engine.call("say", ["text": word, "voice": voiceID, "speed": speed,
                                                  "out": out.path, "entries": entries])
            if let ipa = r["phonemes"] as? String {
                Pronunciations.shared.phonetic[Pronunciations.key(word, soundsLike)] = ipa
            }
            try samplePlayer.play(url: out, id: id)
        } catch {
            showToast("Couldn't play it: \(error.localizedDescription)", isError: true)
        }
    }

    /// The reader's right-click "Fix Pronunciation of …": opens the list with the word filled in.
    func fixPronunciation(_ word: String) {
        Pronunciations.shared.draftWord = word
        openWindow("pronunciations")
    }
}

/// Edit ▸ Pronunciations… : add words and how they sound, hear them, fix them.
struct PronunciationsWindow: View {
    @Environment(AppModel.self) private var model
    private let store = Pronunciations.shared

    @State private var word = ""
    @State private var soundsLike = ""
    @State private var editing: UUID?
    @State private var selection: Set<UUID> = []
    @State private var query = ""
    @FocusState private var focus: Field?
    private enum Field { case word, soundsLike }

    private static let draftID = "pron:draft"

    var body: some View {
        VStack(spacing: 0) {
            editor
            Divider()
            Group {
                if store.entries.isEmpty {
                    emptyState
                } else if shown.isEmpty {
                    Text("No words match “\(query)”.").font(.callout).foregroundStyle(.secondary)
                } else {
                    list
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 460, idealHeight: 560)
        .overlay(alignment: .bottom) { ToastView(toast: model.toast).padding(.bottom, 56) }
        .animation(.snappy, value: model.toast?.text)
        .onAppear(perform: takeDraft)
        .onChange(of: store.draftWord) { _, _ in takeDraft() }
        .onChange(of: selection) { _, ids in
            if ids.count == 1, let e = store.entries.first(where: { $0.id == ids.first }) { beginEditing(e) }
        }
    }

    // MARK: - Editor

    private var trimmedWord: String { word.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedSound: String { soundsLike.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !trimmedWord.isEmpty && !trimmedSound.isEmpty }
    private var existing: Pronunciations.Entry? {
        editing.flatMap { id in store.entries.first { $0.id == id } } ?? store.entry(matching: trimmedWord)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(existing.map { "Edit “\($0.word)”" } ?? "Add a word")
                .font(.headline)
            HStack(spacing: 8) {
                TextField("Word", text: $word, prompt: Text("Word or name"))
                    .labelsHidden()
                    .focused($focus, equals: .word)
                    .frame(width: 170)
                    .onSubmit { focus = .soundsLike }
                Image(systemName: "arrow.right").foregroundStyle(.tertiary).accessibilityHidden(true)
                TextField("Sounds like", text: $soundsLike, prompt: Text("Sounds like"))
                    .labelsHidden()
                    .focused($focus, equals: .soundsLike)
                    .onSubmit { if canSave { save() } }
                PlayButton(id: Self.draftID, help: "Hear it") { previewDraft() }
                    .disabled(trimmedWord.isEmpty)
            }
            .textFieldStyle(.roundedBorder)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                draftCaption
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if editing != nil || !word.isEmpty || !soundsLike.isEmpty {
                    Button("Clear") { clearEditor() }
                }
                Button(existing == nil ? "Add" : "Save") { save() }
                    .prominentGlassButton()
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(16)
    }

    /// Under the fields: how to write it, or, once heard, the sounds the voice made.
    @ViewBuilder private var draftCaption: some View {
        if let ipa = store.phonetic[Pronunciations.key(trimmedWord, trimmedSound)], !trimmedSound.isEmpty {
            HStack(spacing: 6) {
                Text("Heard as").foregroundStyle(.secondary)
                Text("/\(ipa)/").font(.caption.monospaced()).foregroundStyle(.primary).textSelection(.enabled)
            }
        } else {
            Text("Split syllables with hyphens and put the stressed one in capitals, like “uh-KWY-nus”. Plain words work too: “Yahweh”.")
        }
    }

    // MARK: - List

    private var shown: [Pronunciations.Entry] {
        let all = store.entries.sorted { $0.word.localizedCaseInsensitiveCompare($1.word) == .orderedAscending }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return all }
        return all.filter { $0.word.localizedCaseInsensitiveContains(q) || $0.soundsLike.localizedCaseInsensitiveContains(q) }
    }

    private var list: some View {
        List(selection: $selection) {
            ForEach(shown) { e in
                PronunciationRow(entry: e, phonetic: store.phonetic[Pronunciations.key(e.word, e.soundsLike)]) {
                    preview(e)
                }
                .tag(e.id)
            }
        }
        .listStyle(.inset)
        .alternatingRowBackgrounds(.disabled)
        .contextMenu(forSelectionType: UUID.self) { ids in
            let picked = store.entries.filter { ids.contains($0.id) }
            if let e = picked.first, picked.count == 1 {
                Button("Play") { preview(e) }
                Button("Edit") { beginEditing(e) }
                Divider()
            }
            if !picked.isEmpty {
                Button(picked.count == 1 ? "Delete" : "Delete \(picked.count) Words") { delete(Set(picked.map(\.id))) }
            }
        } primaryAction: { ids in
            if let e = store.entries.first(where: { ids.contains($0.id) }) { preview(e) }
        }
        .onDeleteCommand { delete(selection) }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "character.bubble")
                .font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
            Text("No words yet").font(.title3.weight(.semibold))
            Text("Add a name or foreign word the voice gets wrong, and how it should sound. You can also right-click a word in the reader.")
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if store.entries.count > 8 {
                TextField("Search", text: $query, prompt: Text("Search"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 160)
            }
            Text("Plays in \(Voice.named(model.voiceID).name)’s voice. New audio uses these right away; audio made earlier keeps the old reading until it’s re-made.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    // MARK: - Actions

    private func takeDraft() {
        guard let w = store.draftWord else { return }
        store.draftWord = nil
        selection = []
        if let e = store.entry(matching: w) {
            beginEditing(e)
        } else {
            editing = nil
            word = w
            soundsLike = ""
        }
        focus = .soundsLike
    }

    private func beginEditing(_ e: Pronunciations.Entry) {
        editing = e.id
        word = e.word
        soundsLike = e.soundsLike
    }

    private func clearEditor() {
        editing = nil
        word = ""; soundsLike = ""
        selection = []
        focus = .word
    }

    private func save() {
        guard canSave else { return }
        store.upsert(word: trimmedWord, soundsLike: trimmedSound, editing: editing)
        clearEditor()
    }

    private func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if let editing, ids.contains(editing) { clearEditor() }
        store.remove(ids)
        selection.subtract(ids)
    }

    /// Hear what's in the fields: with a "sounds like", as it would be saved; without, as the voice
    /// reads the word today (handy to check whether it needs an entry at all).
    private func previewDraft() {
        let w = trimmedWord, s = trimmedSound
        let entries: [[String: String]]
        if s.isEmpty {
            entries = store.engineEntries(replacing: editing).filter { ($0["word"] ?? "").caseInsensitiveCompare(w) != .orderedSame }
        } else {
            entries = store.engineEntries(replacing: editing, with: .init(word: w, soundsLike: s))
        }
        Task { await model.previewPronunciation(word: w, soundsLike: s, entries: entries, id: Self.draftID) }
    }

    private func preview(_ e: Pronunciations.Entry) {
        Task {
            await model.previewPronunciation(word: e.word, soundsLike: e.soundsLike,
                                             entries: store.engineEntries(), id: "pron:\(e.id)")
        }
    }
}

private struct PronunciationRow: View {
    let entry: Pronunciations.Entry
    let phonetic: String?
    let play: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.word).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    .accessibilityLabel("\(entry.word), sounds like \(entry.soundsLike)")
                HStack(spacing: 6) {
                    Text(entry.soundsLike).foregroundStyle(.secondary)
                    if let phonetic {
                        Text("/\(phonetic)/").font(.caption.monospaced()).foregroundStyle(.tertiary)
                    }
                }
                .font(.caption).lineLimit(1)
            }
            Spacer(minLength: 8)
            PlayButton(id: "pron:\(entry.id)", help: "Hear “\(entry.word)”", action: play)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}

/// A small speaker button that shows a spinner while the clip is made and a stop square while it plays.
private struct PlayButton: View {
    @Environment(AppModel.self) private var model
    let id: String
    let help: String
    let action: () -> Void

    var body: some View {
        let playing = model.samplePlayer.playingID == id
        let loading = model.loadingSampleID == id
        Button(action: action) {
            ZStack {
                if loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: playing ? "stop.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(width: 28, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(playing ? "Stop" : help)
        .accessibilityLabel(playing ? "Stop" : help)
    }
}
