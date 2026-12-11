#!/bin/sh
# Build the pieces of Wine that DXMT's x86-64 PE cross build links against,
# from Proton's pinned Wine source (deps/sources.lock "wine"):
#   libs/winecrt0/x86_64-windows/libwinecrt0.a
#   dlls/ntdll/x86_64-windows/libntdll.a, dlls/dbghelp/x86_64-windows/libdbghelp.a
#   include/ (generated headers), tools/winebuild sources + config.h
# in a native arm64 Linux container (x86-64 PE code is cross-built with mingw;
# Wine source has case-colliding file names, so not on the macOS file system).
#
#   scripts/build-wine-pieces.sh   -> build/wine/ (a minimal "wine build tree")
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$root/scripts/fetch-deps.sh" wine >/dev/null
rev=$(awk '$1=="wine"{print $3}' "$root/deps/sources.lock" | sed 's#.*/##; s#\.tar\.gz##')
out="$root/build/wine"
mkdir -p "$out"
image=${WINE_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}
docker run --rm --platform linux/arm64 -v vfm-wine-build-arm64:/work \
  -v "$root/external/archives/$rev.tar.gz:/in/wine.tar.gz:ro" -v "$out:/out" \
  -e JOBS="${JOBS:-$(sysctl -n hw.ncpu)}" "$image" sh -euc '
  dnf -q -y install gcc make flex bison mingw64-gcc perl autoconf automake >/dev/null
  src=/work/wine
  if [ ! -f $src/.unpacked ]; then
    rm -rf $src; mkdir -p $src; tar -xzf /in/wine.tar.gz -C $src --strip-components=1
    touch $src/.unpacked
  fi
  if [ ! -f $src/.generated ]; then
    # git tree: generate configure as Proton does
    (cd $src && tools/make_requests && tools/make_specfiles && autoreconf -fi)
    touch $src/.generated
  fi
  mkdir -p /work/build && cd /work/build
  [ -f Makefile ] || $src/configure --enable-win64 --enable-archs=x86_64 --without-x --without-freetype \
      --without-gstreamer --without-vulkan --without-wayland --without-dbus --without-gnutls \
      --without-cups --without-sane --without-pcap --without-usb --without-v4l2 --without-pulse \
      --without-alsa --without-oss --without-opencl --without-krb5 --without-netapi --without-ffmpeg \
      >/dev/null
  make -s -j$JOBS tools/winebuild/winebuild tools/widl/widl >/dev/null
  make -s -j$JOBS libs/winecrt0/x86_64-windows/libwinecrt0.a dlls/ntdll/x86_64-windows/libntdll.a \
      dlls/dbghelp/x86_64-windows/libdbghelp.a >/dev/null
  rm -rf /out/tree; mkdir -p /out/tree
  for f in libs/winecrt0/x86_64-windows/libwinecrt0.a dlls/ntdll/x86_64-windows/libntdll.a \
           dlls/dbghelp/x86_64-windows/libdbghelp.a; do
    install -D -m 644 $f /out/tree/$f
  done
  # sources and config.h to build winebuild natively on macOS
  mkdir -p /out/winebuild-src
  cp -a $src/tools/winebuild $src/tools/tools.h /out/winebuild-src/
  cp -a $src/include /out/winebuild-src/include
  cp include/config.h /out/winebuild-src/config.h
  ls -la /out/tree/*/*/*/
'
echo "wine pieces: $out"
