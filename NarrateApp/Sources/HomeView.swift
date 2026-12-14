import SwiftUI
import UniformTypeIdentifiers

/// The start screen is the voice's orb and little else. Drop a file anywhere on the window, click
/// the orb to choose one, or press ⌘V to read the link or text on the clipboard. While it's read in,
/// the orb opens into a ring that fills page by page; once it's ready it closes back into an orb with
/// a heartbeat, and the Generate button comes up under it. The voice's name opens the voice picker.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @State private var isDropTargeted = false
    @State private var window: NSWindow?

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 720
            VStack(spacing: 0) {
                // The document's name sits in a band of its own, so the orb never moves when it comes and goes.
                Color.clear.frame(height: 84)
                Spacer(minLength: 0)
                VoiceStage(orbSize: compact ? 136 : 172, isDropTargeted: isDropTargeted)
                Spacer(minLength: 0)
            }
            .padding(.bottom, 16)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .overlay(alignment: .top) {
            if let doc = model.document {
                DocumentHeader(doc: doc, isDropTargeted: isDropTargeted)
                    .padding(.horizontal, 24).padding(.top, 16)
                    .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: -10)),
                                            removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .top))))
            }
        }
        .background(.background)
        .background(WindowAccessor(window: $window))
        .background(PasteKey(window: window) { model.pasteFromClipboard() })
        .dropDestination(for: URL.self) { urls, _ in
            model.open(urls); return true
        } isTargeted: { isDropTargeted = $0 }
        .toolbar {
            if !model.status.isReady {
                ToolbarItem(placement: .primaryAction) { StatusPill(status: model.status) }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { model.showLibrary = true } label: { Label("Library", systemImage: "books.vertical") }
                    .help("Audiobooks you've made (⇧⌘L)")
            }
            ToolbarItem(placement: .primaryAction) {
                SettingsLink { Label("Settings", systemImage: "gearshape") }
                    .help("Settings (⌘,)")
            }
        }
        // While the Library is up, its own copy of the toast shows instead.
        .overlay(alignment: .bottom) { ToastView(toast: model.showLibrary ? nil : model.toast).padding(.bottom, 20) }
        .sheet(isPresented: .constant(isSetupSheetShown)) { SetupSheet() }
        .animation(.smooth(duration: 0.45), value: model.document == nil)
    }

    private var isSetupSheetShown: Bool {
        if case .failed = model.status { return true }
        return false
    }
}

/// ⌘V in the home window reads the clipboard, unless a text field is taking the paste.
private struct PasteKey: NSViewRepresentable {
    let window: NSWindow?
    let paste: () -> Void

    final class Coordinator {
        var monitor: Any?
        weak var window: NSWindow?
        var paste: () -> Void = {}
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// The V key: by its letter, or by its place on the keyboard when the layout isn't Latin (as the
    /// menus do: ⌘V is still Paste on a Russian keyboard).
    private static func isV(_ event: NSEvent) -> Bool {
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if chars == "v" { return true }
        return event.keyCode == 9 && !chars.allSatisfy(\.isASCII)     // kVK_ANSI_V
    }

    func makeNSView(context: Context) -> NSView {
        let c = context.coordinator
        c.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak c] event in
            guard let c, let w = c.window, event.window === w, w.attachedSheet == nil,
                  event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
                  Self.isV(event),
                  !(w.firstResponder is NSText)          // a text field or the field editor pastes as usual
            else { return event }
            c.paste()
            return nil
        }
        return NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.window = window
        context.coordinator.paste = paste
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let m = coordinator.monitor { NSEvent.removeMonitor(m) }
        coordinator.monitor = nil
    }
}

// MARK: - What's open

