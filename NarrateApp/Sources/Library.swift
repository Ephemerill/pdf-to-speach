import Foundation
import Observation
import os

private let llog = Logger(subsystem: "com.narrate.app", category: "library")

/// One audiobook Narrate made. Its read-along sidecar is kept for good; its audio only while the
/// storage policy allows, and can be made again from the sidecar's words once it's gone.
struct LibraryItem: Codable, Identifiable, Equatable, Sendable {
    var id: String              // the sidecar's file name, e.g. "Book (pp. 12–14) – Fenrir.narrate.json"
    var title: String
    var pages: String?          // "pp. 12–14"; nil for a whole document, pasted text or a link
    var voice: String           // display name, e.g. "Fenrir"
    var voiceID: String?        // e.g. "am_fenrir"
    var speed: Double           // reading speed baked into the audio (1.0 when unknown)
    var duration: Double        // seconds of audio
    var created: Date
    var lastPlayed: Date
    var audioFile: String?      // file name in Audiobooks; nil once the audio has been removed
    var audioBytes: Int64       // 0 when removed
    var textBytes: Int64        // the sidecar's size
    var source: String?
    var hasAudio: Bool { audioFile != nil }
}

/// Every audiobook in the Audiobooks folder, most recently played first, and the policy that keeps
/// the folder small: audio not played for `keepAudioDays` goes, and past `audioLimitMB` the least
/// recently played audio goes first. The policy only ever removes audio; the sidecars (about 1% of
/// the audio's size) stay, so nothing is forgotten.
///
/// The index (library.json) is a cache of what the sidecars say plus when each was last played. It
/// stays small, so reading and writing it is cheap; sidecars themselves (megabytes for a long book)
/// are only ever parsed off the main thread, and only when one isn't in the index yet.
@MainActor @Observable
final class Library {
    let folder: URL
    let indexURL: URL
    @ObservationIgnored private let defaults: UserDefaults

    private(set) var items: [LibraryItem] = []
    /// The index has been read and the folder checked against it; until then the policy waits, so it
    /// never acts on a half-known library.
    private(set) var isLoaded = false

    var audioBytes: Int64 { items.reduce(0) { $0 + $1.audioBytes } }
    var textBytes: Int64 { items.reduce(0) { $0 + $1.textBytes } }

    /// Audio not played for this many days is removed. 0 keeps it forever.
    var keepAudioDays: Int {
        didSet {
            if keepAudioDays < 0 { keepAudioDays = 0; return }
            defaults.set(keepAudioDays, forKey: "keepAudioDays"); enforce()
        }
    }
    /// Past this much audio (in MB, 1 MB = 10⁶ bytes as Finder counts) the least recently played
    /// goes first. 0 means no limit.
    var audioLimitMB: Int {
        didSet {
            if audioLimitMB < 0 { audioLimitMB = 0; return }
            defaults.set(audioLimitMB, forKey: "audioLimitMB"); enforce()
        }
    }
    /// Books whose audio must stay: open in the reader, being generated, a voice switch's output.
    /// The app keeps this current.
    var protected: Set<String> = []
    /// Audio seconds made per second of waiting, measured on the last fresh generation: how long
    /// making a book's audio again will take.
    var synthRate: Double? { didSet { if synthRate != oldValue { scheduleSave() } } }

    init(folder: URL, index: URL, defaults: UserDefaults = .standard) {
        self.folder = folder.standardizedFileURL
        self.indexURL = index
        self.defaults = defaults
        keepAudioDays = max(0, defaults.object(forKey: "keepAudioDays") as? Int ?? 14)
        audioLimitMB = max(0, defaults.object(forKey: "audioLimitMB") as? Int ?? 1000)
    }

    // MARK: - Loading and reconciling

    @ObservationIgnored private var indexRead = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Changes made while a folder scan was running: the scan's view of those entries is stale.
    @ObservationIgnored private var scanning = false
    @ObservationIgnored private var changedDuringScan: Set<String> = []

