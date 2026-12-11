#!/bin/sh
# Compile triangle.hlsl to DXBC with vkd3d-compiler (Wine's HLSL compiler,
# Fedora 45 package) in the pinned container -> build/d3d11-triangle/{vs,ps}.dxbc
# SPDX-License-Identifier: MIT
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../../.." && pwd)
out="$root/build/d3d11-triangle"
mkdir -p "$out"
docker run --rm --platform linux/arm64 -v "$here:/in:ro" -v "$out:/out" \
  fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c sh -euc '
  dnf -q -y install vkd3d-compiler >/dev/null
  vkd3d-compiler -x hlsl -b dxbc-tpf -p vs_5_0 -e vs_main -o /out/vs.dxbc /in/triangle.hlsl
  vkd3d-compiler -x hlsl -b dxbc-tpf -p ps_5_0 -e ps_main -o /out/ps.dxbc /in/triangle.hlsl
  ls -la /out'
