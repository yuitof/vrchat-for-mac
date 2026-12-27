#!/bin/sh
# Print the Homebrew cask for a release (ADR-0032). The release workflow writes it to
# Casks/vrchat-for-mac.rb in the tap repository (OWNER/homebrew-tap), so users install with
#
#   brew install --cask OWNER/tap/vrchat-for-mac
#
#   scripts/release-cask.sh OWNER/REPO VERSION SHA256
#
# VERSION has no leading "v" (0.2.0 for the tag v0.2.0). SHA256 is the release's VRChat.app.zip.
# The cask installs VRChat.app, then runs the app's own install.sh --in-place, which adds the
# artwork and creates or updates the virtual disk with the system of the same release.
#
# SPDX-License-Identifier: MIT
set -eu

[ "$#" -eq 3 ] || { printf 'Usage: %s OWNER/REPO VERSION SHA256\n' "$0" >&2; exit 2; }
repo=$1
version=$2
sha256=$3
case $repo in
    */*) ;;
    *) printf 'Invalid repository: %s\n' "$repo" >&2; exit 2 ;;
esac
case $repo$version in
    *[!A-Za-z0-9._/-]*) printf 'Invalid repository or version: %s %s\n' "$repo" "$version" >&2; exit 2 ;;
esac
case $version in
    v*|'') printf 'The version has no leading v: %s\n' "$version" >&2; exit 2 ;;
esac
printf '%s' "$sha256" | grep -Eq '^[0-9a-f]{64}$' || { printf 'Invalid SHA-256: %s\n' "$sha256" >&2; exit 2; }

cat <<EOF
# Written by scripts/release-cask.sh in https://github.com/$repo for each release.
cask "vrchat-for-mac" do
  version "$version"
  sha256 "$sha256"

  url "https://github.com/$repo/releases/download/v#{version}/VRChat.app.zip"
  name "VRChat for Mac"
  desc "Unofficial runtime for the Windows build of VRChat"
  homepage "https://github.com/$repo"

  livecheck do
    url :url
    strategy :github_latest
  end

  # The app installs newer releases itself at launch (ADR-0033); brew upgrade --greedy still can.
  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "VRChat.app"

  # Homebrew runs these steps in its sandbox, with a temporary HOME: writable_paths lets them
  # keep the virtual disk and the installer's log in the user's Library.
  postflight_steps do
    # The app is signed ad hoc, not notarized, so Gatekeeper would refuse to run it from
    # quarantine. install.sh, which curl downloads, installs it without quarantine as well.
    run "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "{{appdir}}/VRChat.app"]
    # Adds the artwork, which the release cannot carry, and creates the virtual disk, or
    # updates the system files on it and keeps the Steam sign-in and VRChat.
    run "/bin/sh",
        args:           ["{{appdir}}/VRChat.app/Contents/Resources/Runtime/install.sh",
                         "--in-place", "--app", "{{appdir}}/VRChat.app"],
        print_stdout:   true,
        network_access: true,
        writable_paths: ["Library/Application Support/VRChat for Mac", "Library/Logs/VRChat for Mac"],
        writable_base:  :home
  end

  # The launcher shuts Steam and the virtual machine down before it quits. Wait for that, so
  # the app is not removed under a running virtual machine.
  uninstall quit:   ["org.vfm.launcher", "org.vfm.launcher.pictures"],
            script: {
              executable: "/bin/sh",
              args:       [
                "-c",
                "n=0; while pgrep -x VRChatForMac >/dev/null || pgrep -x vfm-vmm >/dev/null; do " \\
                "n=\$((n + 1)); if [ \$n -ge 180 ]; then " \\
                "echo 'VRChat for Mac is still running. Quit it, then try again.' >&2; exit 1; fi; " \\
                "sleep 1; done",
              ],
            }

  # The virtual disk holds the Steam sign-in and the VRChat installation.
  zap trash: [
    "~/Library/Application Scripts/org.vfm.launcher.widgets",
    "~/Library/Application Support/VRChat for Mac",
    "~/Library/Caches/vfm",
    "~/Library/Containers/org.vfm.launcher.widgets",
    "~/Library/Logs/VRChat for Mac",
    "~/Library/Preferences/org.vfm.launcher.pictures.plist",
    "~/Library/Preferences/org.vfm.launcher.plist",
    "~/Library/Saved Application State/org.vfm.launcher.pictures.savedState",
    "~/Library/Saved Application State/org.vfm.launcher.savedState",
  ]

  caveats <<~EOS
    VRChat for Mac is not made or supported by VRChat Inc. or Valve. Open VRChat from
    Applications: the first launch installs Steam in the virtual machine and asks you to
    sign in, then downloads VRChat.

    \`brew uninstall --cask vrchat-for-mac\` keeps the virtual disk with your Steam sign-in
    and VRChat. Add --zap to remove it as well.
  EOS
end
EOF
