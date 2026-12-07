import AppKit
import SwiftUI

/// Speed reading: the book one word at a time, in step with the narration. Every word is placed so
/// its focus letter (a little left of its middle, where the eye naturally lands) sits on the same
/// spot, marked in red between two ticks. The eye never has to move, so reading keeps up with the
/// voice at speeds where following lines of text would fall apart.
struct SpeedReadView: View {
    @Environment(AppModel.self) private var model
    let timeline: Timeline
    @State private var words = WordIndex()

    /// Where the focus letter sits across the width: a touch left of centre, so the average word
    /// (whose focus letter is about a third of the way in) looks centred.
    private static let focusX: CGFloat = 0.46
    private static let size: CGFloat = 60
    static let font: NSFont = {
        let base = NSFont.systemFont(ofSize: size)
        return NSFont(descriptor: base.fontDescriptor.withDesign(.serif) ?? base.fontDescriptor, size: size) ?? base
    }()

    var body: some View {
        let word = words.word(at: model.player.currentTime, in: timeline)
        GeometryReader { geo in
            let x = (geo.size.width * Self.focusX).rounded()
            let midY = (geo.size.height - PlayerBar.height) / 2
            ZStack(alignment: .topLeading) {
                guides(width: geo.size.width, x: x, midY: midY)
                if let word {
                    let parts = Self.split(word)
                    let lead = Self.width(parts.before) + Self.width(parts.focus) / 2
                    (Text(parts.before) + Text(parts.focus).foregroundColor(Color(nsColor: .systemRed)) + Text(parts.after))
                        .font(Font(Self.font))
                        .foregroundStyle(.primary)
                        .fixedSize()
                        .offset(x: x - lead, y: midY - Self.lineHeight / 2)
                        .accessibilityLabel(word)
                }
            }
        }
        .background(.background)
        .contentShape(Rectangle())
        .onTapGesture { model.player.toggle() }
        .overlay(alignment: .bottomTrailing) {
            if let wpm = words.wordsPerMinute(timeline, rate: model.player.rate) {
                Text("\(wpm) wpm")
                    .font(.callout.italic()).monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, 28).padding(.bottom, PlayerBar.height + 40)
                    .help("Reading speed at \(Speed.label(model.player.rate))")
            }
        }
    }

    /// Two rules across the view with a short tick at the focus letter, above and below the word.
    private func guides(width: CGFloat, x: CGFloat, midY: CGFloat) -> some View {
        Canvas { ctx, _ in
            let gap = Self.size * 1.15, tick = Self.size * 0.32
            var rules = Path()
            for y in [midY - gap, midY + gap] { rules.move(to: CGPoint(x: 0, y: y)); rules.addLine(to: CGPoint(x: width, y: y)) }
            ctx.stroke(rules, with: .color(.primary.opacity(0.14)), lineWidth: 1.5)
            var ticks = Path()
            ticks.move(to: CGPoint(x: x, y: midY - gap)); ticks.addLine(to: CGPoint(x: x, y: midY - gap + tick))
            ticks.move(to: CGPoint(x: x, y: midY + gap)); ticks.addLine(to: CGPoint(x: x, y: midY + gap - tick))
            ctx.stroke(ticks, with: .color(.primary.opacity(0.3)), lineWidth: 1.5)
        }
        .allowsHitTesting(false)
    }

    /// The height SwiftUI gives one line of the font, to centre the word between the rules.
    private static let lineHeight: CGFloat = ceil(font.ascender - font.descender + font.leading)

    private static func width(_ s: String) -> CGFloat {
        s.isEmpty ? 0 : (s as NSString).size(withAttributes: [.font: font]).width
    }

    /// The word around its focus letter. Leading quotes or brackets don't count towards where the
    /// focus falls: it's chosen among the letters, at the usual spot for a word of that length.
    static func split(_ word: String) -> (before: String, focus: String, after: String) {
        let chars = Array(word)
        guard !chars.isEmpty else { return ("", "", "") }
        let lead = chars.prefix { !$0.isLetter && !$0.isNumber }.count
        let core = chars[lead...].reversed().drop { !$0.isLetter && !$0.isNumber }.count
        let n = max(1, core)
        let pick = n <= 1 ? 0 : n <= 5 ? 1 : n <= 9 ? 2 : n <= 13 ? 3 : 4
        let i = min(chars.count - 1, lead + pick)
        return (String(chars[..<i]), String(chars[i]), String(chars[(i + 1)...]))
    }
}

/// The words in reading order with their start times, rebuilt only when the timeline changes
/// (new timings arrive as chunks are generated); finding the word for a moment is a binary search.
@MainActor
final class WordIndex {
    private var key: (UUID, Int)?
    private var words: [String] = []
    private var starts: [Double] = []

    private func sync(_ t: Timeline) {
        guard key?.0 != t.id || key?.1 != t.version else { return }
        key = (t.id, t.version)
        words = t.paragraphs.flatMap { $0 }
        starts = t.wordStarts()
    }

    func word(at time: Double, in t: Timeline) -> String? {
        sync(t)
        guard !words.isEmpty else { return nil }
        var lo = 0, hi = min(words.count, starts.count) - 1, ans = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= time { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return words[ans]
    }

    /// Words a minute at the playback speed, from the narration's own pace.
    func wordsPerMinute(_ t: Timeline, rate: Float) -> Int? {
        sync(t)
        guard t.duration > 1, !words.isEmpty else { return nil }
        return Int((Double(words.count) / t.duration * 60 * Double(rate) / 10).rounded()) * 10
    }
}
