#!/bin/sh
# Assemble the files of a GitHub release from the workflow's artifacts (.github/workflows/release.yml):
# the app, the system image, the installer package with both, the license notices, the corresponding sources and SHA256SUMS.
#
#   scripts/release-assemble.sh ARTIFACTS_DIR OUTPUT_DIR
#
# Runs on Linux with Docker (for the distribution source packages).
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
artifacts=$(CDPATH= cd -- "${1:?usage: release-assemble.sh ARTIFACTS OUTPUT}" && pwd)
mkdir -p "${2:?usage: release-assemble.sh ARTIFACTS OUTPUT}"
dist=$(CDPATH= cd -- "$2" && pwd)
version=${GITHUB_REF_NAME:-$(git -C "$root" rev-parse --short HEAD)}
commit=$(git -C "$root" rev-parse HEAD)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

cp "$artifacts/app/VRChat.app.zip" "$artifacts/system-image/system.img.tar.xz" "$artifacts/pkg/VRChat-for-Mac.pkg" "$dist/"
cp "$artifacts/system-image/guest-packages.tsv" "$artifacts/system-image/fex-mesa-packages.tsv" "$dist/"

# ---- Corresponding sources ---------------------------------------------------------------
# This project, with its patches to the upstreams below.
git -C "$root" archive --format=tar.gz --prefix="vrchat-for-mac-$version/" HEAD > "$dist/vrchat-for-mac-$version-source.tar.gz"

# Upstream sources at the pinned versions of the shipped binaries.
"$root/scripts/fetch-deps.sh" dxmt dxmt/include/native/directx libkrun libkrunfw v4l2loopback linux wine wine-release webrtc-apm
up="$work/upstream-sources"
mkdir -p "$up"
for name in dxmt libkrun libkrunfw v4l2loopback webrtc-apm; do
  git -C "$root/external/$name" archive --format=tar.gz --prefix="$name/" HEAD > "$up/$name.tar.gz"
done
git -C "$root/external/dxmt/include/native/directx" archive --format=tar.gz --prefix=mingw-directx-headers/ HEAD \
  > "$up/mingw-directx-headers.tar.gz"
awk '$2 == "file" && ($1 == "wine" || $1 == "wine-release") { print $3 }' "$root/deps/sources.lock" |
  while read -r url; do cp "$root/external/archives/$(basename "$url")" "$up/"; done
cp "$root/external/archives/linux-$(awk '$1 == "linux" { print $4 }' "$root/deps/sources.lock").tar.gz" "$up/"
# Abseil, linked into vfm-audio with WebRTC: the archive that WebRTC's Meson wrap pins.
wrap="$root/external/webrtc-apm/subprojects/abseil-cpp.wrap"
absl_url=$(sed -n 's/^source_url = //p' "$wrap")
absl_dir=$(sed -n 's/^directory = //p' "$wrap")
absl="$up/$(basename "$absl_url")"
curl -fsSL "$absl_url" -o "$absl"
echo "$(sed -n 's/^source_hash = //p' "$wrap")  $absl" | shasum -a 256 -c - >/dev/null
tar -xzf "$absl" -O "$absl_dir/LICENSE" > "$work/abseil-LICENSE"
# FEX as built by scripts/build-fex-eac.sh.
fex_url=$(sed -n 's/^url=//p' "$root/scripts/build-fex-eac.sh")
fex_rev=$(sed -n 's/^rev=\([0-9a-f]*\).*/\1/p' "$root/scripts/build-fex-eac.sh")
git init -q "$work/fex"
git -C "$work/fex" fetch -q --depth 1 "$fex_url" "$fex_rev"
git -C "$work/fex" archive --format=tar.gz --prefix=FEX/ FETCH_HEAD > "$up/FEX-$fex_rev.tar.gz"
tar -C "$work" -cf "$dist/upstream-sources.tar" upstream-sources

# vfm-airconv links glibc and DXMT's airconv (LGPL) statically: its objects, to relink it.
tar -C "$artifacts/guest/airconv-helper" -czf "$dist/vfm-airconv-objects.tar.gz" objects
# The Homebrew libraries bundled in the app.
tar -C "$artifacts/app" -cf "$dist/homebrew-sources.tar" homebrew-sources

# Source packages of the Fedora packages in the system image and in FEX's x86-64 runtime, and of
# Ubuntu's glibc in vfm-airconv. Split below GitHub's 2 GiB limit per release file.
srpms=$(cut -f4 "$dist/guest-packages.tsv" "$dist/fex-mesa-packages.tsv" | grep '\.src\.rpm$' | sort -u)
mkdir -p "$work/fedora-sources"
# dnf resolves each binary package (name-version-release.arch) to its source package.
nevras() { awk -F'\t' '$4 ~ /\.src\.rpm$/ { print $1 "-" $2 }' "$1"; }
# shellcheck disable=SC2046 # one word per package
docker run --rm -v "$work/fedora-sources:/out" "${ROOTFS_BUILDER_IMAGE:-fedora:45}" sh -euc '
  arch=$1; shift
  dnf -q download --srpm --forcearch="$arch" --destdir /out "$@" >/dev/null' \
  sh aarch64 $(nevras "$dist/guest-packages.tsv")
