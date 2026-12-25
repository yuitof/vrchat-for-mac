// What the sidebar bends itself (app/GameSidebar.swift): the names under the lens that its segmented
// control lifts its thumb into, and the game around its buttons when they appear. SwiftUI's own glass
// can do neither: it does not show other glass, and has no waves. It also draws the edge of the buttons' glass.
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

// LAYER with waves on their way out from drops, and clear where they are not. SOURCES has five numbers for each
// wave: its drop's center and radius, when it began and how high it is. Each takes DURATION. Like water, a wave
// bends what is under it, parts its colors a little and catches the light, and waves that meet add up.
[[ stitchable ]] half4 glass_ripple(float2 position, SwiftUI::Layer layer, float2 size, device const float *sources,
                                    int count, float time, float duration) {
    float2 bend = 0;
    float light = 0, cover = 0;
    for (int i = 0; i + 4 < count; i += 5) {
        float progress = (time - sources[i + 3]) / duration;
        if (progress <= 0 || progress >= 1) continue;
        float2 p = position - float2(sources[i], sources[i + 1]);
        float radius = sources[i + 2], d = length(p);
        float crest = radius * (0.9 + 3.6 * progress);
        float width = radius * (0.42 + 0.5 * progress);
        float x = (d - crest) / width;
        float height = exp(-x * x);
        float trough = exp(-(x + 1.7) * (x + 1.7));
        float strength = smoothstep(0.0, 0.12, progress) * pow(1 - progress, 1.3) * sources[i + 4];
        // The slope of the wave bends it.
        bend += p / max(d, 1e-3) * radius * 0.85 * strength * (x * height - 0.6 * (x + 1.7) * trough);
        light += strength * (0.11 * height - 0.08 * trough);
        cover = max(cover, smoothstep(0.01, 0.5, max(height, trough)) * smoothstep(0.0, 0.3, strength));
    }
    if (cover <= 0) return half4(0);

    float2 low = float2(0.5), high = size - 0.5;
    half4 color = layer.sample(clamp(position + bend, low, high));
    half red = layer.sample(clamp(position + bend * 0.8, low, high)).r;
    half blue = layer.sample(clamp(position + bend * 1.2, low, high)).b;
    color = half4(red, color.g, blue, 1);
    color.rgb += half(light);
    return half4(saturate(color.rgb), 1) * half(cover);
}

// The edge of pieces of glass that join when they are close, as AppKit's glass container joins them: their
// distances are blended over REACH. DROPS has five numbers for each: center, half its size, corner radius.
[[ stitchable ]] half4 glass_rim(float2 position, half4 color, device const float *drops, int count, float reach,
                                 float bright) {
    float d = 1e6, light = 0;
    for (int i = 0; i + 4 < count; i += 5) {
        float2 half_size = float2(drops[i + 2], drops[i + 3]), p = position - float2(drops[i], drops[i + 1]);
        float radius = drops[i + 4];
        float2 q = abs(p) - half_size + radius;
        float one = length(max(q, 0)) + min(max(q.x, q.y), 0.0) - radius;
        // From the piece's top left corner to the other one. The light goes in there and comes out here.
        float along = saturate(dot(p + half_size, half_size) / (2 * dot(half_size, half_size)));
        float glint = mix(0.3, 0.9, 1 - smoothstep(0.0, 0.34, along)) + 0.35 * smoothstep(0.66, 1.0, along);
        float h = saturate(0.5 + 0.5 * (d - one) / reach);
        light = mix(light, glint, h);
        d = mix(d, one, h) - reach * h * (1 - h);
    }
    float inside = saturate(0.5 - 2 * d) * saturate(2 * (d + 1) + 0.5);
    float outside = saturate(0.5 + 2 * d) * exp(-max(d, 0.0) / 0.9) * mix(0.28, 0.34, bright);
    // The dark line is under the light one.
    half white = half(inside * light);
    return half4(half3(white), white + half(outside) * (1 - white)) * color.a;
}
