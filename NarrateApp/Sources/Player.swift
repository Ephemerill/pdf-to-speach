import AVFoundation
import Foundation
import Observation

/// Plays a `Timeline`: chunk audio files queued back to back, starting as soon as the first one
/// exists. Seeking into a chunk that isn't synthesized yet parks the player ("waiting") and asks
/// the engine for that chunk via `onNeedChunk`. Rates above 2× work because this is AVPlayer
/// with a time-domain pitch algorithm, not AVAudioPlayer.
@Observable @MainActor
final class Player {
    private(set) var isPlaying = false
    private(set) var isWaiting = false          // wants to play but the next chunk isn't ready yet
    private(set) var currentChunk = 0
    /// Seconds into `currentChunk`. The position is kept chunk-relative on purpose: while a book is
    /// still being generated the chunk offsets shift as the duration estimate improves, and an
    /// absolute time would drift onto different words (visibly so when paused).
    private(set) var within: Double = 0
    var currentTime: Double {
        guard let t = timeline, t.offsets.indices.contains(currentChunk) else { return 0 }
        return t.offsets[currentChunk] + within
    }
    var duration: Double { timeline?.duration ?? 0 }
    /// Playback speed, remembered between launches: 0.25× to 10× (past that speech can't be followed).
    /// Beyond what's been generated it simply waits for the next part.
    var rate: Float = {
        let r = UserDefaults.standard.float(forKey: "playbackRate")
        return r > 0 ? min(Speed.typedRange.upperBound, max(Speed.typedRange.lowerBound, r)) : 1
    }() {
        didSet {
            guard rate != oldValue else { return }
            scheduleRateChange()
        }
    }

    /// Every change of AVPlayer's rate restarts its time-stretching, which costs a moment of audio.
    /// Dragging the speed slider sends dozens of changes a second, and applying each one made the
    /// voice stall for as long as the drag lasted. So changes are applied at most every 0.2 s (the
    /// last one always lands): the voice keeps talking and audibly follows the slider.
    private var lastRateApplied = Date.distantPast
    private var rateChangePending = false

