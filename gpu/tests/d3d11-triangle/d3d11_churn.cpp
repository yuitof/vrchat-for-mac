// Arena reclamation check: create and release many CPU-visible buffers (D3D11
// staging buffers, which DXMT backs with arena memory through protocol v1), each
// written and read back once. Then, `rounds` times, hold `burst` buffers at once
// (several arenas), check them, release them all and churn again: the client gives
// idle arenas back to the host. Run with VFMG_ARENA_STATS=1 to see the arenas.
//
//   d3d11_churn [count] [MiB] [burst] [rounds] [result.txt] [hold s]
//   (defaults 2000, 1, 256, 3, stdout, 0; under Proton stdout is not captured, and
//   a hold at the end lets the host's statistics show the memory after release)
//
// SPDX-License-Identifier: MIT
#include <d3d11.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <chrono>
#include <thread>
#include <vector>

int main(int argc, char **argv) {
  int count = argc > 1 ? std::atoi(argv[1]) : 2000;
  unsigned mib = argc > 2 ? (unsigned)std::atoi(argv[2]) : 1;
  int burst = argc > 3 ? std::atoi(argv[3]) : 256;
  int rounds = argc > 4 ? std::atoi(argv[4]) : 3;
  if (argc > 5 && !std::freopen(argv[5], "w", stdout)) return 1;
  int hold = argc > 6 ? std::atoi(argv[6]) : 0;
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
  auto churn = [&](int n, int salt) {
  for (int i = 0; i < n; i++) {
    ID3D11Buffer *b = nullptr;
    if (FAILED(dev->CreateBuffer(&bd, nullptr, &b))) { std::printf("CHURN FAIL: buffer %d\n", i); std::exit(1); }
    D3D11_MAPPED_SUBRESOURCE m;
    if (SUCCEEDED(ctx->Map(b, 0, D3D11_MAP_READ_WRITE, 0, &m))) {
      std::memset(m.pData, (i + salt) & 0xff, bd.ByteWidth);
      bad += ((unsigned char *)m.pData)[bd.ByteWidth - 1] != (unsigned char)((i + salt) & 0xff);
      ctx->Unmap(b, 0);
    } else {
      bad++;
    }
    b->Release();
    if (i % 64 == 63) ctx->Flush();
  }
  };
  churn(count, 0);
  std::printf("CHURN: %d x %u MiB buffers created and released, %d bad\n", count, mib, bad);
  for (int r = 0; r < rounds; r++) {
    std::vector<ID3D11Buffer *> held;
    for (int i = 0; i < burst; i++) {
      ID3D11Buffer *b = nullptr;
      if (FAILED(dev->CreateBuffer(&bd, nullptr, &b))) { std::printf("CHURN FAIL: burst buffer %d\n", i); return 1; }
      D3D11_MAPPED_SUBRESOURCE m;
      if (FAILED(ctx->Map(b, 0, D3D11_MAP_WRITE, 0, &m))) { bad++; held.push_back(b); continue; }
      std::memset(m.pData, (i + r) & 0xff, bd.ByteWidth);
      ctx->Unmap(b, 0);
      held.push_back(b);
    }
    for (int i = 0; i < burst; i++) {   // every buffer still holds its own bytes
      D3D11_MAPPED_SUBRESOURCE m;
      if (FAILED(ctx->Map(held[i], 0, D3D11_MAP_READ, 0, &m))) { bad++; continue; }
      const unsigned char *q = (const unsigned char *)m.pData;
      bad += q[0] != (unsigned char)((i + r) & 0xff) || q[bd.ByteWidth - 1] != (unsigned char)((i + r) & 0xff);
      ctx->Unmap(held[i], 0);
    }
    for (auto *b : held) b->Release();
    ctx->Flush();
    churn(count / 4, r + 1);   // reclaims the burst's ranges: idle arenas go back
    std::printf("CHURN: round %d: %d x %u MiB held at once, released, %d bad so far\n", r, burst, mib, bad);
  }
  std::printf(bad ? "CHURN FAIL\n" : "CHURN PASS\n");
  std::fflush(stdout);
  if (hold > 0) std::this_thread::sleep_for(std::chrono::seconds(hold));
  return bad != 0;
}