/// What's open: name, how much will be read and for how long, and a way to close it.
private struct DocumentHeader: View {
    @Environment(AppModel.self) private var model
    let doc: SourceDocument
    let isDropTargeted: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: doc.isPDF ? (doc.kind?.symbol ?? "doc.text.fill") : (doc.method != nil ? "globe" : "text.alignleft"))
                .font(.system(size: 22)).foregroundStyle(.secondary).frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(doc.name).font(.headline).lineLimit(2)
                Text(isDropTargeted ? "Drop to open this instead" : meta)
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    .contentTransition(.numericText())
            }
            Spacer(minLength: 8)
            Button { model.clearDocument() } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Close, to open something else")
            .accessibilityLabel("Close document")
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 1.5).opacity(isDropTargeted ? 1 : 0)
        }
        .animation(.snappy, value: doc.selection)
    }

    private var meta: String {
        // Listening time at the speed it will be played (the player's speed is remembered).
        let minutes = Double(doc.words) / (165 * model.speed) / Double(model.player.rate)
        var parts: [String] = []
        if doc.isPDF {
            let unit = doc.pagedNoun == "slides" ? "slide" : "page"
            let total = "\(doc.pages) \(unit)\(doc.pages == 1 ? "" : "s")"
            parts.append(doc.isEverythingSelected ? total : "\(doc.selection.count) of \(total)")
        } else if let m = doc.method {
            parts.append("Web page via \(m)")
        } else {
            parts.append("Pasted text")
        }
        let reading = model.ocrPending.count
        if reading > 0 {
            let pages = "\(reading) scanned page\(reading == 1 ? "" : "s")"
            if model.ocrStarting {
                // Vision's first read loads its models: up to a minute after a restart, then quick.
                parts.append("scans may take a minute the first time")
            } else {
                parts.append("reading \(pages)…")
                if doc.words > 0 { parts.append("about \(Format.duration(minutes * 60)) so far") }
            }
        } else {
            parts.append(doc.words == 0 ? "nothing to read" : "about \(Format.duration(minutes * 60))")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - The voice stage

/// What the home screen is doing, as the orb shows it.
private enum Stage: Equatable {
    case idle        // nothing open: the orb, breathing
    case working     // a document is being read in: the ring, filling
    case ready       // read in: the orb again, with a heartbeat
    case busy        // generating (or waiting to): the orb, quietly
}

/// How far along reading something in is, for the ring.
private struct Intake: Equatable {
    var done = 0, total = 0
    var unit = "pages"
    var label = ""
    /// How full the ring is, when that isn't simply done of total (scanned pages count up on their
    /// own while the ring keeps filling for the whole book).
    var progress: Double?
    /// Busy, but nothing has moved for a while: a glow travels the ring so it doesn't look stuck.
    var waiting = false
    var fraction: Double? {
        if let progress { return min(1, max(0, progress)) }
        return total > 0 ? min(1, max(0, Double(done) / Double(total))) : nil
    }
    /// How much of the ring's light travels instead of filling: all of it with no count to show.
    var seek: Double { fraction == nil ? 1 : waiting ? 0.4 : 0 }
}

extension AppModel {
    /// A file, a link or scanned pages are still being read in.
    fileprivate var isTakingIn: Bool { isExtracting || isCapturing || isWaitingForEngine || (document != nil && waitsForOCR) }

    fileprivate var stage: Stage {
        if isTakingIn { return .working }
        if isGenerating || generateWhenReady { return document == nil ? .idle : .busy }
        return document == nil ? .idle : .ready
    }

    fileprivate var intake: Intake {
        // A new file being read comes first: the last one's scanned pages may still be going on.
        if isExtracting {
            if let done = extractDone, let total = extractTotal {
                // Past the last page, the engine is looking for the chapters.
                let finding = extractLabel.hasPrefix("Finding chapters") || extractLabel.hasPrefix("Looking for chapters")
                return Intake(done: done, total: total, unit: extractUnit, label: finding ? "Finding chapters" : "")
            }
            return Intake(label: extractLabel)
        }
        if let doc = document, waitsForOCR {
            // Count the scanned pages being waited for (the chosen ones), so the count moves page by
            // page; the ring goes on filling for the whole book, text pages included.
            let chosen = ocrPages.intersection(doc.selection), left = ocrPending.intersection(doc.selection)
            let noun = doc.pagedNoun == "slides" ? "scanned slide" : "scanned page"
            // Over the whole book, as the reading before it was, so choosing other pages can't pull it back.
            let fill = doc.pages > 0 ? Double(doc.pages - ocrPending.count) / Double(doc.pages) : nil
            return Intake(done: chosen.count - left.count, total: chosen.count,
                          unit: noun + (chosen.count == 1 ? "" : "s"),
                          label: ocrStarting ? "Preparing to read scans" : "Reading scanned pages",
                          progress: fill, waiting: ocrStarting)
        }
        if isCapturing { return Intake(label: captureLabel) }
        if isWaitingForEngine { return Intake(label: "Getting ready…") }
        return Intake()
    }
}

/// The chosen voice at the centre: its orb (click it to open a document), its name (click it to
/// change voice), what to read, and the button that starts the audiobook. Everything keeps its place
/// as things come and go, so nothing jumps while the orb changes shape.
private struct VoiceStage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let orbSize: CGFloat
    let isDropTargeted: Bool

    @State private var form = OrbForm.orb
    @State private var shown: Stage = .idle       // the stage the orb has settled into (lags `model.stage` mid-sequence)
    @State private var startShown = false         // the Generate button, once the orb has closed
    @State private var gulps = 0                  // each one: something was just taken in
    @State private var sequence = 0               // a newer change cancels an older one's remaining steps
    @State private var hoveringName = false
    @State private var ringIntake = Intake()      // what the ring says; holds the final count while it closes

    var body: some View {
        @Bindable var model = model
        let voice = Voice.named(model.voiceID)
        let stage = model.stage
        let intake = model.intake
        VStack(spacing: 0) {
            orb(voice, intake: intake)
                .zIndex(1)
            nameButton(voice)
                .padding(.top, 14)
                .popover(isPresented: $model.showVoicePicker, arrowEdge: .bottom) {
                    VoicePicker(selected: model.voiceID, onChoose: { id in
                        withAnimation(.smooth(duration: 0.4)) { model.voiceID = id }
                    }) { model.showVoicePicker = false }
                }
            choices
                .frame(height: 64)
                .padding(.top, 8)
            VStack(spacing: 10) {
                StartBar(shown: startShown)
                    .padding(.horizontal, 24)
                    .opacity(startShown ? 1 : 0)
                    .blur(radius: startShown ? 0 : 6)
                    .offset(y: startShown ? 0 : 14)
                    .scaleEffect(startShown ? 1 : 0.97)
                    .allowsHitTesting(startShown)
                    .accessibilityHidden(!startShown)
                // The first launch's voice download (and its Try Again), whatever is open.
                if model.status == .downloading, !model.generateWhenReady {
                    VoicesDownloadStatus()
                        .frame(maxWidth: 380)
                        .padding(.horizontal, 24)
                        .transition(.opacity)
                }
            }
            .frame(height: 72, alignment: .top)
        }
        .frame(maxWidth: .infinity)
        .animation(.smooth(duration: 0.4), value: voice.id)
        .onChange(of: stage, initial: true) { old, new in move(from: old == new ? nil : old, to: new) }
        // Only while still reading in: once it's done, the ring finishes and closes on its own.
        .onChange(of: intake, initial: true) { _, now in
            if stage == .working { ringIntake = now }
        }
        .onChange(of: intake.fraction) { _, f in
            guard let f, stage == .working, shown == .working else { return }
            withAnimation(reduceMotion ? .linear(duration: 0.2) : .smooth(duration: 0.55)) { form.fill = max(form.fill, f) }
        }
        // Another file dropped while the ring is still up (the last one's scans still being read):
        // a new start, so the ring drains back to the new file's progress instead of staying full.
        .onChange(of: model.isExtracting) { _, extracting in
            guard extracting, stage == .working, shown == .working else { return }
            if !reduceMotion { gulps += 1 }
            withAnimation(.smooth(duration: 0.45)) { form.fill = intake.fraction ?? 0; form.seek = intake.seek }
        }
        .onChange(of: intake.seek) { _, seek in
            guard stage == .working, shown == .working else { return }
            withAnimation(.easeInOut(duration: 0.7)) { form.seek = seek }
        }
        .onChange(of: model.document.map(\.identity)) { old, new in
            // Text pasted over text: nothing was read in, but it's a new thing all the same.
            if old != nil, new != nil, old != new, shown == .ready, !reduceMotion { gulps += 1 }
        }
    }

    // MARK: The orb

    private func orb(_ voice: Voice, intake: Intake) -> some View {
        let playing = model.samplePlayer.playingID == voice.id
        let working = shown == .working
        // While something is read in (or made) the orb shows progress; it's no button then.
        let opens = !working && !model.isTakingIn && !model.isGenerating
        return Button {
            guard opens else { return }
            model.chooseFile()
        } label: {
            ZStack {
                // A halo that gathers behind the orb while a file hovers over the window.
                Circle()
                    .fill(RadialGradient(colors: [Palette.of(voice).base.opacity(0.32), .clear],
                                         center: .center, startRadius: orbSize * 0.3, endRadius: orbSize * 0.95))
                    .frame(width: orbSize * 2, height: orbSize * 2)
                    .opacity(isDropTargeted ? 1 : 0)
                    .scaleEffect(isDropTargeted ? 1 : 0.7)
                    .allowsHitTesting(false)
                VoiceOrb(voice: voice, size: orbSize, active: playing || isDropTargeted,
                         level: playing ? model.samplePlayer.level : 0, form: form)
                    .id(voice.id)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                RingLabel(intake: ringIntake, size: orbSize)
                    .opacity(working ? 1 : 0)
                    .blur(radius: working ? 0 : 5)
                    .scaleEffect(working ? 1 : 0.9)
                    .animation(working ? .smooth(duration: 0.5).delay(0.3) : .smooth(duration: 0.25), value: working)
            }
            .frame(width: orbSize + 40, height: orbSize + 40)
            .contentShape(Circle().inset(by: 20))
            .keyframeAnimator(initialValue: Gulp(), trigger: gulps) { content, g in
                content.scaleEffect(g.scale).brightness(g.light)
            } keyframes: { _ in
                // Draws in, swells as it takes the thing in, and settles.
                KeyframeTrack(\.scale) {
                    CubicKeyframe(0.9, duration: 0.16)
                    SpringKeyframe(1.07, duration: 0.3, spring: .snappy)
                    SpringKeyframe(1.0, duration: 0.7, spring: Spring(duration: 0.7, bounce: 0.35))
                }
                KeyframeTrack(\.light) {
                    CubicKeyframe(-0.04, duration: 0.16)
                    CubicKeyframe(0.12, duration: 0.2)
                    CubicKeyframe(0, duration: 0.7)
                }
            }
        }
        .buttonStyle(OrbButtonStyle(gives: opens))
        .animation(.spring(duration: 0.5, bounce: 0.25), value: isDropTargeted)
        .pointerStyle(opens ? .link : nil)
        .help(opens ? "Open a document (⌘O), or drop one anywhere" : "")
        .accessibilityLabel(working ? "Reading in" : "Open a document")
        .accessibilityValue(working ? (ringIntake.fraction.map { "\(Int($0 * 100)) percent" } ?? "") : "")
    }

    // MARK: The name

    private func nameButton(_ voice: Voice) -> some View {
        Button { model.showVoicePicker.toggle() } label: {
            HStack(spacing: 6) {
                Text(voice.name).font(.system(size: 24, weight: .semibold)).tracking(-0.2)
                    .contentTransition(.opacity)
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(hoveringName ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    .offset(y: hoveringName ? 1.5 : 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background(Color.primary.opacity(hoveringName ? 0.07 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(NameButtonStyle())
        .onHover { hoveringName = $0 }
        .animation(.easeOut(duration: 0.15), value: hoveringName)
        .help("Change the voice (⇧⌘V)")
        .accessibilityLabel("Voice: \(voice.name). Change voice")
    }

    // MARK: Under the name

    /// The two choices about a PDF, or a word on how to start.
    @ViewBuilder private var choices: some View {
        ZStack(alignment: .top) {
            if let doc = model.document, doc.isPDF {
                HStack(spacing: 10) {
                    PagesChip(doc: doc)
                    FootnotesChip(doc: doc)
                }
                .padding(.top, 10)
                .transition(.opacity.combined(with: .offset(y: 6)))
            } else if model.document == nil, shown == .idle {
                Text("Drop a document anywhere, or press ⌘V to paste a link or text")
                    .font(.callout).foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24).padding(.top, 6)
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.4), value: model.document?.isPDF)
        .animation(.smooth(duration: 0.4), value: shown)
    }

    // MARK: Changing shape

    /// The orb's choreography between stages. Each step waits for the one before it to land, and a
    /// newer change cancels whatever is left of an older one.
    private func move(from old: Stage?, to new: Stage) {
        sequence += 1
        let mine = sequence
        func still() -> Bool { mine == sequence }
        let slow = reduceMotion

        guard let old else {      // first appearance: just be in that state
            var f = OrbForm.orb
            if new == .working { f.morph = 1; f.fill = model.intake.fraction ?? 0; f.seek = model.intake.seek }
            if new == .ready { f.heart = 1 }
            form = f; shown = new; startShown = new == .ready || new == .busy
            return
        }

        switch new {
        case .working:
            // Take it in, then open up into the ring and start filling.
            if old != .working, !slow { gulps += 1 }
            shown = .working
            ringIntake = model.intake
            withAnimation(.smooth(duration: 0.25)) { startShown = false; form.heart = 0 }
            // The ring starts empty. If the last one is still closing, it drains rather than blinks.
            withAnimation(.smooth(duration: 0.3)) {
                form.fill = 0
                form.seek = model.intake.seek
            }
            withAnimation(slow ? .easeInOut(duration: 0.35) : .spring(duration: 0.9, bounce: 0.22).delay(0.18)) {
                form.morph = 1
                if let f = model.intake.fraction { form.fill = f }
            }

        case .ready:
            if old == .working || shown == .working {
                // Finish the ring, close it back into the orb, then let it beat and offer the button.
                if ringIntake.total > 0 { ringIntake.done = ringIntake.total; ringIntake.label = "" }
                withAnimation(.smooth(duration: slow ? 0.2 : 0.4), completionCriteria: .logicallyComplete) {
                    form.fill = 1; form.seek = 0
                } completion: {
                    guard still() else { return }
                    shown = .ready
                    withAnimation(slow ? .easeInOut(duration: 0.35) : .spring(duration: 1.0, bounce: 0.3),
                                  completionCriteria: .logicallyComplete) {
                        form.morph = 0
                    } completion: {
                        guard still() else { return }
                        withAnimation(.easeInOut(duration: 1.1)) { form.heart = 1 }
                    }
                    // The button comes up as the ring closes, not after.
                    Task {
                        try? await Task.sleep(for: .milliseconds(slow ? 0 : 450))
                        guard still() else { return }
                        withAnimation(.spring(duration: 0.6, bounce: 0.2)) { startShown = true }
                    }
                }
            } else {
                // Text pasted, or generating cancelled: no ring to close.
                if old == .idle, !slow { gulps += 1 }
                shown = .ready
                withAnimation(.smooth(duration: 0.4)) { form = OrbForm.orb }
                withAnimation(.easeInOut(duration: 1.1).delay(old == .idle ? 0.5 : 0)) { form.heart = 1 }
                withAnimation(.spring(duration: 0.6, bounce: 0.2).delay(old == .idle ? 0.25 : 0)) { startShown = true }
            }

        case .busy:
            // Speaking has begun: the heartbeat has done its job.
            shown = .busy
            withAnimation(.smooth(duration: 0.5)) { form = OrbForm.orb; startShown = true }

        case .idle:
            shown = .idle
            withAnimation(slow ? .easeInOut(duration: 0.3) : .spring(duration: 0.8, bounce: 0.2)) {
                form = OrbForm.orb
                startShown = false
            }
        }
    }
}

/// The orb's intake: a dip, a swell and a flash of light.
private struct Gulp {
    var scale = 1.0
    var light = 0.0
}

/// "Reading / 34 of 120 / pages" in the middle of the ring; a few words when there's no count.
private struct RingLabel: View {
    let intake: Intake
    let size: CGFloat

    var body: some View {
        VStack(spacing: 1) {
            if intake.total > 0 {
                Text(intake.label.isEmpty ? "Reading" : intake.label)
                    .font(.system(size: size * 0.078, weight: .medium)).foregroundStyle(.secondary)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.25), value: intake.label)
                Text("\(intake.done) of \(intake.total)")
                    .font(.system(size: size * 0.125, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(intake.done)))
                    .animation(.smooth(duration: 0.2), value: intake.done)
                Text(intake.unit).font(.system(size: size * 0.078, weight: .medium)).foregroundStyle(.secondary)
            } else {
                Text(intake.label.isEmpty ? "Opening…" : intake.label)
                    .font(.system(size: size * 0.08, weight: .medium))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.25), value: intake.label)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(width: size * 0.6)
        .allowsHitTesting(false)
    }
}

/// The orb gives a little when pressed: only the orb, never the name under it.
private struct OrbButtonStyle: ButtonStyle {
    let gives: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && gives ? 0.96 : 1)
            .animation(.spring(duration: 0.3, bounce: 0.45), value: configuration.isPressed)
    }
}

/// The name dims a touch when pressed, and nothing else moves.
private struct NameButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Under the orb: the start button, which turns into progress (and Cancel) once pressed.
private struct StartBar: View {
    @Environment(AppModel.self) private var model
    /// Hidden until the document is read in; hidden, ⌘↩ mustn't press it either.
    let shown: Bool

    var body: some View {
        Group {
            if model.isGenerating {
                progressCard {
                    if model.progress.label == nil {
                        ProgressView(value: model.progress.fraction).progressViewStyle(.linear)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    HStack {
                        Text(progressText).monospacedDigit()
                        Spacer()
                        Button("Cancel", role: .cancel) { model.cancelGeneration() }
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else if model.generateWhenReady, model.canQueueGeneration {
                progressCard {
                    ProgressView(value: queueFraction).progressViewStyle(.linear)
                    HStack {
                        Text(model.status.isReady ? "Reading scanned pages — starts when they're done" : "Starts as soon as the voices are ready")
                        Spacer()
                        Button("Cancel", role: .cancel) { model.generateWhenReady = false }
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else {
                Button { model.generate() } label: {
                    Label("Generate Audiobook", systemImage: "waveform")
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 2)
                        .frame(maxWidth: 320)
                }
                .prominentGlassButton().controlSize(.large)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canStart || !shown)
                .help(help)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.snappy, value: model.isGenerating)
        .animation(.snappy, value: model.generateWhenReady)
    }

    private func progressCard<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 6) { content() }
            .font(.callout).foregroundStyle(.secondary)
            .controlSize(.small)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: 440)
            .glassPanel(cornerRadius: 16)
    }

    private var queueFraction: Double? {
        if model.status == .downloading { return model.kokoro.fraction }
        if model.status.isReady, model.ocrTotal > 0 { return Double(model.ocrTotal - model.ocrPending.count) / Double(model.ocrTotal) }
        return nil
    }

    private var hasPages: Bool { model.document.map { !$0.isPDF || !$0.selection.isEmpty } ?? false }
    private var canStart: Bool { hasPages && (model.canGenerate || model.canQueueGeneration) }

    private var help: String {
        if model.document == nil { return "Open something to read first" }
        if !hasPages { return "Choose at least one page to read" }
        if model.canQueueGeneration {
            return model.status.isReady ? "Some of these pages are still being read. Press to start as soon as they're done."
                                        : "The voices are still downloading. Press to start as soon as they're ready."
        }
        return "Make the audiobook and start listening (⌘↩)"
    }

    private var progressText: String {
        if let label = model.progress.label { return label }
        let p = model.progress
        return "\(p.done) of \(p.total) · \(Format.time(p.seconds)) of audio"
            + (model.realtimeFactor.map { " · " + Format.realtime($0) } ?? "")
            + (p.eta.map { " · about \(Format.time($0)) left" } ?? "")
    }
}

// MARK: - The two choices

private struct StageChip: View {
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 6) {
            Text(label).foregroundStyle(.secondary)
            Text(value).fontWeight(.medium).lineLimit(1).truncationMode(.middle).frame(maxWidth: 190)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.horizontal, 4)
        .fixedSize()
    }
}

/// "Read: Chapters 2–3 ▾": what to read, with the chapters, page ranges, the page picker window and
/// saving the chosen pages as a PDF all in its popover.
private struct PagesChip: View {
    @Environment(AppModel.self) private var model
    let doc: SourceDocument
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: { StageChip(label: "Read", value: summary) }
            .glassButton()
            .controlSize(.large)
            .help("Choose the chapters or pages to narrate")
            .popover(isPresented: $open, arrowEdge: .bottom) { PagesPopover(doc: doc) }
    }

    /// "All 42 pages", "Kingdom and Church", "3 chapters", "Pages 10–30".
    private var summary: String {
        if doc.selection.isEmpty { return "No pages" }
        if doc.isEverythingSelected {
            let unit = doc.pagedNoun == "slides" ? "slide" : "page"
            return doc.pages == 1 ? "1 \(unit)" : "All \(doc.pages) \(unit)s"
        }
        if let chapter = doc.outline.name(covering: doc.selection) { return chapter }
        let whole = doc.outline.filter { !$0.loose && doc.isSelected($0) }     // "Opening pages" is no chapter
        let top = whole.filter { e in !whole.contains { o in o.id != e.id && o.level < e.level && o.pages.contains(e.first) && o.pages.contains(e.last) } }
        var covered = IndexSet()
        for e in top { covered.insert(integersIn: e.pages) }
        if !top.isEmpty, covered == doc.selection {
            return top.count == 1 ? top[0].title : "\(top.count) chapters"
        }
        return (doc.selection.count == 1 ? "Page " : "Pages ") + SourceDocument.rangesText(doc.selection, dash: "–")
    }
}

private struct PagesPopover: View {
    @Environment(AppModel.self) private var model
    let doc: SourceDocument

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("What to read").font(.headline)
                Spacer()
                HStack(spacing: 10) {
                    if !doc.isEverythingSelected {
                        Button("Select All") { model.selectAllPages() }.buttonStyle(.link)
                    }
                    if !doc.selection.isEmpty {
                        Button("Deselect All") { model.clearPages() }.buttonStyle(.link)
                    }
                }
            }

            if !doc.outline.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(doc.outlineSource == "bookmarks" ? "Chapters" : "Chapters (found from headings)")
                        .font(.caption).foregroundStyle(.secondary)
                    ChapterList(doc: doc, maxHeight: 300)
                }
                Divider()
            }

            HStack(spacing: 8) {
                Text("Pages")
                TextField("Pages", text: $model.rangesText, prompt: Text("e.g. 6-13, 24-50"))
                    .textFieldStyle(.roundedBorder).labelsHidden()
                    .onSubmit { model.applyRanges() }
                    .help("Page ranges to narrate, separated by commas. Press Return to apply; leave empty for the whole file.")
                Button { model.openPagePicker() } label: { Label("Choose Pages…", systemImage: "doc.text.magnifyingglass") }
                    .help("Flip through the \(doc.pagedNoun) and mark the pages to narrate (⇧⌘P)")
            }

            if !doc.isEverythingSelected, !doc.selection.isEmpty {
                Divider()
                HStack(spacing: 8) {
                    Text("Only need the pages? Save them as a PDF of their own, with or without narrating them.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button { model.savePagesAsPDF() } label: {
                        ZStack {
                            Text("Save as PDF…").opacity(model.isSavingPDF ? 0 : 1)
                            if model.isSavingPDF { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(model.isSavingPDF)
                    .help("Save only the chosen pages as a new PDF (⇧⌘S)")
                }
            }
        }
        .controlSize(.small)
        .padding(16)
        .frame(width: 460)
        .onDisappear { if model.rangesText != doc.rangesText { model.applyRanges() } }
    }
}