    private func scheduleRateChange() {
        let since = Date().timeIntervalSince(lastRateApplied)
        if since >= 0.2 { applyRate(); return }
        guard !rateChangePending else { return }
        rateChangePending = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.2 - since))
            rateChangePending = false
            applyRate()
        }
    }

    private func applyRate() {
        lastRateApplied = Date()
        UserDefaults.standard.set(rate, forKey: "playbackRate")
        if isPlaying, !isWaiting, queue.rate != rate { queue.rate = rate }
    }

    /// The app hooks this up to `prioritize` on the engine.
    var onNeedChunk: ((Int) -> Void)?
    /// Called on every clock tick (30×/s) — a pending voice switch watches for its moment here.
    var onTick: (() -> Void)?

    private(set) var timeline: Timeline?
    private let queue = AVQueuePlayer()
    private var timeObserver: Any?
    private var itemObserver: NSKeyValueObservation?
    private var itemChunk: [ObjectIdentifier: Int] = [:]
    private var queuedThrough = -1               // highest chunk index currently in the queue
    /// Parked on a chunk still being made. `word` (within the chunk), when set, wins over `within`:
    /// the time was only an estimate, the word is what was asked for.
    private var pendingSeek: (chunk: Int, within: Double, word: Int?)?

    init() {
        queue.actionAtItemEnd = .advance
        queue.automaticallyWaitsToMinimizeStalling = false
        // For testing the app while other audio plays (set with `defaults write <bundle id> testingMuted -bool YES`).
        queue.isMuted = UserDefaults.standard.bool(forKey: "testingMuted")
        timeObserver = queue.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        itemObserver = queue.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.itemChanged() }
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] n in
            Task { @MainActor in self?.itemEnded(n.object as? AVPlayerItem) }
        }
    }

    // MARK: - Loading

    func load(_ t: Timeline) {
        stop()
        timeline = t
        currentChunk = 0
        within = 0
    }

    func stop() {
        queue.pause()
        queue.removeAllItems()
        itemChunk.removeAll()
        queuedThrough = -1
        pendingSeek = nil
        isPlaying = false; isWaiting = false
        timeline = nil
        within = 0; currentChunk = 0
    }

    /// Called when chunk `index` has been synthesized.
    func chunkArrived(_ index: Int) {
        guard let t = timeline else { return }
        if let seek = pendingSeek, seek.chunk == index {
            pendingSeek = nil
            var within = seek.within
            if let w = seek.word, t.chunks[index].words.indices.contains(w) {
                within = t.chunks[index].words[w].start
                if currentChunk == index { self.within = within }
            }
            enqueue(from: index, seekWithin: within)
            if isWaiting { isWaiting = false; if isPlaying { queue.rate = rate } }
            return
        }
        // Extend the queue if this is the next contiguous chunk after what's queued.
        if index == queuedThrough + 1, t.chunks.indices.contains(index) {
            topUp()
            if isWaiting { isWaiting = false; if isPlaying { queue.rate = rate } }
        }
    }

    // MARK: - Transport

    func play() {
        guard let t = timeline, !t.chunks.isEmpty else { return }
        isPlaying = true
        if queue.items().isEmpty {
            // Nothing queued: either fresh, or we drained. Start from the current chunk if it's ready.
            let start = pendingSeek?.chunk ?? currentChunk
            if t.chunks[start].isReady, pendingSeek == nil {
                enqueue(from: start, seekWithin: 0)
            } else {
                isWaiting = true
                onNeedChunk?(start)
                return
            }
        }
        isWaiting = false
        queue.rate = rate
    }

    func pause() {
        queue.pause()
        isPlaying = false
        isWaiting = false
        tick()
    }

    func toggle() { isPlaying ? pause() : play() }

    func seek(to time: Double) {
        guard let t = timeline else { return }
        let (k, within) = t.locate(max(0, min(time, max(0, t.duration - 0.05))))
        currentChunk = k
        self.within = within
        if t.chunks[k].isReady {
            pendingSeek = nil
            if let item = queue.currentItem, itemChunk[ObjectIdentifier(item)] == k {
                item.seek(to: CMTime(seconds: within, preferredTimescale: 1000), completionHandler: nil)
            } else {
                enqueue(from: k, seekWithin: within)
            }
            if isPlaying { isWaiting = false; queue.rate = rate }
        } else {
            // Park here; the engine is asked to synthesize this chunk next.
            queue.pause()
            queue.removeAllItems(); itemChunk.removeAll(); queuedThrough = -1
            currentChunk = k
            pendingSeek = (k, within, nil)
            isWaiting = isPlaying
            onNeedChunk?(k)
        }
    }

    /// Seeks to a word (by its position in reading order). Where the word's audio isn't made yet,
    /// playback starts on that word once it is, not at the estimated time.
    func seek(toWord g: Int) {
        guard let t = timeline else { return }
        let starts = t.wordStarts()
        guard starts.indices.contains(g) else { return }
        seek(to: starts[g])
        let (k, offset) = t.locate(word: g)
        if let p = pendingSeek, p.chunk == k { pendingSeek = (k, p.within, offset) }
    }

    func skip(by delta: Double) { seek(to: currentTime + delta) }

    /// The timeline's chunks were swapped for another voice's: drop the queued audio and carry on
    /// from `time` in the new chunks, playing or paused as before.
    func reload(at time: Double) {
        queue.pause()
        queue.removeAllItems(); itemChunk.removeAll(); queuedThrough = -1
        pendingSeek = nil
        isWaiting = false
        seek(to: time)
        if isPlaying, !isWaiting { queue.rate = rate }
    }

    // MARK: - Queue plumbing

    private func makeItem(_ url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .timeDomain     // speech-friendly, allows rates well past 2×
        return item
    }

    /// How many chunks AVQueuePlayer holds at once: the one playing plus a couple ready to follow,
    /// enough for gapless playback. Never more — every AVPlayerItem brings its own dispatch queues
    /// and decoder state, and queueing a whole book (thousands of items) exhausted the process's
    /// dispatch threads and deadlocked the app on the next seek.
    static let queueWindow = 3

    private func append(chunk i: Int) {
        guard let url = timeline?.chunks[i].url else { return }
        let item = makeItem(url)
        itemChunk[ObjectIdentifier(item)] = i
        queue.insert(item, after: nil)
        queuedThrough = i
    }

    /// Queue the chunks that follow what's queued, as far as they're synthesized, up to the window.
    private func topUp() {
        guard let t = timeline else { return }
        var count = queue.items().count
        while count < Self.queueWindow, queuedThrough + 1 < t.chunks.count, t.chunks[queuedThrough + 1].isReady {
            append(chunk: queuedThrough + 1)
            count += 1
        }
    }

    private func enqueue(from k: Int, seekWithin: Double) {
        guard let t = timeline, t.chunks.indices.contains(k) else { return }
        queue.pause()
        queue.removeAllItems(); itemChunk.removeAll(); queuedThrough = k - 1
        topUp()
        currentChunk = k
        within = seekWithin
        if seekWithin > 0, let item = queue.currentItem {
            item.seek(to: CMTime(seconds: seekWithin, preferredTimescale: 1000), completionHandler: nil)
        }
        if isPlaying, !isWaiting { queue.rate = rate }
    }

    private func itemChanged() {
        guard let item = queue.currentItem, let k = itemChunk[ObjectIdentifier(item)] else { return }
        currentChunk = k
        topUp()             // one chunk finished: queue the next to keep the window full
    }

    private func itemEnded(_ item: AVPlayerItem?) {
        guard let item, let k = itemChunk[ObjectIdentifier(item)], let t = timeline else { return }
        itemChunk[ObjectIdentifier(item)] = nil
        // AVQueuePlayer advances by itself when a next item is queued. Only act when it ran dry.
        guard queue.currentItem == nil || queue.currentItem === item else { return }
        let next = k + 1
        if next >= t.chunks.count {
            isPlaying = false; isWaiting = false
            currentChunk = k
            within = t.estimatedDuration(of: t.chunks[k])
        } else if t.chunks[next].isReady {
            enqueue(from: next, seekWithin: 0)
        } else {
            currentChunk = next
            within = 0
            isWaiting = true
            onNeedChunk?(next)
        }
    }

    private func tick() {
        guard let t = timeline else { return }
        if pendingSeek == nil,      // parked on a seek: keep showing its target
           let item = queue.currentItem, let k = itemChunk[ObjectIdentifier(item)], t.offsets.indices.contains(k) {
            let secs = item.currentTime().seconds
            if secs.isFinite { currentChunk = k; within = secs }
        }
        onTick?()
    }
}

