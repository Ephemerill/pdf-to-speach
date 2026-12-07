import SwiftUI

/// Narrate ▸ Settings… (⌘,): the options that almost never change, kept off the setup screen.
struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        @Bindable var updater = model.updater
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
            } header: {
                Text("New audiobooks")
            } footer: {
                Text("The reading speed is built into the audio file. The player has its own speed control for listening faster or slower."
                     + (model.ffmpegAvailable ? "" : " M4A needs ffmpeg (Homebrew)."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $updater.automatic)
                LabeledContent("Narrate \(Updater.currentVersion)") {
                    Button("Check Now") { model.updater.check() }.disabled(!model.updater.canCheck)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 460, height: 372)
    }
}
