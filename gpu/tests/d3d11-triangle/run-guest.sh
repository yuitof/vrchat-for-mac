#!/bin/sh
# M11 test "D2": the D3D11 reference triangle as a Windows x86-64 program,
# run inside the VM through Steam's ARM64 chain (FEX -> Steam Linux Runtime 4
# -> proton-dxmt), rendering on the host GPU through protocol v1.
# Needs the VM running with --dev-ssh, Steam's FEX, SLR4 and Proton Experimental
# installed in the guest, and scripts/guest-install-dxmt.sh.
#
#   gpu/tests/d3d11-triangle/run-guest.sh     -> prints the guest's results
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
ssh="$root/scripts/guest-ssh.sh"
out="$root/build/d3d11-triangle"
[ -f "$out/vs.dxbc" ] || "$root/gpu/tests/d3d11-triangle/gen-dxbc.sh"
x86_64-w64-mingw32-g++ -std=c++20 -O1 -DNOMINMAX -static -s -o "$out/d3d11_triangle.exe" \
  "$root/gpu/tests/d3d11-triangle/d3d11_triangle.cpp" -ld3d11 -ldxgi
# Proton wants a Steam-like library layout for the game drive
dir='$HOME/vfm-test/lib/steamapps/common/d3d11'
"$ssh" "mkdir -p $dir"
for f in d3d11_triangle.exe vs.dxbc ps.dxbc; do "$ssh" "cat > $dir/$f" < "$out/$f"; done
"$ssh" "cat > \$HOME/vfm-test/run-proton.sh && chmod +x \$HOME/vfm-test/run-proton.sh" <<'RUN'
#!/bin/sh
# Run a Windows program like Steam does on ARM64: FEX -> SLR4 -> proton-dxmt.
S=$HOME/.local/share/Steam
C=$S/steamapps/common
T=$S/compatibilitytools.d/proton-dxmt
mkdir -p $HOME/vfm-test/compatdata
export STEAM_COMPAT_CLIENT_INSTALL_PATH=$S STEAM_COMPAT_DATA_PATH=$HOME/vfm-test/compatdata
export STEAM_COMPAT_TOOL_PATHS="$T:$C/SteamLinuxRuntime_4:$C/FEX-Emu" STEAM_COMPAT_INSTALL_PATH=$PWD
export STEAM_COMPAT_LIBRARY_PATHS=$S/steamapps:$HOME/vfm-test/lib/steamapps SteamAppId=0 SteamGameId=0 STEAM_COMPAT_APP_ID=0
export PROTON_LOG=1 PROTON_LOG_DIR=$HOME/vfm-test DISPLAY=:0 WINEDEBUG=${WINEDEBUG:--all}
exec "$C/FEX-Emu/fex-compat-tool" waitforexitandrun -- "$C/SteamLinuxRuntime_4/_v2-entry-point" --verb=waitforexitandrun -- \
  "$T/proton" waitforexitandrun "$@"
RUN
"$ssh" "cd $dir && rm -f result.txt && timeout 600 \$HOME/vfm-test/run-proton.sh ./d3d11_triangle.exe vs.dxbc ps.dxbc result.txt >/dev/null 2>&1; cat result.txt"
