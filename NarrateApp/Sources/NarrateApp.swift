import AppKit
import SwiftUI

@main
struct NarrateApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let model = AppModel.shared

    init() {
        // Writing to the engine after it died raises SIGPIPE, whose default action kills the app.
        // Ignored, the write fails with EPIPE instead and the engine's failure is reported.
        signal(SIGPIPE, SIG_IGN)
    }

    var body: some Scene {
        Window("Fenrir", id: "main") {
            ContentView()
                .environment(model)
                .onAppear { model.start() }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: ContentView.homeSize.width, height: ContentView.homeSize.height)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { model.updater.check() }.disabled(!model.updater.canCheck)
            }
            CommandGroup(replacing: .newItem) {
                Button("Open…") { model.chooseFile() }.keyboardShortcut("o")
                Button("Open Link or Text from Clipboard") { model.pasteFromClipboard() }
                Button("Open in Browser…") { model.openBrowser() }.keyboardShortcut("b", modifiers: [.command, .shift])
                Button("Library…") { model.showLibrary = true }.keyboardShortcut("l", modifiers: [.command, .shift])
                Button("Choose Pages…") { model.openPagePicker() }.keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(model.document?.isPDF != true || model.showReader)
                Button("New Document") { model.closeReader() }.keyboardShortcut("n").disabled(!model.showReader)
            }
            CommandGroup(after: .textEditing) {
                Button("Search Book…") { model.search.show() }.keyboardShortcut("f")
                    .disabled(!model.showReader || model.showLibrary)
            }
            CommandGroup(after: .pasteboard) {
                Button("Choose Voice…") { model.showVoicePicker = true }.keyboardShortcut("v", modifiers: [.command, .shift])
                    .disabled(model.showReader)
                Button("Pronunciations…") { model.openWindow("pronunciations") }.keyboardShortcut("r", modifiers: [.command, .shift])
            }
            CommandGroup(after: .saveItem) {
                Button("Save Pages as PDF…") { model.savePagesAsPDF() }.keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model.pdfExtract?.isTrimmed != true || model.isSavingPDF)
                Divider()
                Button("AirDrop Audio to Phone…") { model.airDrop() }.keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(model.narration == nil)
                Button("Export Audio…") { model.exportAudio() }.keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(model.narration == nil)
                Button("Export Read-Along Data (JSON)…") { model.exportReadAlong() }
                    .disabled(model.narration == nil)
            }
            CommandGroup(replacing: .help) {
                Button("Show Engine Log") {
                    NSWorkspace.shared.activateFileViewerSelecting([AppModel.supportDir.appendingPathComponent("engine.log")])
                }
            }
        }

        Settings {
            SettingsView().environment(model)
        }

        Window("Fenrir Browser", id: "browser") {
            BrowserWindow().environment(model)
        }
        .defaultSize(width: 1100, height: 820)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)   // never bring back an empty browser window on launch

        Window("Pronunciations", id: "pronunciations") {
            PronunciationsWindow().environment(model)
        }
        .defaultSize(width: 560, height: 560)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)

        Window("Choose Pages", id: "pages") {
            PagePickerWindow().environment(model)
        }
        .defaultSize(width: 1180, height: 820)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // PDFs, EPUBs (and Narrate audiobooks) opened from Finder / dropped on the Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in AppModel.shared.open(urls) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.willTerminate()
    }
}

/// Switches between the setup screen and the reader, resizing the window to suit each.
struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var window: NSWindow?

    static let homeSize = CGSize(width: 560, height: 780)
    static let readerSize = CGSize(width: 1120, height: 800)

    var body: some View {
        @Bindable var model = model
        Group {
            if model.showReader, let t = model.timeline {
                ReaderView(timeline: t)
            } else {
                HomeView()
            }
        }
        .background(WindowAccessor(window: $window))
        // Here rather than on either screen, so it opens over the setup screen and the reader alike.
        .sheet(isPresented: $model.showLibrary) { LibraryView().environment(model) }
        .onAppear { model.openWindow = { openWindow(id: $0) } }
        .onChange(of: model.showReader) { _, reading in
            resize(to: reading ? Self.readerSize : Self.homeSize, grow: reading)
        }
        .frame(minWidth: 520, minHeight: 600)
    }

    /// Resize around the window's current centre, staying on screen. When going to the reader we
    /// only ever grow; coming back we shrink to the compact layout.
    private func resize(to size: CGSize, grow: Bool) {
        guard let w = window else { return }
        var frame = w.frame
        if grow && frame.width >= size.width && frame.height >= size.height { return }
        let target = grow ? CGSize(width: max(frame.width, size.width), height: max(frame.height, size.height)) : size
        let center = CGPoint(x: frame.midX, y: frame.midY)
        frame = NSRect(x: center.x - target.width / 2, y: center.y - target.height / 2, width: target.width, height: target.height)
        if let screen = w.screen ?? NSScreen.main {
            let v = screen.visibleFrame
            frame.origin.x = max(v.minX, min(frame.origin.x, v.maxX - frame.width))
            frame.origin.y = max(v.minY, min(frame.origin.y, v.maxY - frame.height))
        }
        w.setFrame(frame, display: true, animate: true)
    }
}

struct WindowAccessor: NSViewRepresentable {
    @Binding var window: NSWindow?
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { window = v.window }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        if window == nil { DispatchQueue.main.async { window = nsView.window } }
    }
}
