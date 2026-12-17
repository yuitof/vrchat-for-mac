#!/bin/sh
# Fetch DXMT at its pin and apply patches/dxmt/*.patch that are not applied yet.
#
#   scripts/apply-dxmt-patches.sh     -> external/dxmt with the local patches
#
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$root/scripts/fetch-deps.sh" dxmt dxmt/include/native/directx >/dev/null
# Find the applied patches by undoing them newest first in a temporary index.
# This also recognizes earlier patches when a later patch changes the same hunk.
dxmt="$root/external/dxmt"
patch_state=$(mktemp -d)
trap 'rm -r "$patch_state"' EXIT
dxmt_index() { GIT_INDEX_FILE="$patch_state/index" git -C "$dxmt" "$@"; }
dxmt_index read-tree HEAD
dxmt_index add -A -- src meson.build meson.options
set --
for patch in "$root"/patches/dxmt/*.patch; do set -- "$patch" "$@"; done
for patch do
  if dxmt_index apply --cached --reverse "$patch" 2>/dev/null; then
    touch "$patch_state/$(basename "$patch")"
  fi
done
for patch in "$root"/patches/dxmt/*.patch; do
  [ ! -e "$patch_state/$(basename "$patch")" ] || continue
  if ! git -C "$dxmt" apply "$patch"; then
    echo "dxmt: $(basename "$patch") neither applies nor is applied" >&2
    exit 1
  fi
done
