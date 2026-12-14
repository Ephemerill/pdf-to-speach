#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// A voice orb: a sphere of coloured cloud lit from a core inside it, swirling like a slow vortex.
// Every voice passes its own motion personality (see `OrbStyle` in VoiceOrb.swift):
//   motion = (spin, twist, arms, grain)    spin < 0 turns the other way
//   body   = (warp, pulse, glow, phase)
//   temper = (flicker, wander, haze, unused)  its habits: how unsteady the light is, how far the
//            core roams, how soft the cloud is
//   live   = (energy 0…1 while its sample plays, audio level 0…1, heartbeat 0…1, flow)
//            flow is the orb's own clock, run on the CPU: it runs faster while the voice speaks and
//            the speed changes smoothly, so the swirl speeds up without ever jumping
//   shape  = (morph, fill, seek, stream)
//            stream is how far the cloud has streamed round the open ring (also a CPU clock)
//            morph 0 is the orb; 1 is the same cloud opened out into a ring with a gap at the
//            bottom, which fills clockwise from the bottom-left as a document is read (`fill`);
//            `seek` 1 is "busy, no idea how long": a glow travelling the ring instead.
// Nothing here follows the pointer: the orb keeps its own rhythm.

static float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static float vnoise(float2 p) {
    float2 i = floor(p), f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = hash21(i), b = hash21(i + float2(1, 0)), c = hash21(i + float2(0, 1)), d = hash21(i + float2(1, 1));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static float fbm(float2 p) {
    float v = 0.0, a = 0.5;
    const float2x2 m = float2x2(1.6, 1.2, -1.2, 1.6);
    for (int i = 0; i < 4; i++) { v += a * vnoise(p); p = m * p; a *= 0.5; }
    return v;
}

static float2 rotate(float2 p, float a) {
    float s = sin(a), c = cos(a);
    return float2(c * p.x - s * p.y, s * p.x + c * p.y);
}

struct Cloud { half3 col; float density; float ridge; };

// The coloured cloud at `p`, its swirl turned by `swirl` and moved on by `t`.
static Cloud cloudAt(float2 p, float r, float swirl, float t, half4 deep, half4 base, half4 light, half4 cloud,
                     float spin, float twist, float arms, float grain, float warp, float haze, float phase) {
    float2 q = rotate(p, swirl);
    // Domain-warped cloud: noise pushes noise around, which reads as liquid rather than texture.
    float2 drift = float2(t * 0.07, -t * 0.05);
    float n1 = fbm(q * grain + drift);
    float n2 = fbm(q * grain * 1.7 + warp * 2.2 * float2(n1, n1 * 0.7) - drift * 1.3 + phase);
    float clouds = mix(mix(n1, n2, 0.65), 0.5, haze);      // haze softens the cloud toward an even glow

    // Spiral arms: bands of light that follow the swirl out from the centre. They fade out at the
    // very middle, where every arm would otherwise pinch into one point.
    float angle = atan2(q.y, q.x);
    float bands = 0.5 + 0.5 * sin(angle * arms + r * twist * 2.4 - t * spin * 1.4 + clouds * 3.0 * warp);
    bands = mix(0.5, bands, smoothstep(0.05, 0.45, r));

    // Wisps: thin bright filaments where the folded noise crosses its midline.
    float ridge = pow(1.0 - abs(2.0 * n2 - 1.0), 6.0 - haze * 3.0);

    // Spread the cloud over the whole range so there are deep voids as well as bright billows.
    float density = smoothstep(0.22, 0.86, clouds * 0.78 + bands * 0.32 - 0.02);

    // Palette ramp deep → base → light, cloud only in the wisps.
    half3 col = mix(deep.rgb * 0.55h, deep.rgb, half(smoothstep(0.0, 0.3, density)));
    col = mix(col, base.rgb, half(smoothstep(0.25, 0.6, density)));
    col = mix(col, light.rgb, half(smoothstep(0.62, 0.95, density)));
    col = mix(col, cloud.rgb, half(ridge * 0.55 * (0.4 + density)));
    return Cloud{col, density, ridge};
}

[[ stitchable ]] half4 voiceOrb(float2 position, half4 currentColor, float2 size, float time,
                                half4 deep, half4 base, half4 light, half4 cloud,
                                float4 motion, float4 body, float4 temper, float4 live, float4 shape) {
    float radius = min(size.x, size.y) * 0.5;
    float2 p = (position - size * 0.5) / radius;            // -1…1, y down
    float r = length(p);
    if (r > 1.0) { return half4(0); }

    float energy = live.x, level = live.y, beat = live.z;
    float spin = motion.x, twist = motion.y, arms = motion.z, grain = motion.w;
    float warp = body.x, pulse = body.y, glow = body.z, phase = body.w;
    float flicker = temper.x, wander = temper.y, haze = temper.z;
    float morph = clamp(shape.x, 0.0, 1.0), fill = clamp(shape.y, 0.0, 1.0), seek = clamp(shape.z, 0.0, 1.0);
    float stream = shape.w;
    float t = live.w + phase * 10.0;

    // ---- Shape. The middle opens first, like an iris, then the ring parts at the bottom; closing
    // runs the other way round, so the two ends meet before the hole fills in.
    float hollow = smoothstep(0.0, 0.7, morph);
    float part = smoothstep(0.3, 1.0, morph);
    float ro = 1.0 - 0.05 * hollow;
    float ri = 0.75 * hollow;
    float rc = 0.5 * (ro + ri);
    // An open ring is never a perfect machined band: it slowly swells and its edges ripple.
    float h = 0.5 * (ro - ri) * (1.0 + hollow * 0.07 * sin(t * 1.1));
    float halfGap = part * 0.17 * M_PI_F;                   // the opening is ~60° across
    float aperture = M_PI_F - halfGap;
    float2 sc = float2(sin(aperture), cos(aperture));
    float2 pa = float2(abs(p.x), -p.y);                     // y up, mirrored: the arc is centred on the top
    float sd = (sc.y * pa.x > sc.x * pa.y) ? length(pa - sc * rc) - h : abs(length(pa) - rc) - h;
    float around = atan2(p.y, p.x);
    sd += hollow * (0.010 * sin(around * 3.0 + t * 0.9) + 0.007 * sin(around * 5.0 - t * 1.4));
    float aa = 1.4 / radius;
    // At rest exactly the orb's own soft edge; the ring's shape takes over as it opens.
    float discAlpha = 1.0 - smoothstep(1.0 - 2.0 / radius, 1.0, r);
    float alpha = mix(discAlpha, 1.0 - smoothstep(-aa, aa * 0.4, sd), hollow);
    if (alpha <= 0.0) { return half4(0); }

    // How far along the ring this point is: 0 at the bottom-left end, 1 at the bottom-right.
    float u = atan2(-p.x, p.y);                             // 0 at the bottom, a quarter turn at the left
    if (u < 0.0) { u += 2.0 * M_PI_F; }
    float s = clamp((u - halfGap) / max(2.0 * M_PI_F - 2.0 * halfGap, 1e-3), 0.0, 1.0);

    // ---- Cloud. Vortex: inner rings turn faster than the rim, so the colour visibly winds in
    // toward the core. Opened into a ring, the cloud also streams along it, toward the filling end.
    // The orb and the ring are two samples blended by `hollow`, each moving smoothly on its own, so
    // the stream can start and stop without the cloud jumping.
    float swirl = spin * t * 0.55 + twist * pow(1.0 - r, 1.6);
    Cloud discCloud = Cloud{half3(0), 0.0, 0.0}, ringCloud = Cloud{half3(0), 0.0, 0.0};
    if (hollow < 1.0) {
        discCloud = cloudAt(p, r, swirl, t, deep, base, light, cloud, spin, twist, arms, grain, warp, haze, phase);
    }
    if (hollow > 0.0) {
        ringCloud = cloudAt(p, r, swirl - stream, t, deep, base, light, cloud, spin, twist, arms, grain, warp, haze, phase);
    }
    half3 col = discCloud.col;
    float density = discCloud.density, ridge = discCloud.ridge;

    // ---- The orb's light: a breathing core, roaming on its own path, that the cloud scatters.
    float breathe = 0.5 + 0.5 * sin(time * pulse * 1.7 + phase * 3.0);
    float2 corePos = float2(wander * sin(t * 0.21 + phase) + wander * 0.4 * sin(t * 0.53 + phase * 2.0),
                            -0.06 + wander * 0.9 * cos(t * 0.17 + phase) + wander * 0.3 * cos(t * 0.61));
    // Some voices' light is steady, others' gutters like a flame.
    float unsteady = 1.0 - flicker * (0.5 * vnoise(float2(time * 3.1, phase * 7.0)) + 0.5 * vnoise(float2(time * 7.3, phase)));
    float dc = length(p - corePos);
    // A heartbeat floods the core and spreads it a little wider.
    float spread = (2.7 - glow * 0.7) / (1.0 + beat * 0.45);
    float core = exp(-dc * dc * spread) * (0.75 + 0.25 * breathe)
               * (glow * unsteady + level * 0.9 + energy * 0.2 + beat * 0.55);
    // Lit from within: dark where the light can't reach, glowing where the cloud is near the core.
    float lit = 0.4 + 1.05 * core * (0.6 + 0.6 * density) + ridge * 0.25 * core;
    half3 orb = col * half(lit) + light.rgb * half(pow(core, 3.0) * 0.35) + cloud.rgb * half(pow(core, 6.0) * 0.25);
    // Thicker medium toward the rim: darker, plus a thin band where light leaks through the glass.
    float rim = smoothstep(0.62, 1.0, r);
    orb = mix(orb, deep.rgb * 0.6h, half(rim * 0.42));
    orb += base.rgb * half(pow(smoothstep(0.86, 0.995, r), 2.5) * (0.35 + beat * 0.25));

    // ---- The ring's light: the read part glows, the rest is a dim track waiting to be filled.
    col = ringCloud.col; density = ringCloud.density; ridge = ringCloud.ridge;
    float edge = 0.025;
    float reach = fill * (1.0 + edge);
    float filled = 1.0 - smoothstep(reach - edge, reach, s);
    // Busy without a count: a soft glow travels the ring from end to end, again and again.
    float comet = time * 0.34;
    float head0 = fract(comet) * 1.5 - 0.25;
    float ds = (s - head0) / 0.16;
    float sweep = exp(-ds * ds);
    // Until the ring has parted there is no start or end to fill from: an even glow, no seam.
    float on = mix(0.6, mix(filled, 0.22 + 0.78 * sweep, seek), part);
    // The leading edge of the fill burns brightest, and flickers a little, like something taking hold.
    float dh = (s - fill) / 0.035;
    float headGlow = exp(-dh * dh) * (1.0 - seek) * (0.85 + 0.15 * vnoise(float2(time * 9.0, 3.0)))
                   * smoothstep(0.0, 0.02, fill + 0.004) * part * (1.0 - smoothstep(0.97, 1.0, fill));
    float tube = clamp(-sd / max(h, 1e-3), 0.0, 1.0);       // 1 along the middle of the band, 0 at its edges
    float ringLit = (0.55 + 0.6 * pow(tube, 0.7)) * mix(0.5, 1.15, on) * (0.75 + 0.45 * density);
    half3 track = mix(col, base.rgb * 0.8h, 0.3h);
    half3 ring = mix(track, col, half(on)) * half(ringLit)
               + light.rgb * half(headGlow * 0.55 * tube) + cloud.rgb * half(headGlow * headGlow * 0.45 * tube)
               + light.rgb * half(ridge * on * 0.18);

    half3 colour = mix(orb, ring, half(hollow));
    alpha *= mix(1.0, mix(0.6, 1.0, on), hollow);
    return half4(colour * half(alpha), half(alpha));
}
