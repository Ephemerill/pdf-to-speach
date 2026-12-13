import SwiftUI

struct ReaderView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("speedReading") private var speedReading = false
    @AppStorage("documentView") private var documentView = false
    let timeline: Timeline
    @State private var sizes = FileSizes()

    // Nothing in this body reads the player's clock: it ticks 30×/s while playing, and only the
    // views that show it (the text, the scrubber, speed reading) re-run with it, not the toolbar,
    // title and overlays.
    var body: some View {
        let original = documentView && !speedReading ? model.readerDocument : nil
        ReaderText(timeline: timeline, covered: speedReading || original != nil, onPlayerKey: handle)
        // Speed reading and the original document sit over the text rather than replacing it, so
        // switching back finds the page where the narration is, without laying the book out again.
        .overlay {
            if let original { DocumentReadView(timeline: timeline, document: original, onPlayerKey: handle).transition(.opacity) }
        }
        .overlay { if speedReading { SpeedReadView(timeline: timeline).transition(.opacity) } }
        .animation(.easeInOut(duration: 0.2), value: speedReading)
        .animation(.easeInOut(duration: 0.2), value: original)
        .overlay(alignment: .bottom) { PlayerBar(timeline: timeline) }
        .overlay(alignment: .topTrailing) {
            if model.search.isPresented {
                SearchPanel(timeline: timeline)
                    .padding(.top, 12).padding(.trailing, 16).padding(.bottom, PlayerBar.height + 28)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .topTrailing)))
            }
        }
        .animation(.easeOut(duration: 0.16), value: model.search.isPresented)
        .background(.background)
        .navigationTitle(timeline.title)
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { model.closeReader() } label: { Label("New Document", systemImage: "chevron.left") }
                    .help(model.isGenerating ? "Stop and go back" : "Back to start")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { if model.search.isPresented { model.search.isPresented = false } else { model.search.show() } } label: {
                    Label("Search", systemImage: "magnifyingglass")
                }
                    .help("Search this book, by words or by meaning (⌘F)")
                let done = model.narration != nil
                let waiting = "Available once the audiobook is finished"
                Button { model.airDrop() } label: { Label("AirDrop", systemImage: "iphone.and.arrow.forward") }
                    .labelStyle(.titleAndIcon)
                    .help(done ? "Send the audio to your iPhone or iPad with AirDrop" : waiting)
                    .disabled(!done)
                if let n = model.narration {
                    ShareLink(item: n.url, preview: SharePreview(n.title, image: Image(systemName: "waveform"))) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .help("Share the audio — Messages, Mail, Notes, AirDrop…")
                } else {
                    Button {} label: { Label("Share", systemImage: "square.and.arrow.up") }.help(waiting).disabled(true)
                }
                let pdf = model.pdfExtract?.isTrimmed == true ? model.pdfExtract : nil
                Menu {
                    Section(done ? "Audio" : "Audio — once it's finished") {
                        Button("Export Audio (\(model.narration?.format ?? model.format.uppercased()))…") { model.exportAudio() }.disabled(!done)
                        Button("Export Read-Along Data (JSON)…") { model.exportReadAlong() }.disabled(!done)
                    }
                    if let pdf {
                        Section("PDF") {
                            Button("Save \(pdf.pages.count == 1 ? "This Page" : "These \(pdf.pages.count) Pages") as PDF…") { model.savePagesAsPDF() }
                                .disabled(model.isSavingPDF)
                        }
                    }
                } label: {
                    Label("Export", systemImage: "arrow.down.document")
                }
                .help(done ? "Export the audio file" + (pdf != nil ? ", or the pages as a PDF" : "")
                           : pdf != nil ? "Save the narrated pages as a PDF now; the audio once it's finished" : waiting)
                .disabled(!done && pdf == nil)
            }
        }
        // While the Library is up, its own copy of the toast shows instead.
        .overlay(alignment: .bottom) { ToastView(toast: model.showLibrary ? nil : model.toast).padding(.bottom, PlayerBar.height + 28) }
    }

    /// The length of the recording itself, whatever the speed (the player bar shows listening time).
    private var subtitle: String {
        if let n = model.narration {
            return "\(n.voice) · \(Format.time(n.duration)) recording · \(Format.bytes(sizes.of(n))) \(n.format)"
        }
        let rate = model.realtimeFactor.map { " at " + Format.realtime($0) } ?? "…"
        return "\(timeline.voice) · about \(Format.time(timeline.duration)) recording · generating\(rate)"
    }

    private func handle(_ key: ReaderTextView.PlayerKey) {
        switch key {
        case .playPause: model.player.toggle()
        case .back: model.player.skip(by: -10)
        case .forward: model.player.skip(by: 10)
        case .previousParagraph: model.jumpParagraph(-1)
        case .nextParagraph: model.jumpParagraph(1)
        }
    }
}

