// Arena reclamation check: create and release many CPU-visible buffers (D3D11
// staging buffers, which DXMT backs with arena memory through protocol v1), each
// written and read back once. Run with VFMG_ARENA_STATS=1 to see the arenas used.
//
//   d3d11_churn [count] [MiB]      (defaults 2000, 1)
//
// SPDX-License-Identifier: MIT
#include <d3d11.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>

int main(int argc, char **argv) {
  int count = argc > 1 ? std::atoi(argv[1]) : 2000;
  unsigned mib = argc > 2 ? (unsigned)std::atoi(argv[2]) : 1;
  ID3D11Device *dev = nullptr;
  ID3D11DeviceContext *ctx = nullptr;
  if (FAILED(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0, nullptr, 0, D3D11_SDK_VERSION, &dev,
                               nullptr, &ctx))) {
    std::printf("CHURN FAIL: device\n");
    return 1;
  }
  D3D11_BUFFER_DESC bd = {};
  bd.ByteWidth = mib << 20;
  bd.Usage = D3D11_USAGE_STAGING;
  bd.CPUAccessFlags = D3D11_CPU_ACCESS_READ | D3D11_CPU_ACCESS_WRITE;
  int bad = 0;
  for (int i = 0; i < count; i++) {
    ID3D11Buffer *b = nullptr;
    if (FAILED(dev->CreateBuffer(&bd, nullptr, &b))) { std::printf("CHURN FAIL: buffer %d\n", i); return 1; }
    D3D11_MAPPED_SUBRESOURCE m;
    if (SUCCEEDED(ctx->Map(b, 0, D3D11_MAP_READ_WRITE, 0, &m))) {
      std::memset(m.pData, i & 0xff, bd.ByteWidth);
      bad += ((unsigned char *)m.pData)[bd.ByteWidth - 1] != (unsigned char)(i & 0xff);
      ctx->Unmap(b, 0);
    } else {
      bad++;
    }
    b->Release();
    if (i % 64 == 63) ctx->Flush();
  }
  std::printf("CHURN: %d x %u MiB buffers created and released, %d bad\n", count, mib, bad);
  std::printf(bad ? "CHURN FAIL\n" : "CHURN PASS\n");
  return bad != 0;
}
