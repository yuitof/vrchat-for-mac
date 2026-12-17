#!/bin/sh
# Build vfm-airconv, the shader compiler helper (DXMT's airconv: DXBC -> Metal AIR)
# that the vfm-gpu client runs next to the game, so shader bytecode is translated in
# the VM and the Mac only receives finished AIR (ADR-0014).
#
#   guest/airconv-helper/build.sh           -> build/airconv-helper/linux-aarch64/vfm-airconv
#                                              build/airconv-helper/objects/ (relinkable objects)
#   guest/airconv-helper/build.sh --macos   also build/airconv-helper/macos-arm64/vfm-airconv
#
# Linux: static aarch64 binary (runs natively under FEX-translated games, inside
# Steam's runtime container, without any library from it), built in an Ubuntu 24.04
# arm64 container against Ubuntu's LLVM 15.0.7 package (DXMT's airconv needs LLVM 15
# exactly), so no LLVM is compiled. The three helper shaders airconv embeds come
# precompiled from a Mac (scripts/build-metal-shaders.sh).
#
# macOS (host test loop D1): links the airconv and LLVM 15 libraries of
# scripts/build-dxmt-host.sh --full.
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
macos=no
case "${1:-}" in
  '') ;;
  --macos) macos=yes ;;
  *) echo "usage: $0 [--macos]" >&2; exit 2 ;;
esac
image=${AIRCONV_BUILDER_IMAGE:-ubuntu:24.04}
# Ubuntu 24.04's LLVM 15 (source package llvm-toolchain-15). Pinned so that a package
# update is a deliberate change.
llvm_version=1:15.0.7-14build3
out="$root/build/airconv-helper"
dx="$root/external/dxmt"
shaders="$root/build/metal-shaders"
"$root/scripts/apply-dxmt-patches.sh"
[ -f "$shaders/air_msad.h" ] || "$root/scripts/build-metal-shaders.sh" >/dev/null
mkdir -p "$out/linux-aarch64" "$out/objects"

airconv_src="airconv_context.cpp air_type.cpp air_signature.cpp dxbc_binding_sm50.cpp dxbc_binding_rootsig.cpp
dxbc_converter.cpp dxbc_converter_gs.cpp dxbc_converter_ts.cpp dxbc_converter_basicblock.cpp
dxbc_converter_cfg.cpp dxbc_instructions.cpp dxbc_signature.cpp dxil_converter.cpp dxil_metadata.cpp
dxil_metadata_reader.cpp metallib_writer.cpp nt/air_builder.cpp nt/air_vertex_puller.cpp
nt/dxbc_converter_base.cpp nt/dxbc_io_helper.cpp nt/dxil_converter_base.cpp
transforms/lower_16bit_texread.cpp transforms/simdgroup_implicit_membarrier.cpp"
cxxflags="-std=c++20 -O2 -fno-exceptions -funwind-tables -fno-rtti -D_FILE_OFFSET_BITS=64 -D__STDC_CONSTANT_MACROS
-D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS -Wno-extern-c-compat -Wno-unknown-pragmas -Wno-attributes
-Wno-unknown-warning-option -w"
# DXBCParser is built with exceptions and RTTI, as DXMT builds it
libs_cxxflags=$(printf '%s\n' $cxxflags | grep -v -e '^-fno-exceptions$' -e '^-fno-rtti$' | tr '\n' ' ')
llvm_libs="LLVMPasses LLVMTarget LLVMObjCARCOpts LLVMCoroutines LLVMipo LLVMInstrumentation LLVMVectorize LLVMLinker
LLVMIRReader LLVMAsmParser LLVMFrontendOpenMP LLVMScalarOpts LLVMInstCombine LLVMAggressiveInstCombine
LLVMTransformUtils LLVMBitWriter LLVMAnalysis LLVMProfileData LLVMSymbolize LLVMDebugInfoPDB LLVMDebugInfoMSF
LLVMDebugInfoDWARF LLVMObject LLVMTextAPI LLVMMCParser LLVMMC LLVMDebugInfoCodeView LLVMBitReader LLVMCore
LLVMRemarks LLVMBitstreamReader LLVMBinaryFormat LLVMSupport LLVMDemangle"

