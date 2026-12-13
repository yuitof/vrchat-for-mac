// M11 test "P2": D3D11 presentation and input through the guest.
//
// Opens a Win32 window with a DXGI swapchain, draws a rotating triangle and
// presents for N seconds (default 10), then reports frame statistics plus every
// keyboard and mouse message it received (to check the host window's input
// path). Results go to stdout or to the file given as the 4th argument.
//
//   d3d11_present vs.dxbc ps.dxbc [seconds] [result.txt]
//
// The shaders are the reference triangle's (POSITION float2, COLOR float4).
//
// SPDX-License-Identifier: MIT
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <d3d11.h>
#include <dxgi.h>

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

static std::vector<char> read_file(const char *path) {
  std::vector<char> data;
  if (FILE *f = std::fopen(path, "rb")) {
    char buf[4096];
    size_t n;
    while ((n = std::fread(buf, 1, sizeof buf, f)) > 0) data.insert(data.end(), buf, buf + n);
    std::fclose(f);
  }
  return data;
}

static int keys, clicks, moves, wheel;
static std::string key_log;

static uint64_t process_cpu_100ns() {
  FILETIME created, exited, kernel, user;
  if (!GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user))
    return 0;
  return ((uint64_t(kernel.dwHighDateTime) << 32) | kernel.dwLowDateTime) +
         ((uint64_t(user.dwHighDateTime) << 32) | user.dwLowDateTime);
}

static LRESULT CALLBACK wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  switch (msg) {
  case WM_KEYDOWN:
    keys++;
    if (key_log.size() < 200) { char b[16]; std::snprintf(b, sizeof b, "%02X ", (unsigned)wp); key_log += b; }
    return 0;
  case WM_LBUTTONDOWN: case WM_RBUTTONDOWN: case WM_MBUTTONDOWN: clicks++; return 0;
  case WM_MOUSEMOVE: moves++; return 0;
  case WM_MOUSEWHEEL: wheel++; return 0;
  case WM_DESTROY: PostQuitMessage(0); return 0;
  }
  return DefWindowProcA(hwnd, msg, wp, lp);
}

struct Vertex { float x, y, r, g, b, a; };

