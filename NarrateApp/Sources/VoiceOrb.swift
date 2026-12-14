import AppKit
import SwiftUI

/// Every voice as a small living orb: a cloud of colour lit from a core inside it, swirling in its
/// own way. Each voice has its own colours and its own temperament (how fast and which way it turns,
/// how many arms its swirl has, how steady its light is, how it breathes), so a grid of orbs reads
/// like a row of distinct characters. The orb keeps its own rhythm: it doesn't follow the pointer.
/// It brightens while its own voice is speaking, and on the home screen it takes other shapes
/// (`OrbForm`): it opens into a ring that fills as a document is read in, and closes back into an
/// orb with a heartbeat when it's ready to speak.
struct VoiceOrb: View {
    let voice: Voice
    let size: CGFloat
    let active: Bool        // its own sample is playing
    let level: Double       // audio level 0…1 while its sample plays
    /// False holds the orb still on its current frame, and it carries on from that same frame when
    /// it's true again. The player bar's orb only moves while the narration is speaking: a reader
    /// sits paused for hours, and a shader redrawn 60×/s for nobody cost a tenth of a core.
    var animating = true
    /// Frames a second while Narrate is in front. The player's orb is 26pt, where 30 looks the same.
    var frameRate: Double = 60
    /// Its shape: an orb unless the home screen says otherwise. Changed inside an animation, every
    /// part of it glides there.
    var form = OrbForm.orb
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appActive = NSApp.isActive
    @State private var appVisible = NSApp.occlusionState.contains(.visible)
    @State private var heldAt: Double?      // the orb's own time while it's held still
    @State private var lag: Double = 0      // time spent held, so it resumes where it stopped
    @State private var clock = OrbClock()

    var body: some View {
        let p = Palette.of(voice)
        // Full rate while Narrate is in front, a slow idle while it's behind other apps (still alive,
        // but cheap on a laptop), and stopped when none of it is on screen.
        TimelineView(.animation(minimumInterval: appActive ? 1.0 / frameRate : 1.0 / 15,
                                paused: reduceMotion || !appVisible || !animating)) { ctx in
            let t = (heldAt ?? ctx.date.timeIntervalSinceReferenceDate - lag).truncatingRemainder(dividingBy: 3600)
            // Breathing is part of the temperament too: slow and deep for some, quick and shallow for others.
            let breath = reduceMotion ? 0 : sin(t * p.style.breathRate * 2 * .pi + p.style.phase) * p.style.breathDepth
            // How fast the cloud moves, and how fast it streams round the open ring: the clock eases
            // into a new speed and integrates it, so the swirl quickens without ever jumping.
            let flow = clock.tick(at: ctx.date.timeIntervalSinceReferenceDate, running: heldAt == nil,
                                  speed: 1 + (active ? 0.6 : 0) + level * 1.2, stream: form.morph > 0.5 ? 0.55 : 0)
            OrbBody(palette: p, size: size, time: t, flow: flow.time, stream: flow.stream, breath: breath,
                    beat: reduceMotion ? 0.35 : Heartbeat.at(t),
                    energy: active ? 1 : 0, level: level,
                    morph: form.morph, fill: form.fill, seek: form.seek, heart: form.heart)
        }
        .frame(width: size, height: size)
        .animation(.spring(duration: 0.45, bounce: 0.3), value: active)
        .animation(.easeOut(duration: 0.08), value: level)
        .accessibilityHidden(true)
        .onChange(of: animating, initial: true) { _, on in
            let now = Date.now.timeIntervalSinceReferenceDate
            if !on { heldAt = now - lag } else if let held = heldAt { lag = now - held; heldAt = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in appActive = true }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in appActive = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeOcclusionStateNotification)) { _ in
            appVisible = NSApp.occlusionState.contains(.visible)
        }
    }
}

/// The orb's own clock. Time runs faster while its voice speaks, and the cloud streams round the
/// ring while it's open; both rates ease toward their targets and are integrated here, because
/// multiplying a clock by a rate that changes would jump the pattern forward by the whole history.
/// A reference type ticked from the TimelineView: it's bookkeeping, not view state.
final class OrbClock {
    private var last: Double?
    private var speed = 1.0, streamRate = 0.0
    private(set) var time = Double.random(in: 0..<600)
    private(set) var stream = 0.0

