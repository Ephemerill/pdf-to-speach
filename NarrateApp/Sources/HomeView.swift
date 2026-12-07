import SwiftUI
import UniformTypeIdentifiers

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @State private var isDropTargeted = false
    @State private var showOptions = false

    private var speedLabel: String {
        String(format: "%.2f×", model.speed).replacingOccurrences(of: "0×", with: "×")
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Source", selection: $model.source) {
                        ForEach(AppModel.Source.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 2)

                    switch model.source {
                    case .pdf: dropZone
                    case .text: textPane
                    case .link: linkPane
                    }
                } header: {
                    Text("Source")
                }

                if let doc = model.document { DocumentCard(doc: doc) }

                Section("Voice") {
                    VoicesDownloadStatus()
                    VoiceRow()
                }

                // 1× MP3 is what nearly everyone wants, so these stay folded away until needed.
                Section {
                    DisclosureGroup(isExpanded: $showOptions) {
                        LabeledContent("Speed") {
                            HStack(spacing: 10) {
                                Slider(value: $model.speed, in: 0.7...2.0, step: 0.05).frame(maxWidth: 220)
                                Text(speedLabel).monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                            }
                        }
                        Picker("Format", selection: $model.format) {
                            ForEach(model.formats, id: \.self) { Text($0.uppercased()).tag($0) }
                        }
                        .pickerStyle(.segmented).frame(maxWidth: 220)
                        LabeledContent("Updates") {
                            HStack(spacing: 12) {
                                @Bindable var updater = model.updater
                                Toggle("Check automatically", isOn: $updater.automatic).toggleStyle(.checkbox)
                                Spacer()
                                Text("v\(Updater.currentVersion)").foregroundStyle(.tertiary).monospacedDigit()
                                Button("Check Now") { model.updater.check() }
                                    .controlSize(.small).disabled(!model.updater.canCheck)
                            }
                        }
                    } label: {
                        HStack {
                            Text("Options")
                            Spacer()
                            if !showOptions {
                                Text("\(speedLabel) · \(model.format.uppercased())").foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.bottom, 96, for: .scrollContent)   // room to scroll clear of the floating action
        }
        .overlay(alignment: .bottom) { footer }
        .background(.background)
        .dropDestination(for: URL.self) { urls, _ in
            model.open(urls); return true
        } isTargeted: { isDropTargeted = $0 }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { StatusPill(status: model.status) }
        }
        .overlay(alignment: .bottom) { ToastView(toast: model.toast).padding(.bottom, 100) }
        .sheet(isPresented: .constant(isSetupSheetShown)) { SetupSheet() }
    }

    private var isSetupSheetShown: Bool {
        switch model.status {
        case .failed: return true
        default: return false
        }
    }

    // MARK: Source panes

    private var dropZone: some View {
        VStack(spacing: 10) {
            if model.isExtracting {
                ProgressView().controlSize(.regular)
                VStack(spacing: 3) {
                    Text(model.extractLabel).font(.headline).lineLimit(1)
                    Text("Big files take a moment — every page is read once, then you pick what to narrate.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            } else {
                Image(systemName: "doc.richtext")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                VStack(spacing: 3) {
                    Text("Drop a PDF here").font(.headline)
                    Text("or ").foregroundStyle(.secondary) +
                    Text("choose a file…").foregroundStyle(Color.accentColor)
                }
            }
        }
        .frame(maxWidth: .infinity).frame(height: 150)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isDropTargeted ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                .foregroundStyle(isDropTargeted ? Color.accentColor : Color.primary.opacity(0.18))
        )
        .contentShape(Rectangle())
        .onTapGesture { if !model.isExtracting { model.chooseFile() } }
        .animation(.easeOut(duration: 0.15), value: isDropTargeted)
    }

    private var textPane: some View {
        @Bindable var model = model
        return VStack(alignment: .trailing, spacing: 8) {
            TextEditor(text: $model.pastedText)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 150)
                .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
                .overlay(alignment: .topLeading) {
                    if model.pastedText.isEmpty {
                        Text("Paste anything — an article, notes, a chapter. Blank lines separate paragraphs.")
                            .foregroundStyle(.tertiary).padding(.horizontal, 11).padding(.top, 7).allowsHitTesting(false)
                    }
                }
            Button("Use This Text") { model.useText() }
                .disabled(model.pastedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var linkPane: some View {
        @Bindable var model = model
        let hasLink = BrowserController.webURL(from: model.linkText) != nil
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("URL", text: $model.linkText, prompt: Text("Paste a link to an article…"))
                    .textFieldStyle(.roundedBorder).labelsHidden()
                    .onSubmit { model.readArticle() }
                    // Pasting a whole link into the empty field is the whole gesture — no button needed.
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
            HStack {
                Button("Open in Browser…") { model.openLink() }.disabled(!hasLink || model.isCapturing)
                Button("Capture Page Text") { model.capturePage() }.disabled(!model.browser.isOpen || model.isCapturing)
            }
            .controlSize(.small)
            Text("Narrate reads the article itself — no menus, ads or comments — and links to PDFs are downloaded. For pages behind a login (JSTOR, university proxies…), open the browser, sign in, get the article on screen, then Capture Page Text; page scans are read with on-device OCR.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Footer

    /// Floats over the form: a glass progress card while generating, the primary action otherwise.
    private var footer: some View {
        Group {
            if model.isGenerating {
                VStack(spacing: 6) {
                    if let label = model.progress.label {
                        ProgressView().progressViewStyle(.linear)
                        HStack { Text(label); Spacer(); Button("Cancel", role: .cancel) { model.cancelGeneration() } }
                    } else {
                        ProgressView(value: model.progress.fraction).progressViewStyle(.linear)
                        HStack {
                            Text("\(model.progress.done)/\(model.progress.total) · \(Format.time(model.progress.seconds)) of audio"
                                 + (model.progress.eta.map { " · ~\(Format.time($0)) left" } ?? ""))
                                .monospacedDigit()
                            Spacer()
                            Button("Cancel", role: .cancel) { model.cancelGeneration() }
                        }
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
                .controlSize(.small)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: 520)
                .glassPanel(cornerRadius: 16)
            } else if model.generateWhenReady, model.canQueueGeneration {
                HStack(spacing: 10) {
                    ProgressView(value: model.status == .downloading ? model.kokoro.fraction : nil).progressViewStyle(.circular).controlSize(.small)
                    Text("Starts as soon as the voices are ready").font(.callout)
                    Spacer()
                    Button("Cancel", role: .cancel) { model.generateWhenReady = false }.controlSize(.small)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: 520)
                .glassPanel(cornerRadius: 16)
            } else {
                Button {
                    model.generate()
                } label: {
                    Label("Generate Audiobook", systemImage: "waveform")
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 2)
                        .frame(maxWidth: 400)
                }
                .prominentGlassButton().controlSize(.large)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canGenerate && !model.canQueueGeneration)
                .help(model.canQueueGeneration ? "The voices are still downloading — press to start as soon as they're ready" : "")
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 18)
        .animation(.snappy, value: model.isGenerating)
        .animation(.snappy, value: model.generateWhenReady)
    }
}

// MARK: - Pieces

struct DocumentCard: View {
    @Environment(AppModel.self) private var model
    let doc: SourceDocument

    var body: some View {
        @Bindable var model = model
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: doc.isPDF ? "doc.text.fill" : (doc.method != nil ? "globe" : "text.alignleft"))
                    .font(.title2).foregroundStyle(Color.accentColor).frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(doc.name).font(.headline).lineLimit(2)
                    Text(meta).font(.caption).foregroundStyle(.secondary)
                    Text(doc.preview).font(.callout).foregroundStyle(.secondary).lineLimit(3).padding(.top, 2)
                }
                Spacer(minLength: 0)
                Button { model.clearDocument() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain).help("Remove")
            }
            .padding(.vertical, 2)
        } header: {
            Text("Document")
        }
        if doc.isPDF { PageSelectionSection(doc: doc) }
    }

    private var meta: String {
        let mins = Double(doc.words) / (165 * model.speed)
        var s = (doc.isPDF ? "\(doc.selection.count) of \(doc.pages) pages · " : "")
            + "\(doc.words.formatted()) words · about \(Format.time(mins * 60)) of audio"
        if let m = doc.method { s += " · via \(m)" }
        return s
    }
}