    /// Read the index (once), then check it against the folder off the main thread: sidecars the
    /// index doesn't know are imported, entries whose sidecar is gone are dropped, and whether each
    /// still has its audio (and how big it is) is taken from the disk. Then the policy runs. Safe to
    /// call again (e.g. when the library is shown) to pick up changes made in Finder. The task can be
    /// awaited; a call while one is running returns that one.
    @discardableResult
    func load() -> Task<Void, Never> {
        if let loadTask { return loadTask }
        let task = Task {
            defer { loadTask = nil }
            if !indexRead {
                let url = indexURL
                let index = await Task.detached(priority: .userInitiated) { Self.readIndex(url) }.value
                indexRead = true
                if let index {
                    // Anything recorded in the moments before the index was read wins over it.
                    let have = Set(items.map(\.id))
                    items += index.items.filter { !have.contains($0.id) }
                    if synthRate == nil { synthRate = index.synthRate }
                }
                sort()
                if saveWanted { scheduleSave() }
            }
            await reconcile()
            isLoaded = true
            enforce()
        }
        loadTask = task
        return task
    }

    private func reconcile() async {
        let known = Dictionary(items.map { ($0.id, $0.audioFile) }, uniquingKeysWith: { a, _ in a })
        let folder = folder
        scanning = true; changedDuringScan = []
        let t0 = Date()
        let scan = await Task.detached(priority: .utility) { Self.scan(folder, known: known) }.value
        scanning = false
        let changed = changedDuringScan
        changedDuringScan = []
        var dropped = 0
        items.removeAll { item in
            guard !changed.contains(item.id) else { return false }
            guard scan.sidecars[item.id] != nil else { dropped += 1; return true }
            return false
        }
        for i in items.indices where !changed.contains(items[i].id) {
            guard let f = scan.sidecars[items[i].id] else { continue }
            if items[i].textBytes != f.textBytes { items[i].textBytes = f.textBytes }
            if items[i].audioFile != f.audioFile { items[i].audioFile = f.audioFile }
            if items[i].audioBytes != f.audioBytes { items[i].audioBytes = f.audioBytes }
        }
        let have = Set(items.map(\.id))
        let imported = scan.imported.filter { !have.contains($0.id) && !changed.contains($0.id) }
        items += imported
        sort()
        if !imported.isEmpty || dropped > 0 || scan.changed { scheduleSave() }
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        llog.info("library: \(self.items.count) books, \(imported.count) imported, \(dropped) dropped, \(scan.cleaned) leftovers cleared (\(ms) ms)")
    }

    // MARK: - Changes

    /// A generation (or voice switch, or re-make) finished: add it, or replace the entry with the
    /// same sidecar name (the same thing made again). Only files in the Audiobooks folder count.
    func record(sidecar: URL, narration n: Narration) {
        guard sidecar.deletingLastPathComponent().standardizedFileURL.path == folder.path else { return }
        let id = sidecar.lastPathComponent
        let fm = FileManager.default
        func size(_ path: String) -> Int64? { (try? fm.attributesOfItem(atPath: path))?[.size] as? Int64 }
        let audio = n.url.standardizedFileURL
        var audioFile: String? = nil, audioBytes: Int64 = 0
        if audio.deletingLastPathComponent().path == folder.path, let b = size(audio.path) {
            audioFile = audio.lastPathComponent; audioBytes = b
        }
        let i = items.firstIndex { $0.id == id }
        let old = i.map { items[$0] }
        let now = Self.stamp(Date())
        let item = LibraryItem(
            id: id, title: n.title, pages: n.info?.pages ?? old?.pages ?? Self.pages(inStem: Self.stem(of: id, voice: n.voice)),
            voice: n.voice, voiceID: n.voiceID ?? old?.voiceID, speed: n.speed ?? old?.speed ?? 1, duration: n.duration,
            created: old?.created ?? n.info?.created.flatMap(Self.date(iso:)).map(Self.stamp) ?? now, lastPlayed: now,
            audioFile: audioFile, audioBytes: audioBytes, textBytes: size(sidecar.path) ?? old?.textBytes ?? 0,
            source: n.info?.source ?? old?.source)
        // Made again in another format: the earlier file was this book's, and nothing points to it now.
        if let was = old?.audioFile, let new = audioFile, was != new { discard([was]) }
        if let i { items.remove(at: i) }
        items.insert(item, at: 0)
        noteChange(id)
        scheduleSave()
        enforce()
    }

    /// The book was opened or started playing.
    func touch(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items.remove(at: i)
        item.lastPlayed = Self.stamp(Date())
        items.insert(item, at: 0)
        scheduleSave()
    }

    /// Delete a book's audio but keep its text, so it stays in the library and can be made again.
    /// Refused for a book that's open or being made.
    @discardableResult
    func removeAudio(_ item: LibraryItem) -> Bool {
        guard !protected.contains(item.id), let i = items.firstIndex(where: { $0.id == item.id }),
              let file = items[i].audioFile else { return false }
        items[i].audioFile = nil
        items[i].audioBytes = 0
        noteChange(item.id)
        discard([file])
        scheduleSave()
        return true
    }

