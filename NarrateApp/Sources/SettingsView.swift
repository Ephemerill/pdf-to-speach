import SwiftUI

/// Fenrir ▸ Settings… (⌘,): the options that almost never change, kept off the setup screen.
struct SettingsView: View {
    @Environment(AppModel.self) private var model

    /// "Remove audio not played for": days, 0 = never.
    private static let keepOptions = [7, 14, 30, 90, 0]
    /// "Keep audio under": MB, 0 = no limit.
    private static let limitOptions = [250, 500, 1000, 2000, 5000, 0]

    /// A storage setting that would remove audio the moment it applies, waiting for a yes.
    private struct PolicyChange {
        var keepAudioDays: Int?
        var audioLimitMB: Int?
        var doomed: [LibraryItem]
    }
    @State private var pendingPolicy: PolicyChange?

    var body: some View {
        @Bindable var model = model
        @Bindable var updater = model.updater
        let library = model.library
        Form {
            Section {
                LabeledContent("Reading speed") {
                    HStack(spacing: 10) {
                        Slider(value: $model.speed, in: 0.7...2.0, step: 0.05)
                        Text(Speed.label(Float(model.speed))).monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }
                Picker("File format", selection: $model.format) {
                    ForEach(model.formats, id: \.self) { Text($0.uppercased()).tag($0) }
                }
                .pickerStyle(.segmented)
                Toggle("Generate in low power", isOn: $model.lowPower)
            } header: {
                Text("New audiobooks")
            } footer: {
                Text("The reading speed is built into the audio file. The player has its own speed control for listening faster or slower."
                     + (model.formats.contains("m4a") ? " M4A is the smallest, about 15 MB per hour of audio." : "")
                     + " Low power generates at about half the speed with a third of the CPU, so the Mac stays cool and quiet.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker("Remove audio not played for", selection: Binding(
                    get: { library.keepAudioDays }, set: { propose(PolicyChange(keepAudioDays: $0, doomed: [])) })) {
                    ForEach(Self.options(Self.keepOptions, current: library.keepAudioDays), id: \.self) { d in
                        Text(d == 0 ? "Never" : Format.days(d)).tag(d)
                    }
                }
                Picker("Keep audio under", selection: Binding(
                    get: { library.audioLimitMB }, set: { propose(PolicyChange(audioLimitMB: $0, doomed: [])) })) {
                    ForEach(Self.options(Self.limitOptions, current: library.audioLimitMB), id: \.self) { mb in
                        Text(mb == 0 ? "No limit" : Format.megabytes(mb)).tag(mb)
                    }
                }
                LabeledContent("In use") {
                    HStack(spacing: 10) {
                        Text(library.items.isEmpty ? "Nothing yet"
                             : "\(Format.size(library.audioBytes)) audio · \(Format.size(library.textBytes)) text")
                            .monospacedDigit().foregroundStyle(.secondary)
                        Button("Show Library") {
                            model.openWindow("main")
                            model.showLibrary = true
                        }
                    }
                }
            } header: {
                Text("Storage")
            } footer: {
                Text("The read-along text of every audiobook is always kept, so one whose audio was removed can be made again from the Library.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $updater.automatic)
                LabeledContent("Fenrir \(Updater.currentVersion)") {
                    Button("Check Now") { model.updater.check() }.disabled(!model.updater.canCheck)
                }
            }
        }
        .formStyle(.grouped)
        // Sized to the content with a little room; it scrolls rather than clips if a system lays
        // the form out taller.
        .frame(width: 480, height: 560)
        .confirmationDialog(pendingPolicy.map(policyTitle) ?? "",
                            isPresented: Binding(get: { pendingPolicy != nil }, set: { if !$0 { pendingPolicy = nil } }),
                            titleVisibility: .visible, presenting: pendingPolicy) { change in
            Button("Remove Audio", role: .destructive) { apply(change) }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            let bytes = change.doomed.reduce(Int64(0)) { $0 + $1.audioBytes }
            Text("That frees \(Format.size(bytes)). The read-along text stays, so "
                 + (change.doomed.count == 1 ? "it" : "they") + " can be made again from the Library.")
        }
    }

    // MARK: - Storage changes

    /// Apply a storage setting at once if it costs no audio; otherwise ask first, saying what goes.
    /// Until then the picker stays on the old value.
    private func propose(_ change: PolicyChange) {
        var change = change
        change.doomed = model.library.audioRemoved(keepAudioDays: change.keepAudioDays, audioLimitMB: change.audioLimitMB)
        if change.doomed.isEmpty { apply(change) } else { pendingPolicy = change }
    }

    private func apply(_ change: PolicyChange) {
        if let d = change.keepAudioDays { model.library.keepAudioDays = d }
        if let mb = change.audioLimitMB { model.library.audioLimitMB = mb }
    }

    private func policyTitle(_ change: PolicyChange) -> String {
        if let one = change.doomed.first, change.doomed.count == 1 { return "Remove the audio of “\(one.title)” now?" }
        return "Remove the audio of \(change.doomed.count) audiobooks now?"
    }

    /// The choices, plus the current value if it was set to something else (by hand, say), so the
    /// picker never shows blank.
    private static func options(_ list: [Int], current: Int) -> [Int] {
        guard !list.contains(current) else { return list }
        return (list.filter { $0 != 0 } + [current]).sorted() + (list.contains(0) ? [0] : [])
    }
}
