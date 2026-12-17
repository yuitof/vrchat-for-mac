#!/bin/sh
# Collect the source archives of the Homebrew libraries that scripts/build-app.sh copied into
# VRChat.app/Contents/Frameworks (libslirp and its dependencies, such as GLib and gettext's
# libintl, which are LGPL), with a list of formula versions and licenses.
#
#   scripts/release-homebrew-sources.sh VRChat.app OUTPUT_DIR
#
# SPDX-License-Identifier: MIT
set -eu
app=${1:?usage: release-homebrew-sources.sh VRChat.app OUTPUT_DIR}
out=${2:?usage: release-homebrew-sources.sh VRChat.app OUTPUT_DIR}
mkdir -p "$out"
frameworks="$app/Contents/Frameworks"
list="$out/homebrew-libraries.tsv"
printf 'formula\tversion\tlicense\tsource\n' > "$list"
for formula in libslirp $(brew deps --installed libslirp); do
  bundled=no
  for library in $(brew list --formula "$formula" | grep '\.dylib$'); do
    [ -f "$frameworks/$(basename "$library")" ] && bundled=yes
  done
  [ "$bundled" = yes ] || continue
  brew fetch --quiet --build-from-source --force "$formula" >/dev/null
  source=$(brew --cache --build-from-source "$formula")
  cp "$source" "$out/"
  info=$(brew info --json=v2 "$formula")
  version=$(printf '%s' "$info" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["formulae"][0]["versions"]["stable"])')
  license=$(printf '%s' "$info" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["formulae"][0]["license"])')
  printf '%s\t%s\t%s\t%s\n' "$formula" "$version" "$license" "$(basename "$source")" >> "$list"
done
cat "$list"
