#!/bin/sh
# Build LLVM 15.0.7 static libraries for macOS arm64, as DXMT's airconv (the
# DXBC -> Metal AIR shader compiler, run by the host executor) requires
# (external/dxmt/docs/DEVELOPMENT.md).
#
#   scripts/build-llvm15.sh     -> build/llvm15/install
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$root/scripts/fetch-deps.sh" llvm-project >/dev/null
src="$root/build/llvm15/src"
if [ ! -f "$src/.unpacked" ]; then
  rm -rf "$src"; mkdir -p "$src"
  tar -xJf "$root/external/archives/llvm-project-15.0.7.src.tar.xz" -C "$src" --strip-components=1 \
    llvm-project-15.0.7.src/llvm llvm-project-15.0.7.src/cmake llvm-project-15.0.7.src/third-party
  touch "$src/.unpacked"
fi
cmake -S "$src/llvm" -B "$root/build/llvm15/build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$root/build/llvm15/install" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DLLVM_HOST_TRIPLE=arm64-apple-darwin \
  -DLLVM_ENABLE_ASSERTIONS=OFF \
  -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_TERMINFO=OFF \
  -DLLVM_TARGETS_TO_BUILD="" \
  -DLLVM_BUILD_TOOLS=OFF -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF \
  -DLLVM_VERSION_PRINTER_SHOW_HOST_TARGET_INFO=OFF >/dev/null
cmake --build "$root/build/llvm15/build"
cmake --install "$root/build/llvm15/build" >/dev/null
echo "llvm15: $root/build/llvm15/install ($("$root/build/llvm15/install/bin/llvm-config" --version 2>/dev/null || echo installed))"
