#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// A voice orb: a sphere of coloured cloud lit from a core inside it, swirling like a slow vortex.
// Every voice passes its own motion personality (see `OrbStyle` in VoiceOrb.swift):
//   motion = (spin, twist, arms, grain)    spin < 0 turns the other way
//   body   = (warp, pulse, glow, phase)
//   temper = (flicker, wander, haze, unused)  its habits: how unsteady the light is, how far the
//            core roams, how soft the cloud is
//   live   = (energy 0…1 while its sample plays, audio level 0…1, unused, unused)
// Nothing here follows the pointer or the app's state: the orb keeps its own rhythm.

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

[[ stitchable ]] half4 voiceOrb(float2 position, half4 currentColor, float2 size, float time,
                                half4 deep, half4 base, half4 light, half4 cloud,
                                float4 motion, float4 body, float4 temper, float4 live) {
    float radius = min(size.x, size.y) * 0.5;
    float2 p = (position - size * 0.5) / radius;            // -1…1, y down
    float r = length(p);
    if (r > 1.0) { return half4(0); }

    float energy = live.x, level = live.y;
    float spin = motion.x, twist = motion.y, arms = motion.z, grain = motion.w;
    float warp = body.x, pulse = body.y, glow = body.z, phase = body.w;

    float flicker = temper.x, wander = temper.y, haze = temper.z;
    float t = time * (1.0 + energy * 0.6 + level * 1.2) + phase * 10.0;

    // Vortex: inner rings turn faster than the rim, so the colour visibly winds in toward the core.
    float swirl = spin * t * 0.55 + twist * pow(1.0 - r, 1.6);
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

    // The light inside: a breathing core, roaming on its own path, that the cloud scatters.
    float breathe = 0.5 + 0.5 * sin(time * pulse * 1.7 + phase * 3.0);
    float2 corePos = float2(wander * sin(t * 0.21 + phase) + wander * 0.4 * sin(t * 0.53 + phase * 2.0),
                            -0.06 + wander * 0.9 * cos(t * 0.17 + phase) + wander * 0.3 * cos(t * 0.61));
    // Some voices' light is steady, others' gutters like a flame.
    float unsteady = 1.0 - flicker * (0.5 * vnoise(float2(time * 3.1, phase * 7.0)) + 0.5 * vnoise(float2(time * 7.3, phase)));
    float dc = length(p - corePos);
    float core = exp(-dc * dc * (2.7 - glow * 0.7)) * (0.75 + 0.25 * breathe) * (glow * unsteady + level * 0.9 + energy * 0.2);
    // Lit from within: dark where the light can't reach, glowing where the cloud is near the core.
    float lit = 0.4 + 1.05 * core * (0.6 + 0.6 * density) + ridge * 0.25 * core;
    col = col * half(lit) + light.rgb * half(pow(core, 3.0) * 0.35) + cloud.rgb * half(pow(core, 6.0) * 0.25);

    // Thicker medium toward the rim: darker, plus a thin band where light leaks through the glass.
    float rim = smoothstep(0.62, 1.0, r);
    col = mix(col, deep.rgb * 0.6h, half(rim * 0.42));
    col += base.rgb * half(pow(smoothstep(0.86, 0.995, r), 2.5) * 0.35);

    // Soft anti-aliased edge.
    float alpha = 1.0 - smoothstep(1.0 - 2.0 / radius, 1.0, r);
    return half4(col * half(alpha), half(alpha));
}
