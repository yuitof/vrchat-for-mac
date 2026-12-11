#!/bin/sh
# Build FEX with the third-party Linux-fidelity patch series needed by Easy
# Anti-Cheat (StonkGuy/FEX, MIT; FEX-2611.1 + patches, see
# docs/research/steam-arm64.md and ADR-0010/ADR-0013) for the arm64 guest.
#
#   scripts/build-fex-eac.sh     -> build/guest/fex-eac.tar (usr/bin/FEX...)
#
# The pinned commit is cloned with its submodules inside an arm64 Fedora 45
# container (same glibc as the guest) and checked before building.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out="$root/build/guest"
mkdir -p "$out"
url=https://github.com/StonkGuy/FEX.git
rev=ca1beb465ff625fc1cf223918a9b03af537a0f4a   # tag eac-2611.1
image=${FEX_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}

docker run --rm --platform linux/arm64 -v vfm-fex-build:/work -v "$out:/out" \
  -e URL="$url" -e REV="$rev" -e JOBS="${JOBS:-$(sysctl -n hw.ncpu)}" "$image" sh -euc '
  dnf -q -y install git clang lld llvm cmake ninja-build python3 python3-setuptools python3-packaging \
    openssl-devel libstdc++-static glibc-static >/dev/null
  src=/work/FEX-$REV
  if [ ! -f "$src/.ok" ]; then
    rm -rf "$src"; mkdir -p "$src"; cd "$src"
    git init -q; git remote add origin "$URL"
    git fetch -q --depth 1 origin "$REV"; git checkout -q --detach FETCH_HEAD
    git submodule update -q --init --depth 1 --recursive
    touch .ok
  fi
  cd "$src"
  test "$(git rev-parse HEAD)" = "$REV" || { echo "pin mismatch" >&2; exit 1; }
  cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
    -DBUILD_STEAM_SUPPORT=ON -DBUILD_TESTING=OFF -DBUILD_THUNKS=OFF -DBUILD_FEXCONFIG=OFF \
    -DENABLE_ASSERTIONS=OFF -DENABLE_CCACHE=OFF -DENABLE_OFFLINE_TELEMETRY=OFF \
    -DTUNE_CPU=none \
    -DCMAKE_INSTALL_PREFIX=/usr >/dev/null
  ninja -C build -j"$JOBS" >/dev/null
  rm -rf /tmp/stage; DESTDIR=/tmp/stage cmake --install build >/dev/null
  printf "FEX describe\teac-2611.1 (%s)\nFEX bash\t%s\n" "$(git describe --always)" "$REV" > /tmp/stage/VERSIONS.txt
  tar -C /tmp/stage -cf /out/fex-eac.tar .
  find /tmp/stage -type f | sed "s|/tmp/stage||" | sort
'
echo "fex-eac: $out/fex-eac.tar"
