import AppKit
import SwiftUI

/// File ▸ Library… (⇧⌘L): every audiobook Narrate has made, most recently played first, to open
/// again with a double-click. Audio the storage policy removed shows as "Audio removed" and can be
/// made again from the text, which is always kept. Hosted at the window root, so it opens over the
/// setup screen and the reader alike.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection: Set<String> = []
    /// Relative dates ("played 3 days ago") are worked out against this, not the clock on every row.
    @State private var now = Date()
    @State private var pendingDelete: [LibraryItem] = []
    /// Books in the selection that were left out of `pendingDelete` because they're open.
    @State private var keptBack: [LibraryItem] = []
    @State private var pendingRemake: LibraryItem?

    /// Past this many books a search field earns its place.
    private static let searchThreshold = 8

    var body: some View {
        let library = model.library
        let all = library.items
        let shown = filtered(all)
        // Only what the search lets through counts as selected: Return or Delete must never act on a
        // book the filter is hiding.
        let picked = lookup(selection.intersection(shown.map(\.id)))
        VStack(spacing: 0) {
            header(count: all.count)
            Divider()
            Group {
                if all.isEmpty {
                    if library.isLoaded { emptyState } else { ProgressView().controlSize(.small) }
                } else if shown.isEmpty {
                    Text("No audiobooks match “\(query)”.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    list(shown, picked: picked, protected: library.protected)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer(picked: picked)
        }
        // As wide and nearly as tall as the setup window at its smallest (520 × 600), so it always fits.
        .frame(width: 520, height: 520)
        .overlay(alignment: .bottom) { ToastView(toast: model.toast).padding(.bottom, 64) }
        .animation(.snappy, value: model.toast?.text)
        .onAppear {
            now = Date()
            library.load()          // picks up changes made in Finder, and applies the policy
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = []; keptBack = [] } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) { delete(pendingDelete) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text((pendingDelete.count == 1 ? "Its audio and read-along text are deleted. This can't be undone."
                                           : "Their audio and read-along text are deleted. This can't be undone.")
                 + Self.openNote(keptBack, other: true))
        }
        .confirmationDialog(pendingRemake.map { "Re-make the audio for “\($0.title)”?" } ?? "",
                            isPresented: Binding(get: { pendingRemake != nil }, set: { if !$0 { pendingRemake = nil } }),
                            titleVisibility: .visible, presenting: pendingRemake) { item in
            Button("Re-make Audio") { model.remakeAudio(item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text(remakeMessage(item))
        }
    }

    // MARK: - Pieces

    private func header(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Library").font(.headline)
                    if count > 0 { Text("\(count)").font(.callout).foregroundStyle(.tertiary).monospacedDigit() }
                }
                Spacer(minLength: 8)
                // Stays while a search is typed, so it can always be cleared even after deletes
                // bring the count back under the threshold.
                if count > Self.searchThreshold || !query.isEmpty {
                    TextField("Search", text: $query, prompt: Text("Search"))
                        .textFieldStyle(.roundedBorder).labelsHidden()
                        .frame(width: 180)
                }
            }
            if let notice {
                Text(notice)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    /// Why opening or re-making is held back right now, if it is.
    private var notice: String? {
        if !model.canOpenLibraryItems {
            return "An audiobook is being generated. These open once it's finished, or after you cancel it."
        }
        if !model.status.isReady, model.library.items.contains(where: { !$0.hasAudio }) {
            return "Audio can be re-made once the voices are ready."
        }
        return nil
    }

    private func list(_ items: [LibraryItem], picked: [LibraryItem], protected: Set<String>) -> some View {
        let canOpen = model.canOpenLibraryItems, canRemake = canOpen && model.status.isReady
        let shownIDs = Set(items.map(\.id))
        return List(selection: $selection) {
            ForEach(items) { item in
                LibraryRow(item: item, now: now, isProtected: protected.contains(item.id),
                           canRemake: canRemake) { requestRemake(item) }
                    .tag(item.id)
            }
        }
        .listStyle(.inset)
        .alternatingRowBackgrounds(.disabled)
        .contextMenu(forSelectionType: String.self) { ids in
            menu(for: lookup(ids.intersection(shownIDs)), protected: protected, canOpen: canOpen, canRemake: canRemake)
        } primaryAction: { ids in
            if let item = lookup(ids.intersection(shownIDs)).only { open(item) }
        }
        .onDeleteCommand { askDelete(picked, protected: protected) }
    }

    @ViewBuilder
    private func menu(for items: [LibraryItem], protected: Set<String>, canOpen: Bool, canRemake: Bool) -> some View {
        let removable = items.filter { $0.hasAudio && !protected.contains($0.id) }
        let deletable = items.filter { !protected.contains($0.id) }
        let kept = items.filter { $0.hasAudio && protected.contains($0.id) }
        if let item = items.only {
            if item.hasAudio {
                Button("Open") { open(item) }.disabled(!canOpen)
            } else {
                Button("Re-make Audio") { requestRemake(item) }.disabled(!canRemake)
            }
            Divider()
            if item.hasAudio {
                Button("Remove Audio") { removeAudio(removable, kept: kept) }.disabled(removable.isEmpty)
            }
            Button("Show in Finder") { showInFinder(items) }
            Divider()
            Button("Delete…") { askDelete(items, protected: protected) }.disabled(deletable.isEmpty)
        } else if !items.isEmpty {
            Button("Remove Audio") { removeAudio(removable, kept: kept) }.disabled(removable.isEmpty)
            Button("Show in Finder") { showInFinder(items) }
            Divider()
            // Counts only what will go: a book open in the reader stays.
            let n = deletable.isEmpty ? items.count : deletable.count
            Button(n == 1 ? "Delete 1 Audiobook…" : "Delete \(n) Audiobooks…") { askDelete(items, protected: protected) }
                .disabled(deletable.isEmpty)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "books.vertical")
                .font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
            Text("No audiobooks yet").font(.title3.weight(.semibold))
            Text("Every audiobook you generate is kept here, to open again with a double-click. "
                 + policySentence + " The read-along text always stays, so it can be made again.")
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
    }

    /// The storage policy in one sentence, as currently set.
    private var policySentence: String {
        let l = model.library
        switch (l.keepAudioDays > 0, l.audioLimitMB > 0) {
        case (true, true):
            return "Audio not played for \(Format.days(l.keepAudioDays)) is removed to save space, and so is the least recently played once there's more than \(Format.megabytes(l.audioLimitMB))."
        case (true, false):
            return "Audio not played for \(Format.days(l.keepAudioDays)) is removed to save space."
        case (false, true):
            return "Once there's more than \(Format.megabytes(l.audioLimitMB)) of audio, the least recently played is removed to save space."
        case (false, false):
            return "Audio is kept until you remove it."
        }
    }

    private func footer(picked: [LibraryItem]) -> some View {
        let library = model.library
        let selected = picked.only
        let removable = picked.filter { $0.hasAudio && !library.protected.contains($0.id) }
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                if let fill = meterFill(library) {
                    // How full the audio allowance is, at a glance; amber once it's nearly used up.
                    Capsule().fill(Color.primary.opacity(0.08))
                        .overlay(alignment: .leading) {
                            GeometryReader { g in
                                Capsule().fill(fill > 0.9 ? Color.orange : Color.secondary)
                                    .frame(width: max(fill > 0 ? 4 : 0, g.size.width * fill))
                            }
                        }
                        .frame(width: 168, height: 4)
                        .accessibilityElement().accessibilityLabel("Audio storage")
                        .accessibilityValue(Text("\(Int((fill * 100).rounded())) percent used"))
                }
                HStack(spacing: 4) {
                    Text(usage(library)).foregroundStyle(.secondary).monospacedDigit()
                        .help(library.items.isEmpty ? "" : "Read-along text: \(Format.size(library.textBytes)), always kept")
                    Text("·").foregroundStyle(.quaternary)
                    SettingsLink { Text("Settings…") }.buttonStyle(.link)
                }
                .font(.caption).lineLimit(1).fixedSize()
            }
            Spacer(minLength: 8)
            if !removable.isEmpty {
                // The quickest way to free room by hand; the right-click menu has it too.
                Button("Remove Audio") {
                    removeAudio(removable, kept: picked.filter { $0.hasAudio && library.protected.contains($0.id) })
                }
                .glassButton()
                .help("Delete the audio but keep the text, so it can be made again here")
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
            if !library.items.isEmpty {
                Button(selected?.hasAudio == false ? "Re-make Audio" : "Open") {
                    if let selected { open(selected) }
                }
                .prominentGlassButton()
                .keyboardShortcut(.defaultAction)
                .disabled(selected == nil || !model.canOpenLibraryItems || (selected?.hasAudio == false && !model.status.isReady))
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    // MARK: - Actions

    private func open(_ item: LibraryItem) {
        guard item.hasAudio else { requestRemake(item); return }
        guard model.canOpenLibraryItems else { return }
        model.openLibraryItem(item)
    }

    /// Re-making a long book takes a while, so it's confirmed first, with how long it should take.
    private func requestRemake(_ item: LibraryItem) {
        guard model.canOpenLibraryItems, model.status.isReady else { return }
        let estimate = model.library.estimatedRemakeSeconds(item)
        if (estimate ?? 0) > 120 || (estimate == nil && item.duration > 20 * 60) {
            pendingRemake = item
        } else {
            model.remakeAudio(item)
        }
    }

    private func remakeMessage(_ item: LibraryItem) -> String {
        let speed = item.speed != 1 ? " at \(Speed.label(Float(item.speed)))" : ""
        let start = " You can start listening as soon as the first part is ready."
        if let s = model.library.estimatedRemakeSeconds(item) {
            return "\(item.voice) reads it again\(speed), which takes about \(Format.duration(s))." + start
        }
        return "It's \(Format.duration(item.duration)) of audio, so making it again takes a while." + start
    }

    /// `kept` are selected books whose audio stays because they're open; the toast says so.
    private func removeAudio(_ items: [LibraryItem], kept: [LibraryItem]) {
        var freed: Int64 = 0, count = 0
        for item in items where model.library.removeAudio(item) { freed += item.audioBytes; count += 1 }
        guard count > 0 else { return }
        let what = count == 1 ? "the audio of “\(items[0].title)”" : "the audio of \(count) audiobooks"
        model.showToast("Removed \(what), freeing \(Format.size(freed)). The text stays, so it can be re-made here."
                        + Self.openNote(kept, other: false), isError: false)
    }

    /// Ask before deleting; books open in the reader are left out, and the dialog says which.
    private func askDelete(_ items: [LibraryItem], protected: Set<String>) {
        let doomed = items.filter { !protected.contains($0.id) }
        guard !doomed.isEmpty else { return }
        keptBack = items.filter { protected.contains($0.id) }
        pendingDelete = doomed
    }

    private func delete(_ items: [LibraryItem]) {
        for item in items { model.library.delete(item) }
        selection.subtract(items.map(\.id))
        pendingDelete = []
        keptBack = []
    }

    /// The audio where it's still there, otherwise the read-along file.
    private func showInFinder(_ items: [LibraryItem]) {
        let library = model.library
        let urls = items.map { item in item.audioFile.map { library.folder.appendingPathComponent($0) } ?? library.sidecarURL(item) }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    // MARK: - Helpers

    private func lookup(_ ids: Set<String>) -> [LibraryItem] {
        guard !ids.isEmpty else { return [] }
        return model.library.items.filter { ids.contains($0.id) }
    }

    private func filtered(_ items: [LibraryItem]) -> [LibraryItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        return items.filter { $0.title.localizedStandardContains(q) || $0.voice.localizedStandardContains(q)
            || ($0.pages?.localizedStandardContains(q) ?? false) }
    }

    /// " “T” is open in the reader, so it stays." for books an action left alone; "" when none were.
    /// `other` when the sentence follows a count of the rest ("2 others are open…").
    private static func openNote(_ kept: [LibraryItem], other: Bool) -> String {
        guard !kept.isEmpty else { return "" }
        if let one = kept.only { return " “\(one.title)” is open in the reader, so " + (other ? "it stays." : "its audio stays.") }
        return " \(kept.count) \(other ? "others" : "of them") are open in the reader, so " + (other ? "they stay." : "their audio stays.")
    }

    private var deleteTitle: String {
        if let one = pendingDelete.only { return "Delete “\(one.title)”?" }
        return "Delete \(pendingDelete.count) audiobooks?"
    }

    /// The share of the audio limit in use (0…1), or nil when there's no limit or nothing stored.
    private func meterFill(_ l: Library) -> Double? {
        guard l.audioLimitMB > 0, !l.items.isEmpty else { return nil }
        return min(1, Double(l.audioBytes) / (Double(l.audioLimitMB) * 1_000_000))
    }

    /// "412 MB of 1 GB audio" (the meter above shows the share); the text's size is in the tooltip.
    private func usage(_ l: Library) -> String {
        if l.items.isEmpty { return "Nothing stored yet" }
        if l.audioBytes == 0 { return "No audio kept" }
        let limit = l.audioLimitMB > 0 ? " of \(Format.megabytes(l.audioLimitMB))" : ""
        return "\(Format.size(l.audioBytes))\(limit) audio"
    }
}

/// One book: whether its audio is still here, the title, what it is, and how much room its audio
/// takes. A plain symbol rather than the voice's orb: one voice of colour on screen at a time
/// (DESIGN.md), and the voice is named in the subtitle anyway.
private struct LibraryRow: View {
    let item: LibraryItem
    let now: Date
    let isProtected: Bool
    let canRemake: Bool
    let remake: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            // A quiet tile, like the document card's fill: grey whatever the voice.
            Image(systemName: item.hasAudio ? "waveform" : "doc.text")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(item.hasAudio ? .secondary : .tertiary)
                .frame(width: 32, height: 32)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(item.hasAudio ? "Audio" : "Text only")
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(subtitle).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    .lineLimit(1).truncationMode(.tail)
            }
            .help(item.title + "\n" + subtitle)
            Spacer(minLength: 8)
            if item.hasAudio {
                if isProtected {
                    Image(systemName: "book").font(.callout).foregroundStyle(.tertiary)
                        .help("Open in the reader or being generated, so its audio stays")
                }
                Text(Format.size(item.audioBytes)).font(.callout).foregroundStyle(.secondary).monospacedDigit()
            } else {
                Button("Re-make", action: remake)
                    .glassButton().controlSize(.small)
                    .disabled(!canRemake)
                    .help("Make the audio again from the text, in \(item.voice)'s voice")
            }
        }
        .padding(.vertical, 2)
    }

    /// "pp. 12–14 · Fenrir · 2 h 10 min · played 3 days ago". Without its audio the row leads with
    /// that and when it was last played ("Audio removed · played 3 weeks ago · pp. 12–14 · …"), the
    /// reason the policy removed it, so a long line cuts the details rather than the date.
    private var subtitle: String {
        var details: [String] = []
        if let p = item.pages { details.append(p) }
        details.append(item.voice)
        if item.duration > 0 { details.append(Format.duration(item.duration)) }
        if item.speed != 1 { details.append(Speed.label(Float(item.speed))) }
        // A book never reopened since it was made says so, rather than "played".
        let neverPlayed = item.lastPlayed.timeIntervalSince(item.created) < 120
        let when = (neverPlayed ? "made " : "played ") + Format.ago(item.lastPlayed, now: now)
        let parts = item.hasAudio ? details + [when] : ["Audio removed", when] + details
        return parts.joined(separator: " · ")
    }
}

private extension Array {
    /// The element when there's exactly one.
    var only: Element? { count == 1 ? first : nil }
}

extension Format {
    /// Sizes as Finder rounds them: "640 KB", "4.2 MB", "118 MB", "1 GB", "1.5 GB".
    static func size(_ b: Int64) -> String {
        if b < 1_000_000 { return "\(b / 1000) KB" }
        if b < 10_000_000 { return String(format: "%.1f MB", Double(b) / 1e6) }
        if b < 1_000_000_000 { return "\(Int((Double(b) / 1e6).rounded())) MB" }
        var s = String(format: "%.1f", Double(b) / 1e9)
        if s.hasSuffix(".0") { s.removeLast(2) }
        return s + " GB"
    }

    /// A storage limit in MB (as the settings store it): "250 MB", "1 GB".
    static func megabytes(_ mb: Int) -> String { size(Int64(mb) * 1_000_000) }

    /// A policy period: "1 week", "2 weeks", "1 month", "3 months", "10 days".
    static func days(_ d: Int) -> String {
        if d % 30 == 0 { return d == 30 ? "1 month" : "\(d / 30) months" }
        if d % 7 == 0 { return d == 7 ? "1 week" : "\(d / 7) weeks" }
        return d == 1 ? "1 day" : "\(d) days"
    }

    /// "today", "yesterday", "3 days ago", "2 weeks ago", "4 months ago", by calendar day.
    static func ago(_ date: Date, now: Date) -> String {
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day ?? 0
        switch days {
        case ..<1: return "today"
        case 1: return "yesterday"
        case ..<14: return "\(days) days ago"
        case ..<60: return "\(days / 7) weeks ago"
        case ..<365: return "\(days / 30) months ago"
        case ..<730: return "a year ago"
        default: return "\(days / 365) years ago"
        }
    }
}
