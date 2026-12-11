// Reference triangle for the D3D11 tests (M10). SPDX-License-Identifier: MIT
struct VSIn { float2 pos : POSITION; float4 color : COLOR; };
struct VSOut { float4 pos : SV_Position; float4 color : COLOR; };
VSOut vs_main(VSIn i) { VSOut o; o.pos = float4(i.pos, 0.0, 1.0); o.color = i.color; return o; }
float4 ps_main(VSOut i) : SV_Target { return i.color; }
