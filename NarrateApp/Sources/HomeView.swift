import SwiftUI
import UniformTypeIdentifiers

/// The setup screen, built around the chosen voice: what's open sits at the top, the voice's orb in
/// the middle is the button that starts the audiobook, and the two choices that matter (what to read,
/// footnotes) sit under it. Everything rarely touched lives in Settings (⌘,).
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @State private var isDropTargeted = false

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 720
            VStack(spacing: 0) {
                SourceSlot(isDropTargeted: isDropTargeted)
                    .padding(.horizontal, 24).padding(.top, 16)
                Spacer(minLength: compact ? 12 : 24)
                // Voice, what to read, and the button that starts it stay together as one group.
                VStack(spacing: 0) {
                    VoiceStage(orbSize: compact ? 128 : 168)
                    StartBar()
                        .padding(.horizontal, 24).padding(.top, 28)
                    SaveCaption()
                        .padding(.horizontal, 24).padding(.top, 10)
                }
                Spacer(minLength: compact ? 12 : 24)
            }
            .padding(.bottom, 16)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(.background)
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
        }
        // While the Library is up, its own copy of the toast shows instead.
        .overlay(alignment: .bottom) { ToastView(toast: model.showLibrary ? nil : model.toast).padding(.bottom, 20) }
        .sheet(isPresented: .constant(isSetupSheetShown)) { SetupSheet() }
        .animation(.snappy, value: model.document == nil)
    }

    private var isSetupSheetShown: Bool {
        if case .failed = model.status { return true }
        return false
    }
}

// MARK: - What's open

/// The top of the screen: a drop target with three ways in when nothing is open, the document once it is.
private struct SourceSlot: View {
    @Environment(AppModel.self) private var model
    let isDropTargeted: Bool
    @State private var entry: AppModel.Source?     // .link / .text: typing one in by hand

    var body: some View {
        Group {
            if let doc = model.document {
                DocumentHeader(doc: doc, isDropTargeted: isDropTargeted)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            } else if model.isExtracting {
                busy(model.extractLabel, "Big files take a moment.")
            } else if entry == .link || model.isCapturing {
                LinkEntry { entry = nil }
            } else if entry == .text {
                TextEntry { entry = nil }
            } else {
                emptyState
            }
        }
        .onChange(of: model.document == nil) { _, empty in if !empty { entry = nil } }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc.richtext")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
            VStack(spacing: 4) {
                Text("Drop a document or link here").font(.title3.weight(.semibold))
                if model.library.items.isEmpty {
                    Text("or an audiobook Narrate made, to pick up where you left off")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    // "Library" is a link that opens it.
                    Text("or pick up where you left off in the [Library](narrate://library)")
                        .font(.callout).foregroundStyle(.secondary)
                        .environment(\.openURL, OpenURLAction { _ in model.showLibrary = true; return .handled })
                }
            }
            HStack(spacing: 8) {
                Button { model.chooseFile() } label: { Label("Open File…", systemImage: "folder") }
                    .buttonStyle(.borderedProminent)
                    .help("PDF, EPUB, Word, PowerPoint, Excel, RTF, text, Markdown, Kindle (DRM-free), web pages and pictures (⌘O)")
                Button { pasteLink() } label: { Label("Paste Link", systemImage: "link") }
                    .help("Reads the link on the clipboard, or lets you type one in")
                Button { pasteText() } label: { Label("Paste Text", systemImage: "doc.on.clipboard") }
                    .help("Reads the text on the clipboard, or lets you type some in")
            }
            .controlSize(.large)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .background(dropFill, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                .foregroundStyle(isDropTargeted ? Color.accentColor : Color.primary.opacity(0.16))
        )
        .animation(.easeOut(duration: 0.15), value: isDropTargeted)
    }

