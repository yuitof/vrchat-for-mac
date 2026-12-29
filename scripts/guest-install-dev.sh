#!/bin/sh
# Development: install the GPU path into the running VM (over the dev SSH forward)
# without rebuilding the image: DXMT's PE DLLs and the guest winemetal.so into
# /usr/share/vfm/dxmt with the shader compiler helper (vfm-airconv), the proton-dxmt
# compatibility tool, the input, audio and Discord services and the
# guest scripts from the overlay. Images built by build-rootfs.sh carry the same.
#
#   scripts/guest-install-dev.sh [--steam-launcher | --input-agent]
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ssh="$root/scripts/guest-ssh.sh"
install_steam_launcher() {
  tar -C "$root/guest/rootfs/overlay" -cf - \
      usr/libexec/vfm/steam usr/libexec/vfm/steam-startup usr/libexec/vfm/steam-sign-in \
      usr/libexec/vfm/steam-agreement usr/libexec/vfm/steam_browser.py \
      usr/libexec/vfm/steam-set-compat-tool usr/libexec/vfm/steam_vdf.py etc/xdg/openbox/autostart |
      "$ssh" 'sudo -n tar --no-same-owner -xf - -C /'
}
agent="$root/build/guest/vfm-input-agent"
build_input_agent() {
  if [ ! -x "$agent" ]; then
    "$root/guest/input-agent/build.sh"
    return
  fi
  for source in "$root"/guest/input-agent/*.c "$root"/guest/input-agent/*.h "$root/guest/input-agent/build.sh"; do
    if [ "$source" -nt "$agent" ]; then
      "$root/guest/input-agent/build.sh"
      return
    fi
  done
}
install_input_rule() {
  "$ssh" 'sudo -n install -m 644 /dev/stdin /etc/udev/rules.d/70-vfm-relative-motion.rules
    sudo -n udevadm control --reload
    sudo -n udevadm trigger --subsystem-match=input
    sudo -n udevadm settle' < "$root/guest/rootfs/overlay/etc/udev/rules.d/70-vfm-relative-motion.rules"
}
restart_input_agent() {
  "$ssh" 'pkill -x vfm-input-agent || true
    tries=0
    while pgrep -x vfm-input-agent >/dev/null; do
      tries=$((tries + 1))
      if [ "$tries" -ge 40 ]; then
        echo "The previous input agent did not stop." >&2
        exit 1
      fi
      sleep 0.05
    done
    DISPLAY=:0 setsid -f /usr/libexec/vfm/vfm-input-agent >/dev/null 2>&1 < /dev/null
    sleep 0.1
    if ! pgrep -x vfm-input-agent >/dev/null; then
      echo "The input agent could not start on guest display :0." >&2
      exit 1
    fi'
}
if [ "$#" -eq 1 ] && [ "$1" = --input-agent ]; then
  build_input_agent
  "$ssh" 'set -e
    tmp=$(mktemp)
    trap '\''rm -f "$tmp"'\'' EXIT
    cat > "$tmp"
    sudo -n install -m 755 "$tmp" /usr/libexec/vfm/vfm-input-agent.new
    sudo -n mv /usr/libexec/vfm/vfm-input-agent.new /usr/libexec/vfm/vfm-input-agent' < "$agent"
  install_input_rule
  restart_input_agent
  exit
elif [ "$#" -eq 1 ] && [ "$1" = --steam-launcher ]; then
  install_steam_launcher
  exit
elif [ "$#" -ne 0 ]; then
  echo "Usage: $0 [--steam-launcher | --input-agent]" >&2
  exit 2
fi
pe="$root/build/dxmt-pe/x86_64-windows"
so="$root/build/guest-client/x86_64/winemetal.so"
audio="$root/build/guest/vfm-audio"
pulse_filter="$root/build/guest/vfm-pulse-filter"
discord="$root/build/guest/vfm-discord"
discord_bridge="$root/build/guest/vfm-discord-bridge.exe"
wine_audio="$root/build/wine-audio"
airconv="$root/build/airconv-helper/linux-aarch64/vfm-airconv"
[ -f "$pe/d3d11.dll" ] || "$root/scripts/build-dxmt-pe.sh"
[ -f "$so" ] || "$root/gpu/client/guest/build.sh"
build_input_agent
if [ ! -x "$audio" ] || [ ! -x "$pulse_filter" ] || [ "$root/guest/audio/vfm-audio.c" -nt "$audio" ] ||
   [ "$root/guest/audio/vfm-pulse-filter.c" -nt "$pulse_filter" ]; then
  "$root/guest/audio/build.sh"
fi
for source in "$root"/guest/discord/*; do
  if [ ! -x "$discord" ] || [ ! -f "$discord_bridge" ] || [ "$source" -nt "$discord" ] || [ "$source" -nt "$discord_bridge" ]; then
    "$root/guest/discord/build.sh"
    break
  fi
done
if [ ! -f "$wine_audio/proton-version" ] || [ ! -f "$wine_audio/mmdevapi.dll" ] || [ ! -f "$wine_audio/winepulse.so" ] ||
   [ "$root/patches/wine/0001-vfm-audio-hotplug.patch" -nt "$wine_audio/proton-version" ] ||
   [ "$root/patches/wine/0003-valve-audio-20261221.patch" -nt "$wine_audio/proton-version" ]; then
  "$root/scripts/build-wine-audio.sh"
fi
[ -f "$airconv" ] || "$root/guest/airconv-helper/build.sh"
install_steam_launcher
"$ssh" 'rm -rf /tmp/vfm-dev && mkdir -p /tmp/vfm-dev'
for f in "$pe/d3d11.dll" "$pe/dxgi.dll" "$pe/d3d10core.dll" "$pe/winemetal.dll" "$so" "$agent" "$audio" "$pulse_filter" "$airconv" \
         "$discord" "$discord_bridge" "$root/guest/rootfs/overlay/usr/libexec/vfm/vfm-proton" \
         "$root/guest/rootfs/overlay/etc/systemd/system/vfm-discord.service" \
         "$wine_audio/mmdevapi.dll" "$wine_audio/winepulse.so" "$wine_audio/proton-version" \
         "$root/guest/rootfs/overlay/usr/libexec/vfm/install-proton-dxmt" \
         "$root/guest/rootfs/overlay/usr/libexec/vfm/desktop" \
         "$root/guest/rootfs/overlay/usr/libexec/vfm/audio-session" \
         "$root/guest/rootfs/overlay/etc/systemd/system/vfm-audio.service" \
         "$root/guest/rootfs/overlay/etc/systemd/system/vfm-desktop.service" \
         "$root/guest/rootfs/overlay/usr/libexec/vfm/zram-swap" \
         "$root/guest/rootfs/overlay/etc/systemd/system/vfm-zram.service" \
         "$root/guest/rootfs/overlay/usr/libexec/vfm/cache-trim" \
         "$root/guest/rootfs/overlay/etc/systemd/system/vfm-cache-trim.service" \
         "$root/guest/rootfs/overlay/etc/security/limits.d/90-vfm-nice.conf" \
         "$root/guest/rootfs/overlay/etc/pipewire/pipewire.conf.d/90-vfm-quantum.conf"; do
  "$ssh" "cat > /tmp/vfm-dev/$(basename "$f")" < "$f"
done
"$ssh" 'set -e; cd /tmp/vfm-dev
  sudo -n mkdir -p /usr/share/vfm/dxmt /usr/share/vfm/wine-audio /usr/share/vfm/discord
  sudo -n install -m 644 vfm-discord-bridge.exe /usr/share/vfm/discord/
  sudo -n install -m 644 d3d11.dll dxgi.dll d3d10core.dll winemetal.dll winemetal.so /usr/share/vfm/dxmt/
  sudo -n install -m 644 mmdevapi.dll winepulse.so proton-version /usr/share/vfm/wine-audio/
  sudo -n install -m 755 vfm-airconv /usr/share/vfm/dxmt/
  if ! rpm -q pipewire pipewire-pulseaudio wireplumber >/dev/null; then
    sudo -n dnf -y install pipewire pipewire-pulseaudio wireplumber
  fi
  sudo -n install -m 755 install-proton-dxmt desktop vfm-input-agent vfm-audio vfm-pulse-filter audio-session zram-swap cache-trim \
    vfm-discord vfm-proton /usr/libexec/vfm/
  sudo -n install -m 644 vfm-zram.service vfm-cache-trim.service vfm-audio.service vfm-desktop.service \
    vfm-discord.service /etc/systemd/system/
  sudo -n install -m 644 90-vfm-nice.conf /etc/security/limits.d/
  sudo -n install -D -m 644 -t /etc/pipewire/pipewire.conf.d 90-vfm-quantum.conf
  sudo -n systemctl daemon-reload
  sudo -n systemctl enable --now vfm-zram.service
  sudo -n systemctl enable vfm-cache-trim.service
  sudo -n systemctl restart vfm-cache-trim.service
  # Runs only in a VM started with vfm.discord (vfm-vmm without --no-discord).
  sudo -n systemctl restart vfm-discord.service
  if /usr/libexec/vfm/steam-startup proton-installed; then
    /usr/libexec/vfm/install-proton-dxmt
  fi
  rm -rf /tmp/vfm-dev'
install_input_rule
restart_input_agent