# ---- Linux aarch64 (static) ---------------------------------------------------------------
docker run --rm --platform linux/arm64 \
  -v "$dx:/dxmt:ro" -v "$root/guest/airconv-helper:/src:ro" -v "$root/gpu/client:/client:ro" \
  -v "$root/patches/llvm-project:/patches:ro" -v "$shaders:/gen:ro" -v "$out/linux-aarch64:/out" \
  -v "$out/objects:/objects" \
  -e LLVM_VERSION="$llvm_version" -e AIRCONV_SRC="$airconv_src" -e CXXFLAGS_AC="$cxxflags" \
  -e CXXFLAGS_LIBS="$libs_cxxflags" -e LLVM_LIBS="$llvm_libs" -e OWNER="$(id -u):$(id -g)" \
  "$image" sh -euc '
    export DEBIAN_FRONTEND=noninteractive
    apt-get -qq update >/dev/null
    apt-get -qq install -y --no-install-recommends "llvm-15-dev=$LLVM_VERSION" clang g++ patch \
      zlib1g-dev libzstd-dev libncurses-dev >/dev/null
    # patches/llvm-project: header-only, so applied to a copy of the installed headers
    mkdir -p /tmp/llvm
    cp -RL /usr/lib/llvm-15/include /tmp/llvm/   # Ubuntu links include/llvm into /usr/include/llvm-15
    for pf in /patches/*.patch; do
      patch -p1 -s -d /tmp/llvm < "$pf"
    done
    mkdir -p /tmp/o && cd /dxmt/src/airconv
    objs=""
    for f in $AIRCONV_SRC /dxmt/libs/DXBCParser/DXBCUtils.cpp /dxmt/libs/DXBCParser/BlobContainer.cpp \
             /dxmt/libs/DXBCParser/ShaderBinary.cpp /src/vfm-airconv.cpp; do
      o=/tmp/o/$(echo $f | tr / _).o
      flags=$CXXFLAGS_AC
      case $f in /dxmt/libs/*) flags=$CXXFLAGS_LIBS ;; esac  # DXBCParser throws (DXMT builds it with exceptions)
      # clang, as DXMT uses: GCC takes (uint32_t)0 for a null pointer, making IRBuilder calls ambiguous
      clang++ $flags -include cstdint -include optional -I /client -I /gen -I /dxmt/src/airconv -I /dxmt/include \
        -I /dxmt/include/native/windows -I /dxmt/include/native/directx -I /dxmt/libs \
        -I /tmp/llvm/include -c $f -o $o &
      objs="$objs $o"
    done
    wait
    libs=""; for l in $LLVM_LIBS; do libs="$libs -l$l"; done
    # Ubuntu builds LLVM with zlib, zstd and terminfo (llvm-config-15 --system-libs).
    link="g++ -static -O2 -o vfm-airconv *.o -L/usr/lib/llvm-15/lib $libs -lz -lzstd -ltinfo -lpthread"
    g++ -static -O2 -o /out/vfm-airconv $objs -L/usr/lib/llvm-15/lib $libs -lz -lzstd -ltinfo -lpthread
    strip /out/vfm-airconv
    # The binary links glibc and DXMT code (LGPL) statically: ship the objects to relink it with.
    rm -f /objects/*.o
    cp $objs /objects/
    printf "%s\n" "#!/bin/sh" "# Relink vfm-airconv from these objects in an Ubuntu 24.04 arm64 system with" \
      "# llvm-15-dev $LLVM_VERSION, zlib1g-dev, libzstd-dev and libncurses-dev installed." \
      "set -eu" "cd \"\$(dirname -- \"\$0\")\"" "$link" > /objects/relink.sh
    chmod 755 /objects/relink.sh
    # The Ubuntu packages linked in, and their license files, for the release notices and sources.
    dpkg-query -W -f="\${Package}\t\${Version}\t\${source:Package}\t\${source:Version}\n" \
      libc6-dev libstdc++-13-dev llvm-15-dev libllvm15 zlib1g-dev libzstd-dev libncurses-dev > /objects/ubuntu-packages.tsv
    mkdir -p /objects/licenses
    for pkg in libc6 libllvm15 libstdc++6 zlib1g libzstd1 libtinfo6; do
      [ -f /usr/share/doc/$pkg/copyright ] && cp /usr/share/doc/$pkg/copyright /objects/licenses/$pkg.copyright
    done
    chown -R "$OWNER" /out/vfm-airconv /objects'
file "$out/linux-aarch64/vfm-airconv"
[ "$macos" = yes ] || exit 0

# ---- macOS arm64 (host test loop) ------------------------------------------------------------
"$root/scripts/build-dxmt-host.sh" --full >/dev/null
llvm="$root/build/llvm15-macos"
mkdir -p "$out/macos-arm64"
lib_args=""; for l in $llvm_libs; do lib_args="$lib_args -l$l"; done
# shellcheck disable=SC2086
clang++ $cxxflags -I "$root/gpu/client" -I "$shaders" -I "$dx/src/airconv" -I "$dx/include" -I "$dx/include/native/windows" \
  -I "$dx/include/native/directx" -I "$dx/libs" -I "$llvm/include" \
  -o "$out/macos-arm64/vfm-airconv" "$root/guest/airconv-helper/vfm-airconv.cpp" \
  "$root/build/dxmt-host/src/airconv/darwin/libairconv.a" "$root/build/dxmt-host/libs/DXBCParser/libDXBCParserNative.a" \
  -L "$llvm/lib" $lib_args -lz -lcurses
file "$out/macos-arm64/vfm-airconv"