    private var dropFill: Color { isDropTargeted ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.025) }

    private func busy(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.regular)
            Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30).padding(.horizontal, 20)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
    }

    /// The clipboard holds a link: read it straight away. Otherwise open the field to type one.
    private func pasteLink() {
        let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if BrowserController.webURL(from: clip) != nil { model.linkText = clip; model.readArticle(clip) }
        else { entry = .link }
    }

    /// The clipboard holds text: use it as the document. Otherwise open the editor.
    private func pasteText() {
        let clip = NSPasteboard.general.string(forType: .string) ?? ""
        if clip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { entry = .text; return }
        model.pastedText = clip
        model.useText()
    }
}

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
            parts.append("reading \(reading) scanned page\(reading == 1 ? "" : "s")…")
            if doc.words > 0 { parts.append("about \(Format.duration(minutes * 60)) so far") }
        } else {
            parts.append(doc.words == 0 ? "nothing to read" : "about \(Format.duration(minutes * 60))")
        }
        return parts.joined(separator: " · ")
    }
}

/// Typing a link in by hand, and the way into the built-in browser for pages behind a login.
private struct LinkEntry: View {
    @Environment(AppModel.self) private var model
    let close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var model = model
        let hasLink = BrowserController.webURL(from: model.linkText) != nil
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Read a web page").font(.headline)
                Spacer()
                Button("Cancel", action: close).buttonStyle(.link).disabled(model.isCapturing)
            }
            HStack(spacing: 8) {
                TextField("Link", text: $model.linkText, prompt: Text("https://…"))
                    .textFieldStyle(.roundedBorder).labelsHidden()
                    .focused($focused)
                    .onSubmit { model.readArticle() }
                    // Pasting a whole link into the empty field is the whole gesture.
                    .onChange(of: model.linkText) { old, new in
                        if old.isEmpty, new.count > 12, BrowserController.webURL(from: new) != nil, !model.isCapturing { model.readArticle() }
                    }
                Button {
                    model.readArticle()
                } label: {
                    HStack(spacing: 6) {
                        if model.isCapturing { ProgressView().controlSize(.small) }
                        Text(model.isCapturing ? model.captureLabel : "Read Article")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!hasLink || model.isCapturing)
            }
            Text("Narrate pulls out just the article. Behind a login (JSTOR, a library proxy)? Open it in the browser, sign in, get the article on screen, then Capture Page Text.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open in Browser…") { model.openLink() }.disabled(!hasLink || model.isCapturing)
                Button("Capture Page Text") { model.capturePage() }.disabled(!model.browser.isOpen || model.isCapturing)
            }
            .controlSize(.small)
        }
        .padding(16)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
        .onAppear { focused = true }
    }
}

/// Typing or editing text by hand.
private struct TextEntry: View {
    @Environment(AppModel.self) private var model
    let close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Read some text").font(.headline)
                Spacer()
                Button("Cancel", action: close).buttonStyle(.link)
            }
            TextEditor(text: $model.pastedText)
                .font(.body)
                .focused($focused)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 140)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
                .overlay(alignment: .topLeading) {
                    if model.pastedText.isEmpty {
                        Text("Type or paste an article, notes, a chapter. Blank lines separate paragraphs.")
                            .foregroundStyle(.tertiary).padding(.horizontal, 11).padding(.top, 7).allowsHitTesting(false)
                    }
                }
            HStack {
                Spacer()
                Button("Use This Text") { model.useText() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.pastedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
        .onAppear { focused = true }
    }
}

// MARK: - The voice stage

/// The chosen voice at the centre: its orb (click it to change voice), its name, and the two choices
/// about the document under it.
private struct VoiceStage: View {
    @Environment(AppModel.self) private var model
    let orbSize: CGFloat
    @State private var hoveringName = false   // the button's own feedback; the orb itself never reacts

