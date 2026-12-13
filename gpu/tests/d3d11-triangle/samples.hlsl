// Shaders for d3d11_samples.cpp (M11 samples S1-S4). Compiled to DXBC by gen-dxbc.sh.
// SPDX-License-Identifier: MIT

cbuffer Draw : register(b0) {
  float4 rect;   // x0, y0, x1, y1 in NDC
  float4 color;
  float4 depth;  // x: z of the rectangle
};

struct VOut {
  float4 pos : SV_Position;
  float2 uv : TEXCOORD0;
};

// A rectangle from six vertex IDs (two triangles), at depth.x; uv spans the rectangle.
VOut vs_rect(uint id : SV_VertexID) {
  static const float2 corner[6] = {float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 0), float2(1, 1), float2(0, 1)};
  float2 c = corner[id];
  VOut o;
  o.pos = float4(lerp(rect.x, rect.z, c.x), lerp(rect.y, rect.w, c.y), depth.x, 1);
  o.uv = float2(c.x, 1 - c.y);
  return o;
}

// The lower-left half of the target: a triangle whose long edge is the diagonal.
VOut vs_tri(uint id : SV_VertexID) {
  static const float2 p[3] = {float2(-1, -1), float2(-1, 1), float2(1, -1)};
  VOut o;
  o.pos = float4(p[id], 0.5, 1);
  o.uv = float2(0, 0);
  return o;
}

Texture2D tex : register(t0);
SamplerState smp : register(s0);

float4 ps_tex(VOut i) : SV_Target {
  return tex.Sample(smp, i.uv);
}

float4 ps_color(VOut i) : SV_Target {
  return color;
}

RWStructuredBuffer<uint> result : register(u0);

[numthreads(64, 1, 1)]
void cs_main(uint3 id : SV_DispatchThreadID) {
  result[id.x] = id.x * id.x + 7;
}