/// "Footnotes: Skipped ▾": whether page numbers, running heads and footnotes are read. The same
/// kind of control as the Read chip, so the two always look alike.
private struct FootnotesChip: View {
    @Environment(AppModel.self) private var model
    let doc: SourceDocument
    @State private var open = false

    var body: some View {
        @Bindable var model = model
        Button { open.toggle() } label: { StageChip(label: "Footnotes", value: model.skipNotes ? "Skipped" : "Read aloud") }
            .glassButton()
            .controlSize(.large)
            .help(detail)
            .popover(isPresented: $open, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Footnotes", selection: $model.skipNotes) {
                        Text("Skip page numbers & footnotes").tag(true)
                        Text("Read everything on the page").tag(false)
                    }
                    .pickerStyle(.radioGroup).labelsHidden()
                    Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .frame(width: 300)
            }
    }

    private var detail: String {
        guard model.skipNotes else { return "Everything on the page is read, notes included." }
        return doc.skippedWords > 0 ? "Leaving out \(doc.skippedWords.formatted()) words of notes, page numbers and running heads."
                                    : "Nothing to leave out on these pages."
    }
}

extension Format {
    /// "1 h 05 min", "7 min", "under a minute".
    static func duration(_ seconds: Double) -> String {
        let m = Int((seconds / 60).rounded())
        if m < 1 { return "under a minute" }
        if m < 60 { return "\(m) min" }
        return String(format: "%d h %02d min", m / 60, m % 60)
    }
}