int main(int argc, char **argv) {
  if (argc < 3) { std::fprintf(stderr, "usage: %s vs.dxbc ps.dxbc [seconds] [result.txt]\n", argv[0]); return 2; }
  double seconds = argc > 3 ? std::atof(argv[3]) : 10;
  if (argc > 4 && !std::freopen(argv[4], "w", stdout)) return 1;
  auto vs_code = read_file(argv[1]), ps_code = read_file(argv[2]);

  WNDCLASSA wc = {};
  wc.lpfnWndProc = wndproc;
  wc.hInstance = GetModuleHandleA(nullptr);
  wc.lpszClassName = "vfm-present";
  wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
  RegisterClassA(&wc);
  RECT rc = {0, 0, 1280, 720};
  AdjustWindowRect(&rc, WS_OVERLAPPEDWINDOW, FALSE);
  HWND hwnd = CreateWindowA("vfm-present", "vfm present test", WS_OVERLAPPEDWINDOW | WS_VISIBLE, 0, 0,
                            rc.right - rc.left, rc.bottom - rc.top, nullptr, nullptr, wc.hInstance, nullptr);
  SetForegroundWindow(hwnd);
  SetFocus(hwnd);

  DXGI_SWAP_CHAIN_DESC sd = {};
  sd.BufferCount = 2;
  sd.BufferDesc.Width = 1280;
  sd.BufferDesc.Height = 720;
  sd.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
  sd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
  sd.OutputWindow = hwnd;
  sd.SampleDesc.Count = 1;
  sd.Windowed = TRUE;
  sd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
  ID3D11Device *dev = nullptr;
  ID3D11DeviceContext *ctx = nullptr;
  IDXGISwapChain *sc = nullptr;
  HRESULT hr = D3D11CreateDeviceAndSwapChain(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0, nullptr, 0,
                                             D3D11_SDK_VERSION, &sd, &sc, &dev, nullptr, &ctx);
  if (FAILED(hr)) { std::printf("P2 FAIL: D3D11CreateDeviceAndSwapChain 0x%08lx\n", (unsigned long)hr); return 1; }

  ID3D11Texture2D *back = nullptr;
  sc->GetBuffer(0, __uuidof(ID3D11Texture2D), (void **)&back);
  ID3D11RenderTargetView *rtv = nullptr;
  dev->CreateRenderTargetView(back, nullptr, &rtv);
  ID3D11VertexShader *vs = nullptr;
  ID3D11PixelShader *ps = nullptr;
  dev->CreateVertexShader(vs_code.data(), vs_code.size(), nullptr, &vs);
  dev->CreatePixelShader(ps_code.data(), ps_code.size(), nullptr, &ps);
  D3D11_INPUT_ELEMENT_DESC il[] = {
      {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0},
      {"COLOR", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, 8, D3D11_INPUT_PER_VERTEX_DATA, 0}};
  ID3D11InputLayout *layout = nullptr;
  dev->CreateInputLayout(il, 2, vs_code.data(), vs_code.size(), &layout);
  D3D11_BUFFER_DESC bd = {};
  bd.ByteWidth = sizeof(Vertex) * 3;
  bd.Usage = D3D11_USAGE_DYNAMIC;
  bd.BindFlags = D3D11_BIND_VERTEX_BUFFER;
  bd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
  ID3D11Buffer *vb = nullptr;
  dev->CreateBuffer(&bd, nullptr, &vb);
  D3D11_RASTERIZER_DESC rd = {};
  rd.FillMode = D3D11_FILL_SOLID;
  rd.CullMode = D3D11_CULL_NONE;
  ID3D11RasterizerState *rs = nullptr;
  dev->CreateRasterizerState(&rd, &rs);

  const auto cpu_start = process_cpu_100ns();
  auto start = std::chrono::steady_clock::now();
  int frames = 0;
  double worst = 0, last = 0;
  for (;;) {
    MSG msg;
    while (PeekMessageA(&msg, nullptr, 0, 0, PM_REMOVE)) { TranslateMessage(&msg); DispatchMessageA(&msg); }
    double t = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
    if (t >= seconds) break;
    if (frames) worst = std::max(worst, t - last);
    last = t;
    D3D11_MAPPED_SUBRESOURCE m;
    if (SUCCEEDED(ctx->Map(vb, 0, D3D11_MAP_WRITE_DISCARD, 0, &m))) {
      Vertex *v = (Vertex *)m.pData;
      for (int i = 0; i < 3; i++) {
        float a = (float)(t * 1.5 + i * 2.0943951);
        v[i] = {0.8f * std::cos(a), 0.8f * std::sin(a), i == 0 ? 1.f : 0.f, i == 1 ? 1.f : 0.f, i == 2 ? 1.f : 0.f, 1};
      }
      ctx->Unmap(vb, 0);
    }
    float clear[4] = {0.1f, 0.1f, 0.15f, 1};
    ctx->ClearRenderTargetView(rtv, clear);
    D3D11_VIEWPORT vp = {0, 0, 1280, 720, 0, 1};
    ctx->RSSetViewports(1, &vp);
    ctx->RSSetState(rs);
    ctx->OMSetRenderTargets(1, &rtv, nullptr);
    ctx->IASetInputLayout(layout);
    ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    UINT stride = sizeof(Vertex), offset = 0;
    ctx->IASetVertexBuffers(0, 1, &vb, &stride, &offset);
    ctx->VSSetShader(vs, nullptr, 0);
    ctx->PSSetShader(ps, nullptr, 0);
    ctx->Draw(3, 0);
    hr = sc->Present(1, 0);
    if (FAILED(hr)) { std::printf("P2 FAIL: Present 0x%08lx at frame %d\n", (unsigned long)hr, frames); return 1; }
    frames++;
  }
  double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
  const auto cpu_end = process_cpu_100ns();
  std::printf("P2: %d frames in %.1f s = %.1f fps, worst frame %.1f ms\n", frames, elapsed, frames / elapsed, worst * 1e3);
  if (frames && cpu_start && cpu_end >= cpu_start)
    std::printf("P2: %.3f ms of game process CPU time per frame\n", (cpu_end - cpu_start) * 1e-4 / frames);
  std::printf("P2: input: %d key downs [%s], %d clicks, %d mouse moves, %d wheel\n", keys, key_log.c_str(), clicks,
              moves, wheel);
  std::printf(frames > 0 ? "P2 PASS\n" : "P2 FAIL\n");
  return frames > 0 ? 0 : 1;
}