/// Which pages of the PDF get narrated: typed ranges, the chapter list, or the page picker window.
/// Everything below — word count, preview, the reader — follows this selection.
struct PageSelectionSection: View {
    @Environment(AppModel.self) private var model
    let doc: SourceDocument
    @State private var showChapters = true

    var body: some View {
        @Bindable var model = model
        Section {
            HStack(spacing: 8) {
                TextField("Pages", text: $model.rangesText, prompt: Text("e.g. 6-13, 24-50"))
                    .textFieldStyle(.roundedBorder).labelsHidden()
                    .onSubmit { model.applyRanges() }
                    .help("Page ranges to narrate, separated by commas. Leave empty for the whole file.")
                Button("Apply") { model.applyRanges() }
                    .disabled(model.rangesText == doc.rangesText)
                Button { model.openPagePicker() } label: { Label("Choose Pages…", systemImage: "doc.text.magnifyingglass") }
                    .help("Flip through the PDF and mark the pages to narrate")
            }
            .controlSize(.small)

            Toggle(isOn: $model.skipNotes) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Skip page numbers & footnotes")
                    Text(model.skipNotes
                         ? (doc.skippedWords > 0 ? "Leaving out \(doc.skippedWords.formatted()) words of notes, page numbers and running heads"
                                                 : "Nothing to leave out on these pages")
                         : "Everything on the page is read, notes included")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .help("Footnotes, the little note numbers in the text, page numbers and running headers are detected from the layout and left out of the narration")

            if !doc.outline.isEmpty {
                DisclosureGroup(isExpanded: $showChapters) {
                    ChapterList(doc: doc, maxHeight: 280)
                } label: {
                    HStack {
                        Text(doc.outlineSource == "bookmarks" ? "Chapters" : "Chapters (detected from headings)")
                        Spacer()
                        Text("\(doc.outline.filter(doc.isSelected).count) of \(doc.outline.count) selected")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }

            if !doc.isEverythingSelected, !doc.selection.isEmpty {
                SavePagesRow(pages: doc.selection.count)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        } header: {
            HStack {
                Text("Pages to narrate")
                Spacer()
                Text(doc.selectionSummary).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).truncationMode(.middle)
                if !doc.isEverythingSelected {
                    Button("All") { model.selectAllPages() }.buttonStyle(.link).font(.caption)
                }
            }
        }
        .animation(.snappy, value: doc.isEverythingSelected || doc.selection.isEmpty)
    }
}

/// Only want a chapter or two, not to hear them? Save just those pages as a PDF.
struct SavePagesRow: View {
    @Environment(AppModel.self) private var model
    let pages: Int

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 15)).foregroundStyle(Color.accentColor).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text("Just need the pages?")
                Text("Save the \(pages == 1 ? "chosen page" : "\(pages) chosen pages") as a PDF of their own — with or without narrating them.")
                    .font(.caption).foregroundStyle(.secondary)
                    .contentTransition(.numericText(value: Double(pages)))
            }
            Spacer(minLength: 8)
            Button { model.savePagesAsPDF() } label: {
                ZStack {
                    Text("Save PDF…").opacity(model.isSavingPDF ? 0 : 1)
                    if model.isSavingPDF { ProgressView().controlSize(.small) }
                }
            }
            .controlSize(.small)
            .disabled(model.isSavingPDF)
            .help("Save only the selected pages as a new PDF")
        }
        .animation(.snappy, value: pages)
    }
}

