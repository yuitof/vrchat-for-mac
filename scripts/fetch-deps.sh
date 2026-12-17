#!/bin/sh
# Fetch the pinned upstream sources listed in deps/sources.lock into external/.
#
#   scripts/fetch-deps.sh                 fetch or verify every source
#   scripts/fetch-deps.sh dxmt libkrun    only the named sources
#   scripts/fetch-deps.sh --list          print the manifest
#   scripts/fetch-deps.sh --verify        check what is present; fetch nothing
#
# Git sources are fetched at exactly the pinned commit (shallow, detached) and
# their HEAD is compared with the pin. An existing checkout at another commit is
# moved to the pin only if its work tree is clean; otherwise the script stops.
# Archive sources are downloaded to external/archives/, checked against their
# SHA-256 and unpacked to external/<name>/. File sources are only downloaded and
# checked; they are unpacked elsewhere (e.g. the Linux kernel, whose file names
# collide on case-insensitive APFS, is unpacked inside a Docker volume).
#
# Upstreams use SHA-1 object IDs while this repository uses SHA-256, so they are
# independent repositories, never submodules (docs/dependency-management.md).
#
# SPDX-License-Identifier: MIT

set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
lock="$root/deps/sources.lock"
ext="$root/external"
mode=fetch

case "${1:-}" in
--list) grep -v '^#' "$lock" | sed '/^[[:space:]]*$/d'; exit 0 ;;
--verify) mode=verify; shift ;;
-h|--help) sed -n '2,17p' "$0"; exit 0 ;;
esac

fail=0
err() { printf 'fetch-deps: %s\n' "$*" >&2; fail=1; }
log() { printf '%-14s %s\n' "$1" "$2"; }

wanted() {
  [ $# -le 1 ] && return 0
  n=$1; shift
  for w in "$@"; do [ "$w" = "$n" ] && return 0; done
  return 1
}

fetch_git() { # name url rev
  dir="$ext/$1"
  if [ ! -d "$dir/.git" ]; then
    if [ "$mode" = verify ]; then err "$1: missing"; return; fi
    git init -q --object-format=sha1 "$dir"
    git -C "$dir" remote add origin "$2"
  fi
  head=$(git -C "$dir" rev-parse -q --verify HEAD 2>/dev/null || true)
  if [ "$head" != "$3" ]; then
    if [ "$mode" = verify ]; then err "$1: at ${head:-nothing}, pinned $3"; return; fi
    if [ -n "$head" ] && [ -n "$(git -C "$dir" status --porcelain --untracked-files=no)" ]; then
      err "$1: work tree has local changes; not moving it from $head to $3"
      return
    fi
    git -C "$dir" fetch -q --depth 1 origin "$3"
    git -C "$dir" -c advice.detachedHead=false checkout -q --detach "$3"
    head=$(git -C "$dir" rev-parse HEAD)
  fi
  if [ "$head" = "$3" ]; then log "$1" "ok $3"; else err "$1: HEAD $head != pin $3"; fi
}

fetch_archive() { # name url sha256 [unpack=1]
  file="$ext/archives/$(basename "$2")"
  dir="$ext/$1"
  if [ ! -f "$file" ]; then
    if [ "$mode" = verify ]; then err "$1: archive missing"; return; fi
    mkdir -p "$ext/archives"
    # GitHub answers anonymous archive downloads from CI runners with 429. In GitHub Actions the
    # workflow's read-only token (GITHUB_TOKEN) raises the limit; it is sent to GitHub only.
    retry="--retry 8 --retry-delay 20 --retry-all-errors"
    case $2 in
      https://github.com/*)
        if [ -n "${GITHUB_TOKEN:-}" ]; then
          # shellcheck disable=SC2086 # one word per option
          curl -fsSL $retry --location-trusted -H "Authorization: Bearer $GITHUB_TOKEN" -o "$file.part" "$2"
        else
          # shellcheck disable=SC2086
          curl -fsSL $retry -o "$file.part" "$2"
        fi ;;
      *)
        # shellcheck disable=SC2086
        curl -fsSL $retry -o "$file.part" "$2" ;;
    esac
    mv "$file.part" "$file"
  fi
  sum=$(shasum -a 256 "$file" | cut -d' ' -f1)
  if [ "$sum" != "$3" ]; then err "$1: sha256 $sum != pin $3"; return; fi
  if [ "${4:-1}" = 1 ] && [ ! -d "$dir" ]; then
    if [ "$mode" = verify ]; then err "$1: not unpacked"; return; fi
    mkdir -p "$dir.part"
    tar -xzf "$file" -C "$dir.part" --strip-components=1
    mv "$dir.part" "$dir"
  fi
  log "$1" "ok sha256:$3"
}

fetch_git_archive() { # name url rev -> archives/NAME-REV.tar.gz, made with git archive
  # For trees too large for GitHub's generated archives (429 from CI) or with file names that
  # collide on case-insensitive file systems: fetched into a bare repository, never checked out.
  file="$ext/archives/$1-$3.tar.gz"
  if [ ! -f "$file" ]; then
    if [ "$mode" = verify ]; then err "$1: archive missing"; return; fi
    mkdir -p "$ext/archives"
    repo=$(mktemp -d "$ext/.$1.git.XXXXXX")
    git init -q --bare --object-format=sha1 "$repo"
    if ! git -C "$repo" fetch -q --depth 1 "$2" "$3"; then
      rm -rf -- "$repo"; err "$1: could not fetch $3"; return
    fi
    if [ "$(git -C "$repo" rev-parse FETCH_HEAD)" != "$3" ]; then
      rm -rf -- "$repo"; err "$1: fetched commit is not $3"; return
    fi
    git -C "$repo" archive --format=tar.gz --prefix="$1-$3/" FETCH_HEAD > "$file.part"
    rm -rf -- "$repo"
    mv "$file.part" "$file"
  fi
  log "$1" "ok $3 (archive)"
}

mkdir -p "$ext"
grep -v '^#' "$lock" | sed '/^[[:space:]]*$/d' > "$ext/.sources.tmp"
while read -r name kind url rev sha role; do
  wanted "$name" "$@" || continue
  case "$kind" in
  git) fetch_git "$name" "$url" "$rev" ;;
  git-archive) fetch_git_archive "$name" "$url" "$rev" ;;
  archive) fetch_archive "$name" "$url" "$sha" ;;
  file) fetch_archive "$name" "$url" "$sha" 0 ;;
  *) err "$name: unknown kind '$kind'" ;;
  esac
done < "$ext/.sources.tmp"
rm -f "$ext/.sources.tmp"

exit "$fail"
