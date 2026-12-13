#!/bin/sh
# Run P2 under x86-64 Proton + FEX and report guest game CPU time per frame.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
ssh="$root/scripts/guest-ssh.sh"
out="$root/build/d3d11-triangle"
seconds=${1:-30}
case "$seconds" in
  ''|*[!0-9]*|0) echo "usage: $0 [seconds, 1 to 600]" >&2; exit 2 ;;
esac
[ "$seconds" -le 600 ] || { echo "runtime must be at most 600 seconds" >&2; exit 2; }

if [ ! -f "$out/vs.dxbc" ] || ! "$ssh" 'test -x "$HOME/vfm-test/run-proton.sh"'; then
  "$root/gpu/tests/d3d11-triangle/run-guest.sh"
fi
x86_64-w64-mingw32-g++ -std=c++20 -O1 -DNOMINMAX -static -s -o "$out/d3d11_present.exe" \
  "$root/gpu/tests/d3d11-triangle/d3d11_present.cpp" -ld3d11 -ldxgi
dir='$HOME/vfm-test/lib/steamapps/common/d3d11'
"$ssh" "mkdir -p $dir"
for file in d3d11_present.exe vs.dxbc ps.dxbc; do
  "$ssh" "cat > $dir/$file" < "$out/$file"
done
"$ssh" "cd $dir
  result=\$(mktemp)
  trap 'rm -f \"\$result\"' EXIT
  status=0
  timeout $((seconds + 90)) \$HOME/vfm-test/run-proton.sh ./d3d11_present.exe vs.dxbc ps.dxbc $seconds Z:\$result >&2 || status=\$?
  cat \"\$result\"
  test \"\$status\" -eq 0 && grep -q 'P2 PASS' \"\$result\""