    /// Forget a book altogether: its audio and its text. Refused for a book that's open or being made.
    @discardableResult
    func delete(_ item: LibraryItem) -> Bool {
        guard !protected.contains(item.id), let i = items.firstIndex(where: { $0.id == item.id }) else { return false }
        let gone = items.remove(at: i)
        noteChange(item.id)
        discard([gone.audioFile, gone.id].compactMap { $0 })
        scheduleSave()
        return true
    }

    /// Apply the storage policy. Runs on the main actor so it sees `protected` exactly as it is; the
    /// files themselves are deleted in the background.
    func enforce() {
        guard isLoaded else { return }
        let doomed = doomedIndices(keepDays: keepAudioDays, limitMB: audioLimitMB)
        guard !doomed.isEmpty else { return }
        var files: [String] = [], freed: Int64 = 0
        for i in doomed {
            guard let f = items[i].audioFile else { continue }
            files.append(f); freed += items[i].audioBytes
            items[i].audioFile = nil
            items[i].audioBytes = 0
            noteChange(items[i].id)
        }
        discard(files)
        scheduleSave()
        llog.info("library: removed the audio of \(files.count) books (\(freed / 1_000_000) MB) to save space")
    }

    /// The books whose audio the policy would remove right now under these settings (the current
    /// ones where nil), without removing anything: Settings asks before a change that costs audio.
    func audioRemoved(keepAudioDays days: Int? = nil, audioLimitMB mb: Int? = nil) -> [LibraryItem] {
        doomedIndices(keepDays: days ?? keepAudioDays, limitMB: mb ?? audioLimitMB).sorted().map { items[$0] }
    }

    private func doomedIndices(keepDays: Int, limitMB: Int) -> Set<Int> {
        let now = Date()
        var doomed = Set<Int>()
        var total = audioBytes
        if keepDays > 0 {
            let cutoff = now.addingTimeInterval(-Double(keepDays) * 86400)
            for (i, item) in items.enumerated() where item.hasAudio && item.lastPlayed < cutoff && !protected.contains(item.id) {
                doomed.insert(i); total -= item.audioBytes
            }
        }
        let limit = Int64(limitMB) * 1_000_000
        if limitMB > 0, total > limit {
            // The most recently played book is kept even when it alone is over the limit: it's the one
            // just made or just listened to.
            let newest = items.indices.filter { items[$0].hasAudio }.max { items[$0].lastPlayed < items[$1].lastPlayed }
            let oldestFirst = items.indices
                .filter { items[$0].hasAudio && !doomed.contains($0) && $0 != newest && !protected.contains(items[$0].id) }
                .sorted { items[$0].lastPlayed < items[$1].lastPlayed }
            for i in oldestFirst where total > limit {
                doomed.insert(i); total -= items[i].audioBytes
            }
        }
        return doomed
    }

    func sidecarURL(_ item: LibraryItem) -> URL { folder.appendingPathComponent(item.id) }

    /// Seconds to make this book's audio again, from how fast the last generation went. nil until
    /// one has been measured.
    func estimatedRemakeSeconds(_ item: LibraryItem) -> Double? {
        guard let r = synthRate, r > 0, item.duration > 0 else { return nil }
        return item.duration / r
    }

    /// The entry for a sidecar name, if there is one.
    func item(_ id: String) -> LibraryItem? { items.first { $0.id == id } }

    // MARK: - Deleting files

    /// Files are first renamed out of the way here (one quick rename each, so the decision and the
    /// disk can't disagree: a book made again under the same name a moment later is never the file
    /// that gets deleted), then deleted in the background. A quit in between leaves hidden
    /// `.narrate-trash-` files, cleared at the next load.
    private func discard(_ names: [String]) {
        let fm = FileManager.default
        var doomed: [URL] = []
        for name in names {
            guard let url = inside(name), fm.fileExists(atPath: url.path) else { continue }
            let trash = folder.appendingPathComponent(".narrate-trash-\(UUID().uuidString.prefix(8))-\(name)")
            doomed.append((try? fm.moveItem(at: url, to: trash)) != nil ? trash : url)
        }
        guard !doomed.isEmpty else { return }
        let files = doomed
        Task.detached(priority: .utility) {
            for u in files { try? FileManager.default.removeItem(at: u) }
        }
    }

