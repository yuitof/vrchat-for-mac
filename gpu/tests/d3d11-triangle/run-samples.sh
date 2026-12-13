#!/bin/sh
# M11 samples S1-S4 (d3d11_samples.cpp): texture, depth, compute, MSAA.
#
#   run-samples.sh native   DXMT on the Mac, unmodified (reference)
#   run-samples.sh remote   DXMT's unix calls through protocol v1 to vfm-gpu-executor (as D1)
#   run-samples.sh guest    Windows x86-64 build in the VM: FEX -> SLR4 -> proton-dxmt (as D2;
#                           needs run-guest.sh to have set up ~/vfm-test in the guest once)
# SPDX-License-Identifier: MIT
set -eu
mode=${1:-remote}
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../../.." && pwd)
out="$root/build/d3d11-samples"
X="$root/external/dxmt/include"
if [ ! -f "$out/cs_main.dxbc" ] || [ "$here/samples.hlsl" -nt "$out/cs_main.dxbc" ]; then
  mkdir -p "$out"
  docker run --rm --platform linux/arm64 -v "$here:/in:ro" -v "$out:/out" \
    fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c sh -euc '
    dnf -q -y install vkd3d-compiler >/dev/null
    for e in vs_rect:vs_5_0 vs_tri:vs_5_0 ps_tex:ps_5_0 ps_color:ps_5_0 cs_main:cs_5_0; do
      vkd3d-compiler -x hlsl -b dxbc-tpf -p ${e#*:} -e ${e%%:*} -o /out/${e%%:*}.dxbc /in/samples.hlsl
    done'
fi
case $mode in
native|remote)
  if [ $mode = native ]; then D="$root/build/dxmt-host/src"; else D="$root/build/dxmt-remote"; fi
  if [ $mode = remote ]; then
    (cd "$root" && cargo build -q --release -p vfm-gpu-executor)
    "$root/gpu/client/native-shim/build.sh" >/dev/null
  fi
  clang++ -std=c++20 -O1 -DNOMINMAX -Wno-extern-c-compat -I "$X/native/windows" -I "$X/native/directx" -I "$X" \
    -o "$root/build/bin/d3d11-samples-$mode" "$here/d3d11_samples.cpp" \
    "$D/d3d11/d3d11.dylib" -Wl,-rpath,"$D/d3d11" -Wl,-rpath,"$D/dxgi" -Wl,-rpath,"$D/nativemetal"
  VFMG_EXECUTOR="$root/target/release/vfm-gpu-executor" \
  VFMG_DXMT_LIB="$root/build/dxmt-host/src/nativemetal/winemetal_noairconv.dylib" \
  DXMT_SHADER_CACHE=0 \
    "$root/build/bin/d3d11-samples-$mode" "$out"
  ;;
guest)
  ssh="$root/scripts/guest-ssh.sh"
  x86_64-w64-mingw32-g++ -std=c++20 -O1 -DNOMINMAX -static -s -o "$out/d3d11_samples.exe" \
    "$here/d3d11_samples.cpp" -ld3d11 -ldxgi
  dir='$HOME/vfm-test/lib/steamapps/common/d3d11'
  "$ssh" "mkdir -p $dir/samples"
  "$ssh" "cat > $dir/d3d11_samples.exe" < "$out/d3d11_samples.exe"
  for f in "$out"/*.dxbc; do "$ssh" "cat > $dir/samples/$(basename "$f")" < "$f"; done
  "$ssh" "cd $dir && rm -f samples.txt && timeout 600 \$HOME/vfm-test/run-proton.sh ./d3d11_samples.exe samples samples.txt >/dev/null 2>&1; cat samples.txt"
  ;;
*) echo "usage: $0 native|remote|guest" >&2; exit 2 ;;
esac