/// The book's text, the one part of the reader that follows the clock.
private struct ReaderText: View {
    @Environment(AppModel.self) private var model
    let timeline: Timeline
    let covered: Bool
    let onPlayerKey: (ReaderTextView.PlayerKey) -> Void

    var body: some View {
        // Under speed reading the clock isn't read at all, so the hidden text doesn't re-run 30×/s;
        // uncovering it re-runs this anyway, with the time it needs to catch up.
        ReadAlongTextView(timeline: timeline, timelineVersion: timeline.version,
                          currentTime: covered ? 0 : model.player.currentTime,
                          isPlaying: model.player.isPlaying, covered: covered, bottomInset: PlayerBar.height + 24,
                          onWordTap: { t in model.player.seek(to: t); if !model.player.isPlaying { model.player.play() } },
                          onPlayerKey: onPlayerKey)
    }
}

/// The finished file's size for the subtitle, looked up once per file instead of with a stat call
/// every time the reader re-renders.
@MainActor
final class FileSizes {
    private var key: (path: String, duration: Double)?
    private var bytes: Int64 = 0

    func of(_ n: Narration) -> Int64 {
        if key?.path != n.path || key?.duration != n.duration {    // a new file, even if at the same path
            key = (n.path, n.duration)
            bytes = n.fileSize
        }
        return bytes
    }
}

/// Transport controls floating on glass over the text.
struct PlayerBar: View {
    @Environment(AppModel.self) private var model
    let timeline: Timeline
    static let height: CGFloat = 96

    private var player: Player { model.player }
    /// The bare-key shortcuts (space, arrows) would take those keys from the search field.
    private var keys: Bool { !model.search.isPresented }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            ReaderVoiceButton(timeline: timeline)
                .frame(maxWidth: 240, alignment: .leading)

            Spacer(minLength: 8)

            VStack(spacing: 6) {
                HStack(spacing: 22) {
                    transport("backward.frame.fill", size: 13, help: "Previous paragraph (↑)") { model.jumpParagraph(-1) }
                        .keyboardShortcut(keys ? KeyboardShortcut(.upArrow, modifiers: []) : nil)
                    transport("gobackward.10", size: 19, help: "Back 10 seconds (←)") { player.skip(by: -10) }
                        .keyboardShortcut(keys ? KeyboardShortcut(.leftArrow, modifiers: []) : nil)
                    Button { player.toggle() } label: {
                        ZStack {
                            if player.isWaiting {
                                ProgressView().controlSize(.small).tint(.white)
                            } else {
                                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 18, weight: .bold)).foregroundStyle(.white)
                                    .offset(x: player.isPlaying ? 0 : 1.5)
                            }
                        }
                        .frame(width: 44, height: 44)
                        .glassCircle(tint: .accentColor)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain).help(player.isWaiting ? "Waiting for this part to be generated…" : player.isPlaying ? "Pause (space)" : "Play (space)")
                    .keyboardShortcut(keys ? KeyboardShortcut(.space, modifiers: []) : nil)
                    transport("goforward.10", size: 19, help: "Forward 10 seconds (→)") { player.skip(by: 10) }
                        .keyboardShortcut(keys ? KeyboardShortcut(.rightArrow, modifiers: []) : nil)
                    transport("forward.frame.fill", size: 13, help: "Next paragraph (↓)") { model.jumpParagraph(1) }
                        .keyboardShortcut(keys ? KeyboardShortcut(.downArrow, modifiers: []) : nil)
                }
                PlayerClock(timeline: timeline)
            }

            Spacer(minLength: 8)

            HStack(spacing: 12) {
                if model.isGenerating {
                    HStack(spacing: 6) {
                        ProgressView(value: Double(timeline.readyCount), total: Double(max(1, timeline.chunks.count)))
                            .progressViewStyle(.circular).controlSize(.small)
                        Text("Generating \(timeline.readyCount)/\(timeline.chunks.count)")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .help("You can listen while the rest is generated. Skipping ahead generates that part next.")
                }
                DocumentViewToggle()
                SpeedReadingToggle()
                SpeedButton()
            }
            .frame(maxWidth: 240, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .frame(height: Self.height)
        .frame(maxWidth: 1000)
        .glassPanel(cornerRadius: 24)
        .padding(.horizontal, 16).padding(.bottom, 16)
    }

    private func transport(_ symbol: String, size: CGFloat, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .medium)).foregroundStyle(.primary)
                .frame(width: 32, height: 32).contentShape(Circle())
        }
        .buttonStyle(.plain).help(help)
    }
}

/// The time under the transport, the one part of the bar that reads the clock. It ticks 30×/s,
/// but the scrubber only gets what it can show: whole seconds for the labels, and the position in
/// half-point steps along its 460pt (on an eight-hour book the knob moves a point a minute). Between
/// visible changes SwiftUI sees the same values and leaves the slider alone.
private struct PlayerClock: View {
    @Environment(AppModel.self) private var model
    let timeline: Timeline