    /// A file name in the Audiobooks folder; nil for anything that would point outside it.
    private func inside(_ name: String) -> URL? {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        let url = folder.appendingPathComponent(name).standardizedFileURL
        return url.deletingLastPathComponent().path == folder.path ? url : nil
    }

    private func noteChange(_ id: String) { if scanning { changedDuringScan.insert(id) } }

    private func sort() { items.sort { $0.lastPlayed > $1.lastPlayed } }

    // MARK: - The index file

    private struct Index: Codable, Sendable {
        var version = 1
        var synthRate: Double?
        var items: [LibraryItem]
    }

    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var saveWanted = false
    /// Writes happen here, in order, so an older snapshot can never land after a newer one.
    nonisolated private static let writer = DispatchQueue(label: "com.narrate.library.index", qos: .utility)

    /// Saves are coalesced: a burst of changes is written once, half a second after the first.
    private func scheduleSave() {
        guard indexRead else { saveWanted = true; return }      // never overwrite an index not yet read
        guard saveTask == nil else { return }
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            saveTask = nil
            write(sync: false)
        }
    }

    /// Write any pending change now (the app is quitting).
    func flush() {
        guard saveTask != nil else { return }
        saveTask?.cancel(); saveTask = nil
        write(sync: true)
    }

    private func write(sync: Bool) {
        let snapshot = Index(synthRate: synthRate, items: items), url = indexURL
        let work: @Sendable () -> Void = {
            do {
                let e = JSONEncoder()
                e.dateEncodingStrategy = .secondsSince1970
                try e.encode(snapshot).write(to: url, options: .atomic)
            } catch {
                llog.error("library index not saved: \(error.localizedDescription, privacy: .public)")
            }
        }
        if sync { Self.writer.sync(execute: work) } else { Self.writer.async(execute: work) }
    }

    nonisolated private static func readIndex(_ url: URL) -> Index? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        do { return try d.decode(Index.self, from: data) } catch {
            // Only a cache: the sidecars rebuild it (losing just when each was last played).
            llog.error("library index unreadable, rebuilding from the sidecars: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Scanning the folder (off the main thread)

    struct Facts: Sendable { var textBytes: Int64; var audioFile: String?; var audioBytes: Int64 }
    struct Scan: Sendable {
        var sidecars: [String: Facts] = [:]
        var imported: [LibraryItem] = []
        var cleaned = 0
        var changed = false
    }

    nonisolated static let audioExtensions = ["m4a", "mp3", "wav"]

    /// What's on disk: every sidecar's size and audio, the sidecars `known` doesn't have read in
    /// full, and our own leftovers cleared (trash from `discard`, and encoder partials and sidecar
    /// temp files over an hour old, which a crash or force-quit mid-write leaves). Nothing else is
    /// deleted, including audio with no sidecar: it can't be told apart from a file the user put there.
    nonisolated static func scan(_ folder: URL, known: [String: String?], now: Date = Date()) -> Scan {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey, .contentAccessDateKey, .contentModificationDateKey]
        var out = Scan()
        guard let urls = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return out }
        var values: [String: URLResourceValues] = [:]
        values.reserveCapacity(urls.count)
        let hourAgo = now.addingTimeInterval(-3600)
        for u in urls {
            let name = u.lastPathComponent
            let v = (try? u.resourceValues(forKeys: Set(keys))) ?? URLResourceValues()
            let stale = (v.contentModificationDate ?? .distantPast) < hourAgo
            if name.hasPrefix(".narrate-trash-")
                || (stale && isOwnTemporary(name))
                || (stale && name.hasSuffix(".narrate.json.tmp")) {
                if (try? fm.removeItem(at: u)) != nil { out.cleaned += 1 }
                continue
            }
            values[name] = v
        }
        func bytes(_ name: String) -> Int64 { Int64(values[name]?.fileSize ?? 0) }
        /// The audio beside a sidecar: the file it names if that's here, else one with its stem.
        func audio(for id: String, named: String?) -> String? {
            if let named, values[named] != nil { return named }
            let base = String(id.dropLast(".narrate.json".count))
            return audioExtensions.map { "\(base).\($0)" }.first { values[$0] != nil }
        }
        // Hidden sidecars count too (a title that began with a dot, from before such names were
        // fixed); only our own temporary names are skipped.
        for (name, v) in values where name.hasSuffix(".narrate.json") && !isOwnTemporary(name) {
            let textBytes = Int64(v.fileSize ?? 0)
            if let entry = known[name] {
                let a = audio(for: name, named: entry)
                out.sidecars[name] = Facts(textBytes: textBytes, audioFile: a, audioBytes: a.map(bytes) ?? 0)
                continue
            }
            guard var item = importSidecar(folder.appendingPathComponent(name), values: v, now: now) else { continue }
            let a = audio(for: name, named: item.audioFile)
            item.audioFile = a
            item.audioBytes = a.map(bytes) ?? 0
            if let a, let av = values[a] {
                item.lastPlayed = stamp(max(item.lastPlayed, av.contentAccessDate ?? .distantPast, av.contentModificationDate ?? .distantPast))
            }
            out.sidecars[name] = Facts(textBytes: textBytes, audioFile: item.audioFile, audioBytes: item.audioBytes)
            out.imported.append(item)
        }
        out.changed = known.count != out.sidecars.count
            || out.sidecars.contains { id, f in known[id].map { $0 != f.audioFile } ?? true }
        return out
    }

    /// Names Narrate only uses while writing or deleting: never a book.
    nonisolated static func isOwnTemporary(_ name: String) -> Bool {
        name.hasPrefix(".narrate-trash-") || (name.hasPrefix(".") && name.contains(".partial."))
    }

    /// The first fields of a sidecar; the words (nearly all of it) aren't kept.
    private struct SidecarHead: Decodable {
        var path: String?
        var title: String?
        var voice: String?
        var voiceID: String?
        var duration: Double?
        var speed: Double?
        var info: Narration.Info?
    }

    /// An entry for a sidecar made before the library existed (or copied in): created when the
    /// sidecar was, last played when it or its audio was last opened. nil if it isn't a sidecar.
    nonisolated static func importSidecar(_ url: URL, values v: URLResourceValues, now: Date) -> LibraryItem? {
        guard let data = try? Data(contentsOf: url),
              let head = try? JSONDecoder().decode(SidecarHead.self, from: data) else {
            llog.error("library: skipped unreadable sidecar \(url.lastPathComponent, privacy: .public)")
            return nil
        }
        let id = url.lastPathComponent
        let voice = head.voice ?? ""
        let stem = stem(of: id, voice: voice)
        let voiceID = head.voiceID ?? Voice.all.first { voice.hasPrefix($0.name) }?.id
        let last = max(v.contentAccessDate ?? .distantPast, v.contentModificationDate ?? .distantPast)
        return LibraryItem(
            id: id, title: head.title ?? stem, pages: head.info?.pages ?? pages(inStem: stem),
            voice: voice, voiceID: voiceID, speed: head.speed ?? 1, duration: head.duration ?? 0,
            created: stamp(head.info?.created.flatMap(date(iso:)) ?? v.creationDate ?? now),
            lastPlayed: stamp(last == .distantPast ? now : last),
            audioFile: head.path.map { ($0 as NSString).lastPathComponent }, audioBytes: 0,
            textBytes: Int64(v.fileSize ?? data.count), source: head.info?.source)
    }

    // MARK: - Names

    /// "Book (pp. 12–14) – Fenrir.narrate.json" → "Book (pp. 12–14)": the name every voice of this
    /// book shares. Only the last " – Voice" goes, so a title with a dash of its own survives.
    nonisolated static func stem(of id: String, voice: String) -> String {
        var s = id
        for ext in [".narrate.json"] + audioExtensions.map({ "." + $0 }) where s.hasSuffix(ext) {
            s.removeLast(ext.count); break
        }
        if !voice.isEmpty, s.hasSuffix(" – \(voice)") { return String(s.dropLast(" – \(voice)".count)) }
        if let r = s.range(of: " – ", options: .backwards) { return String(s[..<r.lowerBound]) }
        return s
    }

    /// The "(pp. 12–14)" at the end of a stem, without the brackets.
    nonisolated static func pages(inStem stem: String) -> String? {
        guard let r = stem.range(of: #"\((pp?\. [^()]+)\)$"#, options: .regularExpression) else { return nil }
        return String(stem[r].dropFirst().dropLast())
    }

    nonisolated static func date(iso s: String) -> Date? {
        (try? Date(s, strategy: .iso8601))
            ?? (try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    nonisolated static func iso(_ d: Date) -> String { d.formatted(.iso8601) }

    /// A date as the index stores it (seconds since 1970), so an entry reads back exactly equal.
    nonisolated static func stamp(_ d: Date) -> Date { Date(timeIntervalSince1970: d.timeIntervalSince1970) }
}