/// Checkbox per chapter; ticking one selects its pages, clicking its name jumps the page picker there.
struct ChapterList: View {
    @Environment(AppModel.self) private var model
    let doc: SourceDocument
    var maxHeight: CGFloat? = nil
    var onJump: ((Int) -> Void)? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(doc.outline) { e in
                    HStack(spacing: 6) {
                        Toggle(isOn: Binding(get: { doc.isSelected(e) }, set: { model.setSelected(e, $0) })) { EmptyView() }
                            .toggleStyle(.checkbox).labelsHidden()
                            .overlay {   // half-ticked when only some of its pages are in
                                if doc.isPartlySelected(e) {
                                    Image(systemName: "minus").font(.system(size: 8, weight: .heavy)).foregroundStyle(Color.accentColor)
                                        .allowsHitTesting(false)
                                }
                            }
                        Text(e.title).lineLimit(1).truncationMode(.tail)
                            .font(e.level == 1 ? .body : .callout)
                            .foregroundStyle(e.level == 1 ? .primary : .secondary)
                        Spacer(minLength: 4)
                        Text(e.first == e.last ? "p. \(e.first)" : "pp. \(e.first)–\(e.last)")
                            .font(.caption).foregroundStyle(.tertiary).monospacedDigit()
                    }
                    .padding(.leading, CGFloat(max(0, e.level - 1)) * 18)
                    .padding(.vertical, 1)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if let onJump { onJump(e.first) } else { model.setSelected(e, !doc.isSelected(e)) }
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .frame(maxHeight: maxHeight)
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