    func tick(at now: Double, running: Bool, speed target: Double, stream streamTarget: Double) -> (time: Double, stream: Double) {
        // The same frame may be drawn more than once, or with an earlier date: count each moment once.
        guard let last else { self.last = now; return (time, stream) }
        guard now > last else { return (time, stream) }
        self.last = now
        guard running else { return (time, stream) }
        let dt = min(now - last, 0.1)                     // after a pause, carry on rather than leap
        let ease = 1 - exp(-dt / 0.35)
        speed += (target - speed) * ease
        streamRate += (streamTarget - streamRate) * (1 - exp(-dt / 0.6))
        time = (time + dt * speed).truncatingRemainder(dividingBy: 3600)
        stream = (stream + dt * streamRate).truncatingRemainder(dividingBy: 2 * .pi * 100)
        return (time, stream)
    }
}

/// The shapes the orb takes on the home screen. Every field is 0…1 and animates.
struct OrbForm: Equatable {
    /// 0 the orb, 1 opened into a ring with a gap at the bottom.
    var morph = 0.0
    /// How much of the ring is filled, clockwise from its bottom-left end.
    var fill = 0.0
    /// 1: busy with no way to tell how long; a glow travels the ring instead of filling it.
    var seek = 0.0
    /// How strongly it beats: ready to speak.
    var heart = 0.0

    static let orb = OrbForm()
}

/// A resting heartbeat: a "lub" that rises fast and falls slower, then a softer "dub" just after, about
/// 52 times a minute. Smooth all the way round, so the orb swells rather than twitches.
enum Heartbeat {
    static let period = 1.15

    static func at(_ time: Double) -> Double {
        var x = time.truncatingRemainder(dividingBy: period)
        if x < 0 { x += period }
        func bump(_ at: Double, rise: Double, fall: Double) -> Double {
            let d = x - at, w = d < 0 ? rise : fall
            return exp(-(d * d) / (w * w))
        }
        return min(1, bump(0.12, rise: 0.04, fall: 0.11) + 0.6 * bump(0.37, rise: 0.045, fall: 0.14))
    }
}

/// The orb's body and the glass it sits in, redrawn every frame. Animatable, so speaking, the audio
/// level and every part of its form fade and glide instead of snapping.
private struct OrbBody: View, Animatable {
    let palette: Palette
    let size: CGFloat
    let time: Double
    let flow: Double        // the orb's own clock (see OrbClock)
    let stream: Double
    let breath: Double
    let beat: Double        // where the heartbeat is right now, 0…1
    var energy: Double
    var level: Double
    var morph: Double
    var fill: Double
    var seek: Double
    var heart: Double

    var animatableData: AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>>> {
        get { AnimatablePair(AnimatablePair(energy, level), AnimatablePair(AnimatablePair(morph, fill), AnimatablePair(seek, heart))) }
        set {
            energy = newValue.first.first; level = newValue.first.second
            morph = newValue.second.first.first; fill = newValue.second.first.second
            seek = newValue.second.second.first; heart = newValue.second.second.second
        }
    }

