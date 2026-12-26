// What the sidebar bends itself (app/GameSidebar.swift): the names under the lens that its segmented
// control lifts its thumb into, the game around its buttons when they appear, and the row of the guest disk
// when it asks for a new disk's name. SwiftUI's own glass can do none of it: it does not show other glass, and
// has no waves. It also draws the edge of the buttons' glass.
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

// Below 0 inside an ellipse. It is the distance only near the edge.
static float ellipse_distance(float2 p, float2 half_size) {
    float2 q = p / half_size;
    float k = length(q);
    if (k < 1e-3) return -min(half_size.x, half_size.y);
    return k * (k - 1) / length(q / half_size);
}

// LAYER as seen through a piece of clear glass, with its lit edge. The glass is a capsule, or an ellipse if
// ELLIPSE is not 0. LIFT is 0 for no glass, 1 for all of it.
[[ stitchable ]] half4 glass_lens(float2 position, SwiftUI::Layer layer, float2 center, float2 half_size,
                                  float lift, float ellipse) {
    float2 p = position - center;
    float d = ellipse > 0 ? ellipse_distance(p, half_size) : capsule_distance(p, half_size);
    half4 outside = layer.sample(position);
    if (d > 0.75 || lift <= 0.001) return outside;

    float r = min(half_size.x, half_size.y);
    float2 spine = float2(clamp(p.x, r - half_size.x, half_size.x - r), 0);
    float2 normal = normalize((ellipse > 0 ? p * r * r / (half_size * half_size) : p - spine) + float2(0, 1e-4));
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

// LAYER with one round wave on its way OUT from CENTER, and clear where it is not. HEIGHT is 1 at most.
// Like water, the wave bends what is under it, parts its colors a little and catches the light.
[[ stitchable ]] half4 glass_ripple(float2 position, SwiftUI::Layer layer, float2 size, float2 center, float out,
                                    float radius, float width, float height) {
    float2 from = position - center;
    float d = length(from) - out;
    float2 away = normalize(from + 1e-4);

    float x = d / width;
    float crest = exp(-x * x), trough = exp(-(x + 1.7) * (x + 1.7));
    half cover = half(smoothstep(0.01, 0.5, max(crest, trough)) * smoothstep(0.0, 0.3, height));
    if (cover <= 0) return half4(0);

    // The slope of the wave bends it.
    float2 bend = away * radius * 0.85 * height * (x * crest - 0.6 * (x + 1.7) * trough);
    float2 low = float2(0.5), high = size - 0.5;
    half4 color = layer.sample(clamp(position + bend, low, high));
    half red = layer.sample(clamp(position + bend * 0.8, low, high)).r;
    half blue = layer.sample(clamp(position + bend * 1.2, low, high)).b;
    color = half4(red, color.g, blue, 1);
    color.rgb += half(height * (0.11 * crest - 0.08 * trough));
    return half4(saturate(color.rgb), 1) * cover;
}

// The edge of pieces of glass that join when they are close, as AppKit's glass container joins them: their
// distances are blended over REACH. DROPS has five numbers for each: center, half its size, corner radius.
// Under it there is as much black as SHADE all over them.
static half4 glass_rim(float2 position, device const float *drops, int count, float reach, float shade) {
    float d = 1e6, light = 0, size = 0;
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
        size = max(size, drops[i + 3]);
    }
    float inside = saturate(0.5 - 2 * d) * saturate(2 * (d + 1) + 0.5);
    float outside = saturate(0.5 + 2 * d) * exp(-max(d, 0.0) / 0.9) * 0.31;
    // On something tiny, a line as strong as on a button would be all that can be seen.
    light *= saturate(size / 9);
    outside *= saturate(size / 9);
    // The dark line is under the light one.
    half white = half(inside * light);
    half line = white + half(outside) * (1 - white), black = half(shade * saturate(0.5 - 2 * d));
    return half4(half3(white), line + black * (1 - line));
}

struct RimPlace {
    float4 position [[position]];
};

// Two triangles over the whole picture.
vertex RimPlace glass_rim_corner(uint index [[vertex_id]]) {
    return {float4(float2(index & 1, index >> 1) * 2 - 1, 0, 1)};
}

// NUMBERS are the pixels in a point, the reach and the shade.
fragment half4 glass_rim_pixel(RimPlace place [[stage_in]], device const float *drops [[buffer(0)]],
                               constant int &count [[buffer(1)]], constant float3 &numbers [[buffer(2)]]) {
    return glass_rim(place.position.xy / numbers.x, drops, count, numbers.y, numbers.z);
}

// LAYER, a view with BOUNDS, while rings run over it from a touch in its middle. TIME goes from 0 to 1. The
// rings are highest in between, so the view is still at both ends. They only bend it, and add no color.
[[ stitchable ]] half4 water_touch(float2 position, SwiftUI::Layer layer, float4 bounds, float time) {
    float2 p = position - bounds.xy - bounds.zw / 2;
    float d = length(p);
    // The rings have not reached the ends of the view at first.
    float arrived = smoothstep(0.0, 16.0, time * 4 * (bounds.z / 2 + 30) - d);
    float height = smoothstep(0.0, 0.16, time) * smoothstep(1.0, 0.5, time) * arrived;
    float slope = sin(2 * M_PI_F * (d / 100 - 1.1 * time));
    // They also lift what is on them a little, which is wider than it is high.
    float2 bend = (p / max(d, 20.0) + float2(0, 0.5)) * 1.9 * height * slope;
    return layer.sample(position + bend);
}
