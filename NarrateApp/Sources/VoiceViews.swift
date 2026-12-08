import SwiftUI

/// The reader's voice button: the current voice as a small orb; click to change voice mid-book.
struct ReaderVoiceButton: View {
    @Environment(AppModel.self) private var model
    let timeline: Timeline
    @State private var show = false

    var body: some View {
        let voice = Voice.named(timeline.voiceID)
        let player = model.player
        Button { show.toggle() } label: {
            HStack(spacing: 8) {
                // Moves only while the voice is speaking (or a switch is under way), at 30fps.
                VoiceOrb(voice: voice, size: 26, active: model.switchingTo != nil, level: 0,
                         animating: (player.isPlaying && !player.isWaiting) || model.switchingTo != nil, frameRate: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(timeline.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if let to = model.switchingTo {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("Switching to \(to)…")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(timeline.voice + (model.narration.map { " · \($0.format)" } ?? "") + "  ▾")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Change the voice — it carries on from where you are")
        .popover(isPresented: $show, arrowEdge: .top) {
            VoicePicker(selected: timeline.voiceID, onChoose: { id in model.switchVoice(to: id) }) { show = false }
        }
    }
}

/// First launch: the standard voices download in the background while documents are opened and set up.
struct VoicesDownloadStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let k = model.kokoro
        if model.status == .downloading {
            VStack(alignment: .leading, spacing: 4) {
                switch k.state {
                case .failed(let message):
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text("Couldn't download the voices: \(message)").font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        Spacer(minLength: 4)
                        Button("Try Again") { k.download() }.controlSize(.small)
                    }
                default:
                    ProgressView(value: k.fraction).progressViewStyle(.linear)
                    Text("Downloading the voices · \(Format.bytes(k.received)) of \(Format.bytes(k.totalBytes))"
                         + (k.secondsLeft.map { " · about \(Format.time($0)) left" } ?? "")
                         + ". Only this once — open a document and get it ready meanwhile.")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .padding(.vertical, 2)
        }
    }
}