    var body: some View {
        let p = model.player
        let rate = Double(p.rate), duration = p.duration, t = p.currentTime
        let step = max(1, duration) / 920
        Scrubber(player: p, timeline: timeline, position: (t / step).rounded() * step, duration: duration, rate: rate,
                 elapsed: Format.time(t / rate), total: Format.time(duration / rate))
            .equatable()
    }
}

private struct Scrubber: View, Equatable {
    let player: Player
    let timeline: Timeline
    let position: Double, duration: Double, rate: Double
    let elapsed: String, total: String
    @State private var scrub: Double? = nil

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.player === b.player && a.timeline === b.timeline && a.position == b.position && a.duration == b.duration
            && a.rate == b.rate && a.elapsed == b.elapsed && a.total == b.total
    }

    var body: some View {
        HStack(spacing: 10) {
            // Both ends read in listening time: at 2× a 10:00 recording is 5:00 from start to end.
            Text(scrub.map { Format.time($0 / rate) } ?? elapsed).font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            ZStack {
                ReadyTrack(timeline: timeline).frame(height: 4).padding(.horizontal, 6).allowsHitTesting(false)
                Slider(value: Binding(get: { scrub ?? position }, set: { scrub = $0 }),
                       in: 0...max(1, duration)) { editing in
                    if !editing, let s = scrub { player.seek(to: s); scrub = nil }
                }
                .controlSize(.small)
            }
            Text(total).font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .leading)
        }
        .frame(width: 460)
    }
}

/// Faint marks under the scrubber showing which parts have been generated so far. Drawn in one
/// pass — a book has thousands of chunks, far too many for a view each.
struct ReadyTrack: View {
    let timeline: Timeline

    var body: some View {
        if !timeline.isComplete {
            let _ = timeline.version
            Canvas { ctx, size in
                let total = max(1, timeline.duration)
                var path = Path()
                var runStart: Double? = nil, runEnd = 0.0
                func flush() {
                    guard let s = runStart else { return }
                    let x = s / total * size.width, w = max(2, (runEnd - s) / total * size.width)
                    path.addRoundedRect(in: CGRect(x: x, y: size.height / 2 + 3, width: w, height: 4), cornerSize: CGSize(width: 2, height: 2))
                    runStart = nil
                }
                for c in timeline.chunks {          // adjacent ready chunks merge into one capsule
                    let start = timeline.offsets[c.index], end = start + timeline.estimatedDuration(of: c)
                    if c.isReady {
                        if runStart == nil { runStart = start }
                        runEnd = end
                    } else { flush() }
                }
                flush()
                ctx.fill(path, with: .color(Color.accentColor.opacity(0.35)))
            }
        }
    }
}

/// Turns speed reading (one word at a time, in step with the voice) on and off. Sits beside the
/// speed, since the two are used together: speed reading is what makes 2–3× followable.
struct SpeedReadingToggle: View {
    @AppStorage("speedReading") private var on = false
    @AppStorage("documentView") private var documentView = false
    @State private var hovering = false

    var body: some View {
        Button { on.toggle(); if on { documentView = false } } label: {
            Image(systemName: "viewfinder")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(on ? Color.accentColor : .primary)
                .frame(width: 30, height: 26)
                .background(Color.primary.opacity(on ? 0.1 : hovering ? 0.06 : 0), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .keyboardShortcut("r", modifiers: .command)
        .help(on ? "Back to the full text (⌘R)" : "Speed reading: one word at a time, in step with the voice (⌘R)")
        .accessibilityLabel("Speed reading")
        .accessibilityValue(on ? "On" : "Off")
    }
}

/// Shows the document as it really looks — the PDF's pages, an EPUB's, the slides — with the spoken
/// word highlighted on the page, instead of the plain read-along text.
struct DocumentViewToggle: View {
    @Environment(AppModel.self) private var model
    @AppStorage("documentView") private var on = false
    @AppStorage("speedReading") private var speedReading = false
    @State private var hovering = false

    var body: some View {
        let available = model.readerDocument != nil
        let active = on && available && !speedReading
        Button {
            if active { on = false } else { on = true; speedReading = false }
        } label: {
            Image(systemName: "doc.richtext")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(active ? Color.accentColor : .primary)
                .frame(width: 30, height: 26)
                .background(Color.primary.opacity(active ? 0.1 : hovering && available ? 0.06 : 0), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .keyboardShortcut("d", modifiers: .command)
        .help(!available ? "The original document is only there for files (not pasted text or web articles) that are still on this Mac"
              : active ? "Back to the read-along text (⌘D)"
              : "Original document: the real pages, with the spoken word highlighted (⌘D)")
        .accessibilityLabel("Original document")
        .accessibilityValue(active ? "On" : "Off")
    }
}