# shellcheck disable=SC2046
docker run --rm -v "$work/fedora-sources:/out" "${ROOTFS_BUILDER_IMAGE:-fedora:45}" sh -euc '
  arch=$1; shift
  dnf -q download --srpm --forcearch="$arch" --destdir /out "$@" >/dev/null' \
  sh x86_64 $(nevras "$dist/fex-mesa-packages.tsv")
sudo -n chown -R "$(id -u):$(id -g)" "$work/fedora-sources" 2>/dev/null || true
missing=$(for s in $srpms; do [ -f "$work/fedora-sources/$s" ] || echo "$s"; done)
if [ -n "$missing" ]; then
  printf 'Fedora source packages that could not be downloaded:\n%s\n' "$missing" >&2
  exit 1
fi
echo "fedora sources: $(ls "$work/fedora-sources" | wc -l) packages, $(du -sh "$work/fedora-sources" | cut -f1)"
tar -C "$work" -cf - fedora-sources | split -b 1900m -d -a 2 - "$dist/fedora-sources.tar.part"
rm -rf "$work/fedora-sources"
glibc=$(awk -F'\t' '$1 == "libc6-dev" { print $4 }' "$artifacts/guest/airconv-helper/objects/ubuntu-packages.tsv")
mkdir -p "$work/ubuntu-sources"
docker run --rm -v "$work/ubuntu-sources:/out" -e GLIBC="$glibc" "${AIRCONV_BUILDER_IMAGE:-ubuntu:24.04}" sh -euc '
  sed -i "s/^Types: deb$/Types: deb deb-src/" /etc/apt/sources.list.d/ubuntu.sources
  apt-get -qq update >/dev/null && apt-get -qq install -y dpkg-dev >/dev/null
  cd /out && apt-get -qq source --download-only "glibc=$GLIBC" >/dev/null
  chown -R '"$(id -u):$(id -g)"' /out
  ls /out'
tar -C "$work" -cf "$dist/ubuntu-sources.tar" ubuntu-sources

# Rust crates compiled into the app, from Cargo.lock.
cargo metadata --format-version 1 --locked --manifest-path "$root/Cargo.toml" | python3 -I -c '
import json, sys
meta = json.load(sys.stdin)
print("crate\tversion\tlicense\trepository")
for p in sorted(meta["packages"], key=lambda p: (p["name"], p["version"])):
    if p.get("source") is None:
        continue
    print("\t".join([p["name"], p["version"], p.get("license") or "see crate", p.get("repository") or ""]))
' > "$dist/rust-crates.tsv"

