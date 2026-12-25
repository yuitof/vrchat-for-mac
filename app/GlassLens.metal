// What the sidebar bends itself (app/GameSidebar.swift): the names under the lens that its segmented
// control lifts its thumb into, the game around its button when that appears, and the row of the guest
// disk when it asks for a new disk's name. SwiftUI's own glass can do none of it: it does not show other
// glass, and has no waves.
//
// SPDX-License-Identifier: MIT
#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// Below 0 inside a capsule that lies flat.
static float capsule_distance(float2 p, float2 half_size) {
    float r = min(half_size.x, half_size.y);
    return length(p - float2(clamp(p.x, r - half_size.x, half_size.x - r), 0)) - r;
}

// LAYER as seen through a capsule of clear glass, with its lit edge. LIFT is 0 for no glass, 1 for all of it.
[[ stitchable ]] half4 glass_lens(float2 position, SwiftUI::Layer layer, float2 center, float2 half_size,
                                  float lift) {
    float2 p = position - center;
    float d = capsule_distance(p, half_size);
    half4 outside = layer.sample(position);
    if (d > 0.75 || lift <= 0.001) return outside;

    float r = min(half_size.x, half_size.y);
    float2 spine = float2(clamp(p.x, r - half_size.x, half_size.x - r), 0);
    float2 normal = normalize(p - spine + float2(0, 1e-4));
    // The rim is round, like a drop, and squeezes what is under it. A stronger bend would mirror it.
    float t = saturate(-d / (r * 0.85));
    float bend = (1 - t) * (1 - t) * r * 0.42 * lift;
    float2 inside = center + p / mix(1.0, 1.08, lift);
    // Colors part a little at the rim.
    half4 color = layer.sample(inside - normal * bend);
    half4 far = layer.sample(inside - normal * bend * 1.12);
    half4 near = layer.sample(inside - normal * bend * 0.88);
    color = mix(color, half4(near.r, color.g, far.b, color.a), 0.45h);

    // Light from the top left, which the glass also passes to the opposite side.
    float2 light = normalize(float2(-0.55, -0.83));
    float facing = dot(normal, light);
    float glint = pow(saturate(facing), 1.6) + 0.65 * pow(saturate(-facing), 1.8);
    float rim = exp(-pow((d + 0.6) / 0.75, 2.0));
    float glow = exp(d / (r * 0.22));
    half white = half(saturate(rim * (0.16 + 0.78 * glint) + glow * (0.05 + 0.15 * glint) + 0.03) * lift);
    color = color * (1 - white) + half4(white);
    return mix(outside, color, half(saturate(0.5 - d)));
}

// LAYER with a wave on its way out from a drop of RADIUS at CENTER, and clear where the wave is not.
// PROGRESS goes from 0 to 1. Like water, the wave bends what is under it, parts its colors a little and
// catches the light.
[[ stitchable ]] half4 glass_ripple(float2 position, SwiftUI::Layer layer, float2 size, float2 center,
                                    float radius, float progress) {
    float2 p = position - center;
    float d = length(p);
    float crest = radius * (0.9 + 3.6 * progress);
    float width = radius * (0.42 + 0.5 * progress);
    float x = (d - crest) / width;
    float height = exp(-x * x);
    float trough = exp(-(x + 1.7) * (x + 1.7));
    float strength = smoothstep(0.0, 0.12, progress) * pow(1 - progress, 1.3);
    half cover = half(smoothstep(0.01, 0.5, max(height, trough)) * smoothstep(0.0, 0.3, strength));
    if (cover <= 0) return half4(0);

    // The slope of the wave bends it.
    float2 away = p / max(d, 1e-3);
    float bend = radius * 0.85 * strength * (x * height - 0.6 * (x + 1.7) * trough);
    float2 low = float2(0.5), high = size - 0.5;
    half4 color = layer.sample(clamp(position + away * bend, low, high));
    half red = layer.sample(clamp(position + away * bend * 0.8, low, high)).r;
    half blue = layer.sample(clamp(position + away * bend * 1.2, low, high)).b;
    color = half4(red, color.g, blue, 1);
    color.rgb += half(strength * (0.11 * height - 0.08 * trough));
    return half4(saturate(color.rgb), 1) * cover;
}

// LAYER, a view with BOUNDS, while rings run over it from a touch in its middle. TIME goes from 0 to 1. The
// rings are highest in between, so the view is still at both ends.
[[ stitchable ]] half4 water_touch(float2 position, SwiftUI::Layer layer, float4 bounds, float time) {
    float2 p = position - bounds.xy - bounds.zw / 2;
    float d = length(p);
    // The rings have not reached the ends of the view at first.
    float arrived = smoothstep(0.0, 16.0, time * 4 * (bounds.z / 2 + 30) - d);
    float height = smoothstep(0.0, 0.16, time) * smoothstep(1.0, 0.5, time) * arrived;
    float angle = 2 * M_PI_F * (d / 34 - 2.2 * time);
    float slope = sin(angle), crest = cos(angle);
    // They also lift what is on them a little, which is wider than it is high.
    float2 bend = (p / max(d, 8.0) + float2(0, 0.5)) * 2.6 * height * slope;
    half4 color = layer.sample(position + bend);
    // Colors part a little, as in the wave around the button.
    half red = layer.sample(position + bend * 0.9).r, blue = layer.sample(position + bend * 1.1).b;
    half3 bent = min(half3(red, color.g, blue), half3(color.a));
    // The crests catch the light, and the troughs are a little darker.
    half light = half(height * (crest > 0 ? 0.5 * pow(crest, 3.0) : 0.12 * crest)) * color.a;
    return half4(clamp(bent + light, half3(0), half3(color.a)), color.a);
}
