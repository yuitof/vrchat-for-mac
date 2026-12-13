#!/bin/sh
# Build vfm-airconv, the shader compiler helper (DXMT's airconv: DXBC -> Metal AIR)
# that the vfm-gpu client runs next to the game, so shader bytecode is translated in
# the VM and the Mac only receives finished AIR (ADR-0014).
#
#   guest/airconv-helper/build.sh          -> build/airconv-helper/linux-aarch64/vfm-airconv
#                                             build/airconv-helper/macos-arm64/vfm-airconv
#
# Linux: static aarch64 binary (runs natively under FEX-translated games, inside
# Steam's runtime container, without any library from it). LLVM 15 is built once into
# the Docker volume vfm-llvm15-aarch64. macOS (host test loop D1): links the airconv and
# LLVM 15 libraries of scripts/build-dxmt-host.sh.
#
# The three helper shaders airconv embeds (air_msad, air_samplepos, air_tessellation)
# are AIR compiled by Xcode's metal compiler during the macOS DXMT build; the Linux
# build reuses those generated headers (they are GPU code, identical on both builds).
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
image=${ROOTFS_BUILDER_IMAGE:-fedora@sha256:a7d72ba2745b100a3351087472e5ee7b2450af7cf331e7673007e3817612839c}
out="$root/build/airconv-helper"
dx="$root/external/dxmt"
gen="$root/build/dxmt-host/src/airconv/darwin/libairconv.a.p"
[ -f "$gen/air_msad.h" ] || "$root/scripts/build-dxmt-host.sh"
"$root/scripts/fetch-deps.sh" llvm-project >/dev/null
mkdir -p "$out/linux-aarch64" "$out/macos-arm64" "$out/gen"
cp "$gen"/air_*.h "$out/gen/"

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
  -v "$root/external/archives:/in:ro" -v "$dx:/dxmt:ro" -v "$root/guest/airconv-helper:/src:ro" -v "$root/gpu/client:/client:ro" \
  -v "$root/patches/llvm-project:/patches:ro" \
  -v "$out:/out" -v vfm-llvm15-aarch64:/work \
  -e LLVM_JOBS="${LLVM_JOBS:-4}" -e AIRCONV_SRC="$airconv_src" -e CXXFLAGS_AC="$cxxflags" -e CXXFLAGS_LIBS="$libs_cxxflags" -e LLVM_LIBS="$llvm_libs" \
  "$image" sh -euc '
    dnf -y -q install gcc-c++ clang patch glibc-static libstdc++-static cmake ninja-build xz python3 >/dev/null
    if [ ! -f /work/install/.done ]; then
      rm -rf /work/src /work/build; mkdir -p /work/src
      tar -xJf /in/llvm-project-15.0.7.src.tar.xz -C /work/src --strip-components=1 \
        llvm-project-15.0.7.src/llvm llvm-project-15.0.7.src/cmake llvm-project-15.0.7.src/third-party
      # LLVM 15 predates GCC 13 (headers no longer pull in <cstdint>)
      cmake -S /work/src/llvm -B /work/build -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX=/work/install -DCMAKE_CXX_FLAGS="-include cstdint -include limits" \
        -DLLVM_ENABLE_ASSERTIONS=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_ZLIB=OFF \
        -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_TERMINFO=OFF -DLLVM_TARGETS_TO_BUILD="" \
        -DLLVM_BUILD_TOOLS=OFF -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF \
        -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_UTILS=OFF >/dev/null
      cmake --build /work/build -j ${LLVM_JOBS:-4}   # heavier units need ~2 GB each
      cmake --install /work/build >/dev/null
      touch /work/install/.done
    fi
    # patches/llvm-project: header-only, so applied to the installed headers
    for pf in /patches/*.patch; do
      if patch -p1 -N -s -d /work/install --dry-run < "$pf" >/dev/null 2>&1; then
        patch -p1 -N -s -d /work/install < "$pf"
      elif ! patch -p1 -R -s -d /work/install --dry-run < "$pf" >/dev/null 2>&1; then
        echo "$pf: neither applies nor is applied (rm /work/install/.done to rebuild)" >&2; exit 1
      fi
    done
    mkdir -p /tmp/o && cd /dxmt/src/airconv
    objs=""
    for f in $AIRCONV_SRC /dxmt/libs/DXBCParser/DXBCUtils.cpp /dxmt/libs/DXBCParser/BlobContainer.cpp \
             /dxmt/libs/DXBCParser/ShaderBinary.cpp /src/vfm-airconv.cpp; do
      o=/tmp/o/$(echo $f | tr / _).o
      flags=$CXXFLAGS_AC
      case $f in /dxmt/libs/*) flags=$CXXFLAGS_LIBS ;; esac  # DXBCParser throws (DXMT builds it with exceptions)
      # clang, as DXMT uses: GCC takes (uint32_t)0 for a null pointer, making IRBuilder calls ambiguous
      clang++ $flags -include cstdint -include optional -I /client -I /out/gen -I /dxmt/src/airconv -I /dxmt/include \
        -I /dxmt/include/native/windows -I /dxmt/include/native/directx -I /dxmt/libs \
        -I /work/install/include -c $f -o $o &
      objs="$objs $o"
    done
    wait
    libs=""; for l in $LLVM_LIBS; do libs="$libs -l$l"; done
    g++ -static -O2 -o /out/linux-aarch64/vfm-airconv $objs -L/work/install/lib $libs -lpthread
    strip /out/linux-aarch64/vfm-airconv
    chown -R '"$(id -u):$(id -g)"' /out'

# ---- macOS arm64 (host test loop) ------------------------------------------------------------
llvm="$root/build/llvm15/install"
lib_args=""; for l in $llvm_libs; do lib_args="$lib_args -l$l"; done
# shellcheck disable=SC2086
clang++ $cxxflags -I "$root/gpu/client" -I "$out/gen" -I "$dx/src/airconv" -I "$dx/include" -I "$dx/include/native/windows" \
  -I "$dx/include/native/directx" -I "$dx/libs" -I "$llvm/include" \
  -o "$out/macos-arm64/vfm-airconv" "$root/guest/airconv-helper/vfm-airconv.cpp" \
  "$root/build/dxmt-host/src/airconv/darwin/libairconv.a" "$root/build/dxmt-host/libs/DXBCParser/libDXBCParserNative.a" \
  -L "$llvm/lib" $lib_args
file "$out"/*/vfm-airconv