# ---- Notices ------------------------------------------------------------------------------
notices="$dist/THIRD-PARTY-NOTICES.md"
{
  cat <<EOF
# VRChat for Mac $version: third-party software

VRChat for Mac's own code is MIT-licensed (\`LICENSE\` in \`vrchat-for-mac-$version-source.tar.gz\`,
commit \`$commit\`). The release also contains the software below under its own licenses. Each
component's source is a file of this release. VRChat, Steam and Easy Anti-Cheat are not included:
Steam installs them on the user's Mac. The VRChat and Steam artwork is downloaded on each Mac at
install time and is not part of this release (\`docs/licensing.md\` §5–6). \`VRChat-for-Mac.pkg\`
contains \`VRChat.app\` and \`system.img\`, so everything below applies to it as well.

| Component | Where | License | Source in this release |
|---|---|---|---|
| DXMT (with \`patches/dxmt\`) | \`system.img\` (Windows DLLs, \`vfm-airconv\`), \`VRChat.app\` (\`winemetal_noairconv.dylib\`) | LGPL-2.1-or-later | \`upstream-sources.tar\` (dxmt, mingw-directx-headers) and the project source |
| \`vfm-airconv\` and \`winemetal.so\` (our code with DXMT's) | \`system.img\` | LGPL-2.1-or-later as a combined work | project source; relinkable objects in \`vfm-airconv-objects.tar.gz\` |
| LLVM 15.0.7 (Ubuntu \`llvm-15-dev\`) | \`vfm-airconv\` | Apache-2.0 WITH LLVM-exception | see \`vfm-airconv-objects.tar.gz\` (\`licenses/\`, \`ubuntu-packages.tsv\`) |
| GNU C Library (Ubuntu) | \`vfm-airconv\` (static) | LGPL-2.1-or-later | \`ubuntu-sources.tar\`; objects in \`vfm-airconv-objects.tar.gz\` |
| Wine (\`libwinecrt0\`, \`libntdll\`, \`libdbghelp\`; audio modules; \`qcap\` camera filter) | \`system.img\` | LGPL-2.1-or-later | \`upstream-sources.tar\` (WineHQ 11.0 and Valve Wine archives), project source (\`patches/wine\`) |
| Linux kernel (libkrun's tree) | \`VRChat.app\` (\`Contents/Resources/Runtime/build/guest/Image\`) | GPL-2.0-only WITH Linux-syscall-note | \`upstream-sources.tar\` (linux archive, libkrunfw base config), project source (\`guest/kernel\`) |
| v4l2loopback | \`system.img\` (kernel module for the Mac's cameras) | GPL-2.0-or-later | \`upstream-sources.tar\` |
| libkrun | \`VRChat.app\` | Apache-2.0 | \`upstream-sources.tar\`, project source (\`patches/libkrun\`) |
| WebRTC audio processing (freedesktop.org fork) with Abseil | \`VRChat.app\` (\`vfm-vmm\`, static: echo cancellation) | BSD-3-Clause with WebRTC's patent grant; Abseil Apache-2.0 | \`upstream-sources.tar\` (webrtc-apm, abseil-cpp archive) |
| FEX | \`system.img\` | MIT | \`upstream-sources.tar\` |
| Fedora 45 packages | \`system.img\` | see \`guest-packages.tsv\` and \`fex-mesa-packages.tsv\` | \`fedora-sources.tar.part*\` (join with \`cat fedora-sources.tar.part* > fedora-sources.tar\`) |
| Homebrew libraries (libslirp, GLib, gettext's libintl, PCRE2) | \`VRChat.app/Contents/Frameworks\` | see \`homebrew-libraries.tsv\` in \`homebrew-sources.tar\` | \`homebrew-sources.tar\` |
| Photos by HeliusRift, Solo, ASHWOLF3, Hallow O' Kin, santirovi, Maple_syrup7 and Hecka ([Knowbody Online](https://knowbody.online/)) | \`VRChat.app\` (\`Contents/PlugIns/VRChatWidgets.appex/Contents/Resources/Artworks\`) | [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/), reduced and converted | \`CREDITS.md\` beside them, and the project source |
| Rust crates (from crates.io) | \`VRChat.app\` | see \`rust-crates.tsv\` (mostly MIT or Apache-2.0) | \`Cargo.lock\` in the project source; crates.io |

The LGPL libraries in \`VRChat.app/Contents/Frameworks\` are separate dynamic libraries that can be
replaced; re-sign the app ad hoc afterwards (\`codesign --force --sign - VRChat.app\`).

EOF
  for file in "$root/LICENSE:VRChat for Mac" "$root/external/libkrun/LICENSE:libkrun" \
      "$root/external/dxmt/LICENSE:DXMT" "$root/external/v4l2loopback/COPYING:v4l2loopback" \
      "$root/external/webrtc-apm/COPYING:WebRTC audio processing" \
      "$root/external/webrtc-apm/webrtc/PATENTS:WebRTC patent grant" "$work/abseil-LICENSE:Abseil"; do
    path=${file%%:*}
    [ -f "$path" ] || continue
    printf '\n## %s license\n\n```\n' "${file#*:}"
    cat "$path"
    printf '```\n'
  done
} > "$notices"

# What is new in a release is written by hand, in docs/release-notes/TAG.md.
whats_new="$root/docs/release-notes/$version.md"
: > "$dist/RELEASE-NOTES.md"
if [ -f "$whats_new" ]; then
    { cat "$whats_new"; printf '\n## Install or update\n\n'; } > "$dist/RELEASE-NOTES.md"
fi
cat >> "$dist/RELEASE-NOTES.md" <<EOF
Prebuilt VRChat for Mac $version (commit \`$commit\`). From version 0.1.2 on, the app updates itself
the next time you open it. To install or update by hand, open \`VRChat-for-Mac.pkg\` below. It is not
notarized by Apple, so macOS blocks it until you
[allow it in System Settings](https://yuitof.github.io/vrchat-for-mac/guide.html#open-anyway).
Or use Terminal:

    curl -fsSL https://raw.githubusercontent.com/$GITHUB_REPOSITORY/main/install.sh | sh

or with Homebrew (\`brew upgrade --greedy\` updates it):

    brew install --cask ${GITHUB_REPOSITORY%%/*}/tap/vrchat-for-mac

These download \`VRChat.app.zip\` and \`system.img.tar.xz\`, check them against
\`SHA256SUMS\`, and add the VRChat and Steam artwork on your Mac. The package contains the same
two files. See \`THIRD-PARTY-NOTICES.md\` for the licenses and the source files of this release.
EOF

(cd "$dist" && shasum -a 256 -- * | grep -v ' SHA256SUMS$' > SHA256SUMS)
ls -l "$dist"