    var body: some View {
        let pulse = beat * heart
        let glass = max(0, 1 - morph * 2.5)         // the glass is gone before the middle opens far
        OrbSurface(palette: palette, size: size, time: time, flow: flow, stream: stream, energy: energy, level: level,
                   beat: pulse, morph: morph, fill: fill, seek: seek)
            .scaleEffect(1 + breath)
            .frame(width: size, height: size)
            .overlay {   // the glass it sits in: a soft highlight top-left and a thin bright rim
                ZStack {
                    Circle().fill(
                        RadialGradient(colors: [.white.opacity(0.16), .white.opacity(0.0)],
                                       center: UnitPoint(x: 0.33, y: 0.24), startRadius: 0, endRadius: size * 0.38))
                    Circle().strokeBorder(   // a catch of light on the top-left edge only, never an outline
                        LinearGradient(colors: [.white.opacity(0.3), .white.opacity(0.0), .white.opacity(0.0)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: max(0.75, size / 140))
                }
                .opacity(glass)
            }
            .clipShape(Circle())
            // Light spilling from inside onto whatever it sits on; each heartbeat pushes it out further.
            .shadow(color: palette.base.opacity(0.28 + 0.27 * energy + 0.3 * pulse),
                    radius: size * (0.16 + 0.14 * energy + 0.12 * pulse), y: size * 0.06 * (1 - morph))
            .scaleEffect((1 + energy * (0.06 + level * 0.06)) * (1 + 0.032 * pulse) * (1 + 0.05 * morph))
    }
}

/// The swirling cloud itself.
private struct OrbSurface: View {
    let palette: Palette
    let size: CGFloat
    let time: Double
    let flow: Double
    let stream: Double
    let energy: Double
    let level: Double
    let beat: Double
    let morph: Double
    let fill: Double
    let seek: Double

    var body: some View {
        if OrbShader.available {
            let s = palette.style
            Rectangle()
                .frame(width: size, height: size)
                .colorEffect(OrbShader.library.voiceOrb(
                    .float2(size, size), .float(time),
                    .color(palette.deep), .color(palette.base), .color(palette.light), .color(palette.cloud),
                    .float4(s.spin, s.twist, s.arms, s.grain),
                    .float4(s.warp, s.pulse, s.glow, s.phase),
                    .float4(s.flicker, s.wander, s.haze, 0),
                    .float4(energy, level, beat, flow),
                    .float4(morph, fill, seek, stream)))
        } else {
            // No compiled shader in the bundle (a build without Metal): a mesh gradient stand-in, and
            // a plain arc for the ring.
            ZStack {
                MeshGradient(width: 3, height: 3, points: [
                    [0, 0], [0.5, 0], [1, 0],
                    [0, 0.5], [Float(0.5 + 0.15 * sin(time * 0.4 + palette.style.phase)), Float(0.45 + 0.15 * cos(time * 0.3))], [1, 0.5],
                    [0, 1], [0.5, 1], [1, 1]],
                    colors: [palette.light, palette.cloud, palette.light,
                             palette.base, palette.cloud, palette.base,
                             palette.deep, palette.base, palette.deep])
                    .saturation(1 + energy * 0.25 + level * 0.3)
                    .brightness(energy * 0.05 + level * 0.12 + beat * 0.08)
                    .clipShape(Circle())
                    .opacity(1 - morph)
                let gap = 0.085
                Circle().trim(from: gap, to: 1 - gap).stroke(palette.deep.opacity(0.35), style: StrokeStyle(lineWidth: size * 0.15, lineCap: .round))
                    .rotationEffect(.degrees(90)).padding(size * 0.1).opacity(morph)
                Circle().trim(from: gap, to: gap + (1 - 2 * gap) * (seek > 0.5 ? 1 : fill))
                    .stroke(palette.base, style: StrokeStyle(lineWidth: size * 0.15, lineCap: .round))
                    .rotationEffect(.degrees(90)).padding(size * 0.1).opacity(morph * (seek > 0.5 ? 0.5 + 0.5 * sin(time * 3) : 1))
            }
            .frame(width: size, height: size)
        }
    }
}

enum OrbShader {
    static let library = ShaderLibrary.default
    /// build.sh compiles NarrateApp/Shaders/*.metal into Contents/Resources/default.metallib.
    static let available = Bundle.main.url(forResource: "default", withExtension: "metallib") != nil
}

/// How a voice's orb behaves: its swirl, its light and its breathing.
struct OrbStyle {
    var spin: Double        // turns per unit time; negative turns the other way
    var twist: Double       // how tightly the swirl winds toward the core
    var arms: Double        // spiral arms
    var grain: Double       // cloud scale: low = big soft billows, high = fine busy texture
    var warp: Double        // how much the cloud folds over itself
    var pulse: Double       // how fast the inner light swells
    var glow: Double        // how bright the core is
    var flicker: Double     // 0 steady … 1 guttering
    var wander: Double      // how far the core roams
    var haze: Double        // 0 crisp cloud … 1 soft even glow
    var breathRate: Double  // breaths per second
    var breathDepth: Double // scale change per breath
    var phase: Double       // so no two orbs move in step
}

/// A colour personality per voice (base tone, lighter tint, near-white cloud, deep shade) plus its temperament.
struct Palette {
    let base: Color, light: Color, cloud: Color, deep: Color
    let style: OrbStyle

    static func of(_ v: Voice) -> Palette { all[v.id] ?? all["af_heart"]! }

    private static func p(_ base: UInt32, _ light: UInt32, _ cloud: UInt32, _ deep: UInt32, _ style: OrbStyle) -> Palette {
        Palette(base: Color(hex: base), light: Color(hex: light), cloud: Color(hex: cloud), deep: Color(hex: deep), style: style)
    }
    private static func s(spin: Double, twist: Double, arms: Double, grain: Double, warp: Double, pulse: Double, glow: Double,
                          flicker: Double = 0.1, wander: Double = 0.08, haze: Double = 0, breath: Double = 0.18,
                          depth: Double = 0.012, phase: Double) -> OrbStyle {
        OrbStyle(spin: spin, twist: twist, arms: arms, grain: grain, warp: warp, pulse: pulse, glow: glow, flicker: flicker,
                 wander: wander, haze: haze, breathRate: breath, breathDepth: depth, phase: phase)
    }

    private static let all: [String: Palette] = [
        // Warm, natural: an easy, unhurried swirl with a steady warm heart.
        "af_heart":    p(0xFF6B8A, 0xFFB3C1, 0xFFF3F5, 0xE63E6D, s(spin: 0.35, twist: 3.0, arms: 2, grain: 1.6, warp: 0.9, pulse: 0.6, glow: 1.0, phase: 0.0)),
        // Bright, expressive: quick, three-armed, sparkling.
        "af_bella":    p(0xE255C7, 0xF7A8E5, 0xFFF0FB, 0xB02A9A, s(spin: 0.75, twist: 4.5, arms: 3, grain: 2.3, warp: 1.3, pulse: 1.3, glow: 1.25, flicker: 0.25, wander: 0.12, breath: 0.3, phase: 0.9)),
        // Soft, intimate: a slow haze with barely any structure.
        "af_nicole":   p(0x9B8CFF, 0xCFC7FF, 0xF6F4FF, 0x6E5BE0, s(spin: 0.16, twist: 2.0, arms: 1, grain: 1.1, warp: 0.6, pulse: 0.35, glow: 0.85, flicker: 0.0, wander: 0.05, haze: 0.45, breath: 0.1, depth: 0.018, phase: 1.8)),
        // Calm British narrator: turns the other way, composed and even.
        "bf_emma":     p(0x3FB8A8, 0xA8E5DC, 0xF0FFFC, 0x1F8C80, s(spin: -0.24, twist: 2.5, arms: 2, grain: 1.4, warp: 0.7, pulse: 0.4, glow: 0.95, flicker: 0.03, wander: 0.05, breath: 0.13, phase: 2.7)),
        // Clear and even: many fine, regular arms; clean light.
        "af_aoede":    p(0x3D9BFF, 0xA9D4FF, 0xFFFFFF, 0x1466E0, s(spin: 0.3, twist: 1.5, arms: 4, grain: 1.8, warp: 0.45, pulse: 0.5, glow: 1.1, flicker: 0.02, wander: 0.04, phase: 3.6)),
        // Crisp, slightly formal: tight five-armed geometry, little wandering.
        "af_kore":     p(0x4FD4A0, 0xB3F0D6, 0xF2FFF8, 0x2AA878, s(spin: -0.4, twist: 1.2, arms: 5, grain: 2.6, warp: 0.35, pulse: 0.7, glow: 1.0, flicker: 0.04, wander: 0.03, breath: 0.2, depth: 0.008, phase: 4.5)),
        // Friendly and light: bouncy, bright, easy-going.
        "af_sarah":    p(0xFFB347, 0xFFD9A0, 0xFFF8EC, 0xF08C1A, s(spin: 0.5, twist: 3.5, arms: 2, grain: 1.7, warp: 1.0, pulse: 0.95, glow: 1.2, flicker: 0.12, wander: 0.11, breath: 0.26, phase: 5.4)),
        // Deep, steady: a heavy, slow vortex with a low glow.
        "am_fenrir":   p(0x4C4CFF, 0x9C9CFF, 0xEDEDFF, 0x2A2AB8, s(spin: 0.2, twist: 4.2, arms: 3, grain: 1.3, warp: 0.8, pulse: 0.3, glow: 0.78, flicker: 0.02, wander: 0.04, breath: 0.09, depth: 0.016, phase: 6.3)),
        // Neutral newsreader: measured and unremarkable on purpose.
        "am_michael":  p(0x5A8FCC, 0xA9C8EA, 0xF0F5FC, 0x365F99, s(spin: -0.3, twist: 2.0, arms: 2, grain: 1.5, warp: 0.6, pulse: 0.5, glow: 0.9, flicker: 0.05, wander: 0.05, phase: 7.2)),
        // Youthful, energetic: fast, restless, all over the place.
        "am_puck":     p(0xA8E63D, 0xD5F59A, 0xF8FFEB, 0x78B317, s(spin: 1.0, twist: 5.0, arms: 4, grain: 2.4, warp: 1.5, pulse: 1.7, glow: 1.3, flicker: 0.35, wander: 0.2, breath: 0.42, depth: 0.016, phase: 8.1)),
        // Measured British: three slow, deliberate arms.
        "bf_isabella": p(0xB060C8, 0xDCB0E8, 0xFBF0FF, 0x7E3A96, s(spin: 0.25, twist: 2.2, arms: 3, grain: 1.6, warp: 0.7, pulse: 0.45, glow: 0.95, flicker: 0.04, wander: 0.06, breath: 0.14, phase: 9.0)),
        // Classic British narrator: a stately counter-swirl.
        "bm_george":   p(0x3A5BA0, 0x9DB4E0, 0xF3EAD3, 0x1F3670, s(spin: -0.22, twist: 3.0, arms: 2, grain: 1.4, warp: 0.8, pulse: 0.4, glow: 0.9, flicker: 0.06, wander: 0.06, breath: 0.12, phase: 9.9)),
        // Storyteller: a fireside glow that flickers and drifts.
        "bm_fable":    p(0xF2953A, 0xFFC98F, 0xFFF5E8, 0xC46A15, s(spin: 0.45, twist: 4.2, arms: 2, grain: 1.9, warp: 1.2, pulse: 0.8, glow: 1.15, flicker: 0.4, wander: 0.12, breath: 0.2, phase: 10.8)),
        // Relaxed baritone: big lazy billows, barely turning.
        "am_echo":     p(0x4B7C8C, 0x98BEC9, 0xEAF4F7, 0x2C5461, s(spin: -0.15, twist: 2.8, arms: 1, grain: 1.1, warp: 0.9, pulse: 0.3, glow: 0.8, flicker: 0.03, wander: 0.07, haze: 0.2, breath: 0.08, depth: 0.016, phase: 11.7)),
        // Gruff, characterful: coarse, churning texture and an uneven light.
        "bm_lewis":    p(0xC4553A, 0xE8A08C, 0xFBEDE8, 0x8E3320, s(spin: 0.55, twist: 3.2, arms: 3, grain: 3.0, warp: 1.6, pulse: 1.0, glow: 1.0, flicker: 0.55, wander: 0.1, breath: 0.22, phase: 12.6)),
        // Low and quiet: the slowest, dimmest, most still.
        "bm_daniel":   p(0x3E4E6E, 0x8C9BB8, 0xE8ECF3, 0x232D45, s(spin: 0.11, twist: 1.8, arms: 2, grain: 1.2, warp: 0.5, pulse: 0.25, glow: 0.65, flicker: 0.0, wander: 0.03, haze: 0.15, breath: 0.07, depth: 0.01, phase: 13.5)),
    ]
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// The picker itself: a 4×4 grid of orbs. Hover to hear a voice, click to choose it.
struct VoicePicker: View {
    @Environment(AppModel.self) private var model
    let selected: String
    let onChoose: (String) -> Void
    let dismiss: () -> Void
    @State private var hovered: String?

    private let columns = Array(repeating: GridItem(.fixed(104), spacing: 8), count: 4)

    var body: some View {
        VStack(spacing: 10) {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Voice.all) { voice in
                    let selected = voice.id == self.selected
                    let playing = model.samplePlayer.playingID == voice.id
                    let loading = model.loadingSampleID == voice.id
                    VStack(spacing: 8) {
                        ZStack {
                            VoiceOrb(voice: voice, size: 72, active: playing,
                                     level: playing ? model.samplePlayer.level : 0)
                            if loading { ProgressView().controlSize(.small) }
                        }
                        .padding(5)
                        .overlay {
                            Circle().strokeBorder(Color.accentColor, lineWidth: 2.5)
                                .opacity(selected ? 1 : 0)
                                .scaleEffect(selected ? 1 : 0.85)
                                .animation(.spring(duration: 0.35, bounce: 0.3), value: selected)
                        }
                        Text(voice.name)
                            .font(.callout).fontWeight(selected ? .semibold : .regular)
                            .foregroundStyle(selected ? .primary : .secondary)
                    }
                    .frame(width: 104)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(hovered == voice.id ? 0.05 : 0), in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(RoundedRectangle(cornerRadius: 14))
                    .onTapGesture {
                        onChoose(voice.id)
                        model.hoverPreview(nil, false)
                        Task { try? await Task.sleep(for: .milliseconds(220)); dismiss() }   // let the ring land first
                    }
                    .onHover { inside in
                        hovered = inside ? voice.id : (hovered == voice.id ? nil : hovered)
                        model.hoverPreview(voice.id, inside)
                    }
                    .accessibilityLabel("\(voice.name), \(voice.accent == "US" ? "American" : "British"), \(voice.note)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }

            let shown = Voice.named(hovered ?? selected)
            HStack(spacing: 6) {
                Text(shown.name).fontWeight(.semibold)
                Text("·").foregroundStyle(.tertiary)
                Text(shown.accent == "US" ? "American" : "British").foregroundStyle(.secondary)
                GradeBadge(grade: shown.grade)
                Text("·").foregroundStyle(.tertiary)
                Text(shown.note).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Text(hovered == nil ? "Hover to listen" : "Click to choose").font(.caption).foregroundStyle(.tertiary)
            }
            .font(.callout)
            .padding(.horizontal, 6)
            .animation(.easeOut(duration: 0.15), value: shown.id)
        }
        .padding(14)
        .onDisappear { model.hoverPreview(nil, false) }
    }
}
