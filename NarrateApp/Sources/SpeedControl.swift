import AppKit
import SwiftUI

/// Playback speed: the player's "1.5×" button opens a small popover with a 1–3× slider that clicks
/// into place every 0.5×. Clicking the big number there turns it into a field where any speed from
/// 0.25× to 10× can be typed (faster than that can't be understood).
enum Speed {
    static let sliderRange: ClosedRange<Float> = 1...3
    static let snaps: [Float] = [1, 1.5, 2, 2.5, 3]
    static let typedRange: ClosedRange<Float> = 0.25...10

    /// 1 → "1×", 1.5 → "1.5×", 1.25 → "1.25×", 40 → "40×".
    static func label(_ r: Float) -> String { number(r) + "×" }

    static func number(_ r: Float) -> String {
        var s = String(format: "%.2f", r)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    /// "2.5", "2.5x", "2,5 ×", " 8 " → the number, clamped to what can be played. nil if it isn't one.
    static func parse(_ text: String) -> Float? {
        let t = text.lowercased().replacingOccurrences(of: ",", with: ".")
            .trimmingCharacters(in: CharacterSet(charactersIn: "x× ").union(.whitespaces))
        guard let v = Float(t), v.isFinite, v > 0 else { return nil }
        return min(typedRange.upperBound, max(typedRange.lowerBound, (v * 100).rounded() / 100))
    }
}

/// The button in the player bar.
struct SpeedButton: View {
    @Environment(AppModel.self) private var model
    @State private var show = false
    @State private var hovering = false

    var body: some View {
        let rate = model.player.rate
        Button { show.toggle() } label: {
            HStack(spacing: 4) {
                Text(Speed.label(rate))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(rate)))
                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(show ? 180 : 0))
            }
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Color.primary.opacity(show ? 0.1 : hovering ? 0.06 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .animation(.spring(duration: 0.3, bounce: 0.2), value: show)
        .animation(.snappy(duration: 0.25), value: rate)
        .help("Playback speed")
        .accessibilityLabel("Playback speed \(Speed.label(rate))")
        .popover(isPresented: $show, arrowEdge: .top) {
            SpeedPopover(rate: Binding(get: { model.player.rate }, set: { model.player.rate = $0 }))
        }
    }
}

struct SpeedPopover: View {
    @Binding var rate: Float
    @State private var editing = false
    @State private var text = ""
    @State private var shakes = 0
    @State private var hoveringNumber = false
    @FocusState private var fieldFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var offScale: Bool { !Speed.sliderRange.contains(rate) }

    var body: some View {
        VStack(spacing: 14) {
            header
                .frame(height: 46)
            SnapSlider(value: $rate)
                .opacity(editing ? 0.45 : 1)
                .allowsHitTesting(!editing)
            Text(hint)
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .id(hint)
                .transition(.opacity)
        }
        .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 14)
        .frame(width: 300)
        .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.18), value: editing)
        .animation(.easeOut(duration: 0.2), value: hint)
    }

    private var hint: String {
        if editing { return "Any speed from 0.25× to 10× · Return to set, Esc to cancel" }
        if offScale { return "A typed-in speed · drag the slider to come back to 1–3×" }
        return "Click the number to type any speed, up to 10×"
    }

    @ViewBuilder private var header: some View {
        ZStack {
            if editing {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    TextField("Speed", text: $text)
                        .textFieldStyle(.plain)
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .multilineTextAlignment(.center)
                        .frame(width: 120)
                        .focused($fieldFocused)
                        .onSubmit(commit)
                        .onExitCommand(perform: cancel)
                        .onChange(of: fieldFocused) { _, focused in if !focused, editing { commit() } }
                    Text("×").font(.system(size: 24, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10).padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1.5))
                .modifier(Shake(amount: CGFloat(shakes)))
                .transition(.asymmetric(insertion: .scale(scale: 0.85).combined(with: .opacity),
                                        removal: .scale(scale: 1.08).combined(with: .opacity)))
            } else {
                Button(action: beginEditing) {
                    Text(Speed.label(rate))
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(rate)))
                        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: rate)
                        .padding(.horizontal, 12).padding(.vertical, 2)
                        .background(Color.primary.opacity(hoveringNumber ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .onHover { hoveringNumber = $0 }
                .pointerStyle(.horizontalText)
                .animation(.easeOut(duration: 0.12), value: hoveringNumber)
                .help("Type a speed")
                .transition(.asymmetric(insertion: .scale(scale: 1.08).combined(with: .opacity),
                                        removal: .scale(scale: 0.85).combined(with: .opacity)))
            }
        }
    }

    private func beginEditing() {
        hoveringNumber = false
        text = Speed.number(rate)
        editing = true
        // Focus once the field exists, then select what's there so typing replaces it.
        DispatchQueue.main.async {
            fieldFocused = true
            DispatchQueue.main.async { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
        }
    }

    private func commit() {
        guard editing else { return }
        guard let v = Speed.parse(text) else {
            withAnimation(.linear(duration: 0.4)) { shakes += 1 }
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            fieldFocused = true
            return
        }
        withAnimation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.25)) { rate = v }
        editing = false
    }

    private func cancel() { editing = false }
}