// MARK: - Shared pieces

/// The book's outline as a tree: parts, chapters, and each chapter's sections folded away under a
/// disclosure arrow. Ticking a part or chapter takes in everything under it; clicking a name ticks
/// it (or, in the page picker, jumps there).
struct ChapterList: View {
    @Environment(AppModel.self) private var model
    let doc: SourceDocument
    var maxHeight: CGFloat? = nil
    var onJump: ((Int) -> Void)? = nil
    /// Rows whose open/closed state differs from the default (parts open, chapters closed).
    @State private var flipped: Set<Int> = []

    private struct Row {
        let node: OutlineNode
        let opensByDefault: Bool
        var entry: OutlineEntry { node.entry }
        var depth: Int { node.depth }
        var kind: OutlineNode.Kind { node.kind }
        var hasChildren: Bool { node.hasChildren }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(visibleRows, id: \.entry.id) { row in rowView(row) }
            }
            .padding(.vertical, 4)
        }
        .frame(maxHeight: maxHeight)
    }

    private func isOpen(_ r: Row) -> Bool { r.opensByDefault != flipped.contains(r.entry.id) }

    /// Parts start open so their chapters show, unless that would make an endless list (the books of a
    /// Bible stay closed).
    private var rows: [Row] {
        let nodes = doc.outline.nodes
        let short = nodes.filter { $0.depth <= 1 }.count <= 200
        return nodes.map { Row(node: $0, opensByDefault: $0.kind == .group && short) }
    }

    private var visibleRows: [Row] {
        var out: [Row] = []
        var closedAt: Int? = nil           // depth of a closed ancestor: hide everything deeper
        for r in rows {
            if let c = closedAt { if r.depth > c { continue } else { closedAt = nil } }
            out.append(r)
            if r.hasChildren, !isOpen(r) { closedAt = r.depth }
        }
        return out
    }

    @ViewBuilder private func rowView(_ r: Row) -> some View {
        let e = r.entry
        HStack(spacing: 4) {
            Group {
                if r.hasChildren {
                    Button { toggleOpen(r) } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(isOpen(r) ? 90 : 0))
                            .frame(width: 14, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("\(isOpen(r) ? "Hide" : "Show") the \(r.kind == .group ? "chapters" : "sections")")
                    .accessibilityLabel(isOpen(r) ? "Collapse \(e.title)" : "Expand \(e.title)")
                } else {
                    Color.clear
                }
            }
            .frame(width: 14)
            Toggle(isOn: Binding(get: { doc.isSelected(e) }, set: { model.setSelected(e, $0) })) { EmptyView() }
                .toggleStyle(.checkbox).labelsHidden()
                .overlay {   // half-ticked when only some of its pages are in
                    if doc.isPartlySelected(e) {
                        Image(systemName: "minus").font(.system(size: 8, weight: .heavy)).foregroundStyle(Color.accentColor)
                            .allowsHitTesting(false)
                    }
                }
            title(r).lineLimit(1).truncationMode(.tail).padding(.leading, 2)
            Spacer(minLength: 4)
            Text(e.first == e.last ? "p. \(e.first)" : "pp. \(e.first)–\(e.last)")
                .font(.caption).foregroundStyle(.tertiary).monospacedDigit()
        }
        .padding(.leading, CGFloat(r.depth) * 16)
        .padding(.vertical, r.kind == .section ? 0 : 1)
        .padding(.top, r.kind == .group && isOpen(r) && e.id != doc.outline.first?.id ? 6 : 0)
        .contentShape(Rectangle())
        .onTapGesture {
            if let onJump { onJump(e.first) } else { model.setSelected(e, !doc.isSelected(e)) }
        }
    }

    @ViewBuilder private func title(_ r: Row) -> some View {
        switch r.kind {
        case .group:   Text(r.entry.title).font(.callout.weight(.semibold))
        case .chapter: Text(r.entry.title).font(.callout)
        case .section: Text(r.entry.title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func toggleOpen(_ r: Row) {
        if flipped.contains(r.entry.id) { flipped.remove(r.entry.id) } else { flipped.insert(r.entry.id) }
    }
}

struct GradeBadge: View {
    let grade: String

    var body: some View {
        let good = grade.hasPrefix("A")
        Text(grade).font(.system(size: 9.5, weight: .medium))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(good ? Color.green.opacity(0.18) : Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 3))
            .foregroundStyle(good ? Color.green : Color.secondary)
    }
}

struct StatusPill: View {
    @Environment(AppModel.self) private var model
    let status: AppModel.Status

    var body: some View {
        HStack(spacing: 6) {
            if isBusy { ProgressView().controlSize(.mini) } else { Circle().fill(color).frame(width: 7, height: 7) }
            Text(text).font(.callout).foregroundStyle(.secondary).monospacedDigit()
        }
        .fixedSize()
        .padding(.horizontal, 6).padding(.vertical, 2)
        .modifier(PillBackground())
    }

    private var isBusy: Bool { if case .ready = status { return false }; if case .failed = status { return false }; return true }
    private var color: Color { if case .failed = status { return .red }; return .green }
    private var text: String {
        switch status {
        case .starting: return "Starting…"
        case .downloading: return "Downloading voices \(Int(model.kokoro.fraction * 100))%"
        case .loading: return "Loading voices…"
        case .ready: return "Ready"
        case .failed: return "Engine error"
        }
    }
}

/// macOS 26 draws every toolbar item on its own glass capsule, so a second capsule underneath just
/// peeked out around the text; only older systems need us to draw the bubble.
private struct PillBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content
        } else {
            content.padding(.horizontal, 4).padding(.vertical, 2).background(.quaternary.opacity(0.6), in: Capsule())
        }
    }
}