    var body: some View {
        @Bindable var model = model
        let voice = Voice.named(model.voiceID)
        VStack(spacing: 0) {
            Button { model.showVoicePicker.toggle() } label: {
                VStack(spacing: 18) {
                    let playing = model.samplePlayer.playingID == voice.id
                    VoiceOrb(voice: voice, size: orbSize, active: playing, level: playing ? model.samplePlayer.level : 0)
                        .frame(width: orbSize + 24, height: orbSize + 24)
                        .id(voice.id)
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    HStack(spacing: 6) {
                        Text(voice.name).font(.system(size: 24, weight: .semibold)).tracking(-0.2)
                        Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold))
                            .foregroundStyle(hoveringName ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(Color.primary.opacity(hoveringName ? 0.07 : 0), in: Capsule())
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.15), value: hoveringName)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(OrbButtonStyle())
            .onHover { hoveringName = $0 }
            .help("Change the voice (⇧⌘V)")
            .accessibilityLabel("Voice: \(voice.name). Change voice")
            .popover(isPresented: $model.showVoicePicker, arrowEdge: .bottom) {
                VoicePicker(selected: model.voiceID, onChoose: { id in
                    withAnimation(.smooth(duration: 0.4)) { model.voiceID = id }
                }) { model.showVoicePicker = false }
            }

            if let doc = model.document, doc.isPDF {
                HStack(spacing: 10) {
                    PagesChip(doc: doc)
                    FootnotesChip(doc: doc)
                }
                .padding(.top, 24)
                .transition(.opacity)
            }

            if model.status == .downloading, !model.generateWhenReady {
                VoicesDownloadStatus()
                    .frame(maxWidth: 380)
                    .padding(.top, 18)
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.smooth(duration: 0.4), value: voice.id)
    }
}

private struct OrbButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(duration: 0.25, bounce: 0.4), value: configuration.isPressed)
    }
}

/// The bottom of the screen: the start button, which turns into progress (and Cancel) once pressed.
private struct StartBar: View {
    @Environment(AppModel.self) private var model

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
            } else if model.generateWhenReady, model.canQueueGeneration {
                progressCard {
                    ProgressView(value: queueFraction).progressViewStyle(.linear)
                    HStack {
                        Text(model.status.isReady ? "Reading scanned pages — starts when they're done" : "Starts as soon as the voices are ready")
                        Spacer()
                        Button("Cancel", role: .cancel) { model.generateWhenReady = false }
                    }
                }
            } else {
                Button { model.generate() } label: {
                    Label("Generate Audiobook", systemImage: "waveform")
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 2)
                        .frame(maxWidth: 320)
                }
                .prominentGlassButton().controlSize(.large)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canStart)
                .help(help)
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
        let whole = doc.outline.filter { doc.isSelected($0) }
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

// MARK: - Bottom line

/// The way to the options that almost never change.
private struct SaveCaption: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsLink { Text("Settings…") }
            .buttonStyle(.link)
            .font(.caption)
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

    private struct Row { let entry: OutlineEntry; let depth: Int; let kind: Kind; let hasChildren: Bool }
    private enum Kind { case group, chapter, section }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(visibleRows, id: \.entry.id) { row in rowView(row) }
            }
            .padding(.vertical, 4)
        }
        .frame(maxHeight: maxHeight)
    }

    private func isOpen(_ r: Row) -> Bool { (r.kind == .group) != flipped.contains(r.entry.id) }

    /// Each entry's depth in the tree, whether anything sits under it, and what kind of heading it
    /// is: a group of chapters (a part), a chapter, or a section inside one.
    private var rows: [Row] {
        let o = doc.outline
        var stack: [Int] = []              // levels of the open ancestors
        var depths: [Int] = []
        for e in o {
            while let l = stack.last, l >= e.level { stack.removeLast() }
            depths.append(stack.count)
            stack.append(e.level)
        }
        let hasChildren = o.indices.map { i in i + 1 < o.count && o[i + 1].level > o[i].level }
        let hasGrandchildren = o.indices.map { i -> Bool in
            var j = i + 1
            while j < o.count, o[j].level > o[i].level { if hasChildren[j] { return true }; j += 1 }
            return false
        }
        return o.indices.map { i in
            let kind: Kind = hasGrandchildren[i] ? .group : (depths[i] > 0 && !hasChildren[i] ? .section : .chapter)
            return Row(entry: o[i], depth: depths[i], kind: kind, hasChildren: hasChildren[i])
        }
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
                    .help(isOpen(r) ? "Hide the sections" : "Show the sections")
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
        .padding(.top, r.kind == .group && e.id != doc.outline.first?.id ? 6 : 0)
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
