// Reference triangle used by the native (M5) and remoted (M7+) tests.
// SPDX-License-Identifier: MIT
#include <metal_stdlib>
using namespace metal;

struct Vertex { packed_float2 position; packed_float4 color; };  // 24 bytes, matches the test data
struct VOut { float4 position [[position]]; float4 color; };

vertex VOut tri_vertex(uint vid [[vertex_id]], const device Vertex *v [[buffer(0)]]) {
    VOut o;
    o.position = float4(v[vid].position, 0.0, 1.0);
    o.color = v[vid].color;
    return o;
}

fragment float4 tri_fragment(VOut in [[stage_in]]) { return in.color; }
