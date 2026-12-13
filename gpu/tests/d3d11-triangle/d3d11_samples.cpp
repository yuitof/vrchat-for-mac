// M11 samples: four small D3D11 scenes, each checked against an analytic result.
//
//   S1 texture: an 8x8 checkerboard texture, point-sampled over a 64x64 target
//   S2 depth:   three rectangles with a depth buffer (LESS); constant buffer per draw
//   S3 compute: a compute shader writes i*i+7 into a structured UAV, read back
//   S4 MSAA:    a half-target triangle at 4x MSAA, resolved: edge pixels are blended
//
//   d3d11_samples SHADER_DIR [result.txt]     (SHADER_DIR holds gen-dxbc.sh's *.dxbc)
//
// SPDX-License-Identifier: MIT
#include <windows.h>
#include <d3d11.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

static std::string dir;

static std::vector<char> shader(const char *name) {
  std::string path = dir + "/" + name + ".dxbc";
  std::ifstream f(path, std::ios::binary);
  if (!f) {
    std::printf("cannot read %s\n", path.c_str());
    std::exit(2);
  }
  return {std::istreambuf_iterator<char>(f), std::istreambuf_iterator<char>()};
}

#define CHECK(expr)                                                                                       \
  do {                                                                                                    \
    HRESULT hr_ = (expr);                                                                                 \
    if (FAILED(hr_)) {                                                                                    \
      std::printf("SAMPLES FAIL: %s -> 0x%08x\n", #expr, (unsigned)hr_);                                  \
      std::exit(1);                                                                                       \
    }                                                                                                     \
  } while (0)

static ID3D11Device *dev;
static ID3D11DeviceContext *ctx;

struct DrawCB {
  float rect[4], color[4], depth[4];
};

static const int N = 64;

static ID3D11Texture2D *texture(DXGI_FORMAT fmt, UINT bind, UINT samples = 1, D3D11_USAGE usage = D3D11_USAGE_DEFAULT,
                                UINT cpu = 0, const void *data = nullptr, UINT pitch = 0, int extent = N) {
  D3D11_TEXTURE2D_DESC td = {};
  td.Width = td.Height = extent;
  td.MipLevels = td.ArraySize = 1;
  td.Format = fmt;
  td.SampleDesc.Count = samples;
  td.Usage = usage;
  td.BindFlags = bind;
  td.CPUAccessFlags = cpu;
  D3D11_SUBRESOURCE_DATA init = {data, pitch, 0};
  ID3D11Texture2D *t = nullptr;
  CHECK(dev->CreateTexture2D(&td, data ? &init : nullptr, &t));
  return t;
}

// Copy a 64x64 BGRA8 target to a staging texture and return its pixels (B,G,R,A per pixel).
static std::vector<unsigned char> read_back(ID3D11Texture2D *src) {
  ID3D11Texture2D *st = texture(DXGI_FORMAT_B8G8R8A8_UNORM, 0, 1, D3D11_USAGE_STAGING, D3D11_CPU_ACCESS_READ);
  ctx->CopyResource(st, src);
  D3D11_MAPPED_SUBRESOURCE m;
  CHECK(ctx->Map(st, 0, D3D11_MAP_READ, 0, &m));
  std::vector<unsigned char> px(N * N * 4);
  for (int y = 0; y < N; y++)
    std::memcpy(&px[y * N * 4], (const unsigned char *)m.pData + y * m.RowPitch, N * 4);
  ctx->Unmap(st, 0);
  st->Release();
  return px;
}

static ID3D11Buffer *cbuf;

static void set_draw(float x0, float y0, float x1, float y1, float r, float g, float b, float z) {
  DrawCB d = {{x0, y0, x1, y1}, {r, g, b, 1}, {z, 0, 0, 0}};
  ctx->UpdateSubresource(cbuf, 0, nullptr, &d, 0, 0);
}

static bool report(const char *name, int bad, const char *detail) {
  std::printf("%s: %s%s\n", name, bad ? "FAIL " : "PASS ", detail);
  return bad == 0;
}

int main(int argc, char **argv) {
  if (argc != 2 && argc != 3) {
    std::fprintf(stderr, "usage: %s SHADER_DIR [result.txt]\n", argv[0]);
    return 2;
  }
  if (argc == 3 && !std::freopen(argv[2], "w", stdout))
    return 1;
  dir = argv[1];
  D3D_FEATURE_LEVEL fl;
  CHECK(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0, nullptr, 0, D3D11_SDK_VERSION, &dev, &fl, &ctx));

  auto vs_rect_code = shader("vs_rect"), vs_tri_code = shader("vs_tri"), ps_tex_code = shader("ps_tex"),
       ps_color_code = shader("ps_color"), cs_code = shader("cs_main");
  ID3D11VertexShader *vs_rect, *vs_tri;
  ID3D11PixelShader *ps_tex, *ps_color;
  ID3D11ComputeShader *cs;
  CHECK(dev->CreateVertexShader(vs_rect_code.data(), vs_rect_code.size(), nullptr, &vs_rect));
  CHECK(dev->CreateVertexShader(vs_tri_code.data(), vs_tri_code.size(), nullptr, &vs_tri));
  CHECK(dev->CreatePixelShader(ps_tex_code.data(), ps_tex_code.size(), nullptr, &ps_tex));
  CHECK(dev->CreatePixelShader(ps_color_code.data(), ps_color_code.size(), nullptr, &ps_color));
  CHECK(dev->CreateComputeShader(cs_code.data(), cs_code.size(), nullptr, &cs));

  D3D11_BUFFER_DESC bd = {};
  bd.ByteWidth = sizeof(DrawCB);
  bd.Usage = D3D11_USAGE_DEFAULT;
  bd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
  CHECK(dev->CreateBuffer(&bd, nullptr, &cbuf));

  D3D11_RASTERIZER_DESC rd = {};
  rd.FillMode = D3D11_FILL_SOLID;
  rd.CullMode = D3D11_CULL_NONE;
  rd.DepthClipEnable = TRUE;
  rd.MultisampleEnable = TRUE;
  ID3D11RasterizerState *rs;
  CHECK(dev->CreateRasterizerState(&rd, &rs));
  ctx->RSSetState(rs);
  D3D11_VIEWPORT vp = {0, 0, (float)N, (float)N, 0, 1};
  ctx->RSSetViewports(1, &vp);
  ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  ctx->IASetInputLayout(nullptr);
  ctx->VSSetConstantBuffers(0, 1, &cbuf);
  ctx->PSSetConstantBuffers(0, 1, &cbuf);
  const float black[4] = {0, 0, 0, 1};
  bool ok = true;
  char detail[160];

  // S1: checkerboard texture (red / blue texels), point sampling, full-target rectangle.
  {
    unsigned texels[8 * 8];
    for (int y = 0; y < 8; y++)
      for (int x = 0; x < 8; x++)
        texels[y * 8 + x] = ((x + y) & 1) ? 0xffff0000u : 0xff0000ffu;  // BGRA in memory: blue, red
    ID3D11Texture2D *src = texture(DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_BIND_SHADER_RESOURCE, 1, D3D11_USAGE_IMMUTABLE, 0,
                                   texels, 8 * 4, 8);
    ID3D11ShaderResourceView *srv;
    CHECK(dev->CreateShaderResourceView(src, nullptr, &srv));
    D3D11_SAMPLER_DESC sd = {};
    sd.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
    sd.AddressU = sd.AddressV = sd.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    sd.MaxLOD = D3D11_FLOAT32_MAX;
    ID3D11SamplerState *smp;
    CHECK(dev->CreateSamplerState(&sd, &smp));
    ID3D11Texture2D *rt = texture(DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_BIND_RENDER_TARGET);
    ID3D11RenderTargetView *rtv;
    CHECK(dev->CreateRenderTargetView(rt, nullptr, &rtv));
    ctx->ClearRenderTargetView(rtv, black);
    ctx->OMSetRenderTargets(1, &rtv, nullptr);
    ctx->VSSetShader(vs_rect, nullptr, 0);
    ctx->PSSetShader(ps_tex, nullptr, 0);
    ctx->PSSetShaderResources(0, 1, &srv);
    ctx->PSSetSamplers(0, 1, &smp);
    set_draw(-1, -1, 1, 1, 0, 0, 0, 0.5f);
    ctx->Draw(6, 0);
    auto px = read_back(rt);
    int bad = 0;
    for (int y = 0; y < N; y++)
      for (int x = 0; x < N; x++) {
        bool odd = ((x / 8 + y / 8) & 1) != 0;
        const unsigned char *q = &px[(y * N + x) * 4];
        bad += odd ? !(q[2] == 255 && q[0] == 0) : !(q[2] == 0 && q[0] == 255);
      }
    std::snprintf(detail, sizeof detail, "%d of %d pixels wrong", bad, N * N);
    ok &= report("S1 texture", bad, detail);
  }

  // S2: depth test. Clear depth 1; green at z 0.5 over everything; red at z 0.7 over
  // everything (behind: rejected); blue at z 0.2 over the left half. Expect left blue,
  // right green. The depth-stencil state has stencil disabled.
  {
    ID3D11Texture2D *rt = texture(DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_BIND_RENDER_TARGET);
    ID3D11RenderTargetView *rtv;
    CHECK(dev->CreateRenderTargetView(rt, nullptr, &rtv));
    ID3D11Texture2D *ds = texture(DXGI_FORMAT_D32_FLOAT, D3D11_BIND_DEPTH_STENCIL);
    ID3D11DepthStencilView *dsv;
    CHECK(dev->CreateDepthStencilView(ds, nullptr, &dsv));
    D3D11_DEPTH_STENCIL_DESC dd = {};
    dd.DepthEnable = TRUE;
    dd.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ALL;
    dd.DepthFunc = D3D11_COMPARISON_LESS;
    ID3D11DepthStencilState *dss;
    CHECK(dev->CreateDepthStencilState(&dd, &dss));
    ctx->ClearRenderTargetView(rtv, black);
    ctx->ClearDepthStencilView(dsv, D3D11_CLEAR_DEPTH, 1.0f, 0);
    ctx->OMSetRenderTargets(1, &rtv, dsv);
    ctx->OMSetDepthStencilState(dss, 0);
    ctx->VSSetShader(vs_rect, nullptr, 0);
    ctx->PSSetShader(ps_color, nullptr, 0);
    set_draw(-1, -1, 1, 1, 0, 1, 0, 0.5f);
    ctx->Draw(6, 0);
    set_draw(-1, -1, 1, 1, 1, 0, 0, 0.7f);
    ctx->Draw(6, 0);
    set_draw(-1, -1, 0, 1, 0, 0, 1, 0.2f);
    ctx->Draw(6, 0);
    ctx->OMSetDepthStencilState(nullptr, 0);
    auto px = read_back(rt);
    int bad = 0;
    for (int y = 0; y < N; y++)
      for (int x = 0; x < N; x++) {
        const unsigned char *q = &px[(y * N + x) * 4];
        bool left = x < N / 2;
        bad += left ? !(q[0] == 255 && q[1] == 0 && q[2] == 0) : !(q[0] == 0 && q[1] == 255 && q[2] == 0);
      }
    std::snprintf(detail, sizeof detail, "%d of %d pixels wrong", bad, N * N);
    ok &= report("S2 depth", bad, detail);
  }

  // S3: compute into a structured UAV, copied to a staging buffer.
  {
    const unsigned COUNT = 1024;
    D3D11_BUFFER_DESC ub = {};
    ub.ByteWidth = COUNT * 4;
    ub.Usage = D3D11_USAGE_DEFAULT;
    ub.BindFlags = D3D11_BIND_UNORDERED_ACCESS;
    ub.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED;
    ub.StructureByteStride = 4;
    ID3D11Buffer *buf, *st;
    CHECK(dev->CreateBuffer(&ub, nullptr, &buf));
    D3D11_UNORDERED_ACCESS_VIEW_DESC ud = {};
    ud.Format = DXGI_FORMAT_UNKNOWN;
    ud.ViewDimension = D3D11_UAV_DIMENSION_BUFFER;
    ud.Buffer.NumElements = COUNT;
    ID3D11UnorderedAccessView *uav;
    CHECK(dev->CreateUnorderedAccessView(buf, &ud, &uav));
    ub.Usage = D3D11_USAGE_STAGING;
    ub.BindFlags = 0;
    ub.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ub.MiscFlags = 0;
    ub.StructureByteStride = 0;
    CHECK(dev->CreateBuffer(&ub, nullptr, &st));
    ctx->CSSetShader(cs, nullptr, 0);
    ctx->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
    ctx->Dispatch(COUNT / 64, 1, 1);
    ID3D11UnorderedAccessView *none = nullptr;
    ctx->CSSetUnorderedAccessViews(0, 1, &none, nullptr);
    ctx->CopyResource(st, buf);
    D3D11_MAPPED_SUBRESOURCE m;
    CHECK(ctx->Map(st, 0, D3D11_MAP_READ, 0, &m));
    const unsigned *v = (const unsigned *)m.pData;
    int bad = 0;
    for (unsigned i = 0; i < COUNT; i++)
      bad += v[i] != i * i + 7;
    std::snprintf(detail, sizeof detail, "%d of %u values wrong (v[1000] = %u)", bad, COUNT, v[1000]);
    ctx->Unmap(st, 0);
    ok &= report("S3 compute", bad, detail);
  }

  // S4: 4x MSAA, white triangle on black, resolved. Pixels clear of the diagonal are
  // exact; on the diagonal, partially covered pixels must come out blended.
  {
    UINT q4 = 0;
    CHECK(dev->CheckMultisampleQualityLevels(DXGI_FORMAT_B8G8R8A8_UNORM, 4, &q4));
    ID3D11Texture2D *ms = texture(DXGI_FORMAT_B8G8R8A8_UNORM, D3D11_BIND_RENDER_TARGET, 4);
    ID3D11RenderTargetView *rtv;
    CHECK(dev->CreateRenderTargetView(ms, nullptr, &rtv));
    ID3D11Texture2D *res = texture(DXGI_FORMAT_B8G8R8A8_UNORM, 0);
    ctx->ClearRenderTargetView(rtv, black);
    ctx->OMSetRenderTargets(1, &rtv, nullptr);
    ctx->VSSetShader(vs_tri, nullptr, 0);
    ctx->PSSetShader(ps_color, nullptr, 0);
    set_draw(0, 0, 0, 0, 1, 1, 1, 0.5f);
    ctx->Draw(3, 0);
    ctx->ResolveSubresource(res, 0, ms, 0, DXGI_FORMAT_B8G8R8A8_UNORM);
    auto px = read_back(res);
    int bad = 0, blended = 0;
    for (int y = 0; y < N; y++)
      for (int x = 0; x < N; x++) {
        int v = px[(y * N + x) * 4 + 1];
        // NDC (-1,1),(-1,-1),(1,-1) is pixels (0,0),(0,64),(64,64): inside where y > x
        int d = y - x;  // >=1: inside, <=-1: outside, 0: cut by the edge
        if (d >= 1) bad += v != 255;
        else if (d <= -1) bad += v != 0;
        else blended += v > 0 && v < 255;
      }
    std::snprintf(detail, sizeof detail, "%d pixels wrong, %d of %d diagonal pixels blended (quality levels %u)", bad,
                  blended, N, q4);
    ok &= report("S4 MSAA", bad || blended < N / 2, detail);
  }

  std::printf(ok ? "SAMPLES PASS\n" : "SAMPLES FAIL\n");
  return ok ? 0 : 1;
}