/// A 1–3× track whose half-steps pull the thumb in (with a trackpad tick) when it comes close, so
/// 1.5× or 2× is easy to land on; between them it moves in 0.05× steps.
struct SnapSlider: View {
    @Binding var value: Float
    @State private var dragging = false
    @State private var lastSnap: Float? = nil
    @State private var hoveringTrack = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let inset: CGFloat = 11          // half the thumb, so it never hangs off the ends
    private let snapPull: Float = 0.07        // how close (in ×) before a half-step takes the thumb

    private var range: ClosedRange<Float> { Speed.sliderRange }
    private var clamped: Float { min(range.upperBound, max(range.lowerBound, value)) }
    private var offScale: Bool { !range.contains(value) }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let usable = geo.size.width - inset * 2
                let x = position(clamped, usable)
                let mid = geo.size.height / 2
                ZStack(alignment: .topLeading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                        .frame(width: geo.size.width - inset * 2 + 6, height: 6)
                        .position(x: geo.size.width / 2, y: mid)
                    Capsule().fill(Color.accentColor.gradient)
                        .frame(width: max(6, x - inset + 3), height: 6)
                        .position(x: inset - 3 + max(6, x - inset + 3) / 2, y: mid)
                    ForEach(Speed.snaps, id: \.self) { s in
                        let on = !offScale && abs(value - s) < 0.001
                        Circle()
                            .fill(s <= clamped ? Color.white.opacity(0.9) : Color.primary.opacity(0.35))
                            .frame(width: 4, height: 4)
                            .scaleEffect(on ? 0 : 1)
                            .position(x: position(s, usable), y: mid)
                    }
                    thumb
                        .position(x: x, y: mid)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            let first = !dragging
                            dragging = true
                            let v = snapped(raw(g.location.x, usable))
                            // A click lands with a spring; a drag follows the pointer tightly.
                            let anim: Animation? = reduceMotion ? nil
                                : first ? .spring(duration: 0.35, bounce: 0.3) : .interactiveSpring(response: 0.16, dampingFraction: 0.82)
                            withAnimation(anim) { value = v }
                        }
                        .onEnded { _ in
                            withAnimation(.spring(duration: 0.3, bounce: 0.35)) { dragging = false }
                            lastSnap = nil
                        }
                )
                .onHover { hoveringTrack = $0 }
            }
            .frame(height: 26)

            GeometryReader { geo in
                let usable = geo.size.width - inset * 2
                ForEach(Speed.snaps, id: \.self) { s in
                    let on = !offScale && abs(value - s) < 0.001
                    Button {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                        withAnimation(reduceMotion ? nil : .spring(duration: 0.4, bounce: 0.3)) { value = s }
                    } label: {
                        Text(Speed.label(s))
                            .font(.system(size: 11, weight: on ? .bold : .medium))
                            .foregroundStyle(on ? Color.accentColor : Color.secondary)
                            .scaleEffect(on ? 1.12 : 1)
                            .fixedSize()
                            .padding(.horizontal, 4).padding(.vertical, 2)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .position(x: position(s, usable), y: geo.size.height / 2)
                }
            }
            .frame(height: 18)
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(clamped) }, set: { value = Float($0) }), in: 1...3, step: 0.05) {
                Text("Playback speed")
            }
        }
    }

    private var thumb: some View {
        let size: CGFloat = dragging ? 24 : hoveringTrack ? 21 : 20
        return ZStack {
            Circle().fill(offScale ? Color(nsColor: .windowBackgroundColor) : .white)
            Circle().strokeBorder(offScale ? Color.accentColor : Color.black.opacity(0.08),
                                  style: StrokeStyle(lineWidth: offScale ? 2 : 0.5, dash: offScale ? [3, 2.5] : []))
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(dragging ? 0.28 : 0.18), radius: dragging ? 5 : 2.5, y: dragging ? 2 : 1)
        .animation(.spring(duration: 0.25, bounce: 0.4), value: dragging)
        .animation(.easeOut(duration: 0.15), value: hoveringTrack)
    }

    private func position(_ v: Float, _ usable: CGFloat) -> CGFloat {
        inset + CGFloat((v - range.lowerBound) / (range.upperBound - range.lowerBound)) * usable
    }

    private func raw(_ x: CGFloat, _ usable: CGFloat) -> Float {
        let f = Float(min(1, max(0, (x - inset) / max(1, usable))))
        return range.lowerBound + f * (range.upperBound - range.lowerBound)
    }

    /// Pulled onto the nearest half-step when close to it (a tick on the trackpad as it catches),
    /// otherwise rounded to 0.05×.
    private func snapped(_ r: Float) -> Float {
        let nearest = (r * 2).rounded() / 2
        if abs(r - nearest) <= snapPull {
            if lastSnap != nearest {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                lastSnap = nearest
            }
            return nearest
        }
        lastSnap = nil
        return (r * 20).rounded() / 20
    }
}

/// Side-to-side wobble for a speed that couldn't be read.
private struct Shake: GeometryEffect {
    var amount: CGFloat
    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 7 * sin(amount * .pi * 4), y: 0))
    }
}