/// Plays voice samples; independent of the main player so previews never interrupt reading.
@Observable @MainActor
final class SamplePlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var playingID: String?
    /// Loudness of what's playing, 0…1, so the voice orbs can move with the speech.
    private(set) var level: Double = 0
    private var audio: AVAudioPlayer?
    private var meter: Timer?

    /// Samples are rendered once at 1× and time-stretched here, so previews are instant at any speed.
    func play(url: URL, id: String, rate: Double = 1) throws {
        audio?.stop()
        let p = try AVAudioPlayer(contentsOf: url)
        p.delegate = self
        p.enableRate = true
        p.rate = Float(min(2, max(0.5, rate)))
        p.isMeteringEnabled = true
        p.play()
        audio = p
        playingID = id
        meter?.invalidate()
        meter = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
    }

    private func sample() {
        guard let a = audio, a.isPlaying else { level = 0; return }
        a.updateMeters()
        // -40 dB → 0, 0 dB → 1, with a little ease so quiet consonants still register.
        let db = Double(a.averagePower(forChannel: 0))
        level = pow(max(0, min(1, (db + 40) / 40)), 0.7)
    }

    func stop() {
        audio?.stop(); audio = nil
        meter?.invalidate(); meter = nil
        playingID = nil
        level = 0
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}