struct ToastView: View {
    let toast: (text: String, isError: Bool)?

    var body: some View {
        if let toast {
            HStack(spacing: 8) {
                Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(toast.isError ? Color.orange : Color.green)
                Text(toast.text).font(.callout).lineLimit(3)
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .glassPanel(cornerRadius: 12)
            .padding(.horizontal, 20)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(toast.text)
        }
    }
}

/// An engine failure — a sheet so it's impossible to miss. (The first-launch voice download is not
/// a sheet any more: it runs in the background, see `VoicesDownloadStatus`.)
struct SetupSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 44)).foregroundStyle(Color.accentColor)
            switch model.status {
            case .failed(let message):
                Text("Something went wrong").font(.title2.weight(.semibold))
                Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    Button("Show Log") { NSWorkspace.shared.activateFileViewerSelecting([AppModel.supportDir.appendingPathComponent("engine.log")]) }
                    Button("Try Again") { model.retrySetup() }.buttonStyle(.borderedProminent)
                }
            default:
                EmptyView()
            }
        }
        .padding(28)
        .frame(width: 420)
        .interactiveDismissDisabled()
    }
}

private extension SourceDocument {
    /// Tells one opened document from the next (OCR filling in pages doesn't make it another).
    var identity: String { "\(name)|\(path ?? link ?? "")|\(pages)" }
}
