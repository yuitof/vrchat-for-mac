// D3D11 reference triangle (M10): offscreen render through DXMT, staging copy,
// Map, and the analytic pixel check shared by every vfm-gpu test.
//
// Built natively for macOS against DXMT's native d3d11.dylib (reference run),
// and later against the same DXMT with its unix calls routed through
// protocol v1 (remote run).
//
//   d3d11_triangle vs.dxbc ps.dxbc
//
// SPDX-License-Identifier: MIT
#include <windows.h>
#include <d3d11.h>

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iterator>
#include <utility>
#include <vector>

static const int EXTENT = 256;
static const float V[18] = {0.0f, 0.8f, 1, 0, 0, 1, -0.8f, -0.8f, 0, 1, 0, 1, 0.8f, -0.8f, 0, 0, 1, 1};

static std::vector<char> read_file(const char *path) {
  std::ifstream f(path, std::ios::binary);
  if (!f) {
    std::fprintf(stderr, "cannot read %s\n", path);
    std::exit(2);
  }
  return {std::istreambuf_iterator<char>(f), std::istreambuf_iterator<char>()};
}

#define CHECK(expr)                                                                                       \
  do {                                                                                                    \
    HRESULT hr_ = (expr);                                                                                 \
    if (FAILED(hr_)) {                                                                                    \
      std::printf("D3D11 FAIL: %s -> 0x%08x\n", #expr, (unsigned)hr_);                                    \
      return 1;                                                                                           \
    }                                                                                                     \
  } while (0)

int main(int argc, char **argv) {
  if (argc != 3 && argc != 4) {
    std::fprintf(stderr, "usage: %s vs.dxbc ps.dxbc [result.txt]\n", argv[0]);
    return 2;
  }
  // Under Proton the console output is not captured: optionally write results to a file.
  if (argc == 4 && !std::freopen(argv[3], "w", stdout))
    return 1;
  auto vs_code = read_file(argv[1]);
  auto ps_code = read_file(argv[2]);

  ID3D11Device *dev = nullptr;
  ID3D11DeviceContext *ctx = nullptr;
  D3D_FEATURE_LEVEL fl;
  CHECK(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0, nullptr, 0, D3D11_SDK_VERSION, &dev, &fl, &ctx));
  std::printf("D3D11: device created, feature level 0x%x\n", (unsigned)fl);

  D3D11_TEXTURE2D_DESC td = {};
  td.Width = EXTENT;
  td.Height = EXTENT;
  td.MipLevels = 1;
  td.ArraySize = 1;
  td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  td.SampleDesc.Count = 1;
  td.Usage = D3D11_USAGE_DEFAULT;
  td.BindFlags = D3D11_BIND_RENDER_TARGET;
  ID3D11Texture2D *target = nullptr;
  CHECK(dev->CreateTexture2D(&td, nullptr, &target));
  ID3D11RenderTargetView *rtv = nullptr;
  CHECK(dev->CreateRenderTargetView(target, nullptr, &rtv));

  td.Usage = D3D11_USAGE_STAGING;
  td.BindFlags = 0;
  td.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  ID3D11Texture2D *staging = nullptr;
  CHECK(dev->CreateTexture2D(&td, nullptr, &staging));

  ID3D11VertexShader *vs = nullptr;
  ID3D11PixelShader *ps = nullptr;
  CHECK(dev->CreateVertexShader(vs_code.data(), vs_code.size(), nullptr, &vs));
  CHECK(dev->CreatePixelShader(ps_code.data(), ps_code.size(), nullptr, &ps));

  D3D11_INPUT_ELEMENT_DESC layout[] = {
      {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0},
      {"COLOR", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, 8, D3D11_INPUT_PER_VERTEX_DATA, 0},
  };
  ID3D11InputLayout *il = nullptr;
  CHECK(dev->CreateInputLayout(layout, 2, vs_code.data(), vs_code.size(), &il));

  D3D11_BUFFER_DESC bd = {};
  bd.ByteWidth = sizeof V;
  bd.Usage = D3D11_USAGE_IMMUTABLE;
  bd.BindFlags = D3D11_BIND_VERTEX_BUFFER;
  D3D11_SUBRESOURCE_DATA init = {V, 0, 0};
  ID3D11Buffer *vb = nullptr;
  CHECK(dev->CreateBuffer(&bd, &init, &vb));

  // The shared vertex data is counter-clockwise on screen; D3D11's default state
  // culls it (clockwise = front), Metal's does not. Disable culling.
  D3D11_RASTERIZER_DESC rd = {};
  rd.FillMode = D3D11_FILL_SOLID;
  rd.CullMode = D3D11_CULL_NONE;
  rd.DepthClipEnable = TRUE;
  ID3D11RasterizerState *rs = nullptr;
  CHECK(dev->CreateRasterizerState(&rd, &rs));
  ctx->RSSetState(rs);

  const float clear[4] = {0.1f, 0.1f, 0.1f, 1.0f};
  ctx->ClearRenderTargetView(rtv, clear);
  ctx->OMSetRenderTargets(1, &rtv, nullptr);
  D3D11_VIEWPORT vp = {0, 0, (float)EXTENT, (float)EXTENT, 0, 1};
  ctx->RSSetViewports(1, &vp);
  ctx->IASetInputLayout(il);
  ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  UINT stride = 6 * sizeof(float), offset = 0;
  ctx->IASetVertexBuffers(0, 1, &vb, &stride, &offset);
  ctx->VSSetShader(vs, nullptr, 0);
  ctx->PSSetShader(ps, nullptr, 0);
  ctx->Draw(3, 0);
  ctx->CopyResource(staging, target);

  D3D11_MAPPED_SUBRESOURCE map;
  CHECK(ctx->Map(staging, 0, D3D11_MAP_READ, 0, &map));
  const unsigned char *px = (const unsigned char *)map.pData;

  double P[3][2];
  for (int i = 0; i < 3; i++) {
    P[i][0] = (V[i * 6] + 1) / 2 * EXTENT;
    P[i][1] = (1 - V[i * 6 + 1]) / 2 * EXTENT;
  }
  auto edge = [&](int a, int b, double x, double y) {
    return (P[b][0] - P[a][0]) * (y - P[a][1]) - (P[b][1] - P[a][1]) * (x - P[a][0]);
  };
  double area = edge(0, 1, P[2][0], P[2][1]);
  double el[3] = {std::hypot(P[2][0] - P[1][0], P[2][1] - P[1][1]), std::hypot(P[0][0] - P[2][0], P[0][1] - P[2][1]),
                  std::hypot(P[1][0] - P[0][0], P[1][1] - P[0][1])};
  int inside = 0, bad = 0, maxe = 0;
  for (int y = 0; y < EXTENT; y++)
    for (int x = 0; x < EXTENT; x++) {
      double cx = x + 0.5, cy = y + 0.5;
      double w[3] = {edge(1, 2, cx, cy) / area, edge(2, 0, cx, cy) / area, edge(0, 1, cx, cy) / area};
      bool in = true, outside = false;
      for (int k = 0; k < 3; k++) {
        double d = w[k] * std::fabs(area) / el[k];
        if (d <= 1.0) in = false;
        if (d < -1.0) outside = true;
      }
      if (!in && !outside) continue;
      inside += in;
      const unsigned char *q = px + y * map.RowPitch + x * 4;
      int got[3] = {q[2], q[1], q[0]};
      for (int c = 0; c < 3; c++) {
        double e = in ? w[0] * V[2 + c] + w[1] * V[8 + c] + w[2] * V[14 + c] : 0.1;
        int d = std::abs(got[c] - (int)std::lround(e * 255));
        if (d > maxe) maxe = d;
        if (d > 2) bad++;
      }
    }
  for (auto [sx, sy] : {std::pair{128, 140}, std::pair{2, 2}, std::pair{128, 40}, std::pair{60, 200}}) {
    const unsigned char *q = px + sy * map.RowPitch + sx * 4;
    std::printf("D3D11: pixel (%d,%d) = B%d G%d R%d A%d\n", sx, sy, q[0], q[1], q[2], q[3]);
  }
  ctx->Unmap(staging, 0);
  std::printf("D3D11: inside=%d max_error=%d mismatches=%d\n", inside, maxe, bad);
  bool ok = bad == 0 && inside > 1000;
  std::printf(ok ? "D3D11 PASS\n" : "D3D11 FAIL\n");
  return ok ? 0 : 1;
}
